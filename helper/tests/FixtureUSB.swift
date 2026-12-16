import Foundation

// Only linked by test_native.py. The peer sends AFC packets over a socket pair.
final class USB {
    static func devices() throws -> [String] { ["synthetic"] }
    let name = "Test"
    let model: String? = nil
    init(serial: String) throws {}
    private let peer = FileHandle(fileDescriptor: 2, closeOnDealloc: false)
    func send(_ packet: Data) throws { try peer.write(contentsOf: packet) }
    func receive(_ count: Int) throws -> Data {
        guard let data = try LinkCodec.readExactly(handle: peer, count: count) else {
            throw Failure.disconnected
        }
        return data
    }
}
