import { BaseError, ContractFunctionRevertedError } from "viem";

/** Human-readable revert reason: decoded custom error name + args when available. */
export function revertReason(e: unknown): string {
  if (e instanceof BaseError) {
    const rev = e.walk((x) => x instanceof ContractFunctionRevertedError) as ContractFunctionRevertedError | null;
    if (rev?.data?.errorName) {
      const args = rev.data.args?.length ? `(${rev.data.args.map(String).join(", ")})` : "";
      return `${rev.data.errorName}${args}`;
    }
    if (rev?.reason) return rev.reason;
    if (/insufficient funds/i.test(e.message)) return "insufficient ETH for gas";
    if (/User rejected|denied/i.test(e.message)) return "rejected in wallet";
    return e.shortMessage;
  }
  return (e as Error)?.message ?? String(e);
}
