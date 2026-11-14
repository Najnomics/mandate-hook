// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Script, console2} from "forge-std/Script.sol";
import {stdJson} from "forge-std/StdJson.sol";
import {IERC20} from "forge-std/interfaces/IERC20.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IUniswapV4Router04} from "hookmate/interfaces/router/IUniswapV4Router04.sol";
import {IPayable} from "reactive-lib/interfaces/IPayable.sol";

import {MandateHook} from "src/MandateHook.sol";
import {MandateLib} from "src/libraries/MandateLib.sol";
import {MandateLens} from "src/MandateLens.sol";
import {MandateSentinelCallback, IMandateHookSentinel} from "src/reactive/MandateSentinelCallback.sol";

/// @notice Scripted judge demo. Pick a stage with STAGE=<name>. Time jumps between stages are done by
///         script/demo-anvil.sh (evm_increaseTime) so the EMA oracle and timelocks behave like a live chain.
contract Demo is Script {
    using stdJson for string;

    MandateHook hook;
    MandateLens lens;
    IUniswapV4Router04 router;
    PoolKey key;
    uint256 ownerPk;
    uint256 curatorPk;
    string dep;

    function setUp() public {
        dep = vm.readFile(string.concat("deployments/", vm.toString(block.chainid), ".json"));
        hook = MandateHook(dep.readAddress(".hook"));
        lens = MandateLens(dep.readAddress(".lens"));
        router = IUniswapV4Router04(payable(dep.readAddress(".swapRouter")));
        key = PoolKey(
            Currency.wrap(dep.readAddress(".token0")),
            Currency.wrap(dep.readAddress(".token1")),
            3000,
            60,
            IHooks(address(hook))
        );
        ownerPk = vm.envUint("DEPLOYER_PRIVATE_KEY");
        curatorPk = vm.envOr("CURATOR_PRIVATE_KEY", ownerPk);
    }

    function run() external {
        string memory stage = vm.envString("STAGE");
        bytes32 s = keccak256(bytes(stage));
        if (s == keccak256("swaps")) _swaps();
        else if (s == keccak256("rebalance")) _rebalance();
        else if (s == keccak256("redteam")) _redteam();
        else if (s == keccak256("loosen")) _loosen();
        else if (s == keccak256("executeMandate")) _executeMandate();
        else if (s == keccak256("sentinel")) _sentinel();
        else if (s == keccak256("crash")) _crash();
        else if (s == keccak256("checkpoint")) _checkpoint();
        else if (s == keccak256("exit")) _exit();
        _status(stage);
    }

    function _swaps() internal {
        vm.startBroadcast(ownerPk);
        bool wethIs0 = Currency.unwrap(key.currency0) == dep.readAddress(".weth");
        for (uint256 i; i < 4; i++) {
            // sell 1 mWETH, then buy it back with ~3,000 mUSDC (round-trip flow that pays LP fees)
            router.swapExactTokensForTokens(1 ether, 0, wethIs0, key, "", vm.addr(ownerPk), block.timestamp + 60);
            router.swapExactTokensForTokens(3_000 ether, 0, !wethIs0, key, "", vm.addr(ownerPk), block.timestamp + 60);
        }
        vm.stopBroadcast();
    }

    function _signed(int24 lo, int24 hi, uint256 pk) internal view returns (MandateHook.RebalanceIntent memory i, bytes memory sig) {
        i = MandateHook.RebalanceIntent(lo, hi, hook.intentNonce(), block.timestamp + 30 minutes);
        (uint8 v, bytes32 r, bytes32 s_) = vm.sign(pk, hook.intentDigest(i));
        sig = abi.encodePacked(r, s_, v);
    }

    function _rebalance() internal {
        int24 c = (_spotTick() / 60) * 60;
        (MandateHook.RebalanceIntent memory i, bytes memory sig) = _signed(c - 900, c + 900, curatorPk);
        console2.log("Curator signs on-mandate intent; keeper relays");
        vm.startBroadcast(ownerPk); // keeper = any account
        (bool ok, MandateLib.Violation v) = hook.executeIntent(i, sig);
        vm.stopBroadcast();
        console2.log("executed:", ok, "violation:", uint8(v));
    }

    function _redteam() internal {
        MandateLib.Mandate memory m = hook.mandate();
        console2.log("RED TEAM: stolen curator key tries to park liquidity far below the band (dump range)");
        (MandateHook.RebalanceIntent memory i1, bytes memory s1) = _signed(m.bandLower - 6000, m.bandLower - 3000, curatorPk);
        vm.startBroadcast(ownerPk);
        (bool ok1, MandateLib.Violation v1) = hook.executeIntent(i1, s1);
        vm.stopBroadcast();
        console2.log("  executed:", ok1, "violation code:", uint8(v1));
        if (hook.quarantined()) return;
        console2.log("RED TEAM: stolen key tries an ultra-narrow range (max fee capture / easy to push out of range)");
        int24 c = (_spotTick() / 60) * 60;
        (MandateHook.RebalanceIntent memory i2, bytes memory s2) = _signed(c - 60, c + 60, curatorPk);
        vm.startBroadcast(ownerPk);
        (bool ok2, MandateLib.Violation v2) = hook.executeIntent(i2, s2);
        vm.stopBroadcast();
        console2.log("  executed:", ok2, "violation code:", uint8(v2));
        console2.log("  quarantined:", hook.quarantined());
    }

    function _loosen() internal {
        MandateLib.Mandate memory m = hook.mandate();
        m.bandLower -= 30000;
        m.bandUpper += 30000;
        m.maxWidth = 30000;
        vm.startBroadcast(ownerPk);
        hook.proposeMandate(m);
        vm.stopBroadcast();
        console2.log("Owner proposes a LOOSER mandate -> queued; ETA:", hook.pendingMandateEta());
    }

    function _executeMandate() internal {
        vm.startBroadcast(ownerPk);
        hook.executeMandate();
        vm.stopBroadcast();
        console2.log(string.concat("Looser mandate executed after exit window, bandLower: ", vm.toString(hook.mandate().bandLower)));
    }

    /// @dev Local stand-in for the Reactive callback proxy: the owner EOA plays the proxy and delivers onShock with
    ///      a fixed "RSC" address, exercising the exact same callback contract + hook path as on testnet.
    function _sentinel() internal {
        address fakeRsc = address(0x5E471E1);
        vm.startBroadcast(ownerPk);
        MandateSentinelCallback cb = new MandateSentinelCallback(
            IPayable(payable(vm.addr(ownerPk))), fakeRsc, IMandateHookSentinel(address(hook))
        );
        hook.setSentinel(address(cb), true);
        cb.onShock(fakeRsc, _spotTick(), _spotTick() + 400);
        vm.stopBroadcast();
        console2.log("Reactive callback (local relay) delivered; freezeReason:", uint8(hook.freezeReason()));
    }

    function _crash() internal {
        vm.startBroadcast(ownerPk);
        router.swapExactTokensForTokens(
            (Currency.unwrap(key.currency0) == dep.readAddress(".weth") ? 9 ether : 27_000 ether)
                / (vm.envOr("CRASH_DIVISOR", uint256(1))),
            0, true, key, "", vm.addr(ownerPk), block.timestamp + 60
        );
        vm.stopBroadcast();
        console2.log(string.concat("Crash swap done, spot tick: ", vm.toString(_spotTick())));
    }

    function _checkpoint() internal {
        vm.startBroadcast(ownerPk);
        hook.checkpoint();
        vm.stopBroadcast();
    }

    function _exit() internal {
        address o = vm.addr(ownerPk);
        uint256 bal = hook.balanceOf(o);
        vm.startBroadcast(ownerPk);
        (uint256 a0, uint256 a1) = hook.withdraw(bal / 2, 0, 0, o);
        vm.stopBroadcast();
        console2.log("LP withdrew half while breaker active. amount0/amount1:", a0, a1);
    }

    function _spotTick() internal view returns (int24) {
        (, int24 t) = lens.spot(hook);
        return t;
    }

    function _status(string memory stage) internal view {
        MandateLens.VaultState memory st = lens.getVaultState(hook);
        console2.log(string.concat("---- status after ", stage));
        console2.log(string.concat("range [", vm.toString(st.tickLower), ", ", vm.toString(st.tickUpper), "]  spot ", vm.toString(st.spotTick), "  ema ", vm.toString(st.referenceTick)));
        console2.log(string.concat("liquidity ", vm.toString(st.positionLiquidity), "  nav/share ", vm.toString(st.navPerShare), "  hwm ", vm.toString(st.hwmNavPerShare)));
        console2.log(string.concat("strikes ", vm.toString(st.strikes), "  quarantined ", vm.toString(st.quarantined), "  drawdownTripped ", vm.toString(st.drawdownTripped), "  frozenUntil ", vm.toString(st.frozenUntil)));
        console2.log(string.concat("epoch rebalances ", vm.toString(st.epochRebalances), " shift ", vm.toString(st.epochShift), "  total rebalances ", vm.toString(st.totalRebalances), " violations ", vm.toString(st.totalViolations)));
    }
}
