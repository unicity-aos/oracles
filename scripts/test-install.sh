#!/usr/bin/env bash
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
ORACLE_VERSION=$(sed -n '1p' "$repo_root/release/oracle-version")
printf '%s\n' "$ORACLE_VERSION" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$' \
  || { echo "invalid release/oracle-version: $ORACLE_VERSION" >&2; exit 1; }
ORACLE_VERSION_RE=${ORACLE_VERSION//./\\.}
work=$(mktemp -d)
work=$(cd "$work" && pwd -P)
trap 'rm -rf "$work"' EXIT
fake_bin="$work/bin"
assets="$work/assets"
home="$work/home"
mkdir -p "$fake_bin" "$assets" "$home"
for host in claude codex grok; do
  cp "$repo_root/packs/$host.toml" "$assets/$host.toml"
done
cp "$repo_root/release/runtime-compatibility.toml" "$assets/runtime-compatibility.toml"
(cd "$repo_root" && tar -czf "$assets/aos-oracle-plugins.tar.gz" \
  .agents .claude-plugin .grok-plugin \
  plugins/claude plugins/grok plugins/unicity-aos)
product_assets="$work/product-assets"
mkdir -p "$product_assets/capsules"
printf '%s\n' \
  aos-cli.capsule \
  aos-mcp.capsule \
  aos-hook-adapter-oracle.capsule \
  aos-fs.capsule \
  aos-openai-compat.capsule \
  aos-skills.capsule \
  aos-forge.capsule > "$product_assets/capsule-assets.txt"
cat > "$product_assets/Distro.toml" <<'EOF'
schema-version = 1

[distro]
id = "unicity-ce"
version = "2026.9.1"

[[capsule]]
name = "aos-cli"
source = "capsules/aos-cli.capsule"

[[capsule]]
name = "aos-mcp"
source = "capsules/aos-mcp.capsule"

[[capsule]]
name = "aos-hook-adapter-oracle"
source = "capsules/aos-hook-adapter-oracle.capsule"

[[capsule]]
name = "aos-fs"
source = "capsules/aos-fs.capsule"

[[capsule]]
name = "aos-openai-compat"
source = "capsules/aos-openai-compat.capsule"

[[capsule]]
name = "aos-skills"
source = "capsules/aos-skills.capsule"

[[capsule]]
name = "aos-forge"
source = "capsules/aos-forge.capsule"
EOF
for capsule in aos-cli aos-mcp aos-hook-adapter-oracle aos-fs aos-openai-compat aos-skills aos-forge; do
  capsule_stage="$work/product-capsule-$capsule"
  mkdir -p "$capsule_stage"
  capsule_member=$(printf '%s\n' "$capsule" | tr '-' '_')
  printf 'signed product fixture for %s\n' "$capsule" \
    > "$capsule_stage/$capsule_member.wasm"
  COPYFILE_DISABLE=1 tar -czf "$product_assets/capsules/$capsule.capsule" \
    -C "$capsule_stage" "$capsule_member.wasm"
done

write_fixture_checksums() {
  root=$1
  : > "$root/BLAKE3SUMS.txt"
  for asset in \
    claude-pack.toml codex-pack.toml grok-pack.toml \
    aos-oracle-plugins.tar.gz runtime-compatibility.toml
  do
    source_name=$asset
    case "$asset" in
      *-pack.toml) source_name=${asset%-pack.toml}.toml ;;
    esac
    digest=$(shasum -a 256 "$root/$source_name" | awk '{print $1}')
    printf '%s  %s\n' "$digest" "$asset" >> "$root/BLAKE3SUMS.txt"
  done
}

write_fixture_checksums "$assets"

cat > "$fake_bin/aos" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [ "${1:-}" = --version ]; then
  if [ -z "${TEST_NO_PRODUCT_INSTALL:-}" ]; then
    mkdir -p "$AOS_HOME/releases/2026.9.1"
    cp -R "$TEST_PRODUCT_ASSETS/." "$AOS_HOME/releases/2026.9.1/"
  fi
  printf 'Unicity AOS %s\n' "${TEST_AOS_VERSION:-2026.9.1}"
  exit 0
fi
printf 'aos' >> "$TEST_LOG"
printf ' %q' "$@" >> "$TEST_LOG"
printf '\n' >> "$TEST_LOG"
if [ -n "${AOS_VAR_AUTH_MODE:-}" ]; then
  printf 'claude-vars auth=%s interaction=%s api-key-set=%s\n' \
    "$AOS_VAR_AUTH_MODE" "${AOS_VAR_INTERACTION_MODE:-}" \
    "$([ -n "${AOS_VAR_API_KEY:-}" ] && printf yes || printf no)" >> "$TEST_LOG"
fi
if [ -n "${AOS_VAR_OPENAI_API_KEY:-}" ]; then
  printf 'openai-env api-key-set=yes\n' >> "$TEST_LOG"
fi
case " $* " in
  *" status "*)
    if [ "${TEST_STATUS_FAILURE:-0}" -ne 0 ]; then
      printf '%s\n' 'error: daemon status transport failed' >&2
      exit 93
    fi
    if [ "${TEST_STATUS_WORKSPACE:-0}" -ne 0 ] \
      && [ -f "$AOS_HOME/runtime-running" ] \
      && [ ! -e "$TEST_STATE/status-workspace-seen" ]
    then
      : > "$TEST_STATE/status-workspace-seen"
      printf '%s\n' 'error: running daemon belongs to another project or workspace layout' >&2
      exit 1
    fi
    case "${TEST_STATUS_SHAPE:-}" in
      empty) exit 0 ;;
      malformed) printf '%s\n' 'not-json' ;;
      unknown) printf '%s\n' '{"state":"paused"}' ;;
      nested) printf '%s\n' '{"details":{"state":"running"}}' ;;
      duplicate) printf '%s\n' '{"state":"running","state":"stopped"}' ;;
      trailing) printf '%s\n' '{"state":"running","pid":4242,"uptime_secs":3,"runtime_version":"0.10.4","ephemeral":false,"connected_clients":0,"loaded_capsules":[]}garbage' ;;
      *)
        status_pid=${TEST_DAEMON_PID:-4242}
        if [ -f "$AOS_HOME/runtime-pid" ]; then
          status_pid=$(sed -n '1p' "$AOS_HOME/runtime-pid")
        fi
        if [ -f "$AOS_HOME/runtime-running" ]; then
          printf '{"state":"running","pid":%s,"uptime_secs":3,"runtime_version":"0.10.4","ephemeral":false,"connected_clients":0,"loaded_capsules":[]}\n' "$status_pid"
        else
          printf '{"state":"stopped","pid":0,"uptime_secs":0,"runtime_version":"0.10.4","ephemeral":false,"connected_clients":0,"loaded_capsules":[]}\n'
        fi
        ;;
    esac
    ;;
  *" ps --format json "*)
    if [ "${TEST_PS_FAILURE:-0}" -ne 0 ]; then
      printf '%s\n' 'error: workspace probe failed for another reason' >&2
      exit 1
    fi
    if [ "${TEST_STALE_WORKSPACE:-0}" -ne 0 ]; then
      printf '%s\n' 'error: running daemon belongs to another project or workspace layout' >&2
      exit 1
    fi
    printf '{}\n'
    ;;
  *" start "*)
    mkdir -p "$AOS_HOME"
    : > "$AOS_HOME/runtime-running"
    printf '%s\n' "${TEST_DAEMON_PID:-4242}" > "$AOS_HOME/runtime-pid"
    ;;
  *" stop "*)
    rm -f "$AOS_HOME/runtime-running"
    ;;
  *" agent show "*)
    principal=${*: -1}
    test -f "$TEST_STATE/agent-$principal"
    ;;
  *" group show "*)
    group=${*: -1}
    test -f "$TEST_STATE/group-$group"
    ;;
  *" group create "*)
    group=${5}
    : > "$TEST_STATE/group-$group"
    ;;
  *" agent create "*)
    principal=${5}
    : > "$TEST_STATE/agent-$principal"
    ;;
  *" capsule show "*)
    if [ ! -f "$AOS_HOME/runtime-running" ]; then
      printf '%s\n' 'error: capsule metadata requires a running daemon' >&2
      exit 96
    fi
    if [ -n "${TEST_RUNTIME_PID_SWITCH:-}" ] \
      && [ ! -e "$TEST_STATE/runtime-pid-switched" ]; then
      : > "$TEST_STATE/runtime-pid-switched"
      printf '%s\n' "$TEST_RUNTIME_PID_SWITCH" > "$AOS_HOME/runtime-pid"
    fi
    if [ "${TEST_CAPSULE_SHOW_FAILURE:-0}" -ne 0 ]; then
      printf '%s\n' 'error: daemon transport failed while reading capsule metadata' >&2
      exit 93
    fi
    if [ -n "${TEST_CAPSULE_SHOW_CWD_LOG:-}" ]; then
      printf '%s\n' "$PWD" >> "$TEST_CAPSULE_SHOW_CWD_LOG"
    fi
    if [ "${TEST_REQUIRE_PRODUCT_WORKSPACE:-0}" -ne 0 ] \
      && [ "$PWD" != "$AOS_HOME/runtime" ]; then
      printf 'error: capsule metadata read requires the product workspace: %s\n' \
        "$AOS_HOME/runtime" >&2
      exit 124
    fi
    capsule=""
    principal=""
    authenticated_principal=""
    previous=""
    for argument in "$@"; do
      if [ "$previous" = --principal ]; then authenticated_principal=$argument; fi
      if [ "$previous" = show ]; then capsule=$argument; fi
      if [ "$previous" = --agent ]; then principal=$argument; fi
      previous=$argument
    done
    # The global principal is the authenticated identity. The agent label
    # selects the projection being inspected.
    [ -n "$authenticated_principal" ] || {
      printf '%s\n' 'capsule show requires a global --principal' >&2
      exit 94
    }
    [ "$authenticated_principal" = default ] || {
      printf 'capsule show must authenticate as default: %s\n' \
        "$authenticated_principal" >&2
      exit 95
    }
    record="$TEST_STATE/installed-$principal-$capsule"
    if [ ! -f "$record" ]; then
      printf '%s\n' "${TEST_CAPSULE_SHOW_NOTICE:-! Update available: v2026.9.1 → v2026.9.0. Run \`astrid update\` to upgrade.}" >&2
      printf "✗ capsule '%s' is not installed for agent '%s'\n" \
        "$capsule" "$principal" >&2
      exit 1
    fi
    if printf ' %s ' "$*" | grep -Fq ' --format toml '; then
      hash=$(sed -n '1p' "$record")
      source=$(sed -n '2p' "$record")
      # This fixture also covers historical path-shaped source metadata.
      # Native policy binding specifically needs a loaded adapter registry UUID.
      if [ "$capsule" = aos-hook-adapter-oracle ]; then
        source=$(printf '%s\n' "$hash" | sed -E 's/^(.{8})(.{4})(.{4})(.{4})(.{12}).*$/\1-\2-\3-\4-\5/')
      fi
      installed=$(sed -n '3p' "$record")
      updated=$(sed -n '4p' "$record")
      printf 'name = "%s"\n' "$capsule"
      printf 'version = "0.1.0"\n'
      printf 'source = "%s"\n' "$source"
      printf 'wasm_hash = "%s"\n' "$hash"
      printf 'installed_at = "%s"\n' "$installed"
      printf 'updated_at = "%s"\n' "$updated"
    fi
    ;;
  *" capsule config "*)
    principal=""
    previous=""
    binding=""
    for argument in "$@"; do
      [ "$previous" != --agent ] || principal=$argument
      [ "$previous" != --set ] || binding=$argument
      previous=$argument
    done
    [ -n "$principal" ] && [ -n "$binding" ] || exit 97
    printf '%s\n' "$binding" > "$TEST_STATE/hook-binding-$principal"
    ;;
  *" distro apply "*)
    principal=default
    yes=0
    capsules=""
    previous=""
    for argument in "$@"; do
      if [ "$previous" = --principal ]; then principal=$argument; fi
      case "$argument" in
        --yes|-y) yes=1 ;;
      esac
      if [ "$previous" = --capsule ]; then
        if [ -z "$argument" ]; then
          printf '%s\n' 'error: capsule name must not be empty' >&2
          exit 2
        fi
        case " $capsules " in
          *" $argument "*)
            printf 'error: distro apply --capsule '\''%s'\'' was specified more than once\n' \
              "$argument" >&2
            exit 2
            ;;
        esac
        capsules="$capsules $argument"
      fi
      previous=$argument
    done
    if [ "$yes" -ne 1 ]; then
      printf '%s\n' "error: aos distro apply requires '--yes'" >&2
      exit 2
    fi
    if [ -z "${capsules## }" ]; then
      printf '%s\n' 'error: stub refuses unfiltered distro apply' >&2
      exit 1
    fi
    if [ ! -f "$AOS_HOME/runtime-running" ]; then
      mkdir -p "$AOS_HOME"
      : > "$AOS_HOME/runtime-running"
    fi
    version=${TEST_AOS_VERSION:-2026.9.1}
    for capsule in $capsules; do
      record="$TEST_STATE/installed-$principal-$capsule"
      if [ ! -f "$record" ]; then
        printf 'error: distro apply --capsule '\''%s'\'' is not already installed; filtered apply refreshes existing members only\n' \
          "$capsule" >&2
        exit 1
      fi
      if [ "${TEST_FAIL_DISTRO_CAPSULE:-}" = "$capsule" ] \
        && [ "$principal" = "${TEST_FAIL_DISTRO_PRINCIPAL:-$principal}" ]
      then
        printf 'error: filtered distro apply incomplete for %s\n' "$capsule" >&2
        exit 1
      fi
      zero_target=${TEST_DISTRO_ZERO_NO_WRITE:-}
      if [ -n "$zero_target" ] \
        && { [ "$zero_target" = "$principal:$capsule" ] \
          || [ "$zero_target" = "$principal:*" ]; }
      then
        continue
      fi
      source="$AOS_HOME/releases/$version/capsules/$capsule.capsule"
      if [ ! -f "$source" ] && [ -n "${TEST_PRODUCT_ASSETS:-}" ]; then
        source="$TEST_PRODUCT_ASSETS/capsules/$capsule.capsule"
      fi
      member=$(printf '%s\n' "$capsule" | tr '-' '_')
      hash=$(tar -xOf "$source" "$member.wasm" | b3sum | awk '{print $1}')
      if ! printf '%s\n' "$hash" | grep -Eq '^[0-9a-f]{64}$'; then
        printf 'error: signed AOS distribution has no trusted identity for '\''%s'\''\n' \
          "$capsule" >&2
        exit 1
      fi
      installed=$(sed -n '3p' "$record")
      printf '%s\n%s\n%s\n%s\n' "$hash" "$source" "$installed" \
        '2026-09-17T00:00:00+00:00' > "$record"
      if [ "${TEST_SIGNAL_AFTER_DISTRO:-}" = "$principal:$capsule" ]; then
        kill -INT "$PPID" || true
        sleep 1
      fi
    done
    ;;
  *" capsule install "*)
    principal=default
    previous=""
    for argument in "$@"; do
      if [ "$previous" = --principal ]; then principal=$argument; break; fi
      previous=$argument
    done
    source=${*: -1}
    if [ "$source" = --yes ]; then source=${*: -2:1}; fi
    capsule=$(basename "$source" .capsule)
    if [ "$principal" != default ]; then
      case "$capsule" in
        aos-mcp|aos-hook-adapter-oracle|aos-skills|aos-forge|aos-cli|aos-fs|aos-openai-compat)
          printf 'Capsule %s 0.1.0 is signed by another runtime.\n' "$capsule" >&2
          printf '%s\n' 'Approve this exact install once? [y/N]' >&2
          printf '%s\n' 'error: capsule install authority was not approved' >&2
          exit 1
          ;;
      esac
    fi
    member=$(printf '%s\n' "$capsule" | tr '-' '_')
    hash=""
    if tar -tf "$source" "$member.wasm" >/dev/null 2>&1; then
      hash=$(tar -xOf "$source" "$member.wasm" | b3sum | awk '{print $1}')
    fi
    if ! printf '%s\n' "$hash" | grep -Eq '^[0-9a-f]{64}$'; then
      case "$capsule" in
        aos-mcp) hash=a2e772db86cbbc1a19a86033254f9379a01fe2c07258bc419793316f9d40e95e ;;
        claude-install) hash=b5dd4e2beb234163419088187a87603a42284805de6e288b5450b712e24dfd2f ;;
        claude-runner) hash=19adab7d37a9be54a0a1866349594461f8116c65612134c124aae94fa79c3c63 ;;
        codex-install) hash=6c510fd2185311dd6de4fd44adb19f9ff19f2251adcad16ff18d859a434e8593 ;;
        codex-runner) hash=0b9473ccba844bce95fff41126c620107f71d630ee0e1d0dd23e5a542613642c ;;
        *) hash=$(shasum -a 256 "$source" | awk '{print $1}') ;;
      esac
    fi
    printf '%s\n%s\n%s\n%s\n' "$hash" "$source" \
      '2026-07-17T23:13:33+00:00' '2026-07-17T23:13:33+00:00' \
      > "$TEST_STATE/installed-$principal-$capsule"
    ;;
  *" agent modify "*)
    principal=${5}
    if [ "${TEST_SWAP_RELEASES:-0}" -eq 1 ]; then
      rm -rf "$AOS_HOME/extensions/oracles/codex/releases"
      ln -s "$TEST_SWAP_TARGET" "$AOS_HOME/extensions/oracles/codex/releases"
    fi
    previous=""
    for argument in "$@"; do
      case "$previous" in
        --add-capsule)
          : > "$TEST_STATE/granted-$principal-$argument"
          if [ ! -f "$TEST_STATE/installed-$principal-$argument" ] \
            && [ -f "$TEST_STATE/installed-default-$argument" ]; then
            cp "$TEST_STATE/installed-default-$argument" \
              "$TEST_STATE/installed-$principal-$argument"
          fi
          ;;
        --remove-capsule) rm -f "$TEST_STATE/granted-$principal-$argument" ;;
      esac
      previous=$argument
    done
    ;;
  *" init "*)
    if [ "${TEST_INIT_ZERO_NO_WRITE:-0}" -eq 1 ]; then
      exit 0
    fi
    version=${TEST_AOS_VERSION:-2026.9.1}
    release="$AOS_HOME/releases/$version"
    [ -f "$release/capsule-assets.txt" ] || exit 92
    while IFS= read -r asset; do
      capsule=${asset%.capsule}
      source="$release/capsules/$asset"
      member=$(printf '%s\n' "$capsule" | tr '-' '_')
      hash=$(tar -xOf "$source" "$member.wasm" | b3sum | awk '{print $1}')
      printf '%s\n%s\n%s\n%s\n' "$hash" "$source" \
        '2026-09-01T00:00:00+00:00' '2026-09-01T00:00:00+00:00' \
        > "$TEST_STATE/installed-default-$capsule"
    done < "$release/capsule-assets.txt"
    mkdir -p "$AOS_HOME"
    : > "$AOS_HOME/runtime-running"
    target=""
    previous=""
    for argument in "$@"; do
      if [ "$previous" = --target-principal ]; then target=$argument; break; fi
      previous=$argument
    done
    if [ -n "$target" ]; then
      : > "$TEST_STATE/product-$target"
    else
      : > "$TEST_STATE/default-initialized"
      mkdir -p "$AOS_HOME/runtime/etc/profiles"
      : > "$AOS_HOME/runtime/etc/profiles/default.toml"
    fi
    if [ "${TEST_SIGNAL_AFTER_INIT:-0}" -eq 1 ]; then
      kill -INT "$PPID" || true
      sleep 1
    fi
    ;;
esac
EOF

cat > "$fake_bin/b3sum" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if (( $# == 0 )); then
  digest=$(shasum -a 256 | awk '{print $1}')
  printf '%s  -\n' "$digest"
else
  digest=$(shasum -a 256 "$1" | awk '{print $1}')
  printf '%s  %s\n' "$digest" "$1"
fi
EOF

cat > "$fake_bin/codex" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf 'codex' >> "$TEST_LOG"
printf ' %q' "$@" >> "$TEST_LOG"
printf '\n' >> "$TEST_LOG"
if [ -n "${TEST_PLUGIN_STATE:-}" ]; then
  mkdir -p "$(dirname "$TEST_PLUGIN_STATE")"
  : > "$TEST_PLUGIN_STATE"
fi
if [ "${1:-}" = plugin ] && [ "${2:-}" = marketplace ] && [ "${3:-}" = add ]; then
  printf '%s\n' "${4:-}" > "$TEST_STATE/codex-marketplace-root"
fi
if [ "${TEST_SIGNAL_AFTER_PLUGIN:-}" = codex ] && [ "${1:-}" = plugin ]; then
  kill -TERM "$PPID" || true
  sleep 1
fi
[ "${TEST_FAIL_PLUGIN:-0}" -eq 0 ] || exit 70
EOF
cat > "$fake_bin/claude" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf 'claude' >> "$TEST_LOG"
printf ' %q' "$@" >> "$TEST_LOG"
printf '\n' >> "$TEST_LOG"
if [ -n "${TEST_CLAUDE_JSON_STATE:-}" ]; then
  mkdir -p "$TEST_CLAUDE_JSON_STATE"
  case " $* " in
    ' plugin marketplace list --json ')
      python3 - "$TEST_CLAUDE_JSON_STATE" <<'PY'
import json, pathlib, sys
root = pathlib.Path(sys.argv[1])
marketplace = root / "marketplace"
path = marketplace.read_text().strip() if marketplace.exists() else None
print(json.dumps([{"name": "unicity-aos-oracles", "source": "directory",
                   "path": path, "installLocation": path}] if path else []))
PY
      exit 0 ;;
    ' plugin list --json ')
      python3 - "$TEST_CLAUDE_JSON_STATE" <<'PY'
import json, pathlib, sys
root = pathlib.Path(sys.argv[1])
marketplace = root / "marketplace"
path = marketplace.read_text().strip() if marketplace.exists() else None
cache = root / "cache"
print(json.dumps([{"id": "unicity-aos@unicity-aos-oracles", "scope": "user",
                   "enabled": True, "installPath": str(cache),
                   "readFromFolder": path + "/plugins/claude"}]
                 if path and cache.is_dir() else []))
PY
      exit 0 ;;
    ' plugin marketplace remove unicity-aos-oracles ')
      rm -f "$TEST_CLAUDE_JSON_STATE/marketplace" ;;
    ' plugin marketplace add '* )
      printf '%s\n' "$4" > "$TEST_CLAUDE_JSON_STATE/marketplace" ;;
    ' plugin install unicity-aos@unicity-aos-oracles ')
      root=$(cat "$TEST_CLAUDE_JSON_STATE/marketplace")
      rm -rf "$TEST_CLAUDE_JSON_STATE/cache"
      cp -R "$root/plugins/claude" "$TEST_CLAUDE_JSON_STATE/cache" ;;
  esac
fi
[ "${TEST_FAIL_PLUGIN:-0}" -eq 0 ] || exit 70
EOF
cat > "$fake_bin/grok" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf 'grok' >> "$TEST_LOG"
printf ' %q' "$@" >> "$TEST_LOG"
printf '\n' >> "$TEST_LOG"
if [ "${TEST_FAIL_PLUGIN:-0}" -ne 0 ] \
  || [ "${TEST_FAIL_PLUGIN_HOST:-}" = grok ]; then
  exit 70
fi
EOF
chmod +x \
  "$fake_bin/aos" "$fake_bin/b3sum" "$fake_bin/codex" "$fake_bin/claude" "$fake_bin/grok"

export PATH="$fake_bin:/usr/bin:/bin"
export AOS_HOME="$home/.aos"
export AOS_ORACLE_ASSETS="$assets"
export AOS_ORACLES_VERSION="$ORACLE_VERSION"
export TEST_LOG="$work/commands.log"
export TEST_STATE="$work/state"
export TEST_PRODUCT_ASSETS="$product_assets"
mkdir -p "$TEST_STATE"
: > "$TEST_LOG"

# Remote fixture exercises the pinned verifier and signed release cache without
# network access. The curl stand-in rejects the old 120-second verifier cap.
remote_bin="$work/remote-bin"
remote_assets="$work/remote-assets"
remote_home="$home/remote/.aos"
remote_log="$work/remote-curl.log"
mkdir -p "$remote_bin" "$remote_assets"
cp "$assets/BLAKE3SUMS.txt" "$assets/runtime-compatibility.toml" \
  "$assets/aos-oracle-plugins.tar.gz" "$remote_assets/"
for remote_asset in BLAKE3SUMS.txt runtime-compatibility.toml aos-oracle-plugins.tar.gz; do
  printf 'valid Sigstore fixture\n' > "$remote_assets/$remote_asset.sigstore.json"
done
case "$(uname -s)/$(uname -m)" in
  Darwin/arm64|Darwin/aarch64)
    remote_platform=darwin-arm64
    remote_digest=94b42a9e697be95675f6160ab031a9a5f1ec1e646d6f648d7b2f5cd59ececbc5
    ;;
  Darwin/x86_64)
    remote_platform=darwin-amd64
    remote_digest=14d2678dfbfde18798151e86fbd91ebdadbb7424b18412a42a155dd8a2df4c7a
    ;;
  Linux/aarch64|Linux/arm64)
    remote_platform=linux-arm64
    remote_digest=2ec865872e331c32fd12b08dae15332d3f92c0aa029219589684a4903ca85d11
    ;;
  Linux/x86_64|Linux/amd64)
    remote_platform=linux-amd64
    remote_digest=ae1ecd212663f3693ad9edf8b1a183900c9a52d3155ba6e354237f9a0f6463fc
    ;;
esac
cat > "$remote_assets/cosign-$remote_platform" <<'EOF'
#!/bin/sh
set -eu
[ "$1" = verify-blob ]
for argument in "$@"; do
  case "$argument" in
    *.sigstore.json) cmp "$TEST_REMOTE_ASSETS/BLAKE3SUMS.txt.sigstore.json" "$argument" ;;
  esac
done
EOF
chmod 700 "$remote_assets/cosign-$remote_platform"
cat > "$remote_bin/cosign" <<'EOF'
#!/bin/sh
exit 97
EOF
cat > "$remote_bin/sha256sum" <<'EOF'
#!/bin/sh
set -eu
case "$1" in
  */remote-bin/cosign) printf '%064d  %s\n' 0 "$1" ;;
  */cosign|*/.cosign.*|*/cache/verifiers/"$TEST_REMOTE_COSIGN_DIGEST")
    if grep -Fqx corrupt "$1"; then
      printf '%064d  %s\n' 0 "$1"
    else
      printf '%s  %s\n' "$TEST_REMOTE_COSIGN_DIGEST" "$1"
    fi
    ;;
  *) exec /usr/bin/shasum -a 256 "$1" ;;
esac
EOF
cat > "$remote_bin/curl" <<'EOF'
#!/bin/sh
set -eu
output=
url=
max_time=
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) output=$2; shift ;;
    --max-time) max_time=$2; shift ;;
    https://*) url=$1 ;;
  esac
  shift
done
[ -n "$output" ] && [ -n "$url" ]
case "$url" in
  */cosign-*) [ "$max_time" -gt 120 ] ;;
esac
printf '%s\n' "$url" >> "$TEST_REMOTE_CURL_LOG"
case "$url" in
  */cosign-*)
    if [ "${TEST_REMOTE_SLOW_COSIGN:-0}" = 1 ]; then
      printf '#!/bin/sh\n' > "$output"
      # Allow the background ticker to start under a busy test runner.
      # The assertion below still requires an actual periodic progress line.
      /bin/sleep 2
    fi
    ;;
esac
cp "$TEST_REMOTE_ASSETS/${url##*/}" "$output"
EOF
chmod 700 "$remote_bin/cosign" "$remote_bin/sha256sum" "$remote_bin/curl"
export TEST_REMOTE_ASSETS="$remote_assets"
export TEST_REMOTE_COSIGN_DIGEST="$remote_digest"
export TEST_REMOTE_CURL_LOG="$remote_log"
remote_path="$remote_bin:$PATH"
PATH="$remote_path" AOS_HOME="$remote_home" AOS_ORACLE_ASSETS= \
  "$repo_root/install.sh" --check --oracle-version "$ORACLE_VERSION" \
  > "$work/remote-check.out" 2>&1
test ! -e "$remote_home"
: > "$remote_log"
PATH="$remote_path" AOS_HOME="$remote_home" AOS_ORACLE_ASSETS= \
  "$repo_root/install.sh" --host codex --plugins-only --no-install-aos --yes \
  --oracle-version "$ORACLE_VERSION" > "$work/remote-first.out" 2>&1
remote_cosign_cache="$remote_home/cache/verifiers/$remote_digest"
test -f "$remote_cosign_cache"
: > "$remote_log"
PATH="$remote_path" AOS_HOME="$remote_home" AOS_ORACLE_ASSETS= \
  "$repo_root/install.sh" --host codex --plugins-only --no-install-aos --yes \
  --oracle-version "$ORACLE_VERSION" > "$work/remote-repeat.out" 2>&1
if grep -Fq '/cosign-' "$remote_log" \
  || grep -Fq '/aos-oracle-plugins.tar.gz' "$remote_log"; then
  echo 'repeated Oracle installation redownloaded authenticated assets' >&2
  exit 1
fi
printf 'corrupt\n' > "$remote_cosign_cache"
: > "$remote_log"
PATH="$remote_path" AOS_HOME="$remote_home" AOS_ORACLE_ASSETS= \
  "$repo_root/install.sh" --host codex --plugins-only --no-install-aos --yes \
  --oracle-version "$ORACLE_VERSION" > "$work/remote-repair.out" 2>&1
grep -Fq "/cosign-$remote_platform" "$remote_log"
rm "$remote_cosign_cache"
ln -s "$remote_assets/cosign-$remote_platform" "$remote_cosign_cache"
if PATH="$remote_path" AOS_HOME="$remote_home" AOS_ORACLE_ASSETS= \
  "$repo_root/install.sh" --host codex --plugins-only --no-install-aos --yes \
  --oracle-version "$ORACLE_VERSION" > "$work/remote-symlink.out" 2>&1; then
  echo 'symlinked Oracle verifier cache was accepted' >&2
  exit 1
fi
grep -Fq 'cached Sigstore verifier is not a regular file' "$work/remote-symlink.out"
rm "$remote_cosign_cache"
cp "$remote_assets/cosign-$remote_platform" "$remote_cosign_cache"
chmod 700 "$remote_cosign_cache"
remote_progress_bin="$work/remote-progress-bin"
mkdir "$remote_progress_bin"
cat > "$remote_progress_bin/sleep" <<'EOF'
#!/bin/sh
if [ "$1" = 15 ]; then exec /bin/sleep 0.05; fi
exec /bin/sleep "$@"
EOF
chmod 700 "$remote_progress_bin/sleep"
slow_check_home="$home/slow-check/.aos"
PATH="$remote_progress_bin:$remote_path" AOS_HOME="$slow_check_home" \
  AOS_ORACLE_ASSETS= TEST_REMOTE_SLOW_COSIGN=1 \
  "$repo_root/install.sh" --check --oracle-version "$ORACLE_VERSION" \
  > "$work/remote-progress.out" 2>&1
test ! -e "$slow_check_home"
grep -Fq "[download] cosign-$remote_platform:" "$work/remote-progress.out"
: > "$TEST_LOG"

write_test_capsule() {
  state=$1
  principal=$2
  name=$3
  hash=$4
  source=$5
  installed_at=$6
  updated_at=$7
  printf '%s\n%s\n%s\n%s\n' "$hash" "$source" "$installed_at" "$updated_at" \
    > "$state/installed-$principal-$name"
}

# A caller must not be able to turn the old per-capsule approval switch back
# into a global trust bypass. Both public installer surfaces recognize the flag
# as a rejected contract and fail before resolving installer bytes or creating
# durable AOS state.
approval_canary="$work/approval-installer"
: > "$approval_canary"
chmod 700 "$approval_canary"
approval_plugin_home="$home/approval-plugin/.aos"
if AOS_HOME="$approval_plugin_home" \
  AOS_ORACLES_INSTALLER="$approval_canary" \
  "$repo_root/plugins/unicity-aos/bin/aos-install" \
  --host codex --yes --approve-untrusted >"$work/approval-plugin.out" 2>&1
then
  echo "plugin installer accepted --approve-untrusted" >&2
  exit 1
fi
grep -Fq "aos-install: ERROR: --approve-untrusted is rejected: AOS dependencies require the signed OperatorDistribution" \
  "$work/approval-plugin.out"
test ! -s "$approval_canary"
test ! -e "$approval_plugin_home"

approval_root_home="$home/approval-root/.aos"
if AOS_HOME="$approval_root_home" \
  "$repo_root/install.sh" --host codex --yes --no-install-aos \
  --approve-untrusted >"$work/approval-root.out" 2>&1
then
  echo "oracle installer accepted --approve-untrusted" >&2
  exit 1
fi
grep -Fq "aos-oracles: --approve-untrusted is rejected: AOS dependencies require the signed OperatorDistribution" \
  "$work/approval-root.out"
test ! -e "$approval_root_home"
test ! -e "$approval_root_home/runtime"
test ! -e "$approval_root_home/extensions/oracles/codex/Pack.lock"
test ! -s "$TEST_LOG"

# A value-taking option must not consume the rejected sentinel. Exercise the
# complete parser boundary before either surface can resolve installer bytes.
for sentinel_case in \
  '--aos-channel --approve-untrusted' \
  '--aos-version --approve-untrusted' \
  '--oracle-version --approve-untrusted' \
  '--aos-installer --approve-untrusted'
do
  # shellcheck disable=SC2086
  set -- $sentinel_case
  case_home="$home/parser-plugin-$1/.aos"
  if AOS_HOME="$case_home" AOS_ORACLES_INSTALLER="$approval_canary" \
    "$repo_root/plugins/unicity-aos/bin/aos-install" \
    --host codex --yes "$@" >"$work/parser-plugin.out" 2>&1
  then
    echo "plugin parser consumed sentinel in: $sentinel_case" >&2
    exit 1
  fi
  grep -Fq -- "--approve-untrusted is rejected" "$work/parser-plugin.out"
  test ! -s "$approval_canary"
  test ! -e "$case_home"

  root_case_home="$home/parser-root-$1/.aos"
  if AOS_HOME="$root_case_home" AOS_ORACLE_ASSETS="$assets" \
    "$repo_root/install.sh" --host codex --yes --no-install-aos "$@" \
    >"$work/parser-root.out" 2>&1
  then
    echo "root parser consumed sentinel in: $sentinel_case" >&2
    exit 1
  fi
  grep -Fq -- "--approve-untrusted is rejected" "$work/parser-root.out"
  test ! -e "$root_case_home"
  test ! -e "$root_case_home/runtime"
  test ! -e "$root_case_home/extensions/oracles/codex/Pack.lock"
  test ! -s "$TEST_LOG"
done

# A truncated option fails without shifting an unrelated later argument into
# its value or beginning provisioning.
for missing_option in --host --oracle-version --aos-channel --aos-version --local-assets --aos-installer; do
  missing_plugin_home="$home/missing-plugin-${missing_option#--}/.aos"
  if AOS_HOME="$missing_plugin_home" AOS_ORACLES_INSTALLER="$approval_canary" \
    "$repo_root/plugins/unicity-aos/bin/aos-install" \
    "$missing_option" >"$work/missing-plugin.out" 2>&1
  then
    echo "plugin parser accepted missing value for $missing_option" >&2
    exit 1
  fi
  test ! -s "$approval_canary"
  test ! -e "$missing_plugin_home"

  missing_root_home="$home/missing-root-${missing_option#--}/.aos"
  if AOS_HOME="$missing_root_home" AOS_ORACLE_ASSETS="$assets" \
    "$repo_root/install.sh" --host codex --yes --no-install-aos \
    "$missing_option" >"$work/missing-root.out" 2>&1
  then
    echo "root parser accepted missing value for $missing_option" >&2
    exit 1
  fi
  test ! -e "$missing_root_home"
  test ! -e "$missing_root_home/runtime"
  test ! -e "$missing_root_home/extensions/oracles/codex/Pack.lock"
  test ! -s "$TEST_LOG"
done

# The public one-command path installs only marketplace plugins. Host startup
# owns principal and capsule provisioning, so this path must not initialize or
# start AOS and must not create a pack receipt.
plugin_only_home="$home/plugins-only/.aos"
plugin_only_start=$(wc -l < "$TEST_LOG")
AOS_HOME="$plugin_only_home" \
  "$repo_root/install.sh" --plugins-only --host codex --yes --no-install-aos
tail -n "+$((plugin_only_start + 1))" "$TEST_LOG" > "$work/plugin-only.log"
grep -Eq "^codex plugin marketplace add /.*/extensions/oracles/plugins/${ORACLE_VERSION_RE}$" \
  "$work/plugin-only.log"
grep -Fq 'codex plugin add unicity-aos@unicity-aos-oracles' "$work/plugin-only.log"
if grep -Eq '^aos |^(claude|grok) ' "$work/plugin-only.log"; then
  echo "plugin-only installation provisioned AOS or another host" >&2
  exit 1
fi
test ! -e "$plugin_only_home/runtime"
test ! -e "$plugin_only_home/extensions/oracles/codex/Pack.lock"
grep -Fqx "oracle-version = \"$ORACLE_VERSION\"" "$plugin_only_home/extensions/oracles/codex/PluginRegistration.toml"
grep -Fqx 'host = "codex"' "$plugin_only_home/extensions/oracles/codex/PluginRegistration.toml"
test ! -e "$plugin_only_home/extensions/oracles/claude/PluginRegistration.toml"
test ! -e "$plugin_only_home/extensions/oracles/.install.lock"
python3 - "$plugin_only_home" "$ORACLE_VERSION" <<'PY'
import json
from pathlib import Path
import sys
plugin = Path(sys.argv[1]) / "extensions/oracles/plugins" / sys.argv[2] / "plugins/unicity-aos"
server = json.loads((plugin / ".mcp.json").read_text())["mcpServers"]["aos"]
assert server["command"] == "python3", server
assert server["args"] == [str(plugin / "bin/aos-codex-mcp"), "--principal", "codex-code"], server
assert "cwd" not in server, "do not replace the host project with the plugin directory"
PY

# b3sum prefixes glob-expanded paths with ./ in release builds. The signed
# manifest parser accepts that exact producer form while still validating the
# normalized asset allowlist.
prefixed_assets="$work/prefixed-assets"
cp -R "$assets" "$prefixed_assets"
sed 's#  #  ./#' "$assets/BLAKE3SUMS.txt" > "$prefixed_assets/BLAKE3SUMS.txt"
prefixed_home="$home/prefixed-checksums/.aos"
AOS_HOME="$prefixed_home" AOS_ORACLE_ASSETS="$prefixed_assets" \
  "$repo_root/install.sh" --plugins-only --host codex --yes --no-install-aos
test -d "$prefixed_home/extensions/oracles/plugins/$ORACLE_VERSION"

# An existing unrelated host pack is private state. Installing Codex must not
# inspect, rewrite, remove, or provision Claude/Grok.
mkdir -p "$AOS_HOME/extensions/oracles/claude"
printf 'existing claude pack\n' > "$work/claude-before"
cp "$work/claude-before" "$AOS_HOME/extensions/oracles/claude/private-state"
codex_start=$(wc -l < "$TEST_LOG")

"$repo_root/install.sh" --host codex --yes --no-install-aos --result-file "$work/provisioned.json"
python3 - "$work/provisioned.json" "$AOS_HOME" <<'PY'
import json, pathlib, sys
result = json.loads(pathlib.Path(sys.argv[1]).read_text())
assert result == {"schema": "aos-oracle-provisioning.v1", "hosts": [
    {"host": "codex", "principal": "codex-code"}
]}, result
receipt = (pathlib.Path(sys.argv[2]) / "extensions/oracles/codex/current/Receipt.toml").read_text().splitlines()
assert 'host = "codex"' in receipt
assert 'principal = "codex-code"' in receipt
PY
if "$repo_root/install.sh" --plugins-only --result-file "$work/invalid-result.json" \
  >"$work/invalid-result.log" 2>&1; then
  echo "plugins-only produced a provisioning result" >&2
  exit 1
fi
test ! -e "$work/invalid-result.json"

codex_marketplace_root=$(cat "$TEST_STATE/codex-marketplace-root")
[ "$codex_marketplace_root" = "$AOS_HOME/extensions/oracles/plugins/$ORACLE_VERSION" ]
[ -d "$codex_marketplace_root" ]
tail -n "+$((codex_start + 1))" "$TEST_LOG" > "$work/codex-only.log"
cmp "$work/claude-before" "$AOS_HOME/extensions/oracles/claude/private-state"
if grep -Eq '^(claude|grok) ' "$work/codex-only.log" \
  || grep -Eq 'group (show|create) (claude|grok)' "$work/codex-only.log" \
  || grep -Eq 'agent (show|create|modify) (claude-code|grok-code)' "$work/codex-only.log"
then
  echo "Codex installation touched another oracle host" >&2
  exit 1
fi

lock="$AOS_HOME/extensions/oracles/codex/Pack.lock"
cmp "$assets/codex.toml" "$lock"
test ! -e "$home/.astrid"
test ! -e "$AOS_HOME/runtime/bin"
grep -Fq 'aos status --json' "$TEST_LOG"
# Capsule metadata is authenticated by the booted default principal, while the
# agent label selects the projection being inspected.
capsule_query_pattern='^aos --principal default capsule show [A-Za-z0-9][A-Za-z0-9._-]* --agent (default|claude-code|codex-code|grok-code) --format toml$'
capsule_queries=$(grep -Ec "$capsule_query_pattern" "$TEST_LOG")
[ "$capsule_queries" -gt 0 ]
if grep -Eq '^aos capsule show ' "$TEST_LOG"; then
  echo "capsule metadata query omitted global --principal" >&2
  exit 1
fi
while read -r _query _flag _query_principal _capsule _show _name _agent_flag label_principal _format _toml; do
  [ -n "$label_principal" ]
done < <(grep -E "$capsule_query_pattern" "$TEST_LOG")
grep -Fq 'aos --principal default init --yes' "$TEST_LOG"
[ "$(grep -Fc 'aos --principal default init --yes' "$TEST_LOG")" -eq 1 ]
grep -Fq 'aos --principal default start' "$TEST_LOG"
grep -Fq 'aos --principal default stop' "$TEST_LOG"
first_start=$(grep -n 'aos --principal default start' "$work/codex-only.log" | head -n1 | cut -d: -f1)
first_capsule_query=$(grep -n ' capsule show ' "$work/codex-only.log" | head -n1 | cut -d: -f1)
first_stop=$(grep -n 'aos --principal default stop' "$work/codex-only.log" | head -n1 | cut -d: -f1)
test "$first_start" -lt "$first_capsule_query"
test "$first_capsule_query" -lt "$first_stop"
test ! -e "$AOS_HOME/runtime-running"

# If another owner takes over after preflight, restoration must not stop that
# process merely because this invocation started the prior daemon.
concurrent_home="$home/concurrent-runtime/.aos"
concurrent_state="$work/concurrent-runtime-state"
mkdir -p "$concurrent_state"
TEST_STATE="$concurrent_state" AOS_HOME="$concurrent_home" \
  TEST_RUNTIME_PID_SWITCH=9999 "$repo_root/install.sh" \
  --host codex --yes --no-install-aos
test -f "$concurrent_home/runtime-running"
test "$(sed -n '1p' "$concurrent_home/runtime-pid")" = 9999
if grep -Fq 'aos --principal default status' "$TEST_LOG"; then
  echo "installer used the principal-scoped status probe" >&2
  exit 1
fi
if grep -Eq '^aos .* (capsule install|distro apply)( |$)' "$TEST_LOG"; then
  echo "oracle host provisioning bypassed the signed operator distribution" >&2
  exit 1
fi
grep -Fq 'aos --principal default agent create codex-code' "$TEST_LOG"
grep -Fq 'aos --principal default agent create codex-code --group codex --yes' "$TEST_LOG"
if grep -Fq -- '--bare' "$TEST_LOG"; then
  echo "oracle principal used the unshipped per-agent distro bypass" >&2
  exit 1
fi
if grep -Fq -- '--inherit-from' "$TEST_LOG"; then
  echo "oracle principal inherited another principal's state" >&2
  exit 1
fi
grep -Fq -- '--add-capsule aos-mcp' "$TEST_LOG"
grep -Fq -- '--add-capsule aos-hook-adapter-oracle' "$TEST_LOG"
grep -Fq -- '--add-capsule aos-skills' "$TEST_LOG"
grep -Fq -- '--add-capsule aos-forge' "$TEST_LOG"
grep -Eq "^codex plugin marketplace add /.*/extensions/oracles/plugins/${ORACLE_VERSION_RE}$" "$TEST_LOG"
grep -Fq 'codex plugin add unicity-aos@unicity-aos-oracles' "$TEST_LOG"
test -d "$AOS_HOME/extensions/oracles/plugins/$ORACLE_VERSION"
test -L "$AOS_HOME/extensions/oracles/codex/current"
test -f "$AOS_HOME/extensions/oracles/codex/current/Receipt.toml"
test -f "$AOS_HOME/extensions/oracles/codex/current/ManagedCapsules.toml"
adapter_hash=$(sed -n '1p' "$TEST_STATE/installed-codex-code-aos-hook-adapter-oracle")
adapter_source=$(printf '%s\n' "$adapter_hash" | sed -E 's/^(.{8})(.{4})(.{4})(.{4})(.{12}).*$/\1-\2-\3-\4-\5/')
test "$(cat "$TEST_STATE/hook-binding-codex-code")" \
  = "AOS_ORACLE_ADAPTER_SOURCE_ID=$adapter_source"
grep -Fq 'source = "local"' "$AOS_HOME/extensions/oracles/codex/current/Receipt.toml"
test "$(cat "$AOS_HOME/extensions/oracles/codex/current/ManagedCapsules.toml")" \
  = 'schema-version = 1'
test -f "$TEST_STATE/installed-codex-code-aos-mcp"
test -f "$TEST_STATE/installed-codex-code-aos-skills"
test -f "$TEST_STATE/installed-codex-code-aos-forge"
test -f "$TEST_STATE/granted-codex-code-aos-mcp"
test -f "$TEST_STATE/granted-codex-code-aos-hook-adapter-oracle"
test -f "$TEST_STATE/granted-codex-code-aos-skills"
test -f "$TEST_STATE/granted-codex-code-aos-forge"
test ! -e "$AOS_HOME/extensions/oracles/.install.lock"

# Capsule identity preflight must enter the canonical product workspace before
# the first real AOS read. This launches the assembled manual install from an
# unrelated project directory and makes the fake AOS reject capsule metadata
# reads from any other cwd; the production path therefore fails on the old
# ordering and passes only when workspace entry precedes `capsule show`.
workspace_order_home="$home/workspace-order/.aos"
workspace_order_state="$work/workspace-order-state"
workspace_order_cwd="$work/workspace-order-cwd"
workspace_order_cwd_log="$work/workspace-order-cwd.log"
mkdir -p "$workspace_order_state" "$workspace_order_cwd"
if ! (
  cd "$workspace_order_cwd"
  TEST_CAPSULE_SHOW_CWD_LOG="$workspace_order_cwd_log" \
  TEST_REQUIRE_PRODUCT_WORKSPACE=1 TEST_STATE="$workspace_order_state" \
  AOS_HOME="$workspace_order_home" \
    "$repo_root/install.sh" --host claude --yes --no-install-aos
); then
  echo "capsule identity preflight ran outside the product workspace" >&2
  exit 1
fi
test -s "$workspace_order_cwd_log"
while IFS= read -r capsule_show_cwd; do
  test "$capsule_show_cwd" = "$workspace_order_home/runtime"
done < "$workspace_order_cwd_log"
test -f "$workspace_order_state/installed-claude-code-aos-mcp"
test -f "$workspace_order_home/extensions/oracles/claude/Pack.lock"
test ! -e "$workspace_order_home/extensions/oracles/.install.lock"

# AOS-owned optional services are resolved from the active signed product
# release. Older compatible AOS releases can omit Forge while the generic
# skills index remains required and granted.
without_forge_assets="$work/product-without-forge"
without_forge_state="$work/state-without-forge"
without_forge_home="$home/without-forge/.aos"
mkdir -p "$without_forge_state"
cp -R "$product_assets" "$without_forge_assets"
rm "$without_forge_assets/capsules/aos-forge.capsule"
grep -Fvx 'aos-forge.capsule' "$product_assets/capsule-assets.txt" \
  > "$without_forge_assets/capsule-assets.txt"
grep -Fv 'aos-forge' "$product_assets/Distro.toml" \
  > "$without_forge_assets/Distro.toml"
without_forge_start=$(wc -l < "$TEST_LOG")
TEST_STATE="$without_forge_state" TEST_PRODUCT_ASSETS="$without_forge_assets" \
  AOS_HOME="$without_forge_home" \
  "$repo_root/install.sh" --host codex --yes --no-install-aos
tail -n "+$((without_forge_start + 1))" "$TEST_LOG" > "$work/without-forge.log"
grep -Fq -- '--add-capsule aos-skills' "$work/without-forge.log"
if grep -Fq -- '--add-capsule aos-forge' "$work/without-forge.log"; then
  echo "optional Forge was granted when the active AOS release did not ship it" >&2
  exit 1
fi
test -f "$without_forge_state/installed-codex-code-aos-skills"
test ! -e "$without_forge_state/installed-codex-code-aos-forge"

for required_service in aos-skills aos-hook-adapter-oracle; do
without_skills_assets="$work/product-without-$required_service"
without_skills_state="$work/state-without-$required_service"
without_skills_home="$home/without-$required_service/.aos"
mkdir -p "$without_skills_state"
cp -R "$product_assets" "$without_skills_assets"
rm "$without_skills_assets/capsules/$required_service.capsule"
grep -Fvx "$required_service.capsule" "$product_assets/capsule-assets.txt" \
  > "$without_skills_assets/capsule-assets.txt"
grep -Fv "$required_service" "$product_assets/Distro.toml" \
  > "$without_skills_assets/Distro.toml"
without_skills_start=$(wc -l < "$TEST_LOG")
if TEST_STATE="$without_skills_state" TEST_PRODUCT_ASSETS="$without_skills_assets" \
  AOS_HOME="$without_skills_home" \
  "$repo_root/install.sh" --host codex --yes --no-install-aos
then
  echo "host pack accepted an AOS release without required $required_service" >&2
  exit 1
fi
tail -n "+$((without_skills_start + 1))" "$TEST_LOG" > "$work/without-skills.log"
if grep -Eq '^aos .* init( |$)|capsule install .*/aos-mcp\.capsule|distro apply|^codex ' "$work/without-skills.log"; then
  echo "required AOS dependency failure mutated the Oracle pack or host plugin" >&2
  exit 1
fi
test ! -e "$without_skills_home/extensions/oracles/codex/current"
done

# A same-ID user capsule is not a valid substitute for the signed AOS service.
# Reject the transaction before the immutable Oracle receipt or a grant lands.
local_skills_state="$work/state-local-skills"
local_skills_home="$home/local-skills/.aos"
mkdir -p "$local_skills_state"
write_test_capsule "$local_skills_state" codex-code aos-skills \
  aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa \
  /tmp/user/aos-skills.capsule \
  2026-07-19T12:00:00+00:00 2026-07-19T12:00:00+00:00
local_skills_start=$(wc -l < "$TEST_LOG")
if TEST_STATE="$local_skills_state" AOS_HOME="$local_skills_home" \
  "$repo_root/install.sh" --host codex --yes --no-install-aos
then
  echo "same-ID foreign AOS capsule was accepted as operator distribution state" >&2
  exit 1
fi
tail -n "+$((local_skills_start + 1))" "$TEST_LOG" > "$work/local-skills.log"
if grep -Fq -- '--add-capsule aos-skills' "$work/local-skills.log"; then
  echo "same-ID local skills capsule was auto-granted as an AOS dependency" >&2
  exit 1
fi
if grep -Fq 'aos --principal default init --yes' "$work/local-skills.log"; then
  echo "same-ID foreign AOS capsule triggered operator-distribution mutation" >&2
  exit 1
fi
test ! -e "$local_skills_state/granted-codex-code-aos-skills"
test ! -e "$local_skills_home/extensions/oracles/codex/current"
test ! -e "$local_skills_state/default-initialized"
test ! -e "$local_skills_state/agent-codex-code"
test ! -e "$local_skills_state/installed-codex-code-aos-mcp"
test ! -e "$local_skills_home/runtime"
test ! -e "$local_skills_home/runtime/etc/profiles/default.toml"
test ! -e "$local_skills_home/extensions/oracles/plugins/$ORACLE_VERSION"
test "$(sed -n '2p' "$local_skills_state/installed-codex-code-aos-skills")" \
  = /tmp/user/aos-skills.capsule

# A malformed installed identity is not the same as an absent capsule. It must
# stop before workspace selection or default first-boot can mutate AOS state.
malformed_identity_state="$work/malformed-identity-state"
malformed_identity_home="$home/malformed-identity/.aos"
malformed_identity_start=$(wc -l < "$TEST_LOG")
mkdir -p "$malformed_identity_state"
write_test_capsule "$malformed_identity_state" default aos-skills \
  zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz \
  "$product_assets/capsules/aos-skills.capsule" \
  2026-09-03T00:00:00+00:00 2026-09-03T00:00:00+00:00
if TEST_STATE="$malformed_identity_state" AOS_HOME="$malformed_identity_home" \
  "$repo_root/install.sh" --host codex --yes --no-install-aos \
  >"$work/malformed-identity-direct.out" 2>&1
then
  echo "malformed default AOS capsule identity was treated as absent" >&2
  exit 1
fi
grep -Fq 'has a malformed identity' "$work/malformed-identity-direct.out"
tail -n "+$((malformed_identity_start + 1))" "$TEST_LOG" \
  > "$work/malformed-identity.log"
test ! -e "$malformed_identity_state/default-initialized"
test ! -e "$malformed_identity_state/agent-codex-code"
test ! -e "$malformed_identity_state/granted-codex-code-aos-skills"
test ! -e "$malformed_identity_home/runtime"
test ! -e "$malformed_identity_home/extensions/oracles/plugins/$ORACLE_VERSION"
test ! -e "$malformed_identity_home/extensions/oracles/codex/current"

# An RC update notice does not turn the exact absent-capsule response into
# a transport failure. Provisioning must still create the selected host only.
rc_notice_home="$home/rc-notice/.aos"
rc_notice_state="$work/rc-notice-state"
mkdir -p "$rc_notice_state"
TEST_CAPSULE_SHOW_NOTICE='! Update available: v2026.10.0-rc.6 → v2026.10.0. Run `astrid update --channel dev` to upgrade.' \
  TEST_STATE="$rc_notice_state" AOS_HOME="$rc_notice_home" \
  "$repo_root/install.sh" --host codex --yes --no-install-aos \
  >"$work/rc-notice.out" 2>&1
test -e "$rc_notice_state/agent-codex-code"
test -e "$rc_notice_home/extensions/oracles/codex/current"
test ! -e "$rc_notice_state/agent-claude-code"
test ! -e "$rc_notice_state/agent-grok-code"

# A failed read is not proof of absence. Even with no prior capsule record,
# a daemon/transport failure must stop before AOS workspace selection, first
# boot, principal creation, grants, snapshot activation, or any receipt state.
unreadable_show_state="$work/unreadable-show-state"
unreadable_show_home="$home/unreadable-show/.aos"
unreadable_show_start=$(wc -l < "$TEST_LOG")
mkdir -p "$unreadable_show_state"
if TEST_CAPSULE_SHOW_FAILURE=1 TEST_STATE="$unreadable_show_state" \
  AOS_HOME="$unreadable_show_home" "$repo_root/install.sh" \
  --host codex --yes --no-install-aos \
  >"$work/unreadable-show.out" 2>&1
then
  echo "failed capsule-show read was treated as an absent capsule" >&2
  exit 1
fi
grep -Fq "could not read AOS capsule 'aos-mcp' for codex-code" \
  "$work/unreadable-show.out"
tail -n "+$((unreadable_show_start + 1))" "$TEST_LOG" \
  > "$work/unreadable-show.log"
if grep -Fq 'aos --principal default init --yes' "$work/unreadable-show.log"; then
  echo "failed capsule-show read triggered first-boot mutation" >&2
  exit 1
fi
test ! -e "$unreadable_show_state/default-initialized"
test ! -e "$unreadable_show_state/agent-codex-code"
test ! -e "$unreadable_show_state/granted-codex-code-aos-mcp"
test ! -e "$unreadable_show_home/runtime"
test ! -e "$unreadable_show_home/extensions/oracles/plugins/$ORACLE_VERSION"
test ! -e "$unreadable_show_home/extensions/oracles/codex/current"
test ! -e "$unreadable_show_home/extensions/oracles/codex/Pack.lock"

# A source can look correct while its recorded byte identity disagrees with the
# authenticated default. That disagreement stops the transaction before init,
# principal creation, grants, snapshot activation, or any receipt state.
identity_mismatch_home="$home/identity-mismatch/.aos"
identity_mismatch_state="$work/identity-mismatch-state"
identity_release="$identity_mismatch_home/releases/2026.9.1"
identity_artifact="$identity_release/capsules/aos-mcp.capsule"
mkdir -p "$identity_mismatch_state" "$identity_release/capsules"
cp -R "$product_assets/." "$identity_release/"
printf 'release artifact\n' > "$identity_artifact"
write_test_capsule "$identity_mismatch_state" default aos-mcp \
  1111111111111111111111111111111111111111111111111111111111111111 \
  "$identity_artifact" \
  2026-09-03T00:00:00+00:00 2026-09-03T00:00:00+00:00
write_test_capsule "$identity_mismatch_state" codex-code aos-mcp \
  2222222222222222222222222222222222222222222222222222222222222222 \
  "$identity_artifact" \
  2026-09-03T00:00:00+00:00 2026-09-03T00:00:00+00:00
identity_start=$(wc -l < "$TEST_LOG")
if TEST_STATE="$identity_mismatch_state" AOS_HOME="$identity_mismatch_home" \
  TEST_NO_PRODUCT_INSTALL=1 \
  "$repo_root/install.sh" --host codex --yes --no-install-aos
then
  echo "disagreeing default and host capsule hashes were accepted" >&2
  exit 1
fi
tail -n "+$((identity_start + 1))" "$TEST_LOG" > "$work/identity-mismatch.log"
if grep -Fq 'aos --principal default init --yes' "$work/identity-mismatch.log"; then
  echo "identity disagreement triggered first-boot mutation" >&2
  exit 1
fi
test ! -e "$identity_mismatch_state/default-initialized"
test ! -e "$identity_mismatch_state/agent-codex-code"
test ! -e "$identity_mismatch_state/granted-codex-code-aos-mcp"
test -d "$identity_mismatch_home/runtime"
test ! -e "$identity_mismatch_home/runtime/etc/profiles/default.toml"
test ! -e "$identity_mismatch_home/extensions/oracles/plugins/$ORACLE_VERSION"
test ! -e "$identity_mismatch_home/extensions/oracles/codex/current"

# A prior Oracle-managed AOS dependency may move onto the current signed
# distro. The actual host hash must equal the authenticated ManagedCapsules
# record; a receipt does not authorize foreign same-ID bytes, and grant must
# not preserve the stale managed package.
managed_mcp_hash=a2e772db86cbbc1a19a86033254f9379a01fe2c07258bc419793316f9d40e95e
product_mcp_hash=$(tar -xOf "$product_assets/capsules/aos-mcp.capsule" aos_mcp.wasm \
  | b3sum | awk '{print $1}')
product_hook_hash=$(tar -xOf "$product_assets/capsules/aos-hook-adapter-oracle.capsule" aos_hook_adapter_oracle.wasm \
  | b3sum | awk '{print $1}')
product_skills_hash=$(tar -xOf "$product_assets/capsules/aos-skills.capsule" aos_skills.wasm \
  | b3sum | awk '{print $1}')
product_forge_hash=$(tar -xOf "$product_assets/capsules/aos-forge.capsule" aos_forge.wasm \
  | b3sum | awk '{print $1}')
[ "$product_mcp_hash" != "$managed_mcp_hash" ]
prior_ce_version=2026.1.3
prior_ce_assets="$work/prior-ce-assets"
mkdir -p "$prior_ce_assets/capsules"
for capsule in aos-skills aos-forge; do
  capsule_stage="$work/prior-ce-capsule-$capsule"
  mkdir -p "$capsule_stage"
  capsule_member=$(printf '%s\n' "$capsule" | tr '-' '_')
  printf 'prior unicity-ce %s fixture for %s\n' "$prior_ce_version" "$capsule" \
    > "$capsule_stage/$capsule_member.wasm"
  COPYFILE_DISABLE=1 tar -czf "$prior_ce_assets/capsules/$capsule.capsule" \
    -C "$capsule_stage" "$capsule_member.wasm"
done
prior_skills_hash=$(tar -xOf "$prior_ce_assets/capsules/aos-skills.capsule" aos_skills.wasm \
  | b3sum | awk '{print $1}')
prior_forge_hash=$(tar -xOf "$prior_ce_assets/capsules/aos-forge.capsule" aos_forge.wasm \
  | b3sum | awk '{print $1}')
[ "$prior_skills_hash" != "$product_skills_hash" ]
[ "$prior_forge_hash" != "$product_forge_hash" ]
plant_prior_ce_release() {
  plant_home=$1
  plant_release="$plant_home/releases/$prior_ce_version"
  mkdir -p "$plant_release/capsules"
  cat > "$plant_release/Distro.toml" <<EOF
schema-version = 1

[distro]
id = "unicity-ce"
version = "$prior_ce_version"

[[capsule]]
name = "aos-skills"
source = "capsules/aos-skills.capsule"

[[capsule]]
name = "aos-forge"
source = "capsules/aos-forge.capsule"
EOF
  printf '%s\n' aos-skills.capsule aos-forge.capsule > "$plant_release/capsule-assets.txt"
  cp "$prior_ce_assets/capsules/aos-skills.capsule" "$plant_release/capsules/"
  cp "$prior_ce_assets/capsules/aos-forge.capsule" "$plant_release/capsules/"
}
plant_current_ce_release() {
  plant_home=$1
  plant_release="$plant_home/releases/2026.9.1"
  mkdir -p "$plant_release"
  cp -R "$product_assets/." "$plant_release/"
}
plant_prior_managed_aos_mcp() {
  plant_home=$1
  plant_host=$2
  plant_principal=$3
  plant_receipt="$plant_home/extensions/oracles/$plant_host/releases/0.2.6"
  mkdir -p "$plant_receipt"
  cat > "$plant_receipt/Pack.lock" <<EOF
schema-version = 1

[pack]
version = "0.2.6"
host = "$plant_host"
principal = "$plant_principal"

[[aos-capsule]]
name = "aos-skills"
availability = "required"

[[aos-capsule]]
name = "aos-forge"
availability = "if-present"

[[capsule]]
name = "aos-mcp"
asset = "aos-mcp.capsule"
wasm-blake3 = "$managed_mcp_hash"
EOF
  cat > "$plant_receipt/Receipt.toml" <<EOF
schema-version = 1
oracle-version = "0.2.6"
host = "$plant_host"
principal = "$plant_principal"
source = "release"
EOF
  cat > "$plant_receipt/ManagedCapsules.toml" <<EOF
schema-version = 1

[[capsule]]
name = "aos-mcp"
wasm-hash = "$managed_mcp_hash"
EOF
  ln -sfn releases/0.2.6 "$plant_home/extensions/oracles/$plant_host/current"
  ln -sfn current/Pack.lock "$plant_home/extensions/oracles/$plant_host/Pack.lock"
}

# Updating the product binaries does not refresh the default principal's
# installed capsules. First-time Oracle setup must recognize the exact old
# product bytes without requiring an Oracle receipt that does not exist yet.
stale_default_home="$home/stale-default/.aos"
stale_default_state="$work/stale-default-state"
mkdir -p "$stale_default_state" "$stale_default_home/runtime/var"
: > "$stale_default_home/runtime-running"
printf 'keep-user-data\n' > "$stale_default_home/runtime/var/sentinel"
plant_prior_ce_release "$stale_default_home"
plant_current_ce_release "$stale_default_home"
write_test_capsule "$stale_default_state" default aos-skills \
  "$prior_skills_hash" "aos://capsule/$prior_skills_hash" \
  2026-01-03T00:00:00+00:00 2026-01-03T00:00:00+00:00
TEST_STATE="$stale_default_state" AOS_HOME="$stale_default_home" \
  "$repo_root/install.sh" --host claude --yes --no-install-aos
test "$(sed -n '1p' "$stale_default_state/installed-default-aos-skills")" \
  = "$product_skills_hash"
test "$(sed -n '1p' "$stale_default_state/installed-claude-code-aos-skills")" \
  = "$product_skills_hash"
test "$(cat "$stale_default_home/runtime/var/sentinel")" = keep-user-data

# Recognizing one old product member must not refresh anything if a later
# dependency has unknown bytes. Preserve the original state on preflight error.
mixed_default_home="$home/mixed-default/.aos"
mixed_default_state="$work/mixed-default-state"
mkdir -p "$mixed_default_state" "$mixed_default_home"
: > "$mixed_default_home/runtime-running"
plant_prior_ce_release "$mixed_default_home"
plant_current_ce_release "$mixed_default_home"
write_test_capsule "$mixed_default_state" default aos-skills \
  "$prior_skills_hash" "aos://capsule/$prior_skills_hash" \
  2026-01-03T00:00:00+00:00 2026-01-03T00:00:00+00:00
write_test_capsule "$mixed_default_state" default aos-forge \
  2222222222222222222222222222222222222222222222222222222222222222 \
  aos://capsule/foreign-forge \
  2026-01-03T00:00:00+00:00 2026-01-03T00:00:00+00:00
if TEST_STATE="$mixed_default_state" AOS_HOME="$mixed_default_home" \
  "$repo_root/install.sh" --host claude --yes --no-install-aos \
  >"$work/mixed-default.out" 2>&1
then
  echo 'unknown default dependency was accepted during product upgrade' >&2
  exit 1
fi
grep -Fq "default AOS capsule dependency 'aos-forge' differs" "$work/mixed-default.out"
test "$(sed -n '1p' "$mixed_default_state/installed-default-aos-skills")" \
  = "$prior_skills_hash"
test ! -e "$mixed_default_state/agent-claude-code"

for managed_host in claude codex grok; do
  case "$managed_host" in
    claude) managed_principal=claude-code ;;
    codex) managed_principal=codex-code ;;
    grok) managed_principal=grok-code ;;
  esac
  mismatch_state="$work/managed-mismatch-$managed_host-state"
  mismatch_home="$home/managed-mismatch-$managed_host/.aos"
  mkdir -p "$mismatch_state" "$mismatch_home"
  : > "$mismatch_home/runtime-running"
  : > "$mismatch_state/group-$managed_host"
  : > "$mismatch_state/agent-$managed_principal"
  plant_prior_managed_aos_mcp "$mismatch_home" "$managed_host" "$managed_principal"
  plant_prior_ce_release "$mismatch_home"
  plant_current_ce_release "$mismatch_home"
  write_test_capsule "$mismatch_state" "$managed_principal" aos-mcp \
    2222222222222222222222222222222222222222222222222222222222222222 \
    "aos://capsule/foreign-aos-mcp" \
    2026-09-03T00:00:00+00:00 2026-09-03T00:00:00+00:00
  mismatch_start=$(wc -l < "$TEST_LOG")
  if TEST_STATE="$mismatch_state" AOS_HOME="$mismatch_home" \
    "$repo_root/install.sh" --host "$managed_host" --yes --no-install-aos \
    >"$work/managed-mismatch-$managed_host.out" 2>&1
  then
    echo "foreign host hash with a prior managed receipt was accepted for $managed_host" >&2
    exit 1
  fi
  grep -Fq "differs from the signed operator distribution" \
    "$work/managed-mismatch-$managed_host.out"
  tail -n "+$((mismatch_start + 1))" "$TEST_LOG" \
    > "$work/managed-mismatch-$managed_host.log"
  if grep -Fq 'aos --principal default init --yes' \
    "$work/managed-mismatch-$managed_host.log"
  then
    echo "unmanaged $managed_host capsule mismatch triggered operator-distribution mutation" >&2
    exit 1
  fi
  if grep -Eq 'capsule install|distro apply' "$work/managed-mismatch-$managed_host.log"; then
    echo "unmanaged $managed_host capsule mismatch installed replacement bytes" >&2
    exit 1
  fi
  test ! -e "$mismatch_state/granted-$managed_principal-aos-mcp"
  test ! -e "$mismatch_home/extensions/oracles/plugins/$ORACLE_VERSION"
  test "$(readlink "$mismatch_home/extensions/oracles/$managed_host/current")" \
    = releases/0.2.6
  test "$(sed -n '1p' "$mismatch_state/installed-$managed_principal-aos-mcp")" \
    = 2222222222222222222222222222222222222222222222222222222222222222
done

for managed_host in claude codex grok; do
  case "$managed_host" in
    claude) managed_principal=claude-code ;;
    codex) managed_principal=codex-code ;;
    grok) managed_principal=grok-code ;;
  esac
  upgrade_state="$work/managed-upgrade-$managed_host-state"
  upgrade_home="$home/managed-upgrade-$managed_host/.aos"
  mkdir -p "$upgrade_state" "$upgrade_home"
  : > "$upgrade_home/runtime-running"
  : > "$upgrade_state/group-$managed_host"
  : > "$upgrade_state/agent-$managed_principal"
  plant_prior_managed_aos_mcp "$upgrade_home" "$managed_host" "$managed_principal"
  plant_prior_ce_release "$upgrade_home"
  plant_current_ce_release "$upgrade_home"
  mkdir -p "$upgrade_home/receipts" \
    "$upgrade_home/runtime/etc/profiles" \
    "$upgrade_home/runtime/var"
  printf 'default-receipt-bytes\n' > "$upgrade_home/receipts/unicity-ce.active.json"
  printf 'default-profile\n' > "$upgrade_home/runtime/etc/profiles/default.toml"
  printf 'custom-data\n' > "$upgrade_home/runtime/var/custom.dat"
  printf 'existing-lock\n' > "$upgrade_home/runtime/Distro.lock"
  write_test_capsule "$upgrade_state" default aos-mcp \
    "$product_mcp_hash" \
    "$upgrade_home/releases/2026.9.1/capsules/aos-mcp.capsule" \
    2026-09-01T00:00:00+00:00 2026-09-01T00:00:00+00:00
  write_test_capsule "$upgrade_state" default aos-skills \
    "$product_skills_hash" \
    "$upgrade_home/releases/2026.9.1/capsules/aos-skills.capsule" \
    2026-09-01T00:00:00+00:00 2026-09-01T00:00:00+00:00
  write_test_capsule "$upgrade_state" default aos-hook-adapter-oracle \
    "$product_hook_hash" \
    "$upgrade_home/releases/2026.9.1/capsules/aos-hook-adapter-oracle.capsule" \
    2026-09-01T00:00:00+00:00 2026-09-01T00:00:00+00:00
  write_test_capsule "$upgrade_state" default aos-forge \
    "$product_forge_hash" \
    "$upgrade_home/releases/2026.9.1/capsules/aos-forge.capsule" \
    2026-09-01T00:00:00+00:00 2026-09-01T00:00:00+00:00
  write_test_capsule "$upgrade_state" "$managed_principal" aos-mcp \
    "$managed_mcp_hash" \
    "aos://capsule/$managed_mcp_hash" \
    2026-07-17T23:13:33+00:00 2026-07-17T23:13:33+00:00
  write_test_capsule "$upgrade_state" "$managed_principal" aos-skills \
    "$prior_skills_hash" \
    "aos://capsule/$prior_skills_hash" \
    2026-07-17T23:13:33+00:00 2026-07-17T23:13:33+00:00
  write_test_capsule "$upgrade_state" "$managed_principal" aos-forge \
    "$prior_forge_hash" \
    "aos://capsule/$prior_forge_hash" \
    2026-07-17T23:13:33+00:00 2026-07-17T23:13:33+00:00
  : > "$upgrade_state/granted-$managed_principal-aos-mcp"
  : > "$upgrade_state/granted-$managed_principal-aos-skills"
  : > "$upgrade_state/granted-$managed_principal-aos-forge"
  upgrade_start=$(wc -l < "$TEST_LOG")
  TEST_STATE="$upgrade_state" AOS_HOME="$upgrade_home" \
    "$repo_root/install.sh" --host "$managed_host" --yes --no-install-aos
  tail -n "+$((upgrade_start + 1))" "$TEST_LOG" \
    > "$work/managed-upgrade-$managed_host.log"
  if grep -Fq 'aos --principal default init --yes' \
    "$work/managed-upgrade-$managed_host.log"
  then
    echo "current default $managed_host distro was re-applied during managed upgrade" >&2
    exit 1
  fi
  grep -Eq "distro apply --yes --capsule aos-mcp" \
    "$work/managed-upgrade-$managed_host.log"
  grep -Eq "distro apply --yes --capsule aos-skills" \
    "$work/managed-upgrade-$managed_host.log"
  grep -Eq "distro apply --yes --capsule aos-forge" \
    "$work/managed-upgrade-$managed_host.log"
  if grep -Eq 'capsule install .*/aos-(mcp|skills|forge)\.capsule' \
    "$work/managed-upgrade-$managed_host.log"
  then
    echo "managed $managed_host upgrade used host-principal capsule install" >&2
    exit 1
  fi
  test "$(sed -n '1p' "$upgrade_state/installed-$managed_principal-aos-mcp")" \
    = "$product_mcp_hash"
  test "$(sed -n '1p' "$upgrade_state/installed-$managed_principal-aos-skills")" \
    = "$product_skills_hash"
  test "$(sed -n '1p' "$upgrade_state/installed-$managed_principal-aos-forge")" \
    = "$product_forge_hash"
  test "$(sed -n '1p' "$upgrade_state/installed-default-aos-mcp")" \
    = "$product_mcp_hash"
  test "$(sed -n '1p' "$upgrade_state/installed-default-aos-skills")" \
    = "$product_skills_hash"
  test -f "$upgrade_state/granted-$managed_principal-aos-mcp"
  # Older Oracle packs omitted this dependency. Upgrade must grant it even
  # when the host principal and the other managed capsules already exist.
  test -f "$upgrade_state/granted-$managed_principal-aos-hook-adapter-oracle"
  test -f "$upgrade_state/granted-$managed_principal-aos-skills"
  test -f "$upgrade_state/granted-$managed_principal-aos-forge"
  test -f "$upgrade_home/runtime-running"
  test "$(cat "$upgrade_home/receipts/unicity-ce.active.json")" = default-receipt-bytes
  test "$(cat "$upgrade_home/runtime/etc/profiles/default.toml")" = default-profile
  test "$(cat "$upgrade_home/runtime/var/custom.dat")" = custom-data
  test "$(cat "$upgrade_home/runtime/Distro.lock")" = existing-lock
  test "$(sed -n '3p' "$upgrade_state/installed-$managed_principal-aos-mcp")" \
    = '2026-07-17T23:13:33+00:00'
  test -f "$upgrade_home/extensions/oracles/$managed_host/releases/$ORACLE_VERSION/Receipt.toml"
  test "$(readlink "$upgrade_home/extensions/oracles/$managed_host/current")" \
    = "releases/$ORACLE_VERSION"
done

# Host-principal capsule install of a signed distro member is ForeignRuntime.
foreign_install_state="$work/foreign-install-state"
foreign_install_home="$home/foreign-install/.aos"
mkdir -p "$foreign_install_state" "$foreign_install_home/releases/2026.9.1/capsules"
: > "$foreign_install_home/runtime-running"
cp "$product_assets/capsules/aos-mcp.capsule" \
  "$foreign_install_home/releases/2026.9.1/capsules/"
if TEST_STATE="$foreign_install_state" AOS_HOME="$foreign_install_home" \
  aos --principal claude-code capsule install \
  "$foreign_install_home/releases/2026.9.1/capsules/aos-mcp.capsule" \
  >"$work/foreign-install.out" 2>&1
then
  echo "host-principal capsule install of aos-mcp was accepted" >&2
  exit 1
fi
grep -Fq 'signed by another runtime' "$work/foreign-install.out"
grep -Fq 'capsule install authority was not approved' "$work/foreign-install.out"
test ! -e "$foreign_install_state/installed-claude-code-aos-mcp"

# A later named refresh failure must exit nonzero without uninstalling grants
# or rewriting default identities.
partial_state="$work/managed-partial-codex-state"
partial_home="$home/managed-partial-codex/.aos"
mkdir -p "$partial_state" "$partial_home"
: > "$partial_home/runtime-running"
: > "$partial_state/group-codex"
: > "$partial_state/agent-codex-code"
plant_prior_managed_aos_mcp "$partial_home" codex codex-code
plant_prior_ce_release "$partial_home"
plant_current_ce_release "$partial_home"
write_test_capsule "$partial_state" default aos-mcp \
  "$product_mcp_hash" \
  "$partial_home/releases/2026.9.1/capsules/aos-mcp.capsule" \
  2026-09-01T00:00:00+00:00 2026-09-01T00:00:00+00:00
write_test_capsule "$partial_state" default aos-skills \
  "$product_skills_hash" \
  "$partial_home/releases/2026.9.1/capsules/aos-skills.capsule" \
  2026-09-01T00:00:00+00:00 2026-09-01T00:00:00+00:00
write_test_capsule "$partial_state" default aos-hook-adapter-oracle \
  "$product_hook_hash" \
  "$partial_home/releases/2026.9.1/capsules/aos-hook-adapter-oracle.capsule" \
  2026-09-01T00:00:00+00:00 2026-09-01T00:00:00+00:00
write_test_capsule "$partial_state" default aos-forge \
  "$product_forge_hash" \
  "$partial_home/releases/2026.9.1/capsules/aos-forge.capsule" \
  2026-09-01T00:00:00+00:00 2026-09-01T00:00:00+00:00
write_test_capsule "$partial_state" codex-code aos-mcp \
  "$managed_mcp_hash" \
  "aos://capsule/$managed_mcp_hash" \
  2026-07-17T23:13:33+00:00 2026-07-17T23:13:33+00:00
write_test_capsule "$partial_state" codex-code aos-skills \
  "$prior_skills_hash" \
  "aos://capsule/$prior_skills_hash" \
  2026-07-17T23:13:33+00:00 2026-07-17T23:13:33+00:00
write_test_capsule "$partial_state" codex-code aos-forge \
  "$prior_forge_hash" \
  "aos://capsule/$prior_forge_hash" \
  2026-07-17T23:13:33+00:00 2026-07-17T23:13:33+00:00
: > "$partial_state/granted-codex-code-aos-mcp"
: > "$partial_state/granted-codex-code-aos-skills"
: > "$partial_state/granted-codex-code-aos-forge"
if TEST_STATE="$partial_state" AOS_HOME="$partial_home" \
  TEST_FAIL_DISTRO_CAPSULE=aos-skills \
  "$repo_root/install.sh" --host codex --yes --no-install-aos \
  >"$work/managed-partial-codex.out" 2>&1
then
  echo "partial managed refresh was reported successful" >&2
  exit 1
fi
test "$(sed -n '1p' "$partial_state/installed-codex-code-aos-mcp")" = "$product_mcp_hash"
test "$(sed -n '1p' "$partial_state/installed-codex-code-aos-skills")" = "$prior_skills_hash"
test "$(sed -n '1p' "$partial_state/installed-codex-code-aos-forge")" = "$prior_forge_hash"
test "$(sed -n '1p' "$partial_state/installed-default-aos-mcp")" = "$product_mcp_hash"
test -f "$partial_state/granted-codex-code-aos-mcp"
test -f "$partial_state/granted-codex-code-aos-skills"
test -f "$partial_state/granted-codex-code-aos-forge"
test ! -e "$partial_home/extensions/oracles/plugins/$ORACLE_VERSION"
test "$(readlink "$partial_home/extensions/oracles/codex/current")" = releases/0.2.6
grep -Fq "could not update managed AOS capsule 'aos-skills' for codex-code to the signed operator distribution" \
  "$work/managed-partial-codex.out"
grep -Fxq "aos-oracles: retained AOS capsule updates: codex-code:aos-mcp" \
  "$work/managed-partial-codex.out"
grep -Fq "Oracle receipt and plugin rollback does not undo those AOS capsule updates." \
  "$work/managed-partial-codex.out"
if grep -Fq "whole-product rollback" "$work/managed-partial-codex.out"; then
  echo "partial AOS reconciliation was described as whole-product rollback" >&2
  exit 1
fi
test "$(sed -n '1p' "$partial_state/installed-default-aos-skills")" = "$product_skills_hash"
if TEST_STATE="$partial_state" AOS_HOME="$partial_home" \
  "$repo_root/install.sh" --host codex --yes --no-install-aos \
  >"$work/managed-partial-codex-retry.out" 2>&1
then
  :
else
  echo "retry after partial managed AOS reconciliation failed" >&2
  cat "$work/managed-partial-codex-retry.out" >&2
  exit 1
fi
if grep -Fq "retained AOS capsule updates:" "$work/managed-partial-codex-retry.out"; then
  echo "successful retry reported retained AOS capsule updates" >&2
  exit 1
fi
test "$(sed -n '1p' "$partial_state/installed-codex-code-aos-mcp")" = "$product_mcp_hash"
test "$(sed -n '1p' "$partial_state/installed-codex-code-aos-skills")" = "$product_skills_hash"
test "$(sed -n '1p' "$partial_state/installed-codex-code-aos-forge")" = "$product_forge_hash"
test "$(sed -n '1p' "$partial_state/installed-default-aos-mcp")" = "$product_mcp_hash"
test "$(sed -n '1p' "$partial_state/installed-default-aos-skills")" = "$product_skills_hash"
test -f "$partial_state/granted-codex-code-aos-hook-adapter-oracle"
test -e "$partial_home/extensions/oracles/plugins/$ORACLE_VERSION"
test -f "$partial_home/extensions/oracles/codex/releases/$ORACLE_VERSION/Receipt.toml"
test "$(readlink "$partial_home/extensions/oracles/codex/current")" = "releases/$ORACLE_VERSION"

# A default-principal refresh commits before the host principal is reconciled.
# The failure must name that default capsule, and must not name a host capsule
# whose apply returned nonzero.
default_retain_state="$work/default-retain-state"
default_retain_home="$home/default-retain/.aos"
mkdir -p "$default_retain_state" "$default_retain_home"
: > "$default_retain_home/runtime-running"
: > "$default_retain_state/group-codex"
: > "$default_retain_state/agent-codex-code"
plant_prior_managed_aos_mcp "$default_retain_home" codex codex-code
plant_prior_ce_release "$default_retain_home"
plant_current_ce_release "$default_retain_home"
write_test_capsule "$default_retain_state" default aos-mcp \
  "$product_mcp_hash" \
  "$default_retain_home/releases/2026.9.1/capsules/aos-mcp.capsule" \
  2026-09-01T00:00:00+00:00 2026-09-01T00:00:00+00:00
write_test_capsule "$default_retain_state" default aos-skills \
  "$prior_skills_hash" \
  "aos://capsule/$prior_skills_hash" \
  2026-01-03T00:00:00+00:00 2026-01-03T00:00:00+00:00
write_test_capsule "$default_retain_state" default aos-hook-adapter-oracle \
  "$product_hook_hash" \
  "$default_retain_home/releases/2026.9.1/capsules/aos-hook-adapter-oracle.capsule" \
  2026-09-01T00:00:00+00:00 2026-09-01T00:00:00+00:00
write_test_capsule "$default_retain_state" default aos-forge \
  "$product_forge_hash" \
  "$default_retain_home/releases/2026.9.1/capsules/aos-forge.capsule" \
  2026-09-01T00:00:00+00:00 2026-09-01T00:00:00+00:00
write_test_capsule "$default_retain_state" codex-code aos-mcp \
  "$managed_mcp_hash" \
  "aos://capsule/$managed_mcp_hash" \
  2026-07-17T23:13:33+00:00 2026-07-17T23:13:33+00:00
write_test_capsule "$default_retain_state" codex-code aos-skills \
  "$prior_skills_hash" \
  "aos://capsule/$prior_skills_hash" \
  2026-07-17T23:13:33+00:00 2026-07-17T23:13:33+00:00
write_test_capsule "$default_retain_state" codex-code aos-forge \
  "$prior_forge_hash" \
  "aos://capsule/$prior_forge_hash" \
  2026-07-17T23:13:33+00:00 2026-07-17T23:13:33+00:00
: > "$default_retain_state/granted-codex-code-aos-mcp"
: > "$default_retain_state/granted-codex-code-aos-skills"
: > "$default_retain_state/granted-codex-code-aos-forge"
if TEST_STATE="$default_retain_state" AOS_HOME="$default_retain_home" \
  TEST_FAIL_DISTRO_CAPSULE=aos-mcp \
  "$repo_root/install.sh" --host codex --yes --no-install-aos \
  >"$work/default-retain.out" 2>&1
then
  echo "default refresh followed by a host failure was reported successful" >&2
  exit 1
fi
test "$(sed -n '1p' "$default_retain_state/installed-default-aos-skills")" \
  = "$product_skills_hash"
test "$(sed -n '1p' "$default_retain_state/installed-codex-code-aos-mcp")" \
  = "$managed_mcp_hash"
test "$(readlink "$default_retain_home/extensions/oracles/codex/current")" \
  = releases/0.2.6
test ! -e "$default_retain_home/extensions/oracles/plugins/$ORACLE_VERSION"
grep -Fxq "aos-oracles: retained AOS capsule updates: default:aos-skills" \
  "$work/default-retain.out"
grep -Fq "Oracle receipt and plugin rollback does not undo those AOS capsule updates." \
  "$work/default-retain.out"
if grep -Fq "whole-product rollback" "$work/default-retain.out"; then
  echo "default refresh retention was described as whole-product rollback" >&2
  exit 1
fi

# init of a missing default capsule is retained even when the later host apply
# fails. Capsules that already matched the signed release are not renamed.
init_retain_state="$work/init-retain-state"
init_retain_home="$home/init-retain/.aos"
mkdir -p "$init_retain_state" "$init_retain_home"
: > "$init_retain_home/runtime-running"
: > "$init_retain_state/group-codex"
: > "$init_retain_state/agent-codex-code"
plant_prior_managed_aos_mcp "$init_retain_home" codex codex-code
plant_prior_ce_release "$init_retain_home"
plant_current_ce_release "$init_retain_home"
write_test_capsule "$init_retain_state" default aos-mcp \
  "$product_mcp_hash" \
  "$init_retain_home/releases/2026.9.1/capsules/aos-mcp.capsule" \
  2026-09-01T00:00:00+00:00 2026-09-01T00:00:00+00:00
write_test_capsule "$init_retain_state" default aos-skills \
  "$product_skills_hash" \
  "$init_retain_home/releases/2026.9.1/capsules/aos-skills.capsule" \
  2026-09-01T00:00:00+00:00 2026-09-01T00:00:00+00:00
write_test_capsule "$init_retain_state" default aos-hook-adapter-oracle \
  "$product_hook_hash" \
  "$init_retain_home/releases/2026.9.1/capsules/aos-hook-adapter-oracle.capsule" \
  2026-09-01T00:00:00+00:00 2026-09-01T00:00:00+00:00
write_test_capsule "$init_retain_state" codex-code aos-mcp \
  "$managed_mcp_hash" \
  "aos://capsule/$managed_mcp_hash" \
  2026-07-17T23:13:33+00:00 2026-07-17T23:13:33+00:00
write_test_capsule "$init_retain_state" codex-code aos-skills \
  "$prior_skills_hash" \
  "aos://capsule/$prior_skills_hash" \
  2026-07-17T23:13:33+00:00 2026-07-17T23:13:33+00:00
write_test_capsule "$init_retain_state" codex-code aos-forge \
  "$prior_forge_hash" \
  "aos://capsule/$prior_forge_hash" \
  2026-07-17T23:13:33+00:00 2026-07-17T23:13:33+00:00
: > "$init_retain_state/granted-codex-code-aos-mcp"
: > "$init_retain_state/granted-codex-code-aos-skills"
: > "$init_retain_state/granted-codex-code-aos-forge"
if TEST_STATE="$init_retain_state" AOS_HOME="$init_retain_home" \
  TEST_FAIL_DISTRO_CAPSULE=aos-mcp \
  "$repo_root/install.sh" --host codex --yes --no-install-aos \
  >"$work/init-retain.out" 2>&1
then
  echo "default init followed by a host failure was reported successful" >&2
  exit 1
fi
test "$(sed -n '1p' "$init_retain_state/installed-default-aos-forge")" \
  = "$product_forge_hash"
test "$(sed -n '1p' "$init_retain_state/installed-codex-code-aos-mcp")" \
  = "$managed_mcp_hash"
test "$(readlink "$init_retain_home/extensions/oracles/codex/current")" \
  = releases/0.2.6
grep -Fxq "aos-oracles: retained AOS capsule updates: default:aos-forge" \
  "$work/init-retain.out"

# An interrupt during the default refresh still names that capsule. The note is
# recorded before distro apply returns, because the trap does not resume.
default_signal_state="$work/default-signal-state"
default_signal_home="$home/default-signal/.aos"
mkdir -p "$default_signal_state" "$default_signal_home"
: > "$default_signal_home/runtime-running"
: > "$default_signal_state/group-codex"
: > "$default_signal_state/agent-codex-code"
plant_prior_managed_aos_mcp "$default_signal_home" codex codex-code
plant_prior_ce_release "$default_signal_home"
plant_current_ce_release "$default_signal_home"
write_test_capsule "$default_signal_state" default aos-mcp \
  "$product_mcp_hash" \
  "$default_signal_home/releases/2026.9.1/capsules/aos-mcp.capsule" \
  2026-09-01T00:00:00+00:00 2026-09-01T00:00:00+00:00
write_test_capsule "$default_signal_state" default aos-skills \
  "$prior_skills_hash" \
  "aos://capsule/$prior_skills_hash" \
  2026-01-03T00:00:00+00:00 2026-01-03T00:00:00+00:00
write_test_capsule "$default_signal_state" default aos-hook-adapter-oracle \
  "$product_hook_hash" \
  "$default_signal_home/releases/2026.9.1/capsules/aos-hook-adapter-oracle.capsule" \
  2026-09-01T00:00:00+00:00 2026-09-01T00:00:00+00:00
write_test_capsule "$default_signal_state" default aos-forge \
  "$product_forge_hash" \
  "$default_signal_home/releases/2026.9.1/capsules/aos-forge.capsule" \
  2026-09-01T00:00:00+00:00 2026-09-01T00:00:00+00:00
write_test_capsule "$default_signal_state" codex-code aos-mcp \
  "$managed_mcp_hash" \
  "aos://capsule/$managed_mcp_hash" \
  2026-07-17T23:13:33+00:00 2026-07-17T23:13:33+00:00
write_test_capsule "$default_signal_state" codex-code aos-skills \
  "$prior_skills_hash" \
  "aos://capsule/$prior_skills_hash" \
  2026-07-17T23:13:33+00:00 2026-07-17T23:13:33+00:00
write_test_capsule "$default_signal_state" codex-code aos-forge \
  "$prior_forge_hash" \
  "aos://capsule/$prior_forge_hash" \
  2026-07-17T23:13:33+00:00 2026-07-17T23:13:33+00:00
: > "$default_signal_state/granted-codex-code-aos-mcp"
: > "$default_signal_state/granted-codex-code-aos-skills"
: > "$default_signal_state/granted-codex-code-aos-forge"
set +e
TEST_STATE="$default_signal_state" AOS_HOME="$default_signal_home" \
  TEST_SIGNAL_AFTER_DISTRO=default:aos-skills \
  "$repo_root/install.sh" --host codex --yes --no-install-aos \
  >"$work/default-signal.out" 2>&1
default_signal_rc=$?
set -e
test "$default_signal_rc" -eq 130
test "$(sed -n '1p' "$default_signal_state/installed-default-aos-skills")" \
  = "$product_skills_hash"
test "$(sed -n '1p' "$default_signal_state/installed-codex-code-aos-mcp")" \
  = "$managed_mcp_hash"
test "$(readlink "$default_signal_home/extensions/oracles/codex/current")" \
  = releases/0.2.6
test ! -e "$default_signal_home/extensions/oracles/plugins/$ORACLE_VERSION"
test ! -e "$default_signal_home/extensions/oracles/.install.lock"
grep -Fxq "aos-oracles: retained AOS capsule updates: default:aos-skills" \
  "$work/default-signal.out"
grep -Fq "Oracle receipt and plugin rollback does not undo those AOS capsule updates." \
  "$work/default-signal.out"

# An interrupt during default init still names the capsule init already wrote.
init_signal_state="$work/init-signal-state"
init_signal_home="$home/init-signal/.aos"
mkdir -p "$init_signal_state" "$init_signal_home"
: > "$init_signal_home/runtime-running"
: > "$init_signal_state/group-codex"
: > "$init_signal_state/agent-codex-code"
plant_prior_managed_aos_mcp "$init_signal_home" codex codex-code
plant_prior_ce_release "$init_signal_home"
plant_current_ce_release "$init_signal_home"
write_test_capsule "$init_signal_state" default aos-mcp \
  "$product_mcp_hash" \
  "$init_signal_home/releases/2026.9.1/capsules/aos-mcp.capsule" \
  2026-09-01T00:00:00+00:00 2026-09-01T00:00:00+00:00
write_test_capsule "$init_signal_state" default aos-skills \
  "$product_skills_hash" \
  "$init_signal_home/releases/2026.9.1/capsules/aos-skills.capsule" \
  2026-09-01T00:00:00+00:00 2026-09-01T00:00:00+00:00
write_test_capsule "$init_signal_state" default aos-hook-adapter-oracle \
  "$product_hook_hash" \
  "$init_signal_home/releases/2026.9.1/capsules/aos-hook-adapter-oracle.capsule" \
  2026-09-01T00:00:00+00:00 2026-09-01T00:00:00+00:00
write_test_capsule "$init_signal_state" codex-code aos-mcp \
  "$managed_mcp_hash" \
  "aos://capsule/$managed_mcp_hash" \
  2026-07-17T23:13:33+00:00 2026-07-17T23:13:33+00:00
write_test_capsule "$init_signal_state" codex-code aos-skills \
  "$prior_skills_hash" \
  "aos://capsule/$prior_skills_hash" \
  2026-07-17T23:13:33+00:00 2026-07-17T23:13:33+00:00
write_test_capsule "$init_signal_state" codex-code aos-forge \
  "$prior_forge_hash" \
  "aos://capsule/$prior_forge_hash" \
  2026-07-17T23:13:33+00:00 2026-07-17T23:13:33+00:00
: > "$init_signal_state/granted-codex-code-aos-mcp"
: > "$init_signal_state/granted-codex-code-aos-skills"
: > "$init_signal_state/granted-codex-code-aos-forge"
set +e
TEST_STATE="$init_signal_state" AOS_HOME="$init_signal_home" \
  TEST_SIGNAL_AFTER_INIT=1 \
  "$repo_root/install.sh" --host codex --yes --no-install-aos \
  >"$work/init-signal.out" 2>&1
init_signal_rc=$?
set -e
test "$init_signal_rc" -eq 130
test "$(sed -n '1p' "$init_signal_state/installed-default-aos-forge")" \
  = "$product_forge_hash"
test "$(sed -n '1p' "$init_signal_state/installed-codex-code-aos-mcp")" \
  = "$managed_mcp_hash"
test "$(readlink "$init_signal_home/extensions/oracles/codex/current")" \
  = releases/0.2.6
test ! -e "$init_signal_home/extensions/oracles/plugins/$ORACLE_VERSION"
test ! -e "$init_signal_home/extensions/oracles/.install.lock"
grep -Fxq "aos-oracles: retained AOS capsule updates: default:aos-forge" \
  "$work/init-signal.out"
grep -Fq "Oracle receipt and plugin rollback does not undo those AOS capsule updates." \
  "$work/init-signal.out"

# One default distro apply can write an earlier capsule and then return
# nonzero. Name the capsule that reached the signed identity, not the one
# the command rejected.
partial_default_state="$work/partial-default-state"
partial_default_home="$home/partial-default/.aos"
mkdir -p "$partial_default_state" "$partial_default_home"
: > "$partial_default_home/runtime-running"
: > "$partial_default_state/group-codex"
: > "$partial_default_state/agent-codex-code"
plant_prior_managed_aos_mcp "$partial_default_home" codex codex-code
plant_prior_ce_release "$partial_default_home"
plant_current_ce_release "$partial_default_home"
write_test_capsule "$partial_default_state" default aos-mcp \
  "$product_mcp_hash" \
  "$partial_default_home/releases/2026.9.1/capsules/aos-mcp.capsule" \
  2026-09-01T00:00:00+00:00 2026-09-01T00:00:00+00:00
write_test_capsule "$partial_default_state" default aos-skills \
  "$prior_skills_hash" \
  "aos://capsule/$prior_skills_hash" \
  2026-01-03T00:00:00+00:00 2026-01-03T00:00:00+00:00
write_test_capsule "$partial_default_state" default aos-hook-adapter-oracle \
  "$product_hook_hash" \
  "$partial_default_home/releases/2026.9.1/capsules/aos-hook-adapter-oracle.capsule" \
  2026-09-01T00:00:00+00:00 2026-09-01T00:00:00+00:00
write_test_capsule "$partial_default_state" default aos-forge \
  "$prior_forge_hash" \
  "aos://capsule/$prior_forge_hash" \
  2026-01-03T00:00:00+00:00 2026-01-03T00:00:00+00:00
write_test_capsule "$partial_default_state" codex-code aos-mcp \
  "$managed_mcp_hash" \
  "aos://capsule/$managed_mcp_hash" \
  2026-07-17T23:13:33+00:00 2026-07-17T23:13:33+00:00
write_test_capsule "$partial_default_state" codex-code aos-skills \
  "$prior_skills_hash" \
  "aos://capsule/$prior_skills_hash" \
  2026-07-17T23:13:33+00:00 2026-07-17T23:13:33+00:00
write_test_capsule "$partial_default_state" codex-code aos-forge \
  "$prior_forge_hash" \
  "aos://capsule/$prior_forge_hash" \
  2026-07-17T23:13:33+00:00 2026-07-17T23:13:33+00:00
: > "$partial_default_state/granted-codex-code-aos-mcp"
: > "$partial_default_state/granted-codex-code-aos-skills"
: > "$partial_default_state/granted-codex-code-aos-forge"
if TEST_STATE="$partial_default_state" AOS_HOME="$partial_default_home" \
  TEST_FAIL_DISTRO_CAPSULE=aos-forge TEST_FAIL_DISTRO_PRINCIPAL=default \
  "$repo_root/install.sh" --host codex --yes --no-install-aos \
  >"$work/partial-default.out" 2>&1
then
  echo "partial default refresh was reported successful" >&2
  exit 1
fi
test "$(sed -n '1p' "$partial_default_state/installed-default-aos-skills")" \
  = "$product_skills_hash"
test "$(sed -n '1p' "$partial_default_state/installed-default-aos-forge")" \
  = "$prior_forge_hash"
test "$(sed -n '1p' "$partial_default_state/installed-codex-code-aos-mcp")" \
  = "$managed_mcp_hash"
test "$(readlink "$partial_default_home/extensions/oracles/codex/current")" \
  = releases/0.2.6
test ! -e "$partial_default_home/extensions/oracles/plugins/$ORACLE_VERSION"
test ! -e "$partial_default_home/extensions/oracles/.install.lock"
grep -Fxq "aos-oracles: retained AOS capsule updates: default:aos-skills" \
  "$work/partial-default.out"
grep -Fq "Oracle receipt and plugin rollback does not undo those AOS capsule updates." \
  "$work/partial-default.out"

# A zero exit that leaves the old hash is not a retained signed update.
# Refresh and init both return success without writing, then the identity
# check fails. The notice must not name those unchanged capsules.
zero_default_state="$work/zero-default-state"
zero_default_home="$home/zero-default/.aos"
mkdir -p "$zero_default_state" "$zero_default_home"
: > "$zero_default_home/runtime-running"
: > "$zero_default_state/group-codex"
: > "$zero_default_state/agent-codex-code"
plant_prior_managed_aos_mcp "$zero_default_home" codex codex-code
plant_prior_ce_release "$zero_default_home"
plant_current_ce_release "$zero_default_home"
write_test_capsule "$zero_default_state" default aos-mcp \
  "$product_mcp_hash" \
  "$zero_default_home/releases/2026.9.1/capsules/aos-mcp.capsule" \
  2026-09-01T00:00:00+00:00 2026-09-01T00:00:00+00:00
write_test_capsule "$zero_default_state" default aos-skills \
  "$prior_skills_hash" \
  "aos://capsule/$prior_skills_hash" \
  2026-01-03T00:00:00+00:00 2026-01-03T00:00:00+00:00
write_test_capsule "$zero_default_state" default aos-hook-adapter-oracle \
  "$product_hook_hash" \
  "$zero_default_home/releases/2026.9.1/capsules/aos-hook-adapter-oracle.capsule" \
  2026-09-01T00:00:00+00:00 2026-09-01T00:00:00+00:00
write_test_capsule "$zero_default_state" default aos-forge \
  "$prior_forge_hash" \
  "aos://capsule/$prior_forge_hash" \
  2026-01-03T00:00:00+00:00 2026-01-03T00:00:00+00:00
write_test_capsule "$zero_default_state" codex-code aos-mcp \
  "$managed_mcp_hash" \
  "aos://capsule/$managed_mcp_hash" \
  2026-07-17T23:13:33+00:00 2026-07-17T23:13:33+00:00
write_test_capsule "$zero_default_state" codex-code aos-skills \
  "$prior_skills_hash" \
  "aos://capsule/$prior_skills_hash" \
  2026-07-17T23:13:33+00:00 2026-07-17T23:13:33+00:00
write_test_capsule "$zero_default_state" codex-code aos-forge \
  "$prior_forge_hash" \
  "aos://capsule/$prior_forge_hash" \
  2026-07-17T23:13:33+00:00 2026-07-17T23:13:33+00:00
: > "$zero_default_state/granted-codex-code-aos-mcp"
: > "$zero_default_state/granted-codex-code-aos-skills"
: > "$zero_default_state/granted-codex-code-aos-forge"
if TEST_STATE="$zero_default_state" AOS_HOME="$zero_default_home" \
  TEST_DISTRO_ZERO_NO_WRITE='default:*' TEST_INIT_ZERO_NO_WRITE=1 \
  "$repo_root/install.sh" --host codex --yes --no-install-aos \
  >"$work/zero-default.out" 2>&1
then
  echo "zero-exit default refresh was reported successful" >&2
  exit 1
fi
test "$(sed -n '1p' "$zero_default_state/installed-default-aos-skills")" \
  = "$prior_skills_hash"
test "$(sed -n '1p' "$zero_default_state/installed-default-aos-forge")" \
  = "$prior_forge_hash"
test "$(sed -n '1p' "$zero_default_state/installed-codex-code-aos-mcp")" \
  = "$managed_mcp_hash"
test "$(readlink "$zero_default_home/extensions/oracles/codex/current")" \
  = releases/0.2.6
test ! -e "$zero_default_home/extensions/oracles/plugins/$ORACLE_VERSION"
test ! -e "$zero_default_home/extensions/oracles/.install.lock"
grep -Fq "signed AOS distribution capsule 'aos-skills' does not resolve to the active release" \
  "$work/zero-default.out"
if grep -Fq "retained AOS capsule updates:" "$work/zero-default.out"; then
  echo "zero-exit default refresh named an unchanged capsule" >&2
  exit 1
fi
if grep -Fq "whole-product rollback" "$work/zero-default.out"; then
  echo "zero-exit default refresh was described as whole-product rollback" >&2
  exit 1
fi

# A host apply that returns zero without writing is the same false report.
# The following identity check must drop the note before it dies.
zero_host_state="$work/zero-host-state"
zero_host_home="$home/zero-host/.aos"
mkdir -p "$zero_host_state" "$zero_host_home"
: > "$zero_host_home/runtime-running"
: > "$zero_host_state/group-codex"
: > "$zero_host_state/agent-codex-code"
plant_prior_managed_aos_mcp "$zero_host_home" codex codex-code
plant_prior_ce_release "$zero_host_home"
plant_current_ce_release "$zero_host_home"
write_test_capsule "$zero_host_state" default aos-mcp \
  "$product_mcp_hash" \
  "$zero_host_home/releases/2026.9.1/capsules/aos-mcp.capsule" \
  2026-09-01T00:00:00+00:00 2026-09-01T00:00:00+00:00
write_test_capsule "$zero_host_state" default aos-skills \
  "$product_skills_hash" \
  "$zero_host_home/releases/2026.9.1/capsules/aos-skills.capsule" \
  2026-09-01T00:00:00+00:00 2026-09-01T00:00:00+00:00
write_test_capsule "$zero_host_state" default aos-hook-adapter-oracle \
  "$product_hook_hash" \
  "$zero_host_home/releases/2026.9.1/capsules/aos-hook-adapter-oracle.capsule" \
  2026-09-01T00:00:00+00:00 2026-09-01T00:00:00+00:00
write_test_capsule "$zero_host_state" default aos-forge \
  "$product_forge_hash" \
  "$zero_host_home/releases/2026.9.1/capsules/aos-forge.capsule" \
  2026-09-01T00:00:00+00:00 2026-09-01T00:00:00+00:00
write_test_capsule "$zero_host_state" codex-code aos-mcp \
  "$managed_mcp_hash" \
  "aos://capsule/$managed_mcp_hash" \
  2026-07-17T23:13:33+00:00 2026-07-17T23:13:33+00:00
write_test_capsule "$zero_host_state" codex-code aos-skills \
  "$product_skills_hash" \
  "aos://capsule/$product_skills_hash" \
  2026-09-01T00:00:00+00:00 2026-09-01T00:00:00+00:00
write_test_capsule "$zero_host_state" codex-code aos-forge \
  "$product_forge_hash" \
  "aos://capsule/$product_forge_hash" \
  2026-09-01T00:00:00+00:00 2026-09-01T00:00:00+00:00
: > "$zero_host_state/granted-codex-code-aos-mcp"
: > "$zero_host_state/granted-codex-code-aos-skills"
: > "$zero_host_state/granted-codex-code-aos-forge"
if TEST_STATE="$zero_host_state" AOS_HOME="$zero_host_home" \
  TEST_DISTRO_ZERO_NO_WRITE=codex-code:aos-mcp \
  "$repo_root/install.sh" --host codex --yes --no-install-aos \
  >"$work/zero-host.out" 2>&1
then
  echo "zero-exit host apply was reported successful" >&2
  exit 1
fi
test "$(sed -n '1p' "$zero_host_state/installed-codex-code-aos-mcp")" \
  = "$managed_mcp_hash"
test "$(sed -n '1p' "$zero_host_state/installed-default-aos-skills")" \
  = "$product_skills_hash"
test "$(readlink "$zero_host_home/extensions/oracles/codex/current")" \
  = releases/0.2.6
test ! -e "$zero_host_home/extensions/oracles/plugins/$ORACLE_VERSION"
test ! -e "$zero_host_home/extensions/oracles/.install.lock"
grep -Fq "updated AOS capsule 'aos-mcp' for codex-code does not match the signed operator distribution" \
  "$work/zero-host.out"
if grep -Fq "retained AOS capsule updates:" "$work/zero-host.out"; then
  echo "zero-exit host apply named an unchanged capsule" >&2
  exit 1
fi
if grep -Fq "whole-product rollback" "$work/zero-host.out"; then
  echo "zero-exit host apply was described as whole-product rollback" >&2
  exit 1
fi

# An interrupt after a host capsule apply still names that capsule. The shell
# does not resume the installer after the foreground command, and the receipt
# still rolls back.
signal_retain_state="$work/signal-retain-state"
signal_retain_home="$home/signal-retain/.aos"
mkdir -p "$signal_retain_state" "$signal_retain_home"
: > "$signal_retain_home/runtime-running"
: > "$signal_retain_state/group-codex"
: > "$signal_retain_state/agent-codex-code"
plant_prior_managed_aos_mcp "$signal_retain_home" codex codex-code
plant_prior_ce_release "$signal_retain_home"
plant_current_ce_release "$signal_retain_home"
write_test_capsule "$signal_retain_state" default aos-mcp \
  "$product_mcp_hash" \
  "$signal_retain_home/releases/2026.9.1/capsules/aos-mcp.capsule" \
  2026-09-01T00:00:00+00:00 2026-09-01T00:00:00+00:00
write_test_capsule "$signal_retain_state" default aos-skills \
  "$product_skills_hash" \
  "$signal_retain_home/releases/2026.9.1/capsules/aos-skills.capsule" \
  2026-09-01T00:00:00+00:00 2026-09-01T00:00:00+00:00
write_test_capsule "$signal_retain_state" default aos-hook-adapter-oracle \
  "$product_hook_hash" \
  "$signal_retain_home/releases/2026.9.1/capsules/aos-hook-adapter-oracle.capsule" \
  2026-09-01T00:00:00+00:00 2026-09-01T00:00:00+00:00
write_test_capsule "$signal_retain_state" default aos-forge \
  "$product_forge_hash" \
  "$signal_retain_home/releases/2026.9.1/capsules/aos-forge.capsule" \
  2026-09-01T00:00:00+00:00 2026-09-01T00:00:00+00:00
write_test_capsule "$signal_retain_state" codex-code aos-mcp \
  "$managed_mcp_hash" \
  "aos://capsule/$managed_mcp_hash" \
  2026-07-17T23:13:33+00:00 2026-07-17T23:13:33+00:00
write_test_capsule "$signal_retain_state" codex-code aos-skills \
  "$prior_skills_hash" \
  "aos://capsule/$prior_skills_hash" \
  2026-07-17T23:13:33+00:00 2026-07-17T23:13:33+00:00
write_test_capsule "$signal_retain_state" codex-code aos-forge \
  "$prior_forge_hash" \
  "aos://capsule/$prior_forge_hash" \
  2026-07-17T23:13:33+00:00 2026-07-17T23:13:33+00:00
: > "$signal_retain_state/granted-codex-code-aos-mcp"
: > "$signal_retain_state/granted-codex-code-aos-skills"
: > "$signal_retain_state/granted-codex-code-aos-forge"
set +e
TEST_STATE="$signal_retain_state" AOS_HOME="$signal_retain_home" \
  TEST_SIGNAL_AFTER_DISTRO=codex-code:aos-mcp \
  "$repo_root/install.sh" --host codex --yes --no-install-aos \
  >"$work/signal-retain.out" 2>&1
signal_retain_rc=$?
set -e
test "$signal_retain_rc" -eq 130
test "$(sed -n '1p' "$signal_retain_state/installed-codex-code-aos-mcp")" \
  = "$product_mcp_hash"
test "$(sed -n '1p' "$signal_retain_state/installed-codex-code-aos-skills")" \
  = "$prior_skills_hash"
test "$(readlink "$signal_retain_home/extensions/oracles/codex/current")" \
  = releases/0.2.6
test ! -e "$signal_retain_home/extensions/oracles/plugins/$ORACLE_VERSION"
test ! -e "$signal_retain_home/extensions/oracles/.install.lock"
grep -Fxq "aos-oracles: retained AOS capsule updates: codex-code:aos-mcp" \
  "$work/signal-retain.out"
grep -Fq "Oracle receipt and plugin rollback does not undo those AOS capsule updates." \
  "$work/signal-retain.out"

# TERM after the plugin snapshot is activated still names every host capsule
# that already applied, and the snapshot is removed with the receipt.
plugin_signal_state="$work/plugin-signal-state"
plugin_signal_home="$home/plugin-signal/.aos"
mkdir -p "$plugin_signal_state" "$plugin_signal_home"
: > "$plugin_signal_home/runtime-running"
: > "$plugin_signal_state/group-codex"
: > "$plugin_signal_state/agent-codex-code"
plant_prior_managed_aos_mcp "$plugin_signal_home" codex codex-code
plant_prior_ce_release "$plugin_signal_home"
plant_current_ce_release "$plugin_signal_home"
write_test_capsule "$plugin_signal_state" default aos-mcp \
  "$product_mcp_hash" \
  "$plugin_signal_home/releases/2026.9.1/capsules/aos-mcp.capsule" \
  2026-09-01T00:00:00+00:00 2026-09-01T00:00:00+00:00
write_test_capsule "$plugin_signal_state" default aos-skills \
  "$product_skills_hash" \
  "$plugin_signal_home/releases/2026.9.1/capsules/aos-skills.capsule" \
  2026-09-01T00:00:00+00:00 2026-09-01T00:00:00+00:00
write_test_capsule "$plugin_signal_state" default aos-hook-adapter-oracle \
  "$product_hook_hash" \
  "$plugin_signal_home/releases/2026.9.1/capsules/aos-hook-adapter-oracle.capsule" \
  2026-09-01T00:00:00+00:00 2026-09-01T00:00:00+00:00
write_test_capsule "$plugin_signal_state" default aos-forge \
  "$product_forge_hash" \
  "$plugin_signal_home/releases/2026.9.1/capsules/aos-forge.capsule" \
  2026-09-01T00:00:00+00:00 2026-09-01T00:00:00+00:00
write_test_capsule "$plugin_signal_state" codex-code aos-mcp \
  "$managed_mcp_hash" \
  "aos://capsule/$managed_mcp_hash" \
  2026-07-17T23:13:33+00:00 2026-07-17T23:13:33+00:00
write_test_capsule "$plugin_signal_state" codex-code aos-skills \
  "$prior_skills_hash" \
  "aos://capsule/$prior_skills_hash" \
  2026-07-17T23:13:33+00:00 2026-07-17T23:13:33+00:00
write_test_capsule "$plugin_signal_state" codex-code aos-forge \
  "$prior_forge_hash" \
  "aos://capsule/$prior_forge_hash" \
  2026-07-17T23:13:33+00:00 2026-07-17T23:13:33+00:00
: > "$plugin_signal_state/granted-codex-code-aos-mcp"
: > "$plugin_signal_state/granted-codex-code-aos-skills"
: > "$plugin_signal_state/granted-codex-code-aos-forge"
set +e
TEST_STATE="$plugin_signal_state" AOS_HOME="$plugin_signal_home" \
  TEST_SIGNAL_AFTER_PLUGIN=codex \
  "$repo_root/install.sh" --host codex --yes --no-install-aos \
  >"$work/plugin-signal.out" 2>&1
plugin_signal_rc=$?
set -e
test "$plugin_signal_rc" -eq 143
test "$(sed -n '1p' "$plugin_signal_state/installed-codex-code-aos-mcp")" \
  = "$product_mcp_hash"
test "$(sed -n '1p' "$plugin_signal_state/installed-codex-code-aos-skills")" \
  = "$product_skills_hash"
test "$(sed -n '1p' "$plugin_signal_state/installed-codex-code-aos-forge")" \
  = "$product_forge_hash"
test "$(readlink "$plugin_signal_home/extensions/oracles/codex/current")" \
  = releases/0.2.6
test ! -e "$plugin_signal_home/extensions/oracles/plugins/$ORACLE_VERSION"
test ! -e "$plugin_signal_home/extensions/oracles/.install.lock"
grep -Fxq "aos-oracles: retained AOS capsule updates: codex-code:aos-mcp codex-code:aos-skills codex-code:aos-forge" \
  "$work/plugin-signal.out"
grep -Fq "Oracle receipt and plugin rollback does not undo those AOS capsule updates." \
  "$work/plugin-signal.out"

# Closed stderr must not abort cleanup before receipt rollback and unlock.
closed_retain_state="$work/closed-retain-state"
closed_retain_home="$home/closed-retain/.aos"
mkdir -p "$closed_retain_state" "$closed_retain_home"
: > "$closed_retain_home/runtime-running"
: > "$closed_retain_state/group-codex"
: > "$closed_retain_state/agent-codex-code"
plant_prior_managed_aos_mcp "$closed_retain_home" codex codex-code
plant_prior_ce_release "$closed_retain_home"
plant_current_ce_release "$closed_retain_home"
write_test_capsule "$closed_retain_state" default aos-mcp \
  "$product_mcp_hash" \
  "$closed_retain_home/releases/2026.9.1/capsules/aos-mcp.capsule" \
  2026-09-01T00:00:00+00:00 2026-09-01T00:00:00+00:00
write_test_capsule "$closed_retain_state" default aos-skills \
  "$product_skills_hash" \
  "$closed_retain_home/releases/2026.9.1/capsules/aos-skills.capsule" \
  2026-09-01T00:00:00+00:00 2026-09-01T00:00:00+00:00
write_test_capsule "$closed_retain_state" default aos-hook-adapter-oracle \
  "$product_hook_hash" \
  "$closed_retain_home/releases/2026.9.1/capsules/aos-hook-adapter-oracle.capsule" \
  2026-09-01T00:00:00+00:00 2026-09-01T00:00:00+00:00
write_test_capsule "$closed_retain_state" default aos-forge \
  "$product_forge_hash" \
  "$closed_retain_home/releases/2026.9.1/capsules/aos-forge.capsule" \
  2026-09-01T00:00:00+00:00 2026-09-01T00:00:00+00:00
write_test_capsule "$closed_retain_state" codex-code aos-mcp \
  "$managed_mcp_hash" \
  "aos://capsule/$managed_mcp_hash" \
  2026-07-17T23:13:33+00:00 2026-07-17T23:13:33+00:00
write_test_capsule "$closed_retain_state" codex-code aos-skills \
  "$prior_skills_hash" \
  "aos://capsule/$prior_skills_hash" \
  2026-07-17T23:13:33+00:00 2026-07-17T23:13:33+00:00
write_test_capsule "$closed_retain_state" codex-code aos-forge \
  "$prior_forge_hash" \
  "aos://capsule/$prior_forge_hash" \
  2026-07-17T23:13:33+00:00 2026-07-17T23:13:33+00:00
: > "$closed_retain_state/granted-codex-code-aos-mcp"
: > "$closed_retain_state/granted-codex-code-aos-skills"
: > "$closed_retain_state/granted-codex-code-aos-forge"
set +e
TEST_STATE="$closed_retain_state" AOS_HOME="$closed_retain_home" \
  TEST_FAIL_DISTRO_CAPSULE=aos-skills \
  "$repo_root/install.sh" --host codex --yes --no-install-aos \
  >"$work/closed-retain.out" 2>&-
closed_retain_rc=$?
set -e
test "$closed_retain_rc" -ne 0
test "$(sed -n '1p' "$closed_retain_state/installed-codex-code-aos-mcp")" \
  = "$product_mcp_hash"
test "$(sed -n '1p' "$closed_retain_state/installed-codex-code-aos-skills")" \
  = "$prior_skills_hash"
test "$(readlink "$closed_retain_home/extensions/oracles/codex/current")" \
  = releases/0.2.6
test ! -e "$closed_retain_home/extensions/oracles/plugins/$ORACLE_VERSION"
test ! -e "$closed_retain_home/extensions/oracles/.install.lock"

# The same closed stderr after plugin activation must still remove the snapshot
# and the lock. The applied host capsules stay.
closed_plugin_state="$work/closed-plugin-state"
closed_plugin_home="$home/closed-plugin/.aos"
mkdir -p "$closed_plugin_state" "$closed_plugin_home"
: > "$closed_plugin_home/runtime-running"
: > "$closed_plugin_state/group-codex"
: > "$closed_plugin_state/agent-codex-code"
plant_prior_managed_aos_mcp "$closed_plugin_home" codex codex-code
plant_prior_ce_release "$closed_plugin_home"
plant_current_ce_release "$closed_plugin_home"
write_test_capsule "$closed_plugin_state" default aos-mcp \
  "$product_mcp_hash" \
  "$closed_plugin_home/releases/2026.9.1/capsules/aos-mcp.capsule" \
  2026-09-01T00:00:00+00:00 2026-09-01T00:00:00+00:00
write_test_capsule "$closed_plugin_state" default aos-skills \
  "$product_skills_hash" \
  "$closed_plugin_home/releases/2026.9.1/capsules/aos-skills.capsule" \
  2026-09-01T00:00:00+00:00 2026-09-01T00:00:00+00:00
write_test_capsule "$closed_plugin_state" default aos-hook-adapter-oracle \
  "$product_hook_hash" \
  "$closed_plugin_home/releases/2026.9.1/capsules/aos-hook-adapter-oracle.capsule" \
  2026-09-01T00:00:00+00:00 2026-09-01T00:00:00+00:00
write_test_capsule "$closed_plugin_state" default aos-forge \
  "$product_forge_hash" \
  "$closed_plugin_home/releases/2026.9.1/capsules/aos-forge.capsule" \
  2026-09-01T00:00:00+00:00 2026-09-01T00:00:00+00:00
write_test_capsule "$closed_plugin_state" codex-code aos-mcp \
  "$managed_mcp_hash" \
  "aos://capsule/$managed_mcp_hash" \
  2026-07-17T23:13:33+00:00 2026-07-17T23:13:33+00:00
write_test_capsule "$closed_plugin_state" codex-code aos-skills \
  "$prior_skills_hash" \
  "aos://capsule/$prior_skills_hash" \
  2026-07-17T23:13:33+00:00 2026-07-17T23:13:33+00:00
write_test_capsule "$closed_plugin_state" codex-code aos-forge \
  "$prior_forge_hash" \
  "aos://capsule/$prior_forge_hash" \
  2026-07-17T23:13:33+00:00 2026-07-17T23:13:33+00:00
: > "$closed_plugin_state/granted-codex-code-aos-mcp"
: > "$closed_plugin_state/granted-codex-code-aos-skills"
: > "$closed_plugin_state/granted-codex-code-aos-forge"
set +e
TEST_STATE="$closed_plugin_state" AOS_HOME="$closed_plugin_home" \
  TEST_FAIL_PLUGIN=1 \
  "$repo_root/install.sh" --host codex --yes --no-install-aos \
  >"$work/closed-plugin.out" 2>&-
closed_plugin_rc=$?
set -e
test "$closed_plugin_rc" -ne 0
test "$(sed -n '1p' "$closed_plugin_state/installed-codex-code-aos-mcp")" \
  = "$product_mcp_hash"
test "$(sed -n '1p' "$closed_plugin_state/installed-codex-code-aos-skills")" \
  = "$product_skills_hash"
test "$(sed -n '1p' "$closed_plugin_state/installed-codex-code-aos-forge")" \
  = "$product_forge_hash"
test "$(readlink "$closed_plugin_home/extensions/oracles/codex/current")" \
  = releases/0.2.6
test ! -e "$closed_plugin_home/extensions/oracles/plugins/$ORACLE_VERSION"
test ! -e "$closed_plugin_home/extensions/oracles/.install.lock"

# A host whose receipt already committed is not listed when a later host fails.
# The default refresh stays listed: that receipt was not rolled back.
committed_retain_state="$work/committed-retain-state"
committed_retain_home="$home/committed-retain/.aos"
mkdir -p "$committed_retain_state" "$committed_retain_home"
: > "$committed_retain_home/runtime-running"
: > "$committed_retain_state/group-claude"
: > "$committed_retain_state/group-codex"
: > "$committed_retain_state/agent-claude-code"
: > "$committed_retain_state/agent-codex-code"
plant_prior_managed_aos_mcp "$committed_retain_home" claude claude-code
plant_prior_managed_aos_mcp "$committed_retain_home" codex codex-code
plant_prior_ce_release "$committed_retain_home"
plant_current_ce_release "$committed_retain_home"
write_test_capsule "$committed_retain_state" default aos-mcp \
  "$product_mcp_hash" \
  "$committed_retain_home/releases/2026.9.1/capsules/aos-mcp.capsule" \
  2026-09-01T00:00:00+00:00 2026-09-01T00:00:00+00:00
write_test_capsule "$committed_retain_state" default aos-skills \
  "$prior_skills_hash" \
  "aos://capsule/$prior_skills_hash" \
  2026-01-03T00:00:00+00:00 2026-01-03T00:00:00+00:00
write_test_capsule "$committed_retain_state" default aos-hook-adapter-oracle \
  "$product_hook_hash" \
  "$committed_retain_home/releases/2026.9.1/capsules/aos-hook-adapter-oracle.capsule" \
  2026-09-01T00:00:00+00:00 2026-09-01T00:00:00+00:00
write_test_capsule "$committed_retain_state" default aos-forge \
  "$product_forge_hash" \
  "$committed_retain_home/releases/2026.9.1/capsules/aos-forge.capsule" \
  2026-09-01T00:00:00+00:00 2026-09-01T00:00:00+00:00
for committed_principal in claude-code codex-code; do
  write_test_capsule "$committed_retain_state" "$committed_principal" aos-mcp \
    "$managed_mcp_hash" \
    "aos://capsule/$managed_mcp_hash" \
    2026-07-17T23:13:33+00:00 2026-07-17T23:13:33+00:00
  write_test_capsule "$committed_retain_state" "$committed_principal" aos-skills \
    "$prior_skills_hash" \
    "aos://capsule/$prior_skills_hash" \
    2026-07-17T23:13:33+00:00 2026-07-17T23:13:33+00:00
  write_test_capsule "$committed_retain_state" "$committed_principal" aos-forge \
    "$prior_forge_hash" \
    "aos://capsule/$prior_forge_hash" \
    2026-07-17T23:13:33+00:00 2026-07-17T23:13:33+00:00
  : > "$committed_retain_state/granted-$committed_principal-aos-mcp"
  : > "$committed_retain_state/granted-$committed_principal-aos-skills"
  : > "$committed_retain_state/granted-$committed_principal-aos-forge"
done
if TEST_STATE="$committed_retain_state" AOS_HOME="$committed_retain_home" \
  TEST_FAIL_DISTRO_CAPSULE=aos-skills TEST_FAIL_DISTRO_PRINCIPAL=codex-code \
  "$repo_root/install.sh" --host claude --host codex --yes --no-install-aos \
  >"$work/committed-retain.out" 2>&1
then
  echo "later host failure after a committed host was reported successful" >&2
  exit 1
fi
test "$(readlink "$committed_retain_home/extensions/oracles/claude/current")" \
  = "releases/$ORACLE_VERSION"
test "$(readlink "$committed_retain_home/extensions/oracles/codex/current")" \
  = releases/0.2.6
test "$(sed -n '1p' "$committed_retain_state/installed-default-aos-skills")" \
  = "$product_skills_hash"
test "$(sed -n '1p' "$committed_retain_state/installed-claude-code-aos-skills")" \
  = "$product_skills_hash"
test "$(sed -n '1p' "$committed_retain_state/installed-codex-code-aos-mcp")" \
  = "$product_mcp_hash"
test "$(sed -n '1p' "$committed_retain_state/installed-codex-code-aos-skills")" \
  = "$prior_skills_hash"
grep -Fxq "aos-oracles: retained AOS capsule updates: default:aos-skills codex-code:aos-mcp" \
  "$work/committed-retain.out"
if grep -Fq "claude-code:" "$work/committed-retain.out"; then
  echo "committed host capsules were described as rolled back" >&2
  exit 1
fi

for managed_host in claude codex grok; do
  case "$managed_host" in
    claude) managed_principal=claude-code ;;
    codex) managed_principal=codex-code ;;
    grok) managed_principal=grok-code ;;
  esac
  mismatch_state="$work/managed-skills-mismatch-$managed_host-state"
  mismatch_home="$home/managed-skills-mismatch-$managed_host/.aos"
  mkdir -p "$mismatch_state" "$mismatch_home"
  : > "$mismatch_home/runtime-running"
  : > "$mismatch_state/group-$managed_host"
  : > "$mismatch_state/agent-$managed_principal"
  plant_prior_managed_aos_mcp "$mismatch_home" "$managed_host" "$managed_principal"
  plant_prior_ce_release "$mismatch_home"
  plant_current_ce_release "$mismatch_home"
  write_test_capsule "$mismatch_state" default aos-mcp \
    "$product_mcp_hash" \
    "$mismatch_home/releases/2026.9.1/capsules/aos-mcp.capsule" \
    2026-09-01T00:00:00+00:00 2026-09-01T00:00:00+00:00
  write_test_capsule "$mismatch_state" default aos-skills \
    "$product_skills_hash" \
    "$mismatch_home/releases/2026.9.1/capsules/aos-skills.capsule" \
    2026-09-01T00:00:00+00:00 2026-09-01T00:00:00+00:00
  write_test_capsule "$mismatch_state" default aos-forge \
    "$product_forge_hash" \
    "$mismatch_home/releases/2026.9.1/capsules/aos-forge.capsule" \
    2026-09-01T00:00:00+00:00 2026-09-01T00:00:00+00:00
  write_test_capsule "$mismatch_state" "$managed_principal" aos-mcp \
    "$managed_mcp_hash" \
    "aos://capsule/$managed_mcp_hash" \
    2026-07-17T23:13:33+00:00 2026-07-17T23:13:33+00:00
  write_test_capsule "$mismatch_state" "$managed_principal" aos-skills \
    3333333333333333333333333333333333333333333333333333333333333333 \
    "aos://capsule/foreign-aos-skills" \
    2026-09-03T00:00:00+00:00 2026-09-03T00:00:00+00:00
  mismatch_start=$(wc -l < "$TEST_LOG")
  if TEST_STATE="$mismatch_state" AOS_HOME="$mismatch_home" \
    "$repo_root/install.sh" --host "$managed_host" --yes --no-install-aos \
    >"$work/managed-skills-mismatch-$managed_host.out" 2>&1
  then
    echo "foreign aos-skills hash with a prior managed pack was accepted for $managed_host" >&2
    exit 1
  fi
  grep -Fq "differs from the signed operator distribution" \
    "$work/managed-skills-mismatch-$managed_host.out"
  tail -n "+$((mismatch_start + 1))" "$TEST_LOG" \
    > "$work/managed-skills-mismatch-$managed_host.log"
  if grep -Fq 'aos --principal default init --yes' \
    "$work/managed-skills-mismatch-$managed_host.log"
  then
    echo "unmanaged $managed_host aos-skills mismatch triggered operator-distribution mutation" >&2
    exit 1
  fi
  if grep -Eq 'capsule install|distro apply' "$work/managed-skills-mismatch-$managed_host.log"; then
    echo "unmanaged $managed_host aos-skills mismatch installed replacement bytes" >&2
    exit 1
  fi
  test "$(readlink "$mismatch_home/extensions/oracles/$managed_host/current")" \
    = releases/0.2.6
  test "$(sed -n '1p' "$mismatch_state/installed-$managed_principal-aos-skills")" \
    = 3333333333333333333333333333333333333333333333333333333333333333
  test "$(sed -n '1p' "$mismatch_state/installed-$managed_principal-aos-mcp")" \
    = "$managed_mcp_hash"
done

undeclared_state="$work/undeclared-skills-state"
undeclared_home="$home/undeclared-skills/.aos"
mkdir -p "$undeclared_state" "$undeclared_home"
: > "$undeclared_home/runtime-running"
: > "$undeclared_state/group-codex"
: > "$undeclared_state/agent-codex-code"
plant_prior_managed_aos_mcp "$undeclared_home" codex codex-code
plant_prior_ce_release "$undeclared_home"
plant_current_ce_release "$undeclared_home"
cat > "$undeclared_home/extensions/oracles/codex/releases/0.2.6/Pack.lock" <<EOF
schema-version = 1

[pack]
version = "0.2.6"
host = "codex"
principal = "codex-code"

[[capsule]]
name = "aos-mcp"
asset = "aos-mcp.capsule"
wasm-blake3 = "$managed_mcp_hash"
EOF
cat > "$undeclared_home/extensions/oracles/codex/releases/0.2.6/ManagedCapsules.toml" <<EOF
schema-version = 1

[[capsule]]
name = "aos-mcp"
wasm-hash = "$managed_mcp_hash"
EOF
write_test_capsule "$undeclared_state" default aos-mcp \
  "$product_mcp_hash" \
  "$undeclared_home/releases/2026.9.1/capsules/aos-mcp.capsule" \
  2026-09-01T00:00:00+00:00 2026-09-01T00:00:00+00:00
write_test_capsule "$undeclared_state" default aos-skills \
  "$product_skills_hash" \
  "$undeclared_home/releases/2026.9.1/capsules/aos-skills.capsule" \
  2026-09-01T00:00:00+00:00 2026-09-01T00:00:00+00:00
write_test_capsule "$undeclared_state" default aos-forge \
  "$product_forge_hash" \
  "$undeclared_home/releases/2026.9.1/capsules/aos-forge.capsule" \
  2026-09-01T00:00:00+00:00 2026-09-01T00:00:00+00:00
write_test_capsule "$undeclared_state" codex-code aos-mcp \
  "$managed_mcp_hash" \
  "aos://capsule/$managed_mcp_hash" \
  2026-07-17T23:13:33+00:00 2026-07-17T23:13:33+00:00
write_test_capsule "$undeclared_state" codex-code aos-skills \
  "$prior_skills_hash" \
  "aos://capsule/$prior_skills_hash" \
  2026-07-17T23:13:33+00:00 2026-07-17T23:13:33+00:00
if TEST_STATE="$undeclared_state" AOS_HOME="$undeclared_home" \
  "$repo_root/install.sh" --host codex --yes --no-install-aos \
  >"$work/undeclared-skills.out" 2>&1
then
  echo "old distro aos-skills without a previous pack aos-capsule declaration was accepted" >&2
  exit 1
fi
grep -Fq "differs from the signed operator distribution" "$work/undeclared-skills.out"
test "$(readlink "$undeclared_home/extensions/oracles/codex/current")" = releases/0.2.6
test "$(sed -n '1p' "$undeclared_state/installed-codex-code-aos-skills")" = "$prior_skills_hash"

minimal_assets="$work/minimal-assets"
mkdir -p "$minimal_assets"
for asset in \
  aos-oracle-plugins.tar.gz runtime-compatibility.toml codex.toml
do
  cp "$assets/$asset" "$minimal_assets/$asset"
done
: > "$minimal_assets/BLAKE3SUMS.txt"
for asset in \
  codex-pack.toml \
  aos-oracle-plugins.tar.gz runtime-compatibility.toml
do
  source_name=$asset
  case "$asset" in
    codex-pack.toml) source_name=codex.toml ;;
  esac
  digest=$(shasum -a 256 "$minimal_assets/$source_name" | awk '{print $1}')
  printf '%s  %s\n' "$digest" "$asset" >> "$minimal_assets/BLAKE3SUMS.txt"
done
minimal_home="$home/minimal/.aos"
minimal_state="$work/minimal-state"
mkdir -p "$minimal_state"
TEST_STATE="$minimal_state" AOS_HOME="$minimal_home" AOS_ORACLE_ASSETS="$minimal_assets" \
  "$repo_root/install.sh" --host codex --yes --no-install-aos
test -f "$minimal_home/extensions/oracles/codex/Pack.lock"

first_lock=$(shasum -a 256 "$lock" | awk '{print $1}')
init_count=$(grep -Fc 'aos --principal default init --yes' "$TEST_LOG" || true)
repeat_start=$(wc -l < "$TEST_LOG")
"$repo_root/install.sh" --host codex --yes --no-install-aos
test "$first_lock" = "$(shasum -a 256 "$lock" | awk '{print $1}')"
test "$(grep -Fc 'aos --principal default init --yes' "$TEST_LOG" || true)" -eq "$init_count"
tail -n "+$((repeat_start + 1))" "$TEST_LOG" > "$work/repeat-install.log"
grep -Fq 'aos --principal default start' "$work/repeat-install.log"
grep -Fq 'aos --principal default stop' "$work/repeat-install.log"
if grep -Fq 'capsule install' "$work/repeat-install.log"; then
  echo 'repeated Oracle installation reinstalled a matching managed capsule' >&2
  exit 1
fi
test ! -e "$AOS_HOME/runtime-running"

# A daemon selected by an older host plugin from another project is stopped
# through the recovery command and restarted in the product-owned workspace.
stale_home="$home/stale-workspace/.aos"
stale_state="$work/stale-workspace-state"
mkdir -p "$stale_state"
mkdir -p "$stale_home"
: > "$stale_home/runtime-running"
stale_start=$(wc -l < "$TEST_LOG")
TEST_STATE="$stale_state" AOS_HOME="$stale_home" TEST_STALE_WORKSPACE=1 \
  "$repo_root/install.sh" --host codex --yes --no-install-aos
tail -n "+$((stale_start + 1))" "$TEST_LOG" > "$work/stale-workspace.log"
grep -Fq 'aos --principal default ps --format json' "$work/stale-workspace.log"
grep -Fq 'aos --principal default stop' "$work/stale-workspace.log"
grep -Fq 'aos --principal default init --yes' "$work/stale-workspace.log"

failed_probe_home="$home/failed-workspace-probe/.aos"
mkdir -p "$failed_probe_home"
: > "$failed_probe_home/runtime-running"
failed_probe_start=$(wc -l < "$TEST_LOG")
if AOS_HOME="$failed_probe_home" TEST_PS_FAILURE=1 \
  "$repo_root/install.sh" --host codex --yes --no-install-aos
then
  echo "unrelated runtime probe failure was treated as a workspace mismatch" >&2
  exit 1
fi
tail -n "+$((failed_probe_start + 1))" "$TEST_LOG" > "$work/failed-workspace-probe.log"
if grep -Fq 'aos --principal default stop' "$work/failed-workspace-probe.log"; then
  echo "unrelated runtime probe failure stopped the runtime" >&2
  exit 1
fi

# The status command itself can report a running daemon from another project
# before it can emit JSON. The installer must treat that exact diagnostic as a
# stale workspace selection, stop the daemon, and continue in the product
# workspace; a status error must not be silently treated as stopped.
status_workspace_home="$home/status-workspace/.aos"
status_workspace_state="$work/status-workspace-state"
mkdir -p "$status_workspace_state" "$status_workspace_home"
: > "$status_workspace_home/runtime-running"
status_workspace_start=$(wc -l < "$TEST_LOG")
TEST_STATE="$status_workspace_state" AOS_HOME="$status_workspace_home" \
  TEST_STATUS_WORKSPACE=1 "$repo_root/install.sh" --host codex --yes --no-install-aos
tail -n "+$((status_workspace_start + 1))" "$TEST_LOG" \
  > "$work/status-workspace.log"
grep -Fq 'aos status --json' "$work/status-workspace.log"
grep -Fq 'aos --principal default stop' "$work/status-workspace.log"
grep -Fq 'aos --principal default init --yes' "$work/status-workspace.log"
status_probe=$(grep -n 'aos status --json' "$work/status-workspace.log" | head -n1 | cut -d: -f1)
status_stop=$(grep -n 'aos --principal default stop' "$work/status-workspace.log" | head -n1 | cut -d: -f1)
status_init=$(grep -n 'aos --principal default init --yes' "$work/status-workspace.log" | head -n1 | cut -d: -f1)
status_start=$(grep -n 'aos --principal default start' "$work/status-workspace.log" | head -n1 | cut -d: -f1)
test "$status_probe" -lt "$status_stop"
test "$status_stop" -lt "$status_start"
test "$status_start" -lt "$status_init"
test -f "$status_workspace_state/default-initialized"
test -f "$status_workspace_state/agent-codex-code"
test -f "$status_workspace_home/extensions/oracles/codex/Pack.lock"
test -f "$status_workspace_home/runtime-running"

# An unrelated status failure is not evidence that the daemon is stopped. It
# must fail closed without stopping the runtime or beginning first-boot state.
status_failure_home="$home/status-failure/.aos"
status_failure_state="$work/status-failure-state"
mkdir -p "$status_failure_state" "$status_failure_home"
: > "$status_failure_home/runtime-running"
status_failure_start=$(wc -l < "$TEST_LOG")
if TEST_STATE="$status_failure_state" AOS_HOME="$status_failure_home" \
  TEST_STATUS_FAILURE=1 "$repo_root/install.sh" --host codex --yes --no-install-aos \
  >"$work/status-failure.out" 2>&1
then
  echo "unrelated status failure was treated as a successful runtime query" >&2
  exit 1
fi
grep -Fq 'could not query Unicity CE status: error: daemon status transport failed' \
  "$work/status-failure.out"
tail -n "+$((status_failure_start + 1))" "$TEST_LOG" \
  > "$work/status-failure.log"
if grep -Fq 'aos --principal default stop' "$work/status-failure.log" \
  || grep -Fq 'aos --principal default init --yes' "$work/status-failure.log"
then
  echo "unrelated status failure mutated or stopped the runtime" >&2
  exit 1
fi
test -f "$status_failure_home/runtime-running"
test ! -e "$status_failure_state/default-initialized"

# A successful status response must be a well-formed object with exactly one
# supported top-level state. Malformed, empty, unknown, nested, and duplicate
# state fields fail before any start/stop/init mutation.
for status_shape in empty malformed unknown nested duplicate trailing; do
  strict_home="$home/status-strict-$status_shape/.aos"
  strict_state="$work/status-strict-$status_shape-state"
  mkdir -p "$strict_state" "$strict_home"
  strict_start=$(wc -l < "$TEST_LOG")
  if TEST_STATE="$strict_state" AOS_HOME="$strict_home" \
    TEST_STATUS_SHAPE="$status_shape" \
    "$repo_root/install.sh" --host codex --yes --no-install-aos \
    >"$work/status-strict-$status_shape.out" 2>&1
  then
    echo "status shape $status_shape was accepted" >&2
    exit 1
  fi
  tail -n "+$((strict_start + 1))" "$TEST_LOG" \
    > "$work/status-strict-$status_shape.log"
  if grep -Eq 'aos --principal default (start|stop|init --yes)' \
    "$work/status-strict-$status_shape.log"; then
    echo "status shape $status_shape mutated runtime state" >&2
    exit 1
  fi
  test ! -e "$strict_home/runtime-running"
done

distribution=$(grep -n 'aos --principal default init --yes' "$TEST_LOG" | head -n1 | cut -d: -f1)
create=$(grep -n 'agent create codex-code' "$TEST_LOG" | head -n1 | cut -d: -f1)
grant=$(grep -n 'agent modify codex-code' "$TEST_LOG" | head -n1 | cut -d: -f1)
test "$distribution" -lt "$create"
test "$create" -lt "$grant"

# Grok is a separate pack. Installing it provisions only grok-code, the Oracle
# broker, and the signed pack's selected AOS services; it installs its own host
# plugin, writes its own receipt, and leaves legacy Astrid plugin state alone.
legacy_grok="$home/.grok/plugins/astrid/private-state"
mkdir -p "$(dirname "$legacy_grok")"
printf 'legacy grok plugin state\n' > "$work/grok-before"
cp "$work/grok-before" "$legacy_grok"
grok_start=$(wc -l < "$TEST_LOG")
"$repo_root/install.sh" --host grok --yes --no-install-aos
tail -n "+$((grok_start + 1))" "$TEST_LOG" > "$work/grok-only.log"
cmp "$work/grok-before" "$legacy_grok"
if grep -Eq '^aos .* (init|capsule install|distro apply)( |$)' "$work/grok-only.log"; then
  echo "Grok provisioning re-applied or bypassed the operator distribution" >&2
  exit 1
fi
grep -Fq -- 'agent modify grok-code --add-capsule aos-mcp' "$work/grok-only.log"
grep -Fq -- '--add-capsule aos-skills' "$work/grok-only.log"
grep -Fq -- '--add-capsule aos-forge' "$work/grok-only.log"
grep -Eq '^grok plugin install .*/plugins/grok --trust$' "$work/grok-only.log"
if grep -Eq '^(codex|claude) ' "$work/grok-only.log"; then
  echo "Grok installation touched another oracle host" >&2
  exit 1
fi
grok_receipt="$AOS_HOME/extensions/oracles/grok/current/Receipt.toml"
test -f "$grok_receipt"
grep -Fq 'host = "grok"' "$grok_receipt"
grep -Fq 'principal = "grok-code"' "$grok_receipt"

# A host plugin uses the host application's existing authentication. Installing
# the external Claude plugin must not require or consume an Anthropic API key.
claude_start=$(wc -l < "$TEST_LOG")
env -u ANTHROPIC_API_KEY \
  "$repo_root/install.sh" --host claude --yes --no-install-aos
test -f "$AOS_HOME/extensions/oracles/claude/Pack.lock"
tail -n "+$((claude_start + 1))" "$TEST_LOG" > "$work/claude-only.log"
if grep -Eq '^aos .* (init|capsule install|distro apply)( |$)' "$work/claude-only.log"; then
  echo "Claude provisioning re-applied or bypassed the operator distribution" >&2
  exit 1
fi
grep -Fq -- 'agent modify claude-code --add-capsule aos-mcp' "$work/claude-only.log"
grep -Fq -- '--add-capsule aos-skills' "$work/claude-only.log"
grep -Fq -- '--add-capsule aos-forge' "$work/claude-only.log"
grep -Fq 'claude plugin install unicity-aos@unicity-aos-oracles' "$TEST_LOG"
grep -Eq "^claude plugin marketplace add /.*/extensions/oracles/plugins/${ORACLE_VERSION_RE}$" "$TEST_LOG"
if grep -Eq 'capsule install .*/claude-(install|runner)\.capsule' "$work/claude-only.log"; then
  echo "external Claude plugin installed an AOS-managed workload adapter" >&2
  exit 1
fi
if grep -Fq 'claude-vars ' "$work/claude-only.log"; then
  echo "external Claude plugin consumed workload authentication variables" >&2
  exit 1
fi

# Claude exposes installed plugin and marketplace JSON. Matching user-scope
# registration and a byte-identical installed tree avoid marketplace churn;
# missing registration or changed installed bytes still trigger repair.
claude_reuse_home="$home/claude-reuse/.aos"
claude_reuse_state="$work/claude-reuse-state"
claude_json_state="$work/claude-json-state"
mkdir -p "$claude_reuse_state"
TEST_STATE="$claude_reuse_state" AOS_HOME="$claude_reuse_home" \
  TEST_CLAUDE_JSON_STATE="$claude_json_state" \
  "$repo_root/install.sh" --host claude --yes --no-install-aos
claude_reuse_start=$(wc -l < "$TEST_LOG")
TEST_STATE="$claude_reuse_state" AOS_HOME="$claude_reuse_home" \
  TEST_CLAUDE_JSON_STATE="$claude_json_state" \
  "$repo_root/install.sh" --host claude --yes --no-install-aos
tail -n "+$((claude_reuse_start + 1))" "$TEST_LOG" > "$work/claude-reuse.log"
grep -Fq 'claude plugin list --json' "$work/claude-reuse.log"
grep -Fq 'claude plugin marketplace list --json' "$work/claude-reuse.log"
if grep -Eq '^claude plugin (install|marketplace (remove|add)) ' "$work/claude-reuse.log"; then
  echo 'matching Claude plugin was reinstalled' >&2
  exit 1
fi
rm "$claude_json_state/marketplace"
claude_repair_start=$(wc -l < "$TEST_LOG")
TEST_STATE="$claude_reuse_state" AOS_HOME="$claude_reuse_home" \
  TEST_CLAUDE_JSON_STATE="$claude_json_state" \
  "$repo_root/install.sh" --host claude --yes --no-install-aos
tail -n "+$((claude_repair_start + 1))" "$TEST_LOG" > "$work/claude-registration-repair.log"
grep -Fq 'claude plugin marketplace add ' "$work/claude-registration-repair.log"
grep -Fq 'claude plugin install unicity-aos@unicity-aos-oracles' \
  "$work/claude-registration-repair.log"
changed_plugin_file=$(find "$claude_json_state/cache" -type f -print -quit)
claude_helper=$(find "$claude_json_state/cache" -path '*/bin/aos-doctor' -type f -print -quit)
test -n "$claude_helper"
chmod 644 "$claude_helper"
claude_mode_start=$(wc -l < "$TEST_LOG")
TEST_STATE="$claude_reuse_state" AOS_HOME="$claude_reuse_home" \
  TEST_CLAUDE_JSON_STATE="$claude_json_state" \
  "$repo_root/install.sh" --host claude --yes --no-install-aos
tail -n "+$((claude_mode_start + 1))" "$TEST_LOG" > "$work/claude-mode-repair.log"
grep -Fq 'claude plugin install unicity-aos@unicity-aos-oracles' "$work/claude-mode-repair.log"
test -x "$claude_helper"
test -n "$changed_plugin_file"
printf 'locally changed\n' >> "$changed_plugin_file"
claude_repair_start=$(wc -l < "$TEST_LOG")
TEST_STATE="$claude_reuse_state" AOS_HOME="$claude_reuse_home" \
  TEST_CLAUDE_JSON_STATE="$claude_json_state" \
  "$repo_root/install.sh" --host claude --yes --no-install-aos
tail -n "+$((claude_repair_start + 1))" "$TEST_LOG" > "$work/claude-content-repair.log"
grep -Fq 'claude plugin install unicity-aos@unicity-aos-oracles' \
  "$work/claude-content-repair.log"

# A plugin failure leaves no success receipt for a fresh installation.
failed_plugin_home="$home/plugin-failure/.aos"
failed_plugin_home_state="$failed_plugin_home/test-state"
failed_plugin_state="$failed_plugin_home_state"
failed_plugin_marketplace="$failed_plugin_home/fake-host-marketplace"
if TEST_FAIL_PLUGIN=1 TEST_STATE="$failed_plugin_state" \
  TEST_PLUGIN_STATE="$failed_plugin_marketplace" AOS_HOME="$failed_plugin_home" \
  "$repo_root/install.sh" --host codex --yes --no-install-aos \
  >"$work/failed-plugin-fresh.out" 2>&1
then
  echo "oracle install unexpectedly succeeded after plugin failure" >&2
  cat "$work/failed-plugin-fresh.out" >&2
  exit 1
fi
if grep -Fq "retained AOS capsule updates:" "$work/failed-plugin-fresh.out"; then
  echo "fresh-home wipe reported retained AOS capsule updates" >&2
  exit 1
fi
test -d "$failed_plugin_home/extensions/oracles"
test -z "$(find "$failed_plugin_home" ! -type d -print)"
test ! -e "$failed_plugin_state/default-initialized"
test ! -e "$failed_plugin_state/agent-codex-code"
test ! -e "$failed_plugin_state/granted-codex-code-aos-mcp"
test ! -e "$failed_plugin_home/extensions/oracles/codex/Pack.lock"
test ! -e "$failed_plugin_home/extensions/oracles/codex/current"
test ! -e "$failed_plugin_home/extensions/oracles/.install.lock"

# A release-directory substitution after the early preflight fails receipt
# commit, writes nothing to the substituted destination, and rolls back the
# entire fresh AOS transaction.
swap_home="$home/release-swap/.aos"
swap_state="$swap_home/test-state"
swap_outside="$work/release-swap-outside"
mkdir -p "$swap_outside"
printf 'not Oracle trust state\n' > "$swap_outside/receipt"
if TEST_SWAP_RELEASES=1 TEST_SWAP_TARGET="$swap_outside" \
  TEST_STATE="$swap_state" AOS_HOME="$swap_home" \
  "$repo_root/install.sh" --host codex --yes --no-install-aos
then
  echo "swapped receipt release root unexpectedly committed" >&2
  exit 1
fi
test -d "$swap_home/extensions/oracles"
test -z "$(find "$swap_home" ! -type d -print)"
test ! -e "$swap_state/default-initialized"
test ! -e "$swap_state/agent-codex-code"
test ! -e "$swap_state/granted-codex-code-aos-mcp"
test "$(cat "$swap_outside/receipt")" = 'not Oracle trust state'
test ! -e "$swap_outside/Receipt.toml"

# A failed host-plugin replacement cannot advance an already authenticated
# Oracle generation. Its immutable receipt and selected current generation
# remain byte-for-byte available for a later clean retry.
prior_plugin_home="$home/plugin-failure-prior/.aos"
prior_plugin_state="$work/plugin-failure-prior-state"
prior_receipt="$prior_plugin_home/extensions/oracles/codex/releases/0.2.6"
mkdir -p "$prior_plugin_state" "$prior_receipt"
cat > "$prior_receipt/Pack.lock" <<'EOF'
schema-version = 1

[pack]
version = "0.2.6"
host = "codex"
principal = "codex-code"
EOF
cat > "$prior_receipt/Receipt.toml" <<'EOF'
schema-version = 1
oracle-version = "0.2.6"
host = "codex"
principal = "codex-code"
source = "release"
EOF
printf 'authenticated prior generation\n' > "$prior_receipt/prior-marker"
ln -s releases/0.2.6 "$prior_plugin_home/extensions/oracles/codex/current"
ln -s current/Pack.lock "$prior_plugin_home/extensions/oracles/codex/Pack.lock"
prior_receipt_hash=$(shasum -a 256 "$prior_receipt/Receipt.toml" | awk '{print $1}')
if TEST_FAIL_PLUGIN=1 TEST_STATE="$prior_plugin_state" AOS_HOME="$prior_plugin_home" \
  "$repo_root/install.sh" --host codex --yes --no-install-aos
then
  echo "oracle replacement unexpectedly succeeded after plugin failure" >&2
  exit 1
fi
test "$(readlink "$prior_plugin_home/extensions/oracles/codex/current")" = releases/0.2.6
test ! -e "$prior_plugin_home/extensions/oracles/codex/releases/$ORACLE_VERSION"
test "$(shasum -a 256 "$prior_receipt/Receipt.toml" | awk '{print $1}')" \
  = "$prior_receipt_hash"
grep -Fxq 'authenticated prior generation' "$prior_receipt/prior-marker"

cat > "$fake_bin/stat" <<'STAT'
#!/usr/bin/env bash
if [ "$1" = -c ]; then
  # Model GNU octal output for each actual file, not a constant Pack.lock
  # permission that would hide unrelated snapshot/receipt mode damage.
  /usr/bin/stat "$@" 2>/dev/null || /usr/bin/stat -f '%Lp' "$3"
elif [ "$1" = -f ]; then
  cat <<'GNU'
  File: "/fixture/Pack.lock"
  Size: 0          Blocks: 0          IO Block: 4096   regular file
Device: 8,2   Inode: 1   Links: 1
Access: (0604/-rw----r--)  Uid: ( 1000/    user)   Gid: ( 1000/ group)
GNU
else
  exec /usr/bin/stat "$@"
fi
STAT
chmod 755 "$fake_bin/stat"
grep -Fq 'Device: 8,2' "$fake_bin/stat"

# A multi-host transaction cannot delete one shared plugin snapshot that an
# already committed host selects. When the next host fails, its own regular
# Pack.lock must also return byte-for-byte, not merely the prior symlink case.
multi_host_home="$home/multi-host-partial/.aos"
multi_host_state="$work/multi-host-state"
multi_host_grok_receipt="$multi_host_home/extensions/oracles/grok/releases/0.2.8"
mkdir -p "$multi_host_state" "$multi_host_grok_receipt"
cat > "$multi_host_grok_receipt/Pack.lock" <<'EOF'
schema-version = 1

[pack]
version = "0.2.8"
host = "grok"
principal = "grok-code"
EOF
cat > "$work/multi-host-grok-Pack.lock" <<'EOF'
schema-version = 1

[pack]
version = "0.2.8"
host = "grok"
principal = "grok-code"
# byte-for-byte prior regular lock
EOF
cp -p "$work/multi-host-grok-Pack.lock" \
  "$multi_host_home/extensions/oracles/grok/Pack.lock"
cat > "$multi_host_grok_receipt/Receipt.toml" <<'EOF'
schema-version = 1
oracle-version = "0.2.8"
host = "grok"
principal = "grok-code"
EOF
chmod 604 "$multi_host_home/extensions/oracles/grok/Pack.lock"
ln -s releases/0.2.8 "$multi_host_home/extensions/oracles/grok/current"
if env PATH="$fake_bin:$PATH" TEST_FAIL_PLUGIN_HOST=grok \
  TEST_STATE="$multi_host_state" AOS_HOME="$multi_host_home" \
  "$repo_root/install.sh" --host codex --host grok --yes --no-install-aos
then
  echo "second host failure unexpectedly completed the multi-host install" >&2
  exit 1
fi
shared_snapshot="$multi_host_home/extensions/oracles/plugins/$ORACLE_VERSION"
test -f "$shared_snapshot/plugins/claude/bin/aos-up"
test -f "$shared_snapshot/plugins/unicity-aos/.aos-oracle-version"
codex_receipt="$multi_host_home/extensions/oracles/codex/releases/$ORACLE_VERSION"
test -f "$codex_receipt/Pack.lock"
test "$(readlink "$multi_host_home/extensions/oracles/codex/current")" = "releases/$ORACLE_VERSION"
grok_pack_lock="$multi_host_home/extensions/oracles/grok/Pack.lock"
test -f "$grok_pack_lock"
test ! -L "$grok_pack_lock"
cmp -s "$grok_pack_lock" "$work/multi-host-grok-Pack.lock"
pack_lock_mode=$(stat -c '%a' "$grok_pack_lock" 2>/dev/null \
  || stat -f '%Lp' "$grok_pack_lock" 2>/dev/null \
  || true)
case "$pack_lock_mode" in
  ''|*[!0-7]*)
    echo "could not read an octal Pack.lock mode for $grok_pack_lock" >&2
    exit 1
    ;;
esac
if [ "$pack_lock_mode" != 604 ]; then
  echo "Pack.lock mode is $pack_lock_mode, expected 604" >&2
  exit 1
fi
test "$(readlink "$multi_host_home/extensions/oracles/grok/current")" = releases/0.2.8
test ! -e "$multi_host_home/extensions/oracles/grok/releases/$ORACLE_VERSION"
test ! -e "$multi_host_home/extensions/oracles/.install.lock"

# Local development assets cannot inherit a Sigstore bundle from an older
# remote receipt.
stale_bundle="$AOS_HOME/extensions/oracles/codex/Pack.lock.sigstore.json"
rm -f "$stale_bundle"
printf 'stale\n' > "$stale_bundle"
"$repo_root/install.sh" --host codex --yes --no-install-aos
test ! -e "$stale_bundle"

# A signed pack's product-version floor is enforced before any capsule from
# that pack is installed or its receipt is written.
incompatible_home="$home/incompatible/.aos"
incompatible_start=$(wc -l < "$TEST_LOG")
if TEST_AOS_VERSION=2025.9.0 AOS_HOME="$incompatible_home" \
  "$repo_root/install.sh" --host codex --yes --no-install-aos
then
  echo "pack unexpectedly installed on an incompatible AOS version" >&2
  exit 1
fi
tail -n "+$((incompatible_start + 1))" "$TEST_LOG" > "$work/incompatible.log"
if grep -Eq 'capsule install|distro apply' "$work/incompatible.log"; then
  echo "incompatible pack installed a capsule" >&2
  exit 1
fi
test ! -e "$incompatible_home/extensions/oracles/codex/Pack.lock"

# An exact product version request cannot silently settle on another version
# that merely satisfies the pack floor.
noop_installer="$work/aos-installer.sh"
printf '%s\n' '#!/usr/bin/env sh' 'exit 0' > "$noop_installer"
exact_home="$home/exact-version/.aos"
if TEST_AOS_VERSION=2026.1.1 AOS_HOME="$exact_home" \
  AOS_INSTALL_URL="file://$noop_installer" \
  "$repo_root/install.sh" --host codex --yes --aos-version 2026.2.0
then
  echo "exact AOS version mismatch unexpectedly succeeded" >&2
  exit 1
fi
test ! -e "$exact_home/extensions/oracles/.install.lock"

# Checksum-authenticated historical exact pins remain installable. The
# currently published Oracle 2026.9.1 document is =2026.9.1; new source
# publishes stay >=2026.9.1. The installed receipt must keep the signed
# operator so resolve-time equality still enforces an exact pin.
plant_runtime_requirement() {
  dest=$1
  requirement=$2
  mkdir -p "$dest"
  cp -R "$assets/." "$dest/"
  python3 - "$dest/runtime-compatibility.toml" "$requirement" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
requirement = sys.argv[2]
text = path.read_text()
needle = 'version-requirement = ">=2026.9.1"'
if needle not in text:
    raise SystemExit("fixture runtime compatibility was not a published minimum")
path.write_text(text.replace(needle, f'version-requirement = "{requirement}"', 1))
PY
  write_fixture_checksums "$dest"
}

historical_assets="$work/historical-runtime-assets"
plant_runtime_requirement "$historical_assets" "=2026.9.1"
historical_home="$home/historical-runtime/.aos"
if ! AOS_HOME="$historical_home" AOS_ORACLE_ASSETS="$historical_assets" \
  "$repo_root/install.sh" --host codex --yes --no-install-aos \
  >"$work/historical-runtime.out" 2>&1
then
  echo "authenticated historical exact pin failed to install" >&2
  cat "$work/historical-runtime.out" >&2
  exit 1
fi
test -f "$historical_home/extensions/oracles/codex/Pack.lock"
grep -Fq 'version-requirement = "=2026.9.1"' \
  "$historical_home/extensions/oracles/codex/releases/$ORACLE_VERSION/runtime-compatibility.toml"
grep -Fq 'version-requirement = "=2026.9.1"' \
  "$historical_home/extensions/oracles/codex/current/runtime-compatibility.toml"

# Requirement floors that do not equal the document version fail document
# validation after checksum authentication, not as a checksum mismatch.
mismatch_index=0
for mismatch in "=2026.9.2" ">=2026.8.0" ">2026.9.1"; do
  mismatch_index=$((mismatch_index + 1))
  mismatch_assets="$work/mismatch-runtime-$mismatch_index"
  plant_runtime_requirement "$mismatch_assets" "$mismatch"
  mismatch_home="$home/mismatch-runtime-$mismatch_index/.aos"
  if AOS_HOME="$mismatch_home" AOS_ORACLE_ASSETS="$mismatch_assets" \
    "$repo_root/install.sh" --host codex --yes --no-install-aos \
    >"$work/mismatch-runtime-$mismatch_index.out" 2>&1
  then
    echo "mismatched runtime requirement $mismatch unexpectedly installed" >&2
    exit 1
  fi
  if grep -Fq "BLAKE3 checksum mismatch" "$work/mismatch-runtime-$mismatch_index.out"; then
    echo "mismatched runtime requirement $mismatch failed as a checksum mismatch" >&2
    exit 1
  fi
  grep -Fq "signed runtime compatibility document" \
    "$work/mismatch-runtime-$mismatch_index.out"
  test ! -e "$mismatch_home/extensions/oracles/codex/Pack.lock"
done

# The signed checksum manifest is enforced for every staged pack asset.
tampered_assets="$work/tampered-assets"
mkdir -p "$tampered_assets"
cp -R "$assets/." "$tampered_assets/"
printf 'tampered\n' >> "$tampered_assets/codex.toml"
tampered_home="$home/tampered/.aos"
if AOS_HOME="$tampered_home" AOS_ORACLE_ASSETS="$tampered_assets" \
  "$repo_root/install.sh" --host codex --yes --no-install-aos
then
  echo "checksum-mismatched pack unexpectedly installed" >&2
  exit 1
fi
test ! -e "$tampered_home/extensions/oracles/codex/Pack.lock"

# Link entries are rejected before an archive can become an installed snapshot.
unsafe_assets="$work/unsafe-assets"
unsafe_tree="$work/unsafe-tree"
mkdir -p "$unsafe_assets" "$unsafe_tree"
cp -R "$assets/." "$unsafe_assets/"
tar -xzf "$unsafe_assets/aos-oracle-plugins.tar.gz" -C "$unsafe_tree"
ln -s /etc/passwd "$unsafe_tree/plugins/unicity-aos/unsafe-link"
tar -czf "$unsafe_assets/aos-oracle-plugins.tar.gz" -C "$unsafe_tree" .
write_fixture_checksums "$unsafe_assets"
unsafe_home="$home/unsafe-archive/.aos"
if AOS_HOME="$unsafe_home" AOS_ORACLE_ASSETS="$unsafe_assets" \
  "$repo_root/install.sh" --host codex --yes --no-install-aos
then
  echo "symlink-bearing plugin archive unexpectedly installed" >&2
  exit 1
fi
test ! -e "$unsafe_home/extensions/oracles/codex/Pack.lock"

hardlink_assets="$work/hardlink-assets"
hardlink_tree="$work/hardlink-tree"
mkdir -p "$hardlink_assets" "$hardlink_tree"
cp -R "$assets/." "$hardlink_assets/"
tar -xzf "$hardlink_assets/aos-oracle-plugins.tar.gz" -C "$hardlink_tree"
ln "$hardlink_tree/plugins/unicity-aos/.mcp.json" \
  "$hardlink_tree/plugins/unicity-aos/hardlink-entry"
tar -czf "$hardlink_assets/aos-oracle-plugins.tar.gz" -C "$hardlink_tree" .
write_fixture_checksums "$hardlink_assets"
if AOS_HOME="$home/hardlink-archive/.aos" AOS_ORACLE_ASSETS="$hardlink_assets" \
  "$repo_root/install.sh" --host codex --yes --no-install-aos
then
  echo "hardlink-bearing plugin archive unexpectedly installed" >&2
  exit 1
fi

special_assets="$work/special-assets"
special_tree="$work/special-tree"
mkdir -p "$special_assets" "$special_tree"
cp -R "$assets/." "$special_assets/"
tar -xzf "$special_assets/aos-oracle-plugins.tar.gz" -C "$special_tree"
mkfifo "$special_tree/plugins/unicity-aos/special-entry"
COPYFILE_DISABLE=1 tar -czf "$special_assets/aos-oracle-plugins.tar.gz" \
  -C "$special_tree" .
write_fixture_checksums "$special_assets"
if AOS_HOME="$home/special-archive/.aos" AOS_ORACLE_ASSETS="$special_assets" \
  "$repo_root/install.sh" --host codex --yes --no-install-aos
then
  echo "special-entry plugin archive unexpectedly installed" >&2
  exit 1
fi

# Destination containment is checked before release staging or AOS mutation. A
# symlinked plugin ancestor cannot turn extraction or rename into an escape.
aos_link_base="$home/destination-aos-base"
aos_link_real="$home/destination-aos-real"
plugin_link_home="$aos_link_base/aos"
plugin_escape="$home/destination-plugin-escape"
mkdir "$aos_link_real" "$plugin_escape"
ln -s "$aos_link_real" "$aos_link_base"
destination_state="$work/destination-aos-link-state"
mkdir -p "$destination_state"
aos_destination_log_start=$(wc -l < "$TEST_LOG")
if TEST_STATE="$destination_state" AOS_HOME="$plugin_link_home" \
  AOS_ORACLE_ASSETS="$assets" \
  "$repo_root/install.sh" --host codex --yes --no-install-aos \
  >"$work/destination-aos.out" 2>&1
then
  echo "symlinked AOS home ancestor was accepted" >&2
  exit 1
fi
grep -Fq "AOS home contains a symlink or non-directory: $aos_link_base" \
  "$work/destination-aos.out"
test ! -e "$aos_link_real/aos"
test "$(wc -l < "$TEST_LOG")" -eq "$aos_destination_log_start"

plugin_link_home="$home/destination-plugin-link/.aos"
plugin_escape="$home/destination-plugin-escape"
mkdir -p "$plugin_link_home/extensions/oracles" "$plugin_escape"
ln -s "$plugin_escape/plugins" "$plugin_link_home/extensions/oracles/plugins"
destination_state="$work/destination-link-state"
mkdir -p "$destination_state"
plugin_destination_log_start=$(wc -l < "$TEST_LOG")
if TEST_STATE="$destination_state" AOS_HOME="$plugin_link_home" \
  AOS_ORACLE_ASSETS="$assets" \
  "$repo_root/install.sh" --host codex --yes --no-install-aos \
  >"$work/destination-plugin.out" 2>&1
then
  echo "symlinked plugin ancestor was accepted" >&2
  exit 1
fi
grep -Fq "plugin snapshot root contains a symlink or non-directory" \
  "$work/destination-plugin.out"
test ! -e "$plugin_escape/plugins"
test "$(wc -l < "$TEST_LOG")" -eq "$plugin_destination_log_start"

# The immutable receipt destination is held with the same rule, even when the
# intermediate releases directory is real but the version leaf is a link.
receipt_link_home="$home/destination-receipt-link/.aos"
receipt_escape="$home/destination-receipt-escape"
mkdir -p "$receipt_link_home/extensions/oracles/codex/releases" "$receipt_escape"
ln -s "$receipt_escape/$ORACLE_VERSION" "$receipt_link_home/extensions/oracles/codex/releases/$ORACLE_VERSION"
destination_state="$work/destination-receipt-state"
mkdir -p "$destination_state"
receipt_destination_log_start=$(wc -l < "$TEST_LOG")
if TEST_STATE="$destination_state" AOS_HOME="$receipt_link_home" \
  AOS_ORACLE_ASSETS="$assets" \
  "$repo_root/install.sh" --host codex --yes --no-install-aos \
  >"$work/destination-receipt.out" 2>&1
then
  echo "symlinked receipt destination was accepted" >&2
  exit 1
fi
grep -Fq "codex receipt destination is a symlink" "$work/destination-receipt.out"
test ! -e "$receipt_escape/$ORACLE_VERSION"
test "$(wc -l < "$TEST_LOG")" -eq "$receipt_destination_log_start"

# A released version directory is checked against the staged signed bytes.
# Missing or altered managed files are repaired on a repeated installation.
immutable_home="$home/immutable/.aos"
immutable_state="$work/immutable-state"
mkdir -p "$immutable_state"
TEST_STATE="$immutable_state" AOS_HOME="$immutable_home" \
  "$repo_root/install.sh" --host codex --yes --no-install-aos
snapshot_manifest="$immutable_home/extensions/oracles/plugins/$ORACLE_VERSION/.agents/plugins/marketplace.json"
printf '\nmodified\n' >> "$snapshot_manifest"
TEST_STATE="$immutable_state" AOS_HOME="$immutable_home" \
  "$repo_root/install.sh" --host codex --yes --no-install-aos
if grep -Fq modified "$snapshot_manifest"; then
  echo "modified managed plugin snapshot was not repaired" >&2
  exit 1
fi
rm "$snapshot_manifest"
TEST_STATE="$immutable_state" AOS_HOME="$immutable_home" \
  "$repo_root/install.sh" --host codex --yes --no-install-aos
test -f "$snapshot_manifest"
snapshot_helper="$immutable_home/extensions/oracles/plugins/$ORACLE_VERSION/plugins/claude/bin/aos-doctor"
chmod 644 "$snapshot_helper"
TEST_STATE="$immutable_state" AOS_HOME="$immutable_home" \
  "$repo_root/install.sh" --host codex --yes --no-install-aos
test -x "$snapshot_helper"

receipt_home="$home/immutable-receipt/.aos"
receipt_state="$work/immutable-receipt-state"
mkdir -p "$receipt_state"
TEST_STATE="$receipt_state" AOS_HOME="$receipt_home" \
  "$repo_root/install.sh" --host codex --yes --no-install-aos
receipt="$receipt_home/extensions/oracles/codex/releases/$ORACLE_VERSION/Receipt.toml"
chmod 644 "$receipt"
TEST_STATE="$receipt_state" AOS_HOME="$receipt_home" \
  "$repo_root/install.sh" --host codex --yes --no-install-aos
test "$(stat -c '%a' "$receipt" 2>/dev/null || stat -f '%Lp' "$receipt")" = 600
printf '\nmodified = true\n' >> "$receipt"
TEST_STATE="$receipt_state" AOS_HOME="$receipt_home" \
  "$repo_root/install.sh" --host codex --yes --no-install-aos
if grep -Fq 'modified = true' "$receipt"; then
  echo "modified managed receipt was not repaired" >&2
  exit 1
fi
rm "$receipt"
TEST_STATE="$receipt_state" AOS_HOME="$receipt_home" \
  "$repo_root/install.sh" --host codex --yes --no-install-aos
test -f "$receipt"

# v0.2.0 provisioned a CE distro into each selected host principal before it
# installed the Oracle capsules. The v0.2.2 repair detaches only bindings whose
# exact identity is attributable to that transaction. Installed capsule files
# remain in place, unrelated grants survive, and same-ID local replacements are
# preserved before the new pack is staged.
upgrade_assets="$work/upgrade-assets"
cp -R "$assets" "$upgrade_assets"
write_fixture_checksums "$upgrade_assets"

legacy_home="$home/legacy-v020/.aos"
legacy_state="$work/legacy-state"
legacy_log="$work/legacy.log"
legacy_receipt="$legacy_home/extensions/oracles/codex/releases/0.2.0"
mkdir -p "$legacy_state" "$legacy_receipt" \
  "$legacy_home/releases/2026.1.1/capsules"
: > "$legacy_log"
: > "$legacy_home/runtime-running"
: > "$legacy_state/group-codex"
: > "$legacy_state/agent-codex-code"
cat > "$legacy_receipt/Receipt.toml" <<'EOF'
schema-version = 1
oracle-version = "0.2.0"
host = "codex"
principal = "codex-code"
source = "release"
EOF
cat > "$legacy_receipt/Pack.lock" <<'EOF'
schema-version = 1

[pack]
id = "codex-oracle"
name = "Unicity AOS for Codex"
version = "0.2.0"
host = "codex"
principal = "codex-code"
description = "Codex integration for Unicity AOS."
repository = "https://github.com/unicity-aos/oracles"
license = "MIT OR Apache-2.0"
aos-version = ">=2026.1.0"

[[capsule]]
name = "aos-mcp"
asset = "aos-mcp.capsule"

[[capsule]]
name = "codex-install"
asset = "codex-install.capsule"

[[capsule]]
name = "codex-runner"
asset = "codex-runner.capsule"
EOF
ln -s releases/0.2.0 "$legacy_home/extensions/oracles/codex/current"
ln -s current/Pack.lock "$legacy_home/extensions/oracles/codex/Pack.lock"
cat > "$legacy_home/releases/2026.1.1/Distro.toml" <<'EOF'
schema-version = 1

[distro]
id = "unicity-ce"
version = "2026.1.1"

[[capsule]]
name = "aos-cli"
source = "capsules/aos-cli.capsule"

[[capsule]]
name = "aos-fs"
source = "capsules/aos-fs.capsule"

[[capsule]]
name = "aos-skills"
source = "capsules/aos-skills.capsule"

[[capsule]]
name = "aos-forge"
source = "capsules/aos-forge.capsule"
EOF
: > "$legacy_home/releases/2026.1.1/capsules/aos-cli.capsule"
: > "$legacy_home/releases/2026.1.1/capsules/aos-fs.capsule"
: > "$legacy_home/releases/2026.1.1/capsules/aos-skills.capsule"
: > "$legacy_home/releases/2026.1.1/capsules/aos-forge.capsule"
printf '%s\n' \
  aos-cli.capsule \
  aos-fs.capsule \
  aos-skills.capsule \
  aos-forge.capsule \
  > "$legacy_home/releases/2026.1.1/capsule-assets.txt"

product_mcp_hash=$(tar -xOf "$product_assets/capsules/aos-mcp.capsule" aos_mcp.wasm \
  | b3sum | awk '{print $1}')
write_test_capsule "$legacy_state" codex-code aos-mcp \
  "$product_mcp_hash" \
  "$legacy_home/releases/2026.9.1/capsules/aos-mcp.capsule" \
  2026-07-17T23:13:33+00:00 2026-07-17T23:14:00+00:00
write_test_capsule "$legacy_state" codex-code codex-install \
  6c510fd2185311dd6de4fd44adb19f9ff19f2251adcad16ff18d859a434e8593 \
  /tmp/v0.2.0/codex-install.capsule \
  2026-07-17T23:13:33+00:00 2026-07-17T23:13:33+00:00
write_test_capsule "$legacy_state" codex-code codex-runner \
  eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee \
  /tmp/user/codex-runner.capsule \
  2026-07-17T23:13:33+00:00 2026-07-17T23:14:00+00:00
write_test_capsule "$legacy_state" codex-code aos-cli \
  dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd \
  "$legacy_home/releases/2026.1.1/capsules/aos-cli.capsule" \
  2026-07-17T23:12:00+00:00 2026-07-17T23:12:00+00:00
write_test_capsule "$legacy_state" codex-code aos-fs \
  cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc \
  "$legacy_home/releases/2026.1.1/capsules/aos-fs.capsule" \
  2026-07-17T23:12:00+00:00 2026-07-18T00:00:00+00:00
write_test_capsule "$legacy_state" codex-code user-capsule \
  bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb \
  /tmp/user/user-capsule.capsule \
  2026-07-17T20:00:00+00:00 2026-07-17T20:00:00+00:00
for capsule in aos-mcp codex-install codex-runner aos-cli aos-fs user-capsule; do
  : > "$legacy_state/granted-codex-code-$capsule"
done

if TEST_FAIL_PLUGIN=1 TEST_STATE="$legacy_state" TEST_LOG="$legacy_log" \
  TEST_AOS_VERSION=2026.9.1 AOS_HOME="$legacy_home" \
  AOS_ORACLE_ASSETS="$upgrade_assets" \
  "$repo_root/install.sh" --host codex --yes --no-install-aos \
    --oracle-version "$ORACLE_VERSION"
then
  echo "legacy repair unexpectedly committed after host plugin failure" >&2
  exit 1
fi
test -f "$legacy_state/granted-codex-code-codex-install"
test -f "$legacy_state/granted-codex-code-aos-cli"
test ! -e "$legacy_home/extensions/oracles/codex/releases/$ORACLE_VERSION"

TEST_STATE="$legacy_state" TEST_LOG="$legacy_log" \
  TEST_AOS_VERSION=2026.9.1 AOS_HOME="$legacy_home" \
  AOS_ORACLE_ASSETS="$upgrade_assets" \
  "$repo_root/install.sh" --host codex --yes --no-install-aos \
    --oracle-version "$ORACLE_VERSION"
test ! -e "$legacy_state/granted-codex-code-codex-install"
test ! -e "$legacy_state/granted-codex-code-aos-cli"
test -f "$legacy_state/granted-codex-code-codex-runner"
test -f "$legacy_state/granted-codex-code-aos-fs"
test -f "$legacy_state/granted-codex-code-user-capsule"
test -f "$legacy_state/granted-codex-code-aos-mcp"
test "$(sed -n '1p' "$legacy_state/installed-codex-code-aos-mcp")" \
  = "$product_mcp_hash"
test -f "$legacy_state/installed-codex-code-codex-install"
test -f "$legacy_home/extensions/oracles/codex/releases/$ORACLE_VERSION/ManagedCapsules.toml"
test "$(cat "$legacy_home/extensions/oracles/codex/releases/$ORACLE_VERSION/ManagedCapsules.toml")" \
  = 'schema-version = 1'
if grep -Eq 'codex-(install|runner)|aos-(cli|fs)' \
  "$legacy_home/extensions/oracles/codex/releases/$ORACLE_VERSION/ManagedCapsules.toml"
then
  echo "new Oracle receipt claimed an obsolete or CE capsule" >&2
  exit 1
fi

# The immutable current pack receipt remains stable when the user keeps a
# same-ID superseding implementation.
receipt_before=$(shasum -a 256 \
  "$legacy_home/extensions/oracles/codex/releases/$ORACLE_VERSION/ManagedCapsules.toml" \
  | awk '{print $1}')
TEST_STATE="$legacy_state" TEST_LOG="$legacy_log" \
  TEST_AOS_VERSION=2026.9.1 AOS_HOME="$legacy_home" \
  AOS_ORACLE_ASSETS="$upgrade_assets" \
  "$repo_root/install.sh" --host codex --yes --no-install-aos \
    --oracle-version "$ORACLE_VERSION"
test "$receipt_before" = "$(shasum -a 256 \
  "$legacy_home/extensions/oracles/codex/releases/$ORACLE_VERSION/ManagedCapsules.toml" \
  | awk '{print $1}')"
test "$(sed -n '1p' "$legacy_state/installed-codex-code-aos-mcp")" \
  = "$product_mcp_hash"

# A live per-home lock fails closed and an unsuccessful contender never removes
# the active installer's lock.
locked_home="$home/locked/.aos"
locked_state="$work/locked-state"
mkdir -p "$locked_state"
mkdir -p "$locked_home/extensions/oracles"
lock_path="$locked_home/extensions/oracles/.install.lock"
lock_ready="$work/live-lock-ready"
lock_release="$work/live-lock-release"
(
  exec 9>>"$lock_path"
  if command -v flock >/dev/null 2>&1; then
    flock -n 9
  else
    lockf -s -t 0 9
  fi
  : > "$lock_ready"
  while [ ! -e "$lock_release" ]; do sleep 0.01; done
) &
live_lock_pid=$!
while [ ! -e "$lock_ready" ]; do sleep 0.01; done
if TEST_STATE="$locked_state" AOS_HOME="$locked_home" \
  "$repo_root/install.sh" --host codex --yes --no-install-aos
then
  echo "installer lock without a published diagnostic pid was ignored" >&2
  : > "$lock_release"
  wait "$live_lock_pid"
  exit 1
fi
test ! -s "$lock_path"
printf '%s\n' "$live_lock_pid" > "$lock_path"
if TEST_STATE="$locked_state" AOS_HOME="$locked_home" \
  "$repo_root/install.sh" --host codex --yes --no-install-aos
then
  echo "concurrent installer lock was ignored" >&2
  kill "$live_lock_pid" 2>/dev/null || true
  exit 1
fi
test "$(cat "$lock_path")" = "$live_lock_pid"
: > "$lock_release"
wait "$live_lock_pid"

# A lock whose validated owner no longer exists is reclaimed atomically.
printf '%s\n' 999999999 > "$lock_path"
TEST_STATE="$locked_state" AOS_HOME="$locked_home" \
  "$repo_root/install.sh" --host codex --yes --no-install-aos
test ! -e "$locked_home/extensions/oracles/.install.lock"

# Missing and malformed stale lock files are reclaimed by the platform lock.
for abandoned in missing malformed; do
  abandoned_home="$home/abandoned-$abandoned/.aos"
  abandoned_state="$work/abandoned-$abandoned-state"
  mkdir -p "$abandoned_state"
  mkdir -p "$abandoned_home/extensions/oracles"
  : > "$abandoned_home/extensions/oracles/.install.lock"
  if [ "$abandoned" = malformed ]; then
    printf '%s\n' not-a-pid > "$abandoned_home/extensions/oracles/.install.lock"
  fi
  TEST_STATE="$abandoned_state" AOS_HOME="$abandoned_home" \
    "$repo_root/install.sh" --host codex --yes --no-install-aos
  test ! -e "$abandoned_home/extensions/oracles/.install.lock"
  test -f "$abandoned_home/extensions/oracles/codex/Pack.lock"
done

# An already-installed AOS does not silently opt out of stable reconciliation.
stable_home="$home/stable-reconcile/.aos"
mkdir -p "$stable_home/bin"
cp "$fake_bin/aos" "$stable_home/bin/aos"
stable_installer="$work/stable-installer.sh"
printf '%s\n' '#!/bin/sh' 'printf "stable-installer %s\n" "$*" >> "$TEST_LOG"' > "$stable_installer"
stable_start=$(wc -l < "$TEST_LOG")
AOS_HOME="$stable_home" AOS_INSTALL_URL="$stable_installer" \
  "$repo_root/install.sh" --plugins-only --host codex --yes
tail -n "+$((stable_start + 1))" "$TEST_LOG" > "$work/stable-reconcile.log"
grep -Fxq 'stable-installer --yes' "$work/stable-reconcile.log"

# The installer must also accept the last published pack, not only the next
# release's fixtures. That pack has no hook-adapter dependency or MCP configurer.
legacy_assets="$work/legacy-assets"
legacy_plugins="$work/legacy-plugins"
mkdir -p "$legacy_assets" "$legacy_plugins"
python3 - "$assets" "$legacy_assets" "$ORACLE_VERSION" <<'PY'
from pathlib import Path
import sys
source, destination = map(Path, sys.argv[1:3])
for host in ("claude", "codex", "grok"):
    text = (source / f"{host}.toml").read_text()
    text = text.replace(f'version = "{sys.argv[3]}"', 'version = "2026.9.1"')
    text = text.replace('[[aos-capsule]]\nname = "aos-hook-adapter-oracle"\navailability = "required"\n\n', '')
    (destination / f"{host}.toml").write_text(text)
PY
cp "$assets/runtime-compatibility.toml" "$legacy_assets/runtime-compatibility.toml"
tar -xzf "$assets/aos-oracle-plugins.tar.gz" -C "$legacy_plugins"
rm "$legacy_plugins/plugins/unicity-aos/bin/aos-configure-mcp"
tar -czf "$legacy_assets/aos-oracle-plugins.tar.gz" -C "$legacy_plugins" .
# Optional actual published assets exercise the same path with release bytes.
if [ -n "${TEST_PUBLISHED_ORACLE_ASSETS:-}" ]; then
  for host in claude codex grok; do
    cp "$TEST_PUBLISHED_ORACLE_ASSETS/$host-pack.toml" "$legacy_assets/$host.toml"
  done
  cp "$TEST_PUBLISHED_ORACLE_ASSETS/runtime-compatibility.toml" "$legacy_assets/runtime-compatibility.toml"
  cp "$TEST_PUBLISHED_ORACLE_ASSETS/aos-oracle-plugins.tar.gz" "$legacy_assets/aos-oracle-plugins.tar.gz"
fi
write_fixture_checksums "$legacy_assets"
for mode in full plugins; do
  legacy_home="$home/legacy-$mode/.aos"
  legacy_state="$work/legacy-$mode-state"
  mkdir -p "$legacy_state"
  legacy_args=(--no-install-aos)
  if [ "$mode" = plugins ]; then legacy_args+=(--plugins-only); fi
  AOS_ORACLE_ASSETS="$legacy_assets" AOS_ORACLES_VERSION=2026.9.1 \
    TEST_STATE="$legacy_state" AOS_HOME="$legacy_home" \
    "$repo_root/install.sh" --host codex --yes "${legacy_args[@]}"
  test -d "$legacy_home/extensions/oracles/plugins/2026.9.1"
  if [ "$mode" = full ]; then
    test -f "$legacy_state/granted-codex-code-aos-mcp"
    test ! -e "$legacy_state/granted-codex-code-aos-hook-adapter-oracle"
  fi
done

# The real installer must report the entire selected set after full provisioning.
all_home="$home/provisioned-hosts/.aos"
all_state="$work/provisioned-hosts-state"
mkdir -p "$all_state"
AOS_HOME="$all_home" TEST_STATE="$all_state" AOS_BIN_DIR="$fake_bin" \
  "$repo_root/install.sh" --host claude --host codex --host grok --yes --no-install-aos \
    --oracle-channel dev --result-file "$work/all-hosts.json"
python3 - "$work/all-hosts.json" "$all_home" <<'PY'
import json, pathlib, sys
result = json.loads(pathlib.Path(sys.argv[1]).read_text())
assert result['schema'] == 'aos-oracle-provisioning.v1'
assert result['hosts'] == [
    {'host': host, 'principal': host + '-code'} for host in ('claude', 'codex', 'grok')
]
for entry in result['hosts']:
    receipt = pathlib.Path(sys.argv[2]) / 'extensions/oracles' / entry['host'] / 'current/Receipt.toml'
    assert 'principal = "' + entry['principal'] + '"' in receipt.read_text().splitlines()
PY
if "$repo_root/install.sh" --host codex --yes --no-install-aos --result-file relative.json \
  >"$work/relative-result.log" 2>&1; then
  echo "relative result path accepted" >&2
  exit 1
fi
grep -Fq 'requires an absolute path' "$work/relative-result.log"

# Refuse existing results and dangling symlinks before provisioning anything.
printf 'preserve-existing-result\n' > "$work/existing-result.json"
ln -s "$work/missing-result-target" "$work/symlink-result.json"
for rejected_result in "$work/existing-result.json" "$work/symlink-result.json"; do
  if "$repo_root/install.sh" --host codex --yes --no-install-aos \
    --result-file "$rejected_result" >"$work/rejected-result.log" 2>&1; then
    echo "existing result path accepted: $rejected_result" >&2
    exit 1
  fi
done
grep -Fxq 'preserve-existing-result' "$work/existing-result.json"
test -L "$work/symlink-result.json"
test ! -e "$work/missing-result-target"

python3 "$repo_root/scripts/test_release_contract.py"
