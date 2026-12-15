import SwiftUI
import UniformTypeIdentifiers

/// The same controls are available during setup and to already-paired users.
struct TunnelSettingsView: View {
    @EnvironmentObject private var helper: WireGuardHelper
    @EnvironmentObject private var session: SpoofSession
    @Binding var tunnelIP: String
    @State private var profile: WireGuardProfile?
    @State private var exporting = false
    @State private var confirmForget = false
    @State private var errorMessage: String?

    private var locked: Bool { session.isBusy || session.isSpoofing }

    var body: some View {
        Section {
            Picker("Helper", selection: Binding(
                get: { helper.enabled },
                set: { helper.select($0) }
            )) {
                Text("WireGuard").tag(true)
                Text("LocalDevVPN").tag(false)
            }
            .pickerStyle(.segmented)
            .disabled(locked)

            LabeledContent("Status") {
                Text(helper.status.rawValue)
                    .foregroundStyle(helper.status.connected ? LocusTheme.statusGood : LocusTheme.statusWarn)
            }

            if locked {
                Text("Stop the active session before changing helpers.")
                    .font(.footnote)
            }
            if helper.enabled {
                wireGuardControls
            } else {
                legacyControls
            }
        } header: {
            Text("Tunnel")
        } footer: {
            Text("Use Wi-Fi for your first connection. Only one VPN helper should be active at a time.")
        }
        .fileExporter(isPresented: $exporting, document: profile,
                      contentType: WireGuardProfile.type, defaultFilename: "Locus.conf") { result in
            if case .failure = result { errorMessage = "Could not save Locus.conf. Try On My iPhone in Files." }
        }
        .onChange(of: exporting) { _, presented in
            if !presented { profile = nil }
        }
        .confirmationDialog("Invalidate all exported Locus profiles?", isPresented: $confirmForget) {
            Button("Forget WireGuard keys", role: .destructive) {
                do { try helper.forgetKeys() } catch {
                    errorMessage = "Could not remove keys. Unlock the device and try again."
                }
            }
        } message: {
            Text("Remove Locus in WireGuard too. To reconnect, save and import a new profile.")
        }
        .alert("Tunnel", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
    }

    @ViewBuilder private var wireGuardControls: some View {
        Link("Get WireGuard", destination: URL(string: "https://apps.apple.com/app/id1441195209")!)
        Text("Save to On My iPhone. This file contains a private key for this device. Never share it or save it in the cloud.")
            .font(.footnote)
        Button("Save Locus.conf") {
            do {
                profile = try WireGuardProfile(data: helper.exportProfile())
                exporting = true
            } catch {
                errorMessage = "Could not access keys. Unlock the device and try again."
            }
        }
        .disabled(locked)
        Text("In WireGuard, tap + → Create from file or archive. Import Locus.conf, allow the VPN, turn on Locus, then return here. Delete the file after import. Only the developer address uses this tunnel.")
            .font(.footnote)
        if helper.status == .waiting {
            Text("Waiting for the Locus profile. If it stays disconnected, turn it off and back on in WireGuard.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        } else if helper.status == .startFailed || helper.status == .keychainError {
            Button("Retry local peer") { helper.resume() }
        }
        if helper.status != .noProfile {
            Button("Forget WireGuard keys", role: .destructive) { confirmForget = true }
                .disabled(locked)
        }
    }

    @ViewBuilder private var legacyControls: some View {
        if LocalDevVPN.isInstalled {
            Button("Open LocalDevVPN") { LocalDevVPN.openInstalled() }
        } else {
            Text("LocalDevVPN is no longer in the App Store. Select WireGuard above for a new setup.")
                .font(.footnote)
        }
        TextField("Device tunnel IP", text: $tunnelIP)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .onSubmit { saveAddress() }
            .disabled(locked)
        Button("Save tunnel IP") { saveAddress() }
            .disabled(locked)
    }

    private func saveAddress() {
        TunnelConfig.setTargetIP(tunnelIP)
        helper.refresh()
    }
}

// Export directly via the system file picker instead of publishing the key to the
// clipboard, a share sheet, the app's shared Documents folder or UserDefaults.
private struct WireGuardProfile: FileDocument {
    static let type = UTType(filenameExtension: "conf") ?? .data
    static var readableContentTypes: [UTType] { [type] }

    let data: Data

    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws { throw CocoaError(.fileReadUnsupportedScheme) }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        let wrapper = FileWrapper(regularFileWithContents: data)
        wrapper.preferredFilename = "Locus.conf"
        return wrapper
    }
}
