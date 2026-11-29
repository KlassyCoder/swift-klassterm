import AppKit

@MainActor
final class WorkstreamRailDragController {
    typealias Callback = @MainActor () -> Void

    struct Geometry {
        // Pointer, viewport, and headers share document coordinates with y increasing down.
        let pointer: CGPoint
        let viewport: CGRect
        let headers: [WorkstreamID: CGRect]
    }

    static let pasteboardType = NSPasteboard.PasteboardType("com.klassconcepts.KlassTerm.workstream-reorder")

    var preview: WorkstreamDropTarget? { nil }

    // The geometry reader converts an event point, or reads the live pointer when passed nil.
    // Constrain and scroll take the clip's proposed vertical origin in those same coordinates.
    init(
        geometry: @escaping @MainActor (CGPoint?) -> Geometry?,
        constrainOrigin: @escaping @MainActor (CGFloat) -> CGFloat,
        scroll: @escaping @MainActor (CGFloat) -> Void,
        schedule: @escaping @MainActor (TimeInterval, @escaping Callback) -> Callback,
        move: @escaping @MainActor (WorkstreamID, WorkstreamDropTarget) -> Bool
    ) {}

    func begin(source: WorkstreamID) -> Bool { false }

    // A valid local hover inside the clip can scroll through gaps between headers.
    @discardableResult
    func update(from source: WorkstreamRailDragController?, items: [NSPasteboardItem], pointer: CGPoint) -> Bool {
        false
    }

    func tick() {}
    func exit() {}
    func cancel() {}

    func performDrop(from source: WorkstreamRailDragController?, items: [NSPasteboardItem], pointer: CGPoint) -> Bool {
        false
    }
}
