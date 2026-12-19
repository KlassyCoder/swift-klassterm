# KlassTerm

KlassTerm is a native macOS terminal workspace for Claude Code, Codex, and your login shell. A workstream groups the panes for one task, even when those panes belong to different repositories or Git worktrees. For example, you can keep a Codex session in a frontend worktree, a Claude Code session in a backend repository, and a shell for running tests in the same workstream.

[**Download the macOS beta**](https://github.com/KlassyCoder/swift-klassterm/releases/tag/v1.0.0-beta.1)

![The Product filters workstream with running Claude Code, Codex, and Terminal panes](https://cdn.klassterm.com/v1.0.0-beta.1/klassterm-mixed-workstream.png)

## Features

- **Workstreams and panes.** Register project folders, group related panes by task, and move workstreams between windows. Each terminal pane has its own working directory and runs in an embedded pseudoterminal.
- **Saved sessions.** Reopen a workstream and resume a Claude Code or Codex conversation when its CLI session is still available. Reopened shell panes start a fresh login shell in the saved folder.
- **Attention and usage.** See when an agent pane needs input or has finished. Check available Claude Code and Codex usage limits from the workspace.
- **Peer messaging.** Agents in KlassTerm can discover workstreams and sessions, exchange messages, and check usage through the built-in `klassterm` MCP server.
- **Session MCP servers.** New Claude Code and Codex panes start with no servers selected from the KlassTerm catalog. Click **MCP Servers…** in the **New Pane…** dialog, or choose **MCP Servers…** from a pane’s menu, to pick individual servers or **Reset to Inherited**. When adding or editing a stdio or Streamable HTTP server in **Settings → MCP Servers**, **Test Connection** tries the MCP handshake with your current draft. You can save a valid draft even if the test fails.
- **API chat.** Open a chat pane with an enabled provider and model configured in **Settings → AI Providers**. API chat has its own saved conversations.

![KlassTerm’s New Pane chooser with Claude Code, Codex, and Terminal options and three demo projects](https://cdn.klassterm.com/v1.0.0-beta.1/klassterm-new-pane.png)

## First run

KlassTerm requires macOS 14 or later. For an agent pane, install the CLI you want to use, sign in through that CLI, and make sure it runs in your terminal. Shell panes work without either CLI. [Claude Code setup](https://code.claude.com/docs/en/quickstart) · [Codex CLI setup](https://developers.openai.com/codex/cli)

1. Launch KlassTerm and choose **Workstream → New Workstream…** or click the toolbar’s **+** button.
2. Choose **Pane → New Pane…** (`⌘T`). Select the workstream and use the **Type** control to choose **Claude Code**, **Codex**, **Terminal**, or **API Chat** for the new pane.
3. Select a registered project and click **Open** (or double-click the project), or use **Add Folder…** to register and select a folder, then **Open**. Repeat for the other repositories, worktrees, or shells you want in the workstream.
4. Use **Open Workstream** in the toolbar to return to saved work. In a dormant agent pane, choose **Resume** to continue its saved conversation.

| Shortcut | Action |
| --- | --- |
| `⇧⌘N` | Create a workstream |
| `⌘T` | Open a new pane |
| `⌘1`–`⌘9` | Select a pane by its sidebar position |
| `⇧⌘]` / `⇧⌘[` | Cycle through panes |

### Moving from Flightdeck

The one-time importer copies projects, workstreams, panes, saved session IDs, and supported preferences into the regular KlassTerm app. Start with the dry run and follow the instructions before opening KlassTerm for the first time. [Flightdeck migration guide](docs/import-flightdeck.md)

### Local data

KlassTerm stores its workspace in a local SQLite database under `~/Library/Application Support/com.klassconcepts.KlassTerm/`. Debug builds use a separate `com.klassconcepts.KlassTerm.debug` location. Secure values managed in KlassTerm are stored in the macOS Keychain. The CLIs keep their own conversation histories, which KlassTerm uses when resuming their sessions. API chat sends prompts to the provider configured for that pane.

## Build from source

The build was verified with Xcode 27.2 on Apple silicon. Use full Xcode and install its **Metal Toolchain** from Xcode Settings or by running `xcodebuild -downloadComponent MetalToolchain`. Clone into a directory whose path contains no symlinks so the source-scanning tests can locate their fixtures.

```sh
git clone https://github.com/KlassyCoder/swift-klassterm.git
cd swift-klassterm
open KlassTerm.xcodeproj
```

Select the shared **KlassTerm** scheme and run it on **My Mac**. On the first build, review and approve SwiftTerm’s build tool plugin if Xcode prompts. Local builds can use ad-hoc signing without an Apple Developer team.

### Command-line build and tests

```sh
xcodebuild -project KlassTerm.xcodeproj -scheme KlassTerm -configuration Debug \
  -destination 'platform=macOS,arch=arm64' -onlyUsePackageVersionsFromResolvedFile build

xcodebuild -project KlassTerm.xcodeproj -scheme KlassTerm -configuration Debug \
  -destination 'platform=macOS,arch=arm64' -onlyUsePackageVersionsFromResolvedFile \
  test -only-testing:KlassTermTests -parallel-testing-enabled NO

python3 -B -m unittest discover -s scripts -p test_import_flightdeck.py
```

### Local preview DMG

Run `scripts/release.sh --build` from a signed-in macOS desktop to create an ad-hoc signed preview in `build/Preview/`. macOS may ask your terminal for permission to control Finder while laying out the DMG. [Developer ID signing and distribution guide](docs/release.md)

## Source layout

| Directory | Contents |
| --- | --- |
| [`KlassTerm/App`](KlassTerm/App/) and [`KlassTerm/UI`](KlassTerm/UI/) | App lifecycle, menus, workstream sidebar, and settings |
| [`KlassTerm/Session`](KlassTerm/Session/) and [`KlassTerm/Terminal`](KlassTerm/Terminal/) | CLI launch and resume, terminal rendering, and child process ownership |
| [`KlassTerm/Workspace`](KlassTerm/Workspace/) and [`KlassTerm/Store`](KlassTerm/Store/) | Workspace state, project and worktree records, and SQLite storage |
| [`KlassTerm/Attention`](KlassTerm/Attention/) and [`KlassTerm/Messaging`](KlassTerm/Messaging/) | CLI hooks, attention status, peer messages, and MCP tools |
| [`KlassTermTests`](KlassTermTests/) and [`KlassTermUITests`](KlassTermUITests/) | Unit and UI tests |

## Contributing

For a bug report, include your macOS and Xcode versions, the pane type and CLI version when relevant, steps to reproduce, and what you expected to happen. Use synthetic examples in place of session transcripts, credentials, and personal paths. For pull requests, describe the user-visible change and the build, tests, or manual checks you ran. [GitHub issues](https://github.com/KlassyCoder/swift-klassterm/issues)

Report security vulnerabilities privately through **Report a vulnerability** on the repository’s Security page. [GitHub security advisories](https://github.com/KlassyCoder/swift-klassterm/security/advisories)

## License and branding

KlassTerm is available under the [MIT License](LICENSE). See [Third-Party Notices](THIRD-PARTY-NOTICES.txt) for bundled dependencies.

Forks may describe themselves as based on KlassTerm. If you distribute a modified build, use a distinct app name, icon, and bundle identifier so people can identify its publisher and install it alongside the official app.
