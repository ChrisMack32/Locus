import Darwin
import Foundation
import Network
import idevice

enum LocationEngineError: LocalizedError, Sendable {
    case invalidIP
    case pairingRead
    case tunnelCreate(String)
    case remoteServer
    case simulationCreate
    case locationSet
    case locationClear
    case notActive

    var errorDescription: String? {
        switch self {
        case .invalidIP: return "Tunnel IP is invalid. Check Settings → Tunnel IP (usually 10.7.0.1)."
        case .pairingRead: return "Could not read the RPPairing file. Generate one with idevice_pair in RPPairing mode."
        case .tunnelCreate(let detail):
            let base = "Could not open the developer tunnel. Is LocalDevVPN connected on Wi‑Fi?"
            if !detail.isEmpty {
                return "\(base)\n\nDetail: \(detail)"
            }
            return base
        case .remoteServer: return "Connected to the tunnel but RemoteXPC handshake failed."
        case .simulationCreate: return "Could not open Apple’s location simulation service."
        case .locationSet: return "Failed to set simulated coordinates."
        case .locationClear: return "Failed to clear simulated location."
        case .notActive: return "No active simulation session."
        }
    }
}

/// Thin Swift wrapper around idevice’s DVT location simulation (injects into locationd).
enum LocationEngine {
    private static let queue = DispatchQueue(label: "com.chrismack.locus.location", qos: .userInitiated)

    private static var adapter: OpaquePointer?
    private static var handshake: OpaquePointer?
    private static var remoteServer: OpaquePointer?
    private static var locationSimulation: OpaquePointer?

    private static var sessionGeneration = 0

    static var isSessionActive: Bool { queue.sync { locationSimulation != nil } }

    // Enqueue the first attempt from the same actor that initiates Stop.
    @MainActor
    static func set(latitude: Double, longitude: Double, pairingPath: String, deviceIP: String) async
        -> Result<Void, LocationEngineError> {
        let attempt: (result: Result<Void, LocationEngineError>, generation: Int, routes: [TunnelRoute])
            = await withCheckedContinuation { continuation in
                queue.async {
                    let routes = (lastGoodRoute.map { [$0] } ?? []) + defaultRoutes
                    let result = setLocked(latitude: latitude, longitude: longitude, pairingPath: pairingPath,
                                           deviceIP: deviceIP, routes: routes)
                    continuation.resume(returning: (result, sessionGeneration, routes))
                }
            }
        guard case .failure(.tunnelCreate(let detail)) = attempt.result else { return attempt.result }

        let discovered = await RemotePairingDiscovery.localRoutes()
        let newRoutes = discovered.filter { !attempt.routes.contains($0) }
        guard !newRoutes.isEmpty else { return attempt.result }
        return await withCheckedContinuation { continuation in
            queue.async {
                guard attempt.generation == sessionGeneration else {
                    continuation.resume(returning: .failure(.notActive))
                    return
                }
                continuation.resume(returning: setLocked(
                    latitude: latitude, longitude: longitude, pairingPath: pairingPath,
                    deviceIP: deviceIP, routes: newRoutes, priorFailure: detail
                ))
            }
        }
    }

    static func clear(allowInactive: Bool) -> Result<Void, LocationEngineError> {
        queue.sync {
            sessionGeneration += 1
            guard let locationSimulation else { return allowInactive ? .success(()) : .failure(.notActive) }
            let error = location_simulation_clear(locationSimulation)
            cleanup()
            if let error {
                idevice_error_free(error)
                return .failure(.locationClear)
            }
            return .success(())
        }
    }

    private static func cleanup() {
        if let locationSimulation {
            location_simulation_free(locationSimulation)
            self.locationSimulation = nil
        }
        if let remoteServer {
            remote_server_free(remoteServer)
            self.remoteServer = nil
        }
        if let handshake {
            rsd_handshake_free(handshake)
            self.handshake = nil
        }
        if let adapter {
            adapter_free(adapter)
            self.adapter = nil
        }
    }

    private static func setLocked(
        latitude: Double, longitude: Double, pairingPath: String, deviceIP: String,
        routes: [TunnelRoute], priorFailure: String? = nil
    ) -> Result<Void, LocationEngineError> {
        if let locationSimulation {
            if let err = location_simulation_set(locationSimulation, latitude, longitude) {
                idevice_error_free(err)
                cleanup()
            } else {
                return .success(())
            }
        }

        var targetAddress = in_addr()
        let inetResult = deviceIP.withCString { inet_pton(AF_INET, $0, &targetAddress) }
        guard inetResult == 1 else { return .failure(.invalidIP) }

        var pairingHandle: OpaquePointer?
        if let pairingError = pairingPath.withCString({ rp_pairing_file_read($0, &pairingHandle) }) {
            idevice_error_free(pairingError)
            return .failure(.pairingRead)
        }
        guard let pairingHandle else { return .failure(.pairingRead) }
        defer { rp_pairing_file_free(pairingHandle) }

        var failures = priorFailure.map { [$0] } ?? []
        var tried = Set<TunnelRoute>()
        let openedRoute = routes.first { route in
            guard tried.insert(route).inserted else { return false }
            if let message = createTunnel(route, target: targetAddress, pairing: pairingHandle) {
                failures.append("\(route): \(message)")
                cleanup()
                return false
            }
            return true
        }
        guard let openedRoute else {
            return .failure(.tunnelCreate(failures.joined(separator: "\n")))
        }

        if let remoteServerError = remote_server_connect_rsd(adapter, handshake, &remoteServer) {
            idevice_error_free(remoteServerError)
            cleanup()
            return .failure(.remoteServer)
        }

        if let simError = location_simulation_new(remoteServer, &locationSimulation) {
            idevice_error_free(simError)
            cleanup()
            return .failure(.simulationCreate)
        }
        // location_simulation_new consumes/owns remote server lifecycle alongside handle
        remoteServer = nil

        if let setError = location_simulation_set(locationSimulation, latitude, longitude) {
            idevice_error_free(setError)
            cleanup()
            return .failure(.locationSet)
        }
        lastGoodRoute = openedRoute
        return .success(())
    }

    // MARK: - Tunnel routes

    /// How to reach the device's pairing service through the loopback tunnel.
    fileprivate enum TunnelRoute: Hashable, Sendable, CustomStringConvertible {
        /// Direct `_remotepairing._tcp` (RPPairing JSON) port.
        case rppairing(UInt16)
        /// `_remoted._tcp` RSD port → RemoteXPC → RPPairing.
        case remotexpc(UInt16)

        var port: UInt16 {
            switch self {
            case .rppairing(let port), .remotexpc(let port): return port
            }
        }

        var description: String {
            switch self {
            case .rppairing(let port): return "pairing:\(port)"
            case .remotexpc(let port): return "rsd:\(port)"
            }
        }
    }

    private static let defaultRoutes: [TunnelRoute] = [.rppairing(49152), .remotexpc(58783)]
    private static var lastGoodRoute: TunnelRoute?

    /// Returns the idevice error message, or nil on success.
    private static func createTunnel(_ route: TunnelRoute, target: in_addr, pairing: OpaquePointer) -> String? {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(route.port).bigEndian
        address.sin_addr = target
        let length = socklen_t(MemoryLayout<sockaddr_in>.size)

        let error: UnsafeMutablePointer<IdeviceFfiError>? = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                switch route {
                case .rppairing:
                    return tunnel_create_rppairing(
                        sockaddrPointer, length, "LocusLocation", pairing, nil, nil, &adapter, &handshake
                    )
                case .remotexpc:
                    return tunnel_create_remotexpc(
                        sockaddrPointer, length, "LocusLocation", pairing, nil, nil, &adapter, &handshake
                    )
                }
            }
        }
        guard let error else { return nil }
        let message = error.pointee.message.map { String(cString: $0) } ?? "code \(error.pointee.code)"
        idevice_error_free(error)
        return message
    }

}

private final class RemotePairingDiscovery: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.chrismack.locus.discovery")
    private let localAddresses = Self.interfaceAddresses()
    private var browsers: [NWBrowser] = []
    private var connections: [NWConnection] = []
    private var seen: Set<NWEndpoint> = []
    private var routes: [LocationEngine.TunnelRoute] = []
    private var finished = false

    static func localRoutes() async -> [LocationEngine.TunnelRoute] {
        await withCheckedContinuation { continuation in
            let discovery = RemotePairingDiscovery()
            discovery.queue.async {
                discovery.browse("_remotepairing._tcp", route: LocationEngine.TunnelRoute.rppairing)
                discovery.browse("_remoted._tcp", route: LocationEngine.TunnelRoute.remotexpc)
                discovery.queue.asyncAfter(deadline: .now() + 2.5) {
                    discovery.finished = true
                    discovery.browsers.forEach { $0.cancel() }
                    discovery.connections.forEach { $0.cancel() }
                    continuation.resume(returning: discovery.routes)
                }
            }
        }
    }

    private func browse(_ type: String, route: @escaping @Sendable (UInt16) -> LocationEngine.TunnelRoute) {
        let browser = NWBrowser(for: .bonjour(type: type, domain: "local."), using: NWParameters())
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self, !self.finished else { return }
            for result in results where self.seen.insert(result.endpoint).inserted {
                let connection = NWConnection(to: result.endpoint, using: .tcp)
                connection.stateUpdateHandler = { [weak self, weak connection] state in
                    guard let self, let connection, !self.finished else { return }
                    switch state {
                    case .ready:
                        if case .hostPort(let host, let port)? = connection.currentPath?.remoteEndpoint,
                           let address = Self.addressBytes(host), self.localAddresses.contains(address) {
                            self.routes.append(route(port.rawValue))
                        }
                        connection.cancel()
                    case .failed, .waiting:
                        connection.cancel()
                    default:
                        break
                    }
                }
                self.connections.append(connection)
                connection.start(queue: self.queue)
            }
        }
        browsers.append(browser)
        browser.start(queue: queue)
    }

    private static func addressBytes(_ host: NWEndpoint.Host) -> Data? {
        switch host {
        case .ipv4(let address): return address.rawValue
        case .ipv6(let address): return normalizedIPv6(address.rawValue)
        default: return nil
        }
    }

    private static func normalizedIPv6(_ bytes: Data) -> Data {
        // Darwin can embed the interface scope in link-local socket addresses.
        guard bytes.count == 16, bytes[0] == 0xfe, bytes[1] & 0xc0 == 0x80 else { return bytes }
        var address = bytes
        address[2] = 0
        address[3] = 0
        return address
    }

    private static func interfaceAddresses() -> Set<Data> {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let first else { return [] }
        defer { freeifaddrs(first) }

        var addresses = Set<Data>()
        var entry: UnsafeMutablePointer<ifaddrs>? = first
        while let current = entry {
            entry = current.pointee.ifa_next
            guard let address = current.pointee.ifa_addr else { continue }
            switch Int32(address.pointee.sa_family) {
            case AF_INET:
                let ipv4 = UnsafeRawPointer(address).assumingMemoryBound(to: sockaddr_in.self).pointee
                addresses.insert(withUnsafeBytes(of: ipv4.sin_addr) { Data($0) })
            case AF_INET6:
                let ipv6 = UnsafeRawPointer(address).assumingMemoryBound(to: sockaddr_in6.self).pointee
                addresses.insert(normalizedIPv6(withUnsafeBytes(of: ipv6.sin6_addr) { Data($0) }))
            default:
                break
            }
        }
        return addresses
    }
}
