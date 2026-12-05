import SwiftUI

/// Handles mouse events that fall through the bar's controls to the paper.
struct BarDragSurface: NSViewRepresentable {
    func makeNSView(context: Context) -> Surface { Surface() }
    func updateNSView(_ view: Surface, context: Context) {}

    final class Surface: NSView {
        private var grabOffset: CGPoint?
        private var dragged = false

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override var mouseDownCanMoveWindow: Bool { false }

        override func hitTest(_ point: NSPoint) -> NSView? {
            let local = convert(point, from: superview)
            let paper = CGPath(roundedRect: bounds, cornerWidth: Theme.panelRadius,
                               cornerHeight: Theme.panelRadius, transform: nil)
            return paper.contains(local) ? self : nil
        }

        override func mouseDown(with event: NSEvent) {
            guard let panel = window as? BarPanel else { return }
            let point = panel.convertPoint(toScreen: event.locationInWindow)
            grabOffset = CGPoint(x: panel.frame.minX - point.x, y: panel.frame.maxY - point.y)
            dragged = false
        }

        override func mouseDragged(with event: NSEvent) {
            guard let panel = window as? BarPanel, let grabOffset else { return }
            var point = NSEvent.mouseLocation
            #if DEBUG
            if E2E.enabled { point = panel.convertPoint(toScreen: event.locationInWindow) }
            #endif
            let topLeft = CGPoint(x: point.x + grabOffset.x, y: point.y + grabOffset.y)
            panel.drag(from: topLeft, to: point)
            dragged = true
        }

        override func mouseUp(with event: NSEvent) {
            guard let panel = window as? BarPanel, grabOffset != nil else { return }
            grabOffset = nil
            if dragged { panel.rememberPosition() }
            else if event.clickCount == 2 { panel.resetPosition(onlyCurrentDisplay: true) }
        }
    }
}
