#!/usr/bin/env zsh
set -euo pipefail

# Adapted from Flightdeck's release pipeline. See docs/release.md.
#
# INSTALL RULE: only a Developer ID signed build goes in /Applications.
# Never install an ad-hoc signed or unsigned build there, not even on your
# own Mac. That rules out the --build app and its preview DMG; use --local
# or the notarized DMG. macOS ties Full Disk Access, other privacy grants,
# and login Keychain access to the app's signing identity. An ad-hoc build's
# identity is its exact binary hash, so the next build loses those grants,
# the Keychain prompts again, and Little Snitch reports a modified binary.
# If it happens: run `tccutil reset All com.klassconcepts.KlassTerm`, grant
# access again, and relaunch.
usage() {
  cat <<'USAGE'
Usage:
  scripts/release.sh [--release]         Sign, notarize, and staple a Release app and DMG.
  scripts/release.sh --tag TAG           Sign, notarize, and staple the tagged beta app and DMG.
  scripts/release.sh --build             Build an ad-hoc signed app and package a local DMG.
  scripts/release.sh --skip-notarize     Export a Developer ID-signed app for inspection.
  scripts/release.sh --local             Install and launch a Developer ID-signed Release build.

--release, --build, and --skip-notarize increment CURRENT_PROJECT_VERSION in the
Xcode project first and leave the change uncommitted. --tag and --local keep it.
  scripts/release.sh --package-only APP  Make a local preview DMG from an existing Release app.

Developer ID modes read local signing defaults from ~/.config/klassterm/release.zsh.
KLASSTERM_RELEASE_TEAM_ID and KLASSTERM_NOTARY_PROFILE override those defaults.
See docs/release.md for setup and output paths.
USAGE
}

fail() {
  print -u2 -r -- "error: $*"
  exit 1
}

MODE="${1:---release}"
case "$MODE" in
  -h|--help) usage; exit 0 ;;
  --tag|--package-only) (( $# == 2 )) || { usage >&2; exit 2; } ;;
  --release|--build|--skip-notarize|--local) (( $# <= 1 )) || { usage >&2; exit 2; } ;;
  *) usage >&2; exit 2 ;;
esac

NOTARIZE_RELEASE=0
PACKAGE_DMG=0
case "$MODE" in
  --release|--tag) NOTARIZE_RELEASE=1; PACKAGE_DMG=1 ;;
  --build|--package-only) PACKAGE_DMG=1 ;;
esac

APP_NAME=KlassTerm
BUNDLE_ID=com.klassconcepts.KlassTerm
PROJECT=KlassTerm.xcodeproj
REPO_ROOT="${0:A:h:h}"
BG_TIFF="$REPO_ROOT/scripts/dmg-assets/background.tiff"
INSTALL_PATH="/Applications/$APP_NAME.app"
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
if [[ "$MODE" == --package-only ]]; then
  APP_PATH="${2:A}"
fi
cd "$REPO_ROOT"

plist_value() {
  /usr/libexec/PlistBuddy -c "Print :$1" "$2"
}

verify_app() {
  local app="$1"
  [[ -d "$app" ]] || fail "App bundle not found at $app."
  [[ "$(plist_value CFBundleIdentifier "$app/Contents/Info.plist")" == "$BUNDLE_ID" ]] ||
    fail "Expected Release bundle identifier $BUNDLE_ID in $app."
  codesign --verify --all-architectures --deep --strict "$app"
  cmp -s THIRD-PARTY-NOTICES.txt "$app/Contents/Resources/THIRD-PARTY-NOTICES.txt" ||
    fail "Missing or outdated third-party notices in $app."
  [[ -s "$app/Contents/Resources/AppIcon.icns" ]] || fail "Missing app icon in $app."
}

verify_distribution_signature() {
  local app="$1" binary architectures cpu_arch signature entitlements
  verify_app "$app"
  binary="$app/Contents/MacOS/$(plist_value CFBundleExecutable "$app/Contents/Info.plist")"
  architectures="$(lipo -archs "$binary")"
  for cpu_arch in ${=architectures}; do
    signature="$(codesign -d --arch "$cpu_arch" --verbose=4 "$app" 2>&1)"
    [[ "$signature" == *$'\n'"TeamIdentifier=$TEAM_ID"$'\n'* &&
       "$signature" == *$'\nAuthority=Developer ID Application:'* ]] ||
      fail "$cpu_arch export did not use the expected Developer ID Application identity."
    [[ "$signature" == *$'\nTimestamp='* ]] || fail "$cpu_arch export lacks a secure timestamp."
    if ! print -r -- "$signature" | grep -E '^CodeDirectory .*flags=0x[[:xdigit:]]+\([^)]*runtime[^)]*\)' >/dev/null; then
      fail "$cpu_arch export does not have Hardened Runtime enabled."
    fi
  done
  entitlements="$(codesign -d --entitlements - "$app")"
  [[ "$entitlements" != *com.apple.security.app-sandbox* &&
     "$entitlements" != *com.apple.security.get-task-allow* ]] ||
    fail "Exported app has App Sandbox or debugging entitlements."
}

check_local_install() {
  local pid executable info
  # Include ancestors so a pane inside the running Release app is detected.
  for pid in ${(f)"$(pgrep -a -f "/$APP_NAME.app/Contents/MacOS/$APP_NAME( |\$)" || true)"}; do
    executable="$(ps -o comm= -p "$pid" 2>/dev/null || true)"
    [[ "$executable" == */Contents/MacOS/KlassTerm ]] || continue
    info="${executable%/MacOS/*}/Info.plist"
    if [[ "$(plist_value CFBundleIdentifier "$info" 2>/dev/null || true)" == "$BUNDLE_ID" ]]; then
      fail "Release KlassTerm is running. Quit it and rerun --local from another terminal."
    fi
  done
  if [[ -e "$INSTALL_PATH" || -L "$INSTALL_PATH" ]]; then
    [[ ! -L "$INSTALL_PATH" &&
       "$(plist_value CFBundleIdentifier "$INSTALL_PATH/Contents/Info.plist" 2>/dev/null || true)" == "$BUNDLE_ID" ]] ||
      fail "The item at $INSTALL_PATH is not a KlassTerm Release app."
  fi
}

install_locally() (
  local staging='' lock=/Applications/.KlassTerm-install-lock
  mkdir "$lock" || fail "Another KlassTerm install is in progress, or $lock needs cleanup."
  trap '
    if [[ -n "$staging" && -d "$staging/previous.app" && ! -e "$INSTALL_PATH" ]]; then
      mv "$staging/previous.app" "$INSTALL_PATH" || print -u2 -r -- "Previous app is at $staging/previous.app."
    fi
    rmdir "$lock"
  ' EXIT
  trap 'exit 1' HUP INT TERM
  staging="$(mktemp -d /Applications/.KlassTerm-install.XXXXXXXX)"
  ditto "$APP_PATH" "$staging/$APP_NAME.app"
  verify_app "$staging/$APP_NAME.app"
  check_local_install
  if [[ -e "$INSTALL_PATH" ]]; then
    mv "$INSTALL_PATH" "$staging/previous.app"
  fi
  mv "$staging/$APP_NAME.app" "$INSTALL_PATH" || fail "Could not install $INSTALL_PATH."
  rm -rf "$staging"
  "$LSREGISTER" -u "$APP_PATH" >/dev/null 2>&1 || true
  "$LSREGISTER" -f "$INSTALL_PATH" >/dev/null 2>&1 || true
  open "$INSTALL_PATH"
  print -r -- "Installed: $INSTALL_PATH"
)

notarize() {
  local artifact="$1" response="$2" submission_id result
  if ! xcrun notarytool submit "$artifact" "${NOTARY_AUTH[@]}" --wait --output-format plist > "$response"; then
    fail "Notary submission did not complete. Check $response and notarytool history before resubmitting."
  fi
  submission_id="$(plist_value id "$response")"
  result="$(plist_value status "$response")"
  print -r -- "Notary submission $submission_id: $result"
  if [[ "$result" != Accepted ]]; then
    xcrun notarytool log "$submission_id" "${NOTARY_AUTH[@]}" "$response.log.json" || true
    fail "Apple did not accept $artifact. See $response and the submission log."
  fi
}

package_dmg() (
  local stage="$BUILD_DIR/dmg-stage" rw_dmg="$BUILD_DIR/writable.dmg" mount_dir="/Volumes/$VOLNAME"
  local mounted=0 finder_ready=0 size_mb bounds attempt
  trap 'if (( mounted )); then hdiutil detach "$mount_dir" >/dev/null 2>&1 || true; fi' EXIT
  # Finder targets the mounted disk by name. Refuse an ambiguous volume.
  [[ ! -e "$mount_dir" && "$(osascript -e "tell application \"Finder\" to exists disk \"$VOLNAME\"")" == false ]] ||
    fail "A volume named $VOLNAME is already mounted."
  mkdir -p "$stage/.background"
  ditto "$APP_PATH" "$stage/$APP_NAME.app"
  ln -s /Applications "$stage/Applications"
  ditto "$BG_TIFF" "$stage/.background/background.tiff"
  size_mb=$(( $(du -sm "$stage" | awk '{print $1}') + 60 ))
  hdiutil create -volname "$VOLNAME" -srcfolder "$stage" -fs HFS+ -format UDRW -size "${size_mb}m" "$rw_dmg"
  hdiutil attach "$rw_dmg" -mountpoint "$mount_dir" -nobrowse >/dev/null
  mounted=1

  for attempt in {1..30}; do
    if [[ "$(osascript -e "tell application \"Finder\" to exists disk \"$VOLNAME\"" 2>/dev/null)" == true ]]; then
      finder_ready=1
      break
    fi
    sleep 0.5
  done
  (( finder_ready )) || fail "Finder did not register $VOLNAME."

  # Keep these dimensions and positions in sync with make-background.py.
  osascript <<APPLESCRIPT
tell application "Finder"
  tell disk "$VOLNAME"
    open
    set current view of container window to icon view
    set toolbar visible of container window to false
    set statusbar visible of container window to false
    set vopts to the icon view options of container window
    set arrangement of vopts to not arranged
    set icon size of vopts to 128
    set text size of vopts to 13
    set background picture of vopts to file ".background:background.tiff"
    set position of item "$APP_NAME.app" of container window to {150, 205}
    set position of item "Applications" of container window to {450, 205}
    repeat 6 times
      set the bounds of container window to {400, 120, 1000, 540}
      delay 0.4
      set b to the bounds of container window
      if ((item 3 of b) - (item 1 of b) = 600) and ((item 4 of b) - (item 2 of b) = 420) then exit repeat
    end repeat
    update without registering applications
    delay 1
    set the bounds of container window to {400, 120, 1000, 540}
    close
  end tell
end tell
APPLESCRIPT
  sync
  bounds="$(python3 - "$mount_dir/.DS_Store" <<'PY'
import plistlib
import struct
import sys
from pathlib import Path

data = Path(sys.argv[1]).read_bytes()
offset = data.index(b"bwspblob") + 8
length = struct.unpack_from(">I", data, offset)[0]
settings = plistlib.loads(data[offset + 4:offset + 4 + length])
print(settings["WindowBounds"])
PY
)"
  [[ "$bounds" == *'{600, 420}}' ]] || fail "Finder persisted bounds $bounds, expected 600x420."
  print -r -- "Verified Finder window bounds: $bounds"
  verify_app "$mount_dir/$APP_NAME.app"

  for attempt in {1..5}; do
    if hdiutil detach "$mount_dir" >/dev/null 2>&1; then
      mounted=0
      break
    fi
    sleep 1
  done
  if (( mounted )); then
    hdiutil detach "$mount_dir" -force >/dev/null
    mounted=0
  fi

  hdiutil convert "$rw_dmg" -format UDZO -imagekey zlib-level=9 -o "$DMG_PATH" >/dev/null
  hdiutil verify "$DMG_PATH"
  rm -f "$rw_dmg"
  "$LSREGISTER" -u "$stage/$APP_NAME.app" >/dev/null 2>&1 || true
  rm -rf "$stage"
)

# CURRENT_PROJECT_VERSION becomes CFBundleVersion through GENERATE_INFOPLIST_FILE.
# Every target and configuration carries the same value, so rewrite them all.
# The project doesn't use VERSIONING_SYSTEM = apple-generic, so agvtool has
# nothing to track. The bump is left uncommitted, as in Flightdeck.
bump_build_number() {
  local pbxproj="$PROJECT/project.pbxproj" current next
  current="$(sed -nE 's/^[[:space:]]*CURRENT_PROJECT_VERSION = ([0-9]+);$/\1/p' "$pbxproj" | sort -u)"
  [[ "$current" =~ '^[0-9]+$' ]] ||
    fail "Expected one CURRENT_PROJECT_VERSION value in $pbxproj, found: ${current//$'\n'/ }"
  next=$(( current + 1 ))
  sed -i '' -E "s/^([[:space:]]*CURRENT_PROJECT_VERSION = )$current;$/\1$next;/" "$pbxproj"
  [[ "$(sed -nE 's/^[[:space:]]*CURRENT_PROJECT_VERSION = ([0-9]+);$/\1/p' "$pbxproj" | sort -u)" == "$next" ]] ||
    fail "Could not bump CURRENT_PROJECT_VERSION in $pbxproj."
  print -r -- "Build number: $current -> $next"
}

publish_dmg() {
  local destination="$RELEASE_DIR/${DMG_PATH:t}"
  [[ ! -d "$destination" ]] || fail "Expected a DMG file path at $destination."
  mv -fh "$DMG_PATH" "$destination"
  DMG_PATH="$destination"
}

if [[ "$MODE" == --tag ]]; then
  RELEASE_TAG="$2"
  tagged_commit="$(git rev-parse --verify "refs/tags/$RELEASE_TAG^{commit}")" || fail "Tag $RELEASE_TAG does not exist."
  [[ "$tagged_commit" == "$(git rev-parse HEAD)" ]] || fail "Check out $RELEASE_TAG before building it."
  worktree_changes="$(git status --porcelain --untracked-files=normal)"
  [[ -z "$worktree_changes" ]] || fail "Use a clean checkout of $RELEASE_TAG."
fi

if (( PACKAGE_DMG )); then
  [[ -s "$BG_TIFF" ]] || fail "DMG background missing. Run scripts/dmg-assets/make-background.py."
fi

if [[ "$MODE" == --package-only ]]; then
  verify_app "$APP_PATH"
elif [[ "$MODE" != --build ]]; then
  release_config="${XDG_CONFIG_HOME:-$HOME/.config}/klassterm/release.zsh"
  TEAM_ID=''
  NOTARY_PROFILE=''
  if [[ -f "$release_config" ]]; then
    source "$release_config"
  fi
  TEAM_ID="${KLASSTERM_RELEASE_TEAM_ID:-$TEAM_ID}"
  [[ "$TEAM_ID" =~ '^[A-Z0-9]{10}$' ]] ||
    fail "Set TEAM_ID in $release_config or export KLASSTERM_RELEASE_TEAM_ID."
  SIGNING_ID="$(security find-identity -v -p codesigning | awk -v team="($TEAM_ID)" '
    /Developer ID Application:/ && index($0, team "\"") && !found {print $2; found=1}
  ')"
  [[ -n "$SIGNING_ID" ]] || fail "No valid Developer ID Application identity found for the specified team."
  if [[ "$MODE" == --local ]]; then
    check_local_install
  fi
fi

if [[ "$MODE" != --package-only ]] && ! xcrun metal --version >/dev/null 2>&1; then
  fail "Metal Toolchain unavailable. Run xcodebuild -downloadComponent MetalToolchain with full Xcode selected."
fi

if (( NOTARIZE_RELEASE )); then
  NOTARY_PROFILE="${KLASSTERM_NOTARY_PROFILE:-$NOTARY_PROFILE}"
  [[ -n "$NOTARY_PROFILE" ]] ||
    fail "Set NOTARY_PROFILE in $release_config or export KLASSTERM_NOTARY_PROFILE."
  NOTARY_KEYCHAIN="${KLASSTERM_NOTARY_KEYCHAIN:-$HOME/Library/Keychains/login.keychain-db}"
  NOTARY_AUTH=(--keychain-profile "$NOTARY_PROFILE")
  if xcrun notarytool history "${NOTARY_AUTH[@]}" --keychain "$NOTARY_KEYCHAIN" >/dev/null 2>&1; then
    NOTARY_AUTH+=(--keychain "$NOTARY_KEYCHAIN")
  elif [[ -z "${KLASSTERM_NOTARY_KEYCHAIN:-}" ]] &&
       xcrun notarytool history "${NOTARY_AUTH[@]}" >/dev/null 2>&1; then
    print -u2 -r -- "Using the default Keychain search for the notarytool profile."
  else
    fail "The notarytool profile is unavailable. See docs/release.md for Keychain setup."
  fi
  # Keep the display and system awake throughout archiving and notarization.
  caffeinate -dims -w $$ &
fi

mkdir -p "$REPO_ROOT/build"
if (( PACKAGE_DMG )); then
  # Serialize packaging runs that use the shared build cache and Finder volumes.
  packaging_lock="$REPO_ROOT/build/.release-preview.lock"
  touch "$packaging_lock"
  zmodload zsh/system
  zsystem flock -t 1 "$packaging_lock" || fail "Another DMG packaging run is in progress."
fi

if [[ "$MODE" == --build || "$MODE" == --package-only ]]; then
  RELEASE_DIR="$REPO_ROOT/build/Preview"
  BUILD_DIR="$(mktemp -d "$REPO_ROOT/build/.release-stage.XXXXXXXX")"
  trap 'rm -rf "$BUILD_DIR"' EXIT
  trap 'exit 1' HUP INT TERM
else
  RELEASE_DIR="$REPO_ROOT/build/Release"
  records_dir="$REPO_ROOT/build/ReleaseRecords"
  mkdir -p "$records_dir"
  BUILD_DIR="$(mktemp -d "$records_dir/run.XXXXXXXX")"
  print -r -- "Release records: $BUILD_DIR"
fi
if (( PACKAGE_DMG )); then
  mkdir -p "$RELEASE_DIR"
fi

# Give every archive a unique build number. --local builds for this Mac only
# and leaves the tree clean. --tag builds the number committed at the tag.
case "$MODE" in
  --release|--build|--skip-notarize) bump_build_number ;;
esac

if [[ "$MODE" == --build ]]; then
  derived_data="$REPO_ROOT/build/ReleaseDerivedData"
  xcodebuild -project "$PROJECT" -scheme "$APP_NAME" -configuration Release \
    -destination 'generic/platform=macOS' -derivedDataPath "$derived_data" \
    -onlyUsePackageVersionsFromResolvedFile \
    CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- build
  APP_PATH="$derived_data/Build/Products/Release/$APP_NAME.app"
  verify_app "$APP_PATH"
elif [[ "$MODE" != --package-only ]]; then
  ARCHIVE_PATH="$BUILD_DIR/$APP_NAME.xcarchive"
  EXPORT_DIR="$BUILD_DIR/Export"
  EXPORT_OPTIONS="$BUILD_DIR/ExportOptions.plist"
  APP_PATH="$EXPORT_DIR/$APP_NAME.app"
  xcodebuild -project "$PROJECT" -scheme "$APP_NAME" -configuration Release \
    -destination 'generic/platform=macOS' -derivedDataPath "$BUILD_DIR/DerivedData" \
    -archivePath "$ARCHIVE_PATH" -onlyUsePackageVersionsFromResolvedFile \
    DEVELOPMENT_TEAM="$TEAM_ID" CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="$SIGNING_ID" archive

  cat > "$EXPORT_OPTIONS" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
    <key>method</key><string>developer-id</string>
    <key>teamID</key><string>$TEAM_ID</string>
    <key>signingStyle</key><string>manual</string>
    <key>signingCertificate</key><string>$SIGNING_ID</string>
</dict></plist>
PLIST
  xcodebuild -exportArchive -archivePath "$ARCHIVE_PATH" -exportPath "$EXPORT_DIR" -exportOptionsPlist "$EXPORT_OPTIONS"
  verify_distribution_signature "$APP_PATH"
fi

case "$MODE" in
  --skip-notarize) print -r -- "Signed app: $APP_PATH"; exit 0 ;;
  --local) install_locally; exit 0 ;;
esac

APP_INFO="$APP_PATH/Contents/Info.plist"
APP_VERSION="$(plist_value CFBundleShortVersionString "$APP_INFO")"
APP_BUILD="$(plist_value CFBundleVersion "$APP_INFO")"
[[ "$APP_VERSION" =~ '^[0-9]+(\.[0-9]+)*$' && "$APP_BUILD" =~ '^[0-9]+(\.[0-9]+)*$' ]] ||
  fail "The app has an invalid version or build number."

DMG_NAME="$APP_NAME-$APP_VERSION-$APP_BUILD"
if (( ! NOTARIZE_RELEASE )); then
  VOLNAME="$APP_NAME Preview"
  DMG_PATH="$BUILD_DIR/$DMG_NAME.dmg"
  package_dmg
  publish_dmg
  print -r -- "Local preview DMG: $DMG_PATH"
  exit 0
fi

VOLNAME="$APP_NAME"
if [[ "$MODE" == --tag ]]; then
  DMG_NAME="$DMG_NAME-Beta"
  worktree_changes="$(git status --porcelain --untracked-files=normal)"
  [[ "$tagged_commit" == "$(git rev-parse HEAD)" && -z "$worktree_changes" ]] || fail "The tagged checkout changed during the build."
fi
DMG_PATH="$BUILD_DIR/$DMG_NAME.dmg"
NOTARY_ZIP="$BUILD_DIR/$APP_NAME-notarize.zip"
ditto -c -k --keepParent "$APP_PATH" "$NOTARY_ZIP"
notarize "$NOTARY_ZIP" "$BUILD_DIR/app-notary.plist"
xcrun stapler staple "$APP_PATH"
xcrun stapler validate "$APP_PATH"
syspolicy_check distribution "$APP_PATH"

package_dmg
codesign --sign "$SIGNING_ID" --timestamp --identifier "$BUNDLE_ID.dmg" "$DMG_PATH"
codesign --verify --verbose=2 "$DMG_PATH"
notarize "$DMG_PATH" "$BUILD_DIR/dmg-notary.plist"
xcrun stapler staple "$DMG_PATH"
xcrun stapler validate "$DMG_PATH"
codesign --verify --verbose=2 "$DMG_PATH"
if [[ "$MODE" == --tag ]]; then
  print -r -- "$tagged_commit  $RELEASE_TAG" > "$BUILD_DIR/source-tag.txt"
fi
(cd "$BUILD_DIR" && shasum -a 256 "${DMG_PATH:t}" > SHA256SUMS)
"$LSREGISTER" -u "$APP_PATH" >/dev/null 2>&1 || true
publish_dmg
print -r -- "Signed, notarized, stapled DMG: $DMG_PATH"
