import Foundation
import CoreGraphics
import ImageCaptureCore
import PhotoExplorerCore

/// Удаление через ImageCaptureCore. Открывается только после явного согласия.
final class ImageCaptureDeletionGateway: NSObject, DeletionGateway {
    func openSession(for device: DeviceIdentity) async throws -> DeletionSession {
        guard let serial = device.serial, !serial.isEmpty else {
            throw DeletionGatewayError.deviceMismatch
        }
        let controller = CameraSessionController(serial: serial)
        return try await controller.open()
    }
}

private final class CameraSessionController: NSObject, ICDeviceBrowserDelegate, ICDeviceDelegate, ICCameraDeviceDelegate {
    private let serial: String
    private var browser: ICDeviceBrowser?
    private var camera: ICCameraDevice?
    private var continuation: CheckedContinuation<DeletionSession, Error>?
    private var finished = false
    private let lock = NSLock()
    private var timeoutTask: Task<Void, Never>?

    init(serial: String) {
        self.serial = serial
    }

    func open() async throws -> DeletionSession {
        try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            let browser = ICDeviceBrowser()
            self.browser = browser
            browser.delegate = self
            browser.start()
            timeoutTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                self?.finish(.failure(DeletionGatewayError.unsupported))
            }
        }
    }

    private func finish(_ result: Result<DeletionSession, Error>) {
        lock.lock()
        guard !finished, let continuation else {
            lock.unlock()
            return
        }
        finished = true
        self.continuation = nil
        lock.unlock()
        timeoutTask?.cancel()
        browser?.stop()
        browser?.delegate = nil
        switch result {
        case .success(let session):
            continuation.resume(returning: session)
        case .failure(let error):
            continuation.resume(throwing: error)
        }
    }

    func deviceBrowser(_ browser: ICDeviceBrowser, didAdd device: ICDevice, moreComing: Bool) {
        guard camera == nil, let cameraDevice = device as? ICCameraDevice else { return }
        let matches = cameraDevice.serialNumberString == serial
            || cameraDevice.uuidString == serial
        guard matches else { return }
        camera = cameraDevice
        cameraDevice.delegate = self
        cameraDevice.requestOpenSession()
    }

    func deviceBrowser(_ browser: ICDeviceBrowser, didRemove device: ICDevice, moreGoing: Bool) {
        if (device as? ICCameraDevice) === camera {
            finish(.failure(DeletionGatewayError.deviceMismatch))
        }
    }

    func device(_ device: ICDevice, didOpenSessionWithError error: Error?) {
        if let error {
            finish(.failure(DeletionGatewayError.accessDenied))
            _ = error
        }
    }

    func deviceDidBecomeReady(_ device: ICDevice) {
        // Ждём полного каталога; часть камер присылает только это событие.
    }

    func deviceDidBecomeReady(withCompleteContentCatalog device: ICCameraDevice) {
        guard device === camera else { return }
        let capabilities = device.capabilities
        guard capabilities.contains("ICCameraDeviceCanDeleteOneFile") else {
            finish(.failure(DeletionGatewayError.unsupported))
            return
        }
        let session = ImageCaptureDeletionSession(device: device, browser: browser)
        finish(.success(session))
    }

    func cameraDeviceDidEnableAccessRestriction(_ device: ICDevice) {
        finish(.failure(DeletionGatewayError.accessDenied))
    }

    func cameraDeviceDidRemoveAccessRestriction(_ device: ICDevice) {
        // Доступ появился; ждём готовности каталога.
    }

    func device(_ device: ICDevice, didCloseSessionWithError error: Error?) {}
    func didRemove(_ device: ICDevice) {}
    func cameraDevice(_ camera: ICCameraDevice, didAdd items: [ICCameraItem]) {}
    func cameraDevice(_ camera: ICCameraDevice, didRemove items: [ICCameraItem]) {}
    func cameraDevice(_ camera: ICCameraDevice, didReceiveThumbnail thumbnail: CGImage?, for item: ICCameraItem, error: Error?) {}
    func cameraDevice(_ camera: ICCameraDevice, didReceiveMetadata metadata: [AnyHashable: Any]?, for item: ICCameraItem, error: Error?) {}
    func cameraDevice(_ camera: ICCameraDevice, didRenameItems items: [ICCameraItem]) {}
    func cameraDeviceDidChangeCapability(_ camera: ICCameraDevice) {}
    func cameraDevice(_ camera: ICCameraDevice, didReceivePTPEvent eventData: Data) {}
}

private final class ImageCaptureDeletionSession: DeletionSession, @unchecked Sendable {
    private let device: ICCameraDevice
    private let browser: ICDeviceBrowser?
    private var index: [String: ICCameraFile] = [:]
    private var deleted: Set<String> = []
    private let lock = NSLock()

    init(device: ICCameraDevice, browser: ICDeviceBrowser?) {
        self.device = device
        self.browser = browser
        indexFiles()
    }

    private func indexFiles() {
        let files = device.mediaFiles ?? []
        for case let file as ICCameraFile in files {
            let components = pathComponents(for: file)
            guard !components.isEmpty else { continue }
            let key = components.joined(separator: "/")
            index[key] = file
            if components.count > 1 {
                index[components.suffix(2).joined(separator: "/")] = file
            }
        }
    }

    private func pathComponents(for file: ICCameraFile) -> [String] {
        var components: [String] = []
        if let name = file.name { components.insert(name, at: 0) }
        var folder = file.parentFolder
        while let current = folder {
            if let name = current.name { components.insert(name, at: 0) }
            folder = current.parentFolder
        }
        return components
    }

    private func lookup(_ path: PathComponents) -> (String, ICCameraFile)? {
        let full = path.string
        if let file = index[full] { return (full, file) }
        let suffix = path.components.suffix(2).joined(separator: "/")
        if let file = index[suffix] { return (suffix, file) }
        return nil
    }

    func requestDelete(path: PathComponents, expectedVersion: SourceVersion) async throws -> DeletionResult {
        guard let (key, file) = lookup(path) else { return .refused }
        if expectedVersion.size > 0, file.fileSize != expectedVersion.size {
            return .failed
        }
        return await withCheckedContinuation { continuation in
            let state = DeleteState()
            _ = device.requestDeleteFiles(
                [file],
                deleteFailed: { failures in
                    state.failed = !failures.isEmpty
                },
                completion: { result, error in
                    guard state.markOnce() else { return }
                    if error != nil {
                        continuation.resume(returning: .unknown)
                        return
                    }
                    if state.failed {
                        continuation.resume(returning: .failed)
                        return
                    }
                    let success = result[.successful] ?? []
                    if success.contains(where: { ($0 as? ICCameraFile) === file }) {
                        self.lock.lock()
                        self.deleted.insert(key)
                        self.lock.unlock()
                        continuation.resume(returning: .deleted)
                    } else if let failed = result[.failed], !failed.isEmpty {
                        continuation.resume(returning: .failed)
                    } else {
                        continuation.resume(returning: .unknown)
                    }
                }
            )
        }
    }

    func verify(path: PathComponents) async throws -> DeletionVerification {
        let full = path.string
        let suffix = path.components.suffix(2).joined(separator: "/")
        lock.lock()
        let isDeleted = deleted.contains(full) || deleted.contains(suffix)
        lock.unlock()
        return DeletionVerification(path: path, exists: !isDeleted)
    }

    func close() async {
        try? await device.requestCloseSession()
        browser?.stop()
    }
}

private final class DeleteState: @unchecked Sendable {
    private let lock = NSLock()
    private var completed = false
    var failed = false

    func markOnce() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !completed else { return false }
        completed = true
        return true
    }
}
