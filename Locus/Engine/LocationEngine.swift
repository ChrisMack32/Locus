import Foundation
import Network
import idevice

enum LocationEngineError: LocalizedError {
    case invalidIP
    case pairingRead
    case tunnelCreate
    case remoteServer
    case simulationCreate
    case locationSet
    case locationClear
    case notActive

    var errorDescription: String? {
        switch self {
        case .invalidIP: return "Tunnel IP is invalid. Check Settings → Tunnel IP (usually 10.7.0.1)."
        case .pairingRead: return "Could not read the RPPairing file. Generate one with idevice_pair in RPPairing mode."
        case .tunnelCreate:
            let base = "Could not open the developer tunnel. Is LocalDevVPN connected on Wi‑Fi?"
            if let detail = LocationEngine.lastTunnelDetail, !detail.isEmpty {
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

    static func from(code: Int32) -> LocationEngineError {
        switch code {
        case 1: return .invalidIP
        case 2: return .pairingRead
        case 3: return .tunnelCreate
        case 9: return .remoteServer
        case 10: return .simulationCreate
        case 11: return .locationSet
        case 12: return .locationClear
        default: return .locationSet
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

    private static let ok: Int32 = 0
    private static let invalidIP: Int32 = 1
    private static let pairingRead: Int32 = 2
    private static let tunnelCreate: Int32 = 3
    private static let remoteServerCode: Int32 = 9
    private static let simulationCreate: Int32 = 10
    private static let locationSet: Int32 = 11
    private static let locationClear: Int32 = 12

    static var isSessionActive: Bool { locationSimulation != nil }

    /// Message from the last failed tunnel attempt (idevice error text), shown to the user.
    static var lastTunnelDetail: String?

    static func set(latitude: Double, longitude: Double, pairingPath: String, deviceIP: String) -> Result<Void, LocationEngineError> {
        var result: Result<Void, LocationEngineError> = .failure(.locationSet)
        queue.sync {
            let code = setLocked(latitude: latitude, longitude: longitude, pairingPath: pairingPath, deviceIP: deviceIP)
            result = code == ok ? .success(()) : .failure(.from(code: code))
        }
        return result
    }

    static func clear() -> Result<Void, LocationEngineError> {
        var result: Result<Void, LocationEngineError> = .failure(.notActive)
        queue.sync {
            let code = clearLocked()
            result = code == ok ? .success(()) : .failure(.from(code: code))
        }
        return result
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

    private static func setLocked(latitude: Double, longitude: Double, pairingPath: String, deviceIP: String) -> Int32 {
        if let locationSimulation {
            if let err = location_simulation_set(locationSimulation, latitude, longitude) {
                idevice_error_free(err)
                cleanup()
            } else {
                return ok
            }
        }

        var targetAddress = in_addr()
        let inetResult = deviceIP.withCString { inet_pton(AF_INET, $0, &targetAddress) }
        guard inetResult == 1 else { return invalidIP }

        var pairingHandle: OpaquePointer?
        if let pairingError = pairingPath.withCString({ rp_pairing_file_read($0, &pairingHandle) }) {
            idevice_error_free(pairingError)
            return pairingRead
        }
        guard let pairingHandle else { return pairingRead }
        defer { rp_pairing_file_free(pairingHandle) }

        guard openTunnel(to: targetAddress, pairing: pairingHandle) else {
            cleanup()
            return tunnelCreate
        }

        if let remoteServerError = remote_server_connect_rsd(adapter, handshake, &remoteServer) {
            idevice_error_free(remoteServerError)
            cleanup()
            return remoteServerCode
        }

        if let simError = location_simulation_new(remoteServer, &locationSimulation) {
            idevice_error_free(simError)
            cleanup()
            return simulationCreate
        }
        // location_simulation_new consumes/owns remote server lifecycle alongside handle
        remoteServer = nil

        if let setError = location_simulation_set(locationSimulation, latitude, longitude) {
            idevice_error_free(setError)
            cleanup()
            return locationSet
        }
        return ok
    }

    // MARK: - Tunnel routes

    /// How to reach the device's pairing service through the loopback tunnel.
    private enum TunnelRoute: Equatable, CustomStringConvertible {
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

    /// The remote pairing port is not fixed (49152 is only the usual first dynamic port).
    /// Try the last route that worked, the common defaults, then ports this iPhone
    /// actually advertises over Bonjour.
    private static func openTunnel(to target: in_addr, pairing: OpaquePointer) -> Bool {
        var tried: [TunnelRoute] = []
        var failures: [String] = []

        func attempt(_ route: TunnelRoute) -> Bool {
            guard !tried.contains(route) else { return false }
            tried.append(route)
            if let message = createTunnel(route, target: target, pairing: pairing) {
                failures.append("\(route): \(message)")
                cleanup()
                return false
            }
            lastGoodRoute = route
            lastTunnelDetail = nil
            NSLog("[Locus] Tunnel open via %@", route.description)
            return true
        }

        let first = (lastGoodRoute.map { [$0] } ?? []) + defaultRoutes
        for route in first where attempt(route) { return true }

        let discovered =
            RemotePairingDiscovery.localPorts(type: "_remotepairing._tcp").map(TunnelRoute.rppairing)
            + RemotePairingDiscovery.localPorts(type: "_remoted._tcp").map(TunnelRoute.remotexpc)
        for route in discovered where attempt(route) { return true }

        lastTunnelDetail = failures.joined(separator: "\n")
        return false
    }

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

    private static func clearLocked() -> Int32 {
        guard let locationSimulation else { return locationClear }
        let err = location_simulation_clear(locationSimulation)
        cleanup()
        if let err {
            idevice_error_free(err)
            return locationClear
        }
        return ok
    }
}


/// Finds the ports the iPhone advertises for its own pairing services.
///
/// `remotepairingd` listens on a dynamic port. It is often 49152, but not always,
/// and a wrong port fails with "connect: device socket io failed".
enum RemotePairingDiscovery {
    private final class Collector: @unchecked Sendable {
        let lock = NSLock()
        var ports: [UInt16] = []
        var connections: [NWConnection] = []

        func add(port: UInt16) {
            lock.lock()
            if !ports.contains(port) { ports.append(port) }
            lock.unlock()
        }

        func track(_ connection: NWConnection) {
            lock.lock()
            connections.append(connection)
            lock.unlock()
        }

        func finish() -> [UInt16] {
            lock.lock()
            let result = ports
            let open = connections
            connections.removeAll()
            lock.unlock()
            open.forEach { $0.cancel() }
            return result
        }
    }

    /// Browses `type` (e.g. `_remotepairing._tcp`) and resolves each result to a port.
    /// Blocks the caller for up to `timeout` seconds; call off the main thread when possible.
    static func localPorts(type: String, timeout: TimeInterval = 2.5) -> [UInt16] {
        let queue = DispatchQueue(label: "com.chrismack.locus.discovery")
        let collector = Collector()
        var seen = Set<NWEndpoint>()

        let browser = NWBrowser(for: .bonjour(type: type, domain: "local."), using: NWParameters())
        browser.browseResultsChangedHandler = { results, _ in
            for result in results where !seen.contains(result.endpoint) {
                seen.insert(result.endpoint)
                let connection = NWConnection(to: result.endpoint, using: .tcp)
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        if case .hostPort(_, let port)? = connection.currentPath?.remoteEndpoint {
                            collector.add(port: port.rawValue)
                        }
                        connection.cancel()
                    case .failed, .waiting:
                        connection.cancel()
                    default:
                        break
                    }
                }
                collector.track(connection)
                connection.start(queue: queue)
            }
        }
        browser.start(queue: queue)

        Thread.sleep(forTimeInterval: timeout)
        browser.cancel()
        let ports = collector.finish()
        NSLog("[Locus] %@ ports: %@", type, ports.map(String.init).joined(separator: ","))
        return ports
    }
}
