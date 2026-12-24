# KlassTerm

KlassTerm is a native macOS terminal workspace for Claude Code, Codex, Hermes Agent, and your login shell. A workstream groups the panes for one task, even when those panes belong to different repositories or Git worktrees. For example, you can keep a Codex session in a frontend worktree, a Claude Code session in a backend repository, and a shell for running tests in the same workstream.

[**Download the macOS beta**](https://github.com/KlassyCoder/swift-klassterm/releases/tag/v1.0.0-beta.1)

![The Product filters workstream with running Claude Code, Codex, and Terminal panes](https://cdn.klassterm.com/v1.0.0-beta.1/klassterm-mixed-workstream.png)

## Features

- **Workstreams and panes.** Register project folders, group related panes by task, and move workstreams between windows. Each terminal pane has its own working directory and runs in an embedded pseudoterminal.
- **Saved sessions.** Reopen a workstream and resume a Claude Code, Codex, or Hermes Agent conversation when its CLI session is still available. Reopened shell panes start a fresh login shell in the saved folder.
- **Attention and usage.** See when an agent pane needs input or has finished. Check available Claude Code and Codex usage limits from the workspace. Hermes Agent panes have neither; see [Hermes Agent panes](#hermes-agent-panes).
- **Peer messaging.** Claude Code and Codex agents in KlassTerm can discover workstreams and sessions, exchange messages, and check usage through the built-in `klassterm` MCP server.
- **Session MCP servers.** New Claude Code and Codex panes start with no servers selected from the KlassTerm catalog. Click **MCP Servers…** in the **New Pane…** dialog, or choose **MCP Servers…** from a pane’s menu, to pick individual servers or **Reset to Inherited**. When adding or editing a stdio or Streamable HTTP server in **Settings → MCP Servers**, **Test Connection** tries the MCP handshake with your current draft. You can save a valid draft even if the test fails.
- **API chat.** Open a chat pane with an enabled provider and model configured in **Settings → AI Providers**. API chat has its own saved conversations.

![KlassTerm’s New Pane chooser with Claude Code, Codex, and Terminal options and three demo projects](https://cdn.klassterm.com/v1.0.0-beta.1/klassterm-new-pane.png)

## First run

KlassTerm requires macOS 14 or later. For an agent pane, install the CLI you want to use, sign in through that CLI, and make sure it runs in your terminal. Shell panes work without any of them. [Claude Code setup](https://code.claude.com/docs/en/quickstart) · [Codex CLI setup](https://developers.openai.com/codex/cli)

1. Launch KlassTerm and choose **Workstream → New Workstream…** or click the toolbar’s **+** button.
2. Choose **Pane → New Pane…** (`⌘T`). Select the workstream and use the **Type** control to choose **Claude Code**, **Codex**, **Hermes Agent**, **Terminal**, or **API Chat** for the new pane.
3. Select a registered project and click **Open** (or double-click the project), or use **Add Folder…** to register and select a folder, then **Open**. Repeat for the other repositories, worktrees, or shells you want in the workstream.
4. Use **Open Workstream** in the toolbar to return to saved work. In a dormant agent pane, choose **Resume** to continue its saved conversation.

| Shortcut | Action |
| --- | --- |
| `⇧⌘N` | Create a workstream |
| `⌘T` | Open a new pane |
| `⌘1`–`⌘9` | Select a pane by its sidebar position |
| `⇧⌘]` / `⇧⌘[` | Cycle through panes |

### Hermes Agent panes

Hermes Agent runs its sessions in its own shared background gateway, not in the process KlassTerm starts, so KlassTerm cannot configure a Hermes pane the way it configures Claude Code and Codex panes. A Hermes pane has:

- no attention (needs-you) signal;
- no peer messaging and no `klassterm` MCP server;
- no per-pane MCP servers; Hermes uses the MCP servers in your Hermes configuration;
- no usage display;
- none of KlassTerm's environment variables, including the ones from **Settings → Environment**. The Environment settings apply to Claude Code, Codex, and Terminal panes only. Which Hermes profile a pane uses is Hermes's own choice (`hermes profile use`).

**Resume.** KlassTerm names each Hermes pane's session `KlassTerm <id> - do not rename`. Do not rename that session or give the title to another session. If it was renamed, renaming it back can reconnect the pane, unless another session is titled with the pane's title followed by ` #` and anything (for example `#archive`), which wins over the exact title, or another session already holds the title.

- Resume follows the newest numbered branch of that title (`#2`, `#3`, and so on). After an unnamed `/branch` or `/rewind fork <n>` (Hermes requires the prompt number), that is normally the branch the pane is on. Going back to an older branch with `/resume` is not followed. A branch you name usually leaves the chain, so leave `/branch` unnamed to keep it in the pane; but if Hermes cannot apply the name (for example it is taken), the branch keeps its numbered title and Resume follows it while it does; Hermes's automatic titling can later replace that title, and then Resume no longer follows the branch. A branch made elsewhere, such as another terminal or Hermes Desktop, is followed too; if another client is actively using that session, Hermes can refuse it and the pane exits.
- `/new` and an in-pane `/resume` of a different session are not followed. The next Resume returns to the titled conversation.
- The title is looked up in whichever Hermes profile is active when the pane starts. A profile without it fails to resume, and a profile that holds a copy (for example after an import) opens that copy.
- "Newest" is Hermes's own ordering, so the result can surprise you. Compression of an older branch can make it outrank a later one. A `/branch` that fails partway can leave a numbered copy that Resume prefers. An imported or repaired Hermes store can carry a numbered copy of the title, and a session whose id equals the title can shadow the titled session. If Resume opens the wrong conversation, check the session list in Hermes.

**Closing and stopping.** Closing a Hermes pane, restarting it, stopping or deleting a workstream that has one, or quitting KlassTerm disconnects the viewer. A Hermes turn that is running may continue in the gateway after any of these and may keep changing files. KlassTerm warns only when Close Workstream or Delete Workstream would stop a running Hermes pane, and in the close-pane prompt that offers to remove the pane's worktree. A Hermes pane with no KlassTerm-owned worktree closes with no prompt. A dormant or exited Hermes pane whose earlier turn is still running gets no warning from Close Workstream or Delete Workstream, and Delete Workstream can still say its worktrees stay unmodified in that case. Closing such a pane that owns a KlassTerm worktree still shows the Hermes line in the worktree-removal prompt. Removing a worktree later from **Manage Worktrees** gives no Hermes warning, so remove a worktree only after its Hermes turn has finished.

**Executable path.** KlassTerm looks for the `hermes` executable in the usual install locations. To use a different one, set the `KlassTermHermesPath` preference:

```sh
defaults write com.klassconcepts.KlassTerm KlassTermHermesPath /path/to/hermes
```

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
