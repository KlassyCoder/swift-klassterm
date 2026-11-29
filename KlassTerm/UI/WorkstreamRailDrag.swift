import AppKit
import SwiftUI

@MainActor
final class WorkstreamRailDragController {
    typealias Callback = @MainActor () -> Void

    struct Geometry {
        // Pointer, viewport, and headers share document coordinates with y increasing down.
        let pointer: CGPoint
        let viewport: CGRect
        let headers: [WorkstreamID: CGRect]
        let scrollOriginY: CGFloat

        init(pointer: CGPoint, viewport: CGRect, headers: [WorkstreamID: CGRect], scrollOriginY: CGFloat? = nil) {
            self.pointer = pointer
            self.viewport = viewport
            self.headers = headers
            self.scrollOriginY = scrollOriginY ?? viewport.minY
        }
    }

    static let pasteboardType = NSPasteboard.PasteboardType("com.klassconcepts.KlassTerm.workstream-reorder")
    private static let tickInterval: TimeInterval = 1.0 / 30.0
    private static let edgeDepth: CGFloat = 32
    private static let maximumStep: CGFloat = 10

    private let geometry: @MainActor (CGPoint?) -> Geometry?
    private let constrainOrigin: @MainActor (CGFloat) -> CGFloat
    private let scroll: @MainActor (CGFloat) -> Void
    private let schedule: @MainActor (TimeInterval, @escaping Callback) -> Callback
    private let move: @MainActor (WorkstreamID, WorkstreamDropTarget) -> Bool
    private var sourceID: WorkstreamID?
    private var clockToken: UUID?
    private var stopClock: Callback?

    var hasSource: Bool { sourceID != nil }
    var previewDidChange: Callback?
    private(set) var preview: WorkstreamDropTarget? {
        didSet {
            if preview != oldValue { previewDidChange?() }
        }
    }

    // The geometry reader converts an event point, or reads the live pointer when passed nil.
    // Constrain and scroll take the clip's proposed vertical origin in those same coordinates.
    init(
        geometry: @escaping @MainActor (CGPoint?) -> Geometry?,
        constrainOrigin: @escaping @MainActor (CGFloat) -> CGFloat,
        scroll: @escaping @MainActor (CGFloat) -> Void,
        schedule: @escaping @MainActor (TimeInterval, @escaping Callback) -> Callback,
        move: @escaping @MainActor (WorkstreamID, WorkstreamDropTarget) -> Bool
    ) {
        self.geometry = geometry
        self.constrainOrigin = constrainOrigin
        self.scroll = scroll
        self.schedule = schedule
        self.move = move
    }

    func begin(source: WorkstreamID) -> Bool {
        guard !hasSource else { return false }
        sourceID = source
        return true
    }

    // A valid local hover inside the viewport can scroll through gaps between headers.
    @discardableResult
    func update(from source: WorkstreamRailDragController?, items: [NSPasteboardItem], pointer: CGPoint) -> Bool {
        guard let source = acceptedSource(from: source, items: items),
              let geometry = geometry(pointer), geometry.viewport.contains(geometry.pointer) else {
            exit()
            return false
        }
        updateHover(in: geometry, source: source)
        return true
    }

    func tick() {
        guard clockToken != nil, let sourceID,
              let before = geometry(nil), before.viewport.contains(before.pointer) else {
            exit()
            return
        }
        let step = Self.scrollStep(in: before)
        let origin = before.scrollOriginY
        let proposed = step == 0 ? origin : constrainOrigin(origin + step)
        if proposed != origin {
            scroll(proposed)
            guard let after = geometry(nil), after.viewport.contains(after.pointer) else {
                exit()
                return
            }
            updateHover(in: after, source: sourceID)
        } else {
            updateHover(in: before, source: sourceID)
        }
    }

    func exit() {
        disarmClock()
        preview = nil
    }

    func cancel() {
        sourceID = nil
        exit()
    }

    func performDrop(from source: WorkstreamRailDragController?, items: [NSPasteboardItem], pointer: CGPoint) -> Bool {
        guard let sourceID = acceptedSource(from: source, items: items) else { return false }
        let target = geometry(pointer).flatMap { Self.target(in: $0, source: sourceID) }
        cancel()
        guard let target else { return false }
        return move(sourceID, target)
    }

    private func acceptedSource(from source: WorkstreamRailDragController?, items: [NSPasteboardItem]) -> WorkstreamID? {
        guard source === self, let sourceID, items.count == 1, let item = items.first,
              item.types == [Self.pasteboardType],
              item.string(forType: Self.pasteboardType) == sourceID.rawValue.uuidString else { return nil }
        return sourceID
    }

    private func updateHover(in geometry: Geometry, source: WorkstreamID) {
        preview = Self.target(in: geometry, source: source)
        if Self.scrollStep(in: geometry) == 0 {
            disarmClock()
        } else if clockToken == nil {
            let token = UUID()
            clockToken = token
            stopClock = schedule(Self.tickInterval) { [weak self] in
                guard let self, self.clockToken == token else { return }
                self.tick()
            }
        }
    }

    private func disarmClock() {
        clockToken = nil
        stopClock?()
        stopClock = nil
    }

    private static func target(in geometry: Geometry, source: WorkstreamID) -> WorkstreamDropTarget? {
        guard geometry.viewport.contains(geometry.pointer),
              let (id, frame) = geometry.headers.first(where: { $0.value.contains(geometry.pointer) }),
              id != source else { return nil }
        let position: WorkstreamDropTarget.Position = geometry.pointer.y < frame.midY ? .before : .after
        return WorkstreamDropTarget(id: id, position: position)
    }

    private static func scrollStep(in geometry: Geometry) -> CGFloat {
        let depth = min(edgeDepth, geometry.viewport.height / 2)
        guard depth > 0 else { return 0 }
        let top = max(0, depth - (geometry.pointer.y - geometry.viewport.minY))
        let bottom = max(0, depth - (geometry.viewport.maxY - geometry.pointer.y))
        return maximumStep * (bottom - top) / depth
    }
}

/// The rail owns the native drag source. SwiftUI may recycle the grip and
/// header while AppKit is still tracking the session.
@MainActor
final class WorkstreamRailDragAdapter: NSObject, NSDraggingSource {
    var move: ((WorkstreamID, WorkstreamDropTarget) -> Bool)?
    fileprivate weak var destination: WorkstreamRailDropView?
    private weak var scrollView: NSScrollView?
    private let headers = NSHashTable<WorkstreamRailHeaderMarker>.weakObjects()

    fileprivate lazy var controller: WorkstreamRailDragController = {
        let controller = WorkstreamRailDragController(
            geometry: { [weak self] point in self?.geometry(at: point) },
            constrainOrigin: { [weak self] origin in self?.constrain(origin: origin) ?? origin },
            scroll: { [weak self] origin in self?.scroll(to: origin) },
            schedule: { interval, fire in
                let timer = Timer(timeInterval: interval, repeats: true) { _ in
                    MainActor.assumeIsolated { fire() }
                }
                RunLoop.main.add(timer, forMode: .common)
                RunLoop.main.add(timer, forMode: .eventTracking)
                return { timer.invalidate() }
            },
            move: { [weak self] source, target in self?.move?(source, target) ?? false }
        )
        controller.previewDidChange = { [weak self] in self?.destination?.needsDisplay = true }
        return controller
    }()

    fileprivate func addHeader(_ header: WorkstreamRailHeaderMarker) {
        headers.add(header)
    }

    fileprivate func removeHeader(_ header: WorkstreamRailHeaderMarker) {
        headers.remove(header)
    }

    fileprivate func start(id: WorkstreamID, event: NSEvent, in grip: NSView, image: NSImage) {
        guard let list = grip.enclosingScrollView, let destination,
              let window = grip.window, destination.window === window,
              controller.begin(source: id) else { return }
        scrollView = list
        let item = NSPasteboardItem()
        guard item.setString(id.rawValue.uuidString, forType: WorkstreamRailDragController.pasteboardType) else {
            end()
            return
        }
        let draggingItem = NSDraggingItem(pasteboardWriter: item)
        draggingItem.setDraggingFrame(grip.bounds, contents: image)
        grip.beginDraggingSession(with: [draggingItem], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? .move : []
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        end()
    }

    fileprivate func end() {
        controller.cancel()
        scrollView = nil
    }

    fileprivate var clip: NSClipView? {
        guard let clip = scrollView?.contentView, let window = clip.window,
              destination?.window === window else { return nil }
        return clip
    }

    private func geometry(at point: CGPoint?) -> WorkstreamRailDragController.Geometry? {
        guard let clip, let window = clip.window, let destination else { return nil }
        let viewport = reachableViewport(in: clip, destination: destination)
        guard !viewport.isEmpty else { return nil }
        let pointer = clip.convert(point ?? window.mouseLocationOutsideOfEventStream, from: nil)
        var frames: [WorkstreamID: CGRect] = [:]
        for header in headers.allObjects {
            guard let id = header.id, header.enclosingScrollView === scrollView,
                  header.window === window, !header.isHiddenOrHasHiddenAncestor else { continue }
            let frame = clip.convert(header.bounds, from: header)
            if viewport.intersects(frame) {
                frames[id] = topDown(frame, in: clip)
            }
        }
        return .init(
            pointer: CGPoint(x: pointer.x, y: clip.isFlipped ? pointer.y : -pointer.y),
            viewport: topDown(viewport, in: clip),
            headers: frames,
            scrollOriginY: topDown(clip.bounds, in: clip).minY
        )
    }

    fileprivate func reachableViewport(in clip: NSClipView, destination: WorkstreamRailDropView) -> CGRect {
        guard !destination.isHiddenOrHasHiddenAncestor else { return .null }
        let visibleRect = destination.visibleRect
        guard !visibleRect.isEmpty else { return .null }
        return Self.reachableViewport(
            clipBounds: clip.bounds,
            destinationBounds: clip.convert(destination.bounds, from: destination),
            destinationVisibleBounds: clip.convert(visibleRect, from: destination)
        )
    }

    static func reachableViewport(
        clipBounds: CGRect,
        destinationBounds: CGRect,
        destinationVisibleBounds: CGRect
    ) -> CGRect {
        // AppKit can report a visible rect that extends beyond the destination's bounds.
        clipBounds.intersection(destinationBounds).intersection(destinationVisibleBounds)
    }

    private func topDown(_ rect: CGRect, in clip: NSClipView) -> CGRect {
        clip.isFlipped ? rect : CGRect(x: rect.minX, y: -rect.maxY, width: rect.width, height: rect.height)
    }

    private func bounds(for origin: CGFloat, in clip: NSClipView) -> CGRect {
        var proposed = clip.bounds
        proposed.origin.y = clip.isFlipped ? origin : -origin - proposed.height
        return proposed
    }

    private func constrain(origin: CGFloat) -> CGFloat {
        guard let clip else { return origin }
        let constrained = clip.constrainBoundsRect(bounds(for: origin, in: clip))
        return topDown(constrained, in: clip).minY
    }

    private func scroll(to origin: CGFloat) {
        guard let clip, let scrollView else { return }
        clip.scroll(to: bounds(for: origin, in: clip).origin)
        scrollView.reflectScrolledClipView(clip)
        scrollView.layoutSubtreeIfNeeded()
        destination?.needsDisplay = true
    }

    fileprivate func drawPreview(in view: NSView) {
        guard let clip, let target = controller.preview,
              let geometry = geometry(at: nil),
              let visibleLine = Self.previewLine(for: target, in: geometry) else { return }
        // The vertical reflection also converts the top-down rectangle back to clip coordinates.
        let clipLine = topDown(visibleLine, in: clip)
        NSColor.controlAccentColor.setFill()
        NSBezierPath(rect: view.convert(clipLine, from: clip)).fill()
    }

    static func previewLine(
        for target: WorkstreamDropTarget,
        in geometry: WorkstreamRailDragController.Geometry
    ) -> CGRect? {
        guard let frame = geometry.headers[target.id] else { return nil }
        let viewport = geometry.viewport
        let visibleFrame = frame.intersection(viewport)
        guard !visibleFrame.isEmpty else { return nil }

        let edge = target.position == .before ? frame.minY : frame.maxY
        let height = min(2, viewport.height)
        let originY = min(max(edge - height / 2, viewport.minY), viewport.maxY - height)
        return CGRect(x: visibleFrame.minX, y: originY, width: visibleFrame.width, height: height)
    }
}

struct WorkstreamRailDropSurface: NSViewRepresentable {
    let drag: WorkstreamRailDragAdapter
    let move: (WorkstreamID, WorkstreamDropTarget) -> Bool

    func makeNSView(context: Context) -> WorkstreamRailDropView {
        let view = WorkstreamRailDropView()
        view.drag = drag
        view.registerForDraggedTypes([WorkstreamRailDragController.pasteboardType])
        drag.destination = view
        return view
    }

    func updateNSView(_ view: WorkstreamRailDropView, context: Context) {
        guard drag.destination === view else { return }
        drag.move = move
    }

    static func dismantleNSView(_ view: WorkstreamRailDropView, coordinator: Void) {
        guard let drag = view.drag, drag.destination === view else { return }
        drag.end()
        drag.move = nil
        drag.destination = nil
    }
}

final class WorkstreamRailDropView: NSView {
    fileprivate weak var drag: WorkstreamRailDragAdapter?

    override func hitTest(_ point: NSPoint) -> NSView? {
        // Activate only for this rail's native session so the List keeps its
        // own clicks, gestures and drop destinations during ordinary use.
        guard let drag, drag.destination === self, drag.controller.hasSource,
              let clip = drag.clip, let superview else { return nil }
        let viewport = drag.reachableViewport(in: clip, destination: self)
        guard !viewport.isEmpty, viewport.contains(clip.convert(point, from: superview)) else { return nil }
        return super.hitTest(point)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        drag?.drawPreview(in: self)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        draggingUpdated(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard let drag, sender.draggingSource as? WorkstreamRailDragAdapter === drag else { return [] }
        let accepted = drag.controller.update(from: drag.controller, items: sender.draggingPasteboard.pasteboardItems ?? [], pointer: sender.draggingLocation)
        needsDisplay = true
        return accepted ? .move : []
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        drag?.controller.exit()
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        sender.draggingSource as? WorkstreamRailDragAdapter === drag && drag != nil
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let drag, sender.draggingSource as? WorkstreamRailDragAdapter === drag else { return false }
        return drag.controller.performDrop(from: drag.controller, items: sender.draggingPasteboard.pasteboardItems ?? [], pointer: sender.draggingLocation)
    }
}

struct WorkstreamRailHeaderBounds: NSViewRepresentable {
    let id: WorkstreamID
    let drag: WorkstreamRailDragAdapter

    func makeNSView(context: Context) -> WorkstreamRailHeaderMarker {
        let marker = WorkstreamRailHeaderMarker()
        marker.drag = drag
        drag.addHeader(marker)
        return marker
    }

    func updateNSView(_ marker: WorkstreamRailHeaderMarker, context: Context) {
        marker.id = id
    }

    static func dismantleNSView(_ marker: WorkstreamRailHeaderMarker, coordinator: Void) {
        marker.drag?.removeHeader(marker)
    }
}

final class WorkstreamRailHeaderMarker: NSView {
    fileprivate weak var drag: WorkstreamRailDragAdapter?
    fileprivate var id: WorkstreamID?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

struct WorkstreamRailGrip: NSViewRepresentable {
    let id: WorkstreamID
    let title: String
    let drag: WorkstreamRailDragAdapter

    func makeNSView(context: Context) -> WorkstreamRailGripView {
        WorkstreamRailGripView()
    }

    func updateNSView(_ view: WorkstreamRailGripView, context: Context) {
        view.id = id
        view.drag = drag
        view.setAccessibilityLabel("Reorder \(title)")
    }
}

final class WorkstreamRailGripView: NSView {
    fileprivate weak var drag: WorkstreamRailDragAdapter?
    fileprivate var id: WorkstreamID?
    private var press: NSPoint?
    private let symbol = NSImage(systemSymbolName: "line.3.horizontal", accessibilityDescription: nil)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        toolTip = "Drag to reorder workstream"
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let symbol else { return }
        let configuration = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
            .applying(.init(paletteColors: [.secondaryLabelColor]))
        let image = symbol.withSymbolConfiguration(configuration) ?? symbol
        let rect = CGRect(x: bounds.midX - image.size.width / 2, y: bounds.midY - image.size.height / 2,
                          width: image.size.width, height: image.size.height)
        image.draw(in: rect)
    }

    override func mouseDown(with event: NSEvent) {
        press = event.locationInWindow
    }

    override func mouseDragged(with event: NSEvent) {
        guard let press, let id, let symbol else { return }
        let point = event.locationInWindow
        guard hypot(point.x - press.x, point.y - press.y) >= 4 else { return }
        self.press = nil
        drag?.start(id: id, event: event, in: self, image: symbol)
    }

    override func mouseUp(with event: NSEvent) {
        press = nil
    }
}
