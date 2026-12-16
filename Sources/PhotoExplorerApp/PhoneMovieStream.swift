import AVFoundation
import PhotoExplorerCore
import UniformTypeIdentifiers

/// Один открытый файл на лист просмотра. URL не содержит имени снимка и не выходит в сеть.
@MainActor
final class PhoneMovieStream: NSObject, @preconcurrency AVAssetResourceLoaderDelegate {
    static let blockSize = 256 * 1024
    let player = AVPlayer()
    let item: AVPlayerItem
    private let asset: AVURLAsset
    private let contentType: UTType
    private let handle: RemoteFileHandle
    private var cache = [(offset: Int64, data: Data)]()
    private var requests = [AVAssetResourceLoadingRequest]()
    private var reader: Task<Void, Never>?
    private var stopped = false

    enum Failure: Error, LocalizedError {
        case unsupported, invalidRange

        var errorDescription: String? {
            switch self {
            case .unsupported: return "Скопируйте видео на Mac, чтобы посмотреть его в другом плеере."
            case .invalidRange: return "Не удалось прочитать видео с iPhone. Обновите папку и попробуйте снова."
            }
        }
    }

    static func open(_ entry: FileEntry, from source: DeviceSource) async throws -> PhoneMovieStream {
        let ext = entry.type.lowercased()
        guard entry.category == .video, ["mov", "mp4", "m4v"].contains(ext),
              let type = UTType(filenameExtension: ext),
              let url = URL(string: "phone-preview://local/\(UUID().uuidString).\(ext)") else {
            throw Failure.unsupported
        }
        let info = try await PhonePhotoPreview.checkedInfo(entry, from: source)
        try Task.checkCancellation()
        let handle = try await source.open(entry.path)
        do {
            try Task.checkCancellation()
            guard handle.size == info.size, handle.path == entry.path,
                  try await source.stat(entry.path) == info else { throw PhonePhotoPreview.Failure.changed }
            try Task.checkCancellation()
            return PhoneMovieStream(handle: handle, url: url, type: type)
        } catch {
            await handle.close()
            throw error
        }
    }

    private init(handle: RemoteFileHandle, url: URL, type: UTType) {
        self.handle = handle
        contentType = type
        asset = AVURLAsset(url: url, options: [
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue
        ])
        item = AVPlayerItem(asset: asset)
        super.init()
        asset.resourceLoader.setDelegate(self, queue: .main)
        item.preferredForwardBufferDuration = 3
        player.replaceCurrentItem(with: item)
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest
    ) -> Bool {
        guard !stopped, request.request.url == asset.url else { return false }
        if let info = request.contentInformationRequest {
            info.contentType = contentType.identifier
            info.contentLength = handle.size
            info.isByteRangeAccessSupported = true
            // Все смещения доступны сразу. AVPlayer сможет перейти к индексу в конце файла.
            info.isEntireLengthAvailableOnDemand = true
        }
        guard request.dataRequest != nil else {
            request.finishLoading()
            return true
        }
        requests.append(request)
        if reader == nil {
            reader = Task { [weak self] in await self?.serveRequests() }
        }
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, didCancel request: AVAssetResourceLoadingRequest) {
        requests.removeAll { $0 === request }
    }

    // Перемотка может отменить запрос, когда iPhone ещё читает блок.
    // Держим одно чтение в полёте. Следующий запрос получает очередь после одного блока.
    private func serveRequests() async {
        defer { reader = nil }
        while !stopped, !requests.isEmpty {
            let request = requests.removeFirst()
            guard !request.isCancelled, let data = request.dataRequest else { continue }
            do {
                let start = data.requestedOffset
                let offset = data.currentOffset
                guard start >= 0, offset >= start, offset <= handle.size, data.requestedLength >= 0 else {
                    throw Failure.invalidRange
                }
                let length = data.requestsAllDataToEndOfResource
                    ? handle.size - start
                    : min(Int64(data.requestedLength), handle.size - start)
                let end = start + length
                guard offset < end else {
                    request.finishLoading()
                    continue
                }
                let limit = Int(min(Int64(Self.blockSize), end - offset))
                let bytes = try await read(at: offset, limit: limit)
                guard !stopped, !request.isCancelled else { continue }
                data.respond(with: bytes)
                if offset + Int64(bytes.count) == end {
                    request.finishLoading()
                } else {
                    requests.append(request)
                }
            } catch {
                if !stopped, !request.isCancelled {
                    request.finishLoading(with: Failure.invalidRange)
                }
            }
        }
    }

    // AVPlayer часто запрашивает индекс по несколько байт. Держим в памяти только
    // два недавних блока, чтобы повторный переход между индексом и кадрами обходился без USB.
    private func read(at offset: Int64, limit: Int) async throws -> Data {
        for block in cache where offset >= block.offset {
            let start = Int(offset - block.offset)
            if start < block.data.count {
                return block.data.dropFirst(start).prefix(limit)
            }
        }
        let count = Int(min(Int64(Self.blockSize), handle.size - offset))
        let data = try await handle.readAt(offset: offset, limit: count)
        try Task.checkCancellation()
        guard !data.isEmpty, data.count <= count else { throw Failure.invalidRange }
        if cache.count == 2 { cache.removeFirst() }
        cache.append((offset, data))
        return data.prefix(limit)
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        player.pause()
        player.replaceCurrentItem(with: nil)
        asset.cancelLoading()
        reader?.cancel()
        requests.removeAll()
        cache.removeAll()
        Task { [reader, handle] in
            await reader?.value
            await handle.close()
        }
    }
}
