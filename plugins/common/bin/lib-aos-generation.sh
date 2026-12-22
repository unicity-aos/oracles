#!/bin/sh
# Oracle pack generation visible to this plugin. This is not the AOS daemon
# generation: a missing or invalid receipt is a fresh install, not a stale one.
# shellcheck shell=sh

# Return 0 when $1 is strictly older than $2. Same key as
# validate_oracle_activation: a release candidate is older than the stable
# release of the same number. Return 1 when it is not older, and 2 when either
# version is not a committed Oracle version.
aos_oracle_version_older() {
  awk -v left="$1" -v right="$2" '
    function parse(value, out,    rc, core, parts, stable) {
      if (value !~ /^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-rc\.[1-9][0-9]*)?$/)
        return 0
      stable = 1
      rc = 0
      core = value
      if (index(value, "-rc.") > 0) {
        stable = 0
        split(value, parts, "-rc.")
        core = parts[1]
        rc = parts[2] + 0
      }
      split(core, parts, ".")
      out[1] = parts[1] + 0
      out[2] = parts[2] + 0
      out[3] = parts[3] + 0
      out[4] = stable
      out[5] = rc
      return 1
    }
    BEGIN {
      if (!parse(left, L) || !parse(right, R)) exit 2
      older = 0
      if (L[1] != R[1]) older = (L[1] < R[1])
      else if (L[2] != R[2]) older = (L[2] < R[2])
      else if (L[3] != R[3]) older = (L[3] < R[3])
      else if (L[4] != R[4]) older = (L[4] < R[4])
      else if (L[5] != R[5]) older = (L[5] < R[5])
      exit !older
    }
  '
}

# Print the committed host receipt version, or return 1 when it cannot prove
# a generation. Only a single releases/<version> symlink counts.
aos_committed_oracle_version() {
  _aos_gen_host=$1
  case "$_aos_gen_host" in
    claude|grok|codex) ;;
    *) return 1 ;;
  esac
  _aos_gen_home=${AOS_HOME_DIR:-${AOS_HOME:-$HOME/.aos}}
  _aos_gen_current="$_aos_gen_home/extensions/oracles/$_aos_gen_host/current"
  [ -L "$_aos_gen_current" ] || return 1
  _aos_gen_target=$(readlink "$_aos_gen_current") || return 1
  case "$_aos_gen_target" in
    releases/*) ;;
    *) return 1 ;;
  esac
  _aos_gen_installed=${_aos_gen_target#releases/}
  case "$_aos_gen_installed" in
    ""|*[!A-Za-z0-9._-]*) return 1 ;;
  esac
  printf '%s\n' "$_aos_gen_installed"
}

# Return 0 only when this plugin snapshot is strictly older than the committed
# receipt for the host. Callers must set ORACLE_VERSION.
aos_oracle_snapshot_is_stale() {
  _aos_gen_installed=$(aos_committed_oracle_version "$1") || return 1
  [ -n "${ORACLE_VERSION:-}" ] || return 1
  aos_oracle_version_older "$ORACLE_VERSION" "$_aos_gen_installed"
}

aos_stale_session_notice() {
  printf 'aos-up: Unicity AOS was upgraded; restart this host session\n' >&2
}

# Record one notice for this host session. A stamp that cannot be created
# safely still prints, so a bad cache path cannot hide the fence.
aos_note_stale_host_session() {
  _aos_gen_host=$1
  _aos_gen_session=$2
  case "$_aos_gen_host" in
    claude|grok|codex) ;;
    *) aos_stale_session_notice; return 0 ;;
  esac
  case "$_aos_gen_session" in
    ""|*[!A-Za-z0-9_-]*)
      aos_stale_session_notice
      return 0
      ;;
  esac
  _aos_gen_home=${AOS_HOME_DIR:-${AOS_HOME:-$HOME/.aos}}
  _aos_gen_dir="$_aos_gen_home"
  _aos_gen_ok=1
  for _aos_gen_part in cache oracles stale-notices "$_aos_gen_host"; do
    _aos_gen_dir="$_aos_gen_dir/$_aos_gen_part"
    if [ -L "$_aos_gen_dir" ]; then
      _aos_gen_ok=0
      break
    fi
  done
  _aos_gen_stamp="$_aos_gen_home/cache/oracles/stale-notices/$_aos_gen_host/$_aos_gen_session"
  if [ "$_aos_gen_ok" -eq 1 ] && [ -L "$_aos_gen_stamp" ]; then
    _aos_gen_ok=0
  fi
  if [ "$_aos_gen_ok" -eq 1 ]; then
    mkdir -p "$_aos_gen_home/cache/oracles/stale-notices/$_aos_gen_host" || _aos_gen_ok=0
  fi
  if [ "$_aos_gen_ok" -eq 1 ]; then
    chmod 700 "$_aos_gen_home/cache/oracles/stale-notices" \
      "$_aos_gen_home/cache/oracles/stale-notices/$_aos_gen_host" 2>/dev/null || true
    if mkdir "$_aos_gen_stamp" 2>/dev/null; then
      aos_stale_session_notice
    fi
    return 0
  fi
  aos_stale_session_notice
  return 0
}

# The native wrapper treats empty stdout as a failed policy check and denies
# the action. A stale hook instead returns this no-objection reply. Direct
# context hooks stay silent on stdout.
aos_emit_stale_hook_reply() {
  [ "${AOS_HOOK_OUTPUT_FORMAT:-}" = json ] || return 0
  case "$1" in
    ""|*[!A-Za-z0-9_-]*) return 0 ;;
  esac
  printf '{"schema_version":1,"event":"%s","decision":{"skip":false},"context":null}\n' "$1"
}

# MCP and other non-hook startup. The caller sets AOS_SNAPSHOT_STALE before
# resolving aos. Each startup process prints the notice; hooks stamp once.
aos_refuse_stale_startup() {
  [ "${AOS_SNAPSHOT_STALE:-0}" -eq 1 ] || return 0
  aos_stale_session_notice
  return 1
}
