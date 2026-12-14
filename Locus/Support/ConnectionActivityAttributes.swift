import ActivityKit

struct ConnectionActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        enum Status: String, Codable, Hashable {
            case connected
            case disconnected
            case stopped
        }

        let status: Status
    }
}
