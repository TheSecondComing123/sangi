import AppKit

enum BarPositionMode: String {
    case remember, centre
}

struct BarPosition: Equatable {
    let left: CGFloat
    let top: CGFloat

    init(left: CGFloat, top: CGFloat) {
        self.left = left
        self.top = top
    }

    init(topLeft: CGPoint, in visible: CGRect) {
        self.init(left: topLeft.x - visible.minX, top: visible.maxY - topLeft.y)
    }

    func topLeft(in visible: CGRect) -> CGPoint {
        CGPoint(x: visible.minX + left, y: visible.maxY - top)
    }

    static func standard(in visible: CGRect, width: CGFloat) -> Self {
        Self(left: (visible.width - min(width, visible.width)) / 2, top: visible.height * 0.2)
    }

    static func resolved(_ saved: Self?, in visible: CGRect, width: CGFloat) -> Self {
        if let saved, saved.fits(in: visible, width: width) { return saved }
        return standard(in: visible, width: width)
    }

    // Validate against the compact input row so temporary answer growth never invalidates the anchor.
    func fits(in visible: CGRect, width: CGFloat) -> Bool {
        let inputHeight = min(Theme.barRowMinimum + 2 * Theme.rowInset, visible.height)
        return left >= 0 && left <= visible.width - min(width, visible.width)
            && top >= 0 && top <= visible.height - inputHeight
    }

    func frame(size: CGSize, in visible: CGRect) -> CGRect {
        let width = min(size.width, visible.width)
        let height = min(size.height, visible.height)
        let point = topLeft(in: visible)
        return CGRect(x: min(max(point.x, visible.minX), visible.maxX - width),
                      y: min(max(point.y - height, visible.minY), visible.maxY - height),
                      width: width, height: height)
    }

    func snapped(to standard: Self) -> (position: Self, horizontal: Bool, vertical: Bool) {
        let horizontal = abs(left - standard.left) <= Theme.barSnapDistance
        let vertical = abs(top - standard.top) <= Theme.barSnapDistance
        return (Self(left: horizontal ? standard.left : left, top: vertical ? standard.top : top), horizontal, vertical)
    }
}

struct BarPositionStore {
    let defaults: UserDefaults?
    private static let key = "barDisplayPositions"

    func savedPosition(for id: UUID?, mode: BarPositionMode) -> BarPosition? {
        guard mode == .remember, let id,
              let values = defaults?.dictionary(forKey: Self.key)?[id.uuidString] as? [Double], values.count == 2
        else { return nil }
        return BarPosition(left: values[0], top: values[1])
    }

    func save(_ position: BarPosition, for id: UUID) {
        var positions = defaults?.dictionary(forKey: Self.key) ?? [:]
        positions[id.uuidString] = [Double(position.left), Double(position.top)]
        defaults?.set(positions, forKey: Self.key)
    }

    func reset(display id: UUID) {
        var positions = defaults?.dictionary(forKey: Self.key) ?? [:]
        positions.removeValue(forKey: id.uuidString)
        defaults?.set(positions, forKey: Self.key)
    }

    func resetAll() {
        defaults?.removeObject(forKey: Self.key)
    }
}

struct BarDisplay: Equatable {
    let id: UUID?
    let visible: CGRect
    private let screen: NSScreen?

    @MainActor static func current(at point: CGPoint = NSEvent.mouseLocation) -> Self? {
        let screen = NSScreen.screens.first { $0.frame.contains(point) } ?? NSScreen.main
        return screen.map(Self.init(screen:))
    }

    @MainActor init(screen: NSScreen) {
        let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        let uuid = number.flatMap { CGDisplayCreateUUIDFromDisplayID($0.uint32Value)?.takeRetainedValue() }
        let id = uuid.flatMap { UUID(uuidString: CFUUIDCreateString(nil, $0) as String) }
        self.init(id: id, visible: screen.visibleFrame, screen: screen)
    }

    init(id: UUID?, visible: CGRect, screen: NSScreen? = nil) {
        self.id = id
        self.visible = visible
        self.screen = screen
    }

    @MainActor func refreshed() -> Self {
        guard let screen else { return self }
        return Self(id: id, visible: screen.visibleFrame, screen: screen)
    }

    @MainActor func connected(near point: CGPoint) -> Self? {
        guard let screen else { return self }
        let number = NSDeviceDescriptionKey("NSScreenNumber")
        if let current = NSScreen.screens.first(where: {
            $0.deviceDescription[number] as? NSNumber == screen.deviceDescription[number] as? NSNumber
        }) {
            return Self(screen: current)
        }
        return Self.current(at: point)
    }
}
