# Managing AltTab Teams with Jamf Pro

Use the signed app at `/Applications/AltTab.app`. A Teams purchase gives the administrator one key for several Macs. The server counts one seat per key and Mac hardware identifier. AltTab keeps the credentials in each user's login Keychain. Start with one designated user per Mac.

## Pilot and delivery

1. Choose a small smart computer group with two spare Macs. Include a clean account, a Mac already using a different license and a shared Mac in the pilot. Record the assigned Mac, account and **key reference** in your administrative system. Keep the key itself out of inventory.
2. In [Jamf Pro App Installers](https://learn.jamf.com/r/en-US/jamf-pro-documentation-current/App_Installers), check that the AltTab title and a compatible release are available in your tenant. Scope automatic installation to the pilot group. Verify deployment before licensing. If your catalog lacks the title or compatible version, wait or distribute a verified vendor build separately. Do not probe an older executable with an unknown option. It may open the app.
3. Deploy [license.sh](license.sh) and a site-specific [fetch](fetch) helper to `/Library/AltTabAdmin/`. Have root own the directory and both files, with mode 0700 and no writable parent for standard users. Prevent substitution of the app or helper during execution. The wrapper checks the signed bundle's `AltTabLicenseCLISchema` marker, bundle identifier and signing team. Stage updates outside policy runs.
4. The example helper uses an **organization-operated HTTPS broker**. Replace the reserved URL and provision a unique per-device TLS certificate and private key (`device.pem`, `device.key`, root-only 0600) through your existing enrollment process. Adapt TLS identity selection to the installed curl build, or replace the helper with your audited secret agent. Require server authentication, disable body logging and redirects, and enforce device, assigned account, operation and time window at the broker. A local UID alone proves no identity. Deny a second claim after release, and close authorization on success or withdrawal. Keep the old credential available for retirement and recovery.
5. The helper receives only the operation and console UID. On success it writes the expected key lines to stdout and exits zero. It must fail closed on partial responses, extra data or authorization errors. Never use policy parameters, scripts, profiles, command arguments, environment variables, shell traces, clipboard, logs, temporary files or extension attributes to distribute keys. Test with synthetic data before provisioning. A shared key delivered to an end user's Mac cannot be made inaccessible to all local administrators or a compromised account.
6. In a [Jamf policy](https://learn.jamf.com/r/en-US/jamf-pro-documentation-current/Policy_Payload_Reference), use the wrapper as the script. Supply **only the operation name** as parameter 4. Use a scoped [custom trigger](https://learn.jamf.com/r/en-US/jamf-pro-documentation-11.25.0/Triggers_for_Policies) after installation at user login, before starting AltTab. Enrollment can precede login. A recurring check-in can detect readiness through inventory. Keep assignment one-shot, outside any recurring repair loop.
7. For a String computer extension attribute, use [inventory.sh](inventory.sh) as the [script input](https://learn.jamf.com/r/en-US/jamf-pro-documentation-11.30.0/Extension_Attribute_Input_Types_macOS). It reads local status and emits one allowlisted value inside `<result>`. Review `untrackedActive`, `recoveryRequired`, `machineChanged` and `unknown` manually. Local `managedActive` records a CLI-managed instance. It cannot certify which key the company intended or whether the server still accepts it.

### Policy examples

These are root invocations of the installed wrapper. The three empty arguments stand in for Jamf's first three script parameters. Each line is a separate policy action. Use the broker to authorize the particular keys for that action.

```sh
/Library/AltTabAdmin/license.sh '' '' '' version
/Library/AltTabAdmin/license.sh '' '' '' status
/Library/AltTabAdmin/license.sh '' '' '' activate
/Library/AltTabAdmin/license.sh '' '' '' validate
/Library/AltTabAdmin/license.sh '' '' '' rotate
/Library/AltTabAdmin/license.sh '' '' '' resume
/Library/AltTabAdmin/license.sh '' '' '' deactivate
/Library/AltTabAdmin/license.sh '' '' '' reassign
```

Root cannot manage a user's license directly. The wrapper obtains the console UID, enters its login session with `launchctl asuser`, and drops privileges with `sudo`. It conservatively excludes UIDs below 501. Require an unlocked foreground session and accessible default login Keychain. The CLI suppresses Keychain interaction. An ACL change, different signing identity, locked Keychain or incomplete login can prevent access. Never unlock a user's Keychain from a policy. The wrapper's own exits are 50 for missing/incompatible installation, 51 for failed signature verification and 52 for failed secret delivery. A launcher failure can also occur before the CLI produces JSON. Treat missing or malformed JSON as an unknown outcome.

## Binary reference (schema 1)

After checking compatibility, invoke the executable directly. These commands do not start the app, request permissions, start a trial, show notifications or send analytics. Existing window commands such as `--list` still use a running app.

```sh
bin=/Applications/AltTab.app/Contents/MacOS/AltTab
"$bin" --license help
"$bin" --license version
"$bin" --license status
```

The remaining commands require a non-interactive standard input stream. Use a pipe from a trusted provider, terminated by EOF. Supply one uppercase UUID per line, LF or CRLF, up to 80 bytes total. An ending newline is optional. No keys are accepted on the command line. In the following examples `provider` denotes a site-supplied authorized producer running in a secure context. The root wrapper above handles delivery across the user boundary.

```sh
provider assigned | "$bin" --license activate
provider assigned | "$bin" --license validate
provider old-and-new | "$bin" --license rotate
provider recovery-target | "$bin" --license resume
provider assigned | "$bin" --license deactivate
provider newly-authorized | "$bin" --license reassign
```

| Operation | Input | Result and network behavior |
| --- | --- | --- |
| `help`, `version` | None | Return schema, app version and operations without a login session. Help adds syntax. |
| `status` | None | Local only. `active`, `inactive`, `unverified` or `withdrawn`. A pending operation returns 40 and its phase. |
| `activate` | Assigned key | Claim only on a fresh profile. Same active key returns `compliant` locally. Different local key is protected. A negative decision or known withdrawal blocks automatic reuse. |
| `validate` | Expected current key | Check the stored instance online once. A negative response disables Pro locally and returns 24. A transport or throttle failure preserves the previous decision. No seat claim. |
| `deactivate` | Expected current key | Release that instance, then remove local credentials. Repeat after interruption. `absent` means no local instance, with no server confirmation. |
| `rotate` | Old key then different new key | Require the old local key, claim the new one, save it and release the old seat. Already on the active target returns `compliant`. A failed retirement is resumable. |
| `resume` | Target key, or key being removed | Explicitly finish an interrupted operation. May claim a seat in the `claiming` phase. Never schedule automatically. |
| `reassign` | Explicitly authorized key | Allow a fresh assignment after withdrawal. A different local key still requires removal or rotation. |

A successful local inventory can look like this.

```json
{"binding":"managed","code":0,"identity":"hardware","result":"active","schema":1}
```

`binding` is `managed`, `untracked` or `none`. An untracked activation can be personal or Teams. `identity` describes the available fingerprint source, `hardware` or `local`, without exposing an identifier. No key, instance ID, email, roster or raw server error is returned. The existing license service receives the key and Mac identifier on activation, and the key and instance ID on validation and removal. Activation and validation also send the Mac name. Use non-personal device names.

### Exit codes

Read the single JSON line on stdout and the process exit status together. An optional `phase` means work remains even when the immediate error is a network or storage failure.

| Code | `result` | Operator action |
| --- | --- | --- |
| 0 | `help`, `version`, `active`, `inactive`, `unverified`, `withdrawn`, `compliant`, `activated`, `validated`, `rotated`, `deactivated`, `absent` | Check the specific result. A successful status query may report no entitlement. |
| 2 | `usage` | Check spelling, argument count, stdin format and EOF. |
| 10 | `noSession` | Wait for the intended interactive session. |
| 11 | `appRunning` | Schedule after the user quits AltTab. Inventory remains available. |
| 12 | `busy` | Wait for the competing command and inspect status. Check access to the user's Library if persistent. |
| 13 | `keychain` | Check login, unlock state and app signature. Preserve the Keychain. |
| 14 | `preferences` | Resolve profile storage issues and check status. |
| 20 | `otherLicense` | Check assignment and account. A required current license may also be missing. |
| 21 | `invalidKey` | Check the broker's selected key. |
| 22 | `revoked` | Ask the owner about the revoked key. |
| 23 | `quota` | Have the owner review seats in My Account. |
| 24 | `denied` | Stop automatic attempts. Verify withdrawal or missing validation. Validate the existing instance before considering authorized reassignment. |
| 25 | `machineChanged` | Investigate migration or a changed fingerprint with the owner. |
| 30 | `offline` | Check connectivity, DNS, TLS and proxy settings. |
| 31 | `timeout` | Inspect status before retrying. A request may have reached the server. |
| 32 | `throttled` | Wait at least 60 seconds per public IP and stagger clients. |
| 33 | `service` | Inspect status. The server response was unusable or the operation was refused. |
| 40 | `recoveryRequired` | Follow the phase below. |
| 41 | `inconsistent` | Preserve local data, reconcile with the owner and contact support. |

### Recovery and limits

Each CLI call has a 35-second watchdog, including input. Each HTTP request has an 8-second inactivity timeout and a 12-second resource limit. No internal retry loop runs. After any lost response, timeout, interruption or partial failure, run `status` first. The watchdog may exit before reporting a phase. For transient failures use at most two supervised retries, after 2 and 10 minutes with jitter. Avoid concurrent calls. Keep validation below **one request per minute per public IP** across the fleet, including recovery checks. Normal app revalidation is on a 30-day cadence. Never validate on every inventory run.

| Phase | Safe next action |
| --- | --- |
| `claiming` | The server may have claimed a seat. Verify the assignment with the owner. Only if still authorized, use `resume` with the target. It can repeat activation against the same fingerprint. |
| `installing` | A receipt exists. Fix storage and use `resume` with the target. The CLI validates the receipt before completing the local write. |
| `retiring` | The new license is saved. The old seat may remain. Repeat the same rotation or resume with the new key. The target is checked again before releasing the old one. If rejected, verify and validate the previous instance. |
| `releasing` | Release is unconfirmed. Keep the old key available and repeat `deactivate`. |
| `clearing` | Release was confirmed. Resolve local storage access and repeat `deactivate` to finish cleanup. |

The journal is in the user's Keychain. During recovery the GUI defers license changes and automatic revalidation. A partial write can leave access unavailable until repaired. Preserve the profile and both credentials until the operation completes. If authorization has been withdrawn during an uncertain claim, do not resume it. Have the owner reconcile both keys and remove any seat in My Account before retiring the profile. There is no distributed transaction across two keys.

For departure, **remove the Mac from all assignment policies and disable new claims at the broker first**. Keep removal authorized. Quit AltTab, deactivate in the original user's session, check for `deactivated` and confirm seat availability in [My Account](https://alt-tab.app/my-account). Then remove the app, profile or broker access as appropriate. For a replacement, free the old Mac before assigning the new one. Deleting local files, removing a policy or seeing `absent` cannot prove seat return. If the Mac is lost or the session inaccessible, the authenticated owner must release the seat. A disconnected Mac may retain its cached access until a later validation.

Updates and reinstalls retaining the same Keychain and preferences reuse local state. With retained keys but missing validation, use `validate`. A wiped profile cannot remember revocation. A hardware UUID normally deduplicates repeated claims across accounts, but credentials and withdrawal history are per user. Releasing one shared instance affects all accounts using it. Other accounts can retain stale access until revalidation. If the UUID is unavailable, the fallback is local to one Keychain and may consume extra seats across accounts or resets. Avoid automated multi-user enrollment in that case. Do not clone licensed profiles to replacement Macs.

A successful response cannot distinguish personal Lifetime from Teams or a new server seat from a previously known Mac. Supply only owner-approved Teams keys. The CLI neither lists other employees' devices nor increases quota, reissues a key or revokes it globally. Anyone retaining a valid shared key may still activate manually. For compromised keys or enforced revocation, involve the owner and vendor. Moving these Macs to another authorized key does not invalidate the original.
