import Foundation
import XCTest
@testable import PhotoExplorerCore

final class TestSupport {
    static func temporaryDirectory(_ name: String = UUID().uuidString) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("justPhotoExplorerTests", isDirectory: true)
            .appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.removeItem(at: url)
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        return url
    }

    static func makeStore(
        directory: URL? = nil,
        key: Data? = Data(repeating: 7, count: 32)
    ) throws -> (TransferStore, URL) {
        let dir = try directory ?? temporaryDirectory()
        let url = dir.appendingPathComponent("transfer.sqlite")
        let store = try TransferStore(url: url, keyProvider: StaticDeviceKeyProvider(key: key))
        return (store, url)
    }

    static func entry(
        _ path: String,
        size: Int64 = 100,
        modified: Date = Date(timeIntervalSince1970: 1_700_000_000),
        quality: OriginalQuality = .unknown,
        screenshot: ScreenshotState = .unknown,
        trash: TrashState = .normal,
        liveGroup: String? = nil,
        role: ResourceRole? = nil,
        burst: String? = nil
    ) -> FileEntry {
        let components = path.split(separator: "/").map(String.init)
        let file = FileEntry(
            path: PathComponents(unchecked: components),
            size: size,
            modified: modified,
            quality: quality,
            screenshot: screenshot,
            trash: trash,
            relations: MediaRelations(
                livePhotoGroupID: liveGroup,
                role: role,
                burstGroupID: burst
            )
        )
        return file
    }

    static func destination(in directory: URL) throws -> DestinationLocation {
        try DestinationInspector.inspect(
            url: directory,
            destinationID: "dest-" + directory.lastPathComponent
        )
    }
}

extension PathComponents {
    init(_ path: String) {
        self = PathComponents(unchecked: path.split(separator: "/").map(String.init))
    }
}
