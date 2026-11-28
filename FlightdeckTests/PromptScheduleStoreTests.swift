import Foundation
import GRDB
import Testing
@testable import Flightdeck

@MainActor
@Suite("Prompt schedule atomic persistence and recovery")
struct PromptScheduleStoreTests {
    private typealias F = PromptScheduleStoreFixture
    private static var now: Date { F.now }

    private func outcome(_ command: PromptScheduleCommand, in world: F, at now: Date = F.now) -> Result<PromptScheduleMutation, PromptScheduleError> {
        do { return .success(try world.store.applyPromptSchedule(command, at: now)) }
        catch let error as PromptScheduleError { return .failure(error) }
        catch is PromptScheduleStubNotImplemented { return .failure(.unavailable) }
        catch { return .failure(.persistenceFailed) }
    }

    private func offered(_ message: PeerMessageRecord, in world: F, at now: Date = F.now) throws {
        let recipientPaneID = try #require(message.recipientPaneID)
        let endpoint = try #require(world.directory.peerEndpoint(for: recipientPaneID))
        let result = world.center.receive(token: SpawnToken(hex: String(repeating: "a", count: 64)), pane: PeerMessagingFixtures.target(for: endpoint), toolUseID: "schedule-explicit-pull", at: now)
        try #require(result.text?.contains(message.body) == true, "fixture premise: explicit receive entered the production offer path")
        try #require(world.center.record(message.id)?.state == .offered, "fixture premise: center and SQLite both know this occurrence is offered")
        try #require(try world.store.loadAll().first { $0.id == message.id }?.state == .offered)
    }

    /// R7. Falsifier: ignore the persisted ordinal when wall time moves backward.
    @Test func persistedHighWaterSurvivesBackwardClockR7() throws {
        let world = try F.make()
        let saved = try world.save()
        let first = try world.admit(saved, at: Self.now.addingTimeInterval(120))
        try #require(first.occurrenceIndex == 2)
        try world.transition(first, to: .delivered, at: Self.now.addingTimeInterval(121))
        let (reopenedStore, reopened) = try world.reopen()
        let version = F.version(saved)
        for offset in [119.0, 120, 179] {
            #expect(reopened.admitScheduledPrompt(paneID: saved.paneID, expected: version, directory: world.directory, at: Self.now.addingTimeInterval(offset)) == .success(nil))
        }
        #expect(try reopenedStore.loadPromptSchedules().first?.lastAdmittedOrdinal == 2)
        let later = reopened.admitScheduledPrompt(paneID: saved.paneID, expected: version, directory: world.directory, at: Self.now.addingTimeInterval(180))
        let laterID = try #require(try? later.get())
        #expect(try reopenedStore.loadAll().first { $0.id == laterID }?.occurrenceIndex == 3)
        #expect(try reopenedStore.loadAll().count == 2)
    }

    /// R8. Falsifier: omit/rename v16, alter v15, or encode UUIDs as BLOBs.
    @Test func genuineV15UpgradeAndReopenR8() throws {
        let directory = TestScratch.root.appendingPathComponent("schedule-v15-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("flightdeck.sqlite")
        try FlightdeckSchema.migrateForTesting(fileURL: url, upTo: "v15_codex_auto_compaction")
        let oldQueue = try DatabaseQueue(path: url.path, configuration: FlightdeckDatabase.makeConfiguration())
        try #require(try oldQueue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM sqlite_master WHERE name = 'panePromptSchedule'") } == 0)
        let panes = GRDBWorkstreamStore(queue: oldQueue)
        let workstream = try panes.createWorkstream(name: "V15 preserved")
        let pane = PaneRecord(workstreamId: workstream.id, projectId: nil, folderPath: "/tmp/schedule-v15", displayName: "Before", ordinal: 0)
        _ = try panes.insertPane(pane)
        let oldID = PeerMessageID()
        let old = PeerMessagingFixtures.record(id: oldID, seq: 1, from: pane.id, to: pane.id, body: "old peer bytes\nkept", state: .delivered, createdAt: Self.now, terminalAt: Self.now)
        // Only v15 SQL may seed v15. The current store will use v16 columns in I1.
        try oldQueue.write { db in
            try db.execute(sql: """
                INSERT INTO peerMessage (id, senderPaneId, senderName, senderWorkstreamName, recipientPaneId,
                  recipientName, body, hop, state, createdAt, terminalAt)
                VALUES (?, ?, 'alice', 'alpha', ?, 'bert', 'old peer bytes
                kept', 1, 'delivered', ?, ?)
                """, arguments: [oldID.rawValue.uuidString.lowercased(), pane.id, pane.id, Self.now, Self.now])
        }
        try #require(try oldQueue.read { try String.fetchOne($0, sql: "SELECT seq || '|' || state || '|' || typeof(id) FROM peerMessage") } == "1|delivered|text")
        let database = try FlightdeckDatabase.open(fileURL: url, legacyRegistryURL: nil)
        try #require(!database.isReadOnly && database.openWarning == nil)
        let migrationCount = try database.queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM grdb_migrations WHERE identifier = 'v16_session_prompt_schedule'") }
        try #require(migrationCount == 1, "v16 must be recorded once by the real linked SQLite migrator")
        let store = GRDBPeerMessageStore(queue: database.queue)
        #expect(try store.loadAll() == [old])
        #expect(try store.loadAll().first?.origin == .peer)
        #expect(try store.loadAll().first?.scheduleID == nil)
        let center = MessageCenter(store: store, isReadOnly: false)
        center.load(now: Self.now)
        let saveResult = center.savePromptSchedule(paneID: pane.id, expected: nil, draft: F.draft(), at: Self.now)
        #expect(saveResult.map(\.revision) == .success(1))
        let saved = try #require(try? saveResult.get())
        let reopened = try FlightdeckDatabase.open(fileURL: url, legacyRegistryURL: nil)
        #expect(try GRDBPeerMessageStore(queue: reopened.queue).loadPromptSchedules() == [saved])
        let raw = try reopened.queue.read { try String.fetchOne($0, sql: "SELECT id || '|' || paneId || '|' || typeof(id) || '|' || typeof(paneId) || '|' || typeof(intervalSeconds) FROM panePromptSchedule") }
        #expect(raw == "\(saved.id.rawValue.uuidString.lowercased())|\(pane.id.rawValue.uuidString.lowercased())|text|text|integer")
        #expect(try reopened.queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM grdb_migrations WHERE identifier = 'v16_session_prompt_schedule'") } == 1)
        #expect(try GRDBPeerMessageStore(queue: reopened.queue).loadAll() == [old])
    }

    /// R9. Falsifier: permit shell/API/missing ownership, duplicate consent, or a cross-owner version.
    @Test func supportedOwnersUniqueConsentAndEndedStatusR9() throws {
        let world = try F.make()
        let a = try world.save()
        let b = try world.save(world.codex.id)
        try #require(a.paneID != b.paneID && a.id != b.id)
        let definition = a.definition
        #expect(outcome(.save(paneID: a.paneID, expected: nil, definition: definition), in: world) == .failure(.staleRevision))
        #expect(outcome(.cancel(paneID: b.paneID, expected: F.version(a)), in: world) == .failure(.staleRevision))
        for unsupported in [world.shell.id, world.apiChat.id] {
            #expect(outcome(.save(paneID: unsupported, expected: nil, definition: definition), in: world) == .failure(.unsupportedPane))
        }
        #expect(outcome(.save(paneID: PaneID(), expected: nil, definition: definition), in: world) == .failure(.paneGone))
        #expect(try world.store.loadPromptSchedules().count == 2)
        let endedDraft = F.draft(start: Self.now.addingTimeInterval(-120), end: Self.now.addingTimeInterval(-60))
        let ended = try world.save(world.codex.id, draft: endedDraft, expected: F.version(b))
        #expect(world.center.promptScheduleStatus(paneID: ended.paneID, at: Self.now) == .ended(ended))
        #expect(world.center.admitScheduledPrompt(paneID: ended.paneID, expected: F.version(ended), directory: world.directory, at: Self.now) == .success(nil))
        #expect(try world.persisted(a.paneID) == a)
    }

    /// R10. Falsifier: replace CAS with an unconditional upsert/delete.
    @Test func twoEditorsCannotOverwriteOrCancelTheWinnerR10() throws {
        let world = try F.make()
        let original = try world.save()
        let firstEditor = F.version(original)
        let secondEditor = F.version(original)
        try #require(firstEditor == secondEditor)
        let winner = try world.save(draft: F.draft(body: "Winner B"), expected: firstEditor)
        try #require(winner.id == original.id && winner.revision == 2)
        let staleSave = world.center.savePromptSchedule(paneID: original.paneID, expected: secondEditor, draft: F.draft(body: "Stale A"), at: Self.now)
        #expect(staleSave == .failure(.staleRevision))
        #expect(world.center.cancelPromptSchedule(paneID: original.paneID, expected: secondEditor, at: Self.now) == .failure(.staleRevision))
        #expect(try world.persisted(original.paneID) == winner)
        #expect(world.center.schedule(paneID: original.paneID) == winner)
        #expect(try world.store.loadAll().isEmpty)
    }

    /// R11. Falsifier: commit queued dismissal separately or publish memory before commit.
    @Test func injectedSQLiteFailureRollsBackEveryPartR11() throws {
        let world = try F.make()
        let saved = try world.save()
        let message = try world.admit(saved)
        let before = try #require(try world.persisted(saved.paneID))
        try #require(before.rateTokens == 5 && before.lastAdmittedOrdinal == 0)
        let recordsBefore = try world.store.loadAll()
        let revisionBefore = world.center.revision
        try world.database.queue.write { db in
            try db.execute(sql: """
                CREATE TRIGGER fail_schedule_after_dismissal BEFORE UPDATE ON panePromptSchedule
                WHEN NEW.body = 'replacement' AND EXISTS (
                  SELECT 1 FROM peerMessage WHERE state = 'dismissed' AND id = '\(message.id.rawValue.uuidString.lowercased())')
                BEGIN SELECT RAISE(ABORT, 'injected after queued dismissal'); END;
                """)
        }
        let failed = world.center.savePromptSchedule(paneID: saved.paneID, expected: F.version(saved), draft: F.draft(body: "replacement"), at: Self.now)
        #expect(failed == .failure(.persistenceFailed))
        #expect(try world.persisted(saved.paneID) == before)
        #expect(try world.store.loadAll() == recordsBefore)
        #expect(world.center.schedule(paneID: saved.paneID) == before)
        #expect(world.center.record(message.id) == message)
        #expect(world.center.revision == revisionBefore)
        let (reopened, _) = try world.reopen()
        #expect(try reopened.loadPromptSchedules() == [before])
        #expect(try reopened.loadAll() == recordsBefore)
        try world.database.queue.write { try $0.execute(sql: "DROP TRIGGER fail_schedule_after_dismissal") }
        let changed = try world.save(draft: F.draft(body: "replacement"), expected: F.version(saved))
        #expect(changed.definition.body == "replacement")
        #expect(changed.revision == 2 && changed.lastAdmittedOrdinal == nil)
        #expect(changed.rateTokens == before.rateTokens && changed.rateRefillAt == before.rateRefillAt)
        #expect(try world.store.loadAll().first { $0.id == message.id }?.state == .dismissed)
        #expect(world.center.record(message.id)?.state == .dismissed)
    }

    /// R12. Falsifier: split insert/cursor writes or omit either SQLite uniqueness backstop.
    @Test func committedOccurrenceSurvivesReopenWithoutDuplicatesR12() throws {
        let world = try F.make()
        let saved = try world.save()
        let message = try world.admit(saved)
        try #require(message.origin == .scheduledPrompt && message.scheduleID == saved.id && message.occurrenceIndex == 0)
        let before = try #require(try world.persisted(saved.paneID))
        let (reopenedStore, reopened) = try world.reopen()
        #expect(try reopenedStore.loadPromptSchedules() == [before])
        #expect(try reopenedStore.loadAll() == [message])
        #expect(reopened.schedule(paneID: saved.paneID) == before)
        #expect(reopened.admitScheduledPrompt(paneID: saved.paneID, expected: F.version(saved), directory: world.directory, at: Self.now) == .success(nil))
        #expect(try reopenedStore.loadAll() == [message])
        // Distinct ordinal/revision arms isolate the outstanding index from occurrence identity.
        for (ordinal, revision) in [(0, 1), (1, 1), (0, 2)] {
            var rejected = false
            do {
                try world.database.queue.write { db in
                    try db.execute(sql: """
                        INSERT INTO peerMessage (id, senderPaneId, senderName, senderWorkstreamName, recipientPaneId, recipientName,
                          body, hop, state, createdAt, origin, scheduleId, scheduleRevision, occurrenceIndex, expiresAt)
                        SELECT ?, senderPaneId, senderName, senderWorkstreamName, recipientPaneId, recipientName,
                          body, hop, state, createdAt, origin, scheduleId, ?, ?, expiresAt
                        FROM peerMessage WHERE id = ?
                        """, arguments: [UUID().uuidString.lowercased(), revision, ordinal, message.id.rawValue.uuidString.lowercased()])
                    try #require(db.changesCount == 1, "fixture premise: the INSERT SELECT found the real occurrence")
                }
            } catch let error as DatabaseError {
                #expect(error.extendedResultCode == .SQLITE_CONSTRAINT_UNIQUE, "a SQL syntax/column/FK/check error is not uniqueness evidence")
                rejected = error.extendedResultCode == .SQLITE_CONSTRAINT_UNIQUE
            }
            #expect(rejected, "SQLite must reject both duplicate occurrence identity and a second outstanding occurrence")
        }
        #expect(try reopenedStore.loadAll() == [message])
        // Once terminal, the outstanding index cannot mask a missing occurrence index.
        try world.transition(message, to: .delivered)
        var historicalDuplicateRejected = false
        do {
            try world.database.queue.write { db in
                try db.execute(sql: """
                    INSERT INTO peerMessage (id, senderPaneId, senderName, senderWorkstreamName, recipientPaneId, recipientName,
                      body, hop, state, createdAt, terminalAt, origin, scheduleId, scheduleRevision, occurrenceIndex, expiresAt)
                    SELECT ?, senderPaneId, senderName, senderWorkstreamName, recipientPaneId, recipientName,
                      body, hop, state, createdAt, terminalAt, origin, scheduleId, scheduleRevision, occurrenceIndex, expiresAt
                    FROM peerMessage WHERE id = ?
                    """, arguments: [UUID().uuidString.lowercased(), message.id.rawValue.uuidString.lowercased()])
                try #require(db.changesCount == 1, "fixture premise: terminal INSERT SELECT found its source")
            }
        } catch let error as DatabaseError {
            #expect(error.extendedResultCode == .SQLITE_CONSTRAINT_UNIQUE, "the historical occurrence must fail specifically on uniqueness")
            historicalDuplicateRejected = error.extendedResultCode == .SQLITE_CONSTRAINT_UNIQUE
        }
        #expect(historicalDuplicateRejected, "a terminal occurrence still has an immutable unique identity")
        #expect(try reopenedStore.loadAll().count == 1)
    }

    /// R13. Falsifier: leave queued content active or recall offered content; cases use independent databases.
    @Test(arguments: [PeerMessageState.queued, .offered])
    func cancellationSeparatesQueuedAndOfferedR13(_ state: PeerMessageState) throws {
        let world = try F.make()
        let target = try world.save()
        let other = try world.save(world.codex.id, draft: F.draft(body: "Unaffected consent"))
        let message = try world.admit(target)
        let otherMessage = try world.admit(other)
        let otherBefore = try #require(try world.persisted(other.paneID))
        if state == .offered { try offered(message, in: world) }
        try #require(world.center.record(message.id)?.state == state)
        let result = world.center.cancelPromptSchedule(paneID: target.paneID, expected: F.version(target), at: Self.now)
        let expected = PromptScheduleCancellation(dismissedQueuedCount: state == .queued ? 1 : 0, alreadyOfferedCount: state == .offered ? 1 : 0)
        #expect(result == .success(expected))
        #expect(try world.persisted(target.paneID) == nil)
        #expect(world.center.schedule(paneID: target.paneID) == nil)
        let retained = try #require(try world.store.loadAll().first { $0.id == message.id })
        #expect(retained.state == (state == .queued ? .dismissed : .offered))
        #expect(world.center.record(message.id) == retained)
        #expect(try world.persisted(other.paneID) == otherBefore)
        #expect(try world.store.loadAll().first { $0.id == otherMessage.id } == otherMessage)
        #expect(world.center.cancelPromptSchedule(paneID: target.paneID, expected: F.version(target), at: Self.now) == .failure(.staleRevision))
    }

    /// R14. Falsifier: expire only at an interval tick or admit at exclusive end.
    @Test(arguments: [PeerMessageState.queued, .offered])
    func exclusiveEndBetweenSlotsR14(_ state: PeerMessageState) throws {
        let world = try F.make()
        let end = Self.now.addingTimeInterval(30)
        let saved = try world.save(draft: F.draft(end: end))
        let early = try world.save(world.codex.id, draft: F.draft(body: "Before end permit", end: end))
        let message = try world.admit(saved)
        let earlyMessage = try world.admit(early)
        try offered(earlyMessage, in: world, at: end.addingTimeInterval(-1))
        if state == .offered { try offered(message, in: world, at: end.addingTimeInterval(-1)) }
        let before = try #require(try world.persisted(saved.paneID))
        try #require(try world.store.loadAll().first { $0.id == message.id }?.state == state)
        let result = try world.store.applyPromptSchedule(.expire(paneID: saved.paneID), at: end)
        #expect(result.changedMessages.map(\.id) == (state == .queued ? [message.id] : []))
        #expect(try world.store.loadAll().first { $0.id == message.id }?.state == (state == .queued ? .expired : .offered))
        #expect(try world.store.loadAll().first { $0.id == earlyMessage.id }?.state == .offered)
        #expect(try world.store.applyPromptSchedule(.admit(version: F.version(saved)), at: end).insertedMessage == nil)
        #expect(world.center.promptScheduleStatus(paneID: saved.paneID, at: end) == .ended(before))
        #expect(try world.persisted(saved.paneID) == before)
    }

    /// R15. Falsifier: key consent by name, copy it with a pane, or omit CASCADE/SET NULL.
    @Test func paneIdentityMoveRenameDuplicateAndDeleteR15() throws {
        let world = try F.make()
        let saved = try world.save()
        let message = try world.admit(saved)
        let before = try #require(try world.persisted(saved.paneID))
        try world.panes.renamePanes([saved.paneID: "Renamed"])
        let destination = try world.panes.createWorkstream(name: "Moved")
        try world.panes.movePane(id: saved.paneID, toWorkstream: destination.id)
        #expect(try world.persisted(saved.paneID) == before)
        let duplicate = PaneRecord(workstreamId: destination.id, projectId: nil, folderPath: world.claude.folderPath, displayName: "Renamed", ordinal: 0)
        _ = try world.panes.insertPane(duplicate)
        try #require(duplicate.id != saved.paneID)
        #expect(try world.persisted(duplicate.id) == nil)
        try world.panes.removePane(id: saved.paneID)
        #expect(try world.persisted(saved.paneID) == nil)
        let retained = try #require(try world.store.loadAll().first { $0.id == message.id })
        #expect(retained.recipientPaneID == nil)
        #expect(retained.scheduleID == saved.id && retained.body == message.body)
        #expect(try world.database.queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM pane WHERE id = ?", arguments: [duplicate.id]) } == 1)
        #expect(try world.database.queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM pragma_foreign_key_check") } == 0)
    }

    /// R16. Falsifier: enqueue every missed slot or re-admit the last terminal ordinal.
    @Test func missedSlotsCoalesceUntilStrictlyLaterSlotR16() throws {
        let world = try F.make()
        let saved = try world.save()
        let first = try world.admit(saved, at: Self.now.addingTimeInterval(300))
        try #require(first.occurrenceIndex == 5)
        for offset in [301.0, 360, 420, 480, 600] {
            #expect(world.center.admitScheduledPrompt(paneID: saved.paneID, expected: F.version(saved), directory: world.directory, at: Self.now.addingTimeInterval(offset)) == .success(nil))
        }
        #expect(try world.store.loadAll() == [first])
        #expect(try world.persisted(saved.paneID)?.lastAdmittedOrdinal == 5)
        try world.transition(first, to: .delivered, at: Self.now.addingTimeInterval(601))
        // A later clock read at the already-admitted slot still cannot replay it.
        #expect(world.center.admitScheduledPrompt(paneID: saved.paneID, expected: F.version(saved), directory: world.directory, at: Self.now.addingTimeInterval(359)) == .success(nil))
        let next = try world.admit(saved, at: Self.now.addingTimeInterval(660))
        #expect(next.occurrenceIndex == 11)
        #expect(try world.store.loadAll().count == 2)
        #expect(try world.persisted(saved.paneID)?.lastAdmittedOrdinal == 11)
    }

    /// R17. Falsifier: reset tokens on edit/reopen, share the pane bucket, or refill backward time.
    @Test func persistedScheduleRateBucketIsIndependentAndEditsDoNotRefillR17() throws {
        let world = try F.make()
        let sender = try #require(world.directory.peerEndpoint(for: world.codex.id))
        let peer = world.center.send(from: sender, toPaneID: world.claude.id, body: "peer bucket first", inReplyTo: nil, directory: world.directory, at: Self.now)
        try #require(peer.status == "queued")
        let saved = try world.save(draft: F.draft(interval: "1"))
        for index in 0..<6 {
            let instant = Self.now.addingTimeInterval(Double(index))
            let message = try world.admit(saved, at: instant)
            try #require(message.occurrenceIndex == Int64(index))
            try world.transition(message, to: .delivered, at: instant)
        }
        #expect(world.center.admitScheduledPrompt(paneID: saved.paneID, expected: F.version(saved), directory: world.directory, at: Self.now.addingTimeInterval(6)) == .success(nil))
        for index in 0..<5 {
            #expect(world.center.send(from: sender, toPaneID: world.claude.id, body: "peer remaining \(index)", inReplyTo: nil, directory: world.directory, at: Self.now).status == "queued")
        }
        #expect(world.center.send(from: sender, toPaneID: world.claude.id, body: "peer seventh", inReplyTo: nil, directory: world.directory, at: Self.now).refusal == .senderRateLimit)
        let spent = try #require(try world.persisted(saved.paneID))
        try #require(spent.rateTokens < 1)
        let (store, restored) = try world.reopen()
        #expect(try store.loadPromptSchedules() == [spent])
        let edit = restored.savePromptSchedule(paneID: saved.paneID, expected: F.version(spent), draft: F.draft(body: "Edited without refill", interval: "1"), at: Self.now.addingTimeInterval(6))
        let updated = try #require(try? edit.get())
        #expect(updated.id == spent.id && updated.revision == spent.revision + 1)
        #expect(updated.rateTokens == spent.rateTokens && updated.rateRefillAt == spent.rateRefillAt)
        #expect(restored.admitScheduledPrompt(paneID: saved.paneID, expected: F.version(updated), directory: world.directory, at: Self.now.addingTimeInterval(6)) == .success(nil))
        let admitted = restored.admitScheduledPrompt(paneID: saved.paneID, expected: F.version(updated), directory: world.directory, at: Self.now.addingTimeInterval(20))
        let id = try #require(try? admitted.get())
        let message = try #require(try store.loadAll().first { $0.id == id })
        try world.transition(message, to: .delivered, at: Self.now.addingTimeInterval(20))
        for offset in [10.0, 20, 21, 39] {
            #expect(restored.admitScheduledPrompt(paneID: saved.paneID, expected: F.version(updated), directory: world.directory, at: Self.now.addingTimeInterval(offset)) == .success(nil))
        }
        let refill = restored.admitScheduledPrompt(paneID: saved.paneID, expected: F.version(updated), directory: world.directory, at: Self.now.addingTimeInterval(40))
        #expect(refill.map { $0 != nil } == .success(true))
        #expect(try store.loadPromptSchedules().first?.rateRefillAt == Self.now.addingTimeInterval(40))
    }

    /// R18. Falsifier: count only schedule-origin backlog or record a refusal every blocked tick.
    @Test(arguments: [49, 50]) func sharedRecipientBacklogR18(_ count: Int) throws {
        let world = try F.make()
        var peers: [PeerMessageRecord] = []
        for _ in 0..<count { peers.append(try world.peer(to: world.claude.id)) }
        world.center.load(now: Self.now)
        try #require(try world.store.loadAll().filter { !$0.state.isTerminal }.count == count)
        let saved = try world.save()
        let result = world.center.admitScheduledPrompt(paneID: saved.paneID, expected: F.version(saved), directory: world.directory, at: Self.now)
        if count == 49 {
            #expect(result.map { $0 != nil } == .success(true))
        } else {
            #expect(result == .success(nil))
            for offset in [1.0, 2, 3] {
                #expect(world.center.admitScheduledPrompt(paneID: saved.paneID, expected: F.version(saved), directory: world.directory, at: Self.now.addingTimeInterval(offset)) == .success(nil))
            }
            #expect(try world.store.loadAll().count == 50)
            let first = try #require(peers.first)
            try world.transition(first, to: .delivered)
            let permitted = try world.admit(saved)
            #expect(permitted.origin == .scheduledPrompt)
        }
        #expect(try world.store.loadAll().filter { !$0.state.isTerminal }.count == 50)
        #expect(try world.store.loadAll().filter { $0.origin == .scheduledPrompt }.count == 1)
    }

    /// R19 retention arm. Falsifier: omit runtime pruning, prune pending, or leave a purged row in the center.
    @Test(arguments: [false, true]) func runtimeRetentionReturnsIDsAndPreservesPendingR19(_ throughCenter: Bool) throws {
        let world = try F.make()
        let saved = try world.save(world.codex.id, draft: F.draft(body: String(repeating: "x", count: 4_000), interval: "20"))
        var pendingIDs: [PeerMessageID] = []
        // Raw fixture rows use the real migrated schema, in one transaction.
        try world.database.queue.write { db in
            for index in 0..<2_000 {
                let id = PeerMessageID()
                try db.execute(sql: """
                    INSERT INTO peerMessage (id, senderName, senderWorkstreamName, recipientName, body, hop, state, createdAt, terminalAt)
                    VALUES (?, 'sender', 'workstream', 'recipient', ?, 1, 'delivered', ?, ?)
                    """, arguments: [id.rawValue.uuidString.lowercased(), String(repeating: "x", count: 4_000), Self.now.addingTimeInterval(-3_000), Self.now.addingTimeInterval(Double(index - 2_000))])
            }
            for _ in 0..<50 {
                let id = PeerMessageID()
                pendingIDs.append(id)
                try db.execute(sql: """
                    INSERT INTO peerMessage (id, senderName, senderWorkstreamName, recipientPaneId, recipientName, body, hop, state, createdAt)
                    VALUES (?, 'sender', 'workstream', ?, 'recipient', ?, 1, 'queued', ?)
                    """, arguments: [id.rawValue.uuidString.lowercased(), world.claude.id, String(repeating: "q", count: 4_000), Self.now])
            }
        }
        world.center.load(now: Self.now)
        // Each 4,000-unit body fits by itself, but two framed blocks exceed 8,000.
        // Enter the production offer path to retain 25 offered plus 25 queued.
        let endpoint = try #require(world.directory.peerEndpoint(for: world.claude.id))
        for _ in 0..<25 {
            let pull = world.center.receiveTrackingOffers(token: SpawnToken(hex: String(repeating: "b", count: 64)), pane: PeerMessagingFixtures.target(for: endpoint), toolUseID: nil, at: Self.now)
            try #require(pull.offered.count == 1, "fixture premise: each real pull offers exactly one maximum-size message")
        }
        let sender = try #require(world.directory.peerEndpoint(for: world.codex.id))
        let refusal = world.center.send(from: sender, toPaneID: sender.paneID, body: "self refusal creates terminal 2001", inReplyTo: nil, directory: world.directory, at: Self.now)
        try #require(refusal.refusal == .selfAddressed)
        let before = try world.store.loadAll()
        try #require(before.filter(\.state.isTerminal).count == 2_001)
        try #require(before.filter { !$0.state.isTerminal }.count == 50)
        try #require(before.filter { $0.state == .offered }.count == 25)
        try #require(before.filter { $0.state == .queued }.count == 25)
        let oldest = try #require(before.filter(\.state.isTerminal).min { ($0.terminalAt ?? .distantPast) < ($1.terminalAt ?? .distantPast) })
        try #require(world.center.record(oldest.id) != nil)
        if throughCenter {
            let result = world.center.admitScheduledPrompt(paneID: saved.paneID, expected: F.version(saved), directory: world.directory, at: Self.now)
            #expect(result.map { $0 != nil } == .success(true))
            #expect(world.center.record(oldest.id) == nil)
            for id in pendingIDs { #expect(world.center.record(id)?.state.isTerminal == false) }
        } else {
            let clock = ContinuousClock()
            let began = clock.now
            let result = try world.store.applyPromptSchedule(.admit(version: F.version(saved)), at: Self.now)
            var samples = [began.duration(to: clock.now)]
            #expect(result.removedTerminalIDs == [oldest.id])
            #expect(result.insertedMessage?.body.utf16.count == 4_000)
            var current = try #require(result.insertedMessage)
            // Each next sample starts with 2,001 terminals again and 50 unrelated pending rows.
            for index in 1..<20 {
                let instant = Self.now.addingTimeInterval(Double(index * 20))
                try world.transition(current, to: .delivered, at: instant)
                try #require(try world.store.loadAll().filter(\.state.isTerminal).count == 2_001)
                let sampleStart = clock.now
                let next = try world.store.applyPromptSchedule(.admit(version: F.version(saved)), at: instant)
                samples.append(sampleStart.duration(to: clock.now))
                #expect(next.removedTerminalIDs.count == 1)
                current = try #require(next.insertedMessage)
            }
            try #require(samples.count == 20)
            // Nearest-rank p95: ceil(20 * 0.95) = 19, zero-based index 18.
            let p95 = try #require(PeerMessagingFixtures.element(samples.sorted(), 18))
            print("PromptScheduleStoreTests R19 admission/prune p95 at 2,001 terminals, 20 samples: \(p95)")
            // Above 10 ms is a scoped measurement finding for the coordinator,
            // not a timing assertion subject to unrelated full-suite contention.
        }
        let after = try world.store.loadAll()
        #expect(after.filter(\.state.isTerminal).count == 2_000)
        #expect(after.filter { !$0.state.isTerminal }.count == 51)
        for id in pendingIDs { #expect(after.first { $0.id == id }?.state.isTerminal == false) }
        #expect(after.first { $0.id == oldest.id } == nil)
    }

    /// R19 expiry arm. Falsifier: preserve a seven-day queued row or permanently block new slots after expiry.
    @Test func sevenDayExpiryPermitsAFreshCurrentOccurrenceR19() throws {
        let world = try F.make()
        let saved = try world.save()
        let original = try world.admit(saved)
        let justBefore = Self.now.addingTimeInterval(604_799)
        #expect(try world.store.applyPromptSchedule(.expire(paneID: saved.paneID), at: justBefore).changedMessages.isEmpty)
        try #require(try world.store.loadAll().first { $0.id == original.id }?.state == .queued)
        let cutoff = Self.now.addingTimeInterval(604_800)
        let expired = try world.store.applyPromptSchedule(.expire(paneID: saved.paneID), at: cutoff)
        #expect(expired.changedMessages.map(\.id) == [original.id])
        #expect(expired.changedMessages.first?.state == .expired)
        let fresh = try world.admit(saved, at: cutoff)
        #expect(fresh.id != original.id && fresh.occurrenceIndex == 10_080)
        #expect(fresh.expiresAt == Self.now.addingTimeInterval(1_209_600))
        #expect(try world.store.loadAll().filter { !$0.state.isTerminal }.count == 1)
    }
}

@MainActor
extension PromptScheduleStoreTests {
    /// RF6a. Falsifier: exclude offered rows from admission's pending set;
    /// the unique index's error must not substitute for harmless success(nil).
    @Test func offeredOccurrenceBlocksAdmissionHarmlesslyRF6a() throws {
        let f = try PromptScheduleRecoveryFixture.make()
        let world = f.world
        let now = PromptScheduleRecoveryFixture.now
        try #require(try f.hook("UserPromptSubmit", scheduled: true).offered == [f.message.id])
        let before = try f.disk()
        let consent = try #require(try world.persisted(f.saved.paneID))
        try #require(before.state == .offered && world.center.record(f.message.id) == before)
        try #require(consent.lastAdmittedOrdinal == 0 && consent.rateTokens == 5 && consent.rateRefillAt == now)
        try #require(try #require(before.expiresAt) > now.addingTimeInterval(60))
        guard case .active = world.center.promptScheduleStatus(paneID: f.saved.paneID, at: now) else {
            Issue.record("fixture premise: offered occurrence has healthy consent")
            return
        }
        let next = now.addingTimeInterval(60)
        let refused = world.center.admitScheduledPrompt(paneID: f.saved.paneID,
            expected: PromptScheduleStoreFixture.version(f.saved), directory: world.directory, at: next)
        #expect(refused == .success(nil), "an already-offered occurrence is a harmless no-op, never an index error")
        #expect(try world.store.loadAll() == [before] && world.center.record(f.message.id) == before)
        #expect(try world.persisted(f.saved.paneID) == consent && world.center.schedule(paneID: f.saved.paneID) == consent)
        if case .active = world.center.promptScheduleStatus(paneID: f.saved.paneID, at: next) {} else {
            Issue.record("offered-outstanding refusal must retain healthy status")
        }
        _ = try f.hook("Stop", at: next)
        try #require(try f.disk().state == .delivered && world.center.record(f.message.id)?.state == .delivered)
        let later = try world.admit(f.saved, at: next)
        #expect(later.id != f.message.id && later.state == .queued && later.occurrenceIndex == 1)
        #expect(later.scheduleID == f.saved.id && later.scheduleRevision == f.saved.revision && later.body == f.saved.definition.body)
        let spent = try #require(try world.persisted(f.saved.paneID))
        // min(6, 5 + 60 / 20) - 1 = 5, not 4.
        #expect(spent.lastAdmittedOrdinal == 1 && spent.rateTokens == 5 && spent.rateRefillAt == next)
        #expect(try world.store.loadAll().filter { !$0.state.isTerminal }.map(\.id) == [later.id])
    }

    /// RF6b. Falsifier: omit offered ordinary rows from the shared recipient
    /// cap, admitting a 51st pending row before any queued row is dismissed.
    @Test func offeredOrdinaryRowsCountTowardSharedRecipientCapRF6b() throws {
        let world = try PromptScheduleStoreFixture.make()
        let now = PromptScheduleStoreFixture.now
        let saved = try world.save(draft: PromptScheduleStoreFixture.draft(body: "Scheduled admission after one real dismissal"))
        for _ in 0..<50 { _ = try world.peer(to: saved.paneID, body: String(repeating: "p", count: 4_000)) }
        world.center.load(now: now)
        let endpoint = try #require(world.directory.peerEndpoint(for: saved.paneID))
        let target = PeerMessagingFixtures.target(for: endpoint, folder: PerWindowWorkspaceFixture.makeTempDirectory())
        let token = SpawnToken.mint()
        let offered = world.center.receiveTrackingOffers(token: token, pane: target, toolUseID: "shared-cap-offers", at: now)
        let before = try world.store.loadAll()
        let offeredRows = before.filter { $0.state == .offered }
        let queuedRows = before.filter { $0.state == .queued }
        try #require(!offeredRows.isEmpty && !queuedRows.isEmpty && before.count == 50)
        try #require(offered.offered == offeredRows.map(\.id) && offered.text != nil)
        try #require(before.allSatisfy { $0.origin == .peer && $0.recipientPaneID == saved.paneID })
        try #require(try world.database.queue.read {
            try Int.fetchOne($0, sql: "SELECT count(*) FROM peerMessage WHERE recipientPaneId = ? AND state IN ('queued','offered')", arguments: [saved.paneID])
        } == 50)
        let consent = try #require(try world.persisted(saved.paneID))
        try #require(consent.lastAdmittedOrdinal == nil && consent.rateTokens == 6 && consent.rateRefillAt == now)
        let blocked = world.center.admitScheduledPrompt(paneID: saved.paneID,
            expected: PromptScheduleStoreFixture.version(saved), directory: world.directory, at: now)
        #expect(blocked == .success(nil))
        #expect(try world.store.loadAll() == before, "offered plus queued ordinary rows already fill all 50 recipient slots")
        #expect(try world.persisted(saved.paneID) == consent && world.center.schedule(paneID: saved.paneID) == consent)
        if case .active = world.center.promptScheduleStatus(paneID: saved.paneID, at: now) {} else {
            Issue.record("shared-cap refusal must retain healthy status")
        }
        let dismissed = try #require(queuedRows.first)
        try #require(world.center.dismiss(dismissed.id))
        try #require(try world.store.loadAll().filter { $0.state.isTerminal }.map(\.id) == [dismissed.id])
        try #require(world.center.record(dismissed.id)?.state == .dismissed)
        let admitted = try world.admit(saved)
        #expect(admitted.state == .queued && admitted.origin == .scheduledPrompt && admitted.body == saved.definition.body)
        #expect(admitted.scheduleID == saved.id && admitted.scheduleRevision == 1 && admitted.occurrenceIndex == 0)
        #expect(try world.database.queue.read {
            try Int.fetchOne($0, sql: "SELECT count(*) FROM peerMessage WHERE recipientPaneId = ? AND state IN ('queued','offered')", arguments: [saved.paneID])
        } == 50)
        let spent = try #require(try world.persisted(saved.paneID))
        #expect(spent.lastAdmittedOrdinal == 0 && spent.rateTokens == 5 && spent.rateRefillAt == now)
        for row in offeredRows {
            #expect(try world.store.loadAll().first { $0.id == row.id } == row && world.center.record(row.id) == row)
        }
        let wrong = HookEvent(hookEventName: "PostToolUse", cwd: target.folder, toolUseID: "wrong-cap-tool")
        _ = world.center.deliveryResponse(event: wrong, token: .mint(), pane: target, acceptedAt: now, at: now, clock: { now })
        for row in offeredRows { #expect(world.center.record(row.id)?.state == .offered) }
        let right = HookEvent(hookEventName: "PostToolUse", cwd: target.folder, toolUseID: "shared-cap-offers")
        _ = world.center.deliveryResponse(event: right, token: token, pane: target, acceptedAt: now, at: now, clock: { now })
        for row in offeredRows {
            #expect(try world.store.loadAll().first { $0.id == row.id }?.state == .delivered)
            #expect(world.center.record(row.id)?.state == .delivered)
        }
    }
}

@MainActor
extension PromptScheduleStoreTests {
    /// RF2a. Falsifiers: decode unknown/corrupt provenance as ordinary peer,
    /// accept malformed schedule metadata, or discard all rows for one bad row.
    @Test(arguments: ["future-origin", "revision-text", "incomplete-schedule", "peer-source"])
    func rawProvenanceCorruptionIsQuarantinedPerRowRF2a(_ corruption: String) throws {
        let f = try PromptScheduleRecoveryFixture.make()
        let world = f.world
        let ordinary = try world.peer(to: f.saved.paneID, body: "valid ordinary neighbor")
        let badID = PeerMessageID()
        let foreignSchedule = PromptScheduleID()
        let triggerSQL = try #require(try world.database.queue.read {
            try String.fetchOne($0, sql: "SELECT sql FROM sqlite_master WHERE type = 'trigger' AND name = 'peerMessage_source_shape'")
        })
        try #require(triggerSQL.contains("invalid message provenance"))
        let originColumn = try #require(try world.database.queue.read {
            try Row.fetchAll($0, sql: "PRAGMA table_info(peerMessage)").first { row in
                let name: String = row["name"]
                return name == "origin"
            }
        })
        let notNull: Int = originColumn["notnull"]
        let defaultValue: String? = originColumn["dflt_value"]
        try #require(notNull == 1 && defaultValue == "'peer'")
        let origin = corruption == "future-origin" ? "future-origin" : (corruption == "peer-source" ? "peer" : "scheduledPrompt")
        let sourceID: PromptScheduleID? = corruption == "future-origin" ? nil : foreignSchedule
        let revision: (any DatabaseValueConvertible)?
        switch corruption {
        case "future-origin": revision = nil
        case "revision-text": revision = "not-an-integer"
        default: revision = Int64(1)
        }
        let occurrence: Int64? = (corruption == "future-origin" || corruption == "incomplete-schedule") ? nil : 8
        let expiry: Date? = corruption == "future-origin" ? nil : Self.now.addingTimeInterval(600)
        // Bypass only the known-source INSERT trigger for intentional corruption.
        // Unknown origins require no bypass. NOT NULL, FKs and indexes stay active.
        try world.database.queue.write { db in
            if corruption != "future-origin" { try db.execute(sql: "DROP TRIGGER peerMessage_source_shape") }
            try db.execute(sql: """
                INSERT INTO peerMessage (id, senderName, senderWorkstreamName, recipientPaneId,
                    recipientName, body, hop, state, createdAt, origin, scheduleId,
                    scheduleRevision, occurrenceIndex, expiresAt)
                VALUES (?, 'corrupt fixture', 'recovery', ?, 'Claude', 'corrupt body must stay hidden',
                    1, 'queued', ?, ?, ?, ?, ?, ?)
                """, arguments: StatementArguments([badID, f.saved.paneID, Self.now, origin, sourceID, revision, occurrence, expiry]))
            if corruption != "future-origin" { try db.execute(sql: triggerSQL) }
        }
        let restored = try world.database.queue.read {
            try String.fetchOne($0, sql: "SELECT sql FROM sqlite_master WHERE name = 'peerMessage_source_shape'")
        }
        try #require(restored == triggerSQL)
        try #require(try world.database.queue.read {
            try Int.fetchOne($0, sql: "SELECT count(*) FROM sqlite_master WHERE name IN ('peerMessage_immutable_source', 'idx_peerMessage_scheduleOccurrence', 'idx_peerMessage_scheduleOutstanding')")
        } == 3, "corruption setup retains immutable protection and both schedule uniqueness indexes")
        try #require(try world.database.queue.read { try Int.fetchOne($0, sql: "PRAGMA foreign_keys") } == 1)
        let raw = try #require(try world.database.queue.read {
            try Row.fetchOne($0, sql: "SELECT *, typeof(scheduleRevision) AS revisionType, typeof(expiresAt) AS expiryType FROM peerMessage WHERE id = ?", arguments: [badID])
        })
        let rawOrigin: String = raw["origin"]
        let rawState: String = raw["state"]
        let rawRevisionType: String = raw["revisionType"]
        let rawScheduleID: String? = raw["scheduleId"]
        let rawOccurrence: Int64? = raw["occurrenceIndex"]
        let rawExpiryType: String = raw["expiryType"]
        let rawExpiry: Date? = raw["expiresAt"]
        let rawSender: String? = raw["senderPaneId"]
        try #require(rawOrigin == origin && rawState == "queued")
        try #require(rawRevisionType == (corruption == "future-origin" ? "null" : (corruption == "revision-text" ? "text" : "integer")))
        try #require(rawScheduleID == sourceID?.rawValue.uuidString.lowercased() && rawOccurrence == occurrence)
        try #require(rawExpiry == expiry && rawExpiryType == (expiry == nil ? "null" : "text") && rawSender == nil)
        if corruption == "revision-text" {
            let literal: String = raw["scheduleRevision"]
            try #require(literal == "not-an-integer")
        } else {
            let literal: Int64? = raw["scheduleRevision"]
            let expected: Int64? = corruption == "future-origin" ? nil : 1
            try #require(literal == expected)
        }
        let reopenedDB = try FlightdeckDatabase.open(fileURL: world.url, legacyRegistryURL: nil)
        let reopenedStore = GRDBPeerMessageStore(queue: reopenedDB.queue)
        let decoded = try #require(try reopenedStore.loadAll().first { $0.id == badID })
        #expect(decoded.origin == .unrecognised(origin) && decoded.state == .unconfirmed)
        #expect(decoded.unrecognisedRawState == "queued" && !decoded.hasValidSource)
        // Use the same reopened GRDB owner for MessageCenter and real delivery.
        let center = MessageCenter(store: reopenedStore, isReadOnly: false)
        center.load(now: Self.now)
        #expect(center.schedule(paneID: f.saved.paneID)?.id == f.saved.id)
        if case .unavailable = center.promptScheduleStatus(paneID: f.saved.paneID, at: Self.now) {
            Issue.record("one malformed source must not cause global schedule-read failure")
        }
        let token = SpawnToken.mint()
        let offer = center.receiveTrackingOffers(token: token, pane: f.target, toolUseID: "raw-neighbors", at: Self.now)
        #expect(offer.offered == [f.message.id, ordinary.id])
        #expect(offer.text?.contains("corrupt body must stay hidden") == false)
        #expect(offer.text?.contains("[Flightdeck user-scheduled prompt ") == true)
        #expect(offer.text?.contains("valid ordinary neighbor") == true)
        _ = center.deliveryResponse(event: HookEvent(hookEventName: "PostToolUse", cwd: f.target.folder, toolUseID: "raw-neighbors"),
            token: token, pane: f.target, acceptedAt: Self.now, at: Self.now, clock: { Self.now })
        #expect(try reopenedStore.loadAll().first { $0.id == ordinary.id }?.state == .delivered)
        #expect(try reopenedStore.loadAll().first { $0.id == f.message.id }?.state == .delivered)
        #expect(center.record(badID)?.origin == .unrecognised(origin))
        let afterRaw = try #require(try reopenedDB.queue.read {
            try Row.fetchOne($0, sql: "SELECT *, typeof(scheduleRevision) AS revisionType, typeof(expiresAt) AS expiryType FROM peerMessage WHERE id = ?", arguments: [badID])
        })
        #expect(afterRaw == raw, "quarantine does not rewrite corrupt durable provenance or invent a receipt")
    }

    private func requireProvenanceConstraint(_ message: String, operation: () throws -> Void) throws {
        var rejected = false
        do { try operation() }
        catch let error as DatabaseError {
            #expect(error.extendedResultCode == .SQLITE_CONSTRAINT_TRIGGER)
            #expect(error.message == message)
            rejected = error.extendedResultCode == .SQLITE_CONSTRAINT_TRIGGER && error.message == message
        }
        #expect(rejected, "the specific provenance trigger, rather than uniqueness/FK/syntax, must reject this write")
    }

    /// RF2b INSERT. Falsifier: omit the source-shape trigger or one of its
    /// sender/NULL/type/range guards. Every row has legal neighboring inserts.
    @Test(arguments: ["peer-scheduleId", "peer-revision", "peer-occurrence", "peer-expiry", "schedule-sender", "schedule-id", "revision-null", "revision-zero", "revision-text", "occurrence-null", "occurrence-negative", "occurrence-text", "expiry-null"])
    func realSourceShapeTriggerRejectsSpecificInvalidInsertRF2b(_ invalid: String) throws {
        let world = try F.make()
        let saved = try world.save()
        let valid = try world.admit(saved)
        let peer = try world.peer(to: saved.paneID)
        try #require(valid.origin == .scheduledPrompt && peer.origin == .peer)
        let before = try world.store.loadAll()
        let badID = PeerMessageID()
        let peerSource = invalid.hasPrefix("peer-")
        let origin = peerSource ? "peer" : "scheduledPrompt"
        let sender: PaneID? = invalid == "schedule-sender" ? world.codex.id : nil
        let scheduleID: PromptScheduleID? = invalid == "schedule-id" || (peerSource && invalid != "peer-scheduleId") ? nil : PromptScheduleID()
        let revision: (any DatabaseValueConvertible)?
        switch invalid {
        case "revision-null", "peer-scheduleId", "peer-occurrence", "peer-expiry": revision = nil
        case "revision-zero": revision = Int64(0)
        case "revision-text": revision = "not-an-integer"
        default: revision = Int64(1)
        }
        let occurrence: (any DatabaseValueConvertible)?
        switch invalid {
        case "occurrence-null", "peer-scheduleId", "peer-revision", "peer-expiry": occurrence = nil
        case "occurrence-negative": occurrence = Int64(-1)
        case "occurrence-text": occurrence = "not-an-integer"
        default: occurrence = Int64(9)
        }
        let expires: Date? = invalid == "expiry-null" || (peerSource && invalid != "peer-expiry") ? nil : Self.now.addingTimeInterval(60)
        try requireProvenanceConstraint("invalid message provenance") {
            try world.database.queue.write { db in
                try db.execute(sql: """
                    INSERT INTO peerMessage (id, senderPaneId, senderName, senderWorkstreamName,
                        recipientPaneId, recipientName, body, hop, state, createdAt, origin,
                        scheduleId, scheduleRevision, occurrenceIndex, expiresAt)
                    VALUES (?, ?, 'fixture', 'recovery', ?, 'Claude', 'invalid provenance', 1,
                        'queued', ?, ?, ?, ?, ?, ?)
                    """, arguments: StatementArguments([badID, sender, saved.paneID, Self.now, origin, scheduleID, revision, occurrence, expires]))
            }
        }
        #expect(try world.store.loadAll() == before)
        #expect(try world.database.queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM peerMessage WHERE id = ?", arguments: [badID]) } == 0)
        // A no-op source UPDATE and legal offer-field transition remain legal.
        try world.database.queue.write { db in
            try db.execute(sql: "UPDATE peerMessage SET body = body, origin = origin, scheduleId = scheduleId, scheduleRevision = scheduleRevision, occurrenceIndex = occurrenceIndex, expiresAt = expiresAt WHERE id = ?", arguments: [valid.id])
            try db.execute(sql: "UPDATE peerMessage SET state = 'offered', offeredAt = ?, offeredVia = 'tool', toolUseID = 'valid-update' WHERE id = ?", arguments: [Self.now, valid.id])
        }
        let allowed = try #require(try world.store.loadAll().first { $0.id == valid.id })
        #expect(allowed.state == .offered && allowed.offeredAt == Self.now && allowed.toolUseID == "valid-update")
        #expect(allowed.origin == .scheduledPrompt && allowed.scheduleID == valid.scheduleID)
        #expect(try world.store.loadAll().first { $0.id == peer.id } == peer)
    }

    /// RF2b UPDATE. Falsifier: omit immutable-source trigger creation, or
    /// omit the exact protected-column comparison selected by this row.
    @Test(arguments: ["body", "origin", "scheduleId", "scheduleRevision", "occurrenceIndex", "expiresAt"])
    func realImmutableSourceTriggerProtectsEveryColumnRF2b(_ column: String) throws {
        let f = try PromptScheduleRecoveryFixture.make()
        let peer = try f.world.peer(to: f.saved.paneID)
        let before = try f.world.store.loadAll()
        let replacement: any DatabaseValueConvertible
        switch column {
        case "body": replacement = "different immutable body"
        case "origin": replacement = "future-origin"
        case "scheduleId": replacement = PromptScheduleID()
        case "scheduleRevision": replacement = Int64(2)
        case "occurrenceIndex": replacement = Int64(2)
        default: replacement = Self.now.addingTimeInterval(900)
        }
        try requireProvenanceConstraint("immutable message provenance") {
            try f.world.database.queue.write {
                try $0.execute(sql: "UPDATE peerMessage SET \(column) = ? WHERE id = ?", arguments: StatementArguments([replacement, f.message.id]))
            }
        }
        #expect(try f.world.store.loadAll() == before)
        try f.world.database.queue.write {
            try $0.execute(sql: "UPDATE peerMessage SET \(column) = \(column) WHERE id = ?", arguments: [f.message.id])
        }
        #expect(try f.world.store.loadAll() == before, "paired permit: an identical source assignment is legal")
        try f.world.transition(f.message, to: .offered)
        #expect(try f.disk().state == .offered)
        #expect(try f.world.store.loadAll().first { $0.id == peer.id } == peer)
    }

    /// RF3. Falsifier: commit queued dismissal separately before cancellation
    /// DELETE; its exact trigger still fires, exposing durable dismissal.
    @Test func cancellationDeleteFailureRollsBackObservedDismissalRF3() throws {
        let world = try F.make()
        let saved = try world.save()
        let message = try world.admit(saved)
        let consent = try #require(try world.persisted(saved.paneID))
        try #require(consent.rateTokens == 5 && consent.lastAdmittedOrdinal == 0)
        let before = try world.store.loadAll()
        try #require(before == [message] && message.state == .queued)
        let revision = world.center.revision
        try world.database.queue.write { db in
            try db.execute(sql: """
                CREATE TRIGGER fail_exact_cancel_delete BEFORE DELETE ON panePromptSchedule
                WHEN OLD.id = '\(saved.id.rawValue.uuidString.lowercased())' AND EXISTS (
                    SELECT 1 FROM peerMessage
                    WHERE id = '\(message.id.rawValue.uuidString.lowercased())' AND state = 'dismissed')
                BEGIN SELECT RAISE(ABORT, 'injected cancellation delete after exact dismissal'); END;
                """)
        }
        // The error text proves DELETE saw dismissal inside its transaction.
        try requireProvenanceConstraint("injected cancellation delete after exact dismissal") {
            _ = try world.store.applyPromptSchedule(.cancel(paneID: saved.paneID, expected: F.version(saved)), at: Self.now)
        }
        #expect(try world.store.loadAll() == before)
        #expect(try world.persisted(saved.paneID) == consent)
        let failed = world.center.cancelPromptSchedule(paneID: saved.paneID, expected: F.version(saved), at: Self.now)
        #expect(failed == .failure(.persistenceFailed))
        #expect(try world.store.loadAll() == before)
        #expect(try world.persisted(saved.paneID) == consent)
        #expect(world.center.record(message.id) == message)
        #expect(world.center.schedule(paneID: saved.paneID) == consent)
        #expect(world.center.revision == revision)
        #expect(world.center.promptScheduleStatus(paneID: saved.paneID, at: Self.now) == .unavailable(.persistenceFailed))
        let freshDB = try FlightdeckDatabase.open(fileURL: world.url, legacyRegistryURL: nil)
        let freshStore = GRDBPeerMessageStore(queue: freshDB.queue)
        #expect(try freshStore.loadAll() == before)
        #expect(try freshStore.loadPromptSchedules() == [consent])
        try world.database.queue.write { try $0.execute(sql: "DROP TRIGGER fail_exact_cancel_delete") }
        let permitted = world.center.cancelPromptSchedule(paneID: saved.paneID, expected: F.version(saved), at: Self.now)
        #expect(permitted == .success(PromptScheduleCancellation(dismissedQueuedCount: 1, alreadyOfferedCount: 0)))
        #expect(try world.persisted(saved.paneID) == nil && world.center.schedule(paneID: saved.paneID) == nil)
        #expect(try world.store.loadAll().first { $0.id == message.id }?.state == .dismissed)
        #expect(world.center.record(message.id)?.state == .dismissed)
        #expect(try freshStore.loadPromptSchedules().isEmpty)
        #expect(try freshStore.loadAll().first { $0.id == message.id }?.state == .dismissed)

        // One outstanding row per schedule: the offered twin is a fresh owner.
        let twin = try PromptScheduleRecoveryFixture.make()
        try #require(twin.toolOffer().offered == [twin.message.id])
        let offeredBefore = try twin.disk()
        try #require(offeredBefore.state == .offered)
        let offeredCancel = twin.world.center.cancelPromptSchedule(paneID: twin.saved.paneID,
            expected: F.version(twin.saved), at: Self.now)
        #expect(offeredCancel == .success(PromptScheduleCancellation(dismissedQueuedCount: 0, alreadyOfferedCount: 1)))
        #expect(try twin.world.persisted(twin.saved.paneID) == nil)
        #expect(try twin.disk() == offeredBefore && twin.world.center.record(twin.message.id) == offeredBefore)
    }
}
