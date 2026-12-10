@testable import Base
import AppKit
import SwiftUI
import XCTest

/// Windows open at the size they are made for, also when macOS has their place saved from last time.
@MainActor
final class WindowTests: XCTestCase {
    private var saved = ""

    override func setUp() async throws { saved = "MabenBaseTest-\(UUID().uuidString)" }
    override func tearDown() async throws { UserDefaults.standard.removeObject(forKey: "NSWindow Frame \(saved)") }

    private func open(resizable: Bool, size: NSSize = NSSize(width: 560, height: 490)) -> NSWindow {
        let window = makeMabenWindow(size: size, autosave: saved, resizable: resizable)
        window.setContent(Color.clear, size: size, autosave: saved)
        return window
    }

    private func contentSize(_ window: NSWindow) -> NSSize { window.contentRect(forFrameRect: window.frame).size }

    /// Settings can't be resized, and macOS gives such a window only its place back, never its size. It
    /// opened with no size at all, so choosing Settings… showed nothing, every time but the first.
    func testAWindowThatCantBeResizedOpensAtItsSizeWhereItWasLeft() {
        var window = open(resizable: false)
        XCTAssertEqual(contentSize(window), NSSize(width: 560, height: 490), "the first time, with nothing saved")
        window.setFrameTopLeftPoint(NSPoint(x: 140, y: 700))
        window.saveFrame(usingName: saved)
        window.close()

        window = open(resizable: false)
        XCTAssertEqual(contentSize(window), NSSize(width: 560, height: 490), "the next time, with its place saved")
        XCTAssertEqual(window.frame.minX, 140)
        XCTAssertEqual(window.frame.maxY, 700, "where it was left")
    }

    func testAWindowThatCanBeResizedOpensAsItWasLeft() {
        var window = open(resizable: true)
        XCTAssertEqual(contentSize(window), NSSize(width: 560, height: 490))
        window.setFrame(NSRect(x: 120, y: 160, width: 700, height: 520), display: false)
        window.saveFrame(usingName: saved)
        window.close()

        window = open(resizable: true)
        XCTAssertEqual(window.frame, NSRect(x: 120, y: 160, width: 700, height: 520))
    }

    /// A frame saved by a copy that had this bug, or changed by hand, is no reason to open with nothing to see.
    func testASavedFrameWithoutASizeIsntUsed() {
        for resizable in [false, true] {
            UserDefaults.standard.set("140 210 0 0 0 0 1920 1205 ", forKey: "NSWindow Frame \(saved)")
            let window = open(resizable: resizable)
            XCTAssertEqual(contentSize(window), NSSize(width: 560, height: 490), resizable ? "resizable" : "fixed size")
        }
    }
}
