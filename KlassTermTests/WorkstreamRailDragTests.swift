import AppKit
import Testing
@testable import KlassTerm

@MainActor
@Suite("Workstream rail drag")
struct WorkstreamRailDragTests {
    /// D1. Motion-only ticks, reversed scrolling, stale header geometry, or a
    /// callback reading an old pointer fail while the pointer stays still.
    @Test func stationaryPointerScrollsBothWaysAndRefreshesThePreview() throws {
        let rail = try Rail()
        rail.clip.headers = [
            rail.source: header(y: 120, height: 4),
            rail.anchor: header(y: 396, height: 12),
            rail.nextAnchor: header(y: 408, height: 20)
        ]
        rail.clip.pointer = rail.point(atY: 284)
        let initialGeometry = rail.clip.geometry(at: nil)
        try #require(initialGeometry.viewport.minY == 120)
        try #require(initialGeometry.pointer == CGPoint(x: 100, y: 404))
        try #require(initialGeometry.headers[rail.anchor]?.contains(initialGeometry.pointer) == true)
        try #require(initialGeometry.headers[rail.nextAnchor]?.contains(initialGeometry.pointer) == false)

        #expect(rail.begin())
        #expect(rail.hover(atY: 284))
        #expect(rail.controller.preview == WorkstreamDropTarget(id: rail.anchor, position: .after))
        let down = rail.clock.latest
        let interval: TimeInterval = 1.0 / 30.0
        #expect(down?.interval == interval)
        down?.fire()
        // A stationary pointer 16 points into the 32-point zone moves 5 points per tick.
        #expect(rail.clip.origin == 125)
        #expect(rail.controller.preview == WorkstreamDropTarget(id: rail.nextAnchor, position: .before))
        rail.clip.headers.removeValue(forKey: rail.source)
        down?.fire()
        #expect(rail.clip.origin == 130)
        #expect(rail.controller.preview == WorkstreamDropTarget(id: rail.nextAnchor, position: .before))

        // Move the live pointer without a destination update before the next timer delivery.
        rail.clip.pointer = rail.point(atY: 150)
        down?.fire()
        #expect(rail.clip.origin == 130)
        #expect(rail.controller.preview == nil)
        #expect(!rail.clock.isScheduled)

        #expect(rail.hover(atY: 16))
        let up = rail.clock.latest
        #expect(up?.isScheduled == true)
        up?.fire()
        #expect(rail.clip.origin == 125)
        up?.fire()
        #expect(rail.clip.origin == 120)

        #expect(rail.hover(atY: 8))
        rail.clock.latest?.fire()
        #expect(rail.clip.origin == 112.5) // 24 of the 32 edge points gives a 7.5-point step.
        #expect(rail.moves.committed.isEmpty)
    }

    /// Using the raw clip as the viewport misses a reachable upper-edge hold,
    /// draws the before line above the receiver, and accepts an unreachable drop.
    @Test func hoverPreviewAndDropRespectTheReachableViewport() throws {
        let rail = try Rail(origin: 120, height: 512)
        let clipBounds = rail.clip.geometry(at: nil).viewport
        try #require(clipBounds == CGRect(x: 20, y: 120, width: 200, height: 512))
        let destinationBounds = CGRect(x: 30, y: 152, width: 205, height: 480)
        rail.clip.viewportForClipBounds = { bounds in
            WorkstreamRailDragAdapter.reachableViewport(
                clipBounds: bounds,
                destinationBounds: destinationBounds,
                destinationVisibleBounds: destinationBounds
            )
        }
        rail.clip.headers[rail.anchor] = header(y: 136, height: 60)
        let insideY: CGFloat = 44
        let outsideY: CGFloat = 20
        let inside = rail.clip.geometry(at: rail.point(atY: insideY))
        let outside = rail.clip.geometry(at: rail.point(atY: outsideY))
        try #require(clipBounds.contains(inside.pointer) && destinationBounds.contains(inside.pointer))
        try #require(inside.pointer.y - destinationBounds.minY == 12)
        try #require(clipBounds.contains(outside.pointer) && !destinationBounds.contains(outside.pointer))
        try #require(inside.headers[rail.anchor]?.contains(inside.pointer) == true)
        try #require(outside.headers[rail.anchor]?.contains(outside.pointer) == true)

        #expect(inside.viewport == CGRect(x: 30, y: 152, width: 190, height: 480))
        try #require(rail.begin())
        try #require(rail.hover(atY: insideY))
        #expect(rail.clock.isScheduled)
        let target = WorkstreamDropTarget(id: rail.anchor, position: .before)
        #expect(rail.controller.preview == target)
        let expectedLine = CGRect(x: 30, y: 152, width: 190, height: 2)
        #expect(WorkstreamRailDragAdapter.previewLine(for: target, in: inside) == expectedLine)

        #expect(!rail.hover(atY: outsideY))
        #expect(rail.controller.preview == nil)
        #expect(!rail.clock.isScheduled)
        #expect(!rail.drop(atY: outsideY))
        #expect(rail.moves.committed.isEmpty)

        try #require(rail.begin())
        #expect(rail.drop(atY: insideY))
        #expect(rail.moves.committed.last == .init(source: rail.source, target: target))
    }

    @Test func reachableViewportRespectsDestinationBoundsAndVisibleRect() {
        let clipBounds = CGRect(x: 0, y: 1173, width: 293, height: 512)
        let destinationBounds = CGRect(x: 0, y: 1205, width: 310, height: 480)
        let oversizedVisibleBounds = CGRect(x: 0, y: 1173, width: 630, height: 512)
        let viewport = WorkstreamRailDragAdapter.reachableViewport(
            clipBounds: clipBounds,
            destinationBounds: destinationBounds,
            destinationVisibleBounds: oversizedVisibleBounds
        )
        #expect(viewport == CGRect(x: 0, y: 1205, width: 293, height: 480))

        let clippedVisibleBounds = CGRect(x: 20, y: 1225, width: 220, height: 430)
        let clippedViewport = WorkstreamRailDragAdapter.reachableViewport(
            clipBounds: clipBounds,
            destinationBounds: destinationBounds,
            destinationVisibleBounds: clippedVisibleBounds
        )
        #expect(clippedViewport == clippedVisibleBounds)
    }

    /// Starting a tick from the reachable viewport's top instead of the raw
    /// scroll origin moves the clip down during a stationary upper-edge hold.
    @Test func stationaryUpperEdgeTickUsesTheRawScrollOrigin() throws {
        let rail = try Rail(origin: 120, height: 512)
        rail.clip.viewportForClipBounds = { bounds in
            CGRect(x: bounds.minX, y: bounds.minY + 32, width: bounds.width, height: bounds.height - 32)
        }
        let holdY: CGFloat = 44
        let geometry = rail.clip.geometry(at: rail.point(atY: holdY))
        try #require(geometry.scrollOriginY == 120)
        try #require(geometry.viewport.minY == 152)
        try #require(geometry.viewport.contains(geometry.pointer))
        try #require(geometry.pointer.y - geometry.viewport.minY == 12)
        try #require(rail.clip.maximumOrigin > 145.75)

        try #require(rail.begin())
        try #require(rail.hover(atY: holdY))
        let tick = try #require(rail.clock.latest)
        try #require(tick.isScheduled)
        tick.fire()

        // The pointer is 12 points inside the 32-point zone, so the step is −6.25.
        #expect(rail.clip.origin == 113.75)
        #expect(tick.isScheduled)
    }

    /// D1. A fixed edge zone overlaps on a short viewport. Unbounded scrolling
    /// or the wrong velocity in that viewport misses an asserted origin.
    @Test func shortClipHasDistinctEdgeZonesAndClampsAtBothEnds() throws {
        let rail = try Rail(origin: 150, height: 20)
        let firstAnchor = WorkstreamID()
        rail.clip.headers = [
            rail.source: header(y: 145, height: 10),
            rail.anchor: header(y: 155, height: 20),
            firstAnchor: header(y: 0, height: 20),
            rail.nextAnchor: header(y: 982, height: 18)
        ]
        try #require(rail.clip.geometry(at: rail.point(atY: 10)).viewport.midY == 160)
        try #require(rail.clip.maximumOrigin == 980)

        #expect(rail.begin())
        #expect(rail.hover(atY: 15))
        let down = rail.clock.latest
        #expect(down?.isScheduled == true)
        // A 20-point clip has 10-point zones and a point 5 points from either edge gives a 5-point step.
        down?.fire()
        #expect(rail.clip.origin == 155)

        #expect(rail.hover(atY: 10))
        #expect(!rail.clock.isScheduled)
        down?.fire()
        #expect(rail.clip.origin == 155)

        #expect(rail.hover(atY: 5))
        let up = rail.clock.latest
        #expect(up?.isScheduled == true)
        up?.fire()
        #expect(rail.clip.origin == 150)

        rail.clip.origin = 3
        #expect(rail.hover(atY: 5))
        rail.clock.latest?.fire()
        #expect(rail.clip.origin == 0)

        rail.clip.origin = 977
        #expect(rail.hover(atY: 15))
        #expect(rail.clock.isScheduled)
        rail.clock.latest?.fire()
        #expect(rail.clip.origin == 980)
    }

    /// D2. Exit must clear the line and pause ticking while keeping the live
    /// drag eligible for re-entry. The end of the source drag ends eligibility.
    @Test func exitPausesAndReentryResumesOnlyUntilSourceRelease() throws {
        let rail = try Rail()
        let beforeAnchor = WorkstreamDropTarget(id: rail.anchor, position: .before)
        #expect(rail.begin())
        #expect(rail.hover(atY: 16))
        #expect(rail.controller.preview == beforeAnchor)
        let first = rail.clock.latest
        #expect(first?.isScheduled == true)
        first?.fire()
        #expect(rail.clip.origin == 115)

        rail.controller.exit()
        #expect(!rail.clock.isScheduled)
        #expect(rail.controller.preview == nil)
        first?.fire()
        #expect(rail.clip.origin == 115)
        #expect(rail.moves.committed.isEmpty)

        #expect(rail.hover(atY: 16))
        #expect(rail.controller.preview == beforeAnchor)
        let resumed = rail.clock.latest
        #expect(resumed?.isScheduled == true)
        first?.fire()
        #expect(rail.clip.origin == 115)
        resumed?.fire()
        #expect(rail.clip.origin == 110)

        rail.controller.exit()
        rail.controller.cancel() // The source session ended with the pointer outside the rail.
        resumed?.fire()
        #expect(rail.clip.origin == 110)
        #expect(!rail.hover(atY: 16))
        #expect(!rail.drop(atY: 16))
        #expect(rail.controller.preview == nil)
        #expect(rail.moves.committed.isEmpty)
    }

    /// D2. Escape and rail teardown use cancellation. An earlier timer
    /// delivery cannot affect the replacement drag, even for the same source.
    @Test func cancellationPreventsEarlierTicksFromScrollingAReplacementDrag() throws {
        let rail = try Rail()
        #expect(rail.begin())
        #expect(rail.hover(atY: 16))
        let cancelled = rail.clock.latest
        #expect(cancelled?.isScheduled == true)
        cancelled?.fire()
        #expect(rail.clip.origin == 115)

        rail.controller.cancel()
        #expect(!rail.clock.isScheduled)
        #expect(rail.controller.preview == nil)
        cancelled?.fire()
        #expect(rail.clip.origin == 115)
        #expect(!rail.drop(atY: 16))
        #expect(rail.moves.committed.isEmpty)

        #expect(rail.begin())
        #expect(rail.hover(atY: 16))
        #expect(rail.controller.preview == WorkstreamDropTarget(id: rail.anchor, position: .before))
        let replacement = rail.clock.latest
        #expect(replacement?.isScheduled == true)
        cancelled?.fire()
        #expect(rail.clip.origin == 115)
        #expect(rail.moves.committed.isEmpty)
        replacement?.fire()
        #expect(rail.clip.origin == 110)
        #expect(rail.drop(atY: 16))
        #expect(rail.moves.committed == [.init(source: rail.source, target: .init(id: rail.anchor, position: .before))])
    }

    /// D2. Reusing the hover target or clearing state only after the move
    /// callback allows a stale destination or a re-entrant drop.
    @Test func completedDropUsesLiveGeometryAndCannotCommitAgain() throws {
        let rail = try Rail()
        #expect(rail.begin())
        #expect(rail.hover(atY: 16))
        #expect(rail.controller.preview == WorkstreamDropTarget(id: rail.anchor, position: .before))
        let tick = rail.clock.latest
        #expect(tick?.isScheduled == true)

        // The pointer at the final event is below the new header midpoint. The
        // older pointer at y=136 would select before on the new header.
        rail.clip.headers.removeValue(forKey: rail.anchor)
        rail.clip.headers[rail.nextAnchor] = header(y: 132, height: 28)
        let point = rail.point(atY: 30)
        let finalGeometry = rail.clip.geometry(at: point)
        try #require(finalGeometry.pointer.y == 150)
        try #require(finalGeometry.headers[rail.nextAnchor]?.midY == 146)
        rail.moves.onCommit = { [weak controller = rail.controller, item = rail.item] in
            guard let controller else {
                Issue.record("The controller must remain live while dispatching the move")
                return
            }
            #expect(!controller.performDrop(from: controller, items: [item], pointer: point))
        }
        #expect(rail.drop(atY: 30))
        let move = Move(source: rail.source, target: .init(id: rail.nextAnchor, position: .after))
        #expect(rail.moves.committed == [move])
        #expect(rail.controller.preview == nil)
        #expect(!rail.clock.isScheduled)

        tick?.fire()
        #expect(rail.clip.origin == 120)
        #expect(!rail.drop(atY: 30))
        #expect(rail.moves.committed == [move])
    }

    /// D3. Accepting an external or foreign controller, a text representation
    /// of the source ID, or one typed item among several exposes a false drop.
    @Test func onlyOnePrivateItemFromTheLiveLocalSourceIsAccepted() throws {
        let local = try Rail()
        let foreign = try Rail()
        let point = local.point(atY: 16)
        let geometry = local.clip.geometry(at: point)
        try #require(geometry.headers[local.anchor]?.contains(geometry.pointer) == true)
        let text = NSPasteboardItem()
        try #require(text.setString(local.source.rawValue.uuidString, forType: .string))
        let extraTypedItem = NSPasteboardItem()
        try #require(extraTypedItem.setString(local.source.rawValue.uuidString, forType: WorkstreamRailDragController.pasteboardType))

        #expect(foreign.begin())
        #expect(foreign.hover(atY: 16))
        #expect(foreign.controller.preview == WorkstreamDropTarget(id: foreign.anchor, position: .before))
        let attempts: [(String, WorkstreamRailDragController?, [NSPasteboardItem])] = [
            ("other rail", foreign.controller, [local.item]),
            ("external source", nil, [local.item]),
            ("untyped item", local.controller, [text]),
            ("typed item mixed with text", local.controller, [local.item, text]),
            ("multiple typed items", local.controller, [local.item, extraTypedItem])
        ]
        let target = WorkstreamDropTarget(id: local.anchor, position: .before)
        for (label, source, items) in attempts {
            #expect(local.begin())
            #expect(!local.controller.update(from: source, items: items, pointer: point), "\(label)")
            #expect(local.controller.preview == nil, "\(label)")
            local.controller.cancel()

            #expect(local.begin())
            #expect(local.hover(atY: 16))
            #expect(local.controller.preview == target)
            #expect(!local.controller.performDrop(from: source, items: items, pointer: point), "\(label)")
            #expect(local.moves.committed.isEmpty, "\(label)")
            local.controller.cancel()
        }
        #expect(!local.hover(atY: 16))
        #expect(!local.drop(atY: 16))
        #expect(local.controller.preview == nil)
        #expect(local.moves.committed.isEmpty)

        #expect(local.begin())
        #expect(local.hover(atY: 16))
        #expect(local.controller.preview == target)
        #expect(local.drop(atY: 16))
        #expect(local.moves.committed == [.init(source: local.source, target: target)])
        #expect(foreign.moves.committed.isEmpty)
    }

    /// D3. An unchecked hit on a header outside the List clip treats rail
    /// margins and footer space as valid targets.
    @Test func emptyContentAndPointsOutsideTheListClipHaveNoTarget() throws {
        let rail = try Rail()
        #expect(rail.begin())
        #expect(rail.hover(atY: 16))
        let headers = rail.clip.headers
        rail.clip.headers = [:]
        #expect(!rail.drop(atY: 16))
        #expect(rail.moves.committed.isEmpty)
        rail.controller.cancel()

        rail.clip.headers = headers
        #expect(rail.begin())
        rail.clip.headers = [:]
        rail.hover(atY: 16)
        #expect(rail.controller.preview == nil)
        rail.controller.cancel()

        rail.clip.headers = headers
        rail.clip.headers[rail.nextAnchor] = header(y: 420, height: 30)
        let footer = CGPoint(x: 80, y: 310)
        let margin = CGPoint(x: -1, y: 16)
        let footerGeometry = rail.clip.geometry(at: footer)
        let marginGeometry = rail.clip.geometry(at: margin)
        try #require(footerGeometry.headers[rail.nextAnchor]?.contains(footerGeometry.pointer) == true)
        try #require(!footerGeometry.viewport.contains(footerGeometry.pointer))
        try #require(marginGeometry.headers[rail.anchor]?.contains(marginGeometry.pointer) == true)
        try #require(!marginGeometry.viewport.contains(marginGeometry.pointer))

        let target = WorkstreamDropTarget(id: rail.anchor, position: .before)
        for point in [footer, margin] {
            #expect(rail.begin())
            rail.controller.update(from: rail.controller, items: [rail.item], pointer: point)
            #expect(rail.controller.preview == nil)
            #expect(rail.hover(atY: 16))
            #expect(rail.controller.preview == target)
            #expect(!rail.controller.performDrop(from: rail.controller, items: [rail.item], pointer: point))
            #expect(rail.moves.committed.isEmpty)
            rail.controller.cancel()
        }

        #expect(rail.begin())
        #expect(rail.hover(atY: 16))
        #expect(rail.controller.preview == target)
        #expect(rail.drop(atY: 16))
        #expect(rail.moves.committed == [.init(source: rail.source, target: target)])
    }

    /// D4. Intersecting the unadjusted before line with the viewport loses the
    /// preview at the top edge while the clipped header still accepts the drop.
    @Test func topClippedBeforeTargetHasVisibleInsertionLine() throws {
        let rail = try Rail(origin: 100, height: 100)
        rail.clip.headers = [
            rail.source: header(y: 155, height: 20),
            rail.anchor: header(y: 90, height: 30)
        ]
        try #require(rail.begin())
        try #require(rail.hover(atY: 1))
        let geometry = rail.clip.geometry(at: nil)
        let anchorFrame = try #require(geometry.headers[rail.anchor])
        let sourceFrame = try #require(geometry.headers[rail.source])
        try #require(geometry.viewport == CGRect(x: 20, y: 100, width: 200, height: 100))
        try #require(geometry.pointer == CGPoint(x: 100, y: 101))
        try #require(geometry.viewport.contains(geometry.pointer))
        try #require(anchorFrame.contains(geometry.pointer))
        try #require(!sourceFrame.contains(geometry.pointer))
        try #require(anchorFrame.minY < geometry.viewport.minY)
        try #require(geometry.pointer.y < anchorFrame.midY)
        let target = try #require(rail.controller.preview)
        try #require(target == WorkstreamDropTarget(id: rail.anchor, position: .before))

        let line = WorkstreamRailDragAdapter.previewLine(for: target, in: geometry)
        let expectedLine = CGRect(x: 20, y: 100, width: 200, height: 2)
        #expect(line == expectedLine)
        #expect(rail.drop(atY: 1))
        #expect(rail.moves.committed == [Move(source: rail.source, target: target)])
    }

    /// D4. Intersecting the unadjusted after line with the viewport loses the
    /// preview at the bottom edge while the clipped header still accepts the drop.
    @Test func bottomClippedAfterTargetHasVisibleInsertionLine() throws {
        let rail = try Rail(origin: 100, height: 100)
        rail.clip.headers = [
            rail.source: header(y: 155, height: 20),
            rail.anchor: header(y: 180, height: 30)
        ]
        try #require(rail.begin())
        try #require(rail.hover(atY: 99))
        let geometry = rail.clip.geometry(at: nil)
        let anchorFrame = try #require(geometry.headers[rail.anchor])
        let sourceFrame = try #require(geometry.headers[rail.source])
        try #require(geometry.viewport == CGRect(x: 20, y: 100, width: 200, height: 100))
        try #require(geometry.pointer == CGPoint(x: 100, y: 199))
        try #require(geometry.viewport.contains(geometry.pointer))
        try #require(anchorFrame.contains(geometry.pointer))
        try #require(!sourceFrame.contains(geometry.pointer))
        try #require(anchorFrame.maxY > geometry.viewport.maxY)
        try #require(geometry.pointer.y > anchorFrame.midY)
        let target = try #require(rail.controller.preview)
        try #require(target == WorkstreamDropTarget(id: rail.anchor, position: .after))

        let line = WorkstreamRailDragAdapter.previewLine(for: target, in: geometry)
        let expectedLine = CGRect(x: 20, y: 198, width: 200, height: 2)
        #expect(line == expectedLine)
        #expect(rail.drop(atY: 99))
        #expect(rail.moves.committed == [Move(source: rail.source, target: target)])
    }

    /// D4 characterization. Snapping a fully visible line to the viewport edge
    /// or drawing for an anchor that disappeared fails these controls.
    @Test func previewLineCentersOnVisibleBeforeEdgeAndClearsForMissingHeader() throws {
        let rail = try Rail(origin: 100, height: 100)
        rail.clip.headers = [
            rail.source: header(y: 155, height: 20),
            rail.anchor: CGRect(x: 20, y: 130, width: 200, height: 20)
        ]
        try #require(rail.begin())
        try #require(rail.hover(atY: 35))
        let geometry = rail.clip.geometry(at: nil)
        let anchorFrame = try #require(geometry.headers[rail.anchor])
        try #require(geometry.viewport.contains(anchorFrame))
        try #require(anchorFrame.contains(geometry.pointer))
        try #require(geometry.pointer.y < anchorFrame.midY)
        let target = try #require(rail.controller.preview)
        try #require(target == WorkstreamDropTarget(id: rail.anchor, position: .before))

        let line = WorkstreamRailDragAdapter.previewLine(for: target, in: geometry)
        let expectedLine = CGRect(x: 20, y: 129, width: 200, height: 2)
        #expect(line == expectedLine)

        rail.clip.headers.removeValue(forKey: rail.anchor)
        let missingGeometry = rail.clip.geometry(at: nil)
        try #require(missingGeometry.headers[target.id] == nil)
        #expect(WorkstreamRailDragAdapter.previewLine(for: target, in: missingGeometry) == nil)
    }

    private func header(y: CGFloat, height: CGFloat) -> CGRect {
        CGRect(x: 0, y: y, width: 230, height: height)
    }

    @MainActor
    private struct Rail {
        let source = WorkstreamID()
        let anchor = WorkstreamID()
        let nextAnchor = WorkstreamID()
        let controller: WorkstreamRailDragController
        let item = NSPasteboardItem()
        let clip: FakeClip
        let clock = ManualScheduler()
        let moves = MoveRecorder()

        init(origin: CGFloat = 120, height: CGFloat = 300) throws {
            let clip = FakeClip(origin: origin, height: height, headers: [
                source: CGRect(x: 0, y: 210, width: 230, height: 20),
                anchor: CGRect(x: 0, y: 120, width: 230, height: 40)
            ])
            self.clip = clip
            let clock = self.clock
            let moves = self.moves
            controller = WorkstreamRailDragController(
                geometry: { clip.geometry(at: $0) },
                constrainOrigin: { clip.constrain(origin: $0) },
                scroll: { clip.origin = $0 },
                schedule: { clock.schedule(every: $0, fire: $1) },
                move: { moves.record(source: $0, target: $1) }
            )
            let privateType = WorkstreamRailDragController.pasteboardType
            try #require(item.setString(source.rawValue.uuidString, forType: privateType))
            try #require(item.types == [privateType])
        }

        func point(atY y: CGFloat) -> CGPoint {
            CGPoint(x: 80, y: y)
        }

        func begin() -> Bool {
            controller.begin(source: source)
        }

        @discardableResult
        func hover(atY y: CGFloat) -> Bool {
            let point = point(atY: y)
            clip.pointer = point
            return controller.update(from: controller, items: [item], pointer: point)
        }

        func drop(atY y: CGFloat) -> Bool {
            controller.performDrop(from: controller, items: [item], pointer: point(atY: y))
        }
    }

    @MainActor
    private final class FakeClip {
        let height: CGFloat
        var origin: CGFloat
        var pointer: CGPoint = .zero
        var headers: [WorkstreamID: CGRect]
        var viewportForClipBounds: (CGRect) -> CGRect = { $0 }

        init(origin: CGFloat, height: CGFloat, headers: [WorkstreamID: CGRect]) {
            self.origin = origin
            self.height = height
            self.headers = headers
        }

        var maximumOrigin: CGFloat { 1_000 - height }

        func geometry(at eventPoint: CGPoint?) -> WorkstreamRailDragController.Geometry {
            let point = eventPoint ?? pointer
            let clipBounds = CGRect(x: 20, y: origin, width: 200, height: height)
            return .init(
                pointer: CGPoint(x: point.x + 20, y: point.y + origin),
                viewport: viewportForClipBounds(clipBounds),
                headers: headers,
                scrollOriginY: origin
            )
        }

        func constrain(origin: CGFloat) -> CGFloat {
            min(maximumOrigin, max(0, origin))
        }
    }

    @MainActor
    private final class ManualScheduler {
        private(set) var latest: ScheduledTick?
        var isScheduled: Bool { latest?.isScheduled == true }

        func schedule(
            every interval: TimeInterval,
            fire: @escaping WorkstreamRailDragController.Callback
        ) -> WorkstreamRailDragController.Callback {
            let tick = ScheduledTick(interval: interval, fire: fire)
            latest = tick
            return { tick.isScheduled = false }
        }
    }

    @MainActor
    private final class ScheduledTick {
        let interval: TimeInterval
        let fire: WorkstreamRailDragController.Callback
        // Tests can deliver an already captured callback after invalidation.
        var isScheduled = true

        init(interval: TimeInterval, fire: @escaping WorkstreamRailDragController.Callback) {
            self.interval = interval
            self.fire = fire
        }
    }

    private struct Move: Equatable {
        let source: WorkstreamID
        let target: WorkstreamDropTarget
    }

    @MainActor
    private final class MoveRecorder {
        var onCommit: (() -> Void)?
        private(set) var committed: [Move] = []

        func record(source: WorkstreamID, target: WorkstreamDropTarget) -> Bool {
            committed.append(.init(source: source, target: target))
            let callback = onCommit
            onCommit = nil
            callback?()
            return true
        }
    }
}
