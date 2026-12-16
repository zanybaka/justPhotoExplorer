import Foundation

enum Failure: String, Error {
    case locked, trustPending, denied, disconnected, missing, readFailed, unsupported
    case invalid = "protocol"
}

private extension Data {
    func word(_ index: Int = 0) throws -> UInt64 {
        guard count >= (index + 1) * 8 else { throw Failure.invalid }
        return withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: index * 8, as: UInt64.self)) }
    }

    mutating func appendWord(_ value: UInt64) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }
}

/// A single serial AFC stream. The public file API lacks pread and on-device range hashing.
/// Keep packet numbers, reads and handles on the same libimobiledevice service connection.
final class AFC {
    private enum Op: UInt64 {
        case status = 1, data = 2, list = 3, stat = 10, open = 13, opened = 14
        case read = 15, seek = 17, tell = 18, position = 19, close = 20, hash = 31, pread = 39
    }
    private let usb: USB
    private var sequence: UInt64 = 0
    private var canPread = true
    init(_ usb: USB) { self.usb = usb }

    private func request(_ op: Op, _ words: [UInt64] = [], path: String? = nil,
                         expecting: Op = .data, maxBytes: Int = 65536) throws -> Data {
        let id = sequence
        try usb.send(packet(op, words, path: path))
        let (replyID, result) = try receive(op, expecting: expecting, maxBytes: maxBytes)
        guard replyID == id else { throw Failure.invalid }
        return try result.get()
    }

    private func packet(_ op: Op, _ words: [UInt64], path: String?) -> Data {
        let size = UInt64(40 + words.count * 8 + (path.map { $0.utf8.count + 1 } ?? 0))
        var packet = Data("CFA6LPAA".utf8)
        let id = sequence
        sequence &+= 1
        for word in [size, size, id, op.rawValue] { packet.appendWord(word) }
        for word in words { packet.appendWord(word) }
        if let path { packet.append(contentsOf: path.utf8); packet.append(0) }
        return packet
    }

    private func receive(_ op: Op, expecting: Op, maxBytes: Int) throws -> (UInt64, Result<Data, Failure>) {
        let header = try usb.receive(40)
        let total = try header.word(1), first = try header.word(2)
        guard header.prefix(8) == Data("CFA6LPAA".utf8), first >= 40, first <= total,
              total <= UInt64(max(8, maxBytes)) + 40 else {
            throw Failure.invalid
        }
        let id = try header.word(3)
        let response = Op(rawValue: try header.word(4))
        let data = try usb.receive(Int(total) - 40)
        if response == .status {
            guard data.count == 8 else { throw Failure.invalid }
            switch try data.word() {
            case 0 where expecting == .status: return (id, .success(Data()))
            case 4 where op == .stat: return (id, .failure(.missing))
            case 8: return (id, .failure(.missing))
            case 10: return (id, .failure(.denied))
            case 11, 12, 30: throw Failure.disconnected
            case 14 where op == .read || op == .pread: return (id, .success(Data()))
            case 15: return (id, .failure(.unsupported))
            default: return (id, .failure(.readFailed))
            }
        }
        guard response == expecting, data.count <= maxBytes else { throw Failure.invalid }
        return (id, .success(data))
    }

    // Drain every reply in this bounded batch before handling individual file errors.
    private var statWidth = 4
    func entries(_ names: ArraySlice<String>, in path: String) throws -> [LinkEntry] {
        var entries: [LinkEntry] = []
        entries.reserveCapacity(names.count)
        var pending = names
        while !pending.isEmpty {
            let group = pending.prefix(statWidth)
            let first = sequence
            var packets = Data()
            for name in group { packets.append(packet(.stat, [], path: path + "/" + name)) }
            try usb.send(packets)
            var replies: [UInt64: Result<Data, Failure>] = [:]
            for _ in group {
                let (id, result) = try receive(.stat, expecting: .data, maxBytes: 65536)
                guard id >= first, id < sequence, replies[id] == nil else { throw Failure.invalid }
                replies[id] = result
            }
            for (index, name) in group.enumerated() {
                guard let result = replies[first + UInt64(index)] else { throw Failure.invalid }
                do {
                    let st: LinkStatResult
                    if case .failure(.unsupported) = result, group.count > 1 {
                        statWidth = 1
                        st = try stat(path + "/" + name, name: name)
                    } else {
                        st = try parseStat(result.get(), name: name, metadata: false)
                    }
                    entries.append(LinkEntry(name: name, type: st.type, size: st.size,
                                             modified: st.modified, isDirectory: st.isDirectory))
                } catch Failure.missing {
                    continue
                } catch Failure.denied {
                    entries.append(LinkEntry(name: name, type: (name as NSString).pathExtension,
                                             size: nil, modified: nil, isDirectory: false))
                }
            }
            pending = pending.dropFirst(group.count)
        }
        return entries
    }

    private func strings(_ data: Data) throws -> [String] {
        guard data.isEmpty || data.last == 0 else { throw Failure.invalid }
        return try data.split(separator: 0).map {
            guard let s = String(data: $0, encoding: .utf8) else { throw Failure.invalid }
            return s
        }
    }

    func list(_ path: String) throws -> [String] {
        let names = try strings(request(.list, path: path, maxBytes: 32 * 1024 * 1024))
        return try names.filter { name in
            if name == "." || name == ".." { return false }
            try validate(name)
            return true
        }.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
    }

    func stat(_ path: String, name: String, metadata: Bool = false) throws -> LinkStatResult {
        try parseStat(request(.stat, path: path), name: name, metadata: metadata)
    }

    private func parseStat(_ data: Data, name: String, metadata: Bool) throws -> LinkStatResult {
        let fields = try strings(data)
        guard fields.count.isMultiple(of: 2), !fields.isEmpty else { throw Failure.invalid }
        var values: [String: String] = [:]
        for i in stride(from: 0, to: fields.count, by: 2) { values[fields[i]] = fields[i + 1] }
        guard values["st_ifmt"] != "S_IFLNK" else { throw Failure.denied }
        let directory = values["st_ifmt"] == "S_IFDIR"
        let size = values["st_size"].flatMap(Int64.init)
        if let size, size < 0 { throw Failure.invalid }
        // Match the microsecond precision of the original datetime-based catalog.
        let modified = values["st_mtime"].flatMap(Int64.init).map {
            let seconds = Double($0 / 1_000_000_000) + Double($0 % 1_000_000_000) / 1e9
            let whole = seconds.rounded(.towardZero)
            return whole + ((seconds - whole) * 1e6).rounded(.toNearestOrEven) / 1e6
        }
        return LinkStatResult(type: metadata ? "sqlite" : directory ? "" : (name as NSString).pathExtension,
                              size: size, modified: metadata && modified == 0 ? nil : modified,
                              isDirectory: directory)
    }

    func open(_ path: String) throws -> UInt64 {
        try request(.open, [1], path: path, expecting: .opened, maxBytes: 8).word()
    }

    func close(_ id: UInt64) throws {
        _ = try request(.close, [id], expecting: .status)
    }

    func read(_ id: UInt64, path: String, count: Int, at offset: Int64?) throws -> Data {
        if count == 0 { return Data() }
        let limit = UInt64(count)
        guard let offset else { return try request(.read, [id, limit], maxBytes: count) }
        if canPread {
            do {
                return try request(.pread, [id, limit, UInt64(offset)], maxBytes: count)
            } catch Failure.unsupported {
                canPread = false
            }
        }
        // Preserve the sequential file position when the phone does not implement pread.
        let other = try open(path)
        defer { try? close(other) }
        _ = try request(.seek, [other, 0, UInt64(offset)], expecting: .status)
        let position = try request(.tell, [other], expecting: .position, maxBytes: 8).word()
        guard position == UInt64(offset) else { throw Failure.readFailed }
        return try request(.read, [other, limit], maxBytes: count)
    }

    func hash(_ path: String, offset: Int64, length: Int64) throws -> Data {
        let digest = try request(.hash, [UInt64(offset), UInt64(length)], path: path, maxBytes: 20)
        guard digest.count == 20 else { throw Failure.readFailed }
        return digest
    }
}
