import Foundation
import IOKit

package struct PairedPhone: Identifiable, Equatable, Sendable {
    package let id: String
    package let phoneID: String
    package let device: LinkDevice
    package let connected: Bool
    package let pendingRemoval: Bool
    package let lastConnected: Date?
    package let managed: Bool
}

extension HostRelayIdentity {
    private static let machineModel: String = {
        let node = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/product")
        if node != 0 {
            defer { IOObjectRelease(node) }
            if let data = IORegistryEntryCreateCFProperty(node, "product-name" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? Data, let name = String(data: data, encoding: .utf8) {
                let product = name.trimmingCharacters(in: .controlCharacters)
                if !product.isEmpty { return product }
            }
        }
        var size = 0
        guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 1 else { return "Mac" }
        var raw = [CChar](repeating: 0, count: size)
        guard sysctlbyname("hw.model", &raw, &size, nil, 0) == 0 else { return "Mac" }
        return String(decoding: raw.dropLast().map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }()

    package static var computer: LinkDevice {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let name = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
        return LinkDevice(name: name.isEmpty ? "Mac" : name, model: machineModel,
                          system: "macOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)")
    }
}

package struct PhoneRequest {
    package init(kind: String, phoneID: String, route: PairingRoute, generation: Int, payload: [String: Any], expiresAt: Date, scopes: [String], snapshotVersion: Int) { self.kind = kind; self.phoneID = phoneID; self.route = route; self.generation = generation; self.payload = payload; self.expiresAt = expiresAt; self.scopes = scopes; self.snapshotVersion = snapshotVersion }
    package let kind: String
    package let phoneID: String
    package let route: PairingRoute
    package let generation: Int
    package let payload: [String: Any]
    package let expiresAt: Date
    package let scopes: [String]
    package let snapshotVersion: Int
}
