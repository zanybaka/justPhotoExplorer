import Foundation
import CryptoKit

public actor DeletionCoordinator {
    public init() {}

    public func execute(
        job: JobRecord,
        selection: DeletionSelection,
        consent: DeletionConsent,
        source: DeviceSource,
        destination: DestinationLocation,
        store: TransferStore,
        gateway: DeletionGateway,
        device: DeviceIdentity,
        progress: @escaping @Sendable (Int, Int) -> Void
    ) async -> DeletionReport {
        guard consent.jobID == job.id,
              consent.consume(),
              consent.selected == Set(selection.candidates.map { $0.item.sourcePath.storageKey }) else {
            return DeletionReport(
                jobID: job.id,
                rows: [],
                notes: ["Согласие не совпадает с показанным набором. Ничего не удалено."]
            )
        }
        guard selection.candidates.count == consent.selected.count else {
            return DeletionReport(
                jobID: job.id,
                rows: [],
                notes: ["Набор изменился. Ничего не удалено."]
            )
        }
        let session: DeletionSession
        do {
            session = try await gateway.openSession(for: device)
        } catch {
            return DeletionReport(
                jobID: job.id,
                rows: [],
                notes: ["Не удалось открыть сеанс удаления: \(error)"]
            )
        }
        defer { Task { await session.close() } }

        let candidatesByKey = Dictionary(uniqueKeysWithValues: selection.candidates.map {
            ($0.item.sourcePath.storageKey, $0)
        })
        var rows: [DeletionReportRow] = []
        var verified = 0
        var failed = 0
        var unknown = 0
        var stopSending = false

        for candidate in selection.candidates {
            let item = candidate.item
            progress(rows.count, selection.candidates.count)
            guard consent.selected.contains(item.sourcePath.storageKey),
                  candidatesByKey[item.sourcePath.storageKey] != nil else { continue }
            guard !stopSending else {
                rows.append(DeletionReportRow(
                    path: item.sourcePath,
                    state: .unknown,
                    detail: "Не отправлено: предыдущий запрос не подтверждён."
                ))
                unknown += 1
                continue
            }
            do {
                let actual = try await source.stat(item.sourcePath)
                guard actual.version == item.sourceVersion else {
                    rows.append(DeletionReportRow(path: item.sourcePath, state: .failed, detail: "Источник изменился."))
                    failed += 1
                    continue
                }
                let sourceHash = try await hashSource(item.sourcePath, source: source)
                guard sourceHash == item.expectedSHA256 else {
                    rows.append(DeletionReportRow(path: item.sourcePath, state: .failed, detail: "Оригинал не совпал с проверенной копией."))
                    failed += 1
                    continue
                }
                let target = destination.url.appendingPathComponent(item.targetRelativePath.string)
                guard FileManager.default.fileExists(atPath: target.path) else {
                    rows.append(DeletionReportRow(path: item.sourcePath, state: .failed, detail: "Копия на диске исчезла."))
                    failed += 1
                    continue
                }
                let copyHash = try JpegExportHashing.hashFile(target)
                guard copyHash == item.expectedSHA256 else {
                    rows.append(DeletionReportRow(path: item.sourcePath, state: .failed, detail: "Копия на диске изменилась."))
                    failed += 1
                    continue
                }
                let attempt = try store.beginDeletionAttempt(jobID: job.id, itemPath: item.sourcePath)
                let result: DeletionResult
                do {
                    result = try await session.requestDelete(
                        path: item.sourcePath,
                        expectedVersion: item.sourceVersion
                    )
                } catch {
                    try? store.finishDeletionAttempt(attempt.attemptID, state: .unknown, result: String(describing: error))
                    rows.append(DeletionReportRow(path: item.sourcePath, state: .unknown, detail: "Ответ не получен: \(error)"))
                    unknown += 1
                    stopSending = true
                    continue
                }
                switch result {
                case .deleted:
                    let verification = try await session.verify(path: item.sourcePath)
                    if !verification.exists {
                        try? store.finishDeletionAttempt(attempt.attemptID, state: .succeeded, result: "Подтверждено отсутствие объекта.")
                        rows.append(DeletionReportRow(path: item.sourcePath, state: .succeeded))
                        verified += 1
                    } else {
                        try? store.finishDeletionAttempt(attempt.attemptID, state: .failed, result: "Объект всё ещё виден.")
                        rows.append(DeletionReportRow(path: item.sourcePath, state: .failed, detail: "Объект всё ещё виден."))
                        failed += 1
                    }
                case .refused:
                    try? store.finishDeletionAttempt(attempt.attemptID, state: .refused, result: "Устройство отказало.")
                    rows.append(DeletionReportRow(path: item.sourcePath, state: .refused, detail: "Устройство отказало в удалении."))
                    failed += 1
                case .failed:
                    try? store.finishDeletionAttempt(attempt.attemptID, state: .failed, result: "Ошибка удаления.")
                    rows.append(DeletionReportRow(path: item.sourcePath, state: .failed))
                    failed += 1
                case .unknown:
                    try? store.finishDeletionAttempt(attempt.attemptID, state: .unknown, result: "Ответ неоднозначен.")
                    rows.append(DeletionReportRow(path: item.sourcePath, state: .unknown))
                    unknown += 1
                    stopSending = true
                case .skipped:
                    try? store.finishDeletionAttempt(attempt.attemptID, state: .unknown, result: "Пропущено.")
                    rows.append(DeletionReportRow(path: item.sourcePath, state: .unknown))
                    unknown += 1
                }
            } catch {
                rows.append(DeletionReportRow(path: item.sourcePath, state: .unknown, detail: String(describing: error)))
                unknown += 1
                stopSending = true
            }
        }
        progress(rows.count, selection.candidates.count)
        return DeletionReport(
            jobID: job.id,
            rows: rows,
            verifiedCount: verified,
            failedCount: failed,
            unknownCount: unknown,
            notes: stopSending ? ["Оставшиеся файлы не отправлены: результат предыдущего запроса не подтверждён."] : []
        )
    }

    private func hashSource(_ path: PathComponents, source: DeviceSource) async throws -> String {
        let handle = try await source.open(path)
        defer { Task { await handle.close() } }
        var hasher = SHA256()
        while true {
            let block = try await handle.read(limit: 1 << 20)
            if block.data.isEmpty { break }
            hasher.update(data: block.data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// Имитатор ImageCaptureCore для тестов. Ничего не удаляет без разрешения.
public actor FakeDeletionGateway: DeletionGateway {
    public struct Entry: Sendable {
        public var path: PathComponents
        public var version: SourceVersion
        public var deleted: Bool
    }

    public var supported: Bool
    public var entries: [String: Entry]
    public private(set) var deleteCalls: [String] = []
    public var resultOverride: DeletionResult?

    public init(supported: Bool = true, entries: [Entry] = []) {
        self.supported = supported
        self.entries = Dictionary(uniqueKeysWithValues: entries.map { ($0.path.storageKey, $0) })
    }

    public func add(_ path: PathComponents, version: SourceVersion) {
        entries[path.storageKey] = Entry(path: path, version: version, deleted: false)
    }

    public func setResultOverride(_ result: DeletionResult?) {
        resultOverride = result
    }

    public func openSession(for device: DeviceIdentity) async throws -> DeletionSession {
        guard supported else { throw DeletionGatewayError.unsupported }
        return FakeDeletionSession(gateway: self)
    }

    func recordDelete(_ path: PathComponents, expectedVersion: SourceVersion) -> DeletionResult {
        deleteCalls.append(path.storageKey)
        guard let entry = entries[path.storageKey] else { return .failed }
        if let resultOverride { return resultOverride }
        guard entry.version == expectedVersion else { return .failed }
        entries[path.storageKey]?.deleted = true
        return .deleted
    }

    func entryExists(_ path: PathComponents) -> Bool {
        guard let entry = entries[path.storageKey] else { return false }
        return !entry.deleted
    }
}

final class FakeDeletionSession: DeletionSession, @unchecked Sendable {
    let gateway: FakeDeletionGateway

    init(gateway: FakeDeletionGateway) {
        self.gateway = gateway
    }

    func requestDelete(path: PathComponents, expectedVersion: SourceVersion) async throws -> DeletionResult {
        await gateway.recordDelete(path, expectedVersion: expectedVersion)
    }

    func verify(path: PathComponents) async throws -> DeletionVerification {
        DeletionVerification(path: path, exists: await gateway.entryExists(path))
    }

    func close() async {}
}
