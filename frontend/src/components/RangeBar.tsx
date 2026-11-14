"use client";
import type { Mandate } from "@/lib/mandate";

/** Tick-axis visual: allowed band, current position, proposed range, spot and EMA markers. */
export function RangeBar({ mandate, st, proposedLo, proposedHi }: {
  mandate: Mandate; st: { tickLower: number; tickUpper: number; spotTick: number; referenceTick: number };
  proposedLo: number; proposedHi: number;
}) {
  const pad = (mandate.bandUpper - mandate.bandLower) * 0.35;
  const min = mandate.bandLower - pad, max = mandate.bandUpper + pad;
  const x = (t: number) => `${Math.min(100, Math.max(0, ((t - min) / (max - min)) * 100))}%`;
  const w = (a: number, b: number) => `${Math.max(0.3, ((Math.min(b, max) - Math.max(a, min)) / (max - min)) * 100)}%`;
  return (
    <div className="rangebar">
      <div className="band" style={{ left: x(mandate.bandLower), width: w(mandate.bandLower, mandate.bandUpper) }} title="mandate band" />
      <div className="pos" style={{ left: x(st.tickLower), width: w(st.tickLower, st.tickUpper) }} title="current position" />
      <div className="prop" style={{ left: x(proposedLo), width: w(proposedLo, proposedHi) }} title="proposed" />
      <div className="mark spot" style={{ left: x(st.spotTick) }} title="spot" />
      <div className="mark ema" style={{ left: x(st.referenceTick) }} title="EMA" />
      <div className="legend"><span className="lb">band</span><span className="lp">position</span><span className="lx">proposed</span><span className="ls">spot</span><span className="le">EMA</span></div>
    </div>
  );
}
