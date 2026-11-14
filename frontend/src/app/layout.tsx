import "./globals.css";
import type { ReactNode } from "react";
export const metadata = { title: "Mandate Hook: curator guardrails for Uniswap v4", description: "Bounded curator permissions enforced inside a Uniswap v4 hook" };
export default function RootLayout({ children }: { children: ReactNode }) {
  return <html lang="en"><body>{children}</body></html>;
}
