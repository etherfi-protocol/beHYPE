#!/usr/bin/env bash
# Checks that the OFT controls implementations keep the storage layout of the deployed code.
#
# 1. forge inspect: the sequential layout of BeHYPEOFTAdapter, BeHYPEOFT and BeHYPE on this branch
#    must match BASE_REF (default origin/master, the deployed source).
# 2. git and source: forge inspect does not show ERC-7201 structs. Every one in BASE_REF's src and
#    vendor must be unchanged on this branch, and the library versions in lib must be the same.
# 3. cast storage: on the live proxies, the sequential slots hold what the layout says, and every
#    ERC-7201 root the new code writes is empty, so the upgrade cannot collide with existing state.
#
# Usage, from the repo root (point the RPCs at anvil forks or any read-only endpoint):
#   HYPEREVM_RPC=http://127.0.0.1:8545 OPTIMISM_RPC=http://127.0.0.1:8546 \
#     script/oft-controls/check-storage.sh
# Leave an RPC unset to skip that chain's live checks.
set -euo pipefail

BASE_REF="${BASE_REF:-origin/master}"
CONFIG="config/oft-controls.json"
CONTRACTS=("BeHYPEOFTAdapter" "BeHYPEOFT" "BeHYPE")
# ERC-7201 roots the new code writes: LanePause, the LayerZero 4.0.27 allowlist, credit redirect and
# rate limiter, BeHYPE's oftAdapter slot, and the adapter's revoked pausers.
ROOTS=(
	0x577f33f768867bf7be7ab5578f7e38d2935e0b65c888fda3acd8a5012107ba00
	0xa9f917c522fb3fd8673bbc655e92a5c1f1ee3df7bf7ad06a1821b937d0205e00
	0xb868bd7fc06fef88c81262b11fe9b85cff6f00e2736baf361fa258c33ba8cd00
	0xfc4b3847e0649a09792d4c694ef28e20c43dde62a8b3de98eff85ccb4e1f3000
	0x6ae7a6bf42db151dbde7fd9ad20d515c04b1f81a9246a354ec610697aeff4b00
	0x160cb7cd1c4cf71c5d942ebf5738f67351e613fff921ef12145f8b2fa4da5300
)
ZERO=0x0000000000000000000000000000000000000000000000000000000000000000
failures=0

fail() {
	echo "FAIL $*"
	failures=$((failures + 1))
}

# Prints label, slot, offset and type per line, with the AST id stripped from the type name. Fails
# when forge returns no layout, so an empty result means the contract has no sequential storage.
layout() {
	local root="$1" name="$2" json
	json="$(forge inspect --root "$root" "src/${name}.sol:${name}" storageLayout --json)" ||
		return 1
	jq -er '.storage | if type == "array" then "ok" else empty end' <<<"$json" >/dev/null ||
		return 1
	jq -r '.storage[] | "\(.label) slot=\(.slot) offset=\(.offset) \(.type | sub("\\)[0-9]+$"; ")"))"' <<<"$json"
}

# Prints each struct that has an ERC-7201 annotation, as "<namespace> <fields>" on one line.
namespaces() {
	local dir="$1" files
	files="$(grep -rl --include='*.sol' '@custom:storage-location erc7201:' \
		"$dir/src" "$dir/vendor" 2>/dev/null || true)"
	[[ -z "$files" ]] && return 0
	while read -r file; do
		awk '
			/@custom:storage-location erc7201:/ { sub(/.*erc7201:/, ""); name = $1; body = ""; next }
			name != "" { sub(/\/\/.*/, ""); gsub(/[ \t]+/, " "); body = body $0 }
			name != "" && /}/ { print name body; name = "" }
		' "$file"
	done <<<"$files" | sort
}

check_namespaces() {
	local base="$1" old new line count=0
	old="$(namespaces "$base")"
	new="$(namespaces "$PWD")"
	[[ -n "$new" ]] || fail "found no ERC-7201 struct on this branch"
	while read -r line; do
		[[ -z "$line" ]] && continue
		count=$((count + 1))
		grep -qxF -- "$line" <<<"$new" || fail "ERC-7201 struct changed or removed: $line"
	done <<<"$old"
	echo "INFO compared $count ERC-7201 struct(s) from $BASE_REF with $(wc -l <<<"$new" | tr -d ' ') here"
	if git diff --quiet "$BASE_REF" -- lib; then
		echo "OK   lib is at the same versions as $BASE_REF"
	else
		fail "lib differs from $BASE_REF: compare the library structs by hand"
	fi
}

# Extracts BASE_REF's sources into cache/ (gitignored) with git archive, which leaves the
# repository and its worktrees untouched, and reuses the checked-out libraries.
check_layouts() {
	local commit base
	commit="$(git rev-parse --short "$BASE_REF")"
	base="cache/storage-layout-$commit"
	if [[ ! -d "$base/src" ]]; then
		mkdir -p "$base"
		git archive "$commit" src foundry.toml | tar -x -C "$base"
		ln -s "$PWD/lib" "$base/lib"
		if git cat-file -e "$commit:vendor" 2>/dev/null; then
			git archive "$commit" vendor | tar -x -C "$base"
		fi
	fi
	for name in "${CONTRACTS[@]}"; do
		local old new
		if ! old="$(layout "$base" "$name")" || ! new="$(layout "$PWD" "$name")"; then
			fail "$name: forge returned no storage layout"
		elif [[ "$old" == "$new" ]]; then
			new="${new//$'\n'/; }"
			echo "OK   $name sequential layout matches $BASE_REF ($commit): ${new:-none used}"
		else
			fail "$name layout differs from $BASE_REF"
			diff <(echo "$old") <(echo "$new") || true
		fi
	done
	check_namespaces "$base"
}

slot() {
	cast storage --rpc-url "$1" "$2" "$3"
}

lower() {
	tr '[:upper:]' '[:lower:]' <<<"$1"
}

expect_slot() {
	local rpc="$1" proxy="$2" index="$3" want="$4" label="$5" got
	got="$(slot "$rpc" "$proxy" "$index")"
	if [[ "$(lower "$got")" == "$(lower "$want")" ]]; then
		echo "OK   $label"
	else
		fail "$label: slot $index is $got, want $want"
	fi
}

# Every root ends in a 0x00 byte, so adding 0 to 3 only changes the last byte.
expect_roots_empty() {
	local rpc="$1" proxy="$2" name="$3" root offset index before="$failures"
	for root in "${ROOTS[@]}"; do
		for offset in 0 1 2 3; do
			index="${root:0:64}$(printf '%02x' $((16#${root:64:2} + offset)))"
			if [[ "$(slot "$rpc" "$proxy" "$index")" != "$ZERO" ]]; then
				fail "$name: ERC-7201 slot $index is not empty"
			fi
		done
	done
	if ((failures == before)); then
		echo "OK   $name: ${#ROOTS[@]} ERC-7201 roots are empty (4 slots each)"
	fi
}

pad() {
	cast to-uint256 "$(cast to-dec "$1")"
}

check_hyperevm() {
	local rpc="$1" adapter token registry
	adapter="$(jq -r .hyperEVM.adapter "$CONFIG")"
	token="$(jq -r .hyperEVM.token "$CONFIG")"
	registry="$(jq -r .hyperEVM.roleRegistry "$CONFIG")"
	expect_slot "$rpc" "$adapter" 0 "$(pad "$registry")" "adapter slot 0 holds roleRegistry"
	expect_slot "$rpc" "$token" 1 "$(pad "$registry")" "BeHYPE slot 1 holds roleRegistry"
	local index value
	for index in 0 2; do
		value="$(slot "$rpc" "$token" "$index")"
		if [[ ! "$value" =~ ^0x[0-9a-fA-F]{64}$ ]]; then
			fail "BeHYPE slot $index could not be read"
		elif [[ "$value" == "$ZERO" ]]; then
			fail "BeHYPE slot $index is empty, want stakingCore or withdrawManager"
		else
			echo "OK   BeHYPE slot $index is set"
		fi
	done
	expect_roots_empty "$rpc" "$adapter" "adapter"
	expect_roots_empty "$rpc" "$token" "BeHYPE"
}

check_optimism() {
	local rpc="$1" oft index
	oft="$(jq -r .optimism.oft "$CONFIG")"
	for index in 0 1 2; do
		expect_slot "$rpc" "$oft" "$index" "$ZERO" "OP OFT slot $index is empty"
	done
	expect_roots_empty "$rpc" "$oft" "OP OFT"
}

check_layouts
if [[ -n "${HYPEREVM_RPC:-}" ]]; then
	check_hyperevm "$HYPEREVM_RPC"
else
	echo "SKIP HyperEVM live checks"
fi
if [[ -n "${OPTIMISM_RPC:-}" ]]; then
	check_optimism "$OPTIMISM_RPC"
else
	echo "SKIP Optimism live checks"
fi

if ((failures > 0)); then
	echo "$failures check(s) failed"
	exit 1
fi
echo "all storage checks passed"
