import SwiftUI

/// SwiftUI hit-tests the paper behind its controls. AppKit supplies window-relative mouse events.
struct BarDragSurface: NSGestureRecognizerRepresentable {
    func makeNSGestureRecognizer(context: Context) -> Recognizer { Recognizer() }

    final class Recognizer: NSGestureRecognizer {
        private var press: (point: CGPoint, topLeft: CGPoint)?
        private var lastClick: (point: CGPoint, time: TimeInterval)?
        private var panel: BarPanel? { view?.window as? BarPanel }

        override func mouseDown(with event: NSEvent) {
            super.mouseDown(with: event)
            guard let panel else { return }
            press = (screenPoint(for: event, in: panel), CGPoint(x: panel.frame.minX, y: panel.frame.maxY))
        }

        override func mouseDragged(with event: NSEvent) {
            super.mouseDragged(with: event)
            guard let panel, let press else { return }
            let point = screenPoint(for: event, in: panel)
            let dx = point.x - press.point.x
            let dy = point.y - press.point.y
            if state == .possible {
                guard hypot(dx, dy) >= Theme.barDragThreshold else { return }
                state = .began
                lastClick = nil
            } else if state == .began || state == .changed {
                state = .changed
            }
            guard state == .began || state == .changed else { return }
            panel.drag(to: CGPoint(x: press.topLeft.x + dx, y: press.topLeft.y + dy), pointer: point)
        }

        override func mouseUp(with event: NSEvent) {
            super.mouseUp(with: event)
            guard let panel, let press else { return }
            self.press = nil
            let point = screenPoint(for: event, in: panel)
            if state == .began || state == .changed {
                panel.drag(to: CGPoint(x: press.topLeft.x + point.x - press.point.x,
                                       y: press.topLeft.y + point.y - press.point.y), pointer: point)
                panel.finishDrag()
                state = .ended
            } else if state == .possible {
                guard hypot(point.x - press.point.x, point.y - press.point.y) < Theme.barDragThreshold else {
                    lastClick = nil
                    state = .failed
                    return
                }
                let interval = NSEvent.doubleClickInterval
                if event.clickCount == 2, let lastClick, event.timestamp - lastClick.time <= (interval > 0 ? interval : 0.5),
                   hypot(point.x - lastClick.point.x, point.y - lastClick.point.y) <= Theme.barDragThreshold {
                    self.lastClick = nil
                    panel.resetPosition(onlyCurrentDisplay: true)
                    state = .recognized
                } else {
                    lastClick = (point, event.timestamp)
                    state = .failed
                }
            }
        }

        override func reset() {
            if press != nil {
                panel?.finishDrag()
                lastClick = nil
            }
            press = nil
            super.reset()
        }

        private func screenPoint(for event: NSEvent, in panel: BarPanel) -> CGPoint {
            // A window-backed CG event carries the screen point at delivery time, even if the panel
            // has since moved. With no window server, only the local point is available.
            if event.window != nil, let cgEvent = event.cgEvent { return cgEvent.unflippedLocation }
            return panel.convertPoint(toScreen: event.locationInWindow)
        }
    }
}
