import XCTest
import PhotoExplorerCore
@testable import PhotoExplorerLink

final class ProtocolTests: XCTestCase {
    func testReadMustDescribeTheReturnedBlock() throws {
        func decode(_ message: String?, _ limit: Int = 2) throws -> LinkReadMeta {
            let frame = LinkFrame(header: LinkHeader(requestID: 1, sessionID: 2, kind: .readAt,
                byteCount: 2, message: message), payload: Data([1, 2]))
            return try LinkClient.decodeReadMeta(frame, limit: limit)
        }
        let valid = #"{"length":2,"offset":4294967297,"eof":true}"#
        XCTAssertEqual(try decode(valid).offset, 4294967297)
        XCTAssertThrowsError(try decode(nil))
        XCTAssertThrowsError(try decode(valid, 1))
        XCTAssertThrowsError(try decode(#"{"length":1,"offset":1,"eof":false}"#))
    }

    func testFrameRoundTrip() throws {
        let frame = LinkFrame(
            header: LinkHeader(requestID: 7, sessionID: 42, kind: .read, byteCount: 5),
            payload: Data("hello".utf8)
        )
        let encoded = try LinkCodec.encode(frame)
        let pipe = Pipe()
        pipe.fileHandleForWriting.write(encoded)
        try pipe.fileHandleForWriting.close()
        let decoded = try LinkCodec.readFrame(from: pipe.fileHandleForReading)
        XCTAssertEqual(decoded?.header, frame.header)
        XCTAssertEqual(decoded?.payload, frame.payload)
        XCTAssertNil(try LinkCodec.readFrame(from: pipe.fileHandleForReading))
    }

    func testRejectsOversizedHeader() {
        let data = Data(repeating: 0x41, count: LinkConstants.maxHeaderBytes + 1)
        XCTAssertThrowsError(try LinkCodec.decodeHeader(data))
    }

    func testRejectsPayloadMismatch() {
        let header = LinkHeader(requestID: 1, sessionID: 0, kind: .hello, byteCount: 10)
        let frame = LinkFrame(header: header, payload: Data("short".utf8))
        XCTAssertThrowsError(try LinkCodec.encode(frame))
    }

    func testRejectsUnknownVersion() {
        let header = LinkHeader(version: 99, requestID: 1, sessionID: 0, kind: .hello, byteCount: 0)
        let data = try? JSONEncoder().encode(header)
        XCTAssertNotNil(data)
        XCTAssertThrowsError(try LinkCodec.decodeHeader(data!))
    }

    func testTruncatedStream() throws {
        let frame = LinkFrame(
            header: LinkHeader(requestID: 2, sessionID: 0, kind: .hello, byteCount: 4),
            payload: Data("abcd".utf8)
        )
        let encoded = try LinkCodec.encode(frame)
        let pipe = Pipe()
        pipe.fileHandleForWriting.write(encoded.prefix(encoded.count - 2))
        try? pipe.fileHandleForWriting.close()
        XCTAssertThrowsError(try LinkCodec.readFrame(from: pipe.fileHandleForReading))
    }

    func testRequestBuildsBodyAndPayload() throws {
        let frame = try LinkCodec.request(
            .open,
            requestID: 9,
            sessionID: 3,
            body: LinkOpenRequest(components: ["100APPLE", "IMG_1.JPG"])
        )
        XCTAssertEqual(frame.header.kind, "open")
        XCTAssertEqual(frame.header.requestID, 9)
        XCTAssertEqual(frame.header.sessionID, 3)
        let request = try JSONDecoder().decode(LinkOpenRequest.self, from: frame.payload)
        XCTAssertEqual(request.components, ["100APPLE", "IMG_1.JPG"])
    }

    func testPathModelsAreExact() throws {
        let path = try PathComponents(["100APPLE", "Подпапка"])
        let encoded = try JSONEncoder().encode(LinkNameComponents(path))
        let decoded = try JSONDecoder().decode(LinkNameComponents.self, from: encoded)
        XCTAssertEqual(decoded.components, ["100APPLE", "Подпапка"])
    }
}
