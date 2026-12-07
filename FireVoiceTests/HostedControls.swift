import SwiftUI
import Testing

/// SwiftUI's virtual accessibility nodes implement the AppKit selectors without
/// declaring conformance to NSAccessibilityProtocol.
@MainActor
struct HostedControl {
    let object: NSObject

    var identifier: String? { (object as AnyObject).accessibilityIdentifier?() }
    var label: String? { (object as AnyObject).accessibilityLabel?() }
    var title: String? { (object as AnyObject).accessibilityTitle?() }
    var value: Any? { (object as AnyObject).accessibilityValue?() }
    var role: NSAccessibility.Role? { (object as AnyObject).accessibilityRole?() }
    var enabled: Bool? { (object as AnyObject).isAccessibilityEnabled?() }
    var children: [HostedControl] {
        let values = (object as AnyObject).accessibilityChildren?() ?? []
        return values.compactMap { ($0 as? NSObject).map(HostedControl.init) }
    }

    func press() -> Bool {
        if let button = object as? NSButton {
            button.performClick(nil)
            return true
        }
        return (object as AnyObject).accessibilityPerformPress?() == true
    }
}

@MainActor
final class HostedControls {
    let window: NSWindow

    init(_ view: some View) {
        // Request the host's own AX windows so SwiftUI materializes accessibility nodes.
        var windows: CFTypeRef?
        AXUIElementCopyAttributeValue(
            AXUIElementCreateApplication(getpid()), kAXWindowsAttribute as CFString, &windows)
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 840, height: 640),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = NSHostingController(
            rootView: view.environment(\.accessibilityEnabled, true).frame(width: 840, height: 640))
        window.setContentSize(NSSize(width: 840, height: 640))
        window.orderFront(nil)
        window.contentView?.layoutSubtreeIfNeeded()
    }

    func close() {
        if let sheet = window.attachedSheet { window.endSheet(sheet) }
        window.orderOut(nil)
        window.close()
    }

    func element(
        _ identifier: String, in root: NSWindow? = nil,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws -> HostedControl {
        let window = root ?? window
        var result: HostedControl?
        let deadline = ContinuousClock.now + .seconds(3)
        repeat {
            result = elements(in: window).first { $0.identifier == identifier }
            if result != nil { break }
            try await Task.sleep(for: .milliseconds(5))
        } while ContinuousClock.now < deadline
        return try #require(result, "Missing control \(identifier)", sourceLocation: sourceLocation)
    }

    func press(
        _ identifier: String, in root: NSWindow? = nil,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let target = try await element(identifier, in: root, sourceLocation: sourceLocation)
        try #require(
            target.press(), "Could not press \(identifier)", sourceLocation: sourceLocation)
    }

    func sheet(sourceLocation: SourceLocation = #_sourceLocation) async throws -> NSWindow {
        try await waitFor(sourceLocation: sourceLocation) { self.window.attachedSheet != nil }
        return try #require(window.attachedSheet, sourceLocation: sourceLocation)
    }

    func elements(in root: NSWindow) -> [HostedControl] {
        var visited = Set<ObjectIdentifier>()
        func traverse(_ item: HostedControl) -> [HostedControl] {
            guard visited.insert(ObjectIdentifier(item.object)).inserted else { return [] }
            let views = (item.object as? NSView)?.subviews.map { HostedControl(object: $0) } ?? []
            return [item] + (item.children + views).flatMap(traverse)
        }
        return traverse(HostedControl(object: root))
            + (root.contentView.map { traverse(HostedControl(object: $0)) } ?? [])
    }
}
