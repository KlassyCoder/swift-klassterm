# Import Flightdeck data into KlassTerm

From the KlassTerm repository, run a dry run with Python 3 on macOS:

```sh
python3 scripts/import_flightdeck.py
```

The dry run checks compatibility and summarizes a temporary snapshot. To install the snapshot, quit Flightdeck and KlassTerm, then run this before launching KlassTerm for the first time:

```sh
python3 scripts/import_flightdeck.py --apply
```

The import targets the regular KlassTerm app. It copies the installed Flightdeck database and supported app preferences. This includes workstreams, projects, layouts, panes, saved session IDs and worktree paths, API chat history, and environment, provider and MCP settings. The CLI transcripts and Git worktrees stay in their existing locations. Resume a saved Claude Code and Codex session in KlassTerm to confirm each can find its transcript.

Re-enter secure environment, provider and MCP values in KlassTerm Settings as needed. They were stored in Flightdeck's Keychain services.

Imported peer auto-delivery starts off. Queued messages are dismissed and offered messages become unconfirmed. If Flightdeck had schedules, weekly triggers, or peer auto-delivery settings, review `~/Library/Application Support/com.klassconcepts.KlassTerm/paused-flightdeck-automations.json`. Recreate the automations or enable auto-delivery in KlassTerm after review. The archive contains private prompt text and should stay local.
