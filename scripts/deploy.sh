#!/usr/bin/env bash
# Deploys Tripwire end to end:
#   1. TripwireReactive on Reactive Lasna
#   2. TripwireVault on Base Sepolia and Unichain Sepolia (authorising the reactive contract)
#   3. registers both vaults on the reactive contract and sets native-coin weights
#   4. funds callback reserves on both destination proxies
# Output: deployments/testnet.json
set -euo pipefail
cd "$(dirname "$0")/.."
source .secrets/deployer.env
source .secrets/recovery.env

LASNA_RPC=https://lasna-rpc.rnk.dev/
BASE_RPC=https://sepolia.base.org
UNI_RPC=https://sepolia.unichain.org
BASE_ID=84532
UNI_ID=1301
BASE_PROXY=0x476F44b11F5C942c58f4c8E3d0300E5710743585
UNI_PROXY=0x775c9B990ADe401060B78D0e98684eEf8d2466C1
SYSTEM=0x8888888888888888888888888888888888888888

LIMIT=${LIMIT:-50000000000000000}       # 0.05 ETH of cross-chain outflow ...
WINDOW=${WINDOW:-3600}                  # ... per hour trips the wire
RC_FUND=${RC_FUND:-2ether}              # lREACT for reactive transactions
VAULT_FUND=${VAULT_FUND:-0.02ether}     # demo assets inside each vault
RESERVE=${RESERVE:-0.005ether}          # callback fee reserves at each proxy

OWNER=$DEPLOYER_ADDRESS
GUARDIAN=$DEPLOYER_ADDRESS
RECOVERY=$RECOVERY_ADDRESS

create() { # rpc contract value args...
  local rpc=$1 c=$2 v=$3; shift 3
  forge create --broadcast --json --rpc-url "$rpc" --private-key "$PRIVATE_KEY" --value "$v" "$c" ${1:+--constructor-args "$@"} \
    | python3 -c 'import sys,json;d=json.load(sys.stdin);print(d["deployedTo"]+" "+d["transactionHash"])'
}

echo "== reactive on Lasna"
if [ -z "${RC:-}" ]; then
  read RC RC_TX < <(create $LASNA_RPC src/TripwireReactive.sol:TripwireReactive $RC_FUND $LIMIT $WINDOW)
fi # set RC and RC_TX to reuse an already deployed reactive contract
echo "TripwireReactive $RC ($RC_TX)"

echo "== vaults"
read VA VA_TX < <(create $BASE_RPC src/TripwireVault.sol:TripwireVault $VAULT_FUND $BASE_PROXY $RC $OWNER $GUARDIAN $RECOVERY)
echo "Base vault $VA ($VA_TX)"
read VB VB_TX < <(create $UNI_RPC src/TripwireVault.sol:TripwireVault $VAULT_FUND $UNI_PROXY $RC $OWNER $GUARDIAN $RECOVERY)
echo "Unichain vault $VB ($VB_TX)"

send() { cast send --rpc-url "$1" --private-key "$PRIVATE_KEY" --json "${@:2}" | python3 -c 'import sys,json;print(json.load(sys.stdin)["transactionHash"])'; }

echo "== wiring"
ADD_A=$(send $LASNA_RPC $RC "addVault(uint256,address)" $BASE_ID $VA)
ADD_B=$(send $LASNA_RPC $RC "addVault(uint256,address)" $UNI_ID $VB)
send $LASNA_RPC $RC "setAssetWeight(uint256,address,uint256)" $BASE_ID 0x0000000000000000000000000000000000000000 1000000000000000000 >/dev/null
send $LASNA_RPC $RC "setAssetWeight(uint256,address,uint256)" $UNI_ID 0x0000000000000000000000000000000000000000 1000000000000000000 >/dev/null
send $BASE_RPC $BASE_PROXY "depositTo(address)" $VA --value $RESERVE >/dev/null
send $UNI_RPC $UNI_PROXY "depositTo(address)" $VB --value $RESERVE >/dev/null

mkdir -p deployments
cat > deployments/testnet.json <<EOF
{
  "reactive": { "chainId": 5318007, "address": "$RC", "deployTx": "$RC_TX", "addVaultTxs": ["$ADD_A", "$ADD_B"] },
  "vaults": [
    { "name": "Base Sepolia", "chainId": $BASE_ID, "address": "$VA", "deployTx": "$VA_TX", "proxy": "$BASE_PROXY", "rpc": "$BASE_RPC" },
    { "name": "Unichain Sepolia", "chainId": $UNI_ID, "address": "$VB", "deployTx": "$VB_TX", "proxy": "$UNI_PROXY", "rpc": "$UNI_RPC" }
  ],
  "owner": "$OWNER", "guardian": "$GUARDIAN", "recovery": "$RECOVERY",
  "limitWei": "$LIMIT", "windowSeconds": $WINDOW
}
EOF
cat deployments/testnet.json
