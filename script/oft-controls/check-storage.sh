#!/usr/bin/env bash
# Checks that the OFT controls implementations keep the storage layout of the deployed code.
#
# 1. forge inspect: the sequential layout of BeHYPEOFTAdapter, BeHYPEOFT and BeHYPE on this branch
#    must match BASE_REF (default origin/master, the deployed source).
# 2. cast storage: on the live proxies, the sequential slots hold what the layout says, and every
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
# keccak256("pausableUntil.storage") and the ERC-7201 roots in src/ (see the *_STORAGE_LOCATION
# constants), plus the LayerZero allowlist root.
ROOTS=(
	0x2c7e4bc092c2002f0baaf2f47367bc442b098266b43d189dafe4cb25f1e1fea2
	0x050146f76a65e640358d681290bebb001f0fa140a4f9bd93460672f0f8858200
	0xf5e07c24aa97361d9e28da9bb4acbbff4c757b8632cfb9a116efef5271709000
	0xf2658147a7b10195249e4f8aa0b3228ff5a4c05adc743b486607e14ef4c5fb00
	0xd13fb1ef899734a85bbb1fc45159a4fa16c551d1702c0c71813db1a84fc4aa00
	0x998b43e99a525c514ebdc35ff35dc08bd78e7e67a859cd76f3f05c2c57f7af00
	0x9c98354543886381203f3372e93c4995681b4ccfdf52d40a0ccf32516f656400
	0xa9f917c522fb3fd8673bbc655e92a5c1f1ee3df7bf7ad06a1821b937d0205e00
	0x6ae7a6bf42db151dbde7fd9ad20d515c04b1f81a9246a354ec610697aeff4b00
)
ZERO=0x0000000000000000000000000000000000000000000000000000000000000000
failures=0

fail() {
	echo "FAIL $*"
	failures=$((failures + 1))
}

# Prints label, slot, offset and type per line, with the AST id stripped from the type name.
layout() {
	local root="$1" name="$2"
	forge inspect --root "$root" "src/${name}.sol:${name}" storageLayout --json 2>/dev/null |
		jq -r '.storage[] | "\(.label) slot=\(.slot) offset=\(.offset) \(.type | sub("\\)[0-9]+$"; ")"))"'
}

# Extracts BASE_REF's sources into cache/ (gitignored) with git archive, which leaves the
# repository and its worktrees untouched, and reuses the checked-out libraries.
check_layouts() {
	local commit base
	commit="$(git rev-parse --short "$BASE_REF")"
	base="cache/storage-base-$commit"
	if [[ ! -d "$base/src" ]]; then
		mkdir -p "$base"
		git archive "$commit" src foundry.toml | tar -x -C "$base"
		ln -s "$PWD/lib" "$base/lib"
		ln -s "$PWD/vendor" "$base/vendor"
	fi
	for name in "${CONTRACTS[@]}"; do
		local old new
		old="$(layout "$base" "$name")"
		new="$(layout "$PWD" "$name")"
		if [[ "$old" == "$new" ]]; then
			echo "OK   $name sequential layout matches $BASE_REF ($commit): ${new//$'\n'/; }"
		else
			fail "$name layout differs from $BASE_REF"
			diff <(echo "$old") <(echo "$new") || true
		fi
	done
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

# Every root ends in a byte of 0xa2 or lower, so adding 0 to 3 only changes the last byte.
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
	local index
	for index in 0 2; do
		if [[ "$(slot "$rpc" "$token" "$index")" == "$ZERO" ]]; then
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
