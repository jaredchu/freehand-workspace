import SwiftUI
import XCTest
@testable import FreehandWorkspace

/// Send clicks to the test's own offscreen window. No global events, real sessions or timers.
@MainActor
final class SchedulePickerUITests: XCTestCase {
    private struct Host: View {
        let source: ScheduleConversation
        let use: () -> Void
        @State private var show = false

        var body: some View {
            Color.clear.onAppear { show = true }
                .sheet(isPresented: $show) {
                    ScheduleConversationView(source: source) { _ in use() }
                        .frame(width: 580, height: 510)
                }
        }
    }

    private func click(_ sheet: NSWindow, x: CGFloat) throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: NSPoint(x: x, y: 27), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: sheet.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            sheet.sendEvent(event)
        }
    }

    func testCancelWhileChecking() async throws { try await exercise(.cancel) }
    func testWindowDisappearsWhileChecking() async throws { try await exercise(.closeWindow) }
    func testSheetDismissedWhileChecking() async throws { try await exercise(.endSheet) }
    func testUnrelatedWindowDoesNotCancelHandoff() async throws { try await exercise(.unrelated) }

    private enum Action { case cancel, closeWindow, endSheet, unrelated }

    private func exercise(_ action: Action) async throws {
        _ = NSApplication.shared
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let started = expectation(description: "Waiting on slow disk")
        let finished = expectation(description: "Probe released after dismissal")
        let origin = ScheduleConversation.Origin {
            XCTAssertFalse(Thread.isMainThread)
            started.fulfill()
            let signal = gate.wait(timeout: .now() + 6)
            XCTAssertEqual(signal, .success)
            finished.fulfill()
            return true
        }
        var source = ScheduleConversation(.releaseBuild, records: [(1, .init(kind: "user", text: "Sample"))], origin: origin)
        source.selected = [try XCTUnwrap(source.messages.first).id]
        source.reads = ["context.md"]
        let window = NSWindow(contentRect: .init(x: -6000, y: -6000, width: 720, height: 660),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        var handoffs = 0
        window.contentView = NSHostingView(rootView: Host(source: source, use: {
            XCTAssertEqual(action, .unrelated, "Late editor handoff")
            handoffs += 1
        }))
        window.orderBack(nil)
        for _ in 0..<100 where window.attachedSheet == nil { try await Task.sleep(for: .milliseconds(20)) }
        let sheet = try XCTUnwrap(window.attachedSheet)
        try await Task.sleep(for: .milliseconds(350)) // finish the sheet presentation animation
        try click(sheet, x: 517) // Use in draft
        await fulfillment(of: [started], timeout: 2)
        switch action {
        case .cancel: try click(sheet, x: 45)
        case .closeWindow: window.close()
        case .endSheet: window.endSheet(sheet)
        case .unrelated:
            let other = NSWindow()
            other.isReleasedWhenClosed = false
            other.close()
        }
        if action != .unrelated {
            for _ in 0..<100 where !origin.revoked || sheet.isVisible { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertFalse(sheet.isVisible)
        }
        XCTAssertEqual(origin.revoked, action != .unrelated)
        gate.signal()
        await fulfillment(of: [finished], timeout: 2)
        if action == .unrelated {
            for _ in 0..<100 where handoffs == 0 { try await Task.sleep(for: .milliseconds(20)) }
        } else {
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertEqual(handoffs, action == .unrelated ? 1 : 0)
        XCTAssertEqual(origin.revoked, action != .unrelated)
    }
}
