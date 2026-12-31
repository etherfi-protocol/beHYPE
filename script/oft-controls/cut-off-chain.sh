#!/usr/bin/env bash
# Prepares the transactions that cut every healthy beHYPE chain off from one compromised chain.
# Read-only: it simulates on local forks, writes files and never broadcasts.
#
#   COMPROMISED_EID=30367 script/oft-controls/cut-off-chain.sh
#
# Chains come from config/production.json. Each one needs its RPC in <CHAIN>_RPC: HYPEREVM_RPC,
# SCROLL_RPC, OPTIMISM_RPC. A chain that fails does not stop the others; the summary names it and
# the exit code is 1. See script/oft-controls/README.md for what to do with the files.
set -euo pipefail
cd "$(dirname "$0")/../.."

: "${COMPROMISED_EID:?set COMPROMISED_EID to the LayerZero id of the compromised chain}"
CONFIG="config/production.json"
attention=()
lanes=0

chains="$(jq -r '.layerZero | to_entries[] | select(.value | type == "object")
	| "\(.key) \(.value.eid)"' "$CONFIG")"

while read -r chain eid; do
	echo "== $chain (EID $eid)"
	if [[ "$eid" == "$COMPROMISED_EID" ]]; then
		echo "this is the compromised chain, skipped"
		continue
	fi
	var="$(tr '[:lower:]' '[:upper:]' <<<"$chain")_RPC"
	url="${!var:-}"
	if [[ -z "$url" ]]; then
		attention+=("$chain: $var is not set")
		continue
	fi
	status=0
	output="$(CHAIN="$chain" FOUNDRY_ETH_RPC_URL="$url" \
		forge script script/oft-controls/CutOffChain.s.sol --non-interactive 2>&1 </dev/null)" ||
		status=$?
	# An RPC error can quote the URL, which holds a key.
	output="${output//"$url"/\$$var}"
	sed -n '/== Logs ==/,$p' <<<"$output" | sed '1d'
	if ((status != 0)); then
		lanes=$((lanes + 1))
		reason="$(grep -m1 '^Error' <<<"$output" || echo "forge exited with $status")"
		attention+=("$chain: $reason")
	elif grep -q "RESULT $chain: ready" <<<"$output"; then
		lanes=$((lanes + 1))
	fi
done <<<"$chains"

echo "== Summary for EID $COMPROMISED_EID"
if ((lanes == 0)); then
	attention+=("no chain has a live lane to this EID: check the id")
fi
if ((${#attention[@]} > 0)); then
	echo "NOT COMPLETE. These need attention:"
	printf '  %s\n' "${attention[@]}"
	exit 1
fi
echo "Every healthy chain with a live lane is ready. Files: output/oft-controls/cut-off/$COMPROMISED_EID/"
