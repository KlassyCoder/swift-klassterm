# Release KlassTerm for macOS

Run the release script from a Mac with Xcode and the Metal Toolchain installed. Build once in Xcode and approve the SwiftTerm build tool plugin before running the script. Use a signed-in macOS desktop for DMG packaging so Finder can save the installer layout. Grant the terminal permission to control Finder if macOS prompts.

## Configure signing and notarization

Install a valid Developer ID Application identity, including its private key, in a Keychain accessible to your account. Save your team ID and profile name as shell assignments in `~/.config/klassterm/release.zsh`. The script uses `$XDG_CONFIG_HOME/klassterm/release.zsh` when `XDG_CONFIG_HOME` is set.

```sh
TEAM_ID='<your 10-character Apple Developer team ID>'
NOTARY_PROFILE='<your notarytool Keychain profile name>'
```

If you need to create the profile, load your settings and run:

```sh
. "${XDG_CONFIG_HOME:-$HOME/.config}/klassterm/release.zsh"
xcrun notarytool store-credentials "$NOTARY_PROFILE" \
  --keychain "$HOME/Library/Keychains/login.keychain-db" \
  --apple-id '<your Apple Account email>' \
  --team-id "$TEAM_ID"
```

Enter the app-specific password at the secure prompt. The script checks the file-based login Keychain first, then tries the default Keychain search. Set `KLASSTERM_NOTARY_KEYCHAIN` to use a specific Keychain. You can override the local settings with `KLASSTERM_RELEASE_TEAM_ID` and `KLASSTERM_NOTARY_PROFILE`. Keep the settings file and credentials outside the repository.

## Build the release

Run `scripts/release.sh` to archive the Release scheme using the pinned packages and export a Developer ID-signed app. The script verifies the Release bundle identifier, Hardened Runtime, entitlements, icon, and dependency notices. It notarizes and staples the app, checks Gatekeeper acceptance, then builds, signs, notarizes, and staples the DMG.

Before archiving, the script increments `CURRENT_PROJECT_VERSION` in the Xcode project, so every archive gets a new build number. It leaves that change uncommitted; commit it with the release. `--build` and `--skip-notarize` increment it too. `--tag` and `--local` keep the current number.

The finished DMG goes to `build/Release/KlassTerm-<version>-<build>.dmg`. The version and build number come from the exported app. The run directory under `build/ReleaseRecords/` holds the SHA-256 checksum and notarization responses. If a notarization request is interrupted, check the saved response and `notarytool history` before resubmitting.

## Build the beta

A tagged build uses the build number committed at the tag and does not increment it. Set the version, increment the build number past the last release, and commit both before tagging. Check out the reviewed tag in a clean checkout, then run:

```sh
scripts/release.sh --tag v1.0.0-beta.1
```

Tagged betas use the same signing and notarization workflow and add `-Beta` to the DMG filename. Their run directory also records the source tag and commit. Verify the final download on a clean Mac, including Gatekeeper, first launch, opening a pane, and resuming a saved session. Attach the verified DMG and checksum to the GitHub prerelease for the same tag.

## Local builds and packaging

```sh
scripts/release.sh --build
scripts/release.sh --skip-notarize
scripts/release.sh --package-only /path/to/KlassTerm.app
scripts/release.sh --local
```

`--build` builds an ad-hoc signed Release app and packages `build/Preview/KlassTerm-<version>-<build>.dmg`. It reuses one build cache and cleans up temporary packaging files. This works without Apple credentials. `--package-only` packages an existing Release app into the same preview directory. Both commands check the Finder layout and mounted app signature before replacing a DMG with the same filename.

`--skip-notarize` exports a Developer ID-signed app for inspection under `build/ReleaseRecords/`. `--local` installs and launches a Developer ID-signed build at `/Applications/KlassTerm.app`. Run it from a separate terminal after quitting any app with the KlassTerm Release identity, since quitting it ends its terminal processes.

## DMG artwork

The background is a 600×420 point image with 1× and 2× representations. If you change the window size, icon size, or icon centers, update the Finder layout in `scripts/release.sh` and the artwork generator together. Regenerate the assets with `python3 scripts/dmg-assets/make-background.py` using a Python installation with Pillow. The packaging step verifies the persisted Finder window dimensions.
