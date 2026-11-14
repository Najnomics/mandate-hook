// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";

import {MandateHook} from "./MandateHook.sol";
import {MandateLib} from "./libraries/MandateLib.sol";

/// @title MandateLens
/// @notice Read-only aggregator for frontends and scripts (keeps the hook under the EIP-170 size limit).
contract MandateLens {
    using StateLibrary for IPoolManager;

    struct VaultState {
        bool poolBound;
        bool rangeSet;
        int24 tickLower;
        int24 tickUpper;
        uint128 positionLiquidity;
        uint256 idle0;
        uint256 idle1;
        uint256 totalShares;
        int24 spotTick;
        int24 referenceTick;
        uint160 sqrtPriceX96;
        uint256 navPerShare;
        uint256 hwmNavPerShare;
        address curator;
        uint256 nonce;
        uint16 strikes;
        bool quarantined;
        bool drawdownTripped;
        uint64 frozenUntil;
        uint8 freezeReason;
        uint64 epochStart;
        uint16 epochRebalances;
        uint32 epochShift;
        bool hasPendingMandate;
        uint64 pendingMandateEta;
        address pendingCurator;
        uint64 pendingCuratorEta;
        uint256 totalRebalances;
        uint256 totalViolations;
    }

    function epochView(MandateHook h) public view returns (uint64 start, uint16 rebalances, uint32 shift) {
        MandateLib.Mandate memory m = h.mandate();
        start = h.epochStart();
        if (block.timestamp >= uint256(start) + m.epochLength) return (uint64(block.timestamp), 0, 0);
        return (start, h.epochRebalances(), h.epochShift());
    }

    function spot(MandateHook h) public view returns (uint160 sqrtPriceX96, int24 tick) {
        (sqrtPriceX96, tick,,) = IPoolManager(address(h.poolManager())).getSlot0(h.poolId());
    }

    /// @notice Pre-flight a range exactly as `executeIntent` would (violation + oracle check).
    function previewIntent(MandateHook h, int24 lo, int24 hi)
        external
        view
        returns (MandateLib.Violation v, bool marketOk)
    {
        MandateLib.Mandate memory m = h.mandate();
        (, uint16 er, uint32 es) = epochView(h);
        (,,, int24 spacing,) = h.poolKey();
        v = MandateLib.check(m, spacing, lo, hi, h.tickLower(), h.tickUpper(), er, es);
        (, int24 t) = spot(h);
        int24 r = h.referenceTick();
        uint256 d = t >= r ? uint256(int256(t) - int256(r)) : uint256(int256(r) - int256(t));
        marketOk = d <= m.maxOracleDeviation;
    }

    function getVaultState(MandateHook h) external view returns (VaultState memory s) {
        s.poolBound = h.poolBound();
        s.rangeSet = h.rangeSet();
        s.tickLower = h.tickLower();
        s.tickUpper = h.tickUpper();
        s.positionLiquidity = h.positionLiquidity();
        s.idle0 = h.idle0();
        s.idle1 = h.idle1();
        s.totalShares = h.totalSupply();
        if (s.poolBound) {
            (s.sqrtPriceX96, s.spotTick) = spot(h);
            s.referenceTick = h.referenceTick();
            s.navPerShare = h.navPerShare();
        }
        s.hwmNavPerShare = h.hwmNavPerShare();
        s.curator = h.curator();
        s.nonce = h.intentNonce();
        s.strikes = h.strikes();
        s.quarantined = h.quarantined();
        s.drawdownTripped = h.drawdownTripped();
        s.frozenUntil = h.frozenUntil();
        s.freezeReason = uint8(h.freezeReason());
        (s.epochStart, s.epochRebalances, s.epochShift) = epochView(h);
        s.hasPendingMandate = h.hasPendingMandate();
        s.pendingMandateEta = h.pendingMandateEta();
        s.pendingCurator = h.pendingCurator();
        s.pendingCuratorEta = h.pendingCuratorEta();
        s.totalRebalances = h.totalRebalances();
        s.totalViolations = h.totalViolations();
    }
}
