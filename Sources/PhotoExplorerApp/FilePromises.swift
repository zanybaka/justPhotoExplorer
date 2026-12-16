import Foundation
import AppKit
import UniformTypeIdentifiers
import PhotoExplorerCore

final class FinderDragPayload: NSObject, @unchecked Sendable {
    enum Kind: Sendable {
        case file
        case folder
    }

    let kind: Kind
    let sourcePath: PathComponents
    let promisedName: String
    let outputIsJPEG: Bool
    let pairedVideo: PathComponents?
    let pairedVideoName: String?

    init(
        kind: Kind,
        sourcePath: PathComponents,
        promisedName: String,
        outputIsJPEG: Bool = false,
        pairedVideo: PathComponents? = nil,
        pairedVideoName: String? = nil
    ) {
        self.kind = kind
        self.sourcePath = sourcePath
        self.promisedName = promisedName
        self.outputIsJPEG = outputIsJPEG
        self.pairedVideo = pairedVideo
        self.pairedVideoName = pairedVideoName
    }
}

@MainActor
final class FinderPromiseCoordinator: NSObject, NSFilePromiseProviderDelegate {
    weak var model: AppModel?

    init(model: AppModel) {
        self.model = model
    }

    func provider(for payload: FinderDragPayload) -> NSFilePromiseProvider {
        let type: UTType
        switch payload.kind {
        case .folder:
            type = .folder
        case .file:
            type = payload.outputIsJPEG
                ? .jpeg
                : (UTType(filenameExtension: FileEntry.extensionOf(payload.promisedName)) ?? .data)
        }
        let provider = NSFilePromiseProvider(fileType: type.identifier, delegate: self)
        provider.userInfo = payload
        return provider
    }

    nonisolated func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        (filePromiseProvider.userInfo as? FinderDragPayload)?.promisedName ?? "Файл"
    }

    nonisolated func filePromiseProvider(
        _ filePromiseProvider: NSFilePromiseProvider,
        writePromiseTo url: URL,
        completionHandler: @escaping (Error?) -> Void
    ) {
        guard let payload = filePromiseProvider.userInfo as? FinderDragPayload else {
            completionHandler(FinderPromiseError.invalidPayload)
            return
        }
        Task { @MainActor [weak self] in
            guard let self, let model = self.model else {
                completionHandler(FinderPromiseError.modelUnavailable)
                return
            }
            do {
                try await model.writeFinderPromise(payload, to: url)
                completionHandler(nil)
            } catch {
                completionHandler(error)
            }
        }
    }
}

enum FinderPromiseError: Error, CustomStringConvertible {
    case invalidPayload
    case modelUnavailable
    case notReady
    case nameConflict(String)
    case emptySelection
    case copyIncomplete(String)

    var description: String {
        switch self {
        case .invalidPayload: return "Некорректное обещание файла."
        case .modelUnavailable: return "Приложение не готово к записи."
        case .notReady: return "Нет подключённого iPhone или папки назначения."
        case .nameConflict(let name): return "Finder предложил другое имя: \(name)."
        case .emptySelection: return "Ничего не выбрано."
        case .copyIncomplete(let detail): return "Копирование не завершено: \(detail)"
        }
    }
}

final class FrameStopFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false

    func requestStop() {
        lock.lock()
        stopped = true
        lock.unlock()
    }

    func reset() {
        lock.lock()
        stopped = false
        lock.unlock()
    }

    var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }
}

/// Очередь обещаний Finder: один перенос за раз.
actor FinderWriteQueue {
    private var running = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        if !running {
            running = true
            return
        }
        await withCheckedContinuation { continuation in
            waiting.append(continuation)
        }
    }

    func release() {
        if waiting.isEmpty {
            running = false
        } else {
            let next = waiting.removeFirst()
            next.resume()
        }
    }
}
