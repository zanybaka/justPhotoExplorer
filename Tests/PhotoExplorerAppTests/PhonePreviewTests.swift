#if DEBUG
import AppKit
import XCTest
import SwiftUI
import PhotoExplorerLink
@testable import PhotoExplorerCore
@testable import PhotoExplorerApp

@MainActor
final class PhonePreviewTests: XCTestCase {
    func testReadsOnlyOnePhotoWithoutDestinationOrCopyRecord() async throws {
        let path = try PathComponents(["101APPLE", "IMG_001.PNG"])
        let source = InMemoryDeviceSource()
        let pixels = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 5,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        let png = try XCTUnwrap(pixels.representation(using: .png, properties: [:]))
        await source.addFile(path, data: png)
        let entry = try await source.stat(path).entry
        let device = LinkedDevice(identity: DeviceIdentity(stableID: "test", displayName: "Phone"),
            sessionID: 1, deviceKey: "test", source: source)
        let model = AppModel(testDevice: device, folder: .root, target: nil,
            defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)))
        model.currentEntries = [entry]
        model.updateTableSelection([entry.id])
        model.previewSelection()
        for _ in 0..<100 where model.phonePreview == nil { try await Task.sleep(for: .milliseconds(5)) }
        guard case let .photo(photo, link) = model.phonePreview?.content else {
            return XCTFail("Не открыт просмотр с телефона")
        }
        let image = try await PhonePhotoPreview.load(photo, from: link)
        XCTAssertEqual(image.width, 8)
        XCTAssertEqual(image.height, 5)
        let reads = await source.readCalls
        XCTAssertEqual(reads, 1)
        XCTAssertNil(model.destination)
        XCTAssertNil(model.activeJob)
        XCTAssertTrue(model.copyStatuses.isEmpty)
        XCTAssertEqual(model.tableSelection, [entry.id])
    }

    func testChangedAndNonPhotoFilesDoNotStartReading() async throws {
        let path = try PathComponents(["101APPLE", "IMG_001.JPG"])
        let source = InMemoryDeviceSource()
        await source.addFile(path, data: Data([1, 2]))
        let old = try await source.stat(path).entry
        await source.addFile(path, data: Data([1, 2, 3]))
        for entry in [old, FileEntry(path: path, category: .video)] {
            do {
                _ = try await PhonePhotoPreview.load(entry, from: source)
                XCTFail("Неожиданный просмотр")
            } catch is PhonePhotoPreview.Failure {}
        }
        let reads = await source.readCalls
        XCTAssertEqual(reads, 0)
    }

    func testCorruptPhotoAndDisconnection() async throws {
        let path = try PathComponents(["101APPLE", "IMG_001.HEIC"])
        let source = InMemoryDeviceSource()
        await source.addFile(path, data: Data([1, 2, 3]))
        let entry = try await source.stat(path).entry
        do {
            _ = try await PhonePhotoPreview.load(entry, from: source)
            XCTFail("Повреждённое фото")
        } catch PhonePhotoPreview.Failure.unreadable {}
        await source.setFailure(.disconnected)
        do {
            _ = try await PhonePhotoPreview.load(entry, from: source)
            XCTFail("Ожидался обрыв соединения")
        } catch DeviceSourceError.disconnected {}
    }

    func testAppearanceFollowsSystemUnlessOverridden() {
        XCTAssertNil(WindowAppearance.system.scheme)
        XCTAssertEqual(WindowAppearance.light.scheme, .light)
        XCTAssertEqual(WindowAppearance.dark.scheme, .dark)
    }
}
#endif
