#!/bin/bash
# scripts/no-secrets.sh — W0-5: the secret-leak fence.
#
# Reads a sentinel value on STDIN (never argv — argv is visible in `ps` and
# in shell history) and greps for it, as a fixed string, binary-safe, across
# every surface a leaked credential could land on.
#
# Usage:
#   echo "$SENTINEL" | scripts/no-secrets.sh                # scan
#   echo "$SENTINEL" | scripts/no-secrets.sh --decoy         # plant + scan (expect exit 1)
#   scripts/no-secrets.sh --self-check                       # surface-visibility probe
#   sudo bash -c 'echo "$SENTINEL" | scripts/no-secrets.sh'   # full scan incl. root surfaces
#
# Exit-code contract:
#   0 = full (root) scan ran and found nothing.
#   1 = a hit was found, OR a declared surface returned permission-denied
#       (this is what stops EACCES from silently reading as "nothing found").
#   2 = ran without root: only user-owned surfaces were scanned, that fact
#       is printed loudly, and this is NEVER reportable as green.
#   64 = usage error (bad args / no sentinel on stdin).
# Precedence when more than one condition applies: HIT/DENIED (1) beats the
# unprivileged/partial signal (2) beats clean (0) — a confirmed finding must
# never be buried under a mere "coverage was partial" notice.
#
# Surface tiers (declared statically — NOT discovered by probing at runtime,
# so behavior doesn't depend on incidental ACLs like this dev box's own
# `_analyticsusers` membership on /Library/Logs/DiagnosticReports):
#
#   USER tier (always scanned, no privilege required — verified empirically,
#   see report):
#     - the unified log (`log collect` + `log show`, confirmed root-free)
#     - ~/Library/Logs/DiagnosticReports/
#     - ~/Library/Containers/
#     - ~/Library/Group Containers/
#     - ~/Library/Preferences/
#     - `scutil --nc show` for each service in `scutil --nc list`
#     - $TMPDIR
#     - the repository working tree
#
#   ROOT tier (attempted ONLY when EUID==0; in an unprivileged run these are
#   not even attempted — that omission, not a caught EACCES, is what makes
#   the run "partial" and forces exit 2 rather than a probed-then-denied 1):
#     - /Library/Logs/DiagnosticReports/
#     - /Library/Preferences/com.apple.networkextension*
#     - /private/var/folders (full tree; a non-root user can only read their
#       own subtree, so anything short of root sees a silently incomplete view)
#     - /cores
#     - /Library/Application Support/<bundle>/  (sysex sink; bundle id is not
#       finalized yet — packaging lands in W3-1 — so this is a placeholder,
#       overridable via SSTP_BUNDLE_ID; the directory legitimately does not
#       exist yet on this box, which is reported as ABSENT, not DENIED)
#     - /var/root
#     - /var/db
#
# Other correctness notes worth reading before touching this file:
#   - All system tools are invoked by absolute path (/usr/bin/grep, etc.).
#     Do NOT rely on $PATH: this machine's interactive shell had `grep`/
#     `find` shadowed by ugrep/bfs shims with different exit-code and CLI
#     semantics, and a user's real login shell could just as easily have
#     GNU coreutils ahead of /usr/bin via Homebrew. A script that trusted
#     $PATH here would scan with different (and untested) tools depending
#     on who ran it.
#   - The sentinel is *never* passed as a CLI argument to any subprocess,
#     including grep: it is written to a 0600 pattern file under $WORKDIR
#     and handed to `grep -f`, so it exists only as file content read via a
#     file descriptor, never as literal argv text `ps` could sample.
#   - $WORKDIR (our own scratch state, including that pattern file) lives
#     under /private/tmp, deliberately NOT under $TMPDIR — $TMPDIR is
#     itself one of the declared surfaces (a per-user directory that is
#     also physically inside /private/var/folders, also declared), so
#     storing our own copy of the sentinel there would make the scan
#     trivially "find" itself. /private/tmp is a distinct, undeclared path
#     on modern macOS ($TMPDIR is a per-boot, per-user /var/folders/.../T/
#     path, not a symlink to /tmp), so it cannot self-contaminate.
#   - Existence is checked BEFORE grepping: BSD grep exits 2 for "No such
#     file or directory" exactly the same as it does for "Permission
#     denied" — collapsing those would report a merely-absent optional
#     surface (e.g. the not-yet-created bundle Application Support dir) as
#     a fail-closed DENIED, which is not the intent.
#   - grep's own exit code, not a separate `find`-based permission probe,
#     is what decides HIT (0) / OK (1) / DENIED (anything else) for every
#     path-shaped surface. Verified empirically against real BSD grep
#     2.6.0-FreeBSD (/usr/bin/grep on this machine): 0 on a match even if
#     an unrelated sibling directory is unreadable (fine — a HIT already
#     forces exit 1 regardless), 1 on a clean read of an empty-but-readable
#     directory, 2 on both "permission denied" and "no such path". `-l`
#     (list matching filenames only) is used instead of `-q` so a HIT's
#     detail can name which file(s) matched without ever printing the
#     matched line — which would print the secret itself.
#   - Self-check (--self-check) reuses the exact same recursive scan path,
#     not a shallow `[ -r "$path" ]` on the top-level directory, by
#     searching for a freshly generated UUID nonce that cannot legitimately
#     be present anywhere. A clean (OK) result therefore proves the whole
#     subtree was actually traversable, not just that the top directory's
#     own permission bits looked fine — a deeply nested unreadable
#     subdirectory would still surface as DENIED.
#   - --decoy plants the real stdin sentinel into two fully self-owned,
#     always-cleaned-up user-tier locations (a scratch file in the repo
#     tree, a scratch file under $TMPDIR) and then runs a completely normal
#     scan, so the CORRECT/expected result is exit 1 (matches PLAN.md's
#     "production exit 0, `--decoy` exit 1"). The unified-log leg of the
#     three-decoy demonstration this task requires (an os_log line from a
#     throwaway program) is deliberately NOT wired into this flag — it
#     needs a separately compiled helper — and is instead demonstrated
#     manually; see the implementer's report for that transcript.
#
# Observation floor (never let "0 observed" read the same as "scanned,
# clean"): the unified-log leg asserts `log show` produced more than just
# its header line, and the scutil leg records the number of configured VPN
# services it actually iterated (both are visible in the report as
# explicit counts, not folded silently into an OK/blank result).

set -u
set -o pipefail

: "${HOME:?FATAL: HOME must be set (a blank HOME would silently turn ~/Library/* into /Library/*)}"

GREP=/usr/bin/grep
LOG=/usr/bin/log
SCUTIL=/usr/sbin/scutil
MKTEMP=/usr/bin/mktemp
UUIDGEN=/usr/bin/uuidgen

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"

if [ $# -gt 1 ]; then
  echo "FATAL: too many arguments (got $#): $*" >&2
  exit 64
fi

MODE="scan"
case "${1:-}" in
  "") MODE="scan" ;;
  --self-check) MODE="self-check" ;;
  --decoy) MODE="decoy" ;;
  --help|-h)
    cat <<'USAGE'
scripts/no-secrets.sh — secret-leak fence (W0-5).

Usage:
  echo "$SENTINEL" | scripts/no-secrets.sh              # scan for $SENTINEL
  echo "$SENTINEL" | scripts/no-secrets.sh --decoy       # plant + scan (expect exit 1)
  scripts/no-secrets.sh --self-check                     # surface-visibility probe only

Never pass the sentinel as an argv argument: it would be visible in `ps`
and in shell history. Run under sudo for a full scan of root-owned
surfaces; without sudo only user-owned surfaces are scanned (exit 2).

Exit codes: 0 = clean full scan. 1 = hit found, or a declared surface was
unreadable. 2 = ran without privileges (partial scan only; never green).
USAGE
    exit 0
    ;;
  *)
    echo "FATAL: unknown argument '$1' (sentinel must come via stdin, not argv)" >&2
    exit 64
    ;;
esac

# --- scratch area: deliberately OUTSIDE every declared surface -----------
WORKDIR="$("$MKTEMP" -d /private/tmp/no-secrets.XXXXXX)" || { echo "FATAL: mktemp failed" >&2; exit 1; }
DECOY_CLEANUP_PATHS=()
# Cleanup itself must never call `exit`: on a normal/EXIT-trap firing that
# would be redundant, and on a signal-trap firing while some OTHER trap
# handler is already unwinding it risks re-entrant trap execution. Signal
# traps below call `cleanup` and THEN exit explicitly with the
# conventional 128+signum code; the EXIT trap just cleans up and lets
# whatever exit code was already in flight (from `exit "$EXIT"` at the
# bottom of this script, or from an earlier `exit 64`/`exit 1`) stand.
cleanup() {
  rm -rf "$WORKDIR" 2>/dev/null
  local p
  for p in ${DECOY_CLEANUP_PATHS[@]+"${DECOY_CLEANUP_PATHS[@]}"}; do
    [ -n "$p" ] && rm -f "$p" 2>/dev/null
  done
}
trap cleanup EXIT
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM

BUNDLE_ID="${SSTP_BUNDLE_ID:-com.example.sstpclient}"
APP_SUPPORT_DIR="/Library/Application Support/${BUNDLE_ID}"
LOG_WINDOW="${NO_SECRETS_LOG_WINDOW:-10m}"
SELFCHECK_LOG_WINDOW="${NO_SECRETS_SELFCHECK_LOG_WINDOW:-5s}"

IS_ROOT=0
[ "$(id -u)" -eq 0 ] && IS_ROOT=1

# --- pattern source ---------------------------------------------------------
PATTERN_FILE="$WORKDIR/pattern"
SENTINEL=""
if [ "$MODE" = "self-check" ]; then
  NONCE="selfcheck-$("$UUIDGEN")-$$"
  printf '%s\n' "$NONCE" > "$PATTERN_FILE"
else
  IFS= read -r SENTINEL || true
  if [ -z "$SENTINEL" ]; then
    echo "FATAL: empty sentinel on stdin (mode=$MODE). Pipe it in: echo \"\$SENTINEL\" | $0" >&2
    exit 64
  fi
  printf '%s\n' "$SENTINEL" > "$PATTERN_FILE"
fi
chmod 600 "$PATTERN_FILE"

# ---------------------------------------------------------------------------
# Result bookkeeping. TSV: TIER \t LABEL \t STATUS \t DETAIL
# STATUS in {HIT, OK, DENIED, ABSENT, SKIPPED, INFO}. INFO is a side-channel
# observation-floor count, not a pass/fail signal.
# ---------------------------------------------------------------------------
STATUS_LOG="$WORKDIR/status.tsv"
: > "$STATUS_LOG"
record() { printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" >> "$STATUS_LOG"; }

# ---------------------------------------------------------------------------
# Bounded execution. Discovered empirically while building this script (not
# hypothetical): this dev box has an smbfs Time Machine mount under
# /Volumes/.timemachine, and while verifying the "home-containers" surface
# (~/Library/Containers measured at 58G here), `lsof` itself warned it
# could not stat that smbfs filesystem, and the grep scanning
# ~/Library/Containers then sat at a perfectly constant CPU time (not
# merely slow -- *zero* additional CPU consumed) across many minutes of
# wall-clock time. A hang is worse than any exit code this script defines:
# every other failure mode here produces a clear, actionable signal (0/1/2),
# but a hang produces nothing at all, forever, and would silently wedge
# anything that shells out to this script expecting an answer (a pre-commit
# gate, CI, W3-7's diagnostics export). Every subprocess that touches a
# filesystem or talks to a system daemon is therefore run under this
# watchdog rather than invoked directly.
#
# Caveat that no userspace wrapper can fully close: a process truly stuck
# in an uninterruptible kernel wait on a dead network mount may not die
# immediately even from SIGKILL -- it can only become killable once the
# kernel's own I/O on that mount gives up or the mount is forced out. This
# bounds the WAIT (the script always regains control and reports DENIED
# rather than hanging the caller), but the killed child can rarely linger
# briefly after this function returns.
SURFACE_TIMEOUT_SECONDS="${NO_SECRETS_SURFACE_TIMEOUT_SECONDS:-600}"

run_bounded() { # seconds cmd...
  local seconds="$1"; shift
  "$@" &
  local cmd_pid=$!
  local marker="$WORKDIR/timedout.$cmd_pid"
  rm -f "$marker"
  ( sleep "$seconds"
    if kill -0 "$cmd_pid" 2>/dev/null; then
      : > "$marker"
      kill -TERM "$cmd_pid" 2>/dev/null
      sleep 5
      kill -KILL "$cmd_pid" 2>/dev/null
    fi
  ) &
  local watchdog_pid=$!
  wait "$cmd_pid" 2>/dev/null
  local rc=$?
  kill "$watchdog_pid" 2>/dev/null
  wait "$watchdog_pid" 2>/dev/null
  if [ -e "$marker" ]; then
    rm -f "$marker"
    return 124   # matches the conventional coreutils `timeout` sentinel
  fi
  return "$rc"
}

# The one function that decides HIT/OK/DENIED/ABSENT for any path-shaped
# surface (a plain file, a directory, or a file we captured command output
# into). Every surface below funnels through this so the classification
# logic exists in exactly one place.
scan_path() { # tier label path
  local tier="$1" label="$2" path="$3"
  echo "[scanning] $label ($path)..." >&2
  if [ ! -e "$path" ]; then
    record "$tier" "$label" ABSENT "$path"
    return
  fi
  local out="$WORKDIR/out.$$.$RANDOM" err="$WORKDIR/err.$$.$RANDOM"
  run_bounded "$SURFACE_TIMEOUT_SECONDS" \
    "$GREP" -a -F -r -l -f "$PATTERN_FILE" -- "$path" >"$out" 2>"$err"
  local rc=$?
  # IMPORTANT, verified by hand (not assumed): unlike `-q`, `-l` does NOT
  # short-circuit on rc when a match is found -- a Permission-denied
  # sibling elsewhere in the same tree still pushes grep's exit code to 2
  # even though $out already has a real, correct match in it (confirmed
  # with a fixture: a readable file containing the pattern plus one
  # unreadable sibling directory reliably produced rc=2 with the match
  # still printed to stdout, regardless of traversal order). So a
  # non-empty $out is checked FIRST, before rc, specifically so a
  # confirmed hit can never be downgraded to a mere "couldn't check"
  # notice just because grep ALSO tripped over an unrelated permission
  # error somewhere else in the same tree.
  if [ "$rc" -eq 124 ]; then
    record "$tier" "$label" DENIED "TIMED OUT after ${SURFACE_TIMEOUT_SECONDS}s -- possible hung mount or an exceptionally large tree; treated as unscanned, never as clean"
  elif [ -s "$out" ]; then
    local note=""
    [ "$rc" -ne 0 ] && note=" -- NOTE: grep ALSO hit rc=$rc elsewhere in this same tree: $(head -1 "$err" 2>/dev/null); the match below is still real"
    record "$tier" "$label" HIT "$(wc -l < "$out" | tr -d ' ') file(s) matched, e.g. $(head -1 "$out")$note"
  elif [ "$rc" -eq 1 ]; then
    record "$tier" "$label" OK "$path"
  else
    record "$tier" "$label" DENIED "grep rc=$rc: $(head -1 "$err" 2>/dev/null)"
  fi
}

# --- the unified log -------------------------------------------------------
scan_unified_log() {
  local tier="user" label="unified-log"
  local window
  if [ "$MODE" = "self-check" ]; then window="$SELFCHECK_LOG_WINDOW"; else window="$LOG_WINDOW"; fi
  echo "[scanning] $label (log collect --last $window; this is the slow one)..." >&2
  local archive="$WORKDIR/scan.logarchive"
  local collect_err="$WORKDIR/log_collect_err"
  run_bounded "$SURFACE_TIMEOUT_SECONDS" \
    "$LOG" collect --last "$window" --output "$archive" >/dev/null 2>"$collect_err"
  local collect_rc=$?
  if [ "$collect_rc" -eq 124 ]; then
    record "$tier" "$label" DENIED "log collect TIMED OUT after ${SURFACE_TIMEOUT_SECONDS}s"
    return
  elif [ "$collect_rc" -ne 0 ]; then
    record "$tier" "$label" DENIED "log collect (--last $window) rc=$collect_rc: $(head -1 "$collect_err" 2>/dev/null)"
    return
  fi
  local capture="$WORKDIR/log_show.txt"
  local show_err="$WORKDIR/log_show_err"
  run_bounded "$SURFACE_TIMEOUT_SECONDS" \
    "$LOG" show "$archive" >"$capture" 2>"$show_err"
  local show_rc=$?
  if [ "$show_rc" -eq 124 ]; then
    record "$tier" "$label" DENIED "log show TIMED OUT after ${SURFACE_TIMEOUT_SECONDS}s"
    return
  elif [ "$show_rc" -ne 0 ]; then
    record "$tier" "$label" DENIED "log show rc=$show_rc: $(head -1 "$show_err" 2>/dev/null)"
    return
  fi
  local lines
  lines=$(wc -l < "$capture" | tr -d ' ')
  record "$tier" "${label}-lines-observed" INFO "$lines"
  if [ "$lines" -lt 2 ]; then
    # Observation floor: header-only or empty output must not read as "clean".
    record "$tier" "$label" DENIED "observation floor not met: log archive produced only $lines line(s) (window=$window)"
    return
  fi
  scan_path "$tier" "$label" "$capture"
}

# --- scutil --nc show, once per configured VPN service ---------------------
# scutil talks to configd, not a filesystem tree, so it gets its own,
# much shorter timeout than SURFACE_TIMEOUT_SECONDS: a query that is
# normally near-instant has no business taking minutes even in the worst
# case, and there is no reason to make every other surface wait 10
# minutes behind a hung configd query.
SCUTIL_TIMEOUT_SECONDS="${NO_SECRETS_SCUTIL_TIMEOUT_SECONDS:-30}"

scan_scutil_nc() {
  local tier="user" label="scutil-nc-show"
  echo "[scanning] $label..." >&2
  local list_out="$WORKDIR/nc_list.txt"
  run_bounded "$SCUTIL_TIMEOUT_SECONDS" "$SCUTIL" --nc list >"$list_out" 2>&1
  local list_rc=$?
  if [ "$list_rc" -eq 124 ]; then
    record "$tier" "$label" DENIED "scutil --nc list TIMED OUT after ${SCUTIL_TIMEOUT_SECONDS}s"
    return
  elif [ "$list_rc" -ne 0 ]; then
    record "$tier" "$label" DENIED "scutil --nc list rc=$list_rc"
    return
  fi
  local uuids="$WORKDIR/nc_uuids.txt"
  "$GREP" -Eo '[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}' "$list_out" > "$uuids" 2>/dev/null || true
  local count=0
  local timed_out_services=0
  local capture="$WORKDIR/nc_show_all.txt"
  local show_one_rc
  : > "$capture"
  while IFS= read -r uuid; do
    [ -z "$uuid" ] && continue
    count=$((count + 1))
    {
      echo "=== service $uuid ==="
      run_bounded "$SCUTIL_TIMEOUT_SECONDS" "$SCUTIL" --nc show "$uuid" 2>&1
      show_one_rc=$?
      [ "$show_one_rc" -eq 124 ] && { echo "(TIMED OUT after ${SCUTIL_TIMEOUT_SECONDS}s)"; timed_out_services=$((timed_out_services + 1)); }
    } >> "$capture"
  done < "$uuids"
  record "$tier" "${label}-service-count" INFO "$count"
  if [ "$timed_out_services" -gt 0 ]; then
    record "$tier" "$label" DENIED "$timed_out_services of $count scutil --nc show call(s) TIMED OUT"
    return
  fi
  if [ "$count" -lt 1 ]; then
    record "$tier" "$label" OK "0 VPN services configured on this machine (nothing to iterate; not a scan defect)"
    return
  fi
  scan_path "$tier" "$label" "$capture"
}

# ---------------------------------------------------------------------------
# Decoy planting (mode=decoy only). Two of the three required decoy classes
# are self-contained enough to automate here; the third (an os_log line from
# a throwaway program) is demonstrated manually — see the implementer report.
# ---------------------------------------------------------------------------
if [ "$MODE" = "decoy" ]; then
  DECOY_REPO_FILE="$REPO_ROOT/.no-secrets-decoy-$$.tmp"
  printf 'no-secrets.sh --decoy marker: %s\n' "$SENTINEL" > "$DECOY_REPO_FILE"
  DECOY_CLEANUP_PATHS+=("$DECOY_REPO_FILE")
  echo "[decoy] planted sentinel into: $DECOY_REPO_FILE" >&2
  # Deliberately does NOT fall back to /private/tmp if $TMPDIR is unset:
  # /private/tmp is where $WORKDIR (and our own pattern file, holding the
  # raw sentinel) lives precisely because it is NOT a declared surface --
  # falling back there for the "tmpdir surface" decoy would make it
  # trivially self-contaminate instead of proving anything.
  if [ -n "${TMPDIR:-}" ]; then
    DECOY_TMPDIR_FILE="${TMPDIR%/}/no-secrets-decoy-$$.tmp"
    printf 'no-secrets.sh --decoy marker: %s\n' "$SENTINEL" > "$DECOY_TMPDIR_FILE"
    DECOY_CLEANUP_PATHS+=("$DECOY_TMPDIR_FILE")
    echo "[decoy] planted sentinel into: $DECOY_TMPDIR_FILE" >&2
  else
    echo "[decoy] \$TMPDIR is unset -- skipping the TMPDIR decoy leg" >&2
  fi
fi

# ---------------------------------------------------------------------------
# USER tier — always scanned.
# ---------------------------------------------------------------------------
scan_unified_log
scan_path user "home-diagnostic-reports" "$HOME/Library/Logs/DiagnosticReports"
scan_path user "home-containers" "$HOME/Library/Containers"
scan_path user "home-group-containers" "$HOME/Library/Group Containers"
scan_path user "home-preferences" "$HOME/Library/Preferences"
scan_scutil_nc
scan_path user "tmpdir" "${TMPDIR:-}"
scan_path user "repo-working-tree" "$REPO_ROOT"

# ---------------------------------------------------------------------------
# ROOT tier — only attempted under EUID==0. Declared statically; an
# unprivileged run does not even try these (that omission is what makes the
# run "partial" rather than "probed and denied").
# ---------------------------------------------------------------------------
ROOT_LABELS=(diagnostic-reports-system networkextension-prefs var-folders-full-tree cores app-support-bundle var-root var-db)
if [ "$IS_ROOT" -eq 1 ]; then
  scan_path root "diagnostic-reports-system" "/Library/Logs/DiagnosticReports"

  matched=0
  for f in /Library/Preferences/com.apple.networkextension*; do
    [ -e "$f" ] || continue
    matched=1
    scan_path root "networkextension-prefs:$(basename "$f")" "$f"
  done
  [ "$matched" -eq 0 ] && record root "networkextension-prefs" ABSENT "/Library/Preferences/com.apple.networkextension*"

  scan_path root "var-folders-full-tree" "/private/var/folders"
  scan_path root "cores" "/cores"
  scan_path root "app-support-bundle" "$APP_SUPPORT_DIR"
  scan_path root "var-root" "/var/root"
  scan_path root "var-db" "/var/db"
else
  for label in "${ROOT_LABELS[@]}"; do
    record root "$label" SKIPPED "requires root -- run under sudo for a full scan"
  done
fi

# ---------------------------------------------------------------------------
# Tally + report + exit code.
# ---------------------------------------------------------------------------
HIT_COUNT=$(awk -F'\t' '$3=="HIT"' "$STATUS_LOG" | wc -l | tr -d ' ')
DENIED_COUNT=$(awk -F'\t' '$3=="DENIED"' "$STATUS_LOG" | wc -l | tr -d ' ')
SKIPPED_COUNT=$(awk -F'\t' '$3=="SKIPPED"' "$STATUS_LOG" | wc -l | tr -d ' ')

if [ "$HIT_COUNT" -gt 0 ] || [ "$DENIED_COUNT" -gt 0 ]; then
  EXIT=1
  REASON="hit=$HIT_COUNT denied=$DENIED_COUNT -- a confirmed finding or an unreadable declared surface; never green"
elif [ "$IS_ROOT" -ne 1 ]; then
  EXIT=2
  REASON="ran without privileges: $SKIPPED_COUNT root-owned surface(s) were not even attempted -- PARTIAL SCAN, do not treat as clean"
else
  EXIT=0
  REASON="full scan, no hits, no denials"
fi

echo "=========================================================================="
if [ "$MODE" = "self-check" ]; then
  echo " no-secrets.sh --self-check   euid=$(id -u)  root=$([ "$IS_ROOT" -eq 1 ] && echo yes || echo no)"
else
  echo " no-secrets.sh${MODE:+ (mode=$MODE)}   euid=$(id -u)  root=$([ "$IS_ROOT" -eq 1 ] && echo yes || echo no)"
fi
echo " bundle-id placeholder: $BUNDLE_ID  (override with SSTP_BUNDLE_ID once W3-1 picks a real one)"
echo "=========================================================================="
printf '%-6s %-34s %-8s %s\n' "TIER" "SURFACE" "STATUS" "DETAIL"
while IFS=$'\t' read -r tier label status detail; do
  printf '%-6s %-34s %-8s %s\n' "$tier" "$label" "$status" "$detail"
done < "$STATUS_LOG"
echo "--------------------------------------------------------------------------"
echo "hits=$HIT_COUNT denied=$DENIED_COUNT skipped=$SKIPPED_COUNT"
if [ "$MODE" = "decoy" ]; then
  if [ "$HIT_COUNT" -gt 0 ]; then
    echo "DECOY SELF-TEST: PASSED -- planted sentinel was detected (hit=$HIT_COUNT)"
  else
    echo "DECOY SELF-TEST: ***FAILED*** -- planted sentinel was NOT detected. This is a bug in the detector."
  fi
fi
echo "RESULT: exit=$EXIT ($REASON)"

exit "$EXIT"
