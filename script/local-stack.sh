#!/usr/bin/env bash
# Fresh local judge stack: anvil :8645 → contracts → local Reactive emulation → relayer → frontend :3011.
# Only touches processes it started (PIDs in .local-stack/). Stop with ./script/local-stack.sh stop
set -euo pipefail
cd "$(dirname "$0")/.."
PORT=${PORT:-8645}; WEB=${WEB:-3011}; RPC=http://127.0.0.1:$PORT; S=.local-stack
mkdir -p $S
stop() {
  for f in "$S"/*.pid; do
    [ -f "$f" ] || continue
    pid=$(cat "$f"); kill -- -"$pid" 2>/dev/null || kill "$pid" 2>/dev/null || true; rm -f "$f"
  done
}
if [ "${1:-}" = "stop" ]; then stop; echo stopped; exit 0; fi
stop; sleep 1
for p in $PORT $WEB; do if ss -ltn | grep -qE ":$p\\b"; then echo "port $p is busy (not ours) - refusing to start"; exit 1; fi; done
export DEPLOYER_PRIVATE_KEY=0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80   # anvil #0 (public dev key)
export CURATOR_ADDRESS=0x70997970C51812dc3A010C7d01b50e0d17dc79C8                              # anvil #1
setsid anvil --port "$PORT" --silent > $S/anvil.log 2>&1 & echo $! > $S/anvil.pid
for i in $(seq 1 30); do cast chain-id --rpc-url $RPC >/dev/null 2>&1 && break; sleep 0.3; done
forge script script/DeployMandate.s.sol --rpc-url $RPC --broadcast > $S/deploy.log 2>&1
forge script script/DeployLocalReactive.s.sol --rpc-url $RPC --broadcast > $S/reactive.log 2>&1
(cd frontend && node scripts/sync.mjs)
setsid node frontend/scripts/reactive-relayer.mjs $RPC > $S/relayer.log 2>&1 & echo $! > $S/relayer.pid
if [ "${NO_WEB:-0}" != "1" ]; then
  (cd frontend && NEXT_PUBLIC_ANVIL_RPC=$RPC npx next build > ../$S/build.log 2>&1)
  (cd frontend; setsid npx next start -p "$WEB" > ../$S/web.log 2>&1 & echo $! > ../$S/web.pid)
  for i in $(seq 1 60); do curl -sf -o /dev/null "http://127.0.0.1:$WEB" && break; sleep 0.5; done
fi
echo "stack up: rpc $RPC  web http://127.0.0.1:$WEB  hook $(jq -r .hook deployments/31337.json)"
