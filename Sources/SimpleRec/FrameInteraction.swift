import AppKit
import SwiftUI

enum FrameRegion: CaseIterable {
    case move, left, right, top, bottom, topLeft, topRight, bottomLeft, bottomRight

    var horizontal: CGFloat {
        switch self { case .left, .topLeft, .bottomLeft: return -1
        case .right, .topRight, .bottomRight: return 1; default: return 0 }
    }
    var vertical: CGFloat {
        switch self { case .top, .topLeft, .topRight: return -1
        case .bottom, .bottomLeft, .bottomRight: return 1; default: return 0 }
    }
    static func hit(at point: CGPoint, size: CGSize) -> FrameRegion {
        let edge: CGFloat = 6, corner: CGFloat = min(14, min(size.width, size.height) / 3)
        if point.x < corner && point.y < corner { return .topLeft }
        if point.x > size.width - corner && point.y < corner { return .topRight }
        if point.x < corner && point.y > size.height - corner { return .bottomLeft }
        if point.x > size.width - corner && point.y > size.height - corner { return .bottomRight }
        if point.x < edge { return .left }
        if point.x > size.width - edge { return .right }
        if point.y < edge { return .top }
        if point.y > size.height - edge { return .bottom }
        return .move
    }

    @MainActor var cursor: NSCursor {
        if self == .move { return .openHand }
        if #available(macOS 15.0, *) {
            let position: NSCursor.FrameResizePosition
            switch self {
            case .left: position = .left; case .right: position = .right
            case .top: position = .top; case .bottom: position = .bottom
            case .topLeft: position = .topLeft; case .topRight: position = .topRight
            case .bottomLeft: position = .bottomLeft; case .bottomRight: position = .bottomRight
            case .move: return .openHand
            }
            return .frameResize(position: position, directions: .all)
        }
        if horizontal == 0 { return .resizeUpDown }
        if vertical == 0 { return .resizeLeftRight }
        return horizontal == vertical ? LegacyResizeCursors.descending : LegacyResizeCursors.ascending
    }
}

/// Top-left coordinates, shared by canvas tiles and the borderless preview window.
enum FrameTransform {
    static func apply(start: CGRect, delta: CGSize, region: FrameRegion, bounds: CGRect,
                      minimum: CGSize, maximum: CGSize, aspect: CGFloat? = nil) -> CGRect {
        func clamp(_ value: CGFloat, _ lower: CGFloat, _ upper: CGFloat) -> CGFloat {
            min(max(lower, value), max(lower, upper))
        }
        if region == .move {
            return CGRect(x: clamp(start.minX + delta.width, bounds.minX, bounds.maxX - start.width),
                          y: clamp(start.minY + delta.height, bounds.minY, bounds.maxY - start.height),
                          width: start.width, height: start.height)
        }
        let sx = region.horizontal, sy = region.vertical
        if let ratio = aspect {
            let anchorX = sx < 0 ? start.maxX : (sx > 0 ? start.minX : start.midX)
            let anchorY = sy < 0 ? start.maxY : (sy > 0 ? start.minY : start.midY)
            let availableWidth = sx < 0 ? anchorX - bounds.minX : (sx > 0 ? bounds.maxX - anchorX : 2 * min(anchorX - bounds.minX, bounds.maxX - anchorX))
            let availableHeight = sy < 0 ? anchorY - bounds.minY : (sy > 0 ? bounds.maxY - anchorY : 2 * min(anchorY - bounds.minY, bounds.maxY - anchorY))
            let change: CGFloat
            if sx == 0 { change = sy * delta.height }
            else if sy == 0 { change = sx * delta.width / ratio }
            else { change = (sx * delta.width * ratio + sy * delta.height) / (ratio * ratio + 1) }
            let maxHeight = max(1, min(maximum.height, maximum.width / ratio, availableHeight, availableWidth / ratio))
            let minHeight = min(maxHeight, max(minimum.height, minimum.width / ratio))
            let height = clamp(start.height + change, minHeight, maxHeight), width = height * ratio
            return CGRect(x: anchorX - (sx < 0 ? width : (sx == 0 ? width / 2 : 0)),
                          y: anchorY - (sy < 0 ? height : (sy == 0 ? height / 2 : 0)), width: width, height: height)
        }
        var rect = start
        if sx != 0 {
            let available = sx < 0 ? start.maxX - bounds.minX : bounds.maxX - start.minX
            let limit = min(maximum.width, available)
            rect.size.width = clamp(start.width + sx * delta.width, min(minimum.width, limit), limit)
            if sx < 0 { rect.origin.x = start.maxX - rect.width }
        }
        if sy != 0 {
            let available = sy < 0 ? start.maxY - bounds.minY : bounds.maxY - start.minY
            let limit = min(maximum.height, available)
            rect.size.height = clamp(start.height + sy * delta.height, min(minimum.height, limit), limit)
            if sy < 0 { rect.origin.y = start.maxY - rect.height }
        }
        return rect
    }
}

struct FrameMenuAction {
    let title: String
    var checked = false
    var enabled = true
    let action: () -> Void
}

/// AppKit owns mouse tracking and cursor rectangles, with no visible resize controls.
struct FrameInteraction: NSViewRepresentable {
    var enabled = true
    var menu: [FrameMenuAction] = []
    let onStart: (FrameRegion) -> Void
    let onChange: (FrameRegion, CGSize) -> Void
    let onEnd: () -> Void
    var onScroll: ((Double) -> Void)?

    func makeNSView(context: Context) -> FrameInteractionView { FrameInteractionView() }
    func updateNSView(_ view: FrameInteractionView, context: Context) {
        view.interaction = self
        if view.interactionEnabled != enabled {
            view.interactionEnabled = enabled
            view.window?.invalidateCursorRects(for: view)
        }
    }
}

final class FrameInteractionView: NSView {
    var interaction: FrameInteraction?
    var interactionEnabled = true
    private var tracking: NSTrackingArea?
    private var downPoint: CGPoint?
    private var region: FrameRegion = .move
    private var dragging = false
    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override var needsPanelToBecomeKey: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited, .mouseMoved, .cursorUpdate], owner: self, userInfo: nil)
        addTrackingArea(area); tracking = area
    }
    override func resetCursorRects() {
        guard interactionEnabled else { addCursorRect(bounds, cursor: .arrow); return }
        // Edge and corner cursors override the open-hand area.
        let c = min(14, min(bounds.width, bounds.height) / 3), e: CGFloat = 6
        addCursorRect(bounds.insetBy(dx: e, dy: e), cursor: .openHand)
        for (rect, region) in [
            (CGRect(x: 0, y: c, width: e, height: max(0, bounds.height - 2 * c)), FrameRegion.left),
            (CGRect(x: bounds.width - e, y: c, width: e, height: max(0, bounds.height - 2 * c)), .right),
            (CGRect(x: c, y: 0, width: max(0, bounds.width - 2 * c), height: e), .top),
            (CGRect(x: c, y: bounds.height - e, width: max(0, bounds.width - 2 * c), height: e), .bottom),
            (CGRect(x: 0, y: 0, width: c, height: c), .topLeft),
            (CGRect(x: bounds.width - c, y: 0, width: c, height: c), .topRight),
            (CGRect(x: 0, y: bounds.height - c, width: c, height: c), .bottomLeft),
            (CGRect(x: bounds.width - c, y: bounds.height - c, width: c, height: c), .bottomRight)
        ] { if !rect.isEmpty { addCursorRect(rect, cursor: region.cursor) } }
    }
    private func updateCursor(_ event: NSEvent) {
        guard !dragging else { return }
        let point = convert(event.locationInWindow, from: nil)
        (interactionEnabled ? FrameRegion.hit(at: point, size: bounds.size).cursor : .arrow).set()
    }
    override func cursorUpdate(with event: NSEvent) { updateCursor(event) }
    override func mouseEntered(with event: NSEvent) { updateCursor(event) }
    override func mouseMoved(with event: NSEvent) { updateCursor(event) }
    override func mouseExited(with event: NSEvent) { if !dragging { NSCursor.arrow.set() } }
    override func mouseDown(with event: NSEvent) {
        guard interactionEnabled else { return }
        window?.makeKey()
        region = FrameRegion.hit(at: convert(event.locationInWindow, from: nil), size: bounds.size)
        downPoint = screenPoint(for: event)
        dragging = false
    }
    override func mouseDragged(with event: NSEvent) {
        guard interactionEnabled, let origin = downPoint else { return }
        let point = screenPoint(for: event)
        let delta = CGSize(width: point.x - origin.x, height: origin.y - point.y)
        if !dragging {
            guard hypot(delta.width, delta.height) >= 2 else { return }
            dragging = true; interaction?.onStart(region)
        }
        (region == .move ? NSCursor.closedHand : region.cursor).set()
        interaction?.onChange(region, delta)
    }
    private func screenPoint(for event: NSEvent) -> CGPoint {
        window?.convertPoint(toScreen: event.locationInWindow) ?? event.locationInWindow
    }
    override func mouseUp(with event: NSEvent) {
        if dragging { interaction?.onEnd() }
        dragging = false; downPoint = nil
        window?.invalidateCursorRects(for: self)
        updateCursor(event)
    }
    override func scrollWheel(with event: NSEvent) {
        if let onScroll = interaction?.onScroll {
            onScroll(-Double(event.scrollingDeltaY) * (event.hasPreciseScrollingDeltas ? 1 : 9))
        } else { super.scrollWheel(with: event) }
    }
    override func menu(for event: NSEvent) -> NSMenu? {
        guard let actions = interaction?.menu, !actions.isEmpty else { return nil }
        let menu = NSMenu(); menu.autoenablesItems = false
        for (index, action) in actions.enumerated() {
            let item = NSMenuItem(title: action.title, action: #selector(performMenuAction(_:)), keyEquivalent: "")
            item.target = self; item.tag = index; item.isEnabled = action.enabled
            item.state = action.checked ? .on : .off
            menu.addItem(item)
        }
        return menu
    }
    @objc private func performMenuAction(_ item: NSMenuItem) {
        guard let actions = interaction?.menu, actions.indices.contains(item.tag) else { return }
        actions[item.tag].action()
    }
}

@MainActor private enum LegacyResizeCursors {
    static let descending = diagonal(ascending: false)
    static let ascending = diagonal(ascending: true)
    private static func diagonal(ascending: Bool) -> NSCursor {
        let image = NSImage(size: NSSize(width: 24, height: 24), flipped: false) { _ in
            let path = NSBezierPath()
            func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: ascending ? y : 24 - y) }
            path.move(to: p(5, 5)); path.line(to: p(19, 19))
            path.move(to: p(5, 11)); path.line(to: p(5, 5)); path.line(to: p(11, 5))
            path.move(to: p(13, 19)); path.line(to: p(19, 19)); path.line(to: p(19, 13))
            path.lineCapStyle = .round; path.lineJoinStyle = .round
            NSColor.white.setStroke(); path.lineWidth = 4; path.stroke()
            NSColor.black.setStroke(); path.lineWidth = 2; path.stroke()
            return true
        }
        return NSCursor(image: image, hotSpot: NSPoint(x: 12, y: 12))
    }
}
