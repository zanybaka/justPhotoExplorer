import XCTest
@testable import PhotoExplorerCore

final class FolderVisibilityTests: XCTestCase {
    func testServiceAndDotFoldersAreNeverVisible() {
        let visibility = FolderVisibility()
        XCTAssertFalse(visibility.isVisible(
            PathComponents("100APPLE/.MISC"),
            currentFolder: PathComponents.root,
            showEmptyFolders: true
        ))
        XCTAssertFalse(visibility.isVisible(
            PathComponents(".MISC"),
            currentFolder: PathComponents.root,
            showEmptyFolders: true
        ))
        XCTAssertTrue(FolderVisibility.isServiceName(".MISC"))
        XCTAssertFalse(FolderVisibility.isServiceName("100APPLE"))
    }

    func testUnprobedFolderIsHiddenUntilChecked() {
        let visibility = FolderVisibility()
        XCTAssertFalse(visibility.isVisible(
            PathComponents("100APPLE"),
            currentFolder: PathComponents.root,
            showEmptyFolders: false
        ))
        XCTAssertTrue(visibility.isVisible(
            PathComponents("100APPLE"),
            currentFolder: PathComponents.root,
            showEmptyFolders: true
        ))
    }

    func testEmptyAndNonEmptyFolders() {
        var visibility = FolderVisibility()
        visibility.record(PathComponents("100APPLE"), hasVisibleEntries: false)
        visibility.record(PathComponents("101APPLE"), hasVisibleEntries: true)
        XCTAssertFalse(visibility.isVisible(
            PathComponents("100APPLE"),
            currentFolder: PathComponents.root,
            showEmptyFolders: false
        ))
        XCTAssertTrue(visibility.isVisible(
            PathComponents("101APPLE"),
            currentFolder: PathComponents.root,
            showEmptyFolders: false
        ))
        XCTAssertEqual(visibility.hasVisibleEntries(for: PathComponents("100APPLE")), false)
        XCTAssertEqual(visibility.hasVisibleEntries(for: PathComponents("101APPLE")), true)
        XCTAssertNil(visibility.hasVisibleEntries(for: PathComponents("102APPLE")))
    }

    func testCurrentFolderAndAncestorsRemainVisible() {
        var visibility = FolderVisibility()
        visibility.record(PathComponents("100APPLE"), hasVisibleEntries: false)
        visibility.record(PathComponents("100APPLE/SUB"), hasVisibleEntries: false)
        let current = PathComponents("100APPLE/SUB")
        XCTAssertTrue(visibility.isVisible(
            PathComponents("100APPLE"),
            currentFolder: current,
            showEmptyFolders: false
        ))
        XCTAssertTrue(visibility.isVisible(
            PathComponents("100APPLE/SUB"),
            currentFolder: current,
            showEmptyFolders: false
        ))
    }

    func testResetForgetsPreviousSession() {
        var visibility = FolderVisibility()
        visibility.record(PathComponents("100APPLE"), hasVisibleEntries: true)
        visibility.reset()
        XCTAssertNil(visibility.hasVisibleEntries(for: PathComponents("100APPLE")))
        XCTAssertFalse(visibility.isVisible(
            PathComponents("100APPLE"),
            currentFolder: PathComponents.root,
            showEmptyFolders: false
        ))
    }
}
