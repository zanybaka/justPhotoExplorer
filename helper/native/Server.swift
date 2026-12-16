import Foundation

func validate(_ component: String) throws {
    guard !component.isEmpty, component != ".", component != "..",
          !component.utf8.contains(0), !component.contains("/"), !component.contains("\\") else {
        throw Failure.readFailed
    }
}

private struct Probe: Decodable {
    let components: [String]
    let prepareList: Bool?
}

private struct File {
    let id: UInt64
    let path: String
    let size: Int64
    var offset: Int64 = 0
}

private struct Listing {
    let cursor = UUID().uuidString
    let path: String
    let names: [String]
    let start: Int
}

final class Server {
    private var devices: [String: LinkDevice] = [:]
    private var session: UInt64 = 0
    private var connection: AFC?
    private var files: [UInt64: File] = [:]
    private var nextHandle: UInt64 = 1
    private var listings: [Listing] = []
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    private func reset() {
        session = 0
        files.removeAll()
        listings.removeAll()
        connection = nil
    }

    private func save(_ path: String, _ names: [String], start: Int = 0) -> String {
        if listings.count == 16 { listings.removeFirst() }
        let listing = Listing(path: path, names: names, start: start)
        listings.append(listing)
        return listing.cursor
    }

    private func page(_ request: LinkListRequest, afc: AFC) throws -> LinkDirectoryPage {
        let path = try dcim(request.components)
        let names: [String], start: Int
        if let cursor = request.cursor {
            guard let i = listings.firstIndex(where: { $0.cursor == cursor && $0.path == path }) else {
                throw Failure.readFailed
            }
            let listing = listings.remove(at: i)
            names = listing.names
            start = listing.start
        } else {
            names = try afc.list(path)
            start = 0
        }
        let onlyNames = request.namesOnly == true
        let end = min(start + (request.background == true && !onlyNames ? 32 : 500), names.count)
        var page = LinkDirectoryPage(entries: [], done: end == names.count)
        if !page.done { page.cursor = save(path, names, start: end) }
        if onlyNames {
            page.names = Array(names[start..<end])
        } else {
            page.entries = try afc.entries(names[start..<end], in: path)
        }
        return page
    }

    private func dcim(_ components: [String]) throws -> String {
        try components.forEach(validate)
        return (["/DCIM"] + components).joined(separator: "/")
    }

    func handle(_ input: LinkFrame) -> LinkFrame {
        do { return try process(input) }
        catch {
            let code = error as? Failure ?? .invalid
            if code == .invalid || (code == .disconnected && input.header.sessionID == session) { reset() }
            return LinkFrame(header: LinkHeader(requestID: input.header.requestID,
                sessionID: input.header.sessionID, kind: .error, byteCount: 0,
                errorCode: code.rawValue, message: code.rawValue))
        }
    }

    private func process(_ input: LinkFrame) throws -> LinkFrame {
        let h = input.header
        guard let op = LinkKind(rawValue: h.kind) else { throw Failure.unsupported }
        func decode<T: Decodable>(_ type: T.Type) throws -> T {
            try decoder.decode(type, from: input.payload)
        }
        func response(_ payload: Data, message: String? = nil) -> LinkFrame {
            LinkFrame(header: LinkHeader(requestID: h.requestID, sessionID: h.sessionID,
                      kind: op, byteCount: payload.count, message: message), payload: payload)
        }
        func json<T: Encodable>(_ value: T) throws -> LinkFrame { response(try encoder.encode(value)) }

        switch op {
        case .hello:
            return try json(LinkHello(version: LinkConstants.version, capabilities: ["readAt", "hashRange"]))
        case .devices:
            let list = try USB.devices().map { serial in
                devices[serial] ?? LinkDevice(temporaryID: UUID().uuidString, label: "iPhone", serial: serial)
            }
            devices = [:]
            for item in list { if let serial = item.serial { devices[serial] = item } }
            return try json(list)
        case .connect:
            let id = try decode(LinkDeviceRequest.self).temporaryID
            guard var item = devices.values.first(where: { $0.temporaryID == id }),
                  let serial = item.serial else { throw Failure.missing }
            reset()
            let usb = try USB(serial: serial)
            connection = AFC(usb)
            item.label = usb.name
            item.model = usb.model
            devices[serial] = item
            session = UInt64.random(in: 1..<(1 << 53))
            return try json(LinkConnectedDevice(stableID: serial, displayName: item.label,
                                               model: item.model, serial: serial, sessionID: session))
        default: break
        }
        guard h.sessionID == session, let afc = connection else { throw Failure.disconnected }
        switch op {
        case .disconnect:
            reset()
            return try json(["closed": true])
        case .probe:
            let request = try decode(Probe.self)
            let path = try dcim(request.components)
            let names = try afc.list(path)
            var result = LinkProbeResult(hasEntries: names.contains { !$0.hasPrefix(".") })
            if result.hasEntries && request.prepareList == true { result.cursor = save(path, names) }
            return try json(result)
        case .list:
            return try json(page(decode(LinkListRequest.self), afc: afc))
        case .stat, .open, .statMetadata, .openMetadata:
            let metadata = op == .statMetadata || op == .openMetadata
            let path: String
            if metadata {
                switch try decode(LinkMetadataRequest.self).kind {
                case "main": path = "/PhotoData/Photos.sqlite"
                case "wal": path = "/PhotoData/Photos.sqlite-wal"
                default: throw Failure.unsupported
                }
            } else {
                path = try dcim(decode(LinkStatRequest.self).components)
            }
            let stat = try afc.stat(path, name: (path as NSString).lastPathComponent, metadata: metadata)
            if op == .stat || op == .statMetadata { return try json(stat) }
            guard !stat.isDirectory, let size = stat.size else { throw Failure.readFailed }
            let id = try afc.open(path)
            let handle = nextHandle
            nextHandle &+= 1
            files[handle] = File(id: id, path: path, size: size)
            return try json(LinkOpenResult(handle: handle, size: size))
        case .read, .readAt:
            let req = try decode(LinkReadRequest.self)
            guard var file = files[req.handle], (0...1048576).contains(req.limit) else {
                throw Failure.readFailed
            }
            let offset = op == .readAt ? try decode(LinkReadAtRequest.self).offset : file.offset
            guard offset >= 0, offset <= file.size, offset <= Int64.max - Int64(req.limit) else {
                throw Failure.readFailed
            }
            let count = min(req.limit, Int(file.size - offset))
            let data = try afc.read(file.id, path: file.path, count: count, at: op == .readAt ? offset : nil)
            let end = offset + Int64(data.count)
            if op == .read { file.offset = end; files[req.handle] = file }
            let meta = LinkReadMeta(offset: offset, length: data.count, eof: end >= file.size)
            return response(data, message: String(decoding: try encoder.encode(meta), as: UTF8.self))
        case .hashRange:
            let req = try decode(LinkHashRangeRequest.self)
            guard req.offset >= 0, req.length >= 0, req.length <= Int64.max - req.offset else {
                throw Failure.readFailed
            }
            guard !req.components.contains(where: { $0.hasPrefix("PhotoData") }) else { throw Failure.unsupported }
            return try response(afc.hash(dcim(req.components), offset: req.offset, length: req.length))
        case .close:
            let handle = try decode(LinkCloseRequest.self).handle
            if let file = files.removeValue(forKey: handle) { try afc.close(file.id) }
            return try json(["closed": true])
        default: throw Failure.unsupported
        }
    }
}
