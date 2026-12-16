import XCTest
@testable import PhotoExplorerCore

final class MetadataMapperTests: XCTestCase {
    func testPairsLivePhotoAndIgnoresUnrelatedMOV() {
        let photo = TestSupport.entry("100APPLE/IMG_1.HEIC", quality: .unknown)
        let paired = TestSupport.entry("100APPLE/IMG_1.MOV", quality: .unknown)
        let unrelated = TestSupport.entry("100APPLE/IMG_2.MOV", quality: .unknown)
        let snapshot = PhotosLibrarySnapshot(
            fingerprint: MetadataFingerprint(
                databaseSize: 1,
                databaseModified: nil,
                walSize: 0,
                walModified: nil,
                schemaHash: "schema",
                algorithmVersion: 1
            ),
            assets: [
                "100APPLE/IMG_1.HEIC": PhotosAssetInfo(
                    directory: "100APPLE",
                    fileName: "IMG_1.HEIC",
                    quality: .original,
                    screenshot: .no,
                    trash: .normal,
                    livePhotoVideoFile: "IMG_1.MOV",
                    burstGroupID: nil,
                    hasAdjustment: false,
                    sharedAlbum: false,
                    stableGroupKey: "GROUP1"
                )
            ],
            schemaSupported: true
        )
        let mapped = MetadataMapper.apply(snapshot: snapshot, to: [photo, paired, unrelated])
        let byName = Dictionary(uniqueKeysWithValues: mapped.map { ($0.name, $0) })
        XCTAssertEqual(byName["IMG_1.HEIC"]?.quality, .original)
        XCTAssertEqual(byName["IMG_1.HEIC"]?.relations.livePhotoGroupID, "GROUP1")
        XCTAssertEqual(byName["IMG_1.HEIC"]?.relations.role, .photo)
        XCTAssertEqual(byName["IMG_1.MOV"]?.relations.livePhotoGroupID, "GROUP1")
        XCTAssertEqual(byName["IMG_1.MOV"]?.relations.role, .video)
        XCTAssertNil(byName["IMG_2.MOV"]?.relations.livePhotoGroupID)
        XCTAssertEqual(byName["IMG_2.MOV"]?.quality, .unknown)
    }

    func testBurstFolderNameIsAssignedToWholeGroup() {
        let entries = [
            TestSupport.entry("100APPLE/IMG_10.JPG", quality: .unknown),
            TestSupport.entry("100APPLE/IMG_9.JPG", quality: .unknown)
        ]
        let snapshot = PhotosLibrarySnapshot(
            fingerprint: MetadataFingerprint(
                databaseSize: 1,
                databaseModified: nil,
                walSize: 0,
                walModified: nil,
                schemaHash: "schema",
                algorithmVersion: 1
            ),
            assets: [
                "100APPLE/IMG_10.JPG": PhotosAssetInfo(
                    directory: "100APPLE", fileName: "IMG_10.JPG", quality: .original,
                    screenshot: .no, trash: .normal, livePhotoVideoFile: nil,
                    burstGroupID: "B1", hasAdjustment: false, sharedAlbum: false,
                    stableGroupKey: "A"
                ),
                "100APPLE/IMG_9.JPG": PhotosAssetInfo(
                    directory: "100APPLE", fileName: "IMG_9.JPG", quality: .original,
                    screenshot: .no, trash: .normal, livePhotoVideoFile: nil,
                    burstGroupID: "B1", hasAdjustment: false, sharedAlbum: false,
                    stableGroupKey: "B"
                )
            ],
            schemaSupported: true
        )
        let mapped = MetadataMapper.apply(snapshot: snapshot, to: entries)
        let groups = Set(mapped.map { $0.relations.burstGroupID ?? "" })
        XCTAssertEqual(groups.count, 1)
        let folders = Set(mapped.compactMap(\.relations.burstSubfolderName))
        XCTAssertEqual(folders.count, 1)
        XCTAssertTrue(folders.first!.hasPrefix("Серия IMG_9"))
    }

    func testUnsupportedSchemaDoesNotWipeKnownState() {
        let entry = TestSupport.entry("100APPLE/IMG_1.JPG", quality: .original, screenshot: .yes, trash: .normal)
        let snapshot = PhotosLibrarySnapshot(
            fingerprint: MetadataFingerprint(
                databaseSize: 1, databaseModified: nil, walSize: 0, walModified: nil,
                schemaHash: "schema", algorithmVersion: 1
            ),
            assets: [:],
            schemaSupported: false
        )
        let mapped = MetadataMapper.apply(snapshot: snapshot, to: [entry])
        XCTAssertEqual(mapped.first, entry)
    }
}
