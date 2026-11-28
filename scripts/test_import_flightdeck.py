import json
from pathlib import Path
import re
import sqlite3
import stat
import tempfile
import unittest
from unittest.mock import patch

import import_flightdeck as importer


class ImportFlightdeckTests(unittest.TestCase):
    def test_supported_migrations_match_the_app(self):
        schema = Path(__file__).resolve().parents[1] / "KlassTerm/Store/KlassTermSchema.swift"
        identifiers = re.findall(r'registerMigration\("([^"]+)"\)', schema.read_text())
        self.assertEqual(tuple(identifiers), importer.SUPPORTED_MIGRATIONS)

    def test_snapshot_preserves_data_and_pauses_automation(self):
        for weekly in (False, True):
            with self.subTest(weekly=weekly), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                source, payload = root / "flightdeck.sqlite", root / "payload"
                payload.mkdir()
                with sqlite3.connect(source) as live:
                    self.make_source(live, weekly)
                    live.execute("PRAGMA journal_mode=WAL")
                    live.execute("PRAGMA wal_autocheckpoint=0")
                    live.execute("UPDATE pane SET sessionId='saved-wal-session'")
                    live.commit()
                    self.assertGreater((root / "flightdeck.sqlite-wal").stat().st_size, 0)
                    self.assertEqual(importer.prepare_database(source, payload), {
                        "workstreams": 1, "panes": 1, "schedules": 1,
                        "weekly_triggers": int(weekly), "pending_deliveries": 2,
                    })
                    self.assertEqual(live.execute("SELECT count(*) FROM panePromptSchedule").fetchone()[0], 1)
                    self.assertEqual(live.execute("SELECT state FROM peerMessage ORDER BY id").fetchall(),
                                     [("queued",), ("offered",), ("delivered",)])
                with sqlite3.connect(payload / "klassterm.sqlite") as copied:
                    self.assertEqual(copied.execute("SELECT sessionId FROM pane").fetchone()[0], "saved-wal-session")
                    self.assertEqual(copied.execute("SELECT state FROM peerMessage ORDER BY id").fetchall(),
                                     [("dismissed",), ("unconfirmed",), ("delivered",)])
                    for table in ("panePromptSchedule", "environment_secret_tombstone",
                                  "ai_provider_secret_tombstone", "mcp_secret_tombstone"):
                        self.assertEqual(copied.execute(f"SELECT count(*) FROM {table}").fetchone()[0], 0)
                    if weekly:
                        self.assertEqual(copied.execute("SELECT count(*) FROM paneUsagePromptTrigger").fetchone()[0], 0)
                    self.assertEqual(copied.execute("SELECT autoDeliverWhenIdle FROM panePeerMessaging").fetchone()[0], 0)
                    self.assertEqual(copied.execute("SELECT autoDeliverWhenIdleDefault FROM appState").fetchone()[0], 0)
                archive = payload / "paused-flightdeck-automations.json"
                saved = json.loads(archive.read_text())
                self.assertEqual(saved["schedules"][0]["body"], "fixture schedule")
                self.assertEqual(saved["schedules"][0]["paneId"], "pane-1")
                self.assertEqual(len(saved["weekly_triggers"]), int(weekly))
                self.assertTrue(saved["peer_auto_delivery"]["default"])
                self.assertEqual(saved["peer_auto_delivery"]["pane_overrides"][0]["autoDeliverWhenIdle"], 1)
                for path in (archive, payload / "klassterm.sqlite"):
                    self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)

    def test_unknown_or_nonsequential_migration_is_refused(self):
        for identifiers in (("v1", "v18_unknown"), ("v1", "v2_worktree"), ()):
            with self.subTest(identifiers=identifiers), sqlite3.connect(":memory:") as db:
                db.execute("CREATE TABLE grdb_migrations(identifier TEXT PRIMARY KEY)")
                db.executemany("INSERT INTO grdb_migrations VALUES (?)", [(item,) for item in identifiers])
                with self.assertRaisesRegex(importer.ImportErrorDetail, "schema is unsupported"):
                    importer.validate_schema(db)

    def test_only_mapped_preferences_are_copied(self):
        self.assertEqual(importer.importable_preferences({
            "FlightdeckCodexPath": "/path/to/codex",
            "FlightdeckClaudePath": 0,
            "FlightdeckPerfProbe": True,
            "settings.selectedTab": "environment",
            "other": "excluded",
        }), {
            "KlassTermCodexPath": "/path/to/codex",
            "settings.selectedTab": "environment",
        })

    def test_apply_publishes_once_and_preserves_existing_preferences(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            payload, destination = root / "payload", root / "destination"
            payload.mkdir()
            (payload / "klassterm.sqlite").write_bytes(b"fixture")
            prefs = {"new": "value"}
            with (
                patch.object(importer, "require_apps_closed"),
                patch.object(importer, "read_preferences", return_value={"existing": "preserved"}),
                patch.object(importer, "write_preferences") as write,
            ):
                importer.apply_import(payload, destination, prefs)
                write.assert_called_once_with(importer.KLASSTERM_DOMAIN, {"existing": "preserved", **prefs})
                self.assertEqual((destination / "klassterm.sqlite").read_bytes(), b"fixture")
                with self.assertRaisesRegex(importer.ImportErrorDetail, "already has a state directory"):
                    importer.apply_import(payload, destination, prefs)
                self.assertEqual(write.call_count, 1)

    def test_destination_race_restores_preferences_and_keeps_destination(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            payload, destination = root / "payload", root / "destination"
            payload.mkdir()
            original = {"existing": "safe"}
            publish = importer.publish_exclusively

            def race(source, target):
                target.mkdir()
                publish(source, target)

            with (
                patch.object(importer, "require_apps_closed"),
                patch.object(importer, "read_preferences", return_value=original),
                patch.object(importer, "write_preferences") as write,
                patch.object(importer, "publish_exclusively", side_effect=race),
            ):
                with self.assertRaises(FileExistsError):
                    importer.apply_import(payload, destination, {"new": "value"})
                self.assertEqual(write.call_count, 2)
                write.assert_called_with(importer.KLASSTERM_DOMAIN, original)
                self.assertTrue(payload.is_dir())
                self.assertTrue(destination.is_dir())

    @staticmethod
    def make_source(db, weekly):
        db.executescript("""
            CREATE TABLE grdb_migrations (identifier TEXT PRIMARY KEY);
            CREATE TABLE workstream (id TEXT PRIMARY KEY, name TEXT);
            CREATE TABLE pane (id TEXT PRIMARY KEY, workstreamId TEXT REFERENCES workstream(id),
                               displayName TEXT, ordinal INTEGER, sessionId TEXT);
            CREATE TABLE panePromptSchedule (paneId TEXT REFERENCES pane(id), body TEXT,
                                             startAt TEXT, endAt TEXT, intervalSeconds INTEGER);
            CREATE TABLE panePeerMessaging (paneId TEXT REFERENCES pane(id), autoDeliverWhenIdle INTEGER);
            CREATE TABLE peerMessage (id INTEGER PRIMARY KEY, state TEXT, terminalAt TEXT);
            CREATE TABLE appState (id INTEGER PRIMARY KEY, autoDeliverWhenIdleDefault INTEGER);
            CREATE TABLE environment_secret_tombstone (account TEXT);
            CREATE TABLE ai_provider_secret_tombstone (account TEXT);
            CREATE TABLE mcp_secret_tombstone (account TEXT);
            INSERT INTO workstream VALUES ('work-1', 'Fixture workstream');
            INSERT INTO pane VALUES ('pane-1', 'work-1', 'Fixture pane', 0, 'session');
            INSERT INTO panePromptSchedule VALUES ('pane-1', 'fixture schedule', '2026-11-01', NULL, 60);
            INSERT INTO panePeerMessaging VALUES ('pane-1', 1);
            INSERT INTO appState VALUES (1, 1);
            INSERT INTO peerMessage VALUES (1, 'queued', NULL), (2, 'offered', NULL), (3, 'delivered', '2026-11-01');
            INSERT INTO environment_secret_tombstone VALUES ('fixture');
            INSERT INTO ai_provider_secret_tombstone VALUES ('fixture');
            INSERT INTO mcp_secret_tombstone VALUES ('fixture');
        """)
        if weekly:
            db.executescript("""
                CREATE TABLE paneUsagePromptTrigger (paneId TEXT REFERENCES pane(id), body TEXT,
                    remainingPercent INTEGER, removeAfterDelivery INTEGER, source TEXT);
                INSERT INTO paneUsagePromptTrigger VALUES ('pane-1', 'fixture trigger', 15, 1, '{}');
            """)
        migrations = importer.SUPPORTED_MIGRATIONS if weekly else importer.SUPPORTED_MIGRATIONS[:-1]
        db.executemany("INSERT INTO grdb_migrations VALUES (?)", [(identifier,) for identifier in migrations])
        db.commit()
