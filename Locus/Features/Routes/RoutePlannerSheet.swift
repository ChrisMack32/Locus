import CoreLocation
import SwiftUI

struct RoutePlannerSheet: View {
    @Binding var start: CLLocationCoordinate2D?
    @Binding var end: CLLocationCoordinate2D?
    @Binding var isRouting: Bool
    var path: [CLLocationCoordinate2D]
    var onBuild: () -> Void
    var onPlay: () -> Void
    var onImportGPX: () -> Void
    var onExportGPX: () -> Void
    var onLoad: (SavedRoute) -> Void
    var canUseDrawn: Bool
    var onUseDrawn: () -> Void

    @EnvironmentObject private var session: SpoofSession
    @EnvironmentObject private var pairing: PairingStore
    @Environment(\.dismiss) private var dismiss
    @State private var showSave = false
    @State private var routeName = ""
    @State private var routeToSchedule: SavedRoute?
    @State private var libraryError: String?

    var body: some View {
        NavigationStack {
            List {
                if let libraryError {
                    Section {
                        Text(libraryError).foregroundStyle(.red)
                    }
                }

                Section("Road route") {
                    Button("Use current pin / spoof as start") {
                        start = session.simulated ?? session.pin
                    }
                    Button("Use current pin as end") {
                        end = session.pin
                    }
                    LabeledContent("Start") {
                        Text(coordText(start)).font(.caption.monospaced())
                    }
                    LabeledContent("End") {
                        Text(coordText(end)).font(.caption.monospaced())
                    }
                    Button {
                        onBuild()
                    } label: {
                        if isRouting {
                            ProgressView()
                        } else {
                            Label("Build walk/drive route on roads", systemImage: "road.lanes")
                        }
                    }
                    .disabled(isRouting)
                }

                Section("Play / draw / GPX") {
                    Button {
                        onUseDrawn()
                    } label: {
                        Label("Use drawn path from map", systemImage: "pencil.tip")
                    }
                    .disabled(!canUseDrawn || isRouting)
                    Button(action: onPlay) {
                        Label("Follow route", systemImage: "play.fill")
                    }
                    .disabled(path.count < 2 || isRouting)
                    Button {
                        routeName = ""
                        showSave = true
                    } label: {
                        Label("Save route", systemImage: "bookmark")
                    }
                    .disabled(path.count < 2 || isRouting)
                    Button(action: onImportGPX) {
                        Label("Import GPX", systemImage: "square.and.arrow.down")
                    }
                    .disabled(isRouting)
                    Button(action: onExportGPX) {
                        Label("Export GPX", systemImage: "square.and.arrow.up")
                    }
                }

                Section("Saved routes") {
                    if session.routeLibrary.routes.isEmpty {
                        Text("Save a road route, drawn path, or GPX route to reuse or schedule it.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(session.routeLibrary.routes) { route in
                        Menu {
                            Button("Load route", systemImage: "map") { onLoad(route) }
                                .disabled(isRouting)
                            Button("Schedule route", systemImage: "calendar") { routeToSchedule = route }
                            Button("Delete route", systemImage: "trash", role: .destructive) {
                                updateLibrary { try session.deleteRoute(route) }
                            }
                        } label: {
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(route.name).foregroundStyle(.primary)
                                    Text(route.mode.title).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "ellipsis.circle")
                            }
                            .contentShape(Rectangle())
                        }
                    }
                }

                if session.activeRouteSchedule != nil || !session.routeLibrary.schedules.isEmpty {
                    Section("Scheduled routes") {
                        if let active = session.activeRouteSchedule {
                            scheduledRow(active, isRunning: true)
                        }
                        ForEach(session.routeLibrary.schedules) { schedule in
                            scheduledRow(schedule, isRunning: false)
                        }
                    }
                }

                Section {
                    Text("Routes follow Apple Maps roads/footpaths for the selected travel mode. Speed gets light random variation so motion looks less robotic.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Routes")
            .alert("Save route", isPresented: $showSave) {
                TextField("Route name", text: $routeName)
                Button("Cancel", role: .cancel) {}
                Button("Save") {
                    updateLibrary { try session.saveRoute(name: routeName, coordinates: path) }
                }
            }
            .sheet(item: $routeToSchedule) { route in
                RouteScheduleSheet(route: route)
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func scheduledRow(_ schedule: RouteSchedule, isRunning: Bool) -> some View {
        let name = session.routeLibrary.routes.first { $0.id == schedule.routeID }?.name ?? "Route"
        return Menu {
            Button(isRunning ? "Stop route" : "Cancel schedule", role: .destructive) {
                updateLibrary { try session.cancelRouteSchedule(schedule, pairing: pairing) }
            }
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(name).foregroundStyle(.primary)
                    if !isRunning {
                        Text("Starts \(schedule.start.formatted(date: .abbreviated, time: .shortened))")
                    }
                    Text("\(isRunning ? "Running until" : "Ends") \(schedule.end.formatted(date: .abbreviated, time: .shortened))")
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
                Spacer()
                Image(systemName: "ellipsis.circle")
            }
            .contentShape(Rectangle())
        }
    }

    private func updateLibrary(_ action: () throws -> Void) {
        do {
            try action()
            libraryError = nil
        } catch {
            libraryError = error.localizedDescription
        }
    }

    private func coordText(_ c: CLLocationCoordinate2D?) -> String {
        guard let c else { return "—" }
        return String(format: "%.5f, %.5f", c.latitude, c.longitude)
    }
}

private struct RouteScheduleSheet: View {
    let route: SavedRoute

    @EnvironmentObject private var session: SpoofSession
    @EnvironmentObject private var pairing: PairingStore
    @Environment(\.dismiss) private var dismiss
    @State private var start: Date
    @State private var end: Date
    @State private var scheduleError: String?

    init(route: SavedRoute) {
        self.route = route
        let now = Date()
        let minute = Calendar.current.dateInterval(of: .minute, for: now)?.start ?? now
        _start = State(initialValue: minute.addingTimeInterval(5 * 60))
        _end = State(initialValue: minute.addingTimeInterval(35 * 60))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    DatePicker("Start", selection: $start)
                    DatePicker("End", selection: $end)
                } header: {
                    Text(route.name)
                } footer: {
                    Text("Keep Locus running and the developer tunnel connected. iOS can delay scheduled playback while Locus is suspended. Simulated location ends at the scheduled end when Locus can run.")
                }
                if let scheduleError {
                    Section {
                        Text(scheduleError).foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("Schedule route")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Schedule") {
                        do {
                            try session.scheduleRoute(route, start: start, end: end, pairing: pairing)
                            dismiss()
                        } catch {
                            scheduleError = error.localizedDescription
                        }
                    }
                }
            }
        }
    }
}
