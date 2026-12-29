#!/bin/bash
# Jamf Pro script. Parameter 4 is an operation, never a secret.
# Install this file as /Library/AltTabAdmin/license.sh for inventory as well.
set +x
set -u
set -o pipefail
umask 077
ulimit -c 0
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
app=/Applications/AltTab.app
bin="$app/Contents/MacOS/AltTab"
op=${4:-status}
case "$op" in
    help|version|status|activate|validate|rotate|deactivate|resume|reassign) ;;
    *) exit 2 ;;
esac
[[ $EUID == 0 ]] || exit 10
# Older AltTab versions launch the GUI for unknown flags.
[[ -x "$bin" && ! -L "$app" ]] || exit 50
[[ $(/usr/bin/plutil -extract AltTabLicenseCLISchema raw -o - "$app/Contents/Info.plist" 2>/dev/null) == 1 ]] || exit 50
/usr/bin/codesign --verify --deep --strict -R='anchor apple generic and certificate leaf[subject.OU] = QXD7GW8FHY and identifier "com.lwouis.alt-tab-macos"' "$app" 2>/dev/null || exit 51
uid=$(/usr/bin/stat -f %u /dev/console) || exit 10
[[ "$uid" =~ ^[0-9]+$ && $uid -ge 501 ]] || exit 10
run_cli() {
    /bin/launchctl asuser "$uid" /usr/bin/sudo -n -H -u "#$uid" \
        /usr/bin/env -i PATH="$PATH" "$bin" --license "$op" 2>/dev/null
}
case "$op" in
    help|version|status) run_cli </dev/null; exit $? ;;
esac
# A site-provisioned, root-only helper must authorize THIS device, user and
# operation. It returns the entire response on success, without diagnostic text.
helper=/Library/AltTabAdmin/fetch
[[ -x "$helper" ]] || exit 52
payload=$("$helper" "$op" "$uid" 2>/dev/null) || exit 52
[[ -n "$payload" && ${#payload} -le 80 ]] || exit 52
# Bash's builtin writes to a pipe. Never use an external echo/printf with a key.
builtin printf '%s\n' "$payload" | run_cli
result=${PIPESTATUS[1]}
unset payload
exit "$result"
