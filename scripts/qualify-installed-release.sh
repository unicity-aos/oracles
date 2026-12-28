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
cleanup() {
  local status=$?
  if [[ -x "$AOS_BIN_DIR/aos" ]]; then
    if ! "$AOS_BIN_DIR/aos" --principal default stop >"$evidence/final-stop.log" 2>&1; then
      printf 'Owned runtime stop failed; retained qualification home %s\n' "$work" >&2
      exit 1
    fi
  fi
  rm -rf "$work"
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

install_candidate() {
  sh "$repo_root/install.sh" --host claude --skip-host-plugin --yes --no-install-aos \
    --oracle-version "$version" --local-assets "$work/local-assets"
}
install_candidate >"$evidence/upgrade.log" 2>&1
receipt="$AOS_HOME/extensions/oracles/claude/current/Receipt.toml"
python3 - "$receipt" "$version" <<'PY'
import pathlib, sys, tomllib
record = tomllib.loads(pathlib.Path(sys.argv[1]).read_text())
assert record['oracle-version'] == sys.argv[2], record
assert record['principal'] == 'claude-code', record
PY
cp "$receipt" "$evidence/candidate-receipt.toml"
"$AOS_BIN_DIR/aos" --principal default stop >"$evidence/stop-before-restart.log" 2>&1
"$AOS_BIN_DIR/aos" --principal default start >"$evidence/cold-start.log" 2>&1
"$AOS_BIN_DIR/aos" status --json >"$evidence/status-after-restart.json"
python3 - "$evidence/status-after-restart.json" <<'PY'
import json, pathlib, sys
assert json.loads(pathlib.Path(sys.argv[1]).read_text())['state'] == 'running'
PY
install_candidate >"$evidence/repair.log" 2>&1
cmp "$receipt" "$evidence/candidate-receipt.toml"

# Exercise hook-owned restart with retained state through the real adapter.
"$AOS_BIN_DIR/aos" --principal default stop >"$evidence/stop-before-hook.log" 2>&1
plugin="$AOS_HOME/extensions/oracles/plugins/$version/plugins/claude"
export CLAUDE_PLUGIN_ROOT="$plugin"
export AOS_PLUGIN_ROOT="$plugin"
export AOS_BIN="$AOS_BIN_DIR/aos"
export AOS_HOST=claude
export AOS_HOOK_OUTPUT_FORMAT=json
printf '{"session_id":"release-qualification","prompt":"release smoke"}\n' \
  | "$plugin/bin/aos-up" hook user_prompt_submit --ensure-runtime \
  >"$evidence/hook-reply.json" 2>"$evidence/hook-stderr.log"
python3 - "$evidence/hook-reply.json" <<'PY'
import json, pathlib, sys
reply = json.loads(pathlib.Path(sys.argv[1]).read_text())
assert reply['schema_version'] == 1, reply
assert reply['event'] == 'user_prompt_submit', reply
assert isinstance(reply['decision'], dict), reply
assert type(reply['decision']['skip']) is bool, reply
PY
"$AOS_BIN_DIR/aos" status --json >"$evidence/status-after-hook.json"
python3 - "$evidence/status-after-hook.json" <<'PYTHON'
import json, pathlib, sys
assert json.loads(pathlib.Path(sys.argv[1]).read_text())['state'] == 'running'
PYTHON
printf '%s\n' 'PASS: published AOS install, prior Oracle install, candidate upgrade, process cold restart, repair and real hook delivery' >"$evidence/result.txt"
