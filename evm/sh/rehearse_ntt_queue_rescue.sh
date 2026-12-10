#!/usr/bin/env bash
# Rehearses the SMC-1951 rescue batch on a local anvil fork of Creditcoin, the way it will run for
# real, and checks the result:
#   1. forks Creditcoin with anvil, using --hardfork london, on a port that anvil picks;
#   2. deploys NttQueueRescue with script/DeployNttQueueRescue.s.sol, signed with anvil's public
#      test key, or uses NTT_QUEUE_RESCUE and NTT_QUEUE_RESCUE_CODEHASH if they are set (for
#      example the real deployment and its recorded code hash);
#   3. builds the Safe transaction with script/NttQueueRescueSafeTx.s.sol, and checks that the
#      script refuses another code hash;
#   4. has three Safe owners approve its hash with approveHash, then runs execTransaction;
#   5. compares the hub at the block before execution and at the execution block.
# It sends transactions only to the local fork. Every read must succeed: a failed call stops the
# rehearsal, so it can't pass as a value.
#
# Run from evm/:
#   sh/rehearse_ntt_queue_rescue.sh
# Optional: CREDITCOIN_RPC_URL (default: the public RPC), FORK_BLOCK (default: the latest),
# For an existing deployment, set NTT_QUEUE_RESCUE, NTT_QUEUE_RESCUE_CODEHASH and RESCUE_RECIPIENT.
# A fresh fork-only deployment defaults to the Safe as its recipient.

set -euo pipefail
cd "$(dirname "$0")/.."

remote=${CREDITCOIN_RPC_URL:-https://mainnet3.creditcoin.network}
creditcoin_chain_id=102030
# Anvil's first default account. A public test key, only ever used on the local fork.
anvil_key=0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80

hub=0x3FFE9F48E3686A9137f317f357f0C540165868D4
live=0xD6Fe37714f20d24C812E5172CCB733dF77f9BD24
safe=0x478Fdf3dF28BC74BEd6f054E4439713Bc88c26D2
multisend=0x9641d764fc13c8B624c04430C7356C1C7C8102e2
wctc=0x1f40d7292cFBe5Ed4c66aFc60c72f7b1012673df
total=179641613994960000000000
if [ -n "${NTT_QUEUE_RESCUE:-}" ]; then
  : "${RESCUE_RECIPIENT:?set the agreed recipient when rehearsing an existing deployment}"
fi
recipient=${RESCUE_RECIPIENT:-$safe}
zero=0x0000000000000000000000000000000000000000
implementation_slot=0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc

address_re='^0x[0-9a-fA-F]{40}$'
bytes32_re='^0x[0-9a-fA-F]{64}$'
hex_re='^0x[0-9a-fA-F]+$'
uint_re='^[0-9]+$'

topic_upgraded=$(cast keccak 'Upgraded(address)')
topic_rescued=$(cast keccak 'QueuedTransferRescued(uint64,address,address,uint256)')
topic_transfer=$(cast keccak 'Transfer(address,address,uint256)')
topic_success=$(cast keccak 'ExecutionSuccess(bytes32,uint256)')

failures=0
check() { # check <description> <actual> <expected>
  if [ "$2" == "$3" ]; then
    echo "PASS  $1"
  else
    echo "FAIL  $1: got $2, expected $3"
    failures=$((failures + 1))
  fi
}
fail() { # Stops the rehearsal.
  echo "FAIL  $*" >&2
  exit 1
}
expect() { # expect <description> <value> <regex>: stops the rehearsal unless the value matches.
  if ! [[ $2 =~ $3 ]]; then fail "$1: got '$2'"; fi
}
lower() { tr 'A-F' 'a-f'; }
word() { printf '0x%064s' "$(echo "${1#0x}" | lower)" | tr ' ' 0; }

work=$(mktemp -d)
anvil_pid=
cleanup() {
  if [ -n "$anvil_pid" ]; then kill "$anvil_pid" 2>/dev/null || true; fi
  rm -rf "$work"
}
trap cleanup EXIT

# get <description> <command...>: runs one read and prints its output. Fails if the command fails
# or prints nothing. Use it in a plain assignment, value=$(get ...), so that set -e stops the
# rehearsal when it fails.
get() {
  local description=$1 out
  shift
  if ! out=$("$@" 2>"$work/get.err"); then
    echo "FAIL  reading $description: $(tr '\n' ' ' <"$work/get.err" | cut -c1-300)" >&2
    exit 1
  fi
  if [ -z "$out" ]; then
    echo "FAIL  reading $description: no output" >&2
    exit 1
  fi
  printf '%s\n' "$out"
}

# Port 0: the system gives anvil a free port, and anvil prints the one it got. Taking the port from
# this anvil's own output, and checking that this anvil listens on it, means the rehearsal can't
# run against another node, such as an older fork still listening on a fixed port.
fork_args=(--fork-url "$remote" --hardfork london --port 0)
if [ -n "${FORK_BLOCK:-}" ]; then fork_args+=(--fork-block-number "$FORK_BLOCK"); fi
anvil "${fork_args[@]}" >"$work/anvil.log" 2>&1 &
anvil_pid=$!
port=
for _ in $(seq 120); do
  if ! kill -0 "$anvil_pid" 2>/dev/null; then
    tail -n 5 "$work/anvil.log" >&2
    fail "anvil exited during startup"
  fi
  port=$(awk -F: '/^Listening on 127\.0\.0\.1:[0-9]+$/ { print $NF; exit }' "$work/anvil.log")
  if [ -n "$port" ]; then break; fi
  sleep 1
done
if [ -z "$port" ]; then fail "anvil did not start listening within 120 seconds"; fi
if command -v lsof >/dev/null; then
  if ! lsof -nP -a -p "$anvil_pid" -iTCP:"$port" -sTCP:LISTEN >/dev/null; then
    fail "the anvil started here (pid $anvil_pid) is not listening on port $port"
  fi
else
  echo "lsof not found: not checking which process listens on port $port"
fi
rpc=http://127.0.0.1:$port

chain_id=$(get "the fork's chain ID" cast chain-id --rpc-url "$rpc")
if [ "$chain_id" != "$creditcoin_chain_id" ]; then
  fail "the fork's chain ID is $chain_id, not Creditcoin's $creditcoin_chain_id"
fi
fork_block=$(get "the fork's block number" cast block-number --rpc-url "$rpc")
if [ -n "${FORK_BLOCK:-}" ] && [ "$fork_block" != "$FORK_BLOCK" ]; then
  fail "the fork is at block $fork_block, not FORK_BLOCK $FORK_BLOCK"
fi
echo "== Fork of block $fork_block, chain $chain_id, anvil pid $anvil_pid on port $port"

if [ -z "${NTT_QUEUE_RESCUE:-}" ]; then
  if [ -n "${NTT_QUEUE_RESCUE_CODEHASH:-}" ]; then
    fail "NTT_QUEUE_RESCUE_CODEHASH is set, but NTT_QUEUE_RESCUE isn't"
  fi
  echo "== Deploying NttQueueRescue on the fork"
  if ! PRIVATE_KEY=$anvil_key FOUNDRY_PROFILE=rescue FOUNDRY_BROADCAST="$work/broadcast" \
    forge script script/DeployNttQueueRescue.s.sol --rpc-url "$rpc" --broadcast -vvvv \
    >"$work/deploy.log" 2>&1; then
    tail -n 40 "$work/deploy.log"
    exit 1
  fi
  grep -E '^  (NttQueueRescue:|Runtime )' "$work/deploy.log"
  key_hits=$(grep -ci "${anvil_key#0x}" "$work/deploy.log" || true)
  check "the signing key is not in the -vvvv output" "$key_hits" 0
  rescue=$(jq -r '.transactions[] | select(.transactionType == "CREATE") | .contractAddress' \
    "$work"/broadcast/DeployNttQueueRescue.s.sol/*/run-latest.json)
  expect "the deployed NttQueueRescue" "$rescue" "$address_re"
  # The hash of eth_getCode, as for the real deployment: Creditcoin's RPC has no eth_getProof,
  # which `cast codehash` needs.
  rescue_code=$(get "the code of $rescue" cast code "$rescue" --rpc-url "$rpc")
  expect "the code of $rescue" "$rescue_code" "$hex_re"
  rescue_code_hash=$(cast keccak "$rescue_code")
  printed_code_hash=$(awk '$1 == "Runtime" && $2 == "code" && $3 == "hash:" { print $4; exit }' \
    "$work/deploy.log")
  check "the deploy script prints the deployed code hash" "$printed_code_hash" "$rescue_code_hash"
else
  rescue=$NTT_QUEUE_RESCUE
  rescue_code_hash=${NTT_QUEUE_RESCUE_CODEHASH:?set it to the recorded code hash of NTT_QUEUE_RESCUE}
fi
expect "NTT_QUEUE_RESCUE" "$rescue" "$address_re"
expect "NTT_QUEUE_RESCUE_CODEHASH" "$rescue_code_hash" "$bytes32_re"

safe_tx() { # safe_tx <code hash> <output file>: runs NttQueueRescueSafeTx.s.sol on the fork.
  NTT_QUEUE_RESCUE=$rescue NTT_QUEUE_RESCUE_CODEHASH=$1 RESCUE_RECIPIENT=$recipient \
    FOUNDRY_PROFILE=rescue forge script script/NttQueueRescueSafeTx.s.sol --rpc-url "$rpc" \
    --json >"$2" 2>"$2.err"
}

echo "== Building the Safe transaction"
if ! safe_tx "$rescue_code_hash" "$work/safetx.json"; then
  cat "$work/safetx.json.err" "$work/safetx.json"
  exit 1
fi
jq -r 'select(.logs != null) | .logs[]' "$work/safetx.json" | grep -v -E "^  call [0-9] data|^  data:"
data=$(jq -r 'select(.returns != null) | .returns.data.value' "$work/safetx.json")
safe_tx_hash=$(jq -r 'select(.returns != null) | .returns.safeTxHash.value' "$work/safetx.json")
nonce=$(jq -r 'select(.returns != null) | .returns.nonce.value' "$work/safetx.json")
expect "the Safe transaction's data" "$data" "$hex_re"
expect "safeTxHash" "$safe_tx_hash" "$bytes32_re"
expect "the Safe nonce" "$nonce" "$uint_re"

echo "== Checking that the script refuses another code hash"
if safe_tx "0x$(printf '%064x' 1)" "$work/wrong-hash.json"; then
  refused="no, it printed a Safe transaction"
elif grep -q UnexpectedCodeHash "$work/wrong-hash.json" "$work/wrong-hash.json.err"; then
  refused=yes
else
  refused="no, it failed with: $(tr '\n' ' ' <"$work/wrong-hash.json.err" | cut -c1-300)"
fi
check "the Safe transaction script refuses another code hash" "$refused" yes

echo "== Approving with approveHash and executing"
owner_list=$(get "the Safe's owners" cast call "$safe" 'getOwners()(address[])' --rpc-url "$rpc")
owners=$(tr -d '[] ' <<<"$owner_list" | tr ',' '\n' | lower | LC_ALL=C sort)
threshold=$(get "the Safe's threshold" cast call "$safe" 'getThreshold()(uint256)' --rpc-url "$rpc")
expect "the Safe's threshold" "$threshold" "$uint_re"
signatures=0x
for owner in $(head -n "$threshold" <<<"$owners"); do
  expect "a Safe owner" "$owner" "$address_re"
  cast rpc anvil_impersonateAccount "$owner" --rpc-url "$rpc" >/dev/null
  cast rpc anvil_setBalance "$owner" 0x56BC75E2D63100000 --rpc-url "$rpc" >/dev/null
  cast send "$safe" 'approveHash(bytes32)' "$safe_tx_hash" --from "$owner" --unlocked \
    --rpc-url "$rpc" >/dev/null
  # A pre-approved hash: r = the owner, s = 0, v = 1.
  signatures+=$(word "$owner" | cut -c3-)$(printf '%064x' 0)01
done
executor=$(head -n 1 <<<"$owners")
receipt=$(cast send "$safe" \
  'execTransaction(address,uint256,bytes,uint8,uint256,uint256,uint256,address,address,bytes)' \
  "$multisend" 0 "$data" 1 0 0 0 "$zero" "$zero" "$signatures" \
  --from "$executor" --unlocked --rpc-url "$rpc" --json)
status=$(jq -r .status <<<"$receipt")
block_hex=$(jq -r .blockNumber <<<"$receipt")
gas_hex=$(jq -r .gasUsed <<<"$receipt")
expect "the receipt's block number" "$block_hex" "$hex_re"
expect "the receipt's gas used" "$gas_hex" "$hex_re"
n=$(cast to-dec "$block_hex")
gas_used=$(cast to-dec "$gas_hex")
echo "Executed in block $n, gas used $gas_used"

echo "== Checks"
check "receipt status" "$status" 0x1
nonce_after=$(get "the Safe's nonce" cast call "$safe" 'nonce()(uint256)' --rpc-url "$rpc")
check "Safe nonce" "$nonce_after" $((nonce + 1))

hub_logs=$(jq -c --arg a "$(lower <<<"$hub")" \
  '[.logs[] | select((.address | ascii_downcase) == $a)]' <<<"$receipt")
upgraded=$(jq -r --arg t "$topic_upgraded" \
  '[.[] | select(.topics[0] == $t) | .topics[1]] | join(",")' <<<"$hub_logs")
check "Upgraded events" "$upgraded" "$(word "$rescue"),$(word "$live")"
rescued=$(jq -r --arg t "$topic_rescued" \
  '[.[] | select(.topics[0] == $t) | .topics[1]] | join(",")' <<<"$hub_logs")
check "QueuedTransferRescued sequences" "$rescued" "$(word 0x2ee),$(word 0x2ef),$(word 0x2f0)"
wctc_transfers=$(jq -r --arg a "$(lower <<<"$wctc")" --arg t "$topic_transfer" \
  --arg from "$(word $hub)" --arg to "$(word "$recipient")" \
  '[.logs[] | select((.address | ascii_downcase) == $a and .topics[0] == $t
    and .topics[1] == $from and .topics[2] == $to)] | length' <<<"$receipt")
check "WCTC transfers from the hub to the recipient" "$wctc_transfers" 3
successes=$(jq -r --arg t "$topic_success" '[.logs[] | select(.topics[0] == $t)] | length' \
  <<<"$receipt")
check "ExecutionSuccess" "$successes" 1

put() { # put <name> <command...>: prints "name value" for one read, or stops the rehearsal.
  local name=$1 value
  shift
  value=$(get "$name" "$@")
  echo "$name $value"
}
balance() { # balance <account> <block>: the account's WCTC in wei, in decimal.
  local raw
  raw=$(cast call "$wctc" 'balanceOf(address)' "$1" --block "$2" --rpc-url "$rpc") || return 1
  cast to-dec "$raw"
}
state() { # The hub's state at block $1, one "name value" line per read.
  local at=(--block "$1" --rpc-url "$rpc") c s
  put implementation cast storage "$hub" "$implementation_slot" "${at[@]}"
  put paused cast call "$hub" 'isPaused()(bool)' "${at[@]}"
  put owner cast call "$hub" 'owner()(address)' "${at[@]}"
  put pauser cast call "$hub" 'pauser()(address)' "${at[@]}"
  put next_sequence cast call "$hub" 'nextMessageSequence()(uint64)' "${at[@]}"
  put threshold cast call "$hub" 'getThreshold()(uint8)' "${at[@]}"
  put transceivers cast call "$hub" 'getTransceivers()(address[])' "${at[@]}"
  put outbound_limit cast call "$hub" 'getOutboundLimitParams()((uint72,uint72,uint64))' \
    "${at[@]}"
  for c in 2 4; do
    put "peer_$c" cast call "$hub" 'getPeer(uint16)((bytes32,uint8))' "$c" "${at[@]}"
    put "inbound_limit_$c" cast call "$hub" \
      'getInboundLimitParams(uint16)((uint72,uint72,uint64))' "$c" "${at[@]}"
  done
  for s in 736 749 750 751 752; do
    put "queue_$s" cast call "$hub" \
      'getOutboundQueuedTransfer(uint64)((bytes32,bytes32,uint72,uint64,uint16,address,bytes))' \
      "$s" "${at[@]}"
  done
  put hub_wctc balance "$hub" "$1"
  put recipient_wctc balance "$recipient" "$1"
}
value() { # value <before|after> <name>: a value that state() read.
  awk -v name="$2" '$1 == name { sub(/^[^ ]+ /, ""); print; found = 1; exit }
    END { exit !found }' "$work/$1.txt"
}
changed_names() { # The names whose values differ between before.txt and after.txt.
  local status=0
  diff "$work/before.txt" "$work/after.txt" >"$work/state.diff" || status=$?
  if [ "$status" -gt 1 ]; then return 1; fi
  awk '$1 == ">" { printf "%s ", $2 }' "$work/state.diff"
}
state $((n - 1)) >"$work/before.txt"
state "$n" >"$work/after.txt"

hub_before=$(value before hub_wctc)
hub_after=$(value after hub_wctc)
recipient_before=$(value before recipient_wctc)
recipient_after=$(value after recipient_wctc)
for balance_value in "$hub_before" "$hub_after" "$recipient_before" "$recipient_after"; do
  expect "a WCTC balance" "$balance_value" "$uint_re"
done
check "hub WCTC fell by the total" "$(bc <<<"$hub_before - $hub_after")" "$total"
check "recipient WCTC rose by the total" \
  "$(bc <<<"$recipient_after - $recipient_before")" "$total"
empty="(0x0000000000000000000000000000000000000000000000000000000000000000, \
0x0000000000000000000000000000000000000000000000000000000000000000, 0, 0, 0, $zero, 0x)"
for s in 750 751 752; do
  entry=$(value after "queue_$s")
  check "queue entry $s deleted" "$entry" "$empty"
done
implementation_after=$(value after implementation)
paused_after=$(value after paused)
owner_after=$(value after owner)
check "implementation after" "$implementation_after" "$(word $live)"
check "paused after" "$paused_after" true
check "owner after" "$owner_after" "$safe"
changed=$(changed_names)
check "only the queue entries 750-752 and the two balances changed" "$changed" \
  "queue_750 queue_751 queue_752 hub_wctc recipient_wctc "

# The live implementation has no rescueQueuedTransfer, so the call reverts with no data. Any other
# failure, such as a failed RPC call, stops the rehearsal.
if out=$(cast call "$hub" 'rescueQueuedTransfer(uint64,address)' 749 "$recipient" --from "$safe" \
  --rpc-url "$rpc" 2>&1); then
  gone="no, the call succeeded"
elif grep -qF 'execution reverted, data: "0x"' <<<"$out"; then
  gone=yes
else
  fail "calling rescueQueuedTransfer on the hub: $(tr '\n' ' ' <<<"$out" | cut -c1-300)"
fi
check "rescueQueuedTransfer is gone" "$gone" yes

if [ "$failures" -ne 0 ]; then
  echo "$failures check(s) failed"
  exit 1
fi
echo "All checks passed. NttQueueRescue: $rescue, code hash $rescue_code_hash"
echo "Safe nonce $nonce, safeTxHash $safe_tx_hash"
