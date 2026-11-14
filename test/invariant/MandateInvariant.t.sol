// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Test} from "forge-std/Test.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Constants} from "@uniswap/v4-core/test/utils/Constants.sol";
import {IUniswapV4Router04} from "hookmate/interfaces/router/IUniswapV4Router04.sol";

import {MandateTestBase} from "../utils/MandateTestBase.sol";
import {MandateHook} from "../../src/MandateHook.sol";
import {MandateLib} from "../../src/libraries/MandateLib.sol";

contract Handler is Test {
    MandateHook hook;
    IUniswapV4Router04 router;
    PoolKey key;
    uint256 curatorPk;
    address[3] lps;
    MockERC20 t0;
    MockERC20 t1;
    uint256 public withdrawFailures;
    uint256 public okDeposits;
    uint256 public okWithdraws;
    uint256 public okRebalances;
    uint256 public violations;

    constructor(MandateHook h, IUniswapV4Router04 r, PoolKey memory k, uint256 pk, address[3] memory l) {
        hook = h;
        router = r;
        key = k;
        curatorPk = pk;
        lps = l;
        t0 = MockERC20(Currency.unwrap(k.currency0));
        t1 = MockERC20(Currency.unwrap(k.currency1));
        t0.mint(address(this), 1e30);
        t1.mint(address(this), 1e30);
        t0.approve(address(r), type(uint256).max);
        t1.approve(address(r), type(uint256).max);
    }

    function deposit(uint256 who, uint256 a0, uint256 a1) external {
        address lp = lps[who % 3];
        a0 = bound(a0, 1e15, 1e22);
        a1 = bound(a1, 1e15, 1e22);
        vm.prank(lp);
        try hook.deposit(a0, a1, 0, lp) {
            okDeposits++;
        } catch {}
    }

    function withdraw(uint256 who, uint256 frac) external {
        address lp = lps[who % 3];
        uint256 bal = hook.balanceOf(lp);
        if (bal == 0) return;
        uint256 s = bound(frac, 1, bal);
        vm.prank(lp);
        try hook.withdraw(s, 0, 0, lp) {
            okWithdraws++;
        } catch {
            withdrawFailures++;
        }
    }

    function swap(bool zeroForOne, uint256 amt) external {
        amt = bound(amt, 1e12, 5e21);
        try router.swapExactTokensForTokens(amt, 0, zeroForOne, key, "", address(this), block.timestamp + 1) {} catch {}
    }

    function rebalance(int24 c, int24 w) external {
        c = int24(bound(c, -150, 150)) * 60;
        w = int24(bound(w, 5, 50)) * 60;
        MandateHook.RebalanceIntent memory i = MandateHook.RebalanceIntent(c - w, c + w, hook.intentNonce(), block.timestamp + 1);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(curatorPk, hook.intentDigest(i));
        try hook.executeIntent(i, abi.encodePacked(r, s, v)) returns (bool ok, MandateLib.Violation) {
            if (ok) okRebalances++;
            else violations++;
        } catch {}
    }

    function warp(uint256 dt) external {
        vm.warp(block.timestamp + bound(dt, 1, 6 hours));
    }
}

contract MandateInvariantTest is MandateTestBase {
    Handler handler;

    function setUp() public override {
        super.setUp();
        address carol = makeAddr("carol");
        _fund(carol, 1_000_000 ether);
        _deposit(alice, 100 ether, 100 ether);
        handler = new Handler(hook, swapRouter, key, curatorPk, [alice, bob, carol]);
        targetContract(address(handler));
    }

    function invariant_positionInsideBand() public view {
        MandateLib.Mandate memory m = hook.mandate();
        assertGe(hook.tickLower(), m.bandLower);
        assertLe(hook.tickUpper(), m.bandUpper);
    }

    function invariant_poolLiquidityMatchesAccounting() public view {
        assertEq(_poolPositionLiquidity(hook.tickLower(), hook.tickUpper()), hook.positionLiquidity());
    }

    function invariant_idleBacked() public view {
        assertGe(_bal0(address(hook)), hook.idle0());
        assertGe(_bal1(address(hook)), hook.idle1());
    }

    function invariant_withdrawNeverFails() public view {
        assertEq(handler.withdrawFailures(), 0);
    }

    function invariant_strikesBounded() public view {
        assertLe(hook.strikes(), hook.mandate().maxStrikes);
    }

    function afterInvariant() external view {
        // the campaign must actually exercise the system, not just revert
        assertGt(handler.okDeposits() + handler.okWithdraws() + handler.okRebalances(), 0);
    }

    function invariant_deadSharesLocked() public view {
        assertEq(hook.balanceOf(address(0xdEaD)), hook.MIN_SHARES());
    }
}
