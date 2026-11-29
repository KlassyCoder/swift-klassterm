# Release KlassTerm for macOS

Run the release script from a Mac with Xcode and the Metal Toolchain installed. Build once in Xcode and approve the SwiftTerm build tool plugin before running the script. Use a signed-in macOS desktop for DMG packaging so Finder can save the installer layout. Grant the terminal permission to control Finder if macOS prompts.

## Configure signing and notarization

Install a valid Developer ID Application identity, including its private key, in a Keychain accessible to your account. Set these variables in your release shell using your own team and profile names.

```sh
export KLASSTERM_RELEASE_TEAM_ID='<your 10-character Apple Developer team ID>'
export KLASSTERM_NOTARY_PROFILE='<your notarytool Keychain profile name>'
xcrun notarytool store-credentials "$KLASSTERM_NOTARY_PROFILE" \
  --keychain "$HOME/Library/Keychains/login.keychain-db" \
  --apple-id '<your Apple Account email>' \
  --team-id "$KLASSTERM_RELEASE_TEAM_ID"
```

Enter the app-specific password at the secure prompt. The script uses the file login Keychain so it can read the profile after the screen locks. Set `KLASSTERM_NOTARY_KEYCHAIN` if you use a different file Keychain. Keep credentials out of the repository.

## Build the beta

Set the version and build number in the Xcode project and commit them before tagging. Check out the reviewed tag in a clean checkout, then run:

```sh
scripts/release.sh --tag v1.0.0-beta.1
```

The script archives the Release scheme using the pinned packages and exports a Developer ID-signed app. It verifies the Release bundle identifier, Hardened Runtime, entitlements, icon, and dependency notices. It notarizes and staples the app, checks Gatekeeper acceptance, then builds, signs, notarizes, and staples the DMG. The script uses the version from the tag for the artifact name.

The finished DMG goes directly into `build/Release/`. The run directory under `build/ReleaseRecords/` holds the SHA-256 checksum, source tag and commit, and the notarization responses. If a notarization request is interrupted, check the saved response and `notarytool history` before resubmitting. Verify the final download on a clean Mac, including Gatekeeper, first launch, opening a pane, and resuming a saved session. Attach the verified DMG and checksum to the GitHub prerelease for the same tag.

## Local builds and packaging

```sh
scripts/release.sh
scripts/release.sh --skip-notarize
scripts/release.sh --package-only /path/to/KlassTerm.app
scripts/release.sh --local
```

With no arguments, the script builds an ad-hoc signed Release app and packages `build/Release/KlassTerm-Preview.dmg`. It reuses one build cache, cleans up temporary packaging files, and replaces the previous preview after the new image passes verification. This works without Apple credentials. `--package-only` writes the same preview DMG from an existing Release app. Both commands check the Finder layout and mounted app signature.

`--skip-notarize` exports a Developer ID-signed app for inspection under `build/ReleaseRecords/`. `--local` installs and launches a Developer ID-signed build at `/Applications/KlassTerm.app`. Run it from a separate terminal after quitting any app with the KlassTerm Release identity, since quitting it ends its terminal processes.

## DMG artwork

The background is a 600×420 point image with 1× and 2× representations. If you change the window size, icon size, or icon centers, update the Finder layout in `scripts/release.sh` and the artwork generator together. Regenerate the assets with `python3 scripts/dmg-assets/make-background.py` using a Python installation with Pillow. The packaging step verifies the persisted Finder window dimensions.
