#!/bin/sh
# TCU lock-screen auto-unlock installer. Opt-in, admin only.
#
#   tcu-lockscreen.sh [--dry-run] install | uninstall | status
#
# install    copies TCULockScreen.bundle into /Library/Security/SecurityAgentPlugins, records the driver's
#            cdhash and broker socket in /Library/Application Support/TCU/driver.plist, backs up the
#            system.login.screensaver rule byte-for-byte, adds the right com.othermouse.lockscreen.allow
#            (mechanism TCULockScreen:allow, tries 1) and rewrites the screensaver rule to
#            "com.othermouse.lockscreen.allow OR <the stock delegate>" (k-of-n 1). The password path is never removed.
# uninstall  writes the backup back unchanged (or the stock use-login-window-ui rule when there is no usable
#            backup), removes the right, the plug-in, driver.plist and the socket directory.
# status     prints "installed" or "not installed"; needs no root.
# --dry-run  reads the current rule, prints every command that would change the system and the rule it would
#            write, and changes nothing.
#
# Recovery without this script: Resources/lockscreen/TESTING.md, "Recovery".
set -eu

DRY=0
if [ "${1:-}" = "--dry-run" ]; then DRY=1; shift; fi
VERB=${1:-}

RULE=system.login.screensaver
ALLOW=com.othermouse.lockscreen.allow
STOCK_DELEGATE=use-login-window-ui

HERE=$(cd "$(dirname "$0")" && pwd)
APP=$(cd "$HERE/../../.." && pwd)   # …/Other Mouse.app when run from the app bundle
BUNDLE_SRC="$HERE/../TCULockScreen.bundle"

# Test hooks, honored only for a non-root caller: a root run always uses the real paths and /usr/bin/security.
if [ "$(id -u)" -ne 0 ] && [ -n "${TCU_LS_TEST_ROOT:-}" ]; then
  TEST=1
  ROOT=$TCU_LS_TEST_ROOT
  SECURITY=${TCU_LS_SECURITY:?TCU_LS_SECURITY must name a fake security tool}
  BUNDLE_SRC=${TCU_LS_BUNDLE:-$BUNDLE_SRC}
  OWN=""
else
  TEST=0
  ROOT=""
  SECURITY=/usr/bin/security
  OWN="-o root -g wheel"
fi
PLUGIN="$ROOT/Library/Security/SecurityAgentPlugins/TCULockScreen.bundle"
SUPPORT="$ROOT/Library/Application Support/TCU"
BACKUP="$SUPPORT/screensaver-rule.backup.plist"
CONFIG="$SUPPORT/driver.plist"
RUNDIR="$SUPPORT/run"
SOCKET="$RUNDIR/lockscreen.sock"

TMP=$(mktemp -d "${TMPDIR:-/tmp}/tcu-lockscreen.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

say() { printf '%s\n' "$*"; }
die() { printf 'tcu-lockscreen: %s\n' "$*" >&2; exit 1; }

# Print a command the way a shell would read it.
show() {
  out='[dry-run]'
  for a in "$@"; do
    case $a in *[[:space:]]* | '') out="$out '$a'" ;; *) out="$out $a" ;; esac
  done
  printf '%s' "$out"
}
run() { if [ $DRY = 1 ]; then show "$@"; printf '\n'; else "$@"; fi; }
# run_stdin FILE CMD…
run_stdin() {
  f=$1; shift
  if [ $DRY = 1 ]; then show "$@"; printf " < '%s'\n" "$f"; else "$@" < "$f"; fi
}

need_root() {
  [ $DRY = 1 ] || [ $TEST = 1 ] || [ "$(id -u)" -eq 0 ] || die "$VERB must run as root (TCUClient lockscreen $VERB asks for an administrator password)"
}

# Reading the authorization database is unprivileged and changes nothing, so it also happens in dry-run.
read_rule() { "$SECURITY" authorizationdb read "$1" 2>/dev/null; }
references_ours() { plutil -extract rule json -o - "$1" 2>/dev/null | grep -q "\"$ALLOW\""; }

# The only shape we rewrite: class rule, one delegate, no k-of-n, no mechanisms (stock on macOS 14–26).
# Anything else was customised by someone else (MDM, another plug-in) and is left alone.
check_stock_shape() {
  [ "$(plutil -extract class raw -o - "$1" 2>/dev/null)" = rule ] || die "$RULE is not a class 'rule' right; refusing to modify a customised rule"
  plutil -extract rule json -o - "$1" 2>/dev/null | grep -Eq '^\["[^",]+"\]$' || die "$RULE does not have exactly one delegate; refusing to modify a customised rule"
  if plutil -extract k-of-n raw -o - "$1" >/dev/null 2>&1 || plutil -extract mechanisms raw -o - "$1" >/dev/null 2>&1; then
    die "$RULE has k-of-n or mechanisms; refusing to modify a customised rule"
  fi
}

# $1 current rule → $2 rule with our right as the first of two alternatives.
rewrite_rule() {
  delegate=$(plutil -extract rule.0 raw -o - "$1")
  cp "$1" "$2"
  for k in created modified version; do plutil -remove "$k" "$2" >/dev/null 2>&1 || true; done
  plutil -replace rule -json "[\"$ALLOW\",\"$delegate\"]" "$2"
  plutil -replace k-of-n -integer 1 "$2"
  plutil -replace comment -string "Other Mouse lock-screen auto-unlock is installed: $ALLOW (an Other Mouse unlock attempt during an active agent turn) or $delegate (the password). Undo with tcu-lockscreen.sh uninstall; the original rule is in $BACKUP." "$2"
}

driver_cdhash() {
  if [ $TEST = 1 ]; then printf '%s' "${TCU_LS_CDHASH:?}"; return; fi
  codesign -dvvv "$APP" 2>&1 | sed -n 's/^CDHash=//p'
}

case $VERB in
install)
  need_root
  [ -d "$BUNDLE_SRC" ] || die "plug-in not found at $BUNDLE_SRC (run from Other Mouse.app/Contents/Resources/lockscreen)"
  if [ $TEST = 0 ]; then
    codesign --verify --strict "$BUNDLE_SRC" || die "the plug-in's code signature is invalid"
    codesign --verify --strict "$APP" || die "Other Mouse.app's code signature is invalid"
  fi
  CDHASH=$(driver_cdhash)
  printf '%s' "$CDHASH" | grep -Eq '^[0-9a-f]{40}([0-9a-f]{24})?$' || die "could not read Other Mouse.app's cdhash"

  read_rule "$RULE" > "$TMP/current.plist" || die "cannot read $RULE"
  if references_ours "$TMP/current.plist"; then
    ALREADY=1
    [ -f "$BACKUP" ] || die "$RULE already references $ALLOW but $BACKUP is missing; run uninstall first"
  else
    ALREADY=0
    check_stock_shape "$TMP/current.plist"
    rewrite_rule "$TMP/current.plist" "$TMP/new.plist"
  fi

  printf '<plist version="1.0"><dict/></plist>' > "$TMP/driver.plist"
  plutil -replace cdhash -string "$CDHASH" "$TMP/driver.plist"
  plutil -replace socketPath -string "$SOCKET" "$TMP/driver.plist"
  plutil -replace app -string "$APP" "$TMP/driver.plist"

  # Plug-in and config first, then the right, then (last) the rule that references the right.
  run install -d -m 0755 $OWN "$SUPPORT"
  run install -d -m 1733 $OWN "$RUNDIR"
  run rm -rf "$PLUGIN"
  run mkdir -p "$(dirname "$PLUGIN")"
  run ditto "$BUNDLE_SRC" "$PLUGIN"
  [ $TEST = 1 ] || run chown -R root:wheel "$PLUGIN"
  run chmod -R go-w "$PLUGIN"
  run install -m 0644 $OWN "$TMP/driver.plist" "$CONFIG"
  [ $ALREADY = 1 ] || run install -m 0644 $OWN "$TMP/current.plist" "$BACKUP"
  run_stdin "$HERE/allow-right.plist" "$SECURITY" authorizationdb write "$ALLOW"
  [ $ALREADY = 1 ] || run_stdin "$TMP/new.plist" "$SECURITY" authorizationdb write "$RULE"

  if [ $DRY = 1 ]; then
    say "[dry-run] driver.plist would be:"; cat "$TMP/driver.plist"; echo
    say "[dry-run] $ALLOW would be:"; cat "$HERE/allow-right.plist"
    if [ $ALREADY = 1 ]; then say "[dry-run] $RULE already references $ALLOW and stays as it is."
    else say "[dry-run] $RULE would become:"; cat "$TMP/new.plist"; fi
    exit 0
  fi
  read_rule "$RULE" > "$TMP/check.plist" && references_ours "$TMP/check.plist" || die "$RULE was not updated; run uninstall to clean up"
  say "Installed. The screen can be unlocked automatically only during an active agent turn with a session, and"
  say "any physical key or mouse input pauses it. Restart Other Mouse (quit it from the menu bar) so it picks this up."
  ;;

uninstall)
  need_root
  read_rule "$RULE" > "$TMP/current.plist" || die "cannot read $RULE"
  if references_ours "$TMP/current.plist"; then
    if [ -f "$BACKUP" ] && ! references_ours "$BACKUP"; then
      run_stdin "$BACKUP" "$SECURITY" authorizationdb write "$RULE"
    else
      say "No usable backup; writing the stock rule ($STOCK_DELEGATE)."
      run "$SECURITY" authorizationdb write "$RULE" "$STOCK_DELEGATE"
    fi
  else
    say "$RULE does not reference $ALLOW; leaving it unchanged."
  fi
  if read_rule "$ALLOW" >/dev/null; then run "$SECURITY" authorizationdb remove "$ALLOW"; fi
  run rm -rf "$PLUGIN" "$CONFIG" "$RUNDIR"
  if [ $DRY = 0 ]; then
    read_rule "$RULE" > "$TMP/check.plist" || die "cannot read $RULE back"
    ! references_ours "$TMP/check.plist" || die "$RULE still references $ALLOW; restore it by hand (TESTING.md, Recovery)"
    say "Stock screen-unlock behavior restored"
  else
    say "[dry-run] nothing was changed"
  fi
  ;;

status)
  if read_rule "$RULE" > "$TMP/current.plist" && references_ours "$TMP/current.plist"; then RULE_OURS=1; else RULE_OURS=0; fi
  if [ -d "$PLUGIN" ] && [ -f "$CONFIG" ] && [ $RULE_OURS = 1 ]; then
    say "installed"
  else
    if [ -d "$PLUGIN" ] || [ -f "$CONFIG" ] || [ $RULE_OURS = 1 ]; then
      printf 'tcu-lockscreen: partially installed; run uninstall\n' >&2
    fi
    say "not installed"
  fi
  ;;

*)
  printf 'usage: %s [--dry-run] install|uninstall|status\n' "$0" >&2
  exit 2
  ;;
esac
