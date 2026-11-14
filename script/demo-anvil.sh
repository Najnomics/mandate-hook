#!/usr/bin/env bash
# End-to-end judge demo on a local anvil chain. Usage: ./script/demo-anvil.sh
set -euo pipefail
cd "$(dirname "$0")/.."
PORT=${PORT:-8645}
RPC=${RPC:-http://127.0.0.1:$PORT}
# anvil default accounts #0 (owner/keeper/trader) and #1 (curator); public test keys only
export DEPLOYER_PRIVATE_KEY=${DEPLOYER_PRIVATE_KEY:-0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80}
export CURATOR_PRIVATE_KEY=${CURATOR_PRIVATE_KEY:-0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d}
export CURATOR_ADDRESS=$(cast wallet address --private-key "$CURATOR_PRIVATE_KEY")

if ! cast chain-id --rpc-url "$RPC" >/dev/null 2>&1; then
  setsid nohup anvil --port "$PORT" --silent > /tmp/mandate-anvil.log 2>&1 &
  ANVIL_PID=$!
  trap 'kill $ANVIL_PID' EXIT
  sleep 2
fi

run() { echo; echo "=================== $1 ==================="; STAGE=$1 CRASH_DIVISOR=${CRASH_DIVISOR:-1} forge script script/Demo.s.sol --rpc-url "$RPC" --broadcast 2>&1 | grep -v -e "^\s*$" | sed -n -e "/^Error/p" -e "/== Logs ==/,/^## Setting up/p" | grep -v -e "== Logs ==" -e "## Setting up" || true; }
jump() { cast rpc evm_increaseTime "$1" --rpc-url "$RPC" >/dev/null; cast rpc evm_mine --rpc-url "$RPC" >/dev/null; echo "   ...time +$1s"; }

echo "=================== deploy ==================="
forge script script/DeployMandate.s.sol --rpc-url "$RPC" --broadcast 2>&1 | sed -n "/== Logs ==/,/^## Setting up/p" | grep -v "## Setting up" || true
run swaps
jump 400
run rebalance
run redteam
run loosen
jump 1800
run swaps
jump 2000
run executeMandate
run sentinel
run exit
jump 2000
run crash
jump 400
CRASH_DIVISOR=9 run crash
jump 400
run checkpoint
run exit
echo; echo "Demo complete. Deployment: deployments/31337.json"
