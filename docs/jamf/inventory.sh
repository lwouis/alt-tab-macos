#!/bin/bash
# Jamf Pro computer extension attribute (String). No secret fetch.
set +x
response=$(/Library/AltTabAdmin/license.sh '' '' '' status 2>/dev/null)
status=$?
case $status in
    0)
        state=$(builtin printf '%s' "$response" | /usr/bin/plutil -extract result raw -o - - 2>/dev/null)
        case "$state" in
            active)
                binding=$(builtin printf '%s' "$response" | /usr/bin/plutil -extract binding raw -o - - 2>/dev/null)
                case "$binding" in managed) state=managedActive ;; *) state=untrackedActive ;; esac ;;
            inactive|unverified|withdrawn) ;;
            *) state=unexpected ;;
        esac ;;
    10) state=noSession ;;
    11|12) state=busy ;;
    13) state=keychain ;;
    14) state=preferences ;;
    25) state=machineChanged ;;
    40) state=recoveryRequired ;;
    41) state=inconsistent ;;
    50) state=notReady ;;
    51) state=untrusted ;;
    *) state=unknown ;;
esac
builtin printf '<result>%s</result>\n' "$state"
