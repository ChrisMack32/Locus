import Foundation

enum TunnelConfig {
    /// LocalDevVPN / SideStore-style loopback tunnel endpoint.
    static let defaultIP = "10.7.0.1"
    static let defaultsKey = "locus.targetDeviceIP"

    static let wireGuardAddress = "10.7.0.10"
    static let helperKey = "locus.useWireGuard"

    static var useWireGuard: Bool {
        get { UserDefaults.standard.bool(forKey: helperKey) }
        set { UserDefaults.standard.set(newValue, forKey: helperKey) }
    }

    static var targetIP: String { useWireGuard ? defaultIP : legacyTargetIP }

    static var legacyTargetIP: String {
        let stored = UserDefaults.standard.string(forKey: defaultsKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let stored, !stored.isEmpty else { return defaultIP }
        // LocalDevVPN now shows addresses as CIDR (`10.7.0.1/32`).
        let host = stored.split(separator: "/").first.map(String.init) ?? stored
        return host.isEmpty ? defaultIP : host
    }

    static func setTargetIP(_ value: String) {
        UserDefaults.standard.set(value, forKey: defaultsKey)
    }
}
