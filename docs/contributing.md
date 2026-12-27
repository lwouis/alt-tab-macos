# Contributing to AltTab

[Suggest an enhancement or discuss an issue on GitHub](https://github.com/lwouis/alt-tab-macos/issues)
or use the feedback form in the app.

## Building the project

Open `alt-tab-macos.xcodeproj` in Xcode 27.3 or build from the repository root.
Swift packages are included. The project uses Swift 5.8 and treats Swift warnings as errors.

```sh
xcodebuild -project alt-tab-macos.xcodeproj -scheme Debug -configuration Debug -derivedDataPath DerivedData build
codesign --verify --deep --strict DerivedData/Build/Products/Debug/AltTab.app
```

Debug defaults to local ad hoc signing. For stable macOS permissions, set
`CODE_SIGN_IDENTITY` to your own signing identity in an untracked `config/local.xcconfig`.
Keep your existing identity when upgrading. A different signature can change access to
permissions and Keychain items. For an optimized local build use the Release scheme,
Release configuration and an ad hoc identity.

Describe the behavior before and after your change, include reproduction steps and your
macOS version, and use [Conventional Commits](https://www.conventionalcommits.org/).

### Translations and artwork

- Run `python3 scripts/l10n/validate_localizations.py` for a read-only check. After changing Swift
  or SVG text, `bash scripts/l10n/extract_l10n_strings.sh` replaces the source catalog. Preserve
  existing translations and line breaks. Review the diff before committing.
- Follow the [illustration guide](../resources/svg-illustrations/README.md) for editable SVGs,
  native assets and visual comparisons. Try
  `scripts/assets/optimize_figma_pdf.py` on copies. It overwrites its inputs.

## Project architecture

AltTab builds its UI in AppKit. Private macOS APIs can change between OS versions. Check their
availability, return types and fallback behavior in [the wrappers](../src/macos/api-wrappers).
The [main-thread measurements](../src/main-thread-ipc.md) cover synchronous calls in UI code.

| Path | Role |
|------|-------|
| `config/`    | Xcode build settings (`.xcconfig` files) |
| `docs/`      | supporting material to document the project |
| `resources/` | artwork sources, compiled illustrations, icons and translations |
| `scripts/`   | build and artwork tools |
| `vendor/`    | vendored open-source libraries, consumed as local SPM packages |
| `src/`       | Swift source code |

The `src/` folder groups Swift implementations by feature. Put constraints in types and validation, and exercise behavior and edge cases through production code. Keep written review notes for decisions that still require human judgment.

| Path | Role |
|------|-------|
| `src/switcher/`         | switcher window, tiles, state, appearance and shortcuts |
| `src/startup/`          | startup requirements and recovery after a failed launch |
| `src/window-tracking/`  | observations, window lifetimes and focus decisions |
| `src/windowserver/`     | the WindowServer event pipeline feeding the list of windows |
| `src/menubar/`          | status item lifecycle and actions |
| `src/events/`           | incoming events we listen to (keyboard, mouse, cursor, Dock, AX queries, etc.) |
| `src/macos/`            | macOS API wrappers, AX, CGS and process schedulers, permissions and login item |
| `src/preferences/`      | settings storage, migrations and the Settings window |
| `src/pro/`              | the paid "Pro" features (license, scheduling, related UI) |
| `src/secondary-windows/`| windows other than the switcher (feedback, permission, debug) |
| `src/kit/`              | reusable AppKit building blocks (custom buttons, views, controls) |
| `src/util/`             | generic helpers (background work, throttling, scheduling policy) |
| `src/api/`              | client for our backend (license and feedback endpoints) |
| `src/vendors/`          | glue code for vendored libraries (AppCenter, Sparkle, ObjC exception catcher) |
| `src/debug/`            | Debug diagnostics |

## Manual checks

Choose manual checks for affected hardware, visual judgments or interactions affected by the change. Record the OS, display and keyboard setup needed to reproduce an observation.


| Area | Useful variations |
| --- | --- |
| Window selection | Hidden apps, minimized windows, full screen and Split View. Merge, detach and close Finder tabs. Check transient dialogs, popovers and menus separately from ordinary windows. |
| Transitions | Summon during minimize, zoom, full-screen and Space transitions. Check Mission Control while open and immediately after choosing a window. Launch and quit apps, then open and close windows while the switcher is visible. |
| Layout | Compare empty and crowded lists. Try very small, tall, wide and untitled windows, long titles, always-visible scrollbars, the Dock and overlapping panels. Inspect the first frame and the last row after rapid scrolling. |
| Drag and drop | Drop files and URLs on a thumbnail. Check which app receives them if the target changes during the drag. |
| Displays and Spaces | Connect and disconnect displays, change scaling, try shared and separate Spaces. Create and remove Spaces, drag windows between them using screen edges and Mission Control, and compare Dock assignments to one or all Spaces. |
| Appearance | Check light and dark modes, graphite accent, reduced transparency, contrast and rounded corners. |
| Shortcuts | Include compound and overlapping modifiers, key-only triggers, disabled bindings and system shortcuts such as Command-Tab. Record Escape and Delete. Try Caps Lock, multiple profiles, release to focus, click to focus and immediate cancellation. |
| Keyboards | Match repeat delay and rate to macOS. Check the boundary between holding to the last item and pressing again to wrap. Compare physical keys on ANSI and ISO layouts. [Secure Input](https://github.com/lwouis/alt-tab-macos/issues/157#issuecomment-659170293) can suppress keyboard events. |
| Accessibility and localization | Check VoiceOver order and labels, long strings and a right-to-left locale, including navigation, Settings and feedback. |
| Lifecycle | Launch with existing windows. Attach or detach an input device during use. Test abrupt termination and recovery in a disposable environment. |
