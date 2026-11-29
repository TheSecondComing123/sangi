import AppKit

@MainActor
enum MenuBarIcon {
    static let image = make()

    static func make(size: CGFloat = 18) -> NSImage {
        let image = NSImage(size: NSSize(width: size, height: size), flipped: true) { bounds in
            // The brush radical's lead and sweep share one silhouette at status-item sizes.
            let radical = NSBezierPath()
            radical.move(to: NSPoint(x: 2, y: 9))
            radical.curve(to: NSPoint(x: 5.4, y: 8.7), controlPoint1: NSPoint(x: 3.1, y: 9.1), controlPoint2: NSPoint(x: 4.4, y: 8.1))
            radical.curve(to: NSPoint(x: 6.9, y: 11.1), controlPoint1: NSPoint(x: 6, y: 9.1), controlPoint2: NSPoint(x: 6.5, y: 10.3))
            radical.line(to: NSPoint(x: 9.4, y: 4.3))
            radical.curve(to: NSPoint(x: 10.6, y: 3.5), controlPoint1: NSPoint(x: 9.6, y: 3.7), controlPoint2: NSPoint(x: 10.1, y: 3.5))
            radical.line(to: NSPoint(x: 16, y: 3.5))
            radical.curve(to: NSPoint(x: 14.8, y: 5.5), controlPoint1: NSPoint(x: 16.6, y: 3.5), controlPoint2: NSPoint(x: 15.9, y: 5.4))
            radical.line(to: NSPoint(x: 11, y: 5.6))
            radical.line(to: NSPoint(x: 8, y: 13.8))
            radical.curve(to: NSPoint(x: 5.9, y: 14), controlPoint1: NSPoint(x: 7.6, y: 14.9), controlPoint2: NSPoint(x: 6.5, y: 14.9))
            radical.curve(to: NSPoint(x: 4.3, y: 11), controlPoint1: NSPoint(x: 5.4, y: 13.3), controlPoint2: NSPoint(x: 4.8, y: 11.6))
            radical.curve(to: NSPoint(x: 2.2, y: 11), controlPoint1: NSPoint(x: 3.9, y: 10.5), controlPoint2: NSPoint(x: 3, y: 11.2))
            radical.curve(to: NSPoint(x: 2, y: 9), controlPoint: NSPoint(x: 1.2, y: 10))
            radical.close()
            radical.transform(using: AffineTransform(scaleByX: bounds.width / 18, byY: bounds.height / 18))
            NSColor.black.setFill()
            radical.fill()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Sangi"
        return image
    }
}
