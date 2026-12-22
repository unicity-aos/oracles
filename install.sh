#!/usr/bin/env sh
# Install signed Unicity AOS oracle packs and their host marketplace plugins.
set -eu
umask 077

ORACLES_REPO="${AOS_ORACLES_REPO:-unicity-aos/oracles}"
ORACLES_VERSION="${AOS_ORACLES_VERSION:-latest}"
ORACLE_CHANNEL=""
AOS_INSTALL_URL="${AOS_INSTALL_URL:-https://aos.unicity.ai/base-install.sh}"
AOS_HOME_DIR="${AOS_HOME:-$HOME/.aos}"
AOS_CHANNEL=""
AOS_VERSION=""
COSIGN_VERSION=v3.1.1
ASSUME_YES=0
ALL_HOSTS=0
NO_INSTALL_AOS=0
SKIP_HOST_PLUGIN=0
ALLOW_ORACLE_DOWNGRADE=0
PLUGINS_ONLY=0
CHECK_ONLY=0
JSON_OUTPUT=0
RESULT_FILE=
PROTECTED_ASSETS=
REQUESTED_HOSTS=""
LOCAL_ASSETS="${AOS_ORACLE_ASSETS:-}"
WORK=""
COSIGN=""
RELEASE_STAGE=""
PLUGIN_SNAPSHOT=""
PLUGIN_BLAKE3=""
ASSET_SOURCE="release"
B3SUM=""
INSTALL_LOCK=""
LOCK_HELD=0
LOCK_HOLDER_PID=""
PLUGIN_STAGE=""
RECEIPT_STAGE=""
PREVIOUS_BINDINGS=""
PREVIOUS_PACK=""
CURRENT_PACK_BINDINGS=""
INSTALL_TRANSACTION_ACTIVE=0
AOS_HOME_EXISTED=0
ROLLBACK_AOS_HOME=0
TRANSACTION_FAILED=0
NEW_PLUGIN_SNAPSHOT=""
NEW_RECEIPT=""
ROLLBACK_RECEIPT_HOST="codex"
RECEIPT_ROLLBACK_CAPTURED=0
# AOS distribution updates commit independently of the Oracle receipt.
# Receipt rollback must not be described as undoing them.
RETAINED_AOS_UPDATES=""
PRIOR_CURRENT_EXISTS=0
PRIOR_CURRENT_TARGET=""
PRIOR_PACK_LOCK_KIND=""
PRIOR_PACK_LOCK_TARGET=""
PRIOR_PACK_LOCK_BACKUP=""
PRIOR_PACK_LOCK_MODE=""
PRIOR_SIGNATURE_KIND=""
PRIOR_SIGNATURE_TARGET=""
PRIOR_SIGNATURE_BACKUP=""
PRIOR_SIGNATURE_MODE=""
COMMITTED_HOSTS=""
COMMITTED_RECEIPT_HOSTS=""
CAPSULE_RECORD_FOUND=0
RUNTIME_RESTORE_STOPPED=0
RUNTIME_STARTED_PID=""
DAEMON_STATUS_STATE=""
DAEMON_STATUS_PID=""
DAEMON_STATUS_ERROR_DETAIL=""
DOWNLOAD_PID=""
DOWNLOAD_TICKER_PID=""

say() { printf '%s\n' "$*"; }
die() { say "aos-oracles: $*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }

release_install_lock() {
  [ "$LOCK_HELD" -eq 1 ] && [ -n "$INSTALL_LOCK" ] || return 0
  owner=""
  if [ -f "$INSTALL_LOCK" ] && [ ! -L "$INSTALL_LOCK" ] \
    && IFS= read -r owner < "$INSTALL_LOCK" \
    && [ "$owner" = "$$" ]
  then
    rm -f "$INSTALL_LOCK"
  fi
  if [ -n "$LOCK_HOLDER_PID" ]; then
    kill -KILL "$LOCK_HOLDER_PID" 2>/dev/null || :
    wait "$LOCK_HOLDER_PID" 2>/dev/null || :
    LOCK_HOLDER_PID=""
  fi
  LOCK_HELD=0
}

mark_transaction_failure() {
  [ "$INSTALL_TRANSACTION_ACTIVE" -eq 1 ] && [ "$LOCK_HELD" -eq 1 ] || return 0
  TRANSACTION_FAILED=1
  if [ "$AOS_HOME_EXISTED" -eq 0 ] && [ -z "$COMMITTED_HOSTS" ]; then
    ROLLBACK_AOS_HOME=1
  fi
}

mark_host_committed() {
  case " $COMMITTED_HOSTS " in
    *" $1 "*) ;;
    *) COMMITTED_HOSTS="$COMMITTED_HOSTS $1" ;;
  esac
}

note_retained_aos_update() {
  nra_token="$1:$2"
  case " $RETAINED_AOS_UPDATES " in
    *" $nra_token "*) return 0 ;;
  esac
  if [ -z "$RETAINED_AOS_UPDATES" ]; then
    RETAINED_AOS_UPDATES=$nra_token
  else
    RETAINED_AOS_UPDATES="$RETAINED_AOS_UPDATES $nra_token"
  fi
}

# Drop one principal:capsule token, or every token for a principal when the
# capsule name is empty. A committed host receipt is no longer a rollback, so
# its capsules must leave the retained-update warning.
forget_retained_aos_updates() {
  fra_principal=$1
  fra_name=${2:-}
  fra_rest=$RETAINED_AOS_UPDATES
  fra_kept=""
  while [ -n "$fra_rest" ]; do
    fra_entry=${fra_rest%% *}
    fra_rest=${fra_rest#"$fra_entry"}
    fra_rest=${fra_rest# }
    fra_drop=0
    if [ -n "$fra_name" ]; then
      [ "$fra_entry" = "$fra_principal:$fra_name" ] && fra_drop=1
    else
      case "$fra_entry" in
        "$fra_principal":*) fra_drop=1 ;;
      esac
    fi
    if [ "$fra_drop" -eq 0 ]; then
      if [ -z "$fra_kept" ]; then
        fra_kept=$fra_entry
      else
        fra_kept="$fra_kept $fra_entry"
      fi
    fi
  done
  RETAINED_AOS_UPDATES=$fra_kept
}

# Note every name in a newline list before a default aos command returns.
# on_signal exits, so a note after the command would miss an interrupt that
# already changed the batch. Once the command returns in this shell, drop any
# name whose installed identity is not the signed release. A nonzero status
# still fails the caller. A zero status keeps only names that match, so a
# later identity check does not report an update that did not happen.
note_listed_default_updates() {
  nld_file=$1
  while IFS= read -r nld_name; do
    [ -n "$nld_name" ] || continue
    note_retained_aos_update default "$nld_name"
  done < "$nld_file"
}

settle_listed_default_updates() {
  sld_file=$1
  sld_status=$2
  sld_release="$AOS_HOME_DIR/releases/$ACTIVE_AOS_VERSION"
  while IFS= read -r sld_name; do
    [ -n "$sld_name" ] || continue
    sld_artifact="$sld_release/capsules/$sld_name.capsule"
    sld_kept=0
    if [ -f "$sld_artifact" ] && [ ! -L "$sld_artifact" ]; then
      sld_hash=$(release_capsule_wasm_blake3 "$sld_artifact" "$sld_name") \
        || sld_hash=""
      if [ -n "$sld_hash" ] && load_capsule_record default "$sld_name"; then
        if [ -n "$CAPSULE_SOURCE" ] && [ "$CAPSULE_HASH" = "$sld_hash" ]; then
          sld_kept=1
        fi
      fi
    fi
    if [ "$sld_kept" -eq 0 ]; then
      forget_retained_aos_updates default "$sld_name"
    fi
  done < "$sld_file"
  if [ "$sld_status" -eq 0 ]; then
    return 0
  fi
  return 1
}

# Plugin registration can commit before the receipt pointers are published.
mark_receipt_committed() {
  mark_host_committed "$1"
  case " $COMMITTED_RECEIPT_HOSTS " in
    *" $1 "*) ;;
    *) COMMITTED_RECEIPT_HOSTS="$COMMITTED_RECEIPT_HOSTS $1" ;;
  esac
  RECEIPT_ROLLBACK_CAPTURED=0
  forget_retained_aos_updates "$(principal_for "$1")"
}

restore_runtime_state() {
  [ "$RUNTIME_RESTORE_STOPPED" -eq 1 ] || return 0
  if query_daemon_status; then
    case "$DAEMON_STATUS_STATE" in
      stopped) RUNTIME_RESTORE_STOPPED=0; return 0 ;;
      running)
        [ "$DAEMON_STATUS_PID" = "$RUNTIME_STARTED_PID" ] \
          || { RUNTIME_RESTORE_STOPPED=0; return 0; }
        aos --principal default stop >/dev/null \
          || die "could not restore the initially stopped runtime"
        RUNTIME_RESTORE_STOPPED=0
        return 0
        ;;
    esac
  fi
  die "could not validate runtime ownership during restoration"
}

cleanup() {
  cleanup_status=$?
  if [ -n "$DOWNLOAD_TICKER_PID" ]; then
    kill "$DOWNLOAD_TICKER_PID" 2>/dev/null || :
    wait "$DOWNLOAD_TICKER_PID" 2>/dev/null || :
  fi
  if [ -n "$DOWNLOAD_PID" ]; then
    kill "$DOWNLOAD_PID" 2>/dev/null || :
    wait "$DOWNLOAD_PID" 2>/dev/null || :
  fi
  # Decide before rollback clears ROLLBACK_AOS_HOME. A signal marks the
  # transaction failed and then enters cleanup at status 0, so the notice
  # cannot depend on the entry status alone. Print only after rollback and
  # unlock: an unguarded write here would abort the trap when stderr is closed.
  report_retained_aos_updates=0
  if [ "$cleanup_status" -ne 0 ] || [ "$TRANSACTION_FAILED" -eq 1 ]; then
    mark_transaction_failure
    # Existing homes keep AOS capsule bytes that already applied. Fresh-home
    # rollback deletes the home, so there is nothing retained to report.
    if [ "$ROLLBACK_AOS_HOME" -eq 0 ] && [ -n "$RETAINED_AOS_UPDATES" ]; then
      report_retained_aos_updates=1
    fi
  fi
  if [ "$RUNTIME_RESTORE_STOPPED" -eq 1 ]; then
    # Metadata preflight may need a live daemon even when the caller started
    # from a stopped runtime. Restore that observable state before removing
    # transaction state, including on a rejected preflight.
    if query_daemon_status; then
      if [ "$DAEMON_STATUS_STATE" = running ] \
        && [ "$DAEMON_STATUS_PID" = "$RUNTIME_STARTED_PID" ]; then
        aos --principal default stop >/dev/null 2>&1 || \
          say "aos-oracles: warning: could not restore the initially stopped runtime"
      elif [ "$DAEMON_STATUS_STATE" = running ]; then
        say "aos-oracles: leaving a concurrently-owned runtime running"
      fi
    else
      say "aos-oracles: warning: could not validate runtime ownership during cleanup"
    fi
    RUNTIME_RESTORE_STOPPED=0
  fi
  if [ "$ROLLBACK_AOS_HOME" -eq 1 ]; then
    # Keep the locked inode and its private ancestors until all deletion ends.
    # The empty skeleton is reusable on retry; nothing is deleted after unlock.
    for rollback_root in "$AOS_HOME_DIR" "$AOS_HOME_DIR/extensions" "$AOS_HOME_DIR/extensions/oracles"; do
      ensure_contained_directory "$rollback_root" "fresh install rollback root"
      find "$rollback_root" -mindepth 1 -maxdepth 1 \
        ! -path "$AOS_HOME_DIR/extensions" ! -path "$AOS_HOME_DIR/extensions/oracles" \
        ! -path "$INSTALL_LOCK" -exec rm -rf {} +
    done
    ROLLBACK_AOS_HOME=0
  elif [ "$TRANSACTION_FAILED" -eq 1 ]; then
    case " $COMMITTED_RECEIPT_HOSTS " in
      *" $ROLLBACK_RECEIPT_HOST "*)
        NEW_RECEIPT=""
        RECEIPT_ROLLBACK_CAPTURED=0
        ;;
      *) [ -z "$NEW_RECEIPT" ] || rm -rf "$NEW_RECEIPT" ;;
    esac
    [ -z "$NEW_PLUGIN_SNAPSHOT" ] || [ -n "$COMMITTED_HOSTS" ] \
      || rm -rf "$NEW_PLUGIN_SNAPSHOT"
    if [ "$RECEIPT_ROLLBACK_CAPTURED" -eq 1 ]; then
      receipt_host_root="$AOS_HOME_DIR/extensions/oracles/$ROLLBACK_RECEIPT_HOST"
      if [ "$PRIOR_CURRENT_EXISTS" -eq 1 ]; then
        if [ -n "$PRIOR_CURRENT_TARGET" ]; then
          atomic_symlink "$PRIOR_CURRENT_TARGET" "$receipt_host_root/current"
        fi
      elif [ -L "$receipt_host_root/current" ]; then
        rm -f "$receipt_host_root/current"
      fi
      restore_receipt_path "$receipt_host_root/Pack.lock" "$PRIOR_PACK_LOCK_KIND" \
        "$PRIOR_PACK_LOCK_TARGET" "$PRIOR_PACK_LOCK_BACKUP" "$PRIOR_PACK_LOCK_MODE"
      restore_receipt_path "$receipt_host_root/Pack.lock.sigstore.json" "$PRIOR_SIGNATURE_KIND" \
        "$PRIOR_SIGNATURE_TARGET" "$PRIOR_SIGNATURE_BACKUP" "$PRIOR_SIGNATURE_MODE"
    fi
    fi
  [ -z "$PLUGIN_STAGE" ] || rm -rf "$PLUGIN_STAGE"
  [ -z "$RECEIPT_STAGE" ] || rm -rf "$RECEIPT_STAGE"
  [ -z "$WORK" ] || rm -rf "$WORK"
  release_install_lock
  if [ "$report_retained_aos_updates" -eq 1 ]; then
    printf '%s\n' \
      "aos-oracles: retained AOS capsule updates: $RETAINED_AOS_UPDATES" >&2 || :
    printf '%s\n' \
      "aos-oracles: Oracle receipt and plugin rollback does not undo those AOS capsule updates." >&2 || :
  fi
  TRANSACTION_FAILED=0
}

on_signal() {
  code=$1
  trap - EXIT HUP INT TERM
  mark_transaction_failure
  cleanup
  exit "$code"
}

trap cleanup EXIT
trap 'on_signal 129' HUP
trap 'on_signal 130' INT
trap 'on_signal 143' TERM

# Reject the trust bypass before argument-specific parsing can consume it as a
# value for --aos-channel, --aos-version, --oracle-version, or --aos-installer.
for sentinel_argument in "$@"; do
  [ "$sentinel_argument" != "--approve-untrusted" ] || die "--approve-untrusted is rejected: AOS dependencies require the signed OperatorDistribution"
done

usage() {
  cat <<'EOF'
Usage: install.sh [options]

  --check          verify release metadata without installing or starting AOS
  --json           emit structured metadata (requires --check)

  --host HOST       install claude, codex, or grok (repeatable)
  --all             install every supported host
  --yes, -y         non-interactive host-pack provisioning
  --oracle-version V exact signed oracle pack version (default: latest stable; latest RC with --oracle-channel dev)
  --oracle-channel C select stable or dev Oracle releases independently of AOS installation
  --allow-oracle-downgrade
                     deliberately activate an older Oracle pack in this home
  --aos-channel C   install/follow the AOS stable, dev, or nightly channel
  --aos-version V   install an exact AOS calendar-semver release
  --local-assets D  use locally built capsules and pack manifests for testing
  --aos-installer S use an alternate AOS installer URL or local path for testing
  --plugins-only    install selected host marketplace plugins; provision on host start
  --result-file F   write successful provisioned host/principal pairs as JSON (new file)
  --protected-assets D
                     export verified protected-hook helpers to a new directory
  --no-install-aos  fail instead of invoking the canonical AOS installer
  --skip-host-plugin
                     provision capsules/receipt without reinstalling the active host plugin
  --approve-untrusted
                     rejected: AOS dependencies require the signed OperatorDistribution
  -h, --help
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --host)
      shift
      case "${1:-}" in
        claude|codex|grok)
          case " $REQUESTED_HOSTS " in
            *" $1 "*) ;;
            *) REQUESTED_HOSTS="$REQUESTED_HOSTS $1" ;;
          esac
          ;;
        *) die "unknown host '${1:-}'" ;;
      esac
      ;;
    --all) ALL_HOSTS=1 ;;
    --allow-oracle-downgrade) ALLOW_ORACLE_DOWNGRADE=1 ;;
    --yes|-y) ASSUME_YES=1 ;;
    --oracle-version)
      shift
      ORACLES_VERSION="${1:-}"
      [ -n "$ORACLES_VERSION" ] || die "--oracle-version requires a version"
      ;;
    --oracle-channel)
      shift
      ORACLE_CHANNEL=${1:-}
      case "$ORACLE_CHANNEL" in
        stable|dev) ;;
        *) die "--oracle-channel requires stable or dev" ;;
      esac
      ;;
    --aos-channel)
      shift
      AOS_CHANNEL="${1:-}"
      ;;
    --aos-version)
      shift
      AOS_VERSION="${1:-}"
      ;;
    --local-assets)
      shift
      LOCAL_ASSETS="${1:-}"
      ;;
    --aos-installer)
      shift
      AOS_INSTALL_URL="${1:-}"
      [ -n "$AOS_INSTALL_URL" ] || die "--aos-installer requires a URL or local path"
      ;;
    --plugins-only) PLUGINS_ONLY=1 ;;
    --check) CHECK_ONLY=1 ;;
    --json) JSON_OUTPUT=1 ;;
    --result-file)
      shift
      RESULT_FILE=${1:-}
      [ -n "$RESULT_FILE" ] || die "--result-file requires a path"
      ;;
    --protected-assets)
      shift
      PROTECTED_ASSETS=${1:-}
      [ -n "$PROTECTED_ASSETS" ] || die "--protected-assets requires a directory"
      ;;
    --no-install-aos) NO_INSTALL_AOS=1 ;;
    --skip-host-plugin) SKIP_HOST_PLUGIN=1 ;;
    --approve-untrusted)
      die "--approve-untrusted is rejected: AOS dependencies require the signed OperatorDistribution"
      ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown argument '$1'" ;;
  esac
  shift
done

if [ "$JSON_OUTPUT" -eq 1 ]; then
  [ "$CHECK_ONLY" -eq 1 ] || die "--json requires --check"
  exec 3>&1 1>&2
fi
if [ "$CHECK_ONLY" -eq 1 ] && [ -n "$LOCAL_ASSETS" ]; then
  die "update discovery requires signed release metadata, not local assets"
fi
if [ "$CHECK_ONLY" -eq 1 ] && { [ -n "$RESULT_FILE" ] || [ -n "$PROTECTED_ASSETS" ]; }; then
  die "--check cannot provision results or export protected deployment assets"
fi
case "$AOS_HOME_DIR" in /*) ;; *) die "AOS_HOME must be an absolute path" ;; esac
if [ -n "${AOS_BIN_DIR:-}" ]; then
  case "$AOS_BIN_DIR" in /*) ;; *) die "AOS_BIN_DIR must be an absolute path" ;; esac
fi
if [ -n "$RESULT_FILE" ]; then
  case "$RESULT_FILE" in /*) ;; *) die "--result-file requires an absolute path" ;; esac
  [ "$PLUGINS_ONLY" -eq 0 ] || die "--result-file requires full principal provisioning"
  [ ! -e "$RESULT_FILE" ] && [ ! -L "$RESULT_FILE" ] \
    || die "--result-file must name a new file"
fi
if [ -n "$PROTECTED_ASSETS" ]; then
  case "$PROTECTED_ASSETS" in /*) ;; *) die "--protected-assets requires an absolute path" ;; esac
  [ ! -e "$PROTECTED_ASSETS" ] && [ ! -L "$PROTECTED_ASSETS" ] \
    || die "--protected-assets must name a new directory"
  [ -z "$LOCAL_ASSETS" ] || die "protected deployment assets require a signed release"
fi

printf '%s\n' "$ORACLES_REPO" | grep -Eq '^[A-Za-z0-9][A-Za-z0-9_.-]*/[A-Za-z0-9][A-Za-z0-9_.-]*$' \
  || die "invalid Oracle repository '$ORACLES_REPO'"
if [ -z "$LOCAL_ASSETS" ]; then
  have curl || die "curl is required to download Oracle releases"
fi
if [ -z "$ORACLE_CHANNEL" ]; then
  if [ "$AOS_CHANNEL" = dev ]; then ORACLE_CHANNEL=dev; else ORACLE_CHANNEL=stable; fi
fi
if [ "$ORACLES_VERSION" = latest ] && [ "$ORACLE_CHANNEL" = dev ]; then
  [ -z "$LOCAL_ASSETS" ] || die "local assets require an explicit --oracle-version"
  # Discovery is untrusted; every selected artifact is verified against its
  # exact tag identity below. The Atom feed avoids the public API rate limit.
  have python3 || die "python3 is required to select the dev Oracle candidate"
  candidate_feed=$(curl --proto '=https' --tlsv1.2 -fsSL --max-time 30 \
    "https://github.com/$ORACLES_REPO/releases.atom") \
    || die "could not discover dev Oracle candidates"
  ORACLES_VERSION=$(printf '%s' "$candidate_feed" | python3 -c '
import re, sys, xml.etree.ElementTree as ET
root = ET.fromstring(sys.stdin.read())
prefix = "https://github.com/" + sys.argv[1] + "/releases/tag/v"
for entry in root.findall("{http://www.w3.org/2005/Atom}entry"):
    for link in entry.findall("{http://www.w3.org/2005/Atom}link"):
        url = link.get("href", "")
        if url.startswith(prefix):
            version = url[len(prefix):]
            if re.fullmatch(r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)-rc\.[1-9][0-9]*", version):
                print(version)
                sys.exit(0)
raise SystemExit("no published numbered Oracle RC in the release feed")
' "$ORACLES_REPO") || die "could not select a published dev Oracle candidate"
elif [ "$ORACLES_VERSION" = latest ]; then
  [ -z "$LOCAL_ASSETS" ] || die "local assets require an explicit --oracle-version"
  # Resolve once without the rate-limited GitHub API, then verify all artifacts
  # against that exact release tag's Sigstore identity below.
  release_url=$(curl --proto '=https' --proto-redir '=https' --tlsv1.2 \
    -fsSL --max-time 30 -o /dev/null -w '%{url_effective}' \
    "https://github.com/$ORACLES_REPO/releases/latest") \
    || die "could not resolve the latest published Oracle release"
  prefix="https://github.com/$ORACLES_REPO/releases/tag/v"
  case "$release_url" in
    "$prefix"*) ORACLES_VERSION=${release_url#"$prefix"} ;;
    *) die "latest Oracle release redirected outside the expected repository" ;;
  esac
fi
printf '%s\n' "$ORACLES_VERSION" | grep -Eq '^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-rc\.[1-9][0-9]*)?$' \
  || die "invalid oracle version '$ORACLES_VERSION'"
[ -z "$AOS_CHANNEL" ] || [ -z "$AOS_VERSION" ] \
  || die "--aos-channel and --aos-version are mutually exclusive"
case "$AOS_CHANNEL" in
  ""|stable|dev|nightly) ;;
  *) die "invalid AOS channel '$AOS_CHANNEL'" ;;
esac
if [ -n "$AOS_VERSION" ]; then
  printf '%s\n' "$AOS_VERSION" \
    | grep -Eq '^(202[6-9]|20[3-9][0-9])\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-rc\.[1-9][0-9]*)?$' \
    || die "invalid AOS version '$AOS_VERSION'"
fi
if [ -n "$LOCAL_ASSETS" ]; then
  [ -d "$LOCAL_ASSETS" ] || die "local asset directory not found: $LOCAL_ASSETS"
  LOCAL_ASSETS=$(cd -- "$LOCAL_ASSETS" && pwd -P)
fi

require_commands() {
  missing=""
  for command in \
    awk basename cat chmod cp diff find grep ln mkdir mktemp mv pwd python3 rm sed sort tar tr uniq uname
  do
    have "$command" || missing="$missing $command"
  done
  [ -z "$missing" ] || die "missing required commands:$missing"
  have flock || have lockf \
    || die "missing required command: flock or lockf"
}

require_commands

platform() {
  os=$(uname -s)
  arch=$(uname -m)
  case "$os/$arch" in
    Darwin/arm64|Darwin/aarch64) printf 'darwin-arm64\n' ;;
    Darwin/x86_64) printf 'darwin-amd64\n' ;;
    Linux/aarch64|Linux/arm64) printf 'linux-arm64\n' ;;
    Linux/x86_64|Linux/amd64) printf 'linux-amd64\n' ;;
    *) return 1 ;;
  esac
}

sha256_file() {
  if have sha256sum; then sha256sum "$1" | awk '{print $1}'
  elif have shasum; then shasum -a 256 "$1" | awk '{print $1}'
  else return 1
  fi
}

ensure_b3sum() {
  if have b3sum; then
    B3SUM=$(command -v b3sum)
    return
  fi
  if [ -n "$LOCAL_ASSETS" ]; then
    die "b3sum is required to verify unsigned local oracle assets"
  fi
  # Every downloaded release asset is independently verified by Sigstore
  # against the pinned release-workflow identity. BLAKE3 is an additional
  # byte-for-byte check when b3sum is available, not an installation
  # prerequisite for an otherwise authenticated release.
  B3SUM=""
}

blake3_file() {
  if [ -n "$B3SUM" ]; then
    bf_digest=$("$B3SUM" "$1") || return 1
    bf_digest=$(printf '%s\n' "$bf_digest" | awk '{print $1}')
  else
    # AOS owns the authenticated bundled implementation. No daemon or global
    # package installation is needed; older AOS without it fails explicitly.
    bf_digest=$(aos checksum "$1") \
      || die "installed AOS cannot compute capsule identities; update AOS or provide b3sum"
  fi
  [ "${#bf_digest}" -eq 64 ] \
    || die "BLAKE3 verifier returned an invalid digest"
  case "$bf_digest" in
    *[!0-9a-f]*) die "BLAKE3 verifier returned an invalid digest" ;;
  esac
  printf '%s\n' "$bf_digest"
}

release_capsule_wasm_blake3() {
  rcw_archive=$1
  rcw_name=$2
  rcw_member=$(printf '%s\n' "$rcw_name" | tr '-' '_')
  rcw_output="$WORK/release-$rcw_name.wasm"
  tar -xOf "$rcw_archive" "$rcw_member.wasm" >"$rcw_output" \
    || die "AOS capsule '$rcw_name' has no readable WASM member"
  blake3_file "$rcw_output"
}

acquire_install_lock() {
  lock_root="$AOS_HOME_DIR/extensions/oracles"
  INSTALL_LOCK="$lock_root/.install.lock"
  for lock_parent in "$AOS_HOME_DIR" "$AOS_HOME_DIR/extensions" "$lock_root"; do
    [ ! -L "$lock_parent" ] || die "refusing symlinked install lock path: $lock_parent"
  done
  mkdir -p "$lock_root"
  chmod 700 "$AOS_HOME_DIR" "$AOS_HOME_DIR/extensions" "$lock_root"
  [ ! -L "$INSTALL_LOCK" ] || die "refusing symlinked oracle install lock"
  [ ! -e "$INSTALL_LOCK" ] || [ -f "$INSTALL_LOCK" ] \
    || die "oracle install lock is not a regular file"

  # The flock must not live in this shell. `aos start` daemonizes out of the
  # process group, and SIGKILL cannot run the EXIT trap, so an inherited
  # descriptor keeps the lock until `aos stop`. The holder opens its own
  # close-on-exec descriptor, leaves this process group so a group signal
  # cannot drop the flock during rollback, and exits when this process dies.
  if have flock; then
    lock_command=flock
  else
    lock_command=lockf
  fi
  lock_ready=$(mktemp "${TMPDIR:-/tmp}/oracle-install-lock.XXXXXX") \
    || die "could not stage oracle install lock"
  python3 - "$INSTALL_LOCK" "$$" "$lock_command" "$lock_ready" <<'PY' &
import errno, fcntl, os, select, signal, sys, time
path, parent_text, backend, ready_path = sys.argv[1:5]
parent = int(parent_text)

# Group signals (hangup, interrupt, timeout, killpg) must not drop the flock
# while the installer trap is still rolling files back. Leave the installer's
# process group and ignore those signals. The installer stops this holder
# with SIGKILL, which cannot be caught.
try:
    os.setpgrp()
except OSError:
    raise SystemExit(2)
signal.signal(signal.SIGHUP, signal.SIG_IGN)
signal.signal(signal.SIGINT, signal.SIG_IGN)
signal.signal(signal.SIGTERM, signal.SIG_IGN)

def publish():
    temporary = ready_path + ".part"
    descriptor = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_CLOEXEC, 0o600)
    os.write(descriptor, b"ready\n")
    os.close(descriptor)
    os.rename(temporary, ready_path)

def parent_gone():
    try:
        os.kill(parent, 0)
    except OSError:
        return True
    # kill(pid, 0) succeeds for a zombie. On Linux that state is visible in
    # /proc; a missing /proc must not be treated as the parent exiting.
    if not sys.platform.startswith("linux") or not os.path.isdir("/proc"):
        return False
    try:
        with open(f"/proc/{parent}/stat", "rb") as handle:
            stat = handle.read()
    except OSError as error:
        return error.errno == errno.ENOENT
    end = stat.rfind(b")")
    if end < 0 or end + 2 >= len(stat):
        return False
    return stat[end + 2:end + 3] in (b"Z", b"X")

flags = os.O_RDWR | os.O_CREAT | os.O_CLOEXEC
if hasattr(os, "O_NOFOLLOW"):
    flags |= os.O_NOFOLLOW
try:
    lock_fd = os.open(path, flags, 0o600)
except OSError:
    raise SystemExit(2)
os.set_inheritable(lock_fd, False)
try:
    if backend == "flock":
        fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    elif backend == "lockf":
        fcntl.lockf(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    else:
        raise SystemExit(2)
except OSError as error:
    os.close(lock_fd)
    busy = isinstance(error, BlockingIOError) or error.errno in (
        errno.EAGAIN, errno.EWOULDBLOCK, errno.EACCES)
    raise SystemExit(1 if busy else 2)
try:
    os.ftruncate(lock_fd, 0)
    payload = (parent_text + "\n").encode()
    if os.write(lock_fd, payload) != len(payload):
        raise SystemExit(2)
except OSError:
    os.close(lock_fd)
    raise SystemExit(2)

def watch():
    if parent_gone():
        raise SystemExit(0)
    if sys.platform == "darwin":
        queue = select.kqueue()
        event = select.kevent(parent, filter=select.KQ_FILTER_PROC,
            flags=select.KQ_EV_ADD | select.KQ_EV_ONESHOT, fflags=select.KQ_NOTE_EXIT)
        try:
            queue.control([event], 0)
        except OSError:
            raise SystemExit(0)
        publish()
        queue.control(None, 1)
        return
    if sys.platform.startswith("linux"):
        import ctypes
        libc = ctypes.CDLL(None, use_errno=True)
        pidfd = libc.syscall(434, parent, 0)
        if pidfd >= 0:
            os.set_inheritable(pidfd, False)
            publish()
            poller = select.poll()
            poller.register(pidfd, select.POLLIN)
            # A readable pidfd means the parent has exited, even while it
            # remains an unreaped zombie. Do not also require kill(pid, 0)
            # to fail; that call still succeeds until the parent is reaped.
            while True:
                try:
                    if poller.poll():
                        return
                except InterruptedError:
                    continue
        if ctypes.get_errno() == errno.ESRCH:
            raise SystemExit(0)
    publish()
    while not parent_gone():
        time.sleep(0.05)

try:
    watch()
except SystemExit:
    raise
except Exception as error:
    sys.stderr.write(f"aos-oracles: install lock holder failed: {error}\n")
    raise SystemExit(2)
PY
  LOCK_HOLDER_PID=$!
  lock_ready_seen=0
  lock_ready_wait=0
  while [ "$lock_ready_wait" -lt 500 ]; do
    if [ -s "$lock_ready" ]; then
      lock_ready_seen=1
      break
    fi
    if ! kill -0 "$LOCK_HOLDER_PID" 2>/dev/null; then
      break
    fi
    lock_ready_wait=$((lock_ready_wait + 1))
    sleep 0.01
  done
  rm -f "$lock_ready" "$lock_ready.part"
  if [ "$lock_ready_seen" -ne 1 ]; then
    owner=""
    holder_status=0
    if kill -0 "$LOCK_HOLDER_PID" 2>/dev/null; then
      kill -KILL "$LOCK_HOLDER_PID" 2>/dev/null || :
    fi
    wait "$LOCK_HOLDER_PID" 2>/dev/null || holder_status=$?
    LOCK_HOLDER_PID=""
    if [ "$holder_status" -eq 1 ]; then
      IFS= read -r owner < "$INSTALL_LOCK" || owner=""
      case "$owner" in
        ''|*[!0-9]*) die "another oracle installation is active for $AOS_HOME_DIR" ;;
        *) die "another oracle installation is active for $AOS_HOME_DIR (pid $owner)" ;;
      esac
    fi
    die "could not acquire oracle install lock"
  fi
  LOCK_HELD=1
  if ! chmod 600 "$INSTALL_LOCK"; then
    release_install_lock
    die "could not secure oracle install lock owner"
  fi
}

ensure_contained_directory() {
  ensure_root=$1
  ensure_label=$2
  case "$ensure_root" in
    /*) ;;
    *) die "$ensure_label must be an absolute path" ;;
  esac
  case "$ensure_root" in
    /|*[/]|*//*|*/./*|*/../*|*/.|*/..) die "$ensure_label is not a canonical directory path" ;;
  esac

  checked="/"
  remainder="${ensure_root#/}"
  while [ -n "$remainder" ]; do
    segment=${remainder%%/*}
    case "$remainder" in
      */*) remainder=${remainder#*/} ;;
      *) remainder="" ;;
    esac
    case "$segment" in
      ""|.|..) die "$ensure_label is not a canonical directory path" ;;
    esac
    checked="$checked$segment"
    if mkdir "$checked" 2>/dev/null; then
      :
    elif [ -d "$checked" ] && [ ! -L "$checked" ]; then
      :
    else
      die "$ensure_label contains a symlink or non-directory: $checked"
    fi
    [ -d "$checked" ] && [ ! -L "$checked" ] \
      || die "$ensure_label contains a symlink or non-directory: $checked"
    [ -n "$remainder" ] && checked="$checked/"
  done
  return 0
}

reject_destination_link() {
  reject_path=$1
  reject_label=$2
  ensure_contained_directory "${reject_path%/*}" "$reject_label parent"
  [ ! -L "$reject_path" ] || die "$reject_label is a symlink: $reject_path"
  if [ -e "$reject_path" ]; then
    [ -d "$reject_path" ] || die "$reject_label is not a directory: $reject_path"
  fi
}

ensure_install_destinations() {
  ensure_hosts=$1
  ensure_contained_directory "$AOS_HOME_DIR" "AOS home"
  ensure_contained_directory "$AOS_HOME_DIR/extensions" "AOS extensions root"
  ensure_contained_directory "$AOS_HOME_DIR/extensions/oracles" "oracle extension root"

  plugins_root="$AOS_HOME_DIR/extensions/oracles/plugins"
  plugin_destination="$plugins_root/$ORACLES_VERSION"
  plugin_stage="$plugins_root/.$ORACLES_VERSION.tmp.$$"
  ensure_contained_directory "$plugins_root" "plugin snapshot root"
  reject_destination_link "$plugin_destination" "plugin snapshot destination"
  [ ! -e "$plugin_stage" ] || die "stale plugin transaction state exists: $plugin_stage"

  for ensure_host in $ensure_hosts; do
    receipt_root="$AOS_HOME_DIR/extensions/oracles/$ensure_host"
    receipt_releases="$receipt_root/releases"
    receipt_destination="$receipt_releases/$ORACLES_VERSION"
    receipt_stage="$receipt_root/.receipt-$ORACLES_VERSION.$$"
    ensure_contained_directory "$receipt_root" "$ensure_host receipt root"
    ensure_contained_directory "$receipt_releases" "$ensure_host receipt release root"
    reject_destination_link "$receipt_destination" "$ensure_host receipt destination"
    [ ! -e "$receipt_stage" ] || die "stale receipt transaction state exists: $receipt_stage"
  done
}

atomic_symlink() {
  target=$1
  destination=$2
  allow_regular=${3:-0}
  parent=${destination%/*}
  name=${destination##*/}
  temporary="$parent/.$name.$$"
  ensure_contained_directory "$parent" "symlink destination parent"
  if [ -d "$destination" ] && [ ! -L "$destination" ]; then
    die "$destination is a directory"
  fi
  if [ -e "$destination" ] && [ ! -L "$destination" ] && [ "$allow_regular" -ne 1 ]; then
    die "$destination is not a symlink"
  fi
  rm -f "$temporary"
  ln -s "$target" "$temporary"
  case "$(uname -s)" in
    Darwin) mv -f -h "$temporary" "$destination" ;;
    Linux) mv -fT "$temporary" "$destination" ;;
    *) rm -f "$temporary"; die "unsupported platform for atomic symlink replacement" ;;
  esac
}

verify_receipt_commit_paths() {
  verify_host=$1
  verify_root="$AOS_HOME_DIR/extensions/oracles/$verify_host"
  verify_releases="$verify_root/releases"
  verify_destination="$verify_releases/$ORACLES_VERSION"
  ensure_contained_directory "$AOS_HOME_DIR" "AOS home"
  ensure_contained_directory "$AOS_HOME_DIR/extensions" "AOS extensions root"
  ensure_contained_directory "$AOS_HOME_DIR/extensions/oracles" "oracle extension root"
  ensure_contained_directory "$verify_root" "$verify_host receipt root"
  ensure_contained_directory "$verify_releases" "$verify_host receipt release root"
  reject_destination_link "$verify_destination" "$verify_host receipt destination"
  [ ! -e "$verify_root/current" ] || [ -L "$verify_root/current" ] \
    || die "$verify_host current receipt is not a symlink"
}

calendar_version_at_least() {
  actual=$1
  floor=$2
  awk -v actual="$actual" -v floor="$floor" 'BEGIN {
    prerelease = (actual ~ /-rc\./)
    sub(/-rc\.[0-9]+$/, "", actual)
    split(actual, a, ".")
    split(floor, f, ".")
    ok = (a[1] > f[1]) ||
         (a[1] == f[1] && a[2] > f[2]) ||
         (a[1] == f[1] && a[2] == f[2] && a[3] > f[3]) ||
         (a[1] == f[1] && a[2] == f[2] && a[3] == f[3] && !prerelease)
    exit !ok
  }'
}

# An old plugin startup must not undo an already committed newer host pack.
# Keep deliberate historical installation available through an explicit option.
validate_oracle_activation() {
  [ "$ALLOW_ORACLE_DOWNGRADE" -eq 0 ] || return 0
  python3 - "$AOS_HOME_DIR" "$ORACLES_VERSION" "$@" <<'PYCODE'
import os, pathlib, re, sys

home = pathlib.Path(sys.argv[1])
version_pattern = r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(?:-rc\.([1-9][0-9]*))?"
def version_key(version):
    match = re.fullmatch(version_pattern, version)
    if match is None:
        raise ValueError("invalid committed Oracle version")
    major, minor, patch, rc = match.groups()
    return (int(major), int(minor), int(patch), rc is None, int(rc or 0))

requested = sys.argv[2]
try:
    requested_key = version_key(requested)
    for host in sys.argv[3].split():
        root = home / "extensions/oracles" / host
        current = root / "current"
        installed = None
        if current.is_symlink():
            target = os.readlink(current)
            if not target.startswith("releases/") or "/" in target[len("releases/"):]:
                raise ValueError("invalid committed Oracle receipt pointer")
            # Preserve the committed floor even if receipt repair is needed.
            installed = target[len("releases/"):]
        else:
            pack = root / "Pack.lock"
            if pack.is_file():
                section = re.search(r"(?ms)^\[pack\]\s*$(.*?)(?=^\[|\Z)", pack.read_text())
                versions = re.findall(r'^version\s*=\s*"([^"\n]+)"\s*$', section[1], re.M) if section else []
                if len(versions) != 1:
                    raise ValueError("cannot establish the installed Oracle version")
                installed = versions[0]
        if installed is not None and requested_key < version_key(installed):
            raise ValueError(f"stale {host} Oracle {requested} cannot replace committed {installed}; restart the host session, or use --allow-oracle-downgrade for a deliberate historical install")
except (OSError, ValueError) as error:
    print(f"aos-oracles: {error}", file=sys.stderr)
    sys.exit(1)
PYCODE
}

runtime_toml_value() {
  rt_file=$1
  rt_key=$2
  awk -F ' = ' -v key="$rt_key" '
    /^\[runtime\]$/ { inside = 1; next }
    /^\[/ { inside = 0 }
    inside && $1 == key {
      value = $2
      gsub(/"/, "", value)
      print value
    }
  ' "$rt_file"
}

validate_runtime_compatibility_document() {
  rt_path=$1
  [ -f "$rt_path" ] && [ ! -L "$rt_path" ] \
    || die "runtime compatibility document is missing"
  rt_repository=$(runtime_toml_value "$rt_path" repository)
  rt_version=$(runtime_toml_value "$rt_path" version)
  rt_tag=$(runtime_toml_value "$rt_path" tag)
  rt_requirement=$(runtime_toml_value "$rt_path" version-requirement)
  rt_identity=$(runtime_toml_value "$rt_path" release-workflow-identity)
  rt_ready=$(runtime_toml_value "$rt_path" release-ready)
  printf '%s\n' "$rt_version" \
    | grep -Eq '^20[0-9][0-9]\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$' \
    || die "signed runtime compatibility document has an invalid Astrid floor"
  [ "$rt_repository" = "astrid-runtime/astrid" ] \
    || die "signed runtime compatibility document has an invalid runtime repository"
  [ "$rt_tag" = "v$rt_version" ] \
    || die "signed runtime compatibility document tag does not match its Astrid floor"
  [ "$rt_identity" = "https://github.com/astrid-runtime/astrid/.github/workflows/release.yml@refs/tags/v$rt_version" ] \
    || die "signed runtime compatibility document identity does not match its Astrid floor"
  [ "$rt_ready" = "true" ] \
    || die "signed runtime compatibility document is not release-ready"
  # Authenticated documents may be a published minimum or a historical exact
  # pin. The requirement floor must equal this document's version; new Oracle
  # publishes remain gated to >= by the release workflow.
  [ "$rt_requirement" = ">=$rt_version" ] \
    || [ "$rt_requirement" = "=$rt_version" ] \
    || die "signed runtime compatibility document requirement does not match its Astrid floor"
}

ensure_aos() {
  aos_bin=${AOS_BIN_DIR:-$AOS_HOME_DIR/bin}
  if [ "$NO_INSTALL_AOS" -eq 1 ] && [ -x "$aos_bin/aos" ] \
    && [ -z "$AOS_CHANNEL" ] && [ -z "$AOS_VERSION" ]; then
    PATH="$aos_bin:$PATH"
    export PATH
    return 0
  fi
  if [ "$NO_INSTALL_AOS" -eq 1 ] && have aos \
    && [ -z "$AOS_CHANNEL" ] && [ -z "$AOS_VERSION" ]
  then
    return 0
  fi
  [ "$NO_INSTALL_AOS" -eq 0 ] || die "Unicity AOS is required; run $AOS_INSTALL_URL"
  have curl || die "curl is required to install Unicity AOS"
  WORK=${WORK:-$(mktemp -d 2>/dev/null || mktemp -d -t aos-oracles)}
  installer="$WORK/aos-install.sh"
  if [ -f "$AOS_INSTALL_URL" ] && [ ! -L "$AOS_INSTALL_URL" ]; then
    cp "$AOS_INSTALL_URL" "$installer"
  else
    case "$AOS_INSTALL_URL" in
      /*)
        die "local AOS installer is not a regular file: $AOS_INSTALL_URL"
        ;;
      file://*)
        local_installer=${AOS_INSTALL_URL#file://}
        [ -f "$local_installer" ] && [ ! -L "$local_installer" ] \
          || die "local AOS installer is not a regular file: $local_installer"
        cp "$local_installer" "$installer"
        ;;
      *)
        curl -fsSL --max-time 60 "$AOS_INSTALL_URL" -o "$installer" \
          || die "could not download the canonical AOS installer"
        ;;
    esac
  fi
  chmod 700 "$installer"
  set -- "$installer"
  [ "$ASSUME_YES" -eq 0 ] || set -- "$@" --yes
  [ -z "$AOS_CHANNEL" ] || set -- "$@" --channel "$AOS_CHANNEL"
  [ -z "$AOS_VERSION" ] || set -- "$@" --version "$AOS_VERSION"
  sh "$@"
  if [ -x "$aos_bin/aos" ]; then
    PATH="$aos_bin:$PATH"
    export PATH
  fi
  [ -x "$aos_bin/aos" ] \
    || die "AOS installer did not provision $aos_bin/aos"
  PATH="$aos_bin:$PATH"
  export PATH
  if [ -n "$AOS_VERSION" ]; then
    installed=$(aos --version | awk 'NR == 1 { print $NF }')
    [ "$installed" = "$AOS_VERSION" ] \
      || die "requested Unicity AOS $AOS_VERSION but installer selected $installed"
  fi
}

detect_hosts() {
  if [ "$ALL_HOSTS" -eq 1 ]; then printf 'claude codex grok\n'; return; fi
  if [ -n "$REQUESTED_HOSTS" ]; then printf '%s\n' "$REQUESTED_HOSTS"; return; fi
  found=""
  have claude && found="$found claude"
  have codex && found="$found codex"
  have grok && found="$found grok"
  printf '%s\n' "$found"
}

select_hosts() {
  found=$(detect_hosts)
  [ -n "$(printf '%s' "$found" | tr -d ' ')" ] \
    || die "no supported host detected; pass --host claude, --host codex, or --host grok"
  if [ "$ALL_HOSTS" -eq 1 ] || [ -n "$REQUESTED_HOSTS" ] || [ "$ASSUME_YES" -eq 1 ]; then
    printf '%s\n' "$found"
    return 0
  fi
  [ -r /dev/tty ] \
    || die "host selection requires an interactive terminal; pass --yes, --all, or --host HOST"
  selected=""
  for host in $found; do
    printf 'Install the Unicity AOS plugin for %s? [Y/n] ' "$host" >/dev/tty
    answer=""
    IFS= read -r answer </dev/tty || true
    case "$answer" in
      ""|y|Y|yes|YES|Yes) selected="$selected $host" ;;
    esac
  done
  [ -n "$(printf '%s' "$selected" | tr -d ' ')" ] \
    || die "no host plugins selected"
  printf '%s\n' "$selected"
}

parse_daemon_status() {
  # The status producer emits this exact object shape. Require every field so
  # nested, duplicate, unknown, or trailing data cannot masquerade as liveness.
  compact=$(tr -d '[:space:]' < "$1") || return 2
  [ -n "$compact" ] || return 2
  printf '%s\n' "$compact" \
    | grep -Eq '^\{"state":"(running|stopped)","pid":[0-9]+,"uptime_secs":[0-9]+,"runtime_version":"[^"\\]*","ephemeral":(true|false),"connected_clients":[0-9]+,"loaded_capsules":\[[^][]*\]\}$' \
    || return 2
  state=$(printf '%s' "$compact" | sed -n 's/^{"state":"\([^"]*\)".*/\1/p')
  pid=$(printf '%s' "$compact" | sed -n 's/.*"pid":\([0-9][0-9]*\),.*/\1/p')
  [ -n "$state" ] && [ -n "$pid" ] || return 2
  printf '%s %s\n' "$state" "$pid"
}

query_daemon_status() {
  status_output="$WORK/daemon-status.json"
  status_error="$WORK/daemon-status.err"
  status_code=0
  aos status --json >"$status_output" 2>"$status_error" || status_code=$?
  if [ "$status_code" -ne 0 ]; then
    # AOS reports a running daemon from a different project/layout as an
    # explicit diagnostic instead of JSON status. Preserve that distinction so
    # the caller can restart it through the canonical product workspace. Every
    # other status failure is an unreadable runtime, not proof that it is
    # stopped, and must remain fail-closed.
    if grep -Fq 'running daemon belongs to another project or workspace layout' \
      "$status_error" "$status_output"
    then
      return 2
    fi
    DAEMON_STATUS_ERROR_DETAIL=$(tail -n 1 "$status_error" 2>/dev/null || true)
    return 3
  fi
  daemon_record=$(parse_daemon_status "$status_output") || return 4
  DAEMON_STATUS_STATE=${daemon_record%% *}
  DAEMON_STATUS_PID=${daemon_record#* }
}

daemon_is_live() {
  query_daemon_status || {
    status_code=$?
    [ "$status_code" -eq 2 ] && return 2
    [ "$status_code" -eq 3 ] \
      && die "could not query Unicity CE status${DAEMON_STATUS_ERROR_DETAIL:+: $DAEMON_STATUS_ERROR_DETAIL}"
    die "could not parse Unicity CE status as the expected running|stopped object"
  }
  daemon_state=$DAEMON_STATUS_STATE
  case "$daemon_state" in
    running) return 0 ;;
    stopped) return 1 ;;
    *) die "could not parse Unicity CE status as a single running|stopped state" ;;
  esac
}

start_runtime_for_preflight() {
  say "Starting Unicity CE in its product runtime workspace..."
  aos --principal default start >/dev/null \
    || die "could not start the runtime in its product workspace"
  if daemon_is_live; then
    RUNTIME_STARTED_PID=$DAEMON_STATUS_PID
    return 0
  else
    status_code=$?
  fi
  [ "$status_code" -eq 1 ] \
    || die "could not verify the active product runtime workspace"
  die "Unicity CE did not become reachable after starting the runtime"
}

enter_product_workspace() {
  workspace="$AOS_HOME_DIR/runtime"
  [ ! -L "$workspace" ] || die "refusing symlinked product runtime: $workspace"
  mkdir -p "$workspace" || die "could not create the AOS product runtime workspace"
  chmod 700 "$workspace" || die "could not secure the AOS product runtime workspace"
  CDPATH= cd -P -- "$workspace" \
    || die "could not enter the AOS product runtime workspace"
}

repair_runtime_workspace_selection() {
  if daemon_is_live; then
    :
  else
    status_code=$?
    case "$status_code" in
      1)
        RUNTIME_RESTORE_STOPPED=1
        start_runtime_for_preflight
        ;;
      2)
        # `aos status` can report the workspace mismatch before it can emit a
        # status document. That diagnostic is authoritative: stop the stale
        # daemon now, while still refusing to mutate for unrelated errors.
        say "Restarting Unicity CE in its product runtime workspace..."
        aos --principal default stop >/dev/null \
          || die "could not stop the runtime using a stale workspace selection"
        start_runtime_for_preflight
        ;;
      *) die "could not verify the active product runtime workspace" ;;
    esac
  fi
  probe_error="$WORK/runtime-workspace-probe.err"
  if aos --principal default ps --format json >/dev/null 2>"$probe_error"; then
    rm -f "$probe_error"
    return 0
  fi
  if ! grep -Fq 'running daemon belongs to another project or workspace layout' "$probe_error"; then
    detail=$(tail -n 1 "$probe_error" 2>/dev/null || true)
    die "could not verify the active product runtime workspace${detail:+: $detail}"
  fi
  rm -f "$probe_error"
  say "Restarting Unicity CE in its product runtime workspace..."
  aos --principal default stop >/dev/null \
    || die "could not stop the runtime using a stale workspace selection"
  start_runtime_for_preflight
}

ensure_base() {
  if daemon_is_live; then
    daemon_was_live=1
  else
    status_code=$?
    [ "$status_code" -eq 1 ] \
      || die "could not verify the active product runtime workspace"
    daemon_was_live=0
  fi
  if [ "$daemon_was_live" -eq 0 ]; then
    # The AOS-owned init command is the only supported bootstrap authority. It
    # applies the authenticated release manifest as one OperatorDistribution;
    # an Oracle must never turn the release's individual capsule files into
    # caller-approved installs.
    aos --principal default init --yes </dev/null \
      || die "could not apply the signed Unicity AOS operator distribution"
    if daemon_is_live; then
      :
    else
      status_code=$?
      [ "$status_code" -eq 1 ] \
        || die "could not verify the active product runtime workspace"
      start_runtime_for_preflight
    fi
    if daemon_is_live; then
      :
    else
      status_code=$?
      [ "$status_code" -eq 1 ] \
        || die "could not verify the active product runtime workspace"
      die "Unicity CE did not become reachable after the runtime reported readiness"
    fi
  fi
}

principal_for() {
  case "$1" in
    claude) printf 'claude-code\n' ;;
    codex) printf 'codex-code\n' ;;
    grok) printf 'grok-code\n' ;;
  esac
}

capsules_for() {
  case "$1" in
    claude|codex|grok) : ;;
  esac
}

# AOS-owned capsules a host principal should be able to use when the selected
# signed product release contains them. These are dependencies, not Oracle
# assets: the Oracle pack declares the names and the installer resolves bytes
# only from the active AOS release.
historical_oracle_without_hook_adapter() {
  # Published 2026.9.0 and 2026.9.1 predate aos-hook-adapter-oracle and
  # aos-configure-mcp. An explicit install of those packs keeps that contract.
  # Later packs, including whatever latest resolves to, do not.
  case "$ORACLES_VERSION" in
    2026.9.0|2026.9.1) return 0 ;;
  esac
  return 1
}

aos_capsules_for() {
  case "$1" in
    claude|codex|grok)
      printf '%s\n' 'aos-mcp required'
      if ! historical_oracle_without_hook_adapter; then
        printf '%s\n' 'aos-hook-adapter-oracle required'
      fi
      printf '%s\n' \
        'aos-skills required' \
        'aos-forge if-present'
      ;;
  esac
}

pack_capsules_tsv() {
  pc_pack=$1
  awk '
    function emit() {
      if (!inside) return
      if (name == "" || asset != name ".capsule" || hash == "" || seen[name]++) exit 2
      print name " " hash
      name = ""
      asset = ""
      hash = ""
    }
    /^\[\[capsule\]\]$/ { emit(); inside = 1; next }
    inside && /^name = "[A-Za-z0-9][A-Za-z0-9._-]*"$/ {
      name = $0
      sub(/^name = "/, "", name)
      sub(/"$/, "", name)
      next
    }
    inside && /^asset = "[A-Za-z0-9][A-Za-z0-9._-]*\.capsule"$/ {
      asset = $0
      sub(/^asset = "/, "", asset)
      sub(/"$/, "", asset)
      next
    }
    inside && /^wasm-blake3 = "[0-9a-f]+"$/ {
      hash = $0
      sub(/^wasm-blake3 = "/, "", hash)
      sub(/"$/, "", hash)
      if (length(hash) != 64) exit 2
      next
    }
    END { emit() }
  ' "$pc_pack" || die "pack has invalid capsule ownership metadata"
}

pack_aos_capsules_tsv() {
  pac_pack=$1
  awk '
    function emit() {
      if (!inside) return
      if (name == "" || availability == "" || seen[name]++) exit 2
      print name " " availability
      name = ""
      availability = ""
    }
    /^\[\[aos-capsule\]\]$/ { emit(); inside = 1; next }
    /^\[\[/ { emit(); inside = 0; next }
    inside && /^name = "[A-Za-z0-9][A-Za-z0-9._-]*"$/ {
      name = $0
      sub(/^name = "/, "", name)
      sub(/"$/, "", name)
      next
    }
    inside && /^availability = "(required|if-present)"$/ {
      availability = $0
      sub(/^availability = "/, "", availability)
      sub(/"$/, "", availability)
      next
    }
    END { emit() }
  ' "$pac_pack" || die "pack has invalid AOS capsule dependency metadata"
}

write_managed_capsules() {
  wm_bindings=$1
  wm_output=$2
  {
    printf 'schema-version = 1\n'
    while read -r wm_name wm_hash wm_extra; do
      [ -n "$wm_name" ] || continue
      [ -z "${wm_extra:-}" ] || die "invalid managed capsule record"
      printf '\n[[capsule]]\n'
      printf 'name = "%s"\n' "$wm_name"
      printf 'wasm-hash = "%s"\n' "$wm_hash"
    done < "$wm_bindings"
  } > "$wm_output"
}

load_capsule_record() {
  cr_principal=$1
  cr_capsule=$2
  CAPSULE_RECORD_FOUND=0
  CAPSULE_HASH=""
  CAPSULE_SOURCE=""
  CAPSULE_INSTALLED_AT=""
  CAPSULE_UPDATED_AT=""
  cr_error="$WORK/capsule-show-$cr_principal-$cr_capsule.err"
  cr_status=0
  # The booted default principal authenticates the IPC request. The agent label
  # selects the metadata projection; host principals are not authenticated or
  # created until after this preflight.
  cr_record=$(aos --principal default capsule show "$cr_capsule" \
    --agent "$cr_principal" --format toml 2>"$cr_error") || cr_status=$?
  if [ "$cr_status" -ne 0 ]; then
    # Keep unknown diagnostics fatal, but do not mistake a cached update notice
    # accompanying the exact absent-capsule error for a transport failure.
    cr_diagnostic=$(sed -E '/^! Update available: v[0-9][0-9.]*(-rc\.[1-9][0-9]*)? → v[0-9][0-9.]*(-rc\.[1-9][0-9]*)?\. Run `astrid update( --channel (stable|dev|nightly))?` to upgrade\.$/d' "$cr_error")
    # AOS marks an absent capsule with status 1 and this documented
    # diagnostic. Any other failure can mean unreadable or truncated state,
    # and must stop before workspace selection or default first-boot mutation.
    if [ "$cr_status" -eq 1 ] \
      && { [ "$cr_diagnostic" = "capsule '$cr_capsule' is not installed for agent '$cr_principal'" ] \
        || [ "$cr_diagnostic" = "✗ capsule '$cr_capsule' is not installed for agent '$cr_principal'" ]; }
    then
      rm -f "$cr_error"
      return 1
    fi
    cr_detail=$(tail -n 1 "$cr_error" 2>/dev/null || true)
    rm -f "$cr_error"
    die "could not read AOS capsule '$cr_capsule' for $cr_principal${cr_detail:+: $cr_detail}"
  fi
  rm -f "$cr_error"
  CAPSULE_RECORD_FOUND=1
  CAPSULE_HASH=$(printf '%s\n' "$cr_record" \
    | sed -n 's/^wasm_hash = "\([0-9a-f]*\)"$/\1/p')
  printf '%s\n' "$CAPSULE_HASH" | grep -Eq '^[0-9a-f]{64}$' || return 1
  CAPSULE_SOURCE=$(printf '%s\n' "$cr_record" \
    | sed -n 's/^source = "\([^"]*\)"$/\1/p')
  CAPSULE_INSTALLED_AT=$(printf '%s\n' "$cr_record" \
    | sed -n 's/^installed_at = "\([^"]*\)"$/\1/p')
  CAPSULE_UPDATED_AT=$(printf '%s\n' "$cr_record" \
    | sed -n 's/^updated_at = "\([^"]*\)"$/\1/p')
}

binding_hash() {
  bh_file=$1
  bh_name=$2
  awk -v name="$bh_name" '$1 == name { print $2; found = 1 } END { exit !found }' \
    "$bh_file"
}

append_binding() {
  ab_file=$1
  ab_name=$2
  ab_hash=$3
  printf '%s\n' "$ab_name" | grep -Eq '^[A-Za-z0-9][A-Za-z0-9._-]*$' \
    || die "invalid capsule name in ownership state: $ab_name"
  printf '%s\n' "$ab_hash" | grep -Eq '^[0-9a-f]{64}$' \
    || die "invalid capsule hash in ownership state: $ab_name"
  ab_existing=$(binding_hash "$ab_file" "$ab_name" 2>/dev/null || true)
  if [ -n "$ab_existing" ]; then
    [ "$ab_existing" = "$ab_hash" ] \
      || die "conflicting ownership records for capsule $ab_name"
    return 0
  fi
  printf '%s %s\n' "$ab_name" "$ab_hash" >> "$ab_file"
}


previous_pack_declares_aos_capsule() {
  pp_name=$1
  [ -n "${PREVIOUS_PACK:-}" ] && [ -f "$PREVIOUS_PACK" ] || return 1
  pack_aos_capsules_tsv "$PREVIOUS_PACK" | awk -v wanted="$pp_name" '
    $1 == wanted { found = 1 }
    END { exit !found }
  '
}

# Local installed-release identity only: the named capsule's wasm hash matches
# a previous Unicity CE release artifact path already present in this home.
# This does not verify that older Distro's signature.
aos_identity_matches_previous_local_distro_artifact() {
  pd_name=$1
  pd_hash=$2
  for pd_manifest in "$AOS_HOME_DIR"/releases/*/Distro.toml; do
    [ -f "$pd_manifest" ] && [ ! -L "$pd_manifest" ] || continue
    grep -Fqx 'id = "unicity-ce"' "$pd_manifest" || continue
    pd_release=${pd_manifest%/Distro.toml}
    [ -d "$pd_release" ] && [ ! -L "$pd_release" ] || continue
    pd_version=${pd_release##*/}
    printf '%s\n' "$pd_version" \
      | grep -Eq '^20[0-9][0-9]\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-rc\.[1-9][0-9]*)?$' || continue
    grep -Fqx "version = \"$pd_version\"" "$pd_manifest" || continue
    aos_release_has_capsule "$pd_name" "$pd_release" || continue
    pd_artifact="$pd_release/capsules/$pd_name.capsule"
    [ -f "$pd_artifact" ] && [ ! -L "$pd_artifact" ] || continue
    pd_release_hash=$(release_capsule_wasm_blake3 "$pd_artifact" "$pd_name")
    [ "$pd_hash" = "$pd_release_hash" ] && return 0
  done
  return 1
}

aos_identity_matches_release_or_managed() {
  ai_name=$1
  ai_hash=$2
  ai_release_hash=$3
  [ "$ai_hash" = "$ai_release_hash" ] && return 0
  if [ -n "${PREVIOUS_BINDINGS:-}" ] && [ -f "$PREVIOUS_BINDINGS" ]; then
    ai_previous=$(binding_hash "$PREVIOUS_BINDINGS" "$ai_name" 2>/dev/null || true)
    [ -n "$ai_previous" ] && [ "$ai_hash" = "$ai_previous" ] && return 0
  fi
  previous_pack_declares_aos_capsule "$ai_name" \
    && aos_identity_matches_previous_local_distro_artifact "$ai_name" "$ai_hash"
}

legacy_v020_hash() {
  case "$1" in
    aos-mcp) printf 'a2e772db86cbbc1a19a86033254f9379a01fe2c07258bc419793316f9d40e95e\n' ;;
    claude-install) printf 'b5dd4e2beb234163419088187a87603a42284805de6e288b5450b712e24dfd2f\n' ;;
    claude-runner) printf '19adab7d37a9be54a0a1866349594461f8116c65612134c124aae94fa79c3c63\n' ;;
    codex-install) printf '6c510fd2185311dd6de4fd44adb19f9ff19f2251adcad16ff18d859a434e8593\n' ;;
    codex-runner) printf '0b9473ccba844bce95fff41126c620107f71d630ee0e1d0dd23e5a542613642c\n' ;;
    *) return 1 ;;
  esac
}

same_install_window() {
  sw_candidate=$1
  sw_anchor=$2
  awk -v candidate="$sw_candidate" -v anchor="$sw_anchor" 'BEGIN {
    iso = "^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:"
    if (candidate !~ iso || anchor !~ iso) exit 1
    if (substr(candidate, 1, 10) != substr(anchor, 1, 10)) exit 1
    ch = substr(candidate, 12, 2) + 0
    cm = substr(candidate, 15, 2) + 0
    ah = substr(anchor, 12, 2) + 0
    am = substr(anchor, 15, 2) + 0
    delta = (ah * 60 + am) - (ch * 60 + cm)
    exit !(delta >= 0 && delta <= 5)
  }'
}

append_legacy_ce_bindings() {
  lc_principal=$1
  lc_output=$2
  load_capsule_record "$lc_principal" aos-mcp || return 0
  lc_anchor=$CAPSULE_INSTALLED_AT
  [ -n "$lc_anchor" ] || return 0

  for lc_manifest in "$AOS_HOME_DIR"/releases/*/Distro.toml; do
    [ -f "$lc_manifest" ] && [ ! -L "$lc_manifest" ] || continue
    grep -Fqx 'id = "unicity-ce"' "$lc_manifest" || continue
    lc_release=${lc_manifest%/Distro.toml}
    lc_version=${lc_release##*/}
    printf '%s\n' "$lc_version" \
      | grep -Eq '^20[0-9][0-9]\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$' || continue
    grep -Fqx "version = \"$lc_version\"" "$lc_manifest" || continue
    lc_names=$(sed -n '/^\[\[capsule\]\]$/,/^$/s/^name = "\([A-Za-z0-9][A-Za-z0-9._-]*\)"$/\1/p' \
      "$lc_manifest")
    for lc_name in $lc_names; do
      [ "$lc_name" != aos-mcp ] || continue
      load_capsule_record "$lc_principal" "$lc_name" || continue
      [ "$CAPSULE_SOURCE" = "$lc_release/capsules/$lc_name.capsule" ] || continue
      if [ -z "$CAPSULE_INSTALLED_AT" ] \
        || [ "$CAPSULE_INSTALLED_AT" != "$CAPSULE_UPDATED_AT" ] \
        || ! same_install_window "$CAPSULE_INSTALLED_AT" "$lc_anchor"
      then
        continue
      fi
      append_binding "$lc_output" "$lc_name" "$CAPSULE_HASH"
    done
  done
}

load_previous_bindings() {
  lp_host=$1
  lp_principal=$2
  lp_root="$AOS_HOME_DIR/extensions/oracles/$lp_host"
  lp_pack="$lp_root/Pack.lock"
  lp_receipt="$lp_root/current/Receipt.toml"
  PREVIOUS_BINDINGS="$WORK/previous-$lp_host.bindings"
  PREVIOUS_PACK=""
  : > "$PREVIOUS_BINDINGS"
  [ -r "$lp_pack" ] || return 0
  PREVIOUS_PACK="$lp_pack"
  if [ -L "$lp_root/current" ] \
    && [ "$(readlink "$lp_root/current")" = "releases/$ORACLES_VERSION" ] \
    && cmp -s "$lp_pack" "$STAGED_PACK/Pack.toml"; then
    # Same-version managed ownership is established by the freshly verified
    # pack even if a mutable receipt member is missing or damaged.
    cp "$CURRENT_PACK_BINDINGS" "$PREVIOUS_BINDINGS"
    return 0
  fi
  if [ ! -r "$lp_receipt" ]; then
    say "Preserving untracked capsules from the incomplete $lp_host Oracle receipt."
    return 0
  fi
  grep -Fqx "host = \"$lp_host\"" "$lp_pack" \
    || die "installed $lp_host Oracle pack has the wrong host"
  grep -Fqx "principal = \"$lp_principal\"" "$lp_pack" \
    || die "installed $lp_host Oracle pack has the wrong principal"
  grep -Fqx "host = \"$lp_host\"" "$lp_receipt" \
    || die "installed $lp_host Oracle receipt has the wrong host"
  grep -Fqx "principal = \"$lp_principal\"" "$lp_receipt" \
    || die "installed $lp_host Oracle receipt has the wrong principal"

  lp_managed="$lp_root/current/ManagedCapsules.toml"
  if [ -r "$lp_managed" ]; then
    pack_capsules_tsv "$lp_pack" > "$PREVIOUS_BINDINGS"
    lp_expected="$WORK/expected-$lp_host-managed.toml"
    write_managed_capsules "$PREVIOUS_BINDINGS" "$lp_expected"
    diff -q "$lp_expected" "$lp_managed" >/dev/null \
      || die "installed $lp_host managed-capsule receipt is invalid"
    return 0
  fi

  if ! grep -Fqx 'oracle-version = "0.2.0"' "$lp_receipt" \
    || ! grep -Fqx 'version = "0.2.0"' "$lp_pack"
  then
    say "Preserving untracked capsules from the installed $lp_host Oracle pack."
    return 0
  fi
  lp_names=$(sed -n '/^\[\[capsule\]\]$/,/^$/s/^name = "\([A-Za-z0-9][A-Za-z0-9._-]*\)"$/\1/p' \
    "$lp_pack")
  for lp_name in $lp_names; do
    lp_hash=$(legacy_v020_hash "$lp_name") \
      || die "installed v0.2.0 $lp_host pack names an unknown capsule: $lp_name"
    append_binding "$PREVIOUS_BINDINGS" "$lp_name" "$lp_hash"
  done
  append_legacy_ce_bindings "$lp_principal" "$PREVIOUS_BINDINGS"
}

ensure_principal() {
  host=$1
  principal=$2
  if ! aos --principal default group show "$host" >/dev/null 2>&1; then
    aos --principal default group create "$host" \
      --caps 'self:*,delegate:self:*' \
      --description "Unicity AOS $host host family" >/dev/null
  fi
  if ! aos --principal default agent show "$principal" >/dev/null 2>&1; then
    aos --principal default agent create "$principal" --group "$host" \
      --yes >/dev/null
  fi
}

ensure_cosign() {
  have curl || die "curl is required to fetch the Sigstore verifier"
  WORK=${WORK:-$(mktemp -d 2>/dev/null || mktemp -d -t aos-oracles)}
  target=$(platform) || die "unsupported platform for Sigstore verification"
  case "$target" in
    darwin-arm64) digest=94b42a9e697be95675f6160ab031a9a5f1ec1e646d6f648d7b2f5cd59ececbc5 ;;
    darwin-amd64) digest=14d2678dfbfde18798151e86fbd91ebdadbb7424b18412a42a155dd8a2df4c7a ;;
    linux-arm64) digest=2ec865872e331c32fd12b08dae15332d3f92c0aa029219589684a4903ca85d11 ;;
    linux-amd64) digest=ae1ecd212663f3693ad9edf8b1a183900c9a52d3155ba6e354237f9a0f6463fc ;;
  esac
  if have cosign; then
    path_cosign=$(command -v cosign)
    if [ -f "$path_cosign" ] && [ ! -L "$path_cosign" ] && [ -x "$path_cosign" ] \
      && [ "$(sha256_file "$path_cosign")" = "$digest" ]; then
      COSIGN=$path_cosign
      say "Using checksum-verified Sigstore verifier from PATH." >&2
      return
    fi
  fi
  COSIGN="$WORK/cosign"
  [ ! -L "$COSIGN" ] || die "Sigstore verifier path is a symlink"
  if [ -f "$COSIGN" ] && [ "$(sha256_file "$COSIGN")" = "$digest" ]; then
    chmod 700 "$COSIGN"
    return
  fi
  cache_root="$AOS_HOME_DIR/cache/verifiers"
  for cache_parent in "$AOS_HOME_DIR" "$AOS_HOME_DIR/cache" "$cache_root"; do
    if [ -L "$cache_parent" ] || { [ -e "$cache_parent" ] && [ ! -d "$cache_parent" ]; }; then
      die "unsafe Sigstore verifier cache directory: $cache_parent"
    fi
  done
  cache_file="$cache_root/$digest"
  if [ -L "$cache_file" ] || { [ -e "$cache_file" ] && [ ! -f "$cache_file" ]; }; then
    die "cached Sigstore verifier is not a regular file"
  fi
  if [ -f "$cache_file" ] && [ "$(sha256_file "$cache_file")" = "$digest" ]; then
    say "Reusing the checksum-verified Sigstore verifier."
    cp "$cache_file" "$COSIGN"
  else
    # Bound stalled transfers separately from a healthy download on a slow link.
    say "Downloading the pinned Sigstore verifier (approximately 140 MB)..."
    download_large "https://github.com/sigstore/cosign/releases/download/$COSIGN_VERSION/cosign-$target" "$COSIGN" \
      || die "could not download the Sigstore verifier"
  fi
  [ "$(sha256_file "$COSIGN")" = "$digest" ] || die "Sigstore verifier checksum mismatch"
  chmod 700 "$COSIGN"
  # Read-only release discovery must not create an application home/cache.
  if [ "$CHECK_ONLY" -eq 0 ] && [ -d "$AOS_HOME_DIR" ]; then
    mkdir -p "$cache_root"
    chmod 700 "$AOS_HOME_DIR/cache" "$cache_root"
    cache_stage=$(mktemp "$cache_root/.cosign.XXXXXX") || die "could not stage verifier cache"
    if ! cp "$COSIGN" "$cache_stage" || ! chmod 700 "$cache_stage" ||
        [ "$(sha256_file "$cache_stage")" != "$digest" ] || ! mv -f "$cache_stage" "$cache_file"; then
      rm -f "$cache_stage"
      die "could not retain the verified Sigstore verifier"
    fi
  fi
}

download_large() {
  if [ -t 2 ]; then
    curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fSL --progress-bar \
      --connect-timeout 30 --speed-limit 1024 --speed-time 60 \
      --retry 3 --retry-delay 2 --retry-max-time 1800 --max-time 1800 "$1" -o "$2"
  else
    download_ready=$(mktemp "${2}.progress.XXXXXX") || return 1
    curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL \
      --connect-timeout 30 --speed-limit 1024 --speed-time 60 \
      --retry 3 --retry-delay 2 --retry-max-time 1800 --max-time 1800 "$1" -o "$2" &
    DOWNLOAD_PID=$!
    download_start=$(date +%s)
    download_label=${1##*/}
    {
      ticker_sleep_pid=
      trap 'if [ -n "$ticker_sleep_pid" ]; then kill "$ticker_sleep_pid" 2>/dev/null || :; wait "$ticker_sleep_pid" 2>/dev/null || :; fi; exit 0' HUP INT TERM
      previous_bytes=0
      previous_sample=$download_start
      last_progress=$download_start
      while :; do
        sleep 15 &
        ticker_sleep_pid=$!
        # Publish readiness only after the trap owns the current timer PID.
        printf 'ready\n' > "$download_ready"
        wait "$ticker_sleep_pid" || exit 0
        ticker_sleep_pid=
        kill -0 "$DOWNLOAD_PID" 2>/dev/null || exit 0
        received=0
        if [ -f "$2" ]; then
          received=$(wc -c < "$2" | tr -d ' ')
        fi
        now=$(date +%s)
        elapsed=$((now - download_start))
        if [ "$received" -gt "$previous_bytes" ]; then
          interval=$((now - previous_sample))
          [ "$interval" -gt 0 ] || interval=1
          rate=$(((received - previous_bytes) / interval))
          last_progress=$now
          printf '[download] %s: %s bytes received, %s bytes/s, elapsed %ss\n' \
            "$download_label" "$received" "$rate" "$elapsed" >&2
        else
          age=$((now - last_progress))
          printf '[download] %s: no progress reported for %ss, elapsed %ss\n' \
            "$download_label" "$age" "$elapsed" >&2
        fi
        previous_bytes=$received
        previous_sample=$now
      done
    } &
    DOWNLOAD_TICKER_PID=$!
    while [ ! -s "$download_ready" ]; do
      kill -0 "$DOWNLOAD_TICKER_PID" 2>/dev/null || break
      sleep 0.01
    done
    if wait "$DOWNLOAD_PID"; then download_status=0; else download_status=$?; fi
    DOWNLOAD_PID=
    kill "$DOWNLOAD_TICKER_PID" 2>/dev/null || :
    wait "$DOWNLOAD_TICKER_PID" 2>/dev/null || :
    DOWNLOAD_TICKER_PID=
    rm -f "$download_ready"
    return "$download_status"
  fi
}

verify_release_asset() {
  asset=$1
  bundle=$2
  identity="https://github.com/$ORACLES_REPO/.github/workflows/release.yml@refs/tags/v$ORACLES_VERSION"
  "$COSIGN" verify-blob --bundle "$bundle" \
    --certificate-identity "$identity" \
    --certificate-oidc-issuer https://token.actions.githubusercontent.com \
    --use-signed-timestamps "$asset" >/dev/null
}

download_verified() {
  name=$1
  out=$2
  base="https://github.com/$ORACLES_REPO/releases/download/v$ORACLES_VERSION"
  if [ "$CHECK_ONLY" -eq 0 ]; then
    cache_target=$(platform) || die "unsupported platform for Oracle cache"
    cache_root="$AOS_HOME_DIR/cache/oracles/$ORACLES_VERSION/$cache_target"
    for cache_dir in "$AOS_HOME_DIR" "$AOS_HOME_DIR/cache" \
      "$AOS_HOME_DIR/cache/oracles" "$AOS_HOME_DIR/cache/oracles/$ORACLES_VERSION" "$cache_root"; do
      [ ! -L "$cache_dir" ] && { [ ! -e "$cache_dir" ] || [ -d "$cache_dir" ]; } \
        || die "unsafe Oracle asset cache directory: $cache_dir"
      [ -d "$cache_dir" ] || mkdir "$cache_dir" \
        || die "could not create Oracle asset cache"
      chmod 700 "$cache_dir" || die "could not protect Oracle asset cache"
    done
    cache_pointer="$cache_root/$name.sha256"
    [ ! -L "$cache_pointer" ] \
      && { [ ! -e "$cache_pointer" ] || [ -f "$cache_pointer" ]; } \
      || die "unsafe Oracle asset cache pointer: $name"
    if [ -f "$cache_pointer" ]; then
      cache_digest=$(cat "$cache_pointer")
      if ! printf '%s\n' "$cache_digest" | grep -Eq '^[0-9a-f]{64}$'; then
        rm -f "$cache_pointer" || die "could not repair Oracle asset cache pointer"
        cache_digest=
      fi
    else
      cache_digest=
    fi
    if [ -n "$cache_digest" ]; then
      cache_entry="$cache_root/$cache_digest"
      [ ! -L "$cache_entry" ] \
        && { [ ! -e "$cache_entry" ] || [ -d "$cache_entry" ]; } \
        || die "unsafe Oracle asset cache directory: $cache_entry"
      cached="$cache_entry/$name"
      cached_bundle="$cached.sigstore.json"
      if [ -L "$cached" ] || [ -L "$cached_bundle" ] \
        || { [ -e "$cached" ] && [ ! -f "$cached" ]; } \
        || { [ -e "$cached_bundle" ] && [ ! -f "$cached_bundle" ]; }; then
        die "unsafe Oracle asset cache entry: $name"
      fi
      if [ -f "$cached" ] && [ -f "$cached_bundle" ] \
        && [ "$(sha256_file "$cached")" = "$cache_digest" ]; then
        cp "$cached" "$out"
        cp "$cached_bundle" "$out.sigstore.json"
        if verify_release_asset "$out" "$out.sigstore.json" 2>/dev/null; then
          say "Using authenticated Oracle asset cache: $name" >&2
          return
        fi
      fi
      rm -f "$cached" "$cached_bundle"
    fi
  fi
  download_large "$base/$name" "$out" \
    || die "could not download $name from v$ORACLES_VERSION"
  curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL \
    --connect-timeout 30 --max-time 120 "$base/$name.sigstore.json" -o "$out.sigstore.json" \
    || die "could not download the Sigstore bundle for $name"
  verify_release_asset "$out" "$out.sigstore.json" \
    || die "Sigstore verification failed for $name"
  if [ "$CHECK_ONLY" -eq 0 ]; then
    cache_digest=$(sha256_file "$out")
    printf '%s\n' "$cache_digest" | grep -Eq '^[0-9a-f]{64}$' \
      || die "invalid Oracle asset cache digest"
    cache_entry="$cache_root/$cache_digest"
    [ ! -L "$cache_entry" ] \
      && { [ ! -e "$cache_entry" ] || [ -d "$cache_entry" ]; } \
      || die "unsafe Oracle asset cache directory: $cache_entry"
    [ -d "$cache_entry" ] || mkdir "$cache_entry" \
      || die "could not create Oracle asset cache entry"
    chmod 700 "$cache_entry"
    cached="$cache_entry/$name"
    cached_bundle="$cached.sigstore.json"
    if [ -L "$cached" ] || [ -L "$cached_bundle" ] \
      || { [ -e "$cached" ] && [ ! -f "$cached" ]; } \
      || { [ -e "$cached_bundle" ] && [ ! -f "$cached_bundle" ]; }; then
      die "unsafe Oracle asset cache entry: $name"
    fi
    if [ -f "$cached" ] && [ "$(sha256_file "$cached")" != "$cache_digest" ]; then
      rm -f "$cached" "$cached_bundle"
    fi
    staged_asset=$(mktemp "$cache_entry/.asset.XXXXXX")
    staged_bundle=$(mktemp "$cache_entry/.bundle.XXXXXX")
    cp "$out" "$staged_asset"
    cp "$out.sigstore.json" "$staged_bundle"
    chmod 600 "$staged_asset" "$staged_bundle"
    ln "$staged_asset" "$cached" 2>/dev/null || :
    ln "$staged_bundle" "$cached_bundle" 2>/dev/null || :
    rm -f "$staged_asset" "$staged_bundle"
    cache_pointer_stage=$(mktemp "$cache_root/.pointer.XXXXXX")
    printf '%s\n' "$cache_digest" > "$cache_pointer_stage"
    chmod 600 "$cache_pointer_stage"
    mv -f "$cache_pointer_stage" "$cache_pointer"
  fi
}

validate_checksum_manifest() {
  manifest=$1
  [ -s "$manifest" ] || die "release checksum manifest is empty"
  if grep -Ev '^[0-9a-f]{64}  (\./)?[A-Za-z0-9][A-Za-z0-9._-]*$' "$manifest" >/dev/null; then
    die "release checksum manifest has an invalid entry"
  fi
  names="$WORK/checksum-names.txt"
  awk '{ name = $2; sub(/^\.\//, "", name); print name }' "$manifest" \
    | LC_ALL=C sort > "$names"
  if [ -n "$(uniq -d "$names")" ]; then
    die "release checksum manifest contains duplicate asset names"
  fi
  while IFS= read -r name; do
    case "$name" in
      claude-pack.toml|codex-pack.toml|grok-pack.toml|\
      aos-oracle-plugins.tar.gz|runtime-compatibility.toml) ;;
      *) die "release checksum manifest names an unknown asset: $name" ;;
    esac
  done < "$names"
}

expected_blake3() {
  name=$1
  awk -v name="$name" '{ candidate = $2; sub(/^\.\//, "", candidate) } candidate == name { print $1; found = 1 } END { exit !found }' \
    "$RELEASE_STAGE/BLAKE3SUMS.txt"
}

verify_blake3() {
  path=$1
  name=$2
  expected=$(expected_blake3 "$name") \
    || die "release checksum manifest has no digest for $name"
  [ -n "$B3SUM" ] || return 0
  actual=$(blake3_file "$path")
  printf '%s\n' "$actual" | grep -Eq '^[0-9a-f]{64}$' \
    || die "b3sum returned an invalid digest for $name"
  [ "$actual" = "$expected" ] || die "BLAKE3 checksum mismatch for $name"
}

validate_plugin_archive() {
  archive=$1
  members="$WORK/plugin-members.txt"
  entries="$WORK/plugin-entries.txt"
  tar -tzf "$archive" > "$members" || die "could not inspect the plugin snapshot"
  tar -tvzf "$archive" > "$entries" || die "could not inspect plugin snapshot entry types"
  if grep -Ev '^[-d]' "$entries" >/dev/null; then
    die "plugin snapshot contains a link or special entry"
  fi
  while IFS= read -r member; do
    case "$member" in
      ""|*[!A-Za-z0-9_./@+-]*) die "plugin snapshot contains an unsafe path: $member" ;;
      /*|../*|*/../*|*/..) die "plugin snapshot contains an unsafe path: $member" ;;
    esac
  done < "$members"
}

stage_release_metadata() {
  WORK=${WORK:-$(mktemp -d 2>/dev/null || mktemp -d -t aos-oracles)}
  RELEASE_STAGE="$WORK/release"
  mkdir -p "$RELEASE_STAGE"
  if [ -n "$LOCAL_ASSETS" ]; then
    ASSET_SOURCE=local
    for asset in aos-oracle-plugins.tar.gz BLAKE3SUMS.txt runtime-compatibility.toml; do
      cp "$LOCAL_ASSETS/$asset" "$RELEASE_STAGE/$asset" \
        || die "local release asset is missing: $asset"
    done
  else
    ensure_cosign
    for asset in aos-oracle-plugins.tar.gz BLAKE3SUMS.txt runtime-compatibility.toml; do
      download_verified "$asset" "$RELEASE_STAGE/$asset"
    done
  fi
  validate_checksum_manifest "$RELEASE_STAGE/BLAKE3SUMS.txt"
  verify_blake3 "$RELEASE_STAGE/aos-oracle-plugins.tar.gz" aos-oracle-plugins.tar.gz
  verify_blake3 "$RELEASE_STAGE/runtime-compatibility.toml" runtime-compatibility.toml
  validate_runtime_compatibility_document "$RELEASE_STAGE/runtime-compatibility.toml"
  PLUGIN_BLAKE3=$(expected_blake3 aos-oracle-plugins.tar.gz)
  if [ -n "${AOS_EXPECTED_PLUGIN_BLAKE3:-}" ]; then
    [ "$PLUGIN_BLAKE3" = "$AOS_EXPECTED_PLUGIN_BLAKE3" ] \
      || die "Oracle plugin artifact changed since discovery; check again"
  fi
  validate_plugin_archive "$RELEASE_STAGE/aos-oracle-plugins.tar.gz"
}

export_protected_assets() {
  [ -n "$PROTECTED_ASSETS" ] || return 0
  # Read the just-verified archive, not an installed user-writable snapshot or
  # receipt. The privileged caller must still bind copied bytes to these hashes.
  python3 - "$RELEASE_STAGE/aos-oracle-plugins.tar.gz" "$PROTECTED_ASSETS" \
    "$ORACLES_REPO" "$ORACLES_VERSION" <<'PY'
import hashlib, json, os, pathlib, shutil, sys, tarfile
archive, destination, repository, version = sys.argv[1:]
names = ("aos-protected-hook", "aos-native-hook", "aos-protected-settings", "aos-protected-deploy")
selected = {}
with tarfile.open(archive, "r:gz") as bundle:
    for name in names:
        path = "plugins/claude/bin/" + name
        matches = [member for member in bundle.getmembers() if member.name == path]
        if len(matches) != 1 or not matches[0].isfile() or not 0 < matches[0].size <= 1024 * 1024:
            raise ValueError("release lacks an unambiguous protected helper: " + name)
        with bundle.extractfile(matches[0]) as source:
            selected[name] = source.read(1024 * 1024 + 1)
manifest = {"schema": "aos-oracle-protected-assets.v1", "repository": repository,
            "version": version, "source": "signed-release", "assets": {
                name: hashlib.sha256(data).hexdigest() for name, data in selected.items()}}
# mkdir fails on an existing entry, including symlinks. Cleanup owns only the
# new export directory; never replace or delete a caller's existing directory.
os.mkdir(destination, 0o700)
try:
    for name, data in selected.items():
        with open(pathlib.Path(destination) / name, "xb") as output:
            output.write(data)
            output.flush()
            os.fsync(output.fileno())
        os.chmod(pathlib.Path(destination) / name, 0o500)
    with open(pathlib.Path(destination) / "manifest.json", "x") as output:
        json.dump(manifest, output, sort_keys=True)
        output.write("\n")
        output.flush()
        os.fsync(output.fileno())
except BaseException:
    shutil.rmtree(destination)
    raise
PY
}

prepare_plugin_snapshot() {
  [ -z "$PLUGIN_SNAPSHOT" ] || return 0
  archive="$RELEASE_STAGE/aos-oracle-plugins.tar.gz"
  stage="$WORK/plugin-stage"
  PLUGIN_STAGE=$stage
  [ ! -e "$stage" ] || die "stale plugin snapshot stage exists"
  mkdir "$stage"
  tar -xzf "$archive" -C "$stage" || die "could not extract the plugin snapshot"
  if find "$stage" ! -type f ! -type d -print -quit | grep . >/dev/null; then
    die "plugin snapshot extracted a link or special entry"
  fi
  for required in \
    .agents/plugins/marketplace.json \
    .claude-plugin/marketplace.json \
    .grok-plugin/marketplace.json \
    plugins/claude/.claude-plugin/plugin.json \
    plugins/grok/.grok-plugin/plugin.json \
    plugins/unicity-aos/.codex-plugin/plugin.json
  do
    [ -f "$stage/$required" ] && [ ! -L "$stage/$required" ] \
      || die "plugin snapshot is missing a regular $required"
  done
  PLUGIN_SNAPSHOT="$stage"
  # Bind installation-local configuration before exact snapshot comparison, so
  # repeat installs compare the same configured bytes instead of the template.
  configure_mcp="$stage/plugins/unicity-aos/bin/aos-configure-mcp"
  if [ -f "$configure_mcp" ]; then
    python3 "$configure_mcp" \
      --installed-root "$AOS_HOME_DIR/extensions/oracles/plugins/$ORACLES_VERSION/plugins/unicity-aos"
  elif ! historical_oracle_without_hook_adapter; then
    die "plugin snapshot is missing aos-configure-mcp"
  fi
}

# Receipt payload and signature pointers share the same rollback rules.
capture_receipt_path() {
  capture_path=$1
  CAPTURED_PATH_KIND=absent
  CAPTURED_PATH_TARGET=""
  CAPTURED_PATH_BACKUP=""
  CAPTURED_PATH_MODE=""
  if [ -L "$capture_path" ]; then
    CAPTURED_PATH_KIND=symlink
    CAPTURED_PATH_TARGET=$(readlink "$capture_path")
  elif [ -f "$capture_path" ]; then
    CAPTURED_PATH_KIND=regular
    CAPTURED_PATH_BACKUP=$2
    cp -p "$capture_path" "$CAPTURED_PATH_BACKUP" \
      || die "could not preserve prior receipt path $capture_path"
    CAPTURED_PATH_MODE=$(stat -c '%a' "$capture_path" 2>/dev/null \
      || stat -f '%Lp' "$capture_path" 2>/dev/null)
    case "$CAPTURED_PATH_MODE" in
      ''|*[!0-7]*) die "could not capture prior receipt mode $capture_path" ;;
    esac
  elif [ -e "$capture_path" ]; then
    die "receipt path is neither regular nor a symlink: $capture_path"
  fi
}

restore_receipt_path() {
  restore_path=$1
  case "$2" in
    absent)
      [ ! -L "$restore_path" ] || rm -f "$restore_path"
      [ ! -e "$restore_path" ] || die "cannot restore absent receipt over existing state"
      ;;
    symlink)
      [ -n "$3" ] || die "lost prior receipt link target"
      atomic_symlink "$3" "$restore_path" 1
      ;;
    regular)
      [ -n "$4" ] || die "lost prior receipt backup"
      ensure_contained_directory "${restore_path%/*}" "receipt rollback parent"
      [ ! -L "$restore_path" ] || rm -f "$restore_path"
      if [ -e "$restore_path" ]; then
        [ -f "$restore_path" ] || die "cannot restore regular receipt over special entry"
        rm -f "$restore_path"
      fi
      mv "$4" "$restore_path" || die "could not restore prior receipt"
      chmod "$5" "$restore_path" || die "could not restore prior receipt mode"
      ;;
    *) die "invalid captured receipt path kind" ;;
  esac
}

capture_receipt_rollback_state() {
  RECEIPT_ROLLBACK_CAPTURED=0
  capture_host=$1
  capture_root="$AOS_HOME_DIR/extensions/oracles/$capture_host"
  ROLLBACK_RECEIPT_HOST=$capture_host
  PRIOR_CURRENT_EXISTS=0
  PRIOR_CURRENT_TARGET=""
  PRIOR_PACK_LOCK_KIND="absent"
  PRIOR_PACK_LOCK_BACKUP=""
  PRIOR_PACK_LOCK_MODE=""
  if [ -L "$capture_root/current" ]; then
    PRIOR_CURRENT_EXISTS=1
    PRIOR_CURRENT_TARGET=$(readlink "$capture_root/current")
  fi
  capture_receipt_path "$capture_root/Pack.lock" "$WORK/rollback-$capture_host-Pack.lock"
  PRIOR_PACK_LOCK_KIND=$CAPTURED_PATH_KIND
  PRIOR_PACK_LOCK_TARGET=$CAPTURED_PATH_TARGET
  PRIOR_PACK_LOCK_BACKUP=$CAPTURED_PATH_BACKUP
  PRIOR_PACK_LOCK_MODE=$CAPTURED_PATH_MODE
  capture_receipt_path "$capture_root/Pack.lock.sigstore.json" "$WORK/rollback-$capture_host-signature"
  PRIOR_SIGNATURE_KIND=$CAPTURED_PATH_KIND
  PRIOR_SIGNATURE_TARGET=$CAPTURED_PATH_TARGET
  PRIOR_SIGNATURE_BACKUP=$CAPTURED_PATH_BACKUP
  PRIOR_SIGNATURE_MODE=$CAPTURED_PATH_MODE
  RECEIPT_ROLLBACK_CAPTURED=1
}

# Reuse promises usable installed files, not just equal contents. Executable
# helpers and private receipts must retain the staged permission masks too.
installed_tree_matches() {
  itm_source=$1
  itm_destination=$2
  diff -qr "$itm_source" "$itm_destination" >/dev/null || return 1
  find "$itm_source" -print > "$WORK/tree-mode-paths" || return 1
  while IFS= read -r itm_entry; do
    itm_relative=${itm_entry#"$itm_source"}
    itm_source_mode=$(stat -c '%a' "$itm_entry" 2>/dev/null \
      || stat -f '%Lp' "$itm_entry" 2>/dev/null) || return 1
    itm_destination_mode=$(stat -c '%a' "$itm_destination$itm_relative" 2>/dev/null \
      || stat -f '%Lp' "$itm_destination$itm_relative" 2>/dev/null) || return 1
    case "$itm_source_mode" in ''|*[!0-7]*) return 1 ;; esac
    [ "$itm_source_mode" = "$itm_destination_mode" ] || return 1
  done < "$WORK/tree-mode-paths"
}

activate_plugin_snapshot() {
  stage="$WORK/plugin-stage"
  destination="$AOS_HOME_DIR/extensions/oracles/plugins/$ORACLES_VERSION"
  [ -d "$stage" ] && [ -n "$PLUGIN_SNAPSHOT" ] && [ "$PLUGIN_SNAPSHOT" = "$stage" ] \
    || die "plugin snapshot was not staged"
  ensure_contained_directory "$AOS_HOME_DIR/extensions/oracles/plugins" "plugin snapshot root"
  reject_destination_link "$destination" "plugin snapshot destination"
  if [ -e "$destination" ]; then
    if find "$destination" ! -type f ! -type d -print -quit | grep . >/dev/null; then
      die "installed plugin snapshot $ORACLES_VERSION contains a link or special entry"
    fi
    if installed_tree_matches "$stage" "$destination"; then
      say "Using verified existing Oracle plugin snapshot $ORACLES_VERSION." >&2
      rm -rf "$stage"
    else
      backup="$destination.rollback.$$"
      [ ! -e "$backup" ] && [ ! -L "$backup" ] \
        || die "stale plugin snapshot repair state exists"
      mv "$destination" "$backup" || die "could not stage plugin snapshot repair"
      if ! mv "$stage" "$destination"; then
        mv "$backup" "$destination" || die "could not restore plugin snapshot after repair failure"
        die "could not repair the plugin snapshot"
      fi
      rm -rf "$backup"
      say "Repaired Oracle plugin snapshot $ORACLES_VERSION." >&2
    fi
  else
    reject_destination_link "$destination" "plugin snapshot destination"
    mv "$stage" "$destination" || die "could not activate the plugin snapshot"
    NEW_PLUGIN_SNAPSHOT=$destination
  fi
  PLUGIN_STAGE=""
  PLUGIN_SNAPSHOT=""
}

validate_pack() {
  host=$1
  principal=$2
  pack=$3
  grep -Fqx "host = \"$host\"" "$pack" || die "pack host mismatch"
  grep -Fqx "principal = \"$principal\"" "$pack" || die "pack principal mismatch"
  grep -Fqx "version = \"$ORACLES_VERSION\"" "$pack" || die "pack version mismatch"
  aos_floor=$(sed -n 's/^aos-version = ">=\([^"]*\)"$/\1/p' "$pack")
  [ -n "$aos_floor" ] || die "signed pack has no valid AOS version floor"
  printf '%s\n' "$aos_floor" \
    | grep -Eq '^20[0-9][0-9]\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$' \
    || die "signed pack has invalid AOS version floor '$aos_floor'"
  installed_aos=$(aos --version | awk 'NR == 1 { print $NF }')
  printf '%s\n' "$installed_aos" \
    | grep -Eq '^20[0-9][0-9]\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-rc\.[1-9][0-9]*)?$' \
    || die "could not determine the installed Unicity AOS version"
  calendar_version_at_least "$installed_aos" "$aos_floor" \
    || die "Unicity AOS $installed_aos does not satisfy pack requirement >=$aos_floor"
  CURRENT_PACK_BINDINGS="$WORK/current-$host.bindings"
  pack_capsules_tsv "$pack" > "$CURRENT_PACK_BINDINGS"
  actual=$(awk '{print $1}' "$CURRENT_PACK_BINDINGS")
  expected=$(capsules_for "$host")
  [ "$actual" = "$expected" ] || die "signed $host pack capsule set is not the expected release set"
  CURRENT_AOS_CAPSULES="$WORK/current-$host.aos-capsules"
  pack_aos_capsules_tsv "$pack" > "$CURRENT_AOS_CAPSULES"
  actual_aos=$(cat "$CURRENT_AOS_CAPSULES")
  expected_aos=$(aos_capsules_for "$host")
  [ "$actual_aos" = "$expected_aos" ] \
    || die "signed $host pack AOS capsule dependencies are not the expected set"
  ACTIVE_AOS_VERSION=$installed_aos
}

aos_release_has_capsule() {
  ar_name=$1
  ar_release=$2
  ar_artifact="$ar_release/capsules/$ar_name.capsule"
  [ -d "$ar_release/capsules" ] && [ ! -L "$ar_release/capsules" ] \
    && [ -f "$ar_release/Distro.toml" ] && [ ! -L "$ar_release/Distro.toml" ] \
    && [ -f "$ar_release/capsule-assets.txt" ] && [ ! -L "$ar_release/capsule-assets.txt" ] \
    && [ -f "$ar_artifact" ] && [ ! -L "$ar_artifact" ] \
    && grep -Fqx "$ar_name.capsule" "$ar_release/capsule-assets.txt" \
    && awk -v wanted="$ar_name" -v source="capsules/$ar_name.capsule" '
      function finish() {
        if (inside && name == wanted && artifact == source) found = 1
      }
      /^\[\[capsule\]\]$/ {
        finish()
        inside = 1
        name = ""
        artifact = ""
        next
      }
      /^\[\[/ { finish(); inside = 0; next }
      inside && /^name = "/ {
        name = $0
        sub(/^name = "/, "", name)
        sub(/"$/, "", name)
        next
      }
      inside && /^source = "/ {
        artifact = $0
        sub(/^source = "/, "", artifact)
        sub(/"$/, "", artifact)
      }
      END { finish(); exit !found }
    ' "$ar_release/Distro.toml"
}

resolve_aos_capsules() {
  rac_principal=$1
  rac_release="$AOS_HOME_DIR/releases/$ACTIVE_AOS_VERSION"
  [ -d "$rac_release" ] && [ ! -L "$rac_release" ] \
    || die "installed Unicity AOS $ACTIVE_AOS_VERSION has no trusted release directory"
  [ -f "$rac_release/Distro.toml" ] && [ ! -L "$rac_release/Distro.toml" ] \
    || die "installed Unicity AOS $ACTIVE_AOS_VERSION has no trusted distribution manifest"
  grep -Fqx 'id = "unicity-ce"' "$rac_release/Distro.toml" \
    || die "installed Unicity AOS $ACTIVE_AOS_VERSION has the wrong distribution identity"
  grep -Fqx "version = \"$ACTIVE_AOS_VERSION\"" "$rac_release/Distro.toml" \
    || die "installed Unicity AOS release and distribution versions differ"
  RESOLVED_AOS_CAPSULES="$WORK/resolved-$rac_principal.aos-capsules"
  RESOLVED_AOS_IDENTITIES="$WORK/resolved-$rac_principal.aos-identities"
  : > "$RESOLVED_AOS_CAPSULES"
  : > "$RESOLVED_AOS_IDENTITIES"

  # Validate the complete required set before installing or granting any of
  # it. A partially compatible product release must not leave a half-applied
  # host principal when a later dependency is missing.
  while read -r rac_name rac_availability rac_extra; do
    [ -n "$rac_name" ] || continue
    [ -z "${rac_extra:-}" ] || die "invalid AOS capsule dependency record"
    if [ "$rac_availability" = required ] \
      && ! aos_release_has_capsule "$rac_name" "$rac_release"
    then
      die "installed Unicity AOS $ACTIVE_AOS_VERSION is missing required capsule '$rac_name'"
    fi
  done < "$CURRENT_AOS_CAPSULES"

  # Every AOS state/read command must run from the canonical product workspace.
  # The identity preflight below calls `aos capsule show`; enter the workspace
  # before that first read so a stopped or freshly restored runtime cannot bind
  # the daemon to the caller's arbitrary host project.
  enter_product_workspace
  repair_runtime_workspace_selection

  # Preflight every existing identity before AOS can apply a distribution.
  # A foreign source, malformed hash, or unmanaged default/host disagreement
  # stops before init. A host hash that exactly matches a prior managed
  # identity may later be moved onto this signed distro; that is not a
  # reason to treat unknown same-ID bytes as operator state.
  rac_refresh="$WORK/refresh-default.aos-capsules"
  : > "$rac_refresh"
  while read -r rac_name rac_availability rac_extra; do
    [ -n "$rac_name" ] || continue
    [ -z "${rac_extra:-}" ] || die "invalid AOS capsule dependency record"
    aos_release_has_capsule "$rac_name" "$rac_release" || continue
    rac_artifact="$rac_release/capsules/$rac_name.capsule"
    rac_release_hash=$(release_capsule_wasm_blake3 "$rac_artifact" "$rac_name")
    rac_expected_host_hash=$(binding_hash "$CURRENT_PACK_BINDINGS" "$rac_name" 2>/dev/null || true)
    rac_host_hash=""
    if load_capsule_record "$rac_principal" "$rac_name"; then
      [ -n "$CAPSULE_SOURCE" ] \
        || die "AOS capsule dependency '$rac_name' for $rac_principal has no registry source"
      printf '%s\n' "$CAPSULE_HASH" | grep -Eq '^[0-9a-f]{64}$' \
        || die "AOS capsule dependency '$rac_name' for $rac_principal has an invalid identity hash"
      aos_identity_matches_release_or_managed \
        "$rac_name" "$CAPSULE_HASH" "$rac_release_hash" \
        || die "AOS capsule dependency '$rac_name' for $rac_principal differs from the signed operator distribution"
      rac_host_hash=$CAPSULE_HASH
    elif [ "$CAPSULE_RECORD_FOUND" -eq 1 ]; then
      die "AOS capsule dependency '$rac_name' for $rac_principal has a malformed identity"
    fi
    if load_capsule_record default "$rac_name"; then
      [ -n "$CAPSULE_SOURCE" ] \
        || die "default AOS capsule dependency '$rac_name' has no registry source"
      printf '%s\n' "$CAPSULE_HASH" | grep -Eq '^[0-9a-f]{64}$' \
        || die "default AOS capsule dependency '$rac_name' has an invalid identity hash"
      if [ "$CAPSULE_HASH" != "$rac_release_hash" ]; then
        aos_identity_matches_previous_local_distro_artifact "$rac_name" "$CAPSULE_HASH" \
          || die "default AOS capsule dependency '$rac_name' differs from the signed operator distribution"
        printf '%s\n' "$rac_name" >> "$rac_refresh"
      fi
      rac_default_hash=$CAPSULE_HASH
      if load_capsule_record "$rac_principal" "$rac_name"; then
        if [ "$CAPSULE_HASH" != "$rac_default_hash" ]; then
          # Default already matches this signed distro; a prior managed host
          # copy is upgraded after the principal exists. Any other split is
          # still a foreign same-ID disagreement.
          [ "$rac_default_hash" = "$rac_release_hash" ] \
            && aos_identity_matches_release_or_managed \
              "$rac_name" "$CAPSULE_HASH" "$rac_release_hash" \
            || die "default and host identities disagree for AOS capsule '$rac_name'"
        fi
      fi
    elif [ "$CAPSULE_RECORD_FOUND" -eq 1 ]; then
      die "default AOS capsule dependency '$rac_name' has a malformed identity"
    fi
    if [ -n "$rac_host_hash" ] && [ -n "$rac_expected_host_hash" ]; then
      [ "$rac_host_hash" = "$rac_expected_host_hash" ] \
        || die "AOS capsule dependency '$rac_name' for $rac_principal differs from its signed pack identity"
    fi
  done < "$CURRENT_AOS_CAPSULES"

  # Only bootstrap the distribution after the complete signed subset has been
  # proven present. A release missing a required Oracle dependency must not
  # make a partial first-boot mutation.
  ensure_base

  # A binary upgrade leaves existing default packages in place. Refresh only
  # the exact prior product identities accepted above, after the entire
  # preflight passed. AOS verifies the selected signed distribution; unfiltered
  # init alone may preserve already-installed packages instead of updating them.
  if [ -s "$rac_refresh" ]; then
    set -- aos --principal default distro apply --yes
    while IFS= read -r rac_name; do
      set -- "$@" --capsule "$rac_name"
    done < "$rac_refresh"
    say "Refreshing prior AOS dependencies from the signed product distribution..."
    note_listed_default_updates "$rac_refresh"
    rac_refresh_status=0
    "$@" </dev/null || rac_refresh_status=$?
    settle_listed_default_updates "$rac_refresh" "$rac_refresh_status" \
      || die "could not refresh the signed Unicity AOS operator distribution"
  fi

  # The default principal is the authenticated source for host grants. If its
  # installed identities do not exactly match this active product release,
  # reconcile the entire signed distribution in one AOS-owned transaction.
  # Never approve or install one capsule at a time here.
  rac_apply=0
  rac_init="$WORK/init-default.aos-capsules"
  : > "$rac_init"
  while read -r rac_name rac_availability rac_extra; do
    [ -n "$rac_name" ] || continue
    [ -z "${rac_extra:-}" ] || die "invalid AOS capsule dependency record"
    if ! aos_release_has_capsule "$rac_name" "$rac_release"; then
      say "AOS capsule '$rac_name' is unavailable in Unicity AOS $ACTIVE_AOS_VERSION; continuing without it."
      continue
    fi
    rac_artifact="$rac_release/capsules/$rac_name.capsule"
    rac_release_hash=$(release_capsule_wasm_blake3 "$rac_artifact" "$rac_name")
    if ! load_capsule_record default "$rac_name" \
      || [ "$CAPSULE_HASH" != "$rac_release_hash" ]
    then
      rac_apply=1
      printf '%s\n' "$rac_name" >> "$rac_init"
    fi
  done < "$CURRENT_AOS_CAPSULES"

  if [ "$rac_apply" -eq 1 ]; then
    say "Reconciling the signed Unicity AOS operator distribution..."
    note_listed_default_updates "$rac_init"
    rac_init_status=0
    aos --principal default init --yes </dev/null || rac_init_status=$?
    settle_listed_default_updates "$rac_init" "$rac_init_status" \
      || die "could not reconcile the signed Unicity AOS operator distribution"
  fi

  # Snapshot every selected default identity and reject a same-name foreign
  # target before the grant transaction. agent modify intentionally preserves
  # an existing target package; without this preflight that behavior could
  # silently grant bytes outside the signed distribution.
  while read -r rac_name rac_availability rac_extra; do
    [ -n "$rac_name" ] || continue
    [ -z "${rac_extra:-}" ] || die "invalid AOS capsule dependency record"
    if ! aos_release_has_capsule "$rac_name" "$rac_release"; then
      continue
    fi
    rac_artifact="$rac_release/capsules/$rac_name.capsule"
    rac_release_hash=$(release_capsule_wasm_blake3 "$rac_artifact" "$rac_name")
    load_capsule_record default "$rac_name" \
      || die "signed AOS distribution has no readable identity for '$rac_name'"
    [ -n "$CAPSULE_SOURCE" ] \
      || die "signed AOS distribution capsule '$rac_name' does not resolve to the active release"
    [ "$CAPSULE_HASH" = "$rac_release_hash" ] \
      || die "signed AOS distribution capsule '$rac_name' does not resolve to the active release"
    rac_hash=$CAPSULE_HASH
    printf '%s %s\n' "$rac_name" "$rac_hash" >> "$RESOLVED_AOS_IDENTITIES"
    printf '%s\n' "$rac_name" >> "$RESOLVED_AOS_CAPSULES"
    if load_capsule_record "$rac_principal" "$rac_name"; then
      [ -n "$CAPSULE_SOURCE" ] \
        || die "AOS capsule dependency '$rac_name' for $rac_principal differs from the signed operator distribution"
      if [ "$CAPSULE_HASH" != "$rac_hash" ]; then
        aos_identity_matches_release_or_managed \
          "$rac_name" "$CAPSULE_HASH" "$rac_hash" \
          || die "AOS capsule dependency '$rac_name' for $rac_principal differs from the signed operator distribution"
      fi
    fi
  done < "$CURRENT_AOS_CAPSULES"
}

stage_pack() {
  host=$1
  WORK=${WORK:-$(mktemp -d 2>/dev/null || mktemp -d -t aos-oracles)}
  stage="$WORK/$host"
  mkdir -p "$stage"
  if [ -n "$LOCAL_ASSETS" ]; then
    cp "$LOCAL_ASSETS/$host.toml" "$stage/Pack.toml" \
      || die "local $host pack manifest is missing"
    for capsule in $(capsules_for "$host"); do
      cp "$LOCAL_ASSETS/$capsule.capsule" "$stage/$capsule.capsule" \
        || die "local capsule is missing: $capsule"
    done
  else
    ensure_cosign
    download_verified "$host-pack.toml" "$stage/Pack.toml"
    for capsule in $(capsules_for "$host"); do
      download_verified "$capsule.capsule" "$stage/$capsule.capsule"
    done
  fi
  verify_blake3 "$stage/Pack.toml" "$host-pack.toml"
  for capsule in $(capsules_for "$host"); do
    verify_blake3 "$stage/$capsule.capsule" "$capsule.capsule"
  done
  STAGED_PACK=$stage
}


reconcile_managed_aos_capsules() {
  rma_principal=$1
  rma_release="$AOS_HOME_DIR/releases/$ACTIVE_AOS_VERSION"
  [ -d "$rma_release" ] && [ ! -L "$rma_release" ] \
    || die "installed Unicity AOS $ACTIVE_AOS_VERSION has no trusted release directory"
  while read -r rma_name rma_hash rma_extra; do
    [ -n "$rma_name" ] || continue
    [ -z "${rma_extra:-}" ] || die "invalid resolved AOS capsule identity"
    printf '%s\n' "$rma_hash" | grep -Eq '^[0-9a-f]{64}$' \
      || die "signed AOS distribution has no trusted identity for '$rma_name'"
    if ! load_capsule_record "$rma_principal" "$rma_name"; then
      if [ "$CAPSULE_RECORD_FOUND" -eq 1 ]; then
        die "AOS capsule dependency '$rma_name' for $rma_principal has a malformed identity"
      fi
      continue
    fi
    [ -n "$CAPSULE_SOURCE" ] \
      || die "AOS capsule dependency '$rma_name' for $rma_principal has no registry source"
    [ "$CAPSULE_HASH" = "$rma_hash" ] && continue
    aos_identity_matches_release_or_managed "$rma_name" "$CAPSULE_HASH" "$rma_hash" \
      || die "AOS capsule dependency '$rma_name' for $rma_principal differs from the signed operator distribution"
    rma_artifact="$rma_release/capsules/$rma_name.capsule"
    [ -f "$rma_artifact" ] && [ ! -L "$rma_artifact" ] \
      || die "signed AOS distribution has no trusted capsule '$rma_name'"
    rma_release_hash=$(release_capsule_wasm_blake3 "$rma_artifact" "$rma_name")
    [ "$rma_release_hash" = "$rma_hash" ] \
      || die "signed AOS distribution capsule '$rma_name' does not resolve to the active release"
    say "Updating managed AOS capsule '$rma_name' for $rma_principal to the signed operator distribution..."
    # Note the update before apply returns. on_signal exits, so a note after
    # the child would miss an apply that already changed the capsule. A
    # nonzero return drops the note. A zero return whose installed identity
    # is not the signed release drops it too, before that mismatch is reported.
    note_retained_aos_update "$rma_principal" "$rma_name"
    rma_apply_status=0
    if [ "$ASSUME_YES" -eq 1 ]; then
      aos --principal "$rma_principal" distro apply --yes --capsule "$rma_name" </dev/null \
        || rma_apply_status=$?
    elif [ -r /dev/tty ]; then
      aos --principal "$rma_principal" distro apply --yes --capsule "$rma_name" </dev/tty \
        || rma_apply_status=$?
    else
      aos --principal "$rma_principal" distro apply --yes --capsule "$rma_name" \
        || rma_apply_status=$?
    fi
    if [ "$rma_apply_status" -ne 0 ]; then
      forget_retained_aos_updates "$rma_principal" "$rma_name"
      die "could not update managed AOS capsule '$rma_name' for $rma_principal to the signed operator distribution"
    fi
    if ! load_capsule_record "$rma_principal" "$rma_name"; then
      forget_retained_aos_updates "$rma_principal" "$rma_name"
      die "updated AOS capsule '$rma_name' has no readable identity for $rma_principal"
    fi
    if [ -z "$CAPSULE_SOURCE" ] || [ "$CAPSULE_HASH" != "$rma_hash" ]; then
      forget_retained_aos_updates "$rma_principal" "$rma_name"
      die "updated AOS capsule '$rma_name' for $rma_principal does not match the signed operator distribution"
    fi
  done < "$RESOLVED_AOS_IDENTITIES"
}

bind_native_hook_adapter() {
  nh_principal=$1
  # Older signed packs do not declare the native hook adapter at all.
  nh_declared=0
  grep -q '^aos-hook-adapter-oracle ' "$RESOLVED_AOS_IDENTITIES" || nh_declared=$?
  case "$nh_declared" in
    0) ;;
    1) return 0 ;;
    *) die "could not read resolved Oracle hook adapter identities" ;;
  esac
  nh_hash=$(binding_hash "$RESOLVED_AOS_IDENTITIES" aos-hook-adapter-oracle) \
    || die "signed operator distribution has no Oracle hook adapter identity"
  # Registry identity, not an installer-derived UUID, authorizes policy replies.
  # A newly granted principal can still be warming when installation reaches here.
  nh_attempt=0
  while :; do
    load_capsule_record "$nh_principal" aos-hook-adapter-oracle \
      || die "Oracle hook adapter has no readable identity for $nh_principal"
    [ "$CAPSULE_HASH" = "$nh_hash" ] \
      || die "Oracle hook adapter differs from the signed operator distribution"
    if printf '%s\n' "$CAPSULE_SOURCE" \
      | grep -Eq '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
    then
      break
    fi
    [ "$CAPSULE_SOURCE" = unloaded ] \
      || die "Oracle hook adapter has an invalid registry source for $nh_principal"
    nh_attempt=$((nh_attempt + 1))
    [ "$nh_attempt" -lt 10 ] \
      || die "Oracle hook adapter did not load for $nh_principal; retry installation"
    sleep 1
  done
  aos --principal default capsule config aos-mcp --agent "$nh_principal" \
    --set "AOS_ORACLE_ADAPTER_SOURCE_ID=$CAPSULE_SOURCE" >/dev/null
}

install_pack() {
  host=$1
  principal=$(principal_for "$host")
  capture_receipt_rollback_state "$host"
  stage_pack "$host"
  stage=$STAGED_PACK
  validate_pack "$host" "$principal" "$stage/Pack.toml"
  load_previous_bindings "$host" "$principal"
  OBSOLETE_BINDINGS="$WORK/obsolete-$host.bindings"
  : > "$OBSOLETE_BINDINGS"
  resolve_aos_capsules "$principal"
  ensure_principal "$host" "$principal"
  reconcile_managed_aos_capsules "$principal"

  for capsule in $(capsules_for "$host"); do
    expected_hash=$(binding_hash "$CURRENT_PACK_BINDINGS" "$capsule") \
      || die "signed pack has no managed hash for $capsule"
    previous_hash=$(binding_hash "$PREVIOUS_BINDINGS" "$capsule" 2>/dev/null || true)
    install_current=1
    if load_capsule_record "$principal" "$capsule"; then
      if [ -n "$previous_hash" ] && [ "$CAPSULE_HASH" != "$previous_hash" ]; then
        install_current=0
        say "Preserving locally superseded capsule '$capsule' for $principal."
      elif [ -z "$previous_hash" ] && [ "$CAPSULE_HASH" != "$expected_hash" ]; then
        install_current=0
        say "Preserving pre-existing capsule '$capsule' for $principal."
      elif [ -z "$previous_hash" ] && [ "$CAPSULE_HASH" = "$expected_hash" ]; then
        install_current=0
      fi
    fi

    if [ "$install_current" -eq 1 ]; then
      if [ "$ASSUME_YES" -eq 1 ]; then
        aos --principal "$principal" capsule install "$stage/$capsule.capsule" </dev/null
      elif [ -r /dev/tty ]; then
        aos --principal "$principal" capsule install "$stage/$capsule.capsule" </dev/tty
      else
        aos --principal "$principal" capsule install "$stage/$capsule.capsule"
      fi
      load_capsule_record "$principal" "$capsule" \
        || die "installed capsule '$capsule' has no readable identity"
      [ "$CAPSULE_HASH" = "$expected_hash" ] \
        || die "installed capsule '$capsule' does not match its signed pack identity"
    fi
  done

  set -- aos --principal default agent modify "$principal"
  for capsule in $(capsules_for "$host"); do
    set -- "$@" --add-capsule "$capsule"
  done
  while read -r capsule; do
    [ -n "$capsule" ] || continue
    set -- "$@" --add-capsule "$capsule"
  done < "$RESOLVED_AOS_CAPSULES"
  "$@" >/dev/null

  while read -r capsule expected_hash capsule_extra; do
    [ -n "$capsule" ] || continue
    [ -z "${capsule_extra:-}" ] || die "invalid resolved AOS capsule identity"
    load_capsule_record "$principal" "$capsule" \
      || die "AOS capsule grant '$capsule' has no readable identity for $principal"
    [ -n "$CAPSULE_SOURCE" ] \
      && [ "$CAPSULE_HASH" = "$expected_hash" ] \
      || die "AOS capsule grant '$capsule' for $principal differs from the signed operator distribution"
  done < "$RESOLVED_AOS_IDENTITIES"

  bind_native_hook_adapter "$principal"

  while read -r previous_name previous_hash previous_extra; do
    [ -n "$previous_name" ] || continue
    [ -z "${previous_extra:-}" ] || die "invalid previous ownership state"
    if ! binding_hash "$CURRENT_PACK_BINDINGS" "$previous_name" >/dev/null 2>&1 \
      && ! grep -Fqx "$previous_name" "$RESOLVED_AOS_CAPSULES"
    then
      append_binding "$OBSOLETE_BINDINGS" "$previous_name" "$previous_hash"
    fi
  done < "$PREVIOUS_BINDINGS"
  say "✓ $host oracle integration ready as $principal"
}

reconcile_obsolete_bindings() {
  ro_principal=$1
  ro_removals="$WORK/removals-${ro_principal}.txt"
  : > "$ro_removals"
  while read -r ro_name ro_hash ro_extra; do
    [ -n "$ro_name" ] || continue
    [ -z "${ro_extra:-}" ] || die "invalid obsolete ownership state"
    if ! load_capsule_record "$ro_principal" "$ro_name"; then
      printf '%s\n' "$ro_name" >> "$ro_removals"
    elif [ "$CAPSULE_HASH" = "$ro_hash" ]; then
      printf '%s\n' "$ro_name" >> "$ro_removals"
    else
      say "Preserving locally superseded capsule '$ro_name' for $ro_principal."
    fi
  done < "$OBSOLETE_BINDINGS"

  [ -s "$ro_removals" ] || return 0
  while IFS= read -r ro_name; do
    [ -n "$ro_name" ] || continue
    if ! load_capsule_record "$ro_principal" "$ro_name" \
      && [ "$CAPSULE_RECORD_FOUND" -eq 1 ]
    then
      die "obsolete AOS capsule '$ro_name' for $ro_principal has a malformed identity"
    fi
  done < "$ro_removals"
  set -- aos --principal default agent modify "$ro_principal"
  while IFS= read -r ro_name; do
    set -- "$@" --remove-capsule "$ro_name"
  done < "$ro_removals"
  "$@" >/dev/null
  say "✓ obsolete Oracle capsule bindings reconciled for $ro_principal"
}

claude_plugin_reusable() {
  cpr_root=$1
  have python3 || return 1
  claude plugin list --json > "$WORK/claude-plugins.json" 2>/dev/null || return 1
  claude plugin marketplace list --json > "$WORK/claude-marketplaces.json" 2>/dev/null || return 1
  python3 - "$WORK/claude-plugins.json" "$WORK/claude-marketplaces.json" "$cpr_root" <<'PY'
import hashlib
import json
import os
import stat
import sys

plugins_file, marketplaces_file, root = sys.argv[1:]
source = os.path.join(root, "plugins", "claude")

def files(path):
    if not os.path.isabs(path) or not os.path.isdir(path) or os.path.islink(path):
        raise ValueError("invalid plugin directory")
    result = {"./": stat.S_IMODE(os.lstat(path).st_mode)}
    for current, dirs, names in os.walk(path, followlinks=False):
        for name in dirs + names:
            entry = os.path.join(current, name)
            mode = os.lstat(entry).st_mode
            if stat.S_ISDIR(mode):
                result[os.path.relpath(entry, path) + "/"] = stat.S_IMODE(mode)
            elif stat.S_ISREG(mode):
                digest = hashlib.sha256()
                with open(entry, "rb") as stream:
                    for chunk in iter(lambda: stream.read(1024 * 1024), b""):
                        digest.update(chunk)
                result[os.path.relpath(entry, path)] = (stat.S_IMODE(mode), digest.digest())
            else:
                raise ValueError("plugin tree contains a link or special file")
    return result

try:
    with open(plugins_file) as stream:
        plugins = json.load(stream)
    with open(marketplaces_file) as stream:
        marketplaces = json.load(stream)
    if not isinstance(plugins, list) or not isinstance(marketplaces, list):
        raise ValueError("unrecognized Claude plugin listing")
    matches = [entry for entry in plugins if isinstance(entry, dict)
               and entry.get("id") == "unicity-aos@unicity-aos-oracles"]
    markets = [entry for entry in marketplaces if isinstance(entry, dict)
               and entry.get("name") == "unicity-aos-oracles"]
    if len(matches) != 1 or len(markets) != 1:
        raise ValueError("Claude plugin registration missing or ambiguous")
    plugin, market = matches[0], markets[0]
    installed = plugin.get("installPath")
    if not (plugin.get("scope") == "user" and plugin.get("enabled") is True
            and plugin.get("readFromFolder") == source
            and isinstance(installed, str) and installed != source
            and market.get("source") == "directory"
            and market.get("path") == root
            and market.get("installLocation") == root
            and files(source) == files(installed)):
        raise ValueError("Claude plugin registration has drifted")
except (OSError, ValueError, TypeError, json.JSONDecodeError):
    sys.exit(1)
PY
}

install_plugin() {
  host=$1
  plugin_root="$AOS_HOME_DIR/extensions/oracles/plugins/$ORACLES_VERSION"
  case "$host" in
    claude)
      have claude || die "Claude Code is not installed"
      if claude_plugin_reusable "$plugin_root"; then
        say "Using verified existing Claude marketplace plugin."
      else
        claude plugin marketplace remove unicity-aos-oracles >/dev/null 2>&1 || true
        claude plugin marketplace add "$plugin_root" >/dev/null
        claude plugin install unicity-aos@unicity-aos-oracles >/dev/null
      fi
      ;;
    codex)
      have codex || die "Codex is not installed"
      if codex plugin marketplace list 2>/dev/null \
        | awk '$1 == "unicity-aos-oracles" { found = 1 } END { exit !found }'
      then
        codex plugin marketplace remove unicity-aos-oracles >/dev/null 2>&1 || true
        codex plugin marketplace add "$plugin_root" >/dev/null
      else
        codex plugin marketplace add "$plugin_root" >/dev/null
      fi
      codex plugin add unicity-aos@unicity-aos-oracles >/dev/null
      ;;
    grok)
      have grok || die "Grok Build is not installed"
      grok plugin install "$plugin_root/plugins/grok" --trust >/dev/null
      ;;
  esac
  # Host registration and pack provisioning are different transitions. In
  # plugins-only mode the pack is deliberately provisioned on the next launch.
  # Record registration only after the host command succeeds, without claiming
  # that an already-running host has loaded the new plugin.
  registration_root="$AOS_HOME_DIR/extensions/oracles/$host"
  ensure_contained_directory "$registration_root" "plugin registration root"
  registration="$registration_root/PluginRegistration.toml"
  [ ! -L "$registration" ] || die "plugin registration is a symlink"
  [ ! -e "$registration" ] || [ -f "$registration" ] || die "plugin registration is not regular"
  registration_stage=$(mktemp "$registration_root/.registration.XXXXXX")
  {
    printf 'schema-version = 1\n'
    printf 'oracle-version = "%s"\n' "$ORACLES_VERSION"
    printf 'host = "%s"\n' "$host"
    printf 'source = "%s"\n' "$ASSET_SOURCE"
    printf 'plugin-snapshot = "../../../plugins/%s"\n' "$ORACLES_VERSION"
    printf 'plugin-blake3 = "%s"\n' "$PLUGIN_BLAKE3"
  } > "$registration_stage"
  chmod 600 "$registration_stage"
  ensure_contained_directory "$registration_root" "plugin registration root"
  mv -f "$registration_stage" "$registration"
  mark_host_committed "$host"
  say "✓ $host marketplace plugin installed"
}

write_receipt() {
  host=$1
  principal=$2
  pack_stage=$3
  receipt_root="$AOS_HOME_DIR/extensions/oracles/$host"
  releases="$receipt_root/releases"
  destination="$releases/$ORACLES_VERSION"
  stage="$receipt_root/.receipt-${ORACLES_VERSION}.$$"
  RECEIPT_STAGE=$stage
  verify_receipt_commit_paths "$host"
  mkdir "$stage"
  cp "$pack_stage/Pack.toml" "$stage/Pack.lock"
  write_managed_capsules "$CURRENT_PACK_BINDINGS" "$stage/ManagedCapsules.toml"
  cp "$RELEASE_STAGE/BLAKE3SUMS.txt" "$stage/BLAKE3SUMS.txt"
  cp "$RELEASE_STAGE/runtime-compatibility.toml" "$stage/runtime-compatibility.toml"
  for bundle in \
    "$pack_stage/Pack.toml.sigstore.json" \
    "$pack_stage"/*.capsule.sigstore.json \
    "$RELEASE_STAGE/BLAKE3SUMS.txt.sigstore.json" \
    "$RELEASE_STAGE/runtime-compatibility.toml.sigstore.json" \
    "$RELEASE_STAGE/aos-oracle-plugins.tar.gz.sigstore.json"
  do
    [ -f "$bundle" ] || continue
    cp "$bundle" "$stage/$(basename "$bundle")"
  done
  {
    printf 'schema-version = 1\n'
    printf 'oracle-version = "%s"\n' "$ORACLES_VERSION"
    printf 'host = "%s"\n' "$host"
    printf 'principal = "%s"\n' "$principal"
    printf 'source = "%s"\n' "$ASSET_SOURCE"
    printf 'plugin-snapshot = "../../../plugins/%s"\n' "$ORACLES_VERSION"
    printf 'plugin-blake3 = "%s"\n' "$PLUGIN_BLAKE3"
  } > "$stage/Receipt.toml"
  chmod 700 "$stage"
  find "$stage" -type f -exec chmod 600 {} \;
  if [ -e "$destination" ]; then
    if find "$destination" ! -type f ! -type d -print -quit | grep . >/dev/null; then
      die "installed $host receipt $ORACLES_VERSION contains a link or special entry"
    fi
    if installed_tree_matches "$stage" "$destination"; then
      say "Using verified existing $host Oracle receipt $ORACLES_VERSION." >&2
      rm -rf "$stage"
    else
      backup="$destination.rollback.$$"
      [ ! -e "$backup" ] && [ ! -L "$backup" ] \
        || die "stale Oracle receipt repair state exists"
      mv "$destination" "$backup" || die "could not stage Oracle receipt repair"
      if ! mv "$stage" "$destination"; then
        mv "$backup" "$destination" || die "could not restore Oracle receipt after repair failure"
        die "could not repair the Oracle receipt"
      fi
      rm -rf "$backup"
      say "Repaired $host Oracle receipt $ORACLES_VERSION." >&2
    fi
  else
    verify_receipt_commit_paths "$host"
    mv "$stage" "$destination" || die "could not commit the $host oracle receipt"
    NEW_RECEIPT=$destination
  fi
  RECEIPT_STAGE=""

  verify_receipt_commit_paths "$host"
  atomic_symlink "releases/$ORACLES_VERSION" "$receipt_root/current"
  verify_receipt_commit_paths "$host"
  atomic_symlink current/Pack.lock "$receipt_root/Pack.lock" 1
  if [ -f "$destination/Pack.toml.sigstore.json" ]; then
    atomic_symlink current/Pack.toml.sigstore.json \
      "$receipt_root/Pack.lock.sigstore.json" 1
  else
    rm -f "$receipt_root/Pack.lock.sigstore.json"
  fi
  mark_receipt_committed "$host"
  NEW_RECEIPT=""
  say "✓ $host oracle pack $ORACLES_VERSION committed"
}

if [ "$CHECK_ONLY" -eq 1 ]; then
  WORK=${WORK:-$(mktemp -d 2>/dev/null || mktemp -d -t aos-oracles)}
  RELEASE_STAGE="$WORK/release"
  mkdir "$RELEASE_STAGE"
  ensure_cosign
  download_verified BLAKE3SUMS.txt "$RELEASE_STAGE/BLAKE3SUMS.txt"
  download_verified runtime-compatibility.toml "$RELEASE_STAGE/runtime-compatibility.toml"
  validate_checksum_manifest "$RELEASE_STAGE/BLAKE3SUMS.txt"
  validate_runtime_compatibility_document "$RELEASE_STAGE/runtime-compatibility.toml"
  PLUGIN_BLAKE3=$(expected_blake3 aos-oracle-plugins.tar.gz) \
    || die "signed release has no plugin archive"
  if [ "$JSON_OUTPUT" -eq 1 ]; then
    printf '{"schema_version":1,"kind":"oracle","version":"%s","plugin_blake3":"%s","verification":"metadata"}\n' \
      "$ORACLES_VERSION" "$PLUGIN_BLAKE3" >&3
  else
    printf 'Oracle %s signed release metadata verified; no installation performed.\n' "$ORACLES_VERSION"
  fi
  exit 0
fi

ensure_b3sum
hosts=$(select_hosts)
if [ -e "$AOS_HOME_DIR" ]; then
  AOS_HOME_EXISTED=1
fi
INSTALL_TRANSACTION_ACTIVE=1
ensure_install_destinations "$hosts"
acquire_install_lock
if ! validate_oracle_activation "$hosts"; then
  # No receipt rollback state has been captured during this preflight.
  INSTALL_TRANSACTION_ACTIVE=0
  exit 1
fi
stage_release_metadata
export_protected_assets
ensure_aos
if [ "$PLUGINS_ONLY" -eq 1 ]; then
  prepare_plugin_snapshot
  activate_plugin_snapshot
  for host in $hosts; do
    install_plugin "$host"
    mark_host_committed "$host"
  done
  say "Unicity AOS plugin installation complete. Start a new host session to provision its oracle pack."
  exit 0
fi
for host in $hosts; do
  install_pack "$host"
  prepare_plugin_snapshot
  activate_plugin_snapshot
  if [ "$SKIP_HOST_PLUGIN" -eq 0 ]; then
    install_plugin "$host"
  fi
  reconcile_obsolete_bindings "$(principal_for "$host")"
  write_receipt "$host" "$(principal_for "$host")" "$STAGED_PACK"
done

restore_runtime_state
if [ -n "$RESULT_FILE" ]; then
  set --
  for host in $hosts; do
    set -- "$@" "$host" "$(principal_for "$host")"
  done
  python3 - "$RESULT_FILE" "$@" <<'PY'
import json, os, sys, tempfile
pairs = sys.argv[2:]
result = {"schema": "aos-oracle-provisioning.v1", "hosts": [
    {"host": host, "principal": principal}
    for host, principal in zip(pairs[::2], pairs[1::2])
]}
encoded = json.dumps(result) + "\n"
destination = sys.argv[1]
fd, staged = tempfile.mkstemp(prefix=".oracle-result-", dir=os.path.dirname(destination))
try:
    with os.fdopen(fd, "w") as output:
        output.write(encoded)
        output.flush()
        os.fsync(output.fileno())
    # Publish complete bytes without replacing any existing file or symlink.
    os.link(staged, destination)
finally:
    os.unlink(staged)
PY
fi
say "Unicity AOS oracle installation complete. Start a new host session to load the plugin."
