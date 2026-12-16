import Foundation
import Darwin

enum ExclusivePublisherError: Error, CustomStringConvertible {
    case io(String)

    var description: String {
        switch self {
        case .io(let detail): return "Ошибка публикации файла: \(detail)"
        }
    }
}

enum ExclusivePublisher {
    /// Публикует .part под итоговым именем, никогда не заменяя чужой файл.
    /// Возвращает false, если имя уже занято.
    static func publish(
        partURL: URL,
        targetURL: URL,
        supportsExclusiveRename: Bool
    ) throws -> Bool {
        if supportsExclusiveRename {
            let result = partURL.path.withCString { from in
                targetURL.path.withCString { to in
                    renamex_np(from, to, UInt32(RENAME_EXCL))
                }
            }
            if result == 0 { return true }
            if errno == EEXIST { return false }
            if errno != ENOTSUP && errno != EINVAL && errno != EXDEV {
                throw ExclusivePublisherError.io("исключительное переименование: \(String(cString: strerror(errno)))")
            }
        }
        return try copyExclusive(partURL: partURL, targetURL: targetURL)
    }

    static func copyExclusive(partURL: URL, targetURL: URL) throws -> Bool {
        let fd = open(targetURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            if errno == EEXIST { return false }
            throw ExclusivePublisherError.io("создание итогового файла: \(String(cString: strerror(errno)))")
        }
        let descriptor = FileDescriptor(fd)
        let sourceFD = open(partURL.path, O_RDONLY | O_NOFOLLOW)
        guard sourceFD >= 0 else {
            throw ExclusivePublisherError.io("чтение .part")
        }
        let sourceDescriptor = FileDescriptor(sourceFD)
        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        while true {
            let count = read(sourceDescriptor!.value, &buffer, buffer.count)
            if count < 0 { throw ExclusivePublisherError.io("чтение .part") }
            if count == 0 { break }
            var offset = 0
            while offset < count {
                let written = buffer.withUnsafeBytes { raw in
                    write(descriptor!.value, raw.baseAddress!.advanced(by: offset), count - offset)
                }
                if written < 0 { throw ExclusivePublisherError.io("запись итогового файла") }
                offset += written
            }
        }
        guard fsync(descriptor!.value) == 0 else {
            throw ExclusivePublisherError.io("fsync итогового файла")
        }
        return true
    }
}
