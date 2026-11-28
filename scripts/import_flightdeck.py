#!/usr/bin/env python3
"""Prepare a local, one-time Flightdeck import for KlassTerm on macOS."""

import argparse
from contextlib import closing
import ctypes
from datetime import datetime, timezone
import fcntl
import json
import os
from pathlib import Path
import plistlib
import sqlite3
import subprocess
import sys
import tempfile
import time

FLIGHTDECK_DOMAIN = "com.klassconcepts.Flightdeck"
KLASSTERM_DOMAIN = "com.klassconcepts.KlassTerm"
SUPPORTED_MIGRATIONS = (
    "v1",
    "v1_import_legacy_json",
    "v2_worktree",
    "v3_worktree_disk_cleanup",
    "v4_window",
    "v5_pane_cli",
    "v6_environment_variable",
    "v7_pane_session_title",
    "v8_display_profile",
    "v9_workstream_closed",
    "v10_workstream_default_project",
    "v11_api_chat",
    "v12_mcp_server",
    "v13_peer_message",
    "v14_peer_auto_deliver_default",
    "v14_mcp_server_projects",
    "v15_codex_auto_compaction",
    "v16_session_prompt_schedule",
    "v17_weekly_usage_prompt_trigger",
)
PREFERENCE_KEYS = {
    "FlightdeckClaudePath": "KlassTermClaudePath",
    "FlightdeckCodexPath": "KlassTermCodexPath",
    "FlightdeckShellPath": "KlassTermShellPath",
    "FlightdeckGitPath": "KlassTermGitPath",
    "FlightdeckLastFolderPickerDirectory": "KlassTermLastFolderPickerDirectory",
    "settings.selectedTab": "settings.selectedTab",
}


class ImportErrorDetail(Exception):
    pass


def read_preferences(domain):
    result = subprocess.run(
        ["/usr/bin/defaults", "export", domain, "-"], capture_output=True, check=True
    )
    return plistlib.loads(result.stdout)


def importable_preferences(preferences):
    return {
        new: preferences[old]
        for old, new in PREFERENCE_KEYS.items()
        if isinstance(preferences.get(old), str)
    }


def write_preferences(domain, preferences):
    subprocess.run(
        ["/usr/bin/defaults", "import", domain, "-"],
        input=plistlib.dumps(preferences), capture_output=True, check=True,
    )


def require_apps_closed():
    for executable in ("Flightdeck", "KlassTerm"):
        result = subprocess.run(
            ["/usr/bin/pgrep", "-x", executable], stdout=subprocess.DEVNULL, check=False
        )
        if result.returncode == 0:
            raise ImportErrorDetail(f"Quit {executable} before applying the import.")
        if result.returncode != 1:
            raise ImportErrorDetail(f"Could not check whether {executable} is running.")


def validate_schema(db):
    rows = db.execute("SELECT identifier FROM grdb_migrations ORDER BY rowid").fetchall()
    applied = tuple(row[0] for row in rows)
    if not applied or applied != SUPPORTED_MIGRATIONS[:len(applied)]:
        raise ImportErrorDetail("The Flightdeck database schema is unsupported by this importer.")
    return frozenset(applied)


def backup_database(source, destination):
    destination.touch(mode=0o600, exist_ok=False)
    deadline = time.monotonic() + 30

    def progress(_status, _remaining, _total):
        if time.monotonic() > deadline:
            raise ImportErrorDetail("The SQLite snapshot timed out. Quit Flightdeck and retry.")

    with closing(sqlite3.connect(source.as_uri() + "?mode=ro", uri=True)) as original:
        with closing(sqlite3.connect(destination)) as copy:
            original.backup(copy, pages=128, progress=progress)


def prepare_database(source, payload):
    destination = payload / "klassterm.sqlite"
    backup_database(source, destination)
    with closing(sqlite3.connect(destination)) as db:
        # Publish a self-contained database file even if Flightdeck used WAL.
        mode = db.execute("PRAGMA journal_mode = DELETE").fetchone()[0]
        if mode != "delete":
            raise ImportErrorDetail("Could not prepare a self-contained SQLite snapshot.")
        db.row_factory = sqlite3.Row
        db.execute("PRAGMA foreign_keys = ON")
        migrations = validate_schema(db)
        with db:
            archived = archive_automations(db, migrations)
            pending, auto_delivery = disarm_deliveries(db, migrations)
            clear_keychain_tombstones(db, migrations)
        if db.execute("PRAGMA quick_check").fetchone()[0] != "ok":
            raise ImportErrorDetail("The imported database failed its SQLite integrity check.")
        if db.execute("PRAGMA foreign_key_check").fetchone() is not None:
            raise ImportErrorDetail("The imported database contains an invalid reference.")
        counts = {
            "workstreams": db.execute("SELECT count(*) FROM workstream").fetchone()[0],
            "panes": db.execute("SELECT count(*) FROM pane").fetchone()[0],
        }

    if any(archived.values()) or any(auto_delivery.values()):
        archived["peer_auto_delivery"] = auto_delivery
        archive = payload / "paused-flightdeck-automations.json"
        with open(archive, "x", encoding="utf-8", opener=owner_only) as out:
            json.dump(archived, out, ensure_ascii=False, indent=2)
            out.write("\n")
    return dict(counts, schedules=len(archived["schedules"]),
                weekly_triggers=len(archived["weekly_triggers"]), pending_deliveries=pending)


def owner_only(path, flags):
    return os.open(path, flags, 0o600)


def archive_automations(db, migrations):
    definitions = {"schedules": [], "weekly_triggers": []}
    versions = (
        ("v16_session_prompt_schedule", "schedules", "panePromptSchedule",
         "a.body, a.startAt, a.endAt, a.intervalSeconds"),
        ("v17_weekly_usage_prompt_trigger", "weekly_triggers", "paneUsagePromptTrigger",
         "a.body, a.remainingPercent, a.removeAfterDelivery, a.source"),
    )
    for migration, name, table, fields in versions:
        if migration in migrations:
            definitions[name] = [
                dict(row) for row in db.execute(
                    f"SELECT w.name AS workstream, p.displayName AS pane, a.paneId, {fields} "
                    f"FROM {table} a JOIN pane p ON a.paneId = p.id "
                    "JOIN workstream w ON p.workstreamId = w.id ORDER BY w.name, p.ordinal, a.paneId"
                )
            ]
            db.execute(f"DELETE FROM {table}")
    return definitions


def disarm_deliveries(db, migrations):
    settings = {"default": False, "pane_overrides": []}
    if "v13_peer_message" not in migrations:
        return 0, settings
    timestamp = datetime.now(timezone.utc).strftime("%Y-%m-%d %H:%M:%S.%f")[:-3]
    cursor = db.execute(
        "UPDATE peerMessage SET state = CASE state WHEN 'offered' THEN 'unconfirmed' "
        "ELSE 'dismissed' END, terminalAt = ? WHERE state IN ('queued', 'offered')",
        (timestamp,),
    )
    settings["pane_overrides"] = [
        dict(row) for row in db.execute(
            "SELECT w.name AS workstream, p.displayName AS pane, o.paneId, o.autoDeliverWhenIdle "
            "FROM panePeerMessaging o JOIN pane p ON o.paneId = p.id "
            "JOIN workstream w ON p.workstreamId = w.id ORDER BY w.name, p.ordinal, o.paneId"
        )
    ]
    db.execute("UPDATE panePeerMessaging SET autoDeliverWhenIdle = 0")
    if "v14_peer_auto_deliver_default" in migrations:
        value = db.execute("SELECT autoDeliverWhenIdleDefault FROM appState WHERE id = 1").fetchone()
        settings["default"] = bool(value and value[0])
        db.execute("UPDATE appState SET autoDeliverWhenIdleDefault = 0")
    return cursor.rowcount, settings


def clear_keychain_tombstones(db, migrations):
    for migration, table in (
        ("v6_environment_variable", "environment_secret_tombstone"),
        ("v11_api_chat", "ai_provider_secret_tombstone"),
        ("v12_mcp_server", "mcp_secret_tombstone"),
    ):
        if migration in migrations:
            db.execute(f"DELETE FROM {table}")


def publish_exclusively(payload, destination):
    # Darwin's RENAME_EXCL rejects even an empty destination that appeared
    # since the preflight. The prepared files become visible together.
    rename_excl = 0x00000004
    rename = ctypes.CDLL(None, use_errno=True).renamex_np
    rename.argtypes = (ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint)
    rename.restype = ctypes.c_int
    if rename(os.fsencode(payload), os.fsencode(destination), rename_excl):
        error = ctypes.get_errno()
        raise OSError(error, os.strerror(error), destination)


def apply_import(payload, destination, preferences):
    lock = os.open(destination.parent, os.O_RDONLY | os.O_DIRECTORY)
    try:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as error:
            raise ImportErrorDetail("Another KlassTerm import is already running.") from error
        require_apps_closed()
        if os.path.lexists(destination):
            raise ImportErrorDetail("KlassTerm already has a state directory. Import only before its first launch.")
        original = read_preferences(KLASSTERM_DOMAIN)
        if set(original).intersection(preferences):
            raise ImportErrorDetail("KlassTerm already has preferences that this import would replace.")
        if preferences:
            write_preferences(KLASSTERM_DOMAIN, {**original, **preferences})
        try:
            require_apps_closed()
            publish_exclusively(payload, destination)
        except BaseException:
            if preferences and payload.exists():
                write_preferences(KLASSTERM_DOMAIN, original)
            raise
    finally:
        os.close(lock)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--apply", action="store_true", help="Install the import before KlassTerm's first launch.")
    options = parser.parse_args()
    support = Path.home() / "Library" / "Application Support"
    source = support / FLIGHTDECK_DOMAIN / "flightdeck.sqlite"
    destination = support / KLASSTERM_DOMAIN

    try:
        if not source.is_file():
            raise ImportErrorDetail("Could not find the installed Flightdeck database.")
        if options.apply:
            require_apps_closed()
            if os.path.lexists(destination):
                raise ImportErrorDetail("KlassTerm already has a state directory. Import only before its first launch.")
        preferences = importable_preferences(read_preferences(FLIGHTDECK_DOMAIN))
        with tempfile.TemporaryDirectory(
            prefix=".klassterm-import-", dir=support if options.apply else None
        ) as temp_dir:
            payload = Path(temp_dir) / "payload"
            payload.mkdir(mode=0o700)
            summary = prepare_database(source, payload)
            if options.apply:
                apply_import(payload, destination, preferences)
        print("Import installed." if options.apply else "Dry run passed.")
        for label, count in summary.items():
            print(f"{label.replace('_', ' ').capitalize()}: {count}")
        print(f"Preferences: {len(preferences)}")
    except (ImportErrorDetail, OSError, sqlite3.Error, subprocess.SubprocessError, plistlib.InvalidFileException) as error:
        print(f"Import failed: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
