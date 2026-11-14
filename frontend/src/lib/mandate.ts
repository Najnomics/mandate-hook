export const VIOLATIONS = ["None", "BadRange", "OutOfBand", "BadWidth", "TurnoverCount", "TurnoverShift"] as const;
export const VIOLATION_HELP: Record<number, string> = {
  0: "inside the mandate", 1: "lower ≥ upper or not a multiple of tick spacing (60)", 2: "outside the allowed band",
  3: "range width outside [min, max]", 4: "rebalance count budget for this epoch used up", 5: "centre-shift budget for this epoch used up",
};
export const FREEZE = ["None", "Sentinel", "Drawdown", "Quarantine"] as const;

export type Mandate = {
  bandLower: number; bandUpper: number; minWidth: number; maxWidth: number; epochLength: number;
  maxRebalancesPerEpoch: number; maxShiftPerEpoch: number; maxOracleDeviation: number; maxDrawdownBps: number;
  maxStrikes: number; exitWindow: number;
};

/** Mirrors MandateLib.check for instant client-side pre-flight (the contract remains the source of truth). */
export function checkIntent(m: Mandate, spacing: number, lo: number, hi: number, oldLo: number, oldHi: number, er: number, es: number): number {
  if (!Number.isInteger(lo) || !Number.isInteger(hi)) return 1;
  if (lo >= hi || lo % spacing !== 0 || hi % spacing !== 0) return 1;
  if (lo < m.bandLower || hi > m.bandUpper) return 2;
  const w = hi - lo;
  if (w < m.minWidth || w > m.maxWidth) return 3;
  if (er + 1 > m.maxRebalancesPerEpoch) return 4;
  const shift = Math.abs(Math.trunc((lo + hi) / 2) - Math.trunc((oldLo + oldHi) / 2));
  if (es + shift > m.maxShiftPerEpoch) return 5;
  return 0;
}

export function wethPrice(tick: number, wethIs0: boolean): number {
  const p = Math.pow(1.0001, tick); // token1 per token0
  return wethIs0 ? p : 1 / p;
}

export const fmt = (x: bigint, d = 18, dp = 4) => {
  const n = Number(x) / 10 ** d;
  return n.toLocaleString("en-US", { maximumFractionDigits: dp });
};

export const align = (t: number, s: number) => Math.floor(t / s) * s;

/** Strict decimal parser for token inputs: returns wei or an error message. */
export function parseAmount(v: string): { wei?: bigint; err?: string } {
  const s = v.trim();
  if (!s) return { err: "enter an amount" };
  if (!/^\d+(\.\d{0,18})?$/.test(s)) return { err: "not a valid number" };
  const [i, f = ""] = s.split(".");
  const wei = BigInt(i) * 10n ** 18n + BigInt((f + "0".repeat(18)).slice(0, 18));
  if (wei === 0n) return { err: "must be greater than 0" };
  return { wei };
}

export const toUnits = (wei: bigint) => {
  const i = wei / 10n ** 18n;
  const f = (wei % 10n ** 18n).toString().padStart(18, "0").replace(/0+$/, "");
  return f ? `${i}.${f}` : `${i}`;
};
