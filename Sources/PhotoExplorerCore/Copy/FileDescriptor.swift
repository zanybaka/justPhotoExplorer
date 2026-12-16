import Foundation
import Darwin

final class FileDescriptor {
    private(set) var value: Int32
    private var open: Bool

    init?(_ value: Int32) {
        guard value >= 0 else { return nil }
        self.value = value
        self.open = true
    }

    func close() {
        guard open else { return }
        Darwin.close(value)
        open = false
    }

    deinit { close() }
}
