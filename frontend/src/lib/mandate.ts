export const VIOLATIONS = ["None", "BadRange", "OutOfBand", "BadWidth", "TurnoverCount", "TurnoverShift"] as const;
export const FREEZE = ["None", "Sentinel", "Drawdown", "Quarantine"] as const;

export type Mandate = {
  bandLower: number; bandUpper: number; minWidth: number; maxWidth: number; epochLength: number;
  maxRebalancesPerEpoch: number; maxShiftPerEpoch: number; maxOracleDeviation: number; maxDrawdownBps: number;
  maxStrikes: number; exitWindow: number;
};

/** Mirrors MandateLib.check for instant client-side pre-flight (the contract remains the source of truth). */
export function checkIntent(m: Mandate, spacing: number, lo: number, hi: number, oldLo: number, oldHi: number, er: number, es: number): number {
  if (lo >= hi || lo % spacing !== 0 || hi % spacing !== 0) return 1;
  if (lo < m.bandLower || hi > m.bandUpper) return 2;
  const w = hi - lo;
  if (w < m.minWidth || w > m.maxWidth) return 3;
  if (er + 1 > m.maxRebalancesPerEpoch) return 4;
  const shift = Math.abs(Math.trunc((lo + hi) / 2) - Math.trunc((oldLo + oldHi) / 2));
  if (es + shift > m.maxShiftPerEpoch) return 5;
  return 0;
}

/** Price of WETH in USDC for a tick, given which token is token0 (both mocks use 18 decimals). */
export function wethPrice(tick: number, wethIs0: boolean): number {
  const p = Math.pow(1.0001, tick); // token1 per token0
  return wethIs0 ? p : 1 / p;
}

export const fmt = (x: bigint, d = 18, dp = 4) => {
  const n = Number(x) / 10 ** d;
  return n.toLocaleString(undefined, { maximumFractionDigits: dp });
};

export const align = (t: number, s: number) => Math.floor(t / s) * s;
