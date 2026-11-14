// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Constants} from "@uniswap/v4-core/test/utils/Constants.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

import {EasyPosm} from "./utils/libraries/EasyPosm.sol";
import {MandateTestBase} from "./utils/MandateTestBase.sol";
import {MandateHook} from "../src/MandateHook.sol";
import {MandateLib} from "../src/libraries/MandateLib.sol";
import {MandateLens} from "../src/MandateLens.sol";

contract Mock1271 {
    bytes32 public approved;

    function approve(bytes32 h) external {
        approved = h;
    }

    function isValidSignature(bytes32 h, bytes memory) external view returns (bytes4) {
        return h == approved ? bytes4(0x1626ba7e) : bytes4(0xffffffff);
    }
}

interface MockToken {
    function transfer(address, uint256) external returns (bool);
}

contract MandateHookTest is MandateTestBase {
    using EasyPosm for IPositionManager;

    // ============================================================ setup / binding
    function test_permissionsMatchAddress() public view {
        Hooks.Permissions memory p = hook.getHookPermissions();
        assertTrue(p.beforeInitialize && p.afterInitialize && p.beforeAddLiquidity && p.beforeRemoveLiquidity && p.afterSwap);
        assertFalse(p.beforeSwap || p.afterSwapReturnDelta || p.beforeSwapReturnDelta);
        assertEq(uint160(address(hook)) & Hooks.ALL_HOOK_MASK, HOOK_FLAGS);
    }

    function test_poolBound() public view {
        assertTrue(hook.poolBound());
        assertEq(PoolId.unwrap(hook.poolId()), PoolId.unwrap(pid));
        assertEq(hook.referenceTick(), 0);
        assertTrue(hook.rangeSet());
    }

    function test_secondPoolReverts() public {
        PoolKey memory k2 = PoolKey(currency0, currency1, 500, 10, IHooks(address(hook)));
        vm.expectRevert();
        poolManager.initialize(k2, Constants.SQRT_PRICE_1_1);
    }

    function test_onlyOwnerCanInitialize() public {
        address target = address(HOOK_FLAGS ^ (0x5555 << 144));
        deployCodeTo("MandateHook.sol:MandateHook", abi.encode(poolManager, defaultConfig(), defaultMandate()), target);
        PoolKey memory k2 = PoolKey(currency0, currency1, 3000, SPACING, IHooks(target));
        vm.prank(alice);
        vm.expectRevert();
        poolManager.initialize(k2, Constants.SQRT_PRICE_1_1);
        poolManager.initialize(k2, Constants.SQRT_PRICE_1_1); // owner ok
        assertTrue(MandateHook(target).poolBound());
    }

    function test_invalidMandateRejectedAtInit() public {
        MandateLib.Mandate memory m = defaultMandate();
        m.bandLower = -6001; // not aligned to spacing 60
        address target = address(HOOK_FLAGS ^ (0x6666 << 144));
        deployCodeTo("MandateHook.sol:MandateHook", abi.encode(poolManager, defaultConfig(), m), target);
        PoolKey memory k2 = PoolKey(currency0, currency1, 3000, SPACING, IHooks(target));
        vm.expectRevert();
        poolManager.initialize(k2, Constants.SQRT_PRICE_1_1);
    }

    function test_exitWindowBelowFloorRejectedInConstructor() public {
        MandateLib.Mandate memory m = defaultMandate();
        m.exitWindow = 10 minutes;
        address target = address(HOOK_FLAGS ^ (0x7777 << 144));
        vm.expectRevert();
        deployCodeTo("MandateHook.sol:MandateHook", abi.encode(poolManager, defaultConfig(), m), target);
    }

    function externalMint() external {
        positionManager.mint(key, -600, 600, 1e18, type(uint256).max, type(uint256).max, address(this), block.timestamp, "");
    }

    function test_externalLiquidityBlocked() public {
        try this.externalMint() {
            fail();
        } catch (bytes memory err) {
            assertGt(err.length, 0);
        }
        assertEq(_poolPositionLiquidity(-600, 600), 0);
    }

    function test_setInitialRangeOffMandateReverts() public {
        vm.expectRevert(abi.encodeWithSelector(MandateHook.RangeOffMandate.selector, MandateLib.Violation.OutOfBand));
        hook.setInitialRange(-12000, 1200);
    }

    function test_setInitialRangeAfterDepositReverts() public {
        _deposit(alice, 100 ether, 100 ether);
        vm.expectRevert(MandateHook.RangeAlreadyFixed.selector);
        hook.setInitialRange(-600, 600);
    }

    function test_setInitialRangeOnlyOwner() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        hook.setInitialRange(-600, 600);
    }

    // ============================================================ deposit / withdraw
    function test_firstDeposit() public {
        uint256 b0 = _bal0(alice);
        uint256 b1 = _bal1(alice);
        vm.prank(alice);
        (uint256 shares, uint256 a0, uint256 a1) = hook.deposit(100 ether, 100 ether, 0, alice);
        assertGt(shares, 0);
        assertEq(hook.balanceOf(alice), shares);
        assertEq(hook.balanceOf(address(0xdEaD)), hook.MIN_SHARES());
        assertEq(b0 - _bal0(alice), a0);
        assertEq(b1 - _bal1(alice), a1);
        assertLe(a0, 100 ether);
        assertApproxEqRel(a0, 100 ether, 0.001e18);
        assertEq(_poolPositionLiquidity(-1200, 1200), hook.positionLiquidity());
        assertGt(hook.hwmNavPerShare(), 0);
    }

    function test_secondDepositProRata() public {
        uint256 s1 = _deposit(alice, 100 ether, 100 ether);
        uint256 s2 = _deposit(bob, 50 ether, 50 ether);
        assertApproxEqRel(s2 * 2, s1, 0.001e18);
    }

    function test_depositRespectsLimitingSide() public {
        _deposit(alice, 100 ether, 100 ether);
        vm.prank(bob);
        (, uint256 a0, uint256 a1) = hook.deposit(10 ether, 1000 ether, 0, bob);
        assertLe(a0, 10 ether);
        assertLe(a1, 10.01 ether); // pro-rata, not the whole max1
    }

    function test_depositMinSharesSlippage() public {
        vm.prank(alice);
        vm.expectRevert(MandateHook.Slippage.selector);
        hook.deposit(1 ether, 1 ether, type(uint256).max, alice);
    }

    function test_depositTooSmallReverts() public {
        vm.prank(alice);
        vm.expectRevert();
        hook.deposit(10, 10, 0, alice);
    }

    function test_withdrawRoundTripNoProfit() public {
        _deposit(alice, 100 ether, 100 ether);
        uint256 b0 = _bal0(bob);
        uint256 b1 = _bal1(bob);
        uint256 s = _deposit(bob, 40 ether, 40 ether);
        vm.prank(bob);
        hook.withdraw(s, 0, 0, bob);
        assertLe(_bal0(bob), b0);
        assertLe(_bal1(bob), b1);
        assertApproxEqAbs(_bal0(bob), b0, 10);
        assertApproxEqAbs(_bal1(bob), b1, 10);
    }

    function test_withdrawZeroReverts() public {
        vm.expectRevert(MandateHook.ZeroShares.selector);
        hook.withdraw(0, 0, 0, alice);
    }

    function test_withdrawMinSlippage() public {
        uint256 s = _deposit(alice, 10 ether, 10 ether);
        vm.prank(alice);
        vm.expectRevert(MandateHook.Slippage.selector);
        hook.withdraw(s, 100 ether, 0, alice);
    }

    function test_withdrawMoreThanBalanceReverts() public {
        uint256 s = _deposit(alice, 10 ether, 10 ether);
        vm.prank(bob);
        vm.expectRevert();
        hook.withdraw(s, 0, 0, bob);
    }

    function test_feesAccrueToLPs() public {
        uint256 s = _deposit(alice, 100 ether, 100 ether);
        for (uint256 i; i < 5; i++) {
            _swap(true, 5 ether);
            _swap(false, 5 ether);
        }
        vm.prank(alice);
        (uint256 a0, uint256 a1) = hook.withdraw(s, 0, 0, alice);
        // ~0.3% fee on 50 ether of volume = ~0.15 ether earned on top of ~200 ether principal
        assertGt(a0 + a1, 200.1 ether);
    }

    function test_noFeeSniping() public {
        _deposit(alice, 100 ether, 100 ether);
        for (uint256 i; i < 5; i++) {
            _swap(true, 5 ether);
            _swap(false, 5 ether);
        }
        uint256 b0 = _bal0(bob);
        uint256 b1 = _bal1(bob);
        uint256 s = _deposit(bob, 100 ether, 100 ether);
        vm.prank(bob);
        hook.withdraw(s, 0, 0, bob);
        assertLe(_bal0(bob) + _bal1(bob), b0 + b1);
    }

    function test_donationDoesNotInflateShares() public {
        _deposit(alice, 100 ether, 100 ether);
        uint256 navBefore = hook.navPerShare();
        vm.prank(bob);
        MockToken(Currency.unwrap(currency0)).transfer(address(hook), 50 ether);
        assertEq(hook.navPerShare(), navBefore);
        uint256 s = _deposit(bob, 10 ether, 10 ether);
        assertGt(s, 0);
        assertApproxEqRel(hook.navPerShare(), navBefore, 1e9);
    }

    // ============================================================ signed rebalances
    function test_rebalanceBySignedIntent() public {
        _deposit(alice, 100 ether, 100 ether);
        uint128 before = hook.positionLiquidity();
        (bool ok, MandateLib.Violation v) = _exec(-600, 1800);
        assertTrue(ok);
        assertEq(uint8(v), 0);
        assertEq(hook.tickLower(), -600);
        assertEq(hook.tickUpper(), 1800);
        assertEq(_poolPositionLiquidity(-1200, 1200), 0);
        assertEq(_poolPositionLiquidity(-600, 1800), hook.positionLiquidity());
        assertGt(hook.positionLiquidity(), 0);
        assertTrue(hook.positionLiquidity() != before);
        assertEq(hook.intentNonce(), 1);
        assertEq(hook.epochRebalances(), 1);
        assertEq(hook.epochShift(), 600);
        assertEq(hook.totalRebalances(), 1);
    }

    function test_rebalancePreservesValue() public {
        uint256 s = _deposit(alice, 100 ether, 100 ether);
        uint256 v0 = hook.totalValue();
        _exec(-1800, 600);
        uint256 v1 = hook.totalValue();
        assertApproxEqRel(v1, v0, 0.0001e18);
        vm.prank(alice);
        (uint256 a0, uint256 a1) = hook.withdraw(s, 0, 0, alice);
        assertApproxEqRel(a0 + a1, 200 ether, 0.001e18);
    }

    function test_curatorCanSubmitWithoutSignature() public {
        _deposit(alice, 10 ether, 10 ether);
        MandateHook.RebalanceIntent memory i = _intent(-600, 600);
        vm.prank(curator);
        (bool ok,) = hook.executeIntent(i, "");
        assertTrue(ok);
    }

    function test_emptySigFromNonCuratorReverts() public {
        MandateHook.RebalanceIntent memory i = _intent(-600, 600);
        vm.prank(keeper);
        vm.expectRevert();
        hook.executeIntent(i, "");
    }

    function test_invalidSigNoStrike() public {
        MandateHook.RebalanceIntent memory i = _intent(-6000, -3600);
        bytes memory sig = _sign(attackerPk, i);
        vm.expectRevert(MandateHook.InvalidSignature.selector);
        hook.executeIntent(i, sig);
        assertEq(hook.strikes(), 0);
        assertEq(hook.intentNonce(), 0);
    }

    function test_replayReverts() public {
        _deposit(alice, 10 ether, 10 ether);
        MandateHook.RebalanceIntent memory i = _intent(-600, 600);
        bytes memory sig = _sign(curatorPk, i);
        hook.executeIntent(i, sig);
        vm.expectRevert(abi.encodeWithSelector(MandateHook.BadNonce.selector, 1, 0));
        hook.executeIntent(i, sig);
    }

    function test_expiredReverts() public {
        MandateHook.RebalanceIntent memory i = _intent(-600, 600);
        bytes memory sig = _sign(curatorPk, i);
        vm.warp(i.deadline + 1);
        vm.expectRevert(MandateHook.Expired.selector);
        hook.executeIntent(i, sig);
    }

    function test_tamperedIntentReverts() public {
        MandateHook.RebalanceIntent memory i = _intent(-600, 600);
        bytes memory sig = _sign(curatorPk, i);
        i.tickLower = -6000;
        vm.expectRevert(MandateHook.InvalidSignature.selector);
        hook.executeIntent(i, sig);
    }

    function test_eip7702DelegatedCuratorStillSigns() public {
        // A curator EOA that has an EIP-7702 delegation has code; pure ERC-1271 dispatch would reject its ECDSA sig.
        vm.etch(curator, address(new Mock1271()).code);
        _deposit(alice, 10 ether, 10 ether);
        (bool ok,) = _exec(-600, 600);
        assertTrue(ok);
    }

    function test_erc1271ContractCurator() public {
        Mock1271 safe = new Mock1271();
        hook.proposeCurator(address(safe));
        vm.warp(block.timestamp + 2 days);
        hook.acceptCurator();
        _deposit(alice, 10 ether, 10 ether);
        MandateHook.RebalanceIntent memory i = _intent(-600, 600);
        safe.approve(hook.intentDigest(i));
        (bool ok,) = hook.executeIntent(i, hex"01");
        assertTrue(ok);
        MandateHook.RebalanceIntent memory j = _intent(-660, 600);
        vm.expectRevert(MandateHook.InvalidSignature.selector);
        hook.executeIntent(j, hex"01");
    }

    function test_crossVaultReplayFails() public {
        address target = address(HOOK_FLAGS ^ (0x8888 << 144));
        deployCodeTo("MandateHook.sol:MandateHook", abi.encode(poolManager, defaultConfig(), defaultMandate()), target);
        MandateHook.RebalanceIntent memory i = _intent(-600, 600);
        assertTrue(MandateHook(target).intentDigest(i) != hook.intentDigest(i));
    }

    // ============================================================ red team: stolen key
    function test_redteam_outOfBandIsStrike() public {
        _deposit(alice, 100 ether, 100 ether);
        (bool ok, MandateLib.Violation v) = _exec(-12000, -9000);
        assertFalse(ok);
        assertEq(uint8(v), uint8(MandateLib.Violation.OutOfBand));
        assertEq(hook.strikes(), 1);
        assertEq(hook.intentNonce(), 1);
        assertEq(hook.tickLower(), -1200);
        assertEq(hook.totalViolations(), 1);
    }

    function test_redteam_tooWide() public {
        _deposit(alice, 10 ether, 10 ether);
        (, MandateLib.Violation v) = _exec(-6000, 6000);
        assertEq(uint8(v), uint8(MandateLib.Violation.BadWidth));
    }

    function test_redteam_tooNarrow() public {
        _deposit(alice, 10 ether, 10 ether);
        (, MandateLib.Violation v) = _exec(-60, 60);
        assertEq(uint8(v), uint8(MandateLib.Violation.BadWidth));
    }

    function test_redteam_misaligned() public {
        _deposit(alice, 10 ether, 10 ether);
        (, MandateLib.Violation v) = _exec(-601, 600);
        assertEq(uint8(v), uint8(MandateLib.Violation.BadRange));
    }

    function test_redteam_invertedRange() public {
        _deposit(alice, 10 ether, 10 ether);
        (, MandateLib.Violation v) = _exec(600, -600);
        assertEq(uint8(v), uint8(MandateLib.Violation.BadRange));
    }

    function test_redteam_churnHitsCountBudget() public {
        _deposit(alice, 10 ether, 10 ether);
        _exec(-1140, 1260);
        _exec(-1200, 1200);
        _exec(-1140, 1260);
        (bool ok, MandateLib.Violation v) = _exec(-1200, 1200);
        assertFalse(ok);
        assertEq(uint8(v), uint8(MandateLib.Violation.TurnoverCount));
    }

    function test_redteam_shiftBudget() public {
        _deposit(alice, 10 ether, 10 ether);
        (bool ok1,) = _exec(-3000, 600); // centre -1200 => shift 1200
        assertTrue(ok1);
        (bool ok2, MandateLib.Violation v) = _exec(1200, 4800); // centre 3000 => shift 4200 > remaining 1800
        assertFalse(ok2);
        assertEq(uint8(v), uint8(MandateLib.Violation.TurnoverShift));
    }

    function test_redteam_quarantineAfterMaxStrikes() public {
        _deposit(alice, 100 ether, 100 ether);
        _exec(-12000, -9000);
        vm.expectEmit(true, false, false, true, address(hook));
        emit MandateHook.CuratorQuarantined(curator, 2);
        _exec(-60, 60);
        assertTrue(hook.quarantined());
        MandateHook.RebalanceIntent memory i = _intent(-600, 600);
        bytes memory sig = _sign(curatorPk, i);
        vm.expectRevert(MandateHook.CuratorIsQuarantined.selector);
        hook.executeIntent(i, sig);
        uint256 s = hook.balanceOf(alice);
        vm.prank(alice);
        (uint256 a0, uint256 a1) = hook.withdraw(s, 0, 0, alice);
        assertApproxEqRel(a0 + a1, 200 ether, 0.001e18);
    }

    function test_redteam_curatorCannotWithdrawOrGovern() public {
        _deposit(alice, 10 ether, 10 ether);
        vm.startPrank(curator);
        vm.expectRevert();
        hook.withdraw(1, 0, 0, curator);
        vm.expectRevert();
        hook.proposeMandate(defaultMandate());
        vm.expectRevert();
        hook.setSentinel(curator, true);
        vm.expectRevert();
        hook.resetBreaker();
        vm.stopPrank();
    }

    // ============================================================ epochs
    function test_epochRollResetsBudget() public {
        _deposit(alice, 10 ether, 10 ether);
        _exec(-1140, 1260);
        _exec(-1200, 1200);
        _exec(-1140, 1260);
        vm.warp(block.timestamp + 1 days);
        (bool ok,) = _exec(-1200, 1200);
        assertTrue(ok);
        assertEq(hook.epochRebalances(), 1);
    }

    function test_previewIntentMatches() public {
        _deposit(alice, 10 ether, 10 ether);
        MandateLens lens = new MandateLens();
        (MandateLib.Violation v, bool mOk) = lens.previewIntent(hook, -12000, 0);
        assertEq(uint8(v), uint8(MandateLib.Violation.OutOfBand));
        assertTrue(mOk);
        (v,) = lens.previewIntent(hook, -600, 600);
        _swap(true, 30 ether);
        (, mOk) = lens.previewIntent(hook, -600, 600);
        assertFalse(mOk);
        assertEq(uint8(v), 0);
    }

    // ============================================================ oracle
    function test_emaIgnoresSameBlockMove() public {
        _deposit(alice, 100 ether, 100 ether);
        _swap(true, 30 ether);
        assertLt(_spot(), -200);
        assertEq(hook.referenceTick(), 0);
    }

    function test_emaConvergesAfterWindow() public {
        _deposit(alice, 100 ether, 100 ether);
        _swap(true, 30 ether);
        int24 spot = _spot();
        vm.warp(block.timestamp + 15 minutes);
        int24 half = hook.referenceTick();
        assertLt(half, 0);
        assertGt(half, spot);
        vm.warp(block.timestamp + 30 minutes);
        assertEq(hook.referenceTick(), spot);
    }

    function test_oracleDeviationBlocksRebalance() public {
        _deposit(alice, 100 ether, 100 ether);
        _swap(true, 30 ether);
        MandateHook.RebalanceIntent memory i = _intent(-1800, 600);
        bytes memory sig = _sign(curatorPk, i);
        vm.expectRevert(abi.encodeWithSelector(MandateHook.MarketUnstable.selector, _spot(), int24(0)));
        hook.executeIntent(i, sig);
        assertEq(hook.strikes(), 0);
        vm.warp(block.timestamp + 31 minutes);
        (bool ok,) = hook.executeIntent(i, sig);
        assertTrue(ok);
    }

    // ============================================================ governance
    function test_tighterMandateImmediate() public {
        MandateLib.Mandate memory m = defaultMandate();
        m.bandLower = -3000;
        m.maxRebalancesPerEpoch = 1;
        hook.proposeMandate(m);
        assertEq(hook.mandate().bandLower, -3000);
        assertFalse(hook.hasPendingMandate());
    }

    function test_looserMandateTimelocked() public {
        MandateLib.Mandate memory m = defaultMandate();
        m.bandLower = -60000;
        hook.proposeMandate(m);
        assertTrue(hook.hasPendingMandate());
        assertEq(hook.mandate().bandLower, -6000);
        uint64 eta = hook.pendingMandateEta();
        assertEq(eta, block.timestamp + 2 days);
        vm.expectRevert(abi.encodeWithSelector(MandateHook.TimelockActive.selector, eta));
        hook.executeMandate();
        vm.warp(eta);
        vm.prank(keeper);
        hook.executeMandate();
        assertEq(hook.mandate().bandLower, -60000);
    }

    function test_cancelPendingMandate() public {
        MandateLib.Mandate memory m = defaultMandate();
        m.maxDrawdownBps = 5000;
        hook.proposeMandate(m);
        hook.cancelMandate();
        assertFalse(hook.hasPendingMandate());
        vm.expectRevert(MandateHook.NothingPending.selector);
        hook.executeMandate();
    }

    function test_lpCanExitDuringPendingLoosening() public {
        uint256 s = _deposit(alice, 50 ether, 50 ether);
        MandateLib.Mandate memory m = defaultMandate();
        m.maxWidth = 12000;
        m.bandLower = -60000;
        m.bandUpper = 60000;
        hook.proposeMandate(m);
        vm.warp(block.timestamp + 1 days);
        vm.prank(alice);
        hook.withdraw(s, 0, 0, alice);
        assertEq(hook.balanceOf(alice), 0);
    }

    function test_proposeInvalidMandateReverts() public {
        MandateLib.Mandate memory m = defaultMandate();
        m.exitWindow = 1 minutes;
        vm.expectRevert(abi.encodeWithSelector(MandateLib.InvalidMandate.selector, 8));
        hook.proposeMandate(m);
    }

    function test_tighteningStrikesQuarantinesImmediately() public {
        _deposit(alice, 10 ether, 10 ether);
        _exec(-12000, -9000);
        MandateLib.Mandate memory m = defaultMandate();
        m.maxStrikes = 1;
        hook.proposeMandate(m);
        assertTrue(hook.quarantined());
    }

    function test_revokeCuratorInstant() public {
        hook.revokeCurator();
        assertEq(hook.curator(), address(0));
        MandateHook.RebalanceIntent memory i = _intent(-600, 600);
        bytes memory sig = _sign(curatorPk, i);
        vm.expectRevert(MandateHook.NoCurator.selector);
        hook.executeIntent(i, sig);
    }

    function test_newCuratorTimelockedAndClearsQuarantine() public {
        _deposit(alice, 10 ether, 10 ether);
        _exec(-12000, -9000);
        _exec(-12000, -9000);
        assertTrue(hook.quarantined());
        uint256 newPk = 0xBEEF;
        hook.proposeCurator(vm.addr(newPk));
        vm.expectRevert();
        hook.acceptCurator();
        vm.warp(block.timestamp + 2 days);
        hook.acceptCurator();
        assertEq(hook.curator(), vm.addr(newPk));
        assertFalse(hook.quarantined());
        assertEq(hook.strikes(), 0);
        curatorPk = newPk;
        (bool ok,) = _exec(-600, 600);
        assertTrue(ok);
    }

    function test_cancelCurator() public {
        hook.proposeCurator(bob);
        hook.cancelCurator();
        vm.expectRevert(MandateHook.NothingPending.selector);
        hook.acceptCurator();
    }

    function test_proposeZeroCuratorReverts() public {
        vm.expectRevert(MandateHook.InvalidAddress.selector);
        hook.proposeCurator(address(0));
    }

    // ============================================================ breakers
    function test_sentinelTripFreezes() public {
        _deposit(alice, 10 ether, 10 ether);
        vm.prank(sentinel);
        hook.sentinelTrip(1);
        assertEq(uint8(hook.freezeReason()), uint8(MandateHook.FreezeReason.Sentinel));
        MandateHook.RebalanceIntent memory i = _intent(-600, 600);
        bytes memory sig = _sign(curatorPk, i);
        vm.expectRevert(abi.encodeWithSelector(MandateHook.Frozen.selector, MandateHook.FreezeReason.Sentinel));
        hook.executeIntent(i, sig);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(MandateHook.Frozen.selector, MandateHook.FreezeReason.Sentinel));
        hook.deposit(1 ether, 1 ether, 0, bob);
        uint256 s = hook.balanceOf(alice);
        vm.prank(alice);
        hook.withdraw(s, 0, 0, alice);
    }

    function test_sentinelCooldownExpires() public {
        _deposit(alice, 10 ether, 10 ether);
        vm.prank(sentinel);
        hook.sentinelTrip(1);
        vm.warp(block.timestamp + 1 hours);
        (bool ok,) = _exec(-600, 600);
        assertTrue(ok);
    }

    function test_nonSentinelCannotTrip() public {
        vm.prank(alice);
        vm.expectRevert(MandateHook.NotSentinel.selector);
        hook.sentinelTrip(1);
    }

    function test_removeSentinel() public {
        hook.setSentinel(sentinel, false);
        vm.prank(sentinel);
        vm.expectRevert(MandateHook.NotSentinel.selector);
        hook.sentinelTrip(1);
    }

    function test_drawdownBreaker() public {
        MandateLib.Mandate memory m = defaultMandate();
        m.maxDrawdownBps = 400; // tightening => immediate
        hook.proposeMandate(m);
        _deposit(alice, 100 ether, 100 ether);
        uint256 hwm = hook.hwmNavPerShare();
        _swap(true, 80 ether);
        vm.warp(block.timestamp + 1 hours);
        _swap(true, 1);
        vm.warp(block.timestamp + 1 hours);
        uint256 nav = hook.checkpoint();
        assertLt(nav, hwm * 9600 / 10000);
        assertTrue(hook.drawdownTripped());
        assertEq(uint8(hook.freezeReason()), uint8(MandateHook.FreezeReason.Drawdown));
        MandateHook.RebalanceIntent memory i = _intent(-6000, -1200);
        bytes memory sig = _sign(curatorPk, i);
        vm.expectRevert(abi.encodeWithSelector(MandateHook.Frozen.selector, MandateHook.FreezeReason.Drawdown));
        hook.executeIntent(i, sig);
        uint256 s = hook.balanceOf(alice);
        vm.prank(alice);
        hook.withdraw(s / 2, 0, 0, alice);
        hook.resetBreaker();
        assertFalse(hook.drawdownTripped());
        assertEq(hook.hwmNavPerShare(), hook.navPerShare());
    }

    // Regression (judge walkthrough): with WETH as token1 the NAV was always measured in token1, so a WETH crash
    // made the vault look *richer* and the drawdown breaker could never trip. The numeraire is now configurable.
    function _redeployWithQuote(bool quoteIsToken0) internal {
        MandateHook.Config memory cfg = defaultConfig();
        cfg.quoteIsToken0 = quoteIsToken0;
        address target = address(HOOK_FLAGS ^ ((quoteIsToken0 ? 0x5550 : 0x5551) << 144));
        deployCodeTo("MandateHook.sol:MandateHook", abi.encode(poolManager, cfg, defaultMandate()), target);
        hook = MandateHook(target);
        key = PoolKey(currency0, currency1, 3000, SPACING, IHooks(address(hook)));
        pid = key.toId();
        poolManager.initialize(key, Constants.SQRT_PRICE_1_1);
        hook.setInitialRange(-1200, 1200);
        _fund(alice, 1_000 ether);
        MandateLib.Mandate memory m = defaultMandate();
        m.maxDrawdownBps = 400;
        hook.proposeMandate(m);
    }

    function _crashToken1() internal returns (uint256 hwm, uint256 nav) {
        _deposit(alice, 100 ether, 100 ether);
        hwm = hook.hwmNavPerShare();
        _swap(false, 80 ether); // dump token1 into the pool: token1 price falls
        vm.warp(block.timestamp + 1 hours);
        _swap(false, 1);
        vm.warp(block.timestamp + 1 hours);
        nav = hook.checkpoint();
    }

    function test_regression_token1CrashTripsWhenQuoteIsToken0() public {
        _redeployWithQuote(true);
        assertTrue(hook.quoteIsToken0());
        (uint256 hwm, uint256 nav) = _crashToken1();
        assertLt(nav, hwm * 9600 / 10000);
        assertTrue(hook.drawdownTripped());
        assertEq(uint8(hook.freezeReason()), uint8(MandateHook.FreezeReason.Drawdown));
    }

    function test_regression_token1CrashLooksLikeGainInToken1Numeraire() public {
        _redeployWithQuote(false);
        (uint256 hwm, uint256 nav) = _crashToken1();
        assertGe(nav, hwm); // documents why the numeraire must be the quote asset
        assertFalse(hook.drawdownTripped());
    }

    function test_quoteIsToken0NavMatchesToken1NavAtParity() public {
        _redeployWithQuote(true);
        _deposit(alice, 100 ether, 100 ether);
        assertApproxEqRel(hook.totalValue(), 200 ether, 0.001e18); // price 1:1 → same value in either numeraire
    }

    function test_hwmRatchetsUp() public {
        _deposit(alice, 100 ether, 100 ether);
        uint256 hwm0 = hook.hwmNavPerShare();
        _swap(false, 20 ether);
        vm.warp(block.timestamp + 1 hours);
        _swap(false, 1);
        vm.warp(block.timestamp + 1 hours);
        hook.checkpoint();
        assertGt(hook.hwmNavPerShare(), hwm0);
        assertFalse(hook.drawdownTripped());
    }

    function test_checkpointEmptyVault() public {
        assertEq(hook.checkpoint(), 0);
    }

    function test_vaultStateView() public {
        _deposit(alice, 10 ether, 10 ether);
        MandateLens lens = new MandateLens();
        MandateLens.VaultState memory s = lens.getVaultState(hook);
        assertEq(s.tickLower, -1200);
        assertEq(s.curator, curator);
        assertGt(s.totalShares, 0);
        assertGt(s.navPerShare, 0);
        assertEq(s.referenceTick, 0);
        (uint64 es,,) = lens.epochView(hook);
        assertEq(es, s.epochStart);
    }

    function test_unlockCallbackOnlyPoolManager() public {
        vm.expectRevert();
        hook.unlockCallback(abi.encode(MandateHook.Action.Rebalance, abi.encode(int24(-600), int24(600))));
    }
}
