import AppKit
import Testing
@testable import Sangi

@Test func barPositionUsesVisibleFrameOffsets() {
    let original = CGRect(x: -1400, y: 80, width: 1400, height: 900)
    let changed = CGRect(x: -1110, y: -100, width: 1080, height: 780)
    let position = BarPosition(topLeft: CGPoint(x: -1260, y: 750), in: original)
    #expect(position == BarPosition(left: 140, top: 230))
    #expect(position.topLeft(in: changed) == CGPoint(x: -970, y: 450))
}

@Test func barPositionStoresAndResetsEachDisplayIndependently() throws {
    let suite = "SangiTests.barPosition.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = BarPositionStore(defaults: defaults)
    let visible = CGRect(x: 10, y: 20, width: 1200, height: 800)
    let firstID = UUID()
    let secondID = UUID()
    let first = BarDisplay(id: firstID, visible: visible)
    let second = BarDisplay(id: secondID, visible: visible.offsetBy(dx: 1200, dy: 0))
    let left = BarPosition(left: 20, top: 140)
    let right = BarPosition(left: 430, top: 150)
    let standard = BarPosition(left: 260, top: 160)
    func resolve(_ display: BarDisplay, mode: BarPositionMode = .remember) -> BarPosition {
        BarPosition.resolved(store.savedPosition(for: display.id, mode: mode), in: display.visible, width: 680)
    }
    store.save(left, for: firstID)
    store.save(right, for: secondID)
    #expect(resolve(first) == left)
    #expect(resolve(second) == right)
    #expect(resolve(first, mode: .centre) == standard)

    let smaller = BarDisplay(id: secondID, visible: CGRect(x: 1200, y: 20, width: 920, height: 700))
    #expect(resolve(smaller) == BarPosition(left: 120, top: 140))
    #expect(resolve(second) == right)

    store.reset(display: firstID)
    #expect(resolve(first) == standard)
    #expect(resolve(second) == right)
    store.resetAll()
    #expect(resolve(second) == standard)
    #expect(resolve(smaller) == BarPosition(left: 120, top: 140))
}

@Test func barPositionRejectsUnreachableAnchors() {
    let visible = CGRect(x: -1000, y: 180, width: 1000, height: 600)
    for invalid in [BarPosition(left: -1, top: 20), BarPosition(left: 321, top: 20),
                    BarPosition(left: 20, top: -1), BarPosition(left: 20, top: 590),
                    BarPosition(left: .nan, top: 20), BarPosition(left: 20, top: .infinity)] {
        #expect(!invalid.fits(in: visible, width: 680))
    }
    let tooLarge = BarPosition(left: 320, top: 590).frame(size: CGSize(width: 1200, height: 900), in: visible)
    #expect(tooLarge == visible)
}

@Test func barPositionGrowthKeepsTheTopEdgeAndRecoversFromClamping() {
    let visible = CGRect(x: 20, y: 40, width: 1100, height: 850)
    let anchor = BarPosition(left: 90, top: 490)
    let compact = anchor.frame(size: CGSize(width: 680, height: 90), in: visible)
    let matrix = anchor.frame(size: CGSize(width: 680, height: 310), in: visible)
    let plot = anchor.frame(size: CGSize(width: 680, height: 410), in: visible)
    #expect(compact.maxY == 400)
    #expect(matrix.minX == compact.minX && matrix.maxY == compact.maxY)
    #expect(plot.minY == visible.minY && plot.maxY == 450)
    #expect(anchor.frame(size: compact.size, in: visible) == compact)
}

@Test func barPositionSnapsEachAxisWithinEightPoints() {
    let standard = BarPosition(left: 210, top: 170)
    let horizontal = BarPosition(left: 218, top: 178.5).snapped(to: standard)
    #expect(horizontal.horizontal && !horizontal.vertical)
    #expect(horizontal.position == BarPosition(left: 210, top: 178.5))
    let vertical = BarPosition(left: 201.5, top: 162).snapped(to: standard)
    #expect(!vertical.horizontal && vertical.vertical)
    #expect(vertical.position == BarPosition(left: 201.5, top: 170))
    let both = BarPosition(left: 202, top: 178).snapped(to: standard)
    #expect(both.horizontal && both.vertical && both.position == standard)
}
