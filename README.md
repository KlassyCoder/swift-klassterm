# KlassTerm

KlassTerm is a native macOS app for running Claude Code, Codex, and shell sessions in terminal panes. Organize panes into workstreams across repositories and Git worktrees, and return to saved conversations from the same workspace.

## Build from source

KlassTerm runs on macOS 14 or later. The build was verified with Xcode 27.2 on Apple silicon. Install the Metal Toolchain from Xcode Settings or with `xcodebuild -downloadComponent MetalToolchain`.

Open `KlassTerm.xcodeproj`, select the shared `KlassTerm` scheme, and run it on My Mac. Review the SwiftTerm build tool plugin if Xcode prompts for approval. The project supports local ad-hoc signing, which needs no Apple Developer team.

From a checkout whose path contains no symlinks, you can also build and test from the command line. Approve the plugin in Xcode first.

```sh
xcodebuild -project KlassTerm.xcodeproj -scheme KlassTerm -configuration Debug -destination 'platform=macOS,arch=arm64' -onlyUsePackageVersionsFromResolvedFile build
xcodebuild -project KlassTerm.xcodeproj -scheme KlassTerm -configuration Debug -destination 'platform=macOS,arch=arm64' -onlyUsePackageVersionsFromResolvedFile test -only-testing:KlassTermTests -parallel-testing-enabled NO
```

Install and authenticate the Claude Code or Codex CLI to run its sessions. Shell panes work independently of either CLI. If you already use Flightdeck, see the [local migration guide](docs/import-flightdeck.md).

## Contributing

Open an issue with your macOS and Xcode versions, steps to reproduce, and the expected behavior. Keep session transcripts, credentials, and personal paths out of reports. For changes, open a pull request with the affected behavior and what you verified.

Report vulnerabilities privately through **Security → Report a vulnerability** in the GitHub repository.

See the [macOS release guide](docs/release.md) for Developer ID signing and DMG packaging.

## License and branding

KlassTerm is available under the [MIT License](LICENSE). See [Third-Party Notices](THIRD-PARTY-NOTICES.txt) for bundled dependencies.

Forks may describe themselves as based on KlassTerm. If you distribute a modified build, use a distinct app name, icon, and bundle identifier so people can identify its publisher and install it alongside the official app.
