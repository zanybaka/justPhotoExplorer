import XCTest
@testable import PhotoExplorerCore

final class SelectionAndPlanTests: XCTestCase {
    func testFolderCheckboxStatesAndMassActions() {
        let entries = [
            TestSupport.entry("100APPLE/IMG_1.JPG"),
            TestSupport.entry("100APPLE/IMG_2.JPG"),
            TestSupport.entry("100APPLE/IMG_3.HEIC")
        ]
        var selection = SelectionModel()
        XCTAssertEqual(selection.folderState(PathComponents("100APPLE"), entries: entries), .checked)
        selection.setChecked(entries[0], false)
        XCTAssertEqual(selection.folderState(PathComponents("100APPLE"), entries: entries), .mixed)
        selection.setChecked(entries[0], true)
        XCTAssertEqual(selection.folderState(PathComponents("100APPLE"), entries: entries), .checked)
        selection.uncheckAll(entries: entries, filter: .photos, hideScreenshots: false)
        XCTAssertEqual(selection.folderState(PathComponents("100APPLE"), entries: entries), .unchecked)
        selection.checkAll(entries: entries, filter: .photos, hideScreenshots: false)
        XCTAssertEqual(selection.folderState(PathComponents("100APPLE"), entries: entries), .checked)
    }

    func testRecentlyDeletedRequiresExplicitCheck() {
        let normal = TestSupport.entry("100APPLE/IMG_1.JPG")
        let recent = TestSupport.entry("100APPLE/IMG_2.JPG", trash: .recent)
        var selection = SelectionModel()
        XCTAssertTrue(selection.isChecked(normal))
        XCTAssertFalse(selection.isChecked(recent))
        selection.checkAll(entries: [normal, recent], filter: .photos, hideScreenshots: false)
        XCTAssertFalse(selection.isChecked(recent))
        selection.setChecked(recent, true)
        XCTAssertTrue(selection.isChecked(recent))
        selection.uncheckAll(entries: [normal, recent], filter: .photos, hideScreenshots: false)
        XCTAssertFalse(selection.isChecked(recent))
    }

    func testFolderRuleResetsChildExceptions() {
        let child = TestSupport.entry("100APPLE/SUB/IMG_1.JPG")
        var selection = SelectionModel()
        selection.setChecked(child, false)
        XCTAssertFalse(selection.isChecked(child))
        selection.setFolder(PathComponents("100APPLE/SUB"), checked: true, entries: [child])
        XCTAssertTrue(selection.isChecked(child))
        selection.setFolder(PathComponents("100APPLE/SUB"), checked: false, entries: [child])
        XCTAssertFalse(selection.isChecked(child))
    }

    func testExplicitRowLimitsCopyAndExpandsLivePair() {
        let photo = TestSupport.entry(
            "100APPLE/IMG_1.HEIC",
            liveGroup: "g1",
            role: .photo
        )
        let mov = TestSupport.entry(
            "100APPLE/IMG_1.MOV",
            liveGroup: "g1",
            role: .video
        )
        let other = TestSupport.entry("100APPLE/IMG_2.HEIC")
        var selection = SelectionModel()
        selection.setExplicitSelection([photo.path])
        let checked = selection.checkedEntries(
            [photo, mov, other],
            filter: .photos,
            includeLiveVideo: true,
            hideScreenshots: false
        )
        XCTAssertEqual(Set(checked.map(\.path)), Set([photo.path, mov.path]))
        let plan = CopyPlanner.makePlan(
            entries: [photo, mov, other],
            selection: selection,
            configuration: JobConfiguration(filter: .photos, includeLiveVideo: true),
            scope: .rows([photo.path.storageKey]),
            showRecentlyDeleted: false,
            baseFolder: PathComponents("100APPLE")
        )
        XCTAssertEqual(Set(plan.items.map(\.sourcePath)), Set([photo.path, mov.path]))
        XCTAssertTrue(plan.items.allSatisfy { $0.targetRelativePath.components.count == 1 })
    }

    func testLiveVideoAndBurstFoldersAreIndependent() throws {
        let photo = TestSupport.entry("100APPLE/IMG_1.HEIC", liveGroup: "a", role: .photo)
        let mov = TestSupport.entry("100APPLE/IMG_1.MOV", liveGroup: "a", role: .video)
        let burst = TestSupport.entry("100APPLE/IMG_2.JPG", burst: "b")
        let folder = CopyScope.folder(PathComponents("100APPLE"))
        var selection = SelectionModel()
        func plan(_ filter: TypeFilter, _ withVideo: Bool, _ grouped: Bool, _ scope: CopyScope) -> CopyPlan {
            let config = AppSettings(initialFilter: filter, includeLiveVideo: withVideo, groupBursts: grouped)
            return CopyPlanner.makePlan(entries: [photo, mov, burst], selection: selection,
                configuration: config.jobConfiguration, scope: scope, showRecentlyDeleted: false)
        }
        let defaults = AppSettings()
        XCTAssertFalse(defaults.includeLiveVideo)
        XCTAssertFalse(defaults.groupBursts)
        for group in [false, true] {
            for video in [false, true] {
                let all = plan(.all, video, group, folder)
                XCTAssertEqual(all.items.count, 3)
                let still = try XCTUnwrap(all.items.first { $0.sourcePath == photo.path })
                let movie = try XCTUnwrap(all.items.first { $0.sourcePath == mov.path })
                let single = try XCTUnwrap(all.items.first { $0.sourcePath == burst.path })
                XCTAssertEqual(still.targetRelativePath.parent, movie.targetRelativePath.parent)
                XCTAssertEqual(single.targetRelativePath.components.count, group ? 3 : 2)
                let selected = CopyScope.rows([photo.id])
                XCTAssertEqual(plan(.all, video, group, selected).items.map(\.sourcePath), [photo.path])
                XCTAssertEqual(plan(.photos, video, group, selected).items.count, video ? 2 : 1)
                XCTAssertEqual(plan(.photos, video, group, folder).items.count, video ? 3 : 2)
                XCTAssertEqual(plan(.videos, video, group, folder).items.map(\.sourcePath), [mov.path])
            }
        }
        selection.setChecked(mov, false)
        XCTAssertEqual(plan(.photos, true, true, .rows([photo.id])).items.map(\.sourcePath), [photo.path])
        selection.setChecked(mov, true)
        selection.setChecked(photo, false)
        XCTAssertEqual(plan(.photos, true, false, folder).items.map(\.sourcePath), [burst.path])
        XCTAssertEqual(plan(.photos, true, false, .rows([mov.id])).items.map(\.sourcePath), [mov.path])
        XCTAssertTrue(plan(.all, true, false, .rows([])).items.isEmpty)
    }

    func testPlanFolderPreservesFolderNameAndFilter() {
        let entries = [
            TestSupport.entry("100APPLE/IMG_1.HEIC"),
            TestSupport.entry("100APPLE/IMG_2.MOV"),
            TestSupport.entry("100APPLE/IMG_3.AAE"),
            TestSupport.entry("100APPLE/SUB/IMG_4.HEIC")
        ]
        let selection = SelectionModel()
        let plan = CopyPlanner.makePlan(
            entries: entries,
            selection: selection,
            configuration: JobConfiguration(filter: .photos),
            scope: .folder(PathComponents("100APPLE")),
            showRecentlyDeleted: false
        )
        XCTAssertEqual(plan.items.count, 2)
        XCTAssertEqual(Set(plan.items.map(\.targetRelativePath.string)), Set(["100APPLE/IMG_1.HEIC", "100APPLE/SUB/IMG_4.HEIC"]))
    }

    func testHEICModes() {
        let heic = TestSupport.entry("100APPLE/IMG_1.HEIC")
        let selection = SelectionModel()
        let onlyJPEG = CopyPlanner.makePlan(
            entries: [heic],
            selection: selection,
            configuration: JobConfiguration(filter: .photos, makeJPEG: true, keepHEIC: false),
            scope: .folder(PathComponents("100APPLE")),
            showRecentlyDeleted: false
        )
        XCTAssertEqual(onlyJPEG.items.count, 1)
        XCTAssertEqual(onlyJPEG.items[0].outputKind, .jpeg)
        XCTAssertEqual(onlyJPEG.items[0].targetRelativePath.name, "IMG_1.jpg")
        let both = CopyPlanner.makePlan(
            entries: [heic],
            selection: selection,
            configuration: JobConfiguration(filter: .photos, makeJPEG: true, keepHEIC: true),
            scope: .folder(PathComponents("100APPLE")),
            showRecentlyDeleted: false
        )
        XCTAssertEqual(both.items.count, 2)
        XCTAssertEqual(Set(both.items.map(\.outputKind)), Set([.jpeg, .original]))
    }

    func testBurstGroupingNameIsStable() {
        let entries = [
            TestSupport.entry("100APPLE/IMG_10.JPG", burst: "burst-1"),
            TestSupport.entry("100APPLE/IMG_9.JPG", burst: "burst-1")
        ]
        let selection = SelectionModel()
        let plan = CopyPlanner.makePlan(
            entries: entries,
            selection: selection,
            configuration: JobConfiguration(filter: .photos, groupBursts: true),
            scope: .folder(PathComponents("100APPLE")),
            showRecentlyDeleted: false
        )
        XCTAssertEqual(plan.items.count, 2)
        let folders = Set(plan.items.compactMap { $0.targetRelativePath.components.dropLast().last })
        XCTAssertEqual(folders.count, 1)
        XCTAssertTrue(folders.first!.hasPrefix("Серия IMG_9"))
    }

    func testEmptySelection() {
        let selection = SelectionModel()
        let plan = CopyPlanner.makePlan(
            entries: [TestSupport.entry("100APPLE/IMG_1.JPG", trash: .recent)],
            selection: selection,
            configuration: JobConfiguration(filter: .photos),
            scope: .folder(PathComponents("100APPLE")),
            showRecentlyDeleted: false
        )
        XCTAssertTrue(plan.items.isEmpty)
        XCTAssertTrue(plan.notes.contains("Ничего не выбрано."))
    }

    func testFilterDoesNotChangeCheckedState() {
        var selection = SelectionModel()
        let photo = TestSupport.entry("100APPLE/IMG_1.JPG")
        let video = TestSupport.entry("100APPLE/IMG_2.MOV")
        selection.setChecked(video, false)
        selection.filterChanged()
        XCTAssertTrue(selection.isChecked(photo))
        XCTAssertFalse(selection.isChecked(video))
    }
}
