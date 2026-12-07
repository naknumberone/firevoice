import AppKit
import Testing

@testable import FireVoice

@MainActor
struct DictationPanelPlacementTests {
    @Test func anchorsToDisplayBottomAsTheTranscriptGrows() {
        let display = NSRect(x: -1920, y: -240, width: 1920, height: 1080)
        for size in [NSSize(width: 62, height: 26), NSSize(width: 360, height: 112)] {
            let frame = DictationPanel.placement(size: size, screen: display)
            #expect(frame.midX == display.midX)
            #expect(frame.minY == display.minY + 4)
            #expect(frame.size == size)
        }
    }

    @Test func shownPanelSitsAtThePhysicalEdgeAboveTheDockLayer() throws {
        let panel = DictationPanel()
        defer { panel.hide() }
        let existing = Set(NSApp.windows.map(ObjectIdentifier.init))
        panel.show(.processing)
        let window = try #require(
            NSApp.windows.first {
                !existing.contains(ObjectIdentifier($0)) && $0.isVisible
                    && $0.contentView is TranscriptSurface
            })
        let screen = try #require(window.screen)
        #expect(window.frame.minY == screen.frame.minY + 4)
        #expect(window.level.rawValue > Int(CGWindowLevelForKey(.dockWindow)))
        #expect(window.ignoresMouseEvents)
    }
}
