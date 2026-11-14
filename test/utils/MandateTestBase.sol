// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {Position} from "@uniswap/v4-core/src/libraries/Position.sol";
import {Constants} from "@uniswap/v4-core/test/utils/Constants.sol";

import {BaseTest} from "./BaseTest.sol";
import {MandateHook} from "../../src/MandateHook.sol";
import {MandateLib} from "../../src/libraries/MandateLib.sol";

abstract contract MandateTestBase is BaseTest {
    using StateLibrary for *;

    Currency currency0;
    Currency currency1;
    PoolKey key;
    PoolId pid;
    MandateHook hook;

    uint256 curatorPk = 0xC0FFEE;
    address curator;
    uint256 attackerPk = 0xBAD;
    address keeper = makeAddr("keeper");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address sentinel = makeAddr("sentinel");

    int24 constant SPACING = 60;
    uint160 constant HOOK_FLAGS = uint160(
        Hooks.BEFORE_INITIALIZE_FLAG | Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG
            | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG | Hooks.AFTER_SWAP_FLAG
    );

    function defaultMandate() internal pure returns (MandateLib.Mandate memory m) {
        m = MandateLib.Mandate({
            bandLower: -6000,
            bandUpper: 6000,
            minWidth: 600,
            maxWidth: 4800,
            epochLength: 1 days,
            maxRebalancesPerEpoch: 3,
            maxShiftPerEpoch: 3000,
            maxOracleDeviation: 200,
            maxDrawdownBps: 2000,
            maxStrikes: 2,
            exitWindow: 2 days
        });
    }

    function defaultConfig() internal view returns (MandateHook.Config memory) {
        return MandateHook.Config({
            owner: address(this),
            curator: curator,
            minExitWindow: 1 hours,
            oracleWindow: 30 minutes,
            sentinelCooldown: 1 hours,
            quoteIsToken0: false,
            name: "Mandate Vault ETH/USDC",
            symbol: "mvETHUSDC"
        });
    }

    function setUp() public virtual {
        vm.warp(1_700_000_000);
        curator = vm.addr(curatorPk);
        deployArtifactsAndLabel();
        (currency0, currency1) = deployCurrencyPair();

        address target = address(HOOK_FLAGS ^ (0x4444 << 144));
        deployCodeTo("MandateHook.sol:MandateHook", abi.encode(poolManager, defaultConfig(), defaultMandate()), target);
        hook = MandateHook(target);
        vm.label(target, "MandateHook");

        key = PoolKey(currency0, currency1, 3000, SPACING, IHooks(address(hook)));
        pid = key.toId();
        poolManager.initialize(key, Constants.SQRT_PRICE_1_1);
        hook.setInitialRange(-1200, 1200);
        hook.setSentinel(sentinel, true);

        _fund(alice, 1_000_000 ether);
        _fund(bob, 1_000_000 ether);
    }

    // ------------------------------------------------------------ helpers
    function _fund(address who, uint256 amt) internal {
        MockERC20(Currency.unwrap(currency0)).mint(who, amt);
        MockERC20(Currency.unwrap(currency1)).mint(who, amt);
        vm.startPrank(who);
        MockERC20(Currency.unwrap(currency0)).approve(address(hook), type(uint256).max);
        MockERC20(Currency.unwrap(currency1)).approve(address(hook), type(uint256).max);
        vm.stopPrank();
    }

    function _bal0(address who) internal view returns (uint256) {
        return MockERC20(Currency.unwrap(currency0)).balanceOf(who);
    }

    function _bal1(address who) internal view returns (uint256) {
        return MockERC20(Currency.unwrap(currency1)).balanceOf(who);
    }

    function _deposit(address who, uint256 a0, uint256 a1) internal returns (uint256 shares) {
        vm.prank(who);
        (shares,,) = hook.deposit(a0, a1, 0, who);
    }

    function _swap(bool zeroForOne, uint256 amountIn) internal returns (BalanceDelta) {
        return swapRouter.swapExactTokensForTokens({
            amountIn: amountIn,
            amountOutMin: 0,
            zeroForOne: zeroForOne,
            poolKey: key,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp + 1
        });
    }

    function _intent(int24 lo, int24 hi) internal view returns (MandateHook.RebalanceIntent memory i) {
        i = MandateHook.RebalanceIntent({tickLower: lo, tickUpper: hi, nonce: hook.intentNonce(), deadline: block.timestamp + 1 hours});
    }

    function _sign(uint256 pk, MandateHook.RebalanceIntent memory i) internal view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, hook.intentDigest(i));
        return abi.encodePacked(r, s, v);
    }

    function _exec(int24 lo, int24 hi) internal returns (bool ok, MandateLib.Violation v) {
        MandateHook.RebalanceIntent memory i = _intent(lo, hi);
        bytes memory sig = _sign(curatorPk, i);
        vm.prank(keeper);
        return hook.executeIntent(i, sig);
    }

    function _spot() internal view returns (int24 tick) {
        (, tick,,) = poolManager.getSlot0(pid);
    }

    function _poolPositionLiquidity(int24 lo, int24 hi) internal view returns (uint128) {
        bytes32 posId = Position.calculatePositionKey(address(hook), lo, hi, bytes32(0));
        return poolManager.getPositionLiquidity(pid, posId);
    }
}
