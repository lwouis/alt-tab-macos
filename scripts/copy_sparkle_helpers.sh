#!/usr/bin/env bash
# Build phase script for the alt-tab-macos target. Wired from the "Copy Sparkle Helpers"
# build phase via $(SRCROOT)/scripts/copy_sparkle_helpers.sh.
#
# Runs after Xcode's Embed Frameworks phase, before Xcode's final code-signing of AltTab.app:
#   1. Copy Sparkle's prebuilt Updater.app + Autoupdate (already Developer ID-signed at
#      vendor time by vendor/scripts/update_sparkle.sh) into Sparkle.framework/Versions/A/,
#      AND add the top-level Sparkle.framework/Autoupdate and /Updater.app symlinks. Sparkle's
#      installer locates these via `-[NSBundle URLForAuxiliaryExecutable:]` which only walks the
#      framework root — so the symlinks (or the files themselves at framework root, like
#      upstream's release tarball ships them) are mandatory. Putting them under Resources/
#      makes the API return nil and Sparkle 2 fails the self-update with "Cannot retrieve path
#      for auxiliary tool: Autoupdate" → "An error occurred while launching the installer".
#   2. Mirror the SPM-generated Sparkle_Sparkle.bundle content (lprojs + nibs + css) into
#      Versions/A/Resources/. Leave Xcode's PackageFrameworks product untouched: modifying
#      it makes Xcode regenerate it and replace the entire embedded framework on every build.
#   3. Rewrite Sparkle.framework's CFBundleIdentifier from SPM's auto-generated 'sparkle.Sparkle'
#      to the upstream-canonical 'org.sparkle-project.Sparkle' so Sparkle's localization +
#      helper lookups (which hardcode that identifier) work.
#
# Re-seals Sparkle.framework at the end — see comment near codesign call.
set -euo pipefail

SPARKLE_FW="$BUILT_PRODUCTS_DIR/$FRAMEWORKS_FOLDER_PATH/Sparkle.framework"
SPARKLE_VERSIONED="$SPARKLE_FW/Versions/A"
APP_RES="$BUILT_PRODUCTS_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH"
SPM_BUNDLE="$BUILT_PRODUCTS_DIR/Sparkle_Sparkle.bundle"
# IntelliJ/AppCode sometimes runs this phase before Embed Frameworks has finished
# materialising Versions/A/. Wait up to 10s for the physical framework dir to exist
# before proceeding. (Xcode serialises phases so this loop is a single-iteration no-op there.)
for _ in $(seq 1 100); do
    [ -d "$SPARKLE_VERSIONED" ] && break
    sleep 0.1
done
if [ ! -d "$SPARKLE_VERSIONED" ]; then
    echo "error: $SPARKLE_VERSIONED not found — Embed Frameworks must run before this phase" >&2
    exit 1
fi

# Write through the physical path (Versions/A/Resources). The top-level Resources symlink
# resolves here at runtime; touching the symlink first would race the Embed phase.
mkdir -p "$SPARKLE_VERSIONED/Resources"

# Keep the signed helpers in place across incremental builds. Recreating Updater.app
# gives Launch Services a new app to register. Compare the entire bundle (including
# modes, symlinks and stale files), ignoring timestamps. A dry run avoids even the
# metadata writes made by macOS rsync on identical files.
for helper in Autoupdate Updater.app; do
    src="$SRCROOT/vendor/Sparkle/Helpers/$helper"
    rm -rf "$SPARKLE_VERSIONED/Resources/$helper" # Legacy location.
    # openrsync still reports timestamp-only differences (.f..T....) without -t.
    changes="$(rsync -rlpc --dry-run --delete --force --out-format=%i "$src" "$SPARKLE_VERSIONED/" |
        sed '/^\.f\.\.T\.\{4,\}$/d')"
    if [ -n "$changes" ]; then
        rm -rf "$SPARKLE_VERSIONED/$helper"
        cp -R "$src" "$SPARKLE_VERSIONED/"
    fi

    # Sparkle looks up auxiliary executables at the framework root.
    link="$SPARKLE_FW/$helper"
    if [ ! -L "$link" ] || [ "$(readlink "$link")" != "Versions/Current/$helper" ]; then
        ln -sfn "Versions/Current/$helper" "$link"
    fi
done

# Removed or renamed locales can survive incremental SPM builds. An old zh_CN catalog takes
# precedence over zh-CN at runtime, so prune obsolete catalogs before copying the resources.
for resources in "$SPM_BUNDLE/Contents/Resources" "$SPARKLE_VERSIONED/Resources"; do
    for locale in "$resources"/*.lproj; do
        [ -d "$locale" ] || continue
        name="${locale##*/}"
        if [ "$name" != Base.lproj ] && [ ! -d "$SRCROOT/vendor/Sparkle/Sources/Sparkle/$name" ]; then
            rm -rf "$locale"
        fi
    done
done
# Mirror SPM-generated resource bundle (lprojs + nibs + css) into the framework.
# Use the SPM output as the source because the embedded copy is removed below.
# rsync (not mv) tolerates pre-existing dirs from prior builds. --force lets it replace a stale
# directory with a file of the same name, which a warm DerivedData needs whenever
# MACOSX_DEPLOYMENT_TARGET moves: ibtool emits a .nib as a bundle directory for older targets and
# as a flat file for newer ones, and plain rsync fails that with "unlinkat: Directory not empty".
if [ -d "$SPM_BUNDLE/Contents/Resources" ]; then
    rsync -a --force "$SPM_BUNDLE/Contents/Resources/" "$SPARKLE_VERSIONED/Resources/"
fi

# The embedded resource bundle and framework executable are both Xcode phase inputs. An incremental
# build can recopy either one while the vendor helpers are unchanged. Remove the redundant bundle
# after that copy and sign the framework after its final edit.
rm -rf "$APP_RES/Sparkle_Sparkle.bundle"

# Rewrite CFBundleIdentifier to the upstream-canonical value. SPM auto-generates 'sparkle.Sparkle'
# from the package+target name, but Sparkle's localization lookup uses [NSBundle bundleWithIdentifier:
# @"org.sparkle-project.Sparkle"] (matching the SPARKLE_BUNDLE_IDENTIFIER compile define), and the
# prebuilt Autoupdate/Updater helpers hardcode the same identifier. Without this patch, Sparkle's
# localized strings fall through to the main bundle (which has no Sparkle.strings) and render in
# English regardless of AppleLanguages.
plist="$SPARKLE_VERSIONED/Resources/Info.plist"
if [ "$(plutil -extract CFBundleIdentifier raw "$plist")" != "org.sparkle-project.Sparkle" ]; then
    plutil -replace CFBundleIdentifier -string "org.sparkle-project.Sparkle" "$plist"
fi

# SwiftPM generates the framework plist. Advertise the actual embedded Sparkle
# version, as used by Sparkle's own tools, even when the host overrides its build.
for field in CFBundleVersion CFBundleShortVersionString; do
    value="$(plutil -extract "$field" raw "$SPARKLE_VERSIONED/Updater.app/Contents/Info.plist")"
    if [ "$(plutil -extract "$field" raw "$plist" 2>/dev/null || true)" != "$value" ]; then
        plutil -replace "$field" -string "$value" "$plist"
    fi
done

# Re-seal Sparkle.framework so its _CodeSignature/CodeResources reflects our CFBundleIdentifier
# rewrite + the helper/resource copies above. We don't have to sign Updater.app / Autoupdate —
# those are pre-signed with the maintainer's Developer ID at vendor time (see
# vendor/scripts/update_sparkle.sh) and their seals deeper than --deep walks, so Xcode's final
# pass on AltTab.app never touches them.
# Why this can't be Xcode's --deep alone: Release adds --deep via release.xcconfig and Xcode does
# re-seal Sparkle.framework, but Debug uses --timestamp=none without --deep, leaving the SPM
# linker-signed adhoc seal in place — which then fails `codesign --verify --deep --strict`
# because that seal references resources the framework no longer matches.
IDENT="${EXPANDED_CODE_SIGN_IDENTITY:-${CODE_SIGN_IDENTITY:--}}"
codesign --force --sign "$IDENT" "$SPARKLE_FW"
