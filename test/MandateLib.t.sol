// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Test} from "forge-std/Test.sol";
import {MandateLib} from "../src/libraries/MandateLib.sol";

contract MandateLibHarness {
    function validate(MandateLib.Mandate memory m, int24 s, uint32 w) external pure {
        MandateLib.validate(m, s, w);
    }
}

contract MandateLibTest is Test {
    MandateLibHarness h = new MandateLibHarness();

    function base() internal pure returns (MandateLib.Mandate memory m) {
        m = MandateLib.Mandate(-6000, 6000, 600, 4800, 1 days, 3, 3000, 200, 2000, 2, 2 days);
    }

    function test_validateOk() public view {
        h.validate(base(), 60, 1 hours);
    }

    function test_validateCodes() public {
        MandateLib.Mandate memory m;
        m = base(); m.bandLower = 6000;
        vm.expectRevert(abi.encodeWithSelector(MandateLib.InvalidMandate.selector, 1)); h.validate(m, 60, 1 hours);
        m = base(); m.bandUpper = 6001;
        vm.expectRevert(abi.encodeWithSelector(MandateLib.InvalidMandate.selector, 2)); h.validate(m, 60, 1 hours);
        m = base(); m.minWidth = 0;
        vm.expectRevert(abi.encodeWithSelector(MandateLib.InvalidMandate.selector, 3)); h.validate(m, 60, 1 hours);
        m = base(); m.maxWidth = 13000;
        vm.expectRevert(abi.encodeWithSelector(MandateLib.InvalidMandate.selector, 4)); h.validate(m, 60, 1 hours);
        m = base(); m.epochLength = 0;
        vm.expectRevert(abi.encodeWithSelector(MandateLib.InvalidMandate.selector, 5)); h.validate(m, 60, 1 hours);
        m = base(); m.maxDrawdownBps = 10_000;
        vm.expectRevert(abi.encodeWithSelector(MandateLib.InvalidMandate.selector, 6)); h.validate(m, 60, 1 hours);
        m = base(); m.maxStrikes = 0;
        vm.expectRevert(abi.encodeWithSelector(MandateLib.InvalidMandate.selector, 7)); h.validate(m, 60, 1 hours);
        m = base(); m.exitWindow = 1;
        vm.expectRevert(abi.encodeWithSelector(MandateLib.InvalidMandate.selector, 8)); h.validate(m, 60, 1 hours);
    }

    function test_isTighterReflexive() public pure {
        assertTrue(MandateLib.isTighter(base(), base()));
    }

    function test_eachLooseningDimensionDetected() public pure {
        MandateLib.Mandate memory o = base();
        MandateLib.Mandate memory n;
        n = base(); n.bandLower -= 60; assertFalse(MandateLib.isTighter(n, o));
        n = base(); n.bandUpper += 60; assertFalse(MandateLib.isTighter(n, o));
        n = base(); n.minWidth -= 60; assertFalse(MandateLib.isTighter(n, o));
        n = base(); n.maxWidth += 60; assertFalse(MandateLib.isTighter(n, o));
        n = base(); n.epochLength -= 1; assertFalse(MandateLib.isTighter(n, o));
        n = base(); n.maxRebalancesPerEpoch += 1; assertFalse(MandateLib.isTighter(n, o));
        n = base(); n.maxShiftPerEpoch += 1; assertFalse(MandateLib.isTighter(n, o));
        n = base(); n.maxOracleDeviation += 1; assertFalse(MandateLib.isTighter(n, o));
        n = base(); n.maxDrawdownBps += 1; assertFalse(MandateLib.isTighter(n, o));
        n = base(); n.maxStrikes += 1; assertFalse(MandateLib.isTighter(n, o));
        n = base(); n.exitWindow -= 1; assertFalse(MandateLib.isTighter(n, o));
    }

    function testFuzz_tighterIsTransitive(uint16 a, uint16 b) public pure {
        MandateLib.Mandate memory m1 = base();
        MandateLib.Mandate memory m2 = base();
        MandateLib.Mandate memory m3 = base();
        m2.maxDrawdownBps = uint16(bound(a, 1, 2000));
        m3.maxDrawdownBps = uint16(bound(b, 1, m2.maxDrawdownBps));
        assertTrue(MandateLib.isTighter(m2, m1));
        assertTrue(MandateLib.isTighter(m3, m2));
        assertTrue(MandateLib.isTighter(m3, m1));
    }

    function testFuzz_checkNoneImpliesInsideBand(int24 lo, int24 hi, uint16 er, uint32 es) public pure {
        lo = int24(bound(lo, -20000, 20000));
        hi = int24(bound(hi, -20000, 20000));
        MandateLib.Mandate memory m = base();
        MandateLib.Violation v = MandateLib.check(m, 60, lo, hi, -1200, 1200, uint16(bound(er, 0, 5)), uint32(bound(es, 0, 5000)));
        if (v == MandateLib.Violation.None) {
            assertGe(lo, m.bandLower);
            assertLe(hi, m.bandUpper);
            assertGe(hi - lo, m.minWidth);
            assertLe(hi - lo, m.maxWidth);
            assertEq(lo % 60, 0);
            assertEq(hi % 60, 0);
        }
    }

    function testFuzz_centreShiftSymmetric(int24 a, int24 b, int24 c, int24 d) public pure {
        a = int24(bound(a, -887000, 887000));
        b = int24(bound(b, -887000, 887000));
        c = int24(bound(c, -887000, 887000));
        d = int24(bound(d, -887000, 887000));
        assertEq(MandateLib.centreShift(a, b, c, d), MandateLib.centreShift(c, d, a, b));
    }
}
