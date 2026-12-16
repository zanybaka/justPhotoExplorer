import Foundation

/// Only USB devices. The usbmux serial is also the input to the existing device HMAC.
final class USB {
    private var phone: idevice_t?
    private var service: service_client_t?
    private(set) var name = "iPhone"
    private(set) var model: String?

    static func devices() throws -> [String] {
        var list: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?
        var count: Int32 = 0
        guard idevice_get_device_list(&list, &count) == IDEVICE_E_SUCCESS else {
            throw Failure.disconnected
        }
        guard let list else { return [] }
        defer { idevice_device_list_free(list) }
        return (0..<Int(count)).compactMap { list[$0].map { String(cString: $0) } }
    }

    private func check(_ code: lockdownd_error_t) throws {
        switch code {
        case LOCKDOWN_E_SUCCESS: return
        case LOCKDOWN_E_PASSWORD_PROTECTED, LOCKDOWN_E_ESCROW_LOCKED: throw Failure.locked
        case LOCKDOWN_E_USER_DENIED_PAIRING, LOCKDOWN_E_PAIRING_PROHIBITED_OVER_THIS_CONNECTION:
            throw Failure.denied
        case LOCKDOWN_E_PAIRING_DIALOG_RESPONSE_PENDING, LOCKDOWN_E_PAIRING_FAILED,
             LOCKDOWN_E_INVALID_HOST_ID, LOCKDOWN_E_INVALID_PAIR_RECORD: throw Failure.trustPending
        default: throw Failure.disconnected
        }
    }

    init(serial: String) throws {
        guard idevice_new(&phone, serial) == IDEVICE_E_SUCCESS else { throw Failure.disconnected }
        var lockdown: lockdownd_client_t?
        defer { if let lockdown { lockdownd_client_free(lockdown) } }
        try check(lockdownd_client_new_with_handshake(phone, &lockdown, "justPhotoExplorer"))
        func value(_ key: String) -> String? {
            var node: plist_t?
            guard lockdownd_get_value(lockdown, nil, key, &node) == LOCKDOWN_E_SUCCESS,
                  let node else { return nil }
            defer { plist_free(node) }
            guard let text = plist_get_string_ptr(node, nil), text.pointee != 0 else { return nil }
            return String(cString: text)
        }
        name = value("DeviceName") ?? name
        model = value("MarketingName") ?? value("ProductType")
        var descriptor: lockdownd_service_descriptor_t?
        defer { if let descriptor { lockdownd_service_descriptor_free(descriptor) } }
        try check(lockdownd_start_service(lockdown, "com.apple.afc", &descriptor))
        guard service_client_new(phone, descriptor, &service) == SERVICE_E_SUCCESS else {
            throw Failure.disconnected
        }
    }

    deinit {
        if let service { service_client_free(service) }
        if let phone { idevice_free(phone) }
    }

    func send(_ packet: Data) throws {
        try packet.withUnsafeBytes { bytes in
            var pos = 0
            while pos < bytes.count {
                var sent: UInt32 = 0
                let base = bytes.baseAddress!.advanced(by: pos).assumingMemoryBound(to: CChar.self)
                guard service_send(service, base, UInt32(bytes.count - pos), &sent) == SERVICE_E_SUCCESS,
                      sent > 0 else { throw Failure.disconnected }
                pos += Int(sent)
            }
        }
    }

    func receive(_ count: Int) throws -> Data {
        var result = Data(count: count)
        try result.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            var pos = 0
            while pos < count {
                var read: UInt32 = 0
                let base = bytes.baseAddress!.advanced(by: pos).assumingMemoryBound(to: CChar.self)
                guard service_receive_with_timeout(service, base, UInt32(count - pos), &read, 25000)
                        == SERVICE_E_SUCCESS, read > 0 else { throw Failure.disconnected }
                pos += Int(read)
            }
        }
        return result
    }
}
