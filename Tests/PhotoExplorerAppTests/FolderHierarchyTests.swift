#if DEBUG
import AppKit
import SwiftUI
import XCTest
@testable import PhotoExplorerApp
import PhotoExplorerCore

@MainActor
final class FolderHierarchyTests: XCTestCase {
    private func outline(in view: NSView) -> NSOutlineView? {
        if let tree = view as? NSOutlineView { return tree }
        for child in view.subviews {
            if let tree = outline(in: child) { return tree }
        }
        return nil
    }

    func testDisclosureAndMarksFollowFolderDepth() async throws {
        _ = NSApplication.shared
        for depth in [1, 3, 10] {
            let folders = try (1...depth).map { try PathComponents(Array(repeating: "100APPLE", count: $0)) }
            let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
            let model = AppModel(testDevice: nil, folder: .root, target: nil, defaults: defaults)
            model.folders = folders
            model.expandedFolders = Set(folders.map(\.storageKey))
            let metrics = UKFrame.MacMetrics()
            let host = NSHostingView(rootView: FolderTreeView(model: model))
            let size = NSSize(width: metrics.sidebarWidth, height: CGFloat(depth + 4) * metrics.actionSize)
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.close() }
            host.layoutSubtreeIfNeeded()
            let tree = try XCTUnwrap(outline(in: host))
            XCTAssertEqual(tree.numberOfRows, depth + 1)
            var previous: CGFloat = 0
            for row in 0...depth {
                let cell = try XCTUnwrap(tree.view(atColumn: 0, row: row, makeIfNecessary: true) as? NSTableCellView)
                cell.layoutSubtreeIfNeeded()
                let check = try XCTUnwrap(cell.subviews.compactMap { $0 as? FileMark }.first)
                let mark = check.convert(check.bounds, to: tree)
                let icon = try XCTUnwrap(cell.imageView)
                let folder = icon.convert(icon.bounds, to: tree)
                let marker = tree.frameOfOutlineCell(atRow: row)
                func target(_ rect: NSRect) -> NSView? {
                    let center = NSPoint(x: rect.midX, y: rect.midY)
                    return tree.hitTest(tree.convert(center, to: tree.superview))
                }
                XCTAssertTrue(target(mark) === check)
                XCTAssertGreaterThan(mark.minX, previous)
                XCTAssertLessThan(mark.maxX, folder.minX)
                XCTAssertLessThan(folder.maxX, tree.visibleRect.maxX)
                XCTAssertLessThanOrEqual(cell.frame.maxX, tree.visibleRect.maxX)
                if row < depth {
                    XCTAssertTrue(target(marker) is NSButton)
                    XCTAssertFalse(target(marker) === check)
                    XCTAssertGreaterThanOrEqual(marker.minX, metrics.gap)
                    XCTAssertLessThanOrEqual(marker.maxX, mark.minX)
                }
                previous = mark.minX
            }
        }
    }

    func testHistoryRowShowsOneAccessibleCheckboxPerDevice() async throws {
        _ = NSApplication.shared
        // Включаем дерево доступности только в процессе теста и возвращаем прежнее значение.
        let attribute = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let prior = NSApp.accessibilityAttributeValue(attribute) as? Bool ?? false
        NSApp.accessibilitySetValue(true, forAttribute: attribute)
        defer { NSApp.accessibilitySetValue(prior, forAttribute: attribute) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        let model = AppModel(testDevice: nil, folder: .root, target: nil, defaults: defaults)
        let devices = ["First", "Second"].map {
            DeviceDatabaseStats(deviceKey: $0, displayName: $0, model: nil, lastConnected: nil,
                                catalogCount: 20, copyCount: 5, estimatedBytes: 1024, hasActiveJob: $0 == "Second")
        }
        model.historyStats = DatabaseStats(fileBytes: 4096, usedPageBytes: 4096, devices: devices,
                                           totalCatalog: 40, totalCopies: 10)
        let host = NSHostingView(rootView: DatabaseHistoryView(model: model, goBack: {}))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        func checkboxes(_ parent: AnyObject) -> [AnyObject] {
            let children = (parent.accessibilityChildren?() ?? []).map { $0 as AnyObject }
            return children.flatMap { child -> [AnyObject] in
                if child.accessibilityRole?() == NSAccessibility.Role.checkBox { return [child] }
                return checkboxes(child)
            }
        }
        let rows = checkboxes(host)
        XCTAssertEqual(rows.count, 2)
        let first = try XCTUnwrap(rows.first)
        XCTAssertTrue(first.accessibilityLabel?()?.contains("First") == true)
        XCTAssertTrue(first.accessibilityLabel?()?.contains("20") == true)
        XCTAssertEqual(first.accessibilityPerformPress?(), true)
        XCTAssertEqual(model.historySelected, ["First"])
        XCTAssertEqual(rows.last?.isAccessibilityEnabled?(), false)
    }
}
#endif
