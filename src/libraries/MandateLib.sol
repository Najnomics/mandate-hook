// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title MandateLib
/// @notice Pure investment-policy checks for curated liquidity. A Mandate bounds what a curator key can do.
library MandateLib {
    struct Mandate {
        int24 bandLower; // lowest tick the position may touch
        int24 bandUpper; // highest tick the position may touch
        int24 minWidth; // min tickUpper - tickLower
        int24 maxWidth; // max tickUpper - tickLower
        uint32 epochLength; // seconds per turnover epoch
        uint16 maxRebalancesPerEpoch;
        uint24 maxShiftPerEpoch; // sum of |centre move| (ticks) per epoch
        uint24 maxOracleDeviation; // |spot - EMA| allowed at execution (ticks)
        uint16 maxDrawdownBps; // NAV/share drawdown vs HWM that trips the breaker
        uint16 maxStrikes; // signed off-mandate intents before quarantine
        uint32 exitWindow; // notice period for loosening changes (seconds)
    }

    enum Violation {
        None,
        BadRange, // lower >= upper or not aligned to tick spacing
        OutOfBand,
        BadWidth,
        TurnoverCount,
        TurnoverShift
    }

    error InvalidMandate(uint8 code);

    uint16 internal constant BPS = 10_000;

    /// @notice Validate a mandate is internally consistent for a pool with `tickSpacing`.
    function validate(Mandate memory m, int24 tickSpacing, uint32 minExitWindow) internal pure {
        if (m.bandLower >= m.bandUpper) revert InvalidMandate(1);
        if (m.bandLower % tickSpacing != 0 || m.bandUpper % tickSpacing != 0) revert InvalidMandate(2);
        if (m.minWidth <= 0 || m.minWidth > m.maxWidth) revert InvalidMandate(3);
        if (m.maxWidth > m.bandUpper - m.bandLower) revert InvalidMandate(4);
        if (m.epochLength == 0) revert InvalidMandate(5);
        if (m.maxDrawdownBps == 0 || m.maxDrawdownBps >= BPS) revert InvalidMandate(6);
        if (m.maxStrikes == 0) revert InvalidMandate(7);
        if (m.exitWindow < minExitWindow) revert InvalidMandate(8);
    }

    /// @notice Check a proposed range against the mandate and the epoch turnover already used.
    /// @param epochRebalances rebalances already executed this epoch
    /// @param epochShift centre shift (ticks) already used this epoch
    /// @param oldLower current position lower tick
    /// @param oldUpper current position upper tick
    function check(
        Mandate memory m,
        int24 tickSpacing,
        int24 lower,
        int24 upper,
        int24 oldLower,
        int24 oldUpper,
        uint16 epochRebalances,
        uint32 epochShift
    ) internal pure returns (Violation) {
        if (lower >= upper || lower % tickSpacing != 0 || upper % tickSpacing != 0) return Violation.BadRange;
        if (lower < m.bandLower || upper > m.bandUpper) return Violation.OutOfBand;
        int24 width = upper - lower;
        if (width < m.minWidth || width > m.maxWidth) return Violation.BadWidth;
        if (uint256(epochRebalances) + 1 > m.maxRebalancesPerEpoch) return Violation.TurnoverCount;
        if (uint256(epochShift) + centreShift(lower, upper, oldLower, oldUpper) > m.maxShiftPerEpoch) {
            return Violation.TurnoverShift;
        }
        return Violation.None;
    }

    /// @notice |new centre - old centre| in ticks (centre = floor((lo+hi)/2)).
    function centreShift(int24 lower, int24 upper, int24 oldLower, int24 oldUpper) internal pure returns (uint256) {
        int256 c = (int256(lower) + int256(upper)) / 2;
        int256 o = (int256(oldLower) + int256(oldUpper)) / 2;
        return c >= o ? uint256(c - o) : uint256(o - c);
    }

    /// @notice True if `n` is at least as strict as `o` on every dimension (so it can apply without a timelock).
    function isTighter(Mandate memory n, Mandate memory o) internal pure returns (bool) {
        return n.bandLower >= o.bandLower && n.bandUpper <= o.bandUpper && n.minWidth >= o.minWidth
            && n.maxWidth <= o.maxWidth && n.epochLength >= o.epochLength
            && n.maxRebalancesPerEpoch <= o.maxRebalancesPerEpoch && n.maxShiftPerEpoch <= o.maxShiftPerEpoch
            && n.maxOracleDeviation <= o.maxOracleDeviation && n.maxDrawdownBps <= o.maxDrawdownBps
            && n.maxStrikes <= o.maxStrikes && n.exitWindow >= o.exitWindow;
    }
}
