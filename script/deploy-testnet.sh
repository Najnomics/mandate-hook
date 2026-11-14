#!/usr/bin/env bash
# Testnet deployment: hook + pool + vault on Ethereum Sepolia (default) or Unichain Sepolia, plus the Reactive
# Lasna watchdog. The key is read from a file and never echoed.
#   CHAIN=sepolia|unichain  KEY_FILE=/home/box/.secrets/deployer.key  ./script/deploy-testnet.sh
set -euo pipefail
cd "$(dirname "$0")/.."
CHAIN=${CHAIN:-sepolia}
KEY_FILE=${KEY_FILE:-/home/box/.secrets/deployer.key}
export DEPLOYER_PRIVATE_KEY=$(tr -d '[:space:]' < "$KEY_FILE")
DEPLOYER=$(cast wallet address --private-key "$DEPLOYER_PRIVATE_KEY")
LASNA_RPC=${LASNA_RPC:-https://lasna-rpc.rnk.dev/}
if [ "$CHAIN" = "unichain" ]; then
  RPC=${RPC:-https://sepolia.unichain.org}; CID=1301; PROXY=0x775c9B990ADe401060B78D0e98684eEf8d2466C1
else
  RPC=${RPC:-https://ethereum-sepolia-rpc.publicnode.com}; CID=11155111; PROXY=0xAa14d9Cd0f788Ca23d11805986C1d8bd035D23b4
fi
echo "deployer $DEPLOYER balance on $CHAIN: $(cast balance "$DEPLOYER" --rpc-url "$RPC" --ether) ETH"

# 1) hook + pool + seeded vault (+ lens)
forge script script/DeployMandate.s.sol --rpc-url "$RPC" --broadcast --slow

# 2) Lasna REACT for the RSC (Ethereum Sepolia faucet: 1 SepETH -> 100 lREACT)
if [ "${SKIP_REACTIVE:-0}" = "1" ]; then exit 0; fi
if [ "$(cast balance "$DEPLOYER" --rpc-url "$LASNA_RPC")" = "0" ] && [ "$CHAIN" = "sepolia" ]; then
  cast send 0x9b9BB25f1A81078C544C829c5EB7822d747Cf434 "request(address)" "$DEPLOYER" --value "${REACT_FAUCET_ETH:-0.01ether}" \
    --rpc-url "$RPC" --private-key "$DEPLOYER_PRIVATE_KEY" >/dev/null
  echo "requested lREACT; waiting"; sleep 60
fi

# 3) RSC on Lasna, 4) callback on destination + sentinel registration, 5) wire recipient
ORIGIN_CHAIN_ID=$CID DEST_CHAIN_ID=$CID RSC_FUNDING_WEI=${RSC_FUNDING_WEI:-500000000000000000} \
  forge script script/DeployReactive.s.sol:DeployRSC --rpc-url "$LASNA_RPC" --broadcast --legacy
RSC=$(cat deployments/rsc-$CID.txt)
RSC_ADDRESS=$RSC CALLBACK_PROXY=$PROXY CALLBACK_FUNDING_WEI=${CALLBACK_FUNDING_WEI:-3000000000000000} \
  forge script script/DeployReactive.s.sol:DeployCallback --rpc-url "$RPC" --broadcast --slow
CB=$(cat deployments/callback-$CID.txt)
cast send "$RSC" "setRecipient(address)" "$CB" --rpc-url "$LASNA_RPC" --private-key "$DEPLOYER_PRIVATE_KEY" --legacy >/dev/null
echo "RSC=$RSC CALLBACK=$CB"
