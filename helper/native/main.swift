import Foundation

let server = Server()
do {
    while try autoreleasepool(invoking: { () throws -> Bool in
        guard let request = try LinkCodec.readFrame(from: .standardInput) else { return false }
        let frame = server.handle(request)
        let output = FileHandle.standardOutput
        if frame.payload.count > 16384 {
            try output.write(contentsOf: LinkCodec.encodeHeader(frame))
            try output.write(contentsOf: frame.payload)
        } else {
            try output.write(contentsOf: LinkCodec.encode(frame))
        }
        return true
    }) {}
} catch {
    // Never log a device identifier, media path or payload on protocol failure.
    exit(1)
}
