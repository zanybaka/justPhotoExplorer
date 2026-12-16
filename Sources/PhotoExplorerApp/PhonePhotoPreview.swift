import AVKit
import ImageIO
import SwiftUI
import PhotoExplorerCore

final class PhonePhotoPreview: Identifiable {
    let id = UUID()
    let content: Content
    @MainActor private var movie: PhoneMovieStream?
    @MainActor private var closed = false

    init(content: Content) {
        self.content = content
    }

    @MainActor func attach(_ stream: PhoneMovieStream) -> Bool {
        guard !closed, !Task.isCancelled else { stream.stop(); return false }
        movie = stream
        return true
    }

    // SwiftUI может удерживать закрытый лист до конца анимации или следующего показа.
    @MainActor func close() {
        closed = true
        movie?.stop()
        movie = nil
    }

    enum Content {
        case photo(FileEntry, DeviceSource)
        case video(FileEntry, DeviceSource)
        case notice(String, String)
    }

    enum Failure: Error, LocalizedError {
        case changed, tooLarge, unreadable

        var errorDescription: String? {
            switch self {
            case .changed: return "Файл на iPhone изменился. Обновите папку и выберите его заново."
            case .tooLarge: return "Фото больше 64 МиБ. Скопируйте его на Mac и снова нажмите Enter."
            case .unreadable: return "Не удалось открыть этот снимок. Попробуйте скопировать его на Mac."
            }
        }
    }

    static func checkedInfo(_ entry: FileEntry, from source: DeviceSource) async throws -> RemoteFile {
        try Task.checkCancellation()
        let info = try await source.stat(entry.path)
        guard !info.isDirectory, info.path == entry.path, let size = info.size, size > 0,
              info.type == entry.type, entry.size == nil || entry.size == size,
              entry.modified == nil || info.modified == entry.modified else { throw Failure.changed }
        return info
    }

    // Читаем только запрошенный файл. В журнал копирования эти данные не попадают.
    static func load(_ entry: FileEntry, from source: DeviceSource) async throws -> CGImage {
        guard entry.category == .photo else { throw Failure.unreadable }
        let info = try await checkedInfo(entry, from: source)
        guard let size = info.size else { throw Failure.changed }
        guard size <= 64 * 1024 * 1024 else { throw Failure.tooLarge }
        try Task.checkCancellation()
        let handle = try await source.open(entry.path)
        var data = Data()
        do {
            guard handle.size == size, handle.path == entry.path else { throw Failure.changed }
            data.reserveCapacity(Int(size))
            while data.count < Int(size) {
                try Task.checkCancellation()
                let limit = min(1 << 20, Int(size) - data.count)
                let block = try await handle.read(limit: limit)
                guard block.offset == Int64(data.count), !block.data.isEmpty,
                      block.data.count <= limit else { throw Failure.changed }
                data.append(block.data)
            }
        } catch {
            await handle.close()
            throw error
        }
        await handle.close()
        try Task.checkCancellation()
        guard try await source.stat(entry.path) == info else { throw Failure.changed }
        try Task.checkCancellation()
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 2048,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let imageSource = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetStatus(imageSource) == .statusComplete,
              let image = CGImageSourceCreateThumbnailAtIndex(imageSource, 0, options as CFDictionary)
        else { throw Failure.unreadable }
        return image
    }
}

struct PhonePreviewSheet: View {
    let request: PhonePhotoPreview
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool
    @State private var image: CGImage?
    @State private var movie: PhoneMovieStream?
    @State private var failure: String?

    private var title: String {
        if case let .notice(title, _) = request.content { return title }
        if failure != nil {
            if case .video = request.content { return "Не удалось открыть видео" }
            return "Не удалось открыть фото"
        }
        return "Просмотр с iPhone"
    }

    var body: some View {
        let appearance = PhotoDialogAppearance(scheme)
        let metrics = appearance.metrics
        let width = image == nil && movie == nil ? metrics.dialogWidth : metrics.dialogResultWidth
        appearance.dialog(title, width: width) {
            switch request.content {
            case .notice(_, let message):
                Text(message).fixedSize(horizontal: false, vertical: true)
            case let .video(entry, _):
                if let failure {
                    Text(failure).fixedSize(horizontal: false, vertical: true)
                } else if let movie {
                    VideoPlayer(player: movie.player)
                        .aspectRatio(16 / 9, contentMode: .fit)
                        .accessibilityLabel(entry.path.name)
                        .onReceive(movie.item.publisher(for: \.status).receive(on: DispatchQueue.main)) { status in
                            if status == .failed { movieFailed() }
                        }
                        .onReceive(NotificationCenter.default.publisher(
                            for: AVPlayerItem.failedToPlayToEndTimeNotification, object: movie.item
                        )) { _ in movieFailed() }
                    Text(entry.path.name).lineLimit(1).truncationMode(.middle)
                } else {
                    ProgressView("Открываем видео с iPhone…").controlSize(.small)
                }
            case let .photo(entry, _):
                if let failure {
                    Text(failure).fixedSize(horizontal: false, vertical: true)
                } else if let image {
                    Image(decorative: image, scale: 1)
                        .resizable().scaledToFit()
                        .frame(maxWidth: .infinity, maxHeight: metrics.dialogWidth)
                        .accessibilityLabel(entry.path.name)
                    Text(entry.path.name).lineLimit(1).truncationMode(.middle)
                } else {
                    ProgressView("Загружаем фото с iPhone…").controlSize(.small)
                }
            }
        } actions: {
            appearance.button(buttonTitle, .primary) { dismiss() }
                .focused($focused)
                .keyboardShortcut(.defaultAction)
        }
        .defaultFocus($focused, true)
        .onKeyPress(.space) {
            if let movie {
                if movie.player.rate == 0 { movie.player.play() } else { movie.player.pause() }
            } else {
                dismiss()
            }
            return .handled
        }
        .onExitCommand { dismiss() }
        .onDisappear { request.close() }
        .task(id: request.id) {
            do {
                switch request.content {
                case .notice: return
                case let .photo(entry, source):
                    let loaded = try await PhonePhotoPreview.load(entry, from: source)
                    try Task.checkCancellation()
                    image = loaded
                case let .video(entry, source):
                    let stream = try await PhoneMovieStream.open(entry, from: source)
                    guard request.attach(stream) else { return }
                    movie = stream
                    stream.player.play()
                }
            } catch where !Task.isCancelled {
                failure = (error as? PhonePhotoPreview.Failure)?.errorDescription
                    ?? (error as? PhoneMovieStream.Failure)?.errorDescription
                    ?? "Проверьте кабель и разблокируйте iPhone. Затем откройте файл ещё раз."
            } catch {}
        }
    }

    private func movieFailed() {
        request.close()
        movie = nil
        failure = "Проверьте подключение iPhone. Если видео не открывается, скопируйте его на Mac."
    }

    private var buttonTitle: String {
        if case .notice = request.content { return "Понятно" }
        if failure != nil { return "Понятно" }
        return image == nil && movie == nil ? "Отменить" : "Закрыть"
    }
}
