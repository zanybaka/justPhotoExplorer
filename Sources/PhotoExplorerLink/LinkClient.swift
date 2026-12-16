import Foundation
import PhotoExplorerCore

public struct HelperLaunch: Sendable {
    public var executableURL: URL
    public var arguments: [String]
    public var environment: [String: String]

    public init(executableURL: URL, arguments: [String], environment: [String: String] = [:]) {
        self.executableURL = executableURL
        self.arguments = arguments
        self.environment = environment
    }

    /// Пакет приложения: собственный Python и скрипт внутри Resources/helper.
    public static func bundled(bundle: Bundle = .main) throws -> HelperLaunch {
        guard let resources = bundle.resourceURL else {
            throw LinkProtocolError.processExited
        }
        let helper = resources.appendingPathComponent("helper", isDirectory: true)
        let python = helper.appendingPathComponent("python/bin/python3")
        let script = helper.appendingPathComponent("iphone_link.py")
        guard FileManager.default.isExecutableFile(atPath: python.path),
              FileManager.default.fileExists(atPath: script.path) else {
            throw LinkProtocolError.processExited
        }
        return HelperLaunch(
            executableURL: python,
            arguments: [script.path],
            environment: ["PYTHONDONTWRITEBYTECODE": "1"]
        )
    }

    /// Режим разработки: скрипт и системный Python из репозитория.
    public static func development(root: URL) throws -> HelperLaunch {
        let script = root.appendingPathComponent("helper/iphone_link.py")
        guard FileManager.default.fileExists(atPath: script.path) else {
            throw LinkProtocolError.processExited
        }
        let candidates = [
            root.appendingPathComponent("helper/vendor/python/bin/python3"),
            URL(fileURLWithPath: "/opt/homebrew/bin/python3"),
            URL(fileURLWithPath: "/usr/local/bin/python3"),
            URL(fileURLWithPath: "/usr/bin/python3")
        ]
        guard let python = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else {
            throw LinkProtocolError.processExited
        }
        return HelperLaunch(
            executableURL: python,
            arguments: [script.path],
            environment: ["PYTHONDONTWRITEBYTECODE": "1"]
        )
    }
}

public protocol DeviceDiscovery: Sendable {
    func discoverDevices() async throws -> [LinkDevice]
    func connect(_ device: LinkDevice) async throws -> LinkConnectedDevice
    func disconnect() async throws
}

public actor LinkClient: DeviceDiscovery {
    private let launch: HelperLaunch
    private let timeout: TimeInterval
    private var process: Process?
    private var input: FileHandle?
    private var output: FileHandle?
    private var errorPipe: Pipe?
    private var readerTask: Task<Void, Never>?
    private var pending: [UInt64: PendingRequest] = [:]
    private var nextRequestID: UInt64 = 1
    private var currentSessionID: UInt64 = 0
    private var hello: LinkHello?
    private var closed = false

    public init(launch: HelperLaunch, timeout: TimeInterval = 30) {
        self.launch = launch
        self.timeout = timeout
    }

    private final class PendingRequest: @unchecked Sendable {
        let continuation: CheckedContinuation<LinkFrame, Error>
        var timeoutTask: Task<Void, Never>?
        init(continuation: CheckedContinuation<LinkFrame, Error>) {
            self.continuation = continuation
        }
    }

    public func start() async throws -> LinkHello {
        if let hello, process?.isRunning == true {
            return hello
        }
        let process = Process()
        process.executableURL = launch.executableURL
        process.arguments = launch.arguments
        if !launch.environment.isEmpty {
            process.environment = ProcessInfo.processInfo.environment.merging(launch.environment) { _, new in new }
        }
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.terminationHandler = { [weak self] _ in
            Task { await self?.processDidExit() }
        }
        do {
            try process.run()
        } catch {
            throw LinkProtocolError.processExited
        }
        self.process = process
        self.input = stdinPipe.fileHandleForWriting
        self.output = stdoutPipe.fileHandleForReading
        self.errorPipe = stderrPipe
        drainStandardError(stderrPipe.fileHandleForReading)
        readerTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            await self.readLoopOffActor(output: stdoutPipe.fileHandleForReading)
        }
        let response = try await request(.hello, sessionID: 0, body: OptionsPayload(version: LinkConstants.version))
        let hello = try JSONDecoder().decode(LinkHello.self, from: response.payload)
        guard hello.version == LinkConstants.version else {
            throw LinkProtocolError.unsupportedVersion(hello.version)
        }
        self.hello = hello
        return hello
    }

    public func discoverDevices() async throws -> [LinkDevice] {
        _ = try await start()
        let response = try await request(.devices, sessionID: 0)
        return try JSONDecoder().decode([LinkDevice].self, from: response.payload)
    }

    public func connect(_ device: LinkDevice) async throws -> LinkConnectedDevice {
        _ = try await start()
        let response = try await request(
            .connect,
            sessionID: 0,
            body: LinkDeviceRequest(temporaryID: device.temporaryID)
        )
        let connected = try JSONDecoder().decode(LinkConnectedDevice.self, from: response.payload)
        currentSessionID = connected.sessionID
        return connected
    }

    public func disconnect() async throws {
        guard currentSessionID != 0 else { return }
        let session = currentSessionID
        currentSessionID = 0
        _ = try? await request(.disconnect, sessionID: session)
    }

    public func list(path: PathComponents, cursor: String? = nil) async throws -> LinkDirectoryPage {
        try await listPage(path, cursor: cursor, background: false, session: currentSessionID)
    }

    fileprivate func listPage(_ path: PathComponents, cursor: String?, background: Bool,
                              namesOnly: Bool = false, session: UInt64) async throws -> LinkDirectoryPage {
        guard session == currentSessionID else { throw DeviceSourceError.disconnected }
        let response = try await sessionRequest(
            .list,
            body: LinkListRequest(background: background ? true : nil, namesOnly: namesOnly ? true : nil,
                                  components: path.components, cursor: cursor)
        )
        guard session == currentSessionID, response.header.sessionID == session else {
            throw DeviceSourceError.disconnected
        }
        return try JSONDecoder().decode(LinkDirectoryPage.self, from: response.payload)
    }

    fileprivate func prepareList(_ path: PathComponents, session: UInt64) async throws -> LinkProbeResult {
        struct Request: Encodable {
            let components: [String]
            let prepareList = true
        }
        guard session == currentSessionID else { throw DeviceSourceError.disconnected }
        let response = try await sessionRequest(.probe, body: Request(components: path.components))
        guard session == currentSessionID, response.header.sessionID == session else {
            throw DeviceSourceError.disconnected
        }
        try Task.checkCancellation()
        return try JSONDecoder().decode(LinkProbeResult.self, from: response.payload)
    }

    public func probe(path: PathComponents) async throws -> Bool {
        let response = try await sessionRequest(.probe, body: LinkNameComponents(path))
        return try JSONDecoder().decode(LinkProbeResult.self, from: response.payload).hasEntries
    }

    public func stat(path: PathComponents) async throws -> RemoteFile {
        try await stat(path: path, session: currentSessionID)
    }

    fileprivate func stat(path: PathComponents, session: UInt64) async throws -> RemoteFile {
        guard session == currentSessionID else { throw DeviceSourceError.disconnected }
        let response = try await sessionRequest(
            .stat,
            body: LinkStatRequest(components: path.components)
        )
        guard session == currentSessionID, response.header.sessionID == session else {
            throw DeviceSourceError.disconnected
        }
        let result = try JSONDecoder().decode(LinkStatResult.self, from: response.payload)
        return RemoteFile(
            path: path,
            type: result.type,
            size: result.size,
            modified: result.modified.map(Date.init(timeIntervalSince1970:)),
            isDirectory: result.isDirectory
        )
    }

    public func open(path: PathComponents) async throws -> LinkOpenResult {
        let response = try await sessionRequest(
            .open,
            body: LinkOpenRequest(components: path.components)
        )
        return try JSONDecoder().decode(LinkOpenResult.self, from: response.payload)
    }

    public func close(handle: UInt64) async throws {
        _ = try? await sessionRequest(.close, body: LinkCloseRequest(handle: handle))
    }

    public func read(handle: UInt64, limit: Int) async throws -> (data: Data, offset: Int64) {
        let response = try await sessionRequest(.read, body: LinkReadRequest(handle: handle, limit: limit))
        let meta = try Self.decodeReadMeta(response, limit: limit)
        return (response.payload, meta.offset)
    }

    public func readAt(handle: UInt64, offset: Int64, limit: Int) async throws -> Data {
        let response = try await sessionRequest(
            .readAt,
            body: LinkReadAtRequest(handle: handle, offset: offset, limit: limit)
        )
        let meta = try Self.decodeReadMeta(response, limit: limit)
        guard meta.offset == offset else { throw LinkProtocolError.invalidHeader("Смещение блока не совпало") }
        return response.payload
    }

    public func hashRange(path: PathComponents, offset: Int64, length: Int64) async throws -> Data {
        let response = try await sessionRequest(
            .hashRange,
            body: LinkHashRangeRequest(components: path.components, offset: offset, length: length)
        )
        guard response.payload.count == 20 else {
            throw DeviceSourceError.protocolFailure("hashRange вернул \(response.payload.count) байт")
        }
        return response.payload
    }

    public func statMetadata(_ kind: MetadataKind) async throws -> RemoteFile? {
        try await statMetadata(kind, session: currentSessionID)
    }

    fileprivate func statMetadata(_ kind: MetadataKind, session: UInt64) async throws -> RemoteFile? {
        guard session == currentSessionID else { throw DeviceSourceError.disconnected }
        do {
            let response = try await sessionRequest(
                .statMetadata,
                body: LinkMetadataRequest(kind: kind.rawValue)
            )
            guard session == currentSessionID, response.header.sessionID == session else {
                throw DeviceSourceError.disconnected
            }
            let result = try JSONDecoder().decode(LinkStatResult.self, from: response.payload)
            return RemoteFile(
                path: PathComponents(unchecked: [kind.rawValue]),
                type: result.type,
                size: result.size,
                modified: result.modified.map(Date.init(timeIntervalSince1970:)),
                isDirectory: false
            )
        } catch LinkProtocolError.remote(code: "missing", message: _) {
            guard session == currentSessionID else { throw DeviceSourceError.disconnected }
            return nil
        }
    }

    public func openMetadata(_ kind: MetadataKind) async throws -> LinkOpenResult {
        let response = try await sessionRequest(
            .openMetadata,
            body: LinkMetadataRequest(kind: kind.rawValue)
        )
        return try JSONDecoder().decode(LinkOpenResult.self, from: response.payload)
    }

    public func stop() {
        closed = true
        resetConnection()
    }

    private func resetConnection() {
        readerTask?.cancel()
        readerTask = nil
        process?.terminationHandler = nil
        process?.terminate()
        process = nil
        input = nil
        output = nil
        hello = nil
        currentSessionID = 0
        finishAllPending(with: LinkProtocolError.processExited)
    }

    // MARK: - Requests

    private struct OptionsPayload: Codable {
        var version: Int
    }

    private func sessionRequest(_ kind: LinkKind, body: Encodable) async throws -> LinkFrame {
        guard currentSessionID != 0 else { throw DeviceSourceError.disconnected }
        return try await request(kind, sessionID: currentSessionID, body: body)
    }

    private func request(
        _ kind: LinkKind,
        sessionID: UInt64,
        body: Encodable? = nil,
        payload: Data = Data()
    ) async throws -> LinkFrame {
        if closed { throw LinkProtocolError.processExited }
        if process == nil {
            _ = try await start()
        }
        let requestID = nextRequestID
        nextRequestID += 1
        let frame = try LinkCodec.request(
            kind,
            requestID: requestID,
            sessionID: sessionID,
            body: body,
            payload: payload
        )
        let data = try LinkCodec.encode(frame)
        return try await withCheckedThrowingContinuation { continuation in
            let pendingRequest = PendingRequest(continuation: continuation)
            self.pending[requestID] = pendingRequest
            pendingRequest.timeoutTask = Task { [weak self, timeout] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                await self?.timeout(requestID: requestID)
            }
            do {
                try self.write(data)
            } catch {
                self.pending.removeValue(forKey: requestID)
                pendingRequest.timeoutTask?.cancel()
                continuation.resume(throwing: error)
            }
        }
    }

    private func write(_ data: Data) throws {
        guard let input else { throw LinkProtocolError.processExited }
        do {
            try input.write(contentsOf: data)
        } catch {
            throw LinkProtocolError.processExited
        }
    }

    private func timeout(requestID: UInt64) {
        guard let pendingRequest = pending.removeValue(forKey: requestID) else { return }
        pendingRequest.timeoutTask?.cancel()
        pendingRequest.continuation.resume(throwing: LinkProtocolError.timeout)
        resetConnection()
    }

    nonisolated private func readLoopOffActor(output: FileHandle) async {
        while !Task.isCancelled {
            do {
                guard let frame = try LinkCodec.readFrame(from: output) else {
                    await processDidExit()
                    return
                }
                await handle(frame)
            } catch {
                await failAll(error)
                return
            }
        }
    }

    private func handle(_ frame: LinkFrame) {
        let requestID = frame.header.requestID
        guard let pendingRequest = pending.removeValue(forKey: requestID) else { return }
        pendingRequest.timeoutTask?.cancel()
        if frame.header.kind == LinkKind.error.rawValue {
            let code = frame.header.errorCode ?? "unknown"
            let message = frame.header.message ?? ""
            pendingRequest.continuation.resume(throwing: LinkProtocolError.remote(code: code, message: message))
        } else {
            pendingRequest.continuation.resume(returning: frame)
        }
    }

    private func processDidExit() {
        guard !closed else { return }
        resetConnection()
    }

    private func failAll(_ error: Error) {
        finishAllPending(with: error)
    }

    private func finishAllPending(with error: Error) {
        let requests = pending
        pending.removeAll()
        for (_, request) in requests {
            request.timeoutTask?.cancel()
            request.continuation.resume(throwing: error)
        }
    }

    static func decodeReadMeta(_ response: LinkFrame, limit: Int) throws -> LinkReadMeta {
        guard let message = response.header.message,
              let meta = try? JSONDecoder().decode(LinkReadMeta.self, from: Data(message.utf8)),
              meta.offset >= 0, meta.length == response.payload.count, meta.length <= limit,
              meta.length > 0 || meta.eof || limit == 0 else {
            throw LinkProtocolError.invalidHeader("Неверные параметры блока")
        }
        return meta
    }

    private func drainStandardError(_ handle: FileHandle) {
        Task.detached(priority: .utility) {
            while true {
                guard let data = try? handle.read(upToCount: 4096), !data.isEmpty else { return }
                // Диагностика процесса не содержит путей и имён; в журнал её не пишем.
                _ = data
            }
        }
    }
}

/// Адаптер протокола программы связи к общему источнику устройства.
public final class LinkDeviceSource: DeviceSource, @unchecked Sendable {
    private let client: LinkClient
    private let sessionID: UInt64

    public init(client: LinkClient, sessionID: UInt64) {
        self.client = client
        self.sessionID = sessionID
    }

    public func list(_ path: PathComponents) async throws -> [RemoteFile] {
        try await list(path, startingAt: nil)
    }

    public func prepareList(_ path: PathComponents) async throws -> LinkProbeResult {
        do { return try await client.prepareList(path, session: sessionID) }
        catch let error as LinkProtocolError { throw error.deviceError }
    }

    public func list(_ path: PathComponents, startingAt start: String?,
                     beforePage: (@Sendable () async throws -> Void)? = nil) async throws -> [RemoteFile] {
        try await reconcile(path, cached: [], startingAt: start, beforePage: beforePage)
    }

    /// Сверка при подключении. Для проверки изменений под тем же именем используем полный list.
    public func reconcile(_ path: PathComponents, cached: [RemoteFile], startingAt cursor: String?,
                          beforePage: (@Sendable () async throws -> Void)? = nil) async throws -> [RemoteFile] {
        try Task.checkCancellation()
        var known = [String: RemoteFile]()
        for file in cached where file.path.parent == path && (file.isDirectory || (file.size ?? -1) >= 0) {
            known[file.path.name] = file
        }
        var results: [RemoteFile] = []
        results.reserveCapacity(known.count)
        var seen = Set<String>()
        var next = cursor
        var pages = 0
        do {
            repeat {
                try await beforePage?()
                try Task.checkCancellation()
                let page = try await client.listPage(path, cursor: next, background: beforePage != nil,
                                                     namesOnly: !known.isEmpty, session: sessionID)
                try Task.checkCancellation()
                guard page.done || (page.cursor != nil && page.cursor != next) else {
                    throw DeviceSourceError.protocolFailure("нет продолжения списка")
                }
                if let names = page.names {
                    guard !known.isEmpty, page.entries.isEmpty else {
                        throw DeviceSourceError.protocolFailure("неверный ответ при сверке имён")
                    }
                    for name in names {
                        let child = try path.appending(name)
                        guard seen.insert(name).inserted else {
                            throw DeviceSourceError.protocolFailure("имя в списке повторяется")
                        }
                        if let old = known[name], old.path.name.utf8.elementsEqual(name.utf8) {
                            results.append(old)
                        } else {
                            try await beforePage?()
                            try Task.checkCancellation()
                            do {
                                results.append(try await client.stat(path: child, session: sessionID))
                            } catch LinkProtocolError.remote(code: "missing", message: _) {
                                throw DeviceSourceError.readFailed("состав папки изменился во время проверки")
                            }
                        }
                    }
                } else {
                    // Полный список при первом запуске или ответ помощника без namesOnly.
                    for entry in page.entries {
                        guard seen.insert(entry.name).inserted else {
                            throw DeviceSourceError.protocolFailure("имя в списке повторяется")
                        }
                        results.append(RemoteFile(
                            path: try path.appending(entry.name), type: entry.type, size: entry.size,
                            modified: entry.modified.map(Date.init(timeIntervalSince1970:)),
                            isDirectory: entry.isDirectory
                        ))
                    }
                }
                next = page.done ? nil : page.cursor
                pages += 1
                if pages > 10_000 { throw DeviceSourceError.protocolFailure("слишком длинный список") }
            } while next != nil
        } catch let error as LinkProtocolError {
            throw error.deviceError
        }
        try Task.checkCancellation()
        return results
    }

    public func hasEntries(_ path: PathComponents) async throws -> Bool {
        do {
            return try await client.probe(path: path)
        } catch let error as LinkProtocolError {
            throw error.deviceError
        }
    }

    public func stat(_ path: PathComponents) async throws -> RemoteFile {
        do {
            return try await client.stat(path: path, session: sessionID)
        } catch let error as LinkProtocolError {
            throw error.deviceError
        }
    }

    public func open(_ path: PathComponents) async throws -> RemoteFileHandle {
        do {
            let opened = try await client.open(path: path)
            return LinkRemoteHandle(client: client, handle: opened.handle, path: path, size: opened.size)
        } catch let error as LinkProtocolError {
            throw error.deviceError
        }
    }

    public func hashRange(_ path: PathComponents, offset: Int64, length: Int64) async throws -> Data {
        do {
            return try await client.hashRange(path: path, offset: offset, length: length)
        } catch let error as LinkProtocolError {
            throw error.deviceError
        }
    }

    public func statMetadata(_ kind: MetadataKind) async throws -> RemoteFile? {
        do {
            return try await client.statMetadata(kind, session: sessionID)
        } catch let error as LinkProtocolError {
            throw error.deviceError
        }
    }

    public func openMetadata(_ kind: MetadataKind) async throws -> RemoteFileHandle {
        do {
            let opened = try await client.openMetadata(kind)
            return LinkRemoteHandle(
                client: client,
                handle: opened.handle,
                path: PathComponents(unchecked: [kind.rawValue]),
                size: opened.size
            )
        } catch let error as LinkProtocolError {
            throw error.deviceError
        }
    }
}

final class LinkRemoteHandle: RemoteFileHandle, @unchecked Sendable {
    let path: PathComponents
    let size: Int64
    private let client: LinkClient
    private let handle: UInt64

    init(client: LinkClient, handle: UInt64, path: PathComponents, size: Int64) {
        self.client = client
        self.handle = handle
        self.path = path
        self.size = size
    }

    func read(limit: Int) async throws -> (data: Data, offset: Int64) {
        do {
            return try await client.read(handle: handle, limit: limit)
        } catch let error as LinkProtocolError {
            throw error.deviceError
        }
    }

    func readAt(offset: Int64, limit: Int) async throws -> Data {
        do {
            return try await client.readAt(handle: handle, offset: offset, limit: limit)
        } catch let error as LinkProtocolError {
            throw error.deviceError
        }
    }

    func close() async {
        try? await client.close(handle: handle)
    }
}
