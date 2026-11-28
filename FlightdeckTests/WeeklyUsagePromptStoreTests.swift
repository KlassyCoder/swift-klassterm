import Foundation
import GRDB
import Testing
@testable import Flightdeck

@MainActor
@Suite("Weekly usage durable transactions")
struct WeeklyUsagePromptStoreTests {
    private typealias F = WeeklyUsagePromptFixture
    private static var now: Date { F.now }

    private func refused(_ command: WeeklyUsagePromptCommand, store: any PeerMessageStore, at now: Date = F.now) -> WeeklyUsagePromptError? {
        do {
            _ = try store.applyWeeklyUsagePrompt(command, at: now)
            Issue.record("expected an explicit weekly command refusal")
            return nil
        } catch let error as WeeklyUsagePromptError { return error }
        catch {
            #expect(String(describing: error) == "WeeklyUsagePromptError", "the dedicated stub is not the expected guard refusal")
            return nil
        }
    }

    private func injected(_ message: String, operation: () throws -> Void) {
        var matched = false
        do { try operation() }
        catch let error as DatabaseError {
            #expect(error.extendedResultCode == .SQLITE_CONSTRAINT_TRIGGER)
            #expect(error.message == message)
            matched = error.extendedResultCode == .SQLITE_CONSTRAINT_TRIGGER && error.message == message
        } catch { Issue.record("injected transaction must fail at the named SQLite trigger") }
        #expect(matched)
    }

    /// S1. Falsifier: commit accepted cycle/fire/evidence before the message insert.
    @Test func admissionInsertFailureRollsBackCandidateS1() throws {
        let f = try F.make()
        let saved = try f.save()
        _ = try f.observe(saved, F.evidence(used: 99), allowed: false)
        let before = try f.record()
        try #require(before.lastEvidence?.usedPercent == 99 && before.firedCycle == nil)
        try f.world.database.queue.write { db in
            try db.execute(sql: """
                CREATE TRIGGER weekly_fail_insert BEFORE INSERT ON peerMessage
                WHEN NEW.scheduleId = '\(saved.id.rawValue.uuidString.lowercased())'
                  AND EXISTS (SELECT 1 FROM paneUsagePromptTrigger
                    WHERE id = NEW.scheduleId AND cycle = 1 AND firedCycle = 1)
                BEGIN SELECT RAISE(ABORT, 'weekly insert after candidate fire'); END;
                """)
        }
        let reset = F.evidence(used: 96, offset: 1)
        injected("weekly insert after candidate fire") {
            _ = try f.store.applyWeeklyUsagePrompt(.observe(version: F.version(saved), evidence: reset, admissionAllowed: true), at: Self.now.addingTimeInterval(1))
        }
        let reopened = try f.reopen()
        #expect(try f.record(in: reopened) == before)
        #expect(try f.messages(saved, in: reopened).isEmpty)
        try f.world.database.queue.write { try $0.execute(sql: "DROP TRIGGER weekly_fail_insert") }
        let success = try f.observe(saved, reset, at: Self.now.addingTimeInterval(1))
        let message = try #require(success.insertedMessage)
        #expect(message.occurrenceIndex == 1)
        #expect(success.record?.cycle == 1 && success.record?.firedCycle == 1 && success.record?.boundMessageID == message.id)
        #expect(try f.messages(saved, in: reopened).map(\.id) == [message.id])
    }

    /// S2. Falsifier: separate callback read/write or omit durable fired guard.
    @Test func concurrentCallbacksAndUniqueOccurrenceS2() async throws {
        let f = try F.make()
        let saved = try f.save()
        let secondOwner = try f.reopen()
        let first = Task { @MainActor in try f.store.applyWeeklyUsagePrompt(.observe(version: F.version(saved), evidence: F.evidence(), admissionAllowed: true), at: F.now) }
        let second = Task { @MainActor in try secondOwner.applyWeeklyUsagePrompt(.observe(version: F.version(saved), evidence: F.evidence(), admissionAllowed: true), at: F.now) }
        let mutations = try await [first.value, second.value]
        let ids = mutations.compactMap(\.insertedMessage?.id)
        #expect(ids.count == 1 && Set(ids).count == 1)
        let row = try #require(try f.messages(saved).first)
        #expect(try f.messages(saved).count == 1)
        #expect(try f.record().firedCycle == 0 && f.record().boundMessageID == row.id)
        try f.state(row, .delivered)
        var rejected = false
        do {
            try await f.world.database.queue.write {
                try $0.execute(sql: """
                    INSERT INTO peerMessage (id, senderName, senderWorkstreamName, recipientPaneId,
                        recipientName, body, hop, state, createdAt, origin, scheduleId,
                        scheduleRevision, occurrenceIndex, expiresAt)
                    SELECT ?, senderName, senderWorkstreamName, recipientPaneId, recipientName,
                        body, hop, 'queued', createdAt, origin, scheduleId,
                        scheduleRevision, occurrenceIndex, expiresAt FROM peerMessage WHERE id = ?
                    """, arguments: [PeerMessageID(), row.id])
            }
        }
        catch let error as DatabaseError { rejected = error.extendedResultCode == .SQLITE_CONSTRAINT_UNIQUE }
        #expect(rejected, "terminal state removes outstanding contention but exact occurrence uniqueness remains")
        #expect(try f.messages(saved).count == 1)
    }

    /// S3. Falsifier: count peer origin alone, count terminal history, or consume fire on cap refusal.
    @Test(arguments: [49, 50]) func mixedBacklogCapRetriesSameSampleS3(_ pending: Int) throws {
        let f = try F.make()
        let saved = try f.save()
        let interval = try f.world.save()
        let intervalMessage = try f.world.admit(interval)
        try #require(intervalMessage.origin == .scheduledPrompt)
        for index in 1..<pending { _ = try f.world.peer(to: f.pane, state: index.isMultiple(of: 2) ? .offered : .queued) }
        for _ in 0..<7 { _ = try f.world.peer(to: f.pane, state: .delivered) }
        try #require(try f.store.loadAll().filter { !$0.state.isTerminal }.count == pending)
        let first = try f.observe(saved)
        if pending == 49 {
            #expect(first.insertedMessage != nil && first.record?.firedCycle == 0)
        } else {
            #expect(first.insertedMessage == nil && first.record?.firedCycle == nil)
            #expect(first.record?.lastEvidence == F.evidence())
            try f.state(intervalMessage, .dismissed)
            let retry = try f.observe(saved)
            #expect(retry.insertedMessage != nil && retry.record?.firedCycle == 0)
        }
        #expect(try f.store.loadAll().filter { !$0.state.isTerminal }.count == 50)
        #expect(try f.messages(saved).count == 1)
        #expect(try f.record().rateTokens == 5)
    }

    /// S3. Falsifier: reset the bucket on edit, mint tokens on backward time, or clear evidence on refusal.
    @Test func exhaustedBucketEditAndExactRefillS3() throws {
        let f = try F.make()
        let saved = try f.save()
        try f.world.database.queue.write {
            try $0.execute(sql: "UPDATE paneUsagePromptTrigger SET rateTokens = 0, rateRefillAt = ? WHERE id = ?", arguments: [Self.now.timeIntervalSinceReferenceDate, saved.id])
        }
        try #require(try f.record().rateTokens == 0)
        let edit = try F.apply(.save(paneID: f.pane, expected: F.version(saved), definition: F.definition(body: "Edited wrap up")), store: f.store)
        let edited = try #require(edit.record)
        #expect(edited.rateTokens == 0 && edited.rateRefillAt == Self.now)
        for offset in [-1.0, 0, 19.999] {
            let result = try f.observe(edited, F.evidence(offset: -1), at: Self.now.addingTimeInterval(offset))
            #expect(result.insertedMessage == nil && result.record?.firedCycle == nil)
        }
        let allowed = try f.observe(edited, F.evidence(offset: -1), at: Self.now.addingTimeInterval(20))
        #expect(allowed.insertedMessage != nil && allowed.record?.rateTokens == 0)
        #expect(try f.messages(edited).count == 1)
    }

    /// S4. Falsifier: leave an old queued cycle exposed, or admit while its old offered twin remains outstanding.
    @Test(arguments: [false, true]) func resetCoalescesQueuedButRetainsOfferedS4(_ offered: Bool) throws {
        let f = try F.make()
        let saved = try f.save()
        let old = try f.admitted(saved, F.evidence(used: 99))
        if offered { try f.state(old, .offered) }
        let reset = F.evidence(used: 96, offset: 1)
        let next = try f.observe(saved, reset, at: Self.now.addingTimeInterval(1))
        #expect(next.record?.cycle == 1 && next.record?.lastEvidence == reset)
        if offered {
            #expect(next.insertedMessage == nil && next.record?.firedCycle == 0)
            #expect(try f.store.loadAll().first { $0.id == old.id }?.state == .offered)
            try f.state(old, .delivered)
            let retry = try f.observe(saved, reset, at: Self.now.addingTimeInterval(2))
            #expect(retry.insertedMessage?.occurrenceIndex == 1 && retry.record?.firedCycle == 1)
        } else {
            #expect(next.insertedMessage?.occurrenceIndex == 1 && next.record?.firedCycle == 1)
            #expect(try f.store.loadAll().first { $0.id == old.id }?.state == .dismissed)
        }
        #expect(try f.messages(saved).count == 2)
        #expect(try f.messages(saved).filter { !$0.state.isTerminal }.count == 1)
    }

    /// S5/E5. Falsifier: use a fixed expiry, omit equality, or clear fire after expiration.
    @Test(arguments: [false, true]) func resetAndActualSevenDayExpiryS5E5(_ fallback: Bool) throws {
        let f = try F.make()
        let saved = try f.save()
        // 7 days = 7 * 24 * 60 * 60 = 604800 seconds, independent of production constants.
        let deadline = Self.now.addingTimeInterval(fallback ? 604800 : 1000)
        let message = try f.admitted(saved, F.evidence(reset: fallback ? nil : deadline))
        #expect(message.expiresAt == deadline)
        _ = try F.apply(.expire(paneID: f.pane), store: f.store, at: deadline.addingTimeInterval(-0.001))
        #expect(try f.store.loadAll().first { $0.id == message.id }?.state == .queued)
        let result = try F.apply(.expire(paneID: f.pane), store: f.store, at: deadline)
        #expect(result.changedMessages.map(\.id) == [message.id])
        #expect(try f.store.loadAll().first { $0.id == message.id }?.state == .expired)
        #expect(try f.record().firedCycle == 0)
        let replay = try f.observe(saved, F.evidence(reset: fallback ? nil : deadline), at: deadline)
        let messages = try f.messages(saved)
        #expect(replay.insertedMessage == nil && messages.count == 1)
    }

    /// P4. Falsifier: infer firing only from pending or retained message history.
    @Test func terminalPruneAndReopenNeverReadmitSameCycleP4() throws {
        let f = try F.make()
        let saved = try f.save()
        let message = try f.admitted(saved)
        for _ in 0..<3 { #expect(try f.observe(saved).insertedMessage == nil) }
        try f.state(message, .delivered)
        #expect(try f.observe(saved).insertedMessage == nil)
        #expect(try f.store.deleteTerminal(olderThan: Self.now.addingTimeInterval(1), keepingNewest: 0) == 1)
        try #require(try f.messages(saved).isEmpty)
        let reopened = try f.reopen()
        let persisted = try f.record(in: reopened)
        #expect(persisted.firedCycle == 0 && persisted.boundMessageID == message.id)
        let replay = try f.observe(persisted, store: reopened)
        #expect(replay.insertedMessage == nil && replay.record?.firedCycle == 0)
        #expect(try f.messages(saved, in: reopened).isEmpty)
    }

    /// S6. Falsifier: clear fired/evidence/bucket on save, accept a stale edit, or reuse revoked consent UUID.
    @Test func editsPreserveCycleAndRecreateIsFreshConsentS6() throws {
        let f = try F.make()
        let saved = try f.save()
        let oldMessage = try f.admitted(saved)
        let before = try f.record()
        let changed = try F.apply(.save(paneID: f.pane, expected: F.version(saved), definition: F.definition(remove: true, body: "New body", threshold: 10)), store: f.store)
        let edited = try #require(changed.record)
        #expect(edited.id == before.id && edited.revision == 2)
        #expect(edited.cycle == before.cycle && edited.firedCycle == before.firedCycle)
        #expect(edited.lastEvidence == before.lastEvidence && edited.resetFloor == before.resetFloor)
        #expect(edited.rateTokens == before.rateTokens && edited.rateRefillAt == before.rateRefillAt)
        #expect(try f.store.loadAll().first { $0.id == oldMessage.id }?.state == .dismissed)
        #expect(try f.observe(edited).insertedMessage == nil)
        #expect(refused(.save(paneID: f.pane, expected: F.version(saved), definition: F.definition()), store: f.store) == .staleRevision)
        #expect(refused(.remove(paneID: f.pane, expected: F.version(saved)), store: f.store) == .staleRevision)
        #expect(try f.record() == edited)
        _ = try F.apply(.remove(paneID: f.pane, expected: F.version(edited)), store: f.store)
        let recreated = try f.save()
        #expect(recreated.id != saved.id && recreated.revision == 1)
        let newMessage = try f.admitted(recreated)
        #expect(newMessage.id != oldMessage.id && newMessage.occurrenceIndex == 0)
        #expect(try f.store.loadAll().filter { $0.origin == .scheduledPrompt }.count == 2)
    }

    /// S6 overflow. Falsifier: wrap cycle/revision or reset a maximal counter to zero.
    @Test(arguments: ["revision", "cycle"]) func overflowRefusesWithoutMutationS6(_ field: String) throws {
        let f = try F.make()
        let saved = try f.save()
        _ = try f.observe(saved, F.evidence(used: 99), allowed: false)
        try f.world.database.queue.write {
            try $0.execute(sql: "UPDATE paneUsagePromptTrigger SET \(field) = ? WHERE id = ?", arguments: [Int64.max, saved.id])
        }
        let before = try f.record()
        try #require((field == "revision" ? before.revision : before.cycle) == Int64.max)
        let command: WeeklyUsagePromptCommand = field == "revision"
            ? .save(paneID: f.pane, expected: F.version(before), definition: F.definition(body: "Overflow"))
            : .observe(version: F.version(before), evidence: F.evidence(used: 96, offset: 1), admissionAllowed: true)
        #expect(refused(command, store: f.store, at: Self.now.addingTimeInterval(1)) != nil)
        #expect(try f.record() == before && f.messages(saved).isEmpty)
    }

    /// S7. Falsifier: commit queued dismissal separately from consent deletion.
    @Test func removalDeleteFailureRollsBackBothS7() throws {
        let f = try F.make()
        let saved = try f.save()
        let message = try f.admitted(saved)
        let before = try f.record()
        try f.world.database.queue.write {
            try $0.execute(sql: """
                CREATE TRIGGER weekly_fail_remove BEFORE DELETE ON paneUsagePromptTrigger
                WHEN OLD.id = '\(saved.id.rawValue.uuidString.lowercased())'
                  AND EXISTS (SELECT 1 FROM peerMessage WHERE id = '\(message.id.rawValue.uuidString.lowercased())' AND state = 'dismissed')
                BEGIN SELECT RAISE(ABORT, 'weekly remove after dismissal'); END;
                """)
        }
        injected("weekly remove after dismissal") {
            _ = try f.store.applyWeeklyUsagePrompt(.remove(paneID: f.pane, expected: F.version(saved)), at: Self.now)
        }
        let reopened = try f.reopen()
        #expect(try f.record(in: reopened) == before)
        #expect(try f.messages(saved, in: reopened) == [message])
        try f.world.database.queue.write { try $0.execute(sql: "DROP TRIGGER weekly_fail_remove") }
        let result = try F.apply(.remove(paneID: f.pane, expected: F.version(saved)), store: f.store)
        #expect(result.record == nil && result.changedMessages.map(\.id) == [message.id])
        #expect(try reopened.loadWeeklyUsagePromptTriggers().isEmpty)
        #expect(try reopened.loadAll().first { $0.id == message.id }?.state == .dismissed)
    }

    /// S7. Falsifier: recall already-offered context or let its late receipt resurrect consent.
    @Test func removalLeavesOfferedAndLateReceiptTerminalS7() throws {
        let f = try F.make()
        let saved = try f.save()
        let message = try f.admitted(saved)
        try f.state(message, .offered)
        let offered = try #require(try f.store.loadAll().first { $0.id == message.id })
        _ = try F.apply(.remove(paneID: f.pane, expected: F.version(saved)), store: f.store)
        #expect(try f.store.loadWeeklyUsagePromptTriggers().isEmpty)
        #expect(try f.store.loadAll().first { $0.id == message.id } == offered)
        try f.state(offered, .delivered)
        #expect(try f.store.loadWeeklyUsagePromptTriggers().isEmpty)
        #expect(try f.messages(saved).count == 1 && f.messages(saved).first?.state == .delivered)
    }

    /// S8. Falsifier: delete on queue/offer/unconfirmed, omit either completion state, or rearm pending one-shot consent.
    @Test(arguments: [PeerMessageState.queued, .offered, .unconfirmed, .expired, .dismissed, .delivered, .deliveredToSubagent], [false, true])
    func completionRemovalMatchesRealReceiptS8(_ state: PeerMessageState, _ memory: Bool) throws {
        let f = try F.make()
        let store: any PeerMessageStore = memory ? InMemoryPeerMessageStore() : f.store
        let savedMutation = try F.apply(.save(paneID: f.pane, expected: nil, definition: F.definition(remove: true)), store: store)
        let saved = try #require(savedMutation.record)
        let fired = try F.apply(.observe(version: F.version(saved), evidence: F.evidence(used: 99), admissionAllowed: true), store: store)
        let message = try #require(fired.insertedMessage)
        try #require(try store.loadWeeklyUsagePromptTriggers().count == 1 && store.loadAll().count == 1)
        let admitted = try f.record(in: store)
        try #require(admitted.cycle == 0 && admitted.firedCycle == 0 && admitted.boundMessageID == message.id)
        try #require(try store.loadAll().first { $0.id == message.id } == message && message.state == .queued)
        var changed = message
        changed.state = state
        if state == .offered { changed.offeredAt = Self.now; changed.offeredVia = .hook }
        if state.isTerminal { changed.terminalAt = Self.now }
        try store.update([changed])
        #expect(try store.loadAll().first { $0.id == message.id }?.state == state)
        let remaining = try store.loadWeeklyUsagePromptTriggers()
        if state == .delivered || state == .deliveredToSubagent {
            #expect(remaining.isEmpty)
        } else {
            #expect(remaining.count == 1 && remaining.first?.id == saved.id)
            changed.state = .delivered
            changed.terminalAt = Self.now
            try store.update([changed])
            #expect(try store.loadWeeklyUsagePromptTriggers().isEmpty, "paired permit: this exact bound row can be removed by a real delivery receipt")
        }
    }

    /// S4/S8. Falsifier: exempt one-shot queued rows from reset dismissal,
    /// rearm their fired consent, recall offered content, or require a receipt's
    /// old occurrence to equal the newly observed cycle before removing consent.
    @Test(arguments: [false, true], [false, true])
    func automaticRemovalResetDismissesQueuedRetainsOfferedS8(_ offered: Bool, _ memory: Bool) throws {
        let f = try F.make()
        let store: any PeerMessageStore = memory ? InMemoryPeerMessageStore() : f.store
        let creation = try F.apply(.save(paneID: f.pane, expected: nil, definition: F.definition(remove: true)), store: store)
        let saved = try #require(creation.record)
        let initial = F.evidence(used: 99)
        let admission = try f.observe(saved, initial, store: store)
        let message = try #require(admission.insertedMessage)
        let admitted = try f.record(in: store)
        try #require(admitted.cycle == 0 && admitted.firedCycle == 0 && admitted.boundMessageID == message.id)
        try #require(admitted.lastEvidence == initial && admitted.id == saved.id && admitted.revision == saved.revision)
        try #require(try f.messages(saved, in: store) == [message] && message.state == .queued)
        let deadline = try #require(message.expiresAt)
        try #require(deadline > Self.now.addingTimeInterval(3))
        var exposed = message
        if offered {
            exposed.state = .offered
            exposed.offeredAt = Self.now
            exposed.offeredVia = .hook
            try store.update([exposed])
        }
        let beforeReset = try #require(try store.loadAll().first { $0.id == message.id })
        try #require(beforeReset == exposed)
        let reset = F.evidence(used: 96, offset: 1)
        // Remaining 100 - 99 = 1 and 100 - 96 = 4 are both <= 5.
        try #require(reset.resetsAt == initial.resetsAt && reset.provenanceID == initial.provenanceID)
        let resetAt = Self.now.addingTimeInterval(1)
        let transition = try f.observe(saved, reset, at: resetAt, store: store)
        let current = try f.record(in: store)
        #expect(transition.record == current && current.lastEvidence == reset && current.cycle == 1)
        #expect(current.id == saved.id && current.revision == saved.revision)
        #expect(current.firedCycle == 0 && current.boundMessageID == message.id)
        #expect(transition.insertedMessage == nil)
        #expect(try f.messages(saved, in: store).count == 1)
        let afterReset = try #require(try store.loadAll().first { $0.id == message.id })
        if offered {
            #expect(transition.changedMessages.isEmpty)
            #expect(afterReset == beforeReset, "reset cannot recall already-offered context")
        } else {
            #expect(transition.changedMessages.map(\.id) == [message.id])
            #expect(transition.changedMessages.first?.state == .dismissed)
            #expect(afterReset.state == .dismissed && afterReset.terminalAt == resetAt)
        }
        for (sample, offset, expectedCycle) in [(reset, 2.0, Int64(1)), (F.evidence(used: 95, offset: 3), 3.0, Int64(2))] {
            let repeated = try f.observe(saved, sample, at: Self.now.addingTimeInterval(offset), store: store)
            let retained = try f.record(in: store)
            #expect(repeated.insertedMessage == nil && repeated.changedMessages.isEmpty)
            #expect(try f.messages(saved, in: store) == [afterReset])
            #expect(retained.cycle == expectedCycle && retained.lastEvidence == sample)
            #expect(retained.id == saved.id && retained.revision == saved.revision)
            #expect(retained.firedCycle == 0 && retained.boundMessageID == message.id)
        }
        if offered {
            var delivered = beforeReset
            delivered.state = .delivered
            delivered.terminalAt = Self.now.addingTimeInterval(4)
            try store.update([delivered])
            #expect(try f.messages(saved, in: store) == [delivered])
            #expect(try store.loadWeeklyUsagePromptTriggers().isEmpty, "the exact exposed old-cycle receipt still completes its bound consent")
        } else {
            _ = try F.apply(.remove(paneID: f.pane, expected: F.version(saved)), store: store, at: Self.now.addingTimeInterval(4))
            #expect(try store.loadWeeklyUsagePromptTriggers().isEmpty, "dismissed one-shot consent remains manually removable")
            #expect(try f.messages(saved, in: store) == [afterReset])
        }
    }

    /// S8 private state-update path. Falsifier: delete a one-shot trigger when expiry only changes message state.
    @Test func automaticRemovalExpiryCommandRetainsConsentS8() throws {
        let f = try F.make()
        let saved = try f.save(remove: true)
        let message = try f.admitted(saved)
        let deadline = Self.now.addingTimeInterval(1000)
        let expired = try F.apply(.expire(paneID: f.pane), store: f.store, at: deadline)
        #expect(expired.changedMessages.map(\.id) == [message.id])
        #expect(try f.store.loadAll().first { $0.id == message.id }?.state == .expired)
        #expect(try f.record().id == saved.id)
        // A later exact durable delivery receipt remains the completion authority.
        try f.state(message, .delivered, at: deadline)
        #expect(try f.store.loadWeeklyUsagePromptTriggers().isEmpty)
    }

    /// S8 in-memory failure mirror. Falsifier: remove consent before a failing message update.
    @Test func memoryCompletionFailureKeepsBothCommittedValuesS8() throws {
        let store = InMemoryPeerMessageStore()
        let pane = PaneID()
        let creation = try F.apply(.save(paneID: pane, expected: nil, definition: F.definition(remove: true)), store: store)
        let saved = try #require(creation.record)
        let admission = try F.apply(.observe(version: F.version(saved), evidence: F.evidence(), admissionAllowed: true), store: store)
        let message = try #require(admission.insertedMessage)
        let before = try store.loadWeeklyUsagePromptTriggers()
        try #require(before.count == 1 && before.first?.boundMessageID == message.id)
        var delivered = message
        delivered.state = .delivered
        delivered.terminalAt = Self.now
        store.failNextUpdate = true
        var failed = false
        do { try store.update([delivered]) }
        catch let error as PeerMessageStoreError { failed = error == .missingSeq }
        #expect(failed)
        #expect(try store.loadWeeklyUsagePromptTriggers() == before && store.loadAll() == [message])
        try store.update([delivered])
        #expect(try store.loadWeeklyUsagePromptTriggers().isEmpty && store.loadAll() == [delivered])
    }

    /// S8. Falsifier: commit completion before auto-remove deletion or clear the bound row on failed update.
    @Test func automaticRemovalFailureRollsBackReceiptS8() throws {
        let f = try F.make()
        let saved = try f.save(remove: true)
        let message = try f.admitted(saved)
        let before = try f.record()
        try f.world.database.queue.write {
            try $0.execute(sql: """
                CREATE TRIGGER weekly_fail_completion BEFORE DELETE ON paneUsagePromptTrigger
                WHEN OLD.id = '\(saved.id.rawValue.uuidString.lowercased())'
                  AND EXISTS (SELECT 1 FROM peerMessage WHERE id = '\(message.id.rawValue.uuidString.lowercased())' AND state = 'delivered')
                BEGIN SELECT RAISE(ABORT, 'weekly delete after receipt'); END;
                """)
        }
        var changed = message
        changed.state = .delivered
        changed.terminalAt = Self.now
        injected("weekly delete after receipt") { try f.store.update([changed]) }
        let reopened = try f.reopen()
        #expect(try f.record(in: reopened) == before && reopened.loadAll().first { $0.id == message.id } == message)
        try f.world.database.queue.write { try $0.execute(sql: "DROP TRIGGER weekly_fail_completion") }
        try f.store.update([changed])
        #expect(try reopened.loadWeeklyUsagePromptTriggers().isEmpty)
        #expect(try reopened.loadAll().first { $0.id == message.id }?.state == .delivered)
    }

    /// S9. Falsifier: complete by pane alone or ignore the admitted consent revision/bound UUID.
    @Test(arguments: [false, true]) func oldReceiptCannotDeleteNewConsentS9(_ recreate: Bool) throws {
        let f = try F.make()
        let saved = try f.save(remove: true)
        let message = try f.admitted(saved)
        try f.state(message, .offered)
        let neighbor = try f.save(remove: true, pane: f.world.codex.id)
        let neighborBefore = try f.record(pane: neighbor.paneID)
        let current: WeeklyUsagePromptRecord
        if recreate {
            _ = try F.apply(.remove(paneID: f.pane, expected: F.version(saved)), store: f.store)
            current = try f.save(remove: true)
            try #require(current.id != saved.id)
        } else {
            let edit = try F.apply(.save(paneID: f.pane, expected: F.version(saved), definition: F.definition(remove: true, body: "New revision")), store: f.store)
            current = try #require(edit.record)
            try #require(current.revision == 2)
        }
        try f.state(message, .delivered)
        #expect(try f.record() == current)
        #expect(try f.record(pane: neighbor.paneID) == neighborBefore)
        #expect(try f.messages(saved).first { $0.id == message.id }?.state == .delivered)
        if recreate {
            let ownMessage = try f.admitted(current)
            try f.state(ownMessage, .deliveredToSubagent)
            #expect(try f.store.loadWeeklyUsagePromptTriggers().map(\.id) == [neighbor.id])
        }
    }

    /// S10. Falsifier: key consent by label/window/workstream, copy it on duplicate, or omit pane cascade.
    @Test func stablePaneIdentityRenameMoveDuplicateDeleteS10() throws {
        let f = try F.make()
        let saved = try f.save()
        let message = try f.admitted(saved)
        let before = try f.record()
        let destination = try f.world.panes.createWorkstream(name: "Another window workstream")
        let windows = GRDBWindowStore(queue: f.world.database.queue)
        let firstWindow = try windows.createWindow()
        let secondWindow = try windows.createWindow()
        try windows.host(workstream: destination.id, in: firstWindow.id)
        try f.world.panes.renamePanes([f.pane: "Renamed owner"])
        try f.world.panes.movePane(id: f.pane, toWorkstream: destination.id)
        try windows.host(workstream: destination.id, in: secondWindow.id)
        try #require(try windows.loadAll().hosting[destination.id] == secondWindow.id)
        let duplicate = PaneRecord(workstreamId: destination.id, projectId: nil,
            folderPath: f.world.claude.folderPath, displayName: "Duplicate", cli: .claude, ordinal: 1)
        _ = try f.world.panes.insertPane(duplicate)
        try #require(duplicate.id != f.pane)
        let reopened = try f.reopen()
        #expect(try reopened.loadWeeklyUsagePromptTriggers() == [before])
        #expect(try f.messages(saved, in: reopened).map(\.id) == [message.id])
        #expect(try f.record(in: reopened).firedCycle == 0)
        try f.world.panes.removePane(id: f.pane)
        #expect(try reopened.loadWeeklyUsagePromptTriggers().isEmpty)
        #expect(try f.world.database.queue.read {
            try Int.fetchOne($0, sql: "SELECT count(*) FROM pane WHERE id = ?", arguments: [duplicate.id])
        } == 1)
    }

    /// S10. Falsifier: edit v16 or rewrite existing interval/message rows during v17 migration.
    @Test func genuineV16UpgradePreservesIntervalAndMessageBytesS10() throws {
        let directory = TestScratch.root.appendingPathComponent("weekly-v16-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("flightdeck.sqlite")
        try FlightdeckSchema.migrateForTesting(fileURL: url, upTo: "v16_session_prompt_schedule")
        let oldQueue = try DatabaseQueue(path: url.path, configuration: FlightdeckDatabase.makeConfiguration())
        try #require(try oldQueue.read {
            try Int.fetchOne($0, sql: "SELECT count(*) FROM sqlite_master WHERE name = 'paneUsagePromptTrigger'")
        } == 0)
        let panes = GRDBWorkstreamStore(queue: oldQueue)
        let workstream = try panes.createWorkstream(name: "V16 owner")
        let pane = PaneRecord(workstreamId: workstream.id, projectId: nil, folderPath: "/tmp/weekly-v16", displayName: "Before upgrade", ordinal: 0)
        _ = try panes.insertPane(pane)
        let oldStore = GRDBPeerMessageStore(queue: oldQueue)
        let mutation = try oldStore.applyPromptSchedule(.save(paneID: pane.id, expected: nil,
            definition: PromptScheduleDefinition(body: "Keep interval bytes\n😀", startAt: Self.now, endAt: nil, intervalSeconds: 60)), at: Self.now)
        let interval = try #require(mutation.schedule)
        let admitted = try oldStore.applyPromptSchedule(.admit(version: PromptScheduleVersion(scheduleID: interval.id, revision: 1)), at: Self.now)
        try #require(admitted.insertedMessage != nil)
        let oldSchedules = try oldQueue.read { try Row.fetchAll($0, sql: "SELECT * FROM panePromptSchedule ORDER BY id") }
        let oldMessages = try oldQueue.read { try Row.fetchAll($0, sql: "SELECT * FROM peerMessage ORDER BY seq") }
        try #require(oldSchedules.count == 1 && oldMessages.count == 1)
        let database = try FlightdeckDatabase.open(fileURL: url, legacyRegistryURL: nil)
        try #require(!database.isReadOnly && database.openWarning == nil)
        #expect(try database.queue.read {
            try Int.fetchOne($0, sql: "SELECT count(*) FROM grdb_migrations WHERE identifier = 'v17_weekly_usage_prompt_trigger'")
        } == 1)
        #expect(try database.queue.read { try Row.fetchAll($0, sql: "SELECT * FROM panePromptSchedule ORDER BY id") } == oldSchedules)
        #expect(try database.queue.read { try Row.fetchAll($0, sql: "SELECT * FROM peerMessage ORDER BY seq") } == oldMessages)
        let store = GRDBPeerMessageStore(queue: database.queue)
        do { #expect(try store.loadWeeklyUsagePromptTriggers().isEmpty) }
        catch {
            #expect(String(describing: error) == "weekly read succeeds", "migration must support an empty typed read")
            throw error
        }
        let saved = try F.apply(.save(paneID: pane.id, expected: nil, definition: F.definition()), store: store)
        let record = try #require(saved.record)
        #expect(record.revision == 1 && record.cycle == 0 && record.rateTokens == 6)
        #expect(try database.queue.read {
            try String.fetchOne($0, sql: "SELECT id FROM paneUsagePromptTrigger WHERE paneId = ?", arguments: [pane.id])
        } == record.id.rawValue.uuidString.lowercased())
        let reopened = try FlightdeckDatabase.open(fileURL: url, legacyRegistryURL: nil)
        #expect(try GRDBPeerMessageStore(queue: reopened.queue).loadWeeklyUsagePromptTriggers() == [record])
    }

    /// S10. Falsifier: omit SQL integer/range/boolean guards while readers appear to validate ordinary writes.
    @Test(arguments: ["revision-zero", "revision-text", "cycle-negative", "cycle-text", "threshold-negative", "threshold-high", "threshold-text", "removal-two"])
    func realSQLShapeGuardsRejectMalformedUpdateS10(_ variant: String) throws {
        let f = try F.make()
        let saved = try f.save()
        let before = try f.record()
        let field: String
        let value: any DatabaseValueConvertible
        switch variant {
        case "revision-zero": field = "revision"; value = 0
        case "revision-text": field = "revision"; value = "not-an-integer"
        case "cycle-negative": field = "cycle"; value = -1
        case "cycle-text": field = "cycle"; value = "not-an-integer"
        case "threshold-negative": field = "remainingPercent"; value = -1
        case "threshold-high": field = "remainingPercent"; value = 101
        case "threshold-text": field = "remainingPercent"; value = "not-an-integer"
        default: field = "removeAfterDelivery"; value = 2
        }
        var constraint = false
        do {
            try f.world.database.queue.write {
                try $0.execute(sql: "UPDATE paneUsagePromptTrigger SET \(field) = ? WHERE id = ?", arguments: StatementArguments([value, saved.id]))
            }
        } catch let error as DatabaseError {
            constraint = error.extendedResultCode == .SQLITE_CONSTRAINT_CHECK || error.extendedResultCode == .SQLITE_CONSTRAINT_TRIGGER
        }
        #expect(constraint, "the real linked SQLite engine rejects malformed persisted shape")
        #expect(try f.record() == before)
        try f.world.database.queue.write {
            try $0.execute(sql: "UPDATE paneUsagePromptTrigger SET \(field) = \(field) WHERE id = ?", arguments: [saved.id])
        }
        #expect(try f.record() == before, "paired permit: an identical valid value remains writable")
    }

    /// S10 semantic read. Falsifier: trust a corrupt revision or a fired cycle greater than its observed cycle.
    @Test(arguments: ["revision", "firedCycle"])
    func typedReadRefusesInconsistentDurableStateS10(_ field: String) throws {
        let f = try F.make()
        let saved = try f.save()
        _ = try f.admitted(saved)
        let before = try f.record()
        try #require(before.revision == 1 && before.cycle == 0 && before.firedCycle == 0)
        // Deliberate corrupt-file simulation bypasses CHECKs only; real FKs stay enabled.
        try f.world.database.queue.write { db in
            try db.execute(sql: "PRAGMA ignore_check_constraints = ON")
            do {
                try db.execute(sql: "UPDATE paneUsagePromptTrigger SET \(field) = ? WHERE id = ?", arguments: [field == "revision" ? 0 : 1, saved.id])
            } catch {
                try db.execute(sql: "PRAGMA ignore_check_constraints = OFF")
                throw error
            }
            try db.execute(sql: "PRAGMA ignore_check_constraints = OFF")
        }
        try #require(try f.world.database.queue.read { try Int.fetchOne($0, sql: "PRAGMA foreign_keys") } == 1)
        let literal = try f.world.database.queue.read {
            try Int.fetchOne($0, sql: "SELECT \(field) FROM paneUsagePromptTrigger WHERE id = ?", arguments: [saved.id])
        }
        try #require(literal == (field == "revision" ? 0 : 1))
        var refused = false
        do { _ = try f.store.loadWeeklyUsagePromptTriggers() }
        catch { refused = !(error is WeeklyUsagePromptStubNotImplemented) }
        #expect(refused, "typed weekly reads must refuse corrupt durable consent")
        try f.world.database.queue.write {
            try $0.execute(sql: "UPDATE paneUsagePromptTrigger SET \(field) = ? WHERE id = ?", arguments: [field == "revision" ? 1 : 0, saved.id])
        }
        #expect(try f.store.loadWeeklyUsagePromptTriggers() == [before], "paired permit: repaired valid values decode exactly")
    }

    /// P5/P6 durable. Falsifier: recognize only later reset dates or require a threshold crossing before refiring.
    @Test(arguments: ["same", "earlier", "still-low"])
    func provenResetCreatesExactlyOneNewOccurrenceP5P6(_ variant: String) throws {
        let f = try F.make()
        let saved = try f.save()
        let first = try f.admitted(saved, F.evidence(used: variant == "still-low" ? 99 : 95))
        try f.state(first, .delivered)
        let deadline = Self.now.addingTimeInterval(variant == "earlier" ? 900 : 1000)
        let reset = F.evidence(used: variant == "still-low" ? 96 : 0, offset: 1, reset: deadline)
        let transition = try f.observe(saved, reset, at: Self.now.addingTimeInterval(1))
        #expect(transition.record?.cycle == 1 && transition.record?.resetFloor == Self.now.addingTimeInterval(1))
        if variant == "still-low" {
            #expect(transition.insertedMessage?.occurrenceIndex == 1)
        } else {
            #expect(transition.insertedMessage == nil && transition.record?.firedCycle == 0)
            let low = F.evidence(offset: 2, reset: deadline)
            #expect(try f.observe(saved, low, at: Self.now.addingTimeInterval(2)).insertedMessage?.occurrenceIndex == 1)
        }
        let reopened = try f.reopen()
        let current = try f.record(in: reopened)
        let rows = try f.messages(saved, in: reopened)
        #expect(rows.count == 2 && Set(rows.map(\.id)).count == 2)
        #expect(rows.map(\.occurrenceIndex) == [0, 1])
        #expect(current.cycle == 1 && current.firedCycle == 1)
        let accepted = try #require(current.lastEvidence)
        #expect(try f.observe(current, accepted, at: Self.now.addingTimeInterval(3), store: reopened).insertedMessage == nil)
        #expect(try f.messages(saved, in: reopened).count == 2)
    }

    /// P7 durable. Falsifier: infer rollover from clock alone or accept an undated/pre-deadline new provenance post.
    @Test(arguments: ["valid", "same-reset", "nil-reset", "before-deadline"])
    func naturalRolloverReopenRequiresActualCurrentObservationP7(_ variant: String) throws {
        let f = try F.make()
        let saved = try f.save()
        let first = try f.admitted(saved)
        try f.state(first, .delivered)
        let reopened = try f.reopen()
        let before = try f.record(in: reopened)
        _ = try F.apply(.expire(paneID: f.pane), store: reopened, at: Self.now.addingTimeInterval(1100))
        #expect(try f.messages(saved, in: reopened).map(\.id) == [first.id])
        let deadline: Date? = variant == "nil-reset" ? nil : Self.now.addingTimeInterval(variant == "same-reset" ? 1000 : 605800)
        let incoming = F.evidence(offset: variant == "before-deadline" ? 999 : 1100, reset: deadline, provenance: "public-digest-new-launch", after: nil)
        let result = try f.observe(before, incoming, at: Self.now.addingTimeInterval(1100), store: reopened)
        if variant == "valid" {
            #expect(result.record?.cycle == 1 && result.record?.firedCycle == 1)
            #expect(result.insertedMessage?.occurrenceIndex == 1)
        } else {
            #expect(result.record == before && result.insertedMessage == nil)
            let permitted = F.evidence(offset: 1100, reset: Self.now.addingTimeInterval(605800), provenance: "public-digest-new-launch", after: nil)
            #expect(try f.observe(before, permitted, at: Self.now.addingTimeInterval(1100), store: reopened).insertedMessage?.occurrenceIndex == 1)
        }
        let after = try f.record(in: reopened)
        let accepted = try #require(after.lastEvidence)
        #expect(try f.observe(after, accepted, at: Self.now.addingTimeInterval(1101), store: reopened).insertedMessage == nil)
        let rows = try f.messages(saved, in: reopened)
        #expect(rows.count == 2 && Set(rows.map(\.id)).count == 2 && rows.map(\.occurrenceIndex) == [0, 1])
    }

    /// P8 durable. Falsifier: discard the persisted floor or overwrite baseline with stale high/low replay after reopen.
    @Test func staleHighLowReplayAcrossReopenNeverInventsCycleP8() throws {
        let f = try F.make()
        let saved = try f.save()
        let first = try f.admitted(saved)
        try f.state(first, .delivered)
        let reset = F.evidence(used: 0, offset: 1)
        _ = try f.observe(saved, reset, at: Self.now.addingTimeInterval(1))
        let before = try f.record()
        try #require(before.cycle == 1 && before.firedCycle == 0 && before.lastEvidence == reset)
        try #require(before.resetFloor == Self.now.addingTimeInterval(1))
        for reopen in [false, true] {
            let store = try reopen ? f.reopen() : f.store
            for replay in [F.evidence(), F.evidence(used: 0, offset: -1)] {
                let result = try f.observe(before, replay, at: Self.now.addingTimeInterval(2), store: store)
                #expect(result.record == before && result.insertedMessage == nil)
                #expect(try f.messages(saved, in: store).map(\.id) == [first.id])
            }
        }
        let reopened = try f.reopen()
        let genuineLow = F.evidence(offset: 3)
        let next = try f.observe(before, genuineLow, at: Self.now.addingTimeInterval(3), store: reopened)
        let second = try #require(next.insertedMessage)
        #expect(second.id != first.id && second.occurrenceIndex == 1)
        #expect(try f.observe(before, genuineLow, at: Self.now.addingTimeInterval(4), store: reopened).insertedMessage == nil)
        let final = try f.reopen()
        #expect(try f.record(in: final).cycle == 1 && f.record(in: final).firedCycle == 1)
        #expect(try f.messages(saved, in: final).map(\.id) == [first.id, second.id])
    }
}
