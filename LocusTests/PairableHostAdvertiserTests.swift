import Network
import XCTest

/// Exercises the Bonjour listener → loopback relay that iOS 27 "Pair with Host"
/// connects through. A local echo server stands in for the Rust pairable-host.
final class PairableHostAdvertiserTests: XCTestCase {
    private let queue = DispatchQueue(label: "locus.tests")
    private var echo: NWListener!
    private var advertiser: PairableHostAdvertiser!

    override func setUpWithError() throws {
        echo = try NWListener(using: .tcp, on: .any)
        echo.newConnectionHandler = { [queue] conn in
            conn.start(queue: queue)
            Self.echoLoop(conn)
        }
        echo.start(queue: queue)
        let echoPort = try waitForPort { self.echo.port?.rawValue ?? 0 }

        advertiser = PairableHostAdvertiser()
        advertiser.publish(
            port: echoPort,
            serviceIdentifier: "locus-test-\(UUID().uuidString.prefix(8))",
            name: "Locus", model: "Mac17,7", authTag: "tag", ver: "26", minVer: "17"
        )
        _ = try waitForPort { self.advertiser.publishedPort }
    }

    override func tearDown() {
        advertiser?.stop()
        echo?.cancel()
    }

    func testRelaysBytesBothWays() throws {
        let client = connectToAdvertiser()
        XCTAssertEqual(try roundTrip(client, "pair-setup"), "pair-setup")
        client.cancel()
    }

    func testNewestConnectionIsRelayed() throws {
        let first = connectToAdvertiser()
        XCTAssertEqual(try roundTrip(first, "one"), "one")
        let second = connectToAdvertiser()
        XCTAssertEqual(try roundTrip(second, "two"), "two")
        first.cancel()
        second.cancel()
    }

    func testStopClosesListener() throws {
        let port = advertiser.publishedPort
        advertiser.stop()
        let client = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        let refused = expectation(description: "connection refused")
        client.stateUpdateHandler = { state in
            switch state {
            case .failed, .waiting: refused.fulfill()
            default: break
            }
        }
        client.start(queue: queue)
        wait(for: [refused], timeout: 5)
        client.cancel()
    }

    // MARK: - Helpers

    private static func echoLoop(_ conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, done, error in
            guard error == nil else { return conn.cancel() }
            if let data, !data.isEmpty {
                conn.send(content: data, completion: .contentProcessed { _ in
                    if done { conn.cancel() } else { echoLoop(conn) }
                })
            } else if done {
                conn.cancel()
            } else {
                echoLoop(conn)
            }
        }
    }

    private func connectToAdvertiser() -> NWConnection {
        let port = NWEndpoint.Port(rawValue: advertiser.publishedPort)!
        let conn = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        conn.start(queue: queue)
        return conn
    }

    private func roundTrip(_ conn: NWConnection, _ text: String) throws -> String? {
        let done = expectation(description: "echo of \(text)")
        var reply: String?
        conn.send(content: Data(text.utf8), completion: .contentProcessed { _ in })
        conn.receive(minimumIncompleteLength: text.utf8.count, maximumLength: 1024) { data, _, _, _ in
            reply = data.flatMap { String(data: $0, encoding: .utf8) }
            done.fulfill()
        }
        wait(for: [done], timeout: 5)
        return reply
    }

    private func waitForPort(_ read: @escaping () -> UInt16) throws -> UInt16 {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            let p = read()
            if p > 0 { return p }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        struct NotReady: Error {}
        throw NotReady()
    }
}
