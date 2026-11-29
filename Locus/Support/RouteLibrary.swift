import CoreLocation
import Foundation

struct SavedRoute: Identifiable, Codable {
    struct Point: Codable {
        let latitude: Double
        let longitude: Double

        var coordinate: CLLocationCoordinate2D {
            CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
        }
    }

    let id: UUID
    let name: String
    let mode: TravelMode
    let points: [Point]

    var coordinates: [CLLocationCoordinate2D] { points.map(\.coordinate) }

    init(name: String, mode: TravelMode, coordinates: [CLLocationCoordinate2D]) {
        id = UUID()
        self.name = name
        self.mode = mode
        points = coordinates.map { Point(latitude: $0.latitude, longitude: $0.longitude) }
    }
}

struct RouteSchedule: Identifiable, Codable {
    let id: UUID
    let routeID: UUID
    let start: Date
    let end: Date

    init(routeID: UUID, start: Date, end: Date) {
        id = UUID()
        self.routeID = routeID
        self.start = start
        self.end = end
    }

    func overlaps(_ other: RouteSchedule) -> Bool {
        start < other.end && other.start < end
    }
}

struct RouteLibrary: Codable {
    var routes: [SavedRoute] = []
    var schedules: [RouteSchedule] = []

    private static var fileURL: URL {
        URL.applicationSupportDirectory.appending(path: "routes.json")
    }

    static func load() throws -> RouteLibrary {
        do {
            return try JSONDecoder().decode(Self.self, from: Data(contentsOf: fileURL))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return Self()
        }
    }

    func save() throws {
        let url = Self.fileURL
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
    }
}

enum RouteLibraryError: LocalizedError {
    case missingName
    case invalidPath
    case routeInUse
    case missingPairing
    case missingRoute
    case invalidTimes
    case overlappingSchedule

    var errorDescription: String? {
        switch self {
        case .missingName: return "Enter a route name."
        case .invalidPath: return "A route needs at least two valid points."
        case .routeInUse: return "Cancel this route’s schedules before deleting it."
        case .missingPairing: return "Import an RPPairing file in Settings first."
        case .missingRoute: return "This saved route is no longer available."
        case .invalidTimes: return "Choose a start time in the future and an end time after it."
        case .overlappingSchedule: return "Choose times that don’t overlap another scheduled route."
        }
    }
}
