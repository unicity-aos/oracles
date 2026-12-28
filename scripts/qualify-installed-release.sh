#!/usr/bin/env bash
# Exercise a candidate against the published AOS runtime in a disposable home.
set -euo pipefail

[[ $(uname -s) == Linux ]] || { echo 'qualification requires Linux' >&2; exit 1; }
[[ $# == 2 ]] || { echo "usage: $0 <verified-assets> <evidence-directory>" >&2; exit 2; }
repo_root=$(cd "$(dirname "$0")/.." && pwd -P)
assets=$(cd "$1" && pwd -P)
mkdir -p "$2"
evidence=$(cd "$2" && pwd -P)
version=$(cat "$repo_root/release/oracle-version")
work=$(mktemp -d)
export HOME="$work/home"
export AOS_HOME="$HOME/.aos"
export AOS_BIN_DIR="$AOS_HOME/bin"
export PATH="$AOS_BIN_DIR:$PATH"
mkdir -p "$HOME" "$work/workspace" "$work/local-assets"
cd "$work/workspace"
checker="$repo_root/scripts/check_installed_qualification.py"
journey_passed=0
require_state() {
  local expected=$1 output=$2
  "$AOS_BIN_DIR/aos" status --json >"$output" || return 1
  python3 "$checker" state "$output" "$expected"
}
cleanup() {
  local status=$?
  if [[ -x "$AOS_BIN_DIR/aos" ]]; then
    if ! "$AOS_BIN_DIR/aos" --principal default stop >"$evidence/final-stop.log" 2>&1       || ! require_state stopped "$evidence/status-final-stop.json"; then
      printf 'FAIL: owned runtime teardown unconfirmed; retained home %s\n' "$work" >"$evidence/result.txt"
      cat "$evidence/result.txt" >&2
      exit 1
    fi
  fi
  if ! rm -rf "$work"; then
    printf 'FAIL: qualification workspace cleanup failed; original exit %s\n' "$status" >"$evidence/result.txt"
    exit 1
  fi
  if [[ $status -eq 0 && $journey_passed -eq 1 ]]; then
    printf '%s\n' 'PASS: install, upgrade, observed process restart, repair, hook-owned restart and teardown' >"$evidence/result.txt"
  else
    printf 'FAIL: qualification exited %s before completion\n' "$status" >"$evidence/result.txt"
    [[ $status -ne 0 ]] || status=1
  fi
  exit "$status"
}
trap cleanup EXIT

# The caller must authenticate every rehearsal asset before this script.
# Local assets select the already verified candidate without widening the
# public installer's release signing identity.
for asset in aos-oracle-plugins.tar.gz BLAKE3SUMS.txt runtime-compatibility.toml; do
  cp "$assets/$asset" "$work/local-assets/$asset"
done
for host in claude codex grok; do
  cp "$assets/$host-pack.toml" "$work/local-assets/$host.toml"
done
curl --proto '=https' --tlsv1.2 -fsSL https://aos.unicity.ai/base-install.sh -o "$work/base-install.sh"
sh "$work/base-install.sh" --yes --channel stable >"$evidence/install-aos.log" 2>&1
find "$AOS_HOME" -path '*/channel.toml' -type f -exec cp '{}' "$evidence/accepted-aos-channel.toml" \;
test -s "$evidence/accepted-aos-channel.toml"
sha256sum "$repo_root/install.sh" "$assets"/* >"$evidence/source-and-assets.sha256"
"$AOS_BIN_DIR/aos" --version >"$evidence/aos-version.txt"
sh "$repo_root/install.sh" --host claude --skip-host-plugin --yes --no-install-aos \
  --oracle-version 2026.10.2 >"$evidence/install-prior.log" 2>&1
cp "$AOS_HOME/extensions/oracles/claude/current/Receipt.toml" "$evidence/prior-receipt.toml"
python3 "$checker" receipt "$evidence/prior-receipt.toml" 2026.10.2

install_candidate() {
  sh "$repo_root/install.sh" --host claude --skip-host-plugin --yes --no-install-aos \
    --oracle-version "$version" --local-assets "$work/local-assets"
}
install_candidate >"$evidence/upgrade.log" 2>&1
receipt="$AOS_HOME/extensions/oracles/claude/current/Receipt.toml"
python3 "$checker" receipt "$receipt" "$version"
cp "$receipt" "$evidence/candidate-receipt.toml"
"$AOS_BIN_DIR/aos" --principal default stop >"$evidence/stop-before-restart.log" 2>&1
require_state stopped "$evidence/status-before-restart.json"
"$AOS_BIN_DIR/aos" --principal default start >"$evidence/cold-start.log" 2>&1
"$AOS_BIN_DIR/aos" status --json >"$evidence/status-after-restart.json"
python3 "$checker" state "$evidence/status-after-restart.json" running
install_candidate >"$evidence/repair.log" 2>&1
cmp "$receipt" "$evidence/candidate-receipt.toml"

# Exercise hook-owned restart with retained state through the real adapter.
"$AOS_BIN_DIR/aos" --principal default stop >"$evidence/stop-before-hook.log" 2>&1
require_state stopped "$evidence/status-before-hook.json"
plugin="$AOS_HOME/extensions/oracles/plugins/$version/plugins/claude"
export CLAUDE_PLUGIN_ROOT="$plugin"
export AOS_PLUGIN_ROOT="$plugin"
export AOS_BIN="$AOS_BIN_DIR/aos"
export AOS_HOST=claude
export AOS_HOOK_OUTPUT_FORMAT=json
cmp "$receipt" "$evidence/candidate-receipt.toml"
test "$(cat "$plugin/.aos-oracle-version")" = "$version"
printf '{"session_id":"release-qualification","prompt":"release smoke"}\n' \
  | "$plugin/bin/aos-up" hook user_prompt_submit --ensure-runtime \
  >"$evidence/hook-reply.json" 2>"$evidence/hook-stderr.log"
python3 "$checker" hook "$evidence/hook-reply.json" allow
"$AOS_BIN_DIR/aos" status --json >"$evidence/status-after-hook.json"
python3 "$checker" state "$evidence/status-after-hook.json" running
journey_passed=1
