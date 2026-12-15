import Combine
import CryptoKit
import Foundation
import LocusWireGuard
import Security

/// Owns the in-app loopback peer, not the WireGuard app's system VPN configuration.
@MainActor
final class WireGuardHelper: ObservableObject {
    enum Status: String {
        case noRoute = "No tunnel route"
        case legacyRoute = "VPN route detected"
        case noProfile = "Profile required"
        case waiting = "Waiting for peer"
        case authenticated = "Peer authenticated"
        case keychainError = "Keychain unavailable"
        case startFailed = "Could not start peer"

        var connected: Bool { self == .legacyRoute || self == .authenticated }
    }

    @Published private(set) var enabled = TunnelConfig.useWireGuard
    @Published private(set) var status: Status = .noRoute

    func select(_ useWireGuard: Bool) {
        guard enabled != useWireGuard else { return }
        enabled = useWireGuard
        TunnelConfig.useWireGuard = useWireGuard
        if !enabled { locus_wg_stop() }
        resume()
    }

    /// Only create keys on explicit export. Returning from Files or WireGuard, or
    /// relaunching Locus, must reuse the peer corresponding to the imported profile.
    func resume() {
        guard enabled else { refresh(); return }
        do {
            guard let keys = try LoopbackKeys.load() else {
                locus_wg_stop()
                status = .noProfile
                return
            }
            start(keys)
        } catch {
            status = .keychainError
        }
    }

    private func start(_ keys: LoopbackKeys) {
        let result = keys.server.rawRepresentation.withUnsafeBytes { server in
            keys.client.publicKey.rawRepresentation.withUnsafeBytes { client in
                locus_wg_start(server.bindMemory(to: UInt8.self).baseAddress,
                               client.bindMemory(to: UInt8.self).baseAddress)
            }
        }
        status = result == 0 ? .waiting : .startFailed
        refresh()
    }

    func refresh() {
        let next: Status
        if !enabled {
            next = LocalDevVPN.isConnected ? .legacyRoute : .noRoute
        } else if status == .waiting || status == .authenticated {
            next = Self.hasAuthenticatedRoute ? .authenticated : .waiting
        } else {
            return
        }
        if status != next { status = next }
    }

    // Checking the selected route alone would count unrelated full-tunnel VPNs.
    nonisolated static var hasAuthenticatedRoute: Bool {
        LocalDevVPN.hasWireGuardRoute && locus_wg_ready()
    }

    func exportProfile() throws -> Data {
        let keys = try LoopbackKeys.load() ?? LoopbackKeys.create()
        start(keys)
        // Only the WireGuard app's own private key is exported. Never include
        // Apple's pairing record, the local server's private key or a default route.
        let contents = """
        [Interface]
        PrivateKey = \(keys.client.rawRepresentation.base64EncodedString())
        Address = \(TunnelConfig.wireGuardAddress)/32
        MTU = 1280

        [Peer]
        PublicKey = \(keys.server.publicKey.rawRepresentation.base64EncodedString())
        AllowedIPs = \(TunnelConfig.defaultIP)/32
        Endpoint = 127.0.0.1:52831
        PersistentKeepalive = 15

        """
        return Data(contents.utf8)
    }

    func forgetKeys() throws {
        try LoopbackKeys.remove()
        locus_wg_stop()
        status = .noProfile
    }
}

private struct LoopbackKeys {
    typealias Key = Curve25519.KeyAgreement.PrivateKey
    let server: Key
    let client: Key

    // Store both private keys as one item so an interrupted write can never
    // silently pair a new server with an old client.
    private static var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.chrismack.locus.wireguard",
            kSecAttrAccount as String: "loopback-v1"
        ]
    }

    enum KeyError: Error { case unavailable }

    static func load() throws -> Self? {
        var request = query
        request[kSecReturnData as String] = true
        var value: CFTypeRef?
        let result = SecItemCopyMatching(request as CFDictionary, &value)
        if result == errSecItemNotFound { return nil }
        guard result == errSecSuccess, let data = value as? Data, data.count == 64 else {
            throw KeyError.unavailable
        }
        return try Self(server: Key(rawRepresentation: data.prefix(32)),
                        client: Key(rawRepresentation: data.suffix(32)))
    }

    static func create() throws -> Self {
        let keys = Self(server: Key(), client: Key())
        var item = query
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        item[kSecValueData as String] = keys.server.rawRepresentation + keys.client.rawRepresentation
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else {
            throw KeyError.unavailable
        }
        return keys
    }

    static func remove() throws {
        let result = SecItemDelete(query as CFDictionary)
        guard result == errSecSuccess || result == errSecItemNotFound else {
            throw KeyError.unavailable
        }
    }
}
