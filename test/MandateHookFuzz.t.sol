// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {MandateTestBase} from "./utils/MandateTestBase.sol";
import {MandateHook} from "../src/MandateHook.sol";
import {MandateLib} from "../src/libraries/MandateLib.sol";

contract MandateHookFuzzTest is MandateTestBase {
    function testFuzz_depositWithdrawNoProfit(uint256 a0, uint256 a1, uint256 b0, uint256 b1) public {
        a0 = bound(a0, 1e12, 1e24);
        a1 = bound(a1, 1e12, 1e24);
        b0 = bound(b0, 1e12, 1e24);
        b1 = bound(b1, 1e12, 1e24);
        _deposit(alice, a0, a1);
        uint256 x0 = _bal0(bob);
        uint256 x1 = _bal1(bob);
        vm.prank(bob);
        try hook.deposit(b0, b1, 0, bob) returns (uint256 s, uint256, uint256) {
            vm.prank(bob);
            hook.withdraw(s, 0, 0, bob);
            assertLe(_bal0(bob), x0);
            assertLe(_bal1(bob), x1);
        } catch {}
    }

    function testFuzz_intentNeverLeavesBand(int24 lo, int24 hi) public {
        _deposit(alice, 50 ether, 50 ether);
        lo = int24(bound(lo, -20000, 20000)) / 60 * 60;
        hi = int24(bound(hi, -20000, 20000)) / 60 * 60;
        (bool ok,) = _exec(lo, hi);
        MandateLib.Mandate memory m = hook.mandate();
        assertGe(hook.tickLower(), m.bandLower);
        assertLe(hook.tickUpper(), m.bandUpper);
        if (ok) {
            assertEq(hook.tickLower(), lo);
            assertEq(_poolPositionLiquidity(lo, hi), hook.positionLiquidity());
        } else {
            assertEq(hook.strikes(), 1);
        }
    }

    function testFuzz_turnoverBudget(int24[6] memory centres) public {
        _deposit(alice, 50 ether, 50 ether);
        MandateLib.Mandate memory m = hook.mandate();
        for (uint256 i; i < centres.length; i++) {
            int24 c = int24(bound(centres[i], -40, 40)) * 60; // centre in [-2400, 2400]
            if (hook.quarantined()) break;
            _exec(c - 1200, c + 1200);
            assertLe(hook.epochRebalances(), m.maxRebalancesPerEpoch);
            assertLe(hook.epochShift(), m.maxShiftPerEpoch);
        }
    }

    function testFuzz_strikesNeverExceedMax(uint8 n) public {
        _deposit(alice, 10 ether, 10 ether);
        n = uint8(bound(n, 1, 6));
        for (uint256 i; i < n; i++) {
            if (hook.quarantined()) break;
            _exec(-12000, -9000);
        }
        assertLe(hook.strikes(), hook.mandate().maxStrikes);
    }

    function testFuzz_valueConservedAcrossRebalance(int24 c) public {
        uint256 s = _deposit(alice, 100 ether, 100 ether);
        c = int24(bound(c, -20, 20)) * 60;
        _exec(c - 1200, c + 1200);
        vm.prank(alice);
        (uint256 a0, uint256 a1) = hook.withdraw(s, 0, 0, alice);
        assertApproxEqRel(a0 + a1, 200 ether, 0.001e18);
        assertLe(a0 + a1, 200 ether);
    }
}
