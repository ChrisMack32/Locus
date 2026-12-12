import CoreLocation
import Foundation
import MapKit
import UIKit
import UserNotifications

enum TravelMode: String, CaseIterable, Identifiable, Codable {
    case walk, run, cycle, drive

    var id: String { rawValue }

    var title: String {
        switch self {
        case .walk: return "Walk"
        case .run: return "Run"
        case .cycle: return "Cycle"
        case .drive: return "Drive"
        }
    }

    var icon: String {
        switch self {
        case .walk: return "figure.walk"
        case .run: return "figure.run"
        case .cycle: return "bicycle"
        case .drive: return "car.fill"
        }
    }

    /// Base meters per second before natural variation.
    var baseSpeed: CLLocationSpeed {
        switch self {
        case .walk: return 1.4
        case .run: return 3.3
        case .cycle: return 6.5
        case .drive: return 13.4
        }
    }

    var mkTransportType: MKDirectionsTransportType {
        switch self {
        case .walk, .run: return .walking
        case .cycle, .drive: return .automobile
        }
    }
}

enum SpoofStatus: Equatable {
    case idle
    case connecting
    case active
    case reconnecting
    case dropped(String)

    var label: String {
        switch self {
        case .idle: return "Not Spoofing"
        case .connecting: return "Starting…"
        case .active: return "Spoofing"
        case .reconnecting: return "Reconnecting…"
        case .dropped: return "Interrupted"
        }
    }

    var isDropped: Bool {
        if case .dropped = self { return true }
        return false
    }
}

@MainActor
final class SpoofSession: ObservableObject {
    @Published var status: SpoofStatus = .idle
    @Published var pin: CLLocationCoordinate2D?
    @Published var simulated: CLLocationCoordinate2D?
    @Published var travelMode: TravelMode = .walk
    @Published var mapStyleIndex: Int = 0
    @Published var lastError: String?
    @Published var isBusy = false
    @Published var joystickActive = false

    @Published var favorites: [SavedPlace] = []
    @Published var recents: [SavedPlace] = []
    @Published private(set) var routeLibrary = RouteLibrary()
    @Published private(set) var activeRouteSchedule: RouteSchedule?

    private var resendTimer: Timer?
    private var healthTimer: Timer?
    private var joystickTimer: Timer?
    private var locationRequest: UUID?
    private var routeTask: Task<Void, Never>?
    private var scheduleTimer: Timer?
    private var routeLibraryLoadError: Error?
    private var backgroundTask = UIBackgroundTaskIdentifier.invalid
    private var joystickVector: CGVector = .zero
    private let locationKeeper = BackgroundKeepAlive()

    private let favoritesKey = "locus.favorites"
    private let recentsKey = "locus.recents"

    init() {
        favorites = SavedPlace.load(key: favoritesKey)
        recents = SavedPlace.load(key: recentsKey)
        do {
            routeLibrary = try RouteLibrary.load()
        } catch {
            routeLibraryLoadError = error
            lastError = "Could not load saved routes: \(error.localizedDescription)"
        }
    }

    func saveRoute(name: String, coordinates: [CLLocationCoordinate2D]) throws {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw RouteLibraryError.missingName }
        guard coordinates.count >= 2, coordinates.allSatisfy({ CLLocationCoordinate2DIsValid($0) }) else {
            throw RouteLibraryError.invalidPath
        }
        var library = routeLibrary
        library.routes.insert(SavedRoute(name: name, mode: travelMode, coordinates: coordinates), at: 0)
        try updateRouteLibrary(library)
    }

    func deleteRoute(_ route: SavedRoute) throws {
        guard activeRouteSchedule?.routeID != route.id,
              !routeLibrary.schedules.contains(where: { $0.routeID == route.id }) else {
            throw RouteLibraryError.routeInUse
        }
        var library = routeLibrary
        library.routes.removeAll { $0.id == route.id }
        try updateRouteLibrary(library)
    }

    func scheduleRoute(_ route: SavedRoute, start: Date, end: Date, pairing: PairingStore) throws {
        guard pairing.hasPairingFile else { throw RouteLibraryError.missingPairing }
        guard routeLibrary.routes.contains(where: { $0.id == route.id }) else {
            throw RouteLibraryError.missingRoute
        }
        guard start > Date(), end > start else { throw RouteLibraryError.invalidTimes }

        let schedule = RouteSchedule(routeID: route.id, start: start, end: end)
        guard activeRouteSchedule?.overlaps(schedule) != true,
              !routeLibrary.schedules.contains(where: { $0.overlaps(schedule) }) else {
            throw RouteLibraryError.overlappingSchedule
        }
        var library = routeLibrary
        library.schedules.append(schedule)
        library.schedules.sort { $0.start < $1.start }
        try updateRouteLibrary(library)
        refreshRouteSchedule(pairing: pairing)
    }

    func cancelRouteSchedule(_ schedule: RouteSchedule, pairing: PairingStore) throws {
        if activeRouteSchedule?.id == schedule.id {
            stop(pairing: pairing)
            return
        }
        var library = routeLibrary
        library.schedules.removeAll { $0.id == schedule.id }
        try updateRouteLibrary(library)
        refreshRouteSchedule(pairing: pairing)
    }

    func refreshRouteSchedule(pairing: PairingStore) {
        finishScheduledRouteIfDue(pairing: pairing)
        let now = Date()
        if isBusy, activeRouteSchedule == nil,
           routeLibrary.schedules.contains(where: { $0.start <= now && now < $0.end }) {
            armRouteScheduleTimer(at: now.addingTimeInterval(1), pairing: pairing)
            return
        }

        var library = routeLibrary
        let due = activeRouteSchedule == nil ? library.schedules.first { $0.start <= now && now < $0.end } : nil
        library.schedules.removeAll { $0.end <= now || $0.id == due?.id }
        if library.schedules.count != routeLibrary.schedules.count {
            do {
                try updateRouteLibrary(library)
            } catch {
                lastError = "Could not update route schedules: \(error.localizedDescription)"
                armRouteScheduleTimer(at: Date().addingTimeInterval(15), pairing: pairing)
                return
            }
        }

        if let due, Date() < due.end,
           let route = library.routes.first(where: { $0.id == due.routeID }) {
            if pairing.hasPairingFile {
                activeRouteSchedule = due
                if !startRoute(route.coordinates, mode: route.mode, pairing: pairing) {
                    activeRouteSchedule = nil
                }
                finishScheduledRouteIfDue(pairing: pairing)
            } else {
                lastError = "Could not start \(route.name). Import an RPPairing file in Settings first."
            }
        }
        armRouteScheduleTimer(at: activeRouteSchedule?.end ?? library.schedules.first?.start, pairing: pairing)
    }

    private func updateRouteLibrary(_ library: RouteLibrary) throws {
        if let routeLibraryLoadError { throw routeLibraryLoadError }
        try library.save()
        routeLibrary = library
    }

    private func armRouteScheduleTimer(at date: Date?, pairing: PairingStore) {
        scheduleTimer?.invalidate()
        scheduleTimer = nil
        guard let date else { return }
        let timer = Timer(fire: date, interval: 0, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.refreshRouteSchedule(pairing: pairing) }
        }
        RunLoop.main.add(timer, forMode: .common)
        scheduleTimer = timer
    }

    @discardableResult
    private func finishScheduledRouteIfDue(pairing: PairingStore) -> Bool {
        guard let schedule = activeRouteSchedule, Date() >= schedule.end else { return false }
        stop(pairing: pairing)
        return true
    }

    var isSpoofing: Bool {
        if case .active = status { return true }
        if case .reconnecting = status { return true }
        return false
    }

    func teleport(to coordinate: CLLocationCoordinate2D, pairing: PairingStore) {
        guard pairing.hasPairingFile else {
            lastError = "Import an RPPairing file in Settings first."
            return
        }
        if activeRouteSchedule != nil { stop(pairing: pairing) }
        guard !isBusy else { return }
        pin = coordinate
        Task {
            await apply(coordinate, pairing: pairing, markRecent: true)
        }
    }

    func stop(pairing: PairingStore) {
        if activeRouteSchedule != nil {
            activeRouteSchedule = nil
            armRouteScheduleTimer(at: routeLibrary.schedules.first?.start, pairing: pairing)
        }
        routeTask?.cancel()
        routeTask = nil
        stopJoystick()
        stopResend()
        stopHealth()
        let wasConnecting = locationRequest != nil
        locationRequest = nil
        isBusy = true
        let result = LocationEngine.clear(allowInactive: wasConnecting)
        isBusy = false
        endBackground()
        switch result {
        case .success:
            simulated = nil
            status = .idle
            // Keep location updates running so the map puck / locate button
            // can return to the real GPS fix (not the leftover pin).
            locationKeeper.start()
        case .failure(let error):
            lastError = error.localizedDescription
            status = .dropped(error.localizedDescription)
            postDropNotification(error.localizedDescription)
        }
    }

    /// Best-known real device coordinate (not the teleport pin).
    var realCoordinate: CLLocationCoordinate2D? {
        locationKeeper.lastKnownCoordinate
    }

    /// Start lightweight GPS updates for the map puck / locate button.
    func startLocationUpdates() {
        locationKeeper.start()
    }

    func startJoystick(pairing: PairingStore) {
        guard pairing.hasPairingFile else {
            lastError = "Import an RPPairing file in Settings first."
            return
        }
        let start = simulated ?? pin ?? locationKeeper.lastKnownCoordinate
        guard let start else {
            lastError = "Drop a pin or teleport somewhere before using the joystick."
            return
        }
        if activeRouteSchedule != nil { stop(pairing: pairing) }
        guard !isBusy else { return }
        if simulated == nil {
            Task {
                guard joystickActive else { return }
                await apply(start, pairing: pairing, markRecent: false)
            }
        }
        joystickActive = true
        joystickTimer?.invalidate()
        joystickTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in
                await self?.tickJoystick(pairing: pairing)
            }
        }
    }

    func updateJoystick(vector: CGVector) {
        joystickVector = vector
    }

    func stopJoystick() {
        joystickActive = false
        joystickVector = .zero
        joystickTimer?.invalidate()
        joystickTimer = nil
    }

    func followRoute(_ coordinates: [CLLocationCoordinate2D], pairing: PairingStore) {
        guard pairing.hasPairingFile else {
            lastError = RouteLibraryError.missingPairing.localizedDescription
            return
        }
        if activeRouteSchedule != nil { stop(pairing: pairing) }
        startRoute(coordinates, mode: travelMode, pairing: pairing)
    }

    @discardableResult
    private func startRoute(_ coordinates: [CLLocationCoordinate2D], mode: TravelMode, pairing: PairingStore) -> Bool {
        guard !isBusy, let first = coordinates.first, coordinates.count >= 2 else { return false }
        routeTask?.cancel()
        routeTask = nil
        stopJoystick()
        let scheduleID = activeRouteSchedule?.id
        routeTask = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            guard await self.apply(first, pairing: pairing, markRecent: true) else {
                if !Task.isCancelled, let scheduleID, self.activeRouteSchedule?.id == scheduleID {
                    self.activeRouteSchedule = nil
                    self.refreshRouteSchedule(pairing: pairing)
                }
                return
            }
            for (previous, next) in zip(coordinates, coordinates.dropFirst()) {
                if Task.isCancelled { return }
                let distance = CLLocation(latitude: previous.latitude, longitude: previous.longitude)
                    .distance(from: CLLocation(latitude: next.latitude, longitude: next.longitude))
                var speed = mode.baseSpeed * Double.random(in: 0.88...1.12)
                speed = max(0.8, speed)
                let stepMeters: CLLocationDistance = min(12, max(4, speed * 0.5))
                let steps = max(1, Int(ceil(distance / stepMeters)))
                for i in 1...steps {
                    let t = Double(i) / Double(steps)
                    let coord = CLLocationCoordinate2D(
                        latitude: previous.latitude + (next.latitude - previous.latitude) * t,
                        longitude: previous.longitude + (next.longitude - previous.longitude) * t
                    )
                    let delay = stepMeters / speed
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    guard !Task.isCancelled, !self.finishScheduledRouteIfDue(pairing: pairing) else { return }
                    await self.apply(coord, pairing: pairing, markRecent: false)
                }
            }
        }
        return true
    }

    func addFavorite(name: String, coordinate: CLLocationCoordinate2D) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let place = SavedPlace(
            name: trimmed.isEmpty ? Self.coordinateLabel(coordinate) : trimmed,
            latitude: coordinate.latitude,
            longitude: coordinate.longitude
        )
        // Don't let a generic star overwrite a named favorite for the same spot.
        if let existing = favorites.first(where: { $0.id == place.id }),
           Self.isGenericFavoriteName(place.name),
           !Self.isGenericFavoriteName(existing.name) {
            return
        }
        favorites.removeAll { $0.id == place.id }
        favorites.insert(place, at: 0)
        SavedPlace.save(favorites, key: favoritesKey)
    }

    func renameFavorite(_ place: SavedPlace, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let index = favorites.firstIndex(where: { $0.id == place.id }) else { return }
        favorites[index].name = trimmed
        SavedPlace.save(favorites, key: favoritesKey)
    }

    func removeFavorite(_ place: SavedPlace) {
        favorites.removeAll { $0.id == place.id }
        SavedPlace.save(favorites, key: favoritesKey)
    }

    func removeRecent(_ place: SavedPlace) {
        recents.removeAll { $0.id == place.id }
        SavedPlace.save(recents, key: recentsKey)
    }

    /// Best display name for starring the current pin (search title, matching recent, etc.).
    func suggestedFavoriteName(for coordinate: CLLocationCoordinate2D, fallback: String? = nil) -> String {
        if let fallback, !fallback.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return fallback.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let favorite = favorites.first(where: { $0.id == SavedPlace(name: "", latitude: coordinate.latitude, longitude: coordinate.longitude).id }),
           !Self.isGenericFavoriteName(favorite.name) {
            return favorite.name
        }
        if let recent = recents.first(where: {
            abs($0.latitude - coordinate.latitude) < 0.00015 && abs($0.longitude - coordinate.longitude) < 0.00015
        }), !Self.isGenericFavoriteName(recent.name) {
            return recent.name
        }
        return Self.coordinateLabel(coordinate)
    }

    private static func coordinateLabel(_ coordinate: CLLocationCoordinate2D) -> String {
        String(format: "%.5f, %.5f", coordinate.latitude, coordinate.longitude)
    }

    private static func isGenericFavoriteName(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "Favorite" { return true }
        // Coordinate-looking labels from older teleports.
        let parts = trimmed.split(separator: ",")
        if parts.count == 2,
           Double(parts[0].trimmingCharacters(in: .whitespaces)) != nil,
           Double(parts[1].trimmingCharacters(in: .whitespaces)) != nil {
            return true
        }
        return false
    }

    @discardableResult
    private func apply(_ coordinate: CLLocationCoordinate2D, pairing: PairingStore, markRecent: Bool) async -> Bool {
        guard !isBusy, !Task.isCancelled else { return false }
        if status == .idle || status.isDropped {
            status = .connecting
        }
        guard let result = await setLocation(coordinate, pairing: pairing) else { return false }
        switch result {
        case .success:
            simulated = coordinate
            pin = coordinate
            status = .active
            lastError = nil
            beginBackground()
            locationKeeper.start()
            startResend(pairing: pairing)
            startHealth(pairing: pairing)
            if markRecent {
                pushRecent(coordinate)
            }
            return true
        case .failure(let error):
            lastError = error.localizedDescription
            if simulated != nil {
                status = .dropped(error.localizedDescription)
                postDropNotification(error.localizedDescription)
            } else {
                status = .idle
            }
            return false
        }
    }

    private func setLocation(_ coordinate: CLLocationCoordinate2D, pairing: PairingStore) async
        -> Result<Void, LocationEngineError>? {
        let request = UUID()
        locationRequest = request
        isBusy = true
        let result = await LocationEngine.set(
            latitude: coordinate.latitude,
            longitude: coordinate.longitude,
            pairingPath: pairing.pairingPath,
            deviceIP: TunnelConfig.targetIP
        )
        guard locationRequest == request else { return nil }
        locationRequest = nil
        isBusy = false
        return result
    }

    private func tickJoystick(pairing: PairingStore) async {
        guard joystickActive, let current = simulated else { return }
        let magnitude = hypot(joystickVector.dx, joystickVector.dy)
        guard magnitude > 0.08 else { return }
        let nx = joystickVector.dx / magnitude
        let ny = -joystickVector.dy / magnitude
        let speed = travelMode.baseSpeed * min(1.0, magnitude) * Double.random(in: 0.9...1.1)
        let dt = 0.25
        let meters = speed * dt
        let next = offset(coordinate: current, eastMeters: nx * meters, northMeters: ny * meters)
        await apply(next, pairing: pairing, markRecent: false)
    }

    private func startResend(pairing: PairingStore) {
        resendTimer?.invalidate()
        resendTimer = Timer.scheduledTimer(withTimeInterval: 8, repeats: true) { [weak self] timer in
            Task { @MainActor in
                guard let self, timer.isValid, !self.finishScheduledRouteIfDue(pairing: pairing),
                      !self.isBusy, let sim = self.simulated else { return }
                _ = await self.setLocation(sim, pairing: pairing)
            }
        }
    }

    private func stopResend() {
        resendTimer?.invalidate()
        resendTimer = nil
    }

    private func startHealth(pairing: PairingStore) {
        healthTimer?.invalidate()
        healthTimer = Timer.scheduledTimer(withTimeInterval: 12, repeats: true) { [weak self] timer in
            Task { @MainActor in
                guard let self, timer.isValid, !self.finishScheduledRouteIfDue(pairing: pairing),
                      !self.isBusy, let sim = self.simulated else { return }
                if case .dropped = self.status {
                    self.status = .reconnecting
                    await self.apply(sim, pairing: pairing, markRecent: false)
                } else if !LocationEngine.isSessionActive, self.isSpoofing {
                    self.status = .reconnecting
                    await self.apply(sim, pairing: pairing, markRecent: false)
                }
            }
        }
    }

    private func stopHealth() {
        healthTimer?.invalidate()
        healthTimer = nil
    }

    private func pushRecent(_ coordinate: CLLocationCoordinate2D) {
        pushNamedRecent(
            name: Self.coordinateLabel(coordinate),
            coordinate: coordinate
        )
    }

    func pushNamedRecent(name: String, coordinate: CLLocationCoordinate2D) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let place = SavedPlace(
            name: trimmed.isEmpty ? Self.coordinateLabel(coordinate) : trimmed,
            latitude: coordinate.latitude,
            longitude: coordinate.longitude
        )
        recents.removeAll {
            abs($0.latitude - place.latitude) < 0.00015 && abs($0.longitude - place.longitude) < 0.00015
        }
        recents.insert(place, at: 0)
        if recents.count > 20 { recents = Array(recents.prefix(20)) }
        SavedPlace.save(recents, key: recentsKey)
    }

    private func beginBackground() {
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask { [weak self] in
            self?.endBackground()
        }
    }

    private func endBackground() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    private func postDropNotification(_ message: String) {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        let content = UNMutableNotificationContent()
        content.title = "Locus spoof dropped"
        content.body = message
        content.sound = .default
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    private func offset(coordinate: CLLocationCoordinate2D, eastMeters: Double, northMeters: Double) -> CLLocationCoordinate2D {
        let earth = 6378137.0
        let dLat = northMeters / earth * (180 / .pi)
        let dLon = eastMeters / (earth * cos(coordinate.latitude * .pi / 180)) * (180 / .pi)
        return CLLocationCoordinate2D(latitude: coordinate.latitude + dLat, longitude: coordinate.longitude + dLon)
    }
}
