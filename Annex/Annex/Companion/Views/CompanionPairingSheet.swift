import SwiftUI
#if canImport(ClubhouseTransport)
import ClubhouseTransport
#endif

struct CompanionPairingSheet: View {
    let runtime: CompanionRuntime
    /// Pairing opens on the camera, full screen as before; the form behind it is the way in for anyone who can't scan (#871).
    @State private var scanning = true
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var port = ""
    @State private var name = ""
    @State private var identity = ""
    @State private var certificate = ""
    @State private var pin = ""
    @State private var verified = false
    @State private var remember = true
    @State private var isPairing = false
    @State private var error: String?
    @State private var discovery = AnnexDiscovery()
    @State private var nearby: [AnnexDiscoveredHost] = []
    @State private var discoveryError: Int?
    @State private var isInspecting = false
    @FocusState private var focused: Field?
    private enum Field { case address, pin }

    init(runtime: CompanionRuntime) {
        self.runtime = runtime
        // A pairing link already waiting for review is what this sheet is for; the camera would cover it.
        _scanning = State(initialValue: runtime.pairingInvitation == nil)
        #if DEBUG
        // The manual-pairing fixture fills the form's fields.
        if ProcessInfo.processInfo.environment["CLUBHOUSE_COMPANION_MANUAL_TEST"] == "1" { _scanning = State(initialValue: false) }
        #endif
    }

    var body: some View {
        NavigationStack {
            if let invitation = runtime.pairingInvitation {
                CompanionInvitationView(runtime: runtime, invitation: invitation,
                                        onScanAgain: { runtime.cancelInvitation(); scanning = true }, onCancel: { runtime.cancelInvitation(); dismiss() }, onPaired: { dismiss() })
                    .id(invitation.id)
            } else {
                manualPairing
            }
        }
        .companionTelemetryScreen(.pairing)
        // A link opened from outside while the camera is up comes to the front for review.
        .onChange(of: runtime.pairingInvitation?.id) { _, id in if id != nil { scanning = false } }
        // Shown over the camera too: a link this version can't read is news whichever screen is up.
        .alert("Couldn't pair this computer", isPresented: Binding(get: { runtime.pairingLinkNeedsUpdate },
                                                                  set: { if !$0 { runtime.pairingLinkNeedsUpdate = false } })) {
            Button("OK") { runtime.pairingLinkNeedsUpdate = false }
        } message: { Text(CompanionPairingLink.needsUpdateMessage) }
        .fullScreenCover(isPresented: $scanning) {
            CompanionQRScannerView(onFound: { link in runtime.receiveInvitation(link, origin: .camera); scanning = false }, onCancel: { scanning = false })
        }
    }

    /// Nearby or typed address, then fingerprints and the PIN.
    private var manualPairing: some View {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 12) {
                        Image(systemName: "desktopcomputer.and.arrow.down").font(.largeTitle).foregroundStyle(Color.accentColor)
                        Text("Bring your computer along").font(.title2.weight(.semibold))
                        Text("Open Clubhouse on your computer, then go to Settings → Annex to find its address, identity, and pairing PIN.")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }.padding(.vertical, 12)
                }.listRowBackground(Color.clear)
                Section {
                    Button {
                        CompanionUIActions.record(.scanPairingCode, on: .pairing)
                        scanning = true
                    } label: {
                        Label("Scan the pairing code", systemImage: "qrcode.viewfinder").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glassProminent).companionProminentLabel().controlSize(.large)
                } footer: {
                    Text("Clubhouse shows the code in Settings → Annex. You can also scan it with the Camera app. Or pair manually below.")
                }
                .listRowBackground(Color.clear)
                Section("Nearby computers") {
                    if nearby.isEmpty {
                        Label(discoveryError == nil ? "Looking for computers on your network…" : "Nearby discovery is unavailable", systemImage: "antenna.radiowaves.left.and.right")
                            .font(.subheadline).foregroundStyle(.secondary)
                        if discoveryError != nil {
                            Text("Discovery may be blocked by Local Network access or by this network. Check iOS Settings, or enter the computer address and port below.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    if discoveryError != nil {
                        Button("Scan again") {
                            CompanionUIActions.record(.refresh, on: .pairing)
                            discovery.stop(); discovery.start()
                        }
                    }
                    Text("Nearby names are unverified. Tailscale peers and networks that block multicast may need manual entry.").font(.caption).foregroundStyle(.secondary)
                    ForEach(nearby) { host in
                        Button {
                            CompanionUIActions.record(.selectDesktop, on: .pairing)
                            address = host.endpoint.host
                            port = String(host.endpoint.port)
                            name = host.name
                            identity = host.identityFingerprintHint ?? ""
                            certificate = ""
                            verified = false
                            Task { await inspect() }
                        } label: {
                            HStack {
                                Label(host.name, systemImage: "desktopcomputer")
                                Spacer()
                                if address == host.endpoint.host { Image(systemName: "checkmark") }
                            }
                        }
                    }
                }
                Section("Computer address") {
                    TextField("IP address, computer name, or address:port", text: $address).textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL).focused($focused, equals: .address)
                    TextField("Port (unless included above)", text: $port).keyboardType(.numberPad)
                    TextField("Computer name on this device (optional)", text: $name)
                    Button {
                        CompanionUIActions.record(.inspectDesktop, on: .pairing)
                        Task { await inspect() }
                    } label: {
                        if isInspecting { ProgressView("Reading computer certificate…") }
                        else { Label("Inspect computer", systemImage: "checkmark.shield") }
                    }.disabled((try? AnnexEndpoint.manual(address: address, port: port)) == nil || isInspecting)
                }
                Section {
                    TextField("Computer identity fingerprint", text: $identity, axis: .vertical)
                        .font(.callout.monospaced()).textInputAutocapitalization(.never).autocorrectionDisabled()
                    TextField("TLS certificate fingerprint (SHA-256)", text: $certificate, axis: .vertical)
                        .font(.callout.monospaced()).textInputAutocapitalization(.never).autocorrectionDisabled()
                    Toggle("These fingerprints match my computer", isOn: Binding(get: { verified }, set: {
                        guard $0 != verified else { return }
                        CompanionUIActions.record(.trustDesktop, on: .pairing)
                        verified = $0
                    }))
                } header: { Text("Verify your computer") } footer: {
                    Text("Compare both fingerprints with the values shown on the computer. A network name alone does not prove its identity.")
                }
                Section {
                    CompanionDeviceNameField(preferences: runtime.preferences)
                } header: { Text("This device") } footer: { Text(CompanionDeviceNameField.footer) }
                Section {
                    SecureField("Pairing PIN", text: $pin).keyboardType(.numberPad).textContentType(.oneTimeCode).focused($focused, equals: .pin)
                    Toggle("Remember this computer", isOn: Binding(get: { remember }, set: {
                        guard $0 != remember else { return }
                        CompanionUIActions.record(.toggleRememberDesktop, on: .pairing)
                        remember = $0
                    }))
                } header: { Text("Connect") } footer: {
                    Text("Pairing lets this device control Clubhouse agents on your computer. " + (remember ? "Remembering saves access in this device's Keychain and keeps this device paired on your computer." : "This device keeps access in memory until the app closes. End the pairing in Computers & settings to revoke computer session trust; otherwise it remains until the computer disconnects or Annex stops."))
                }
                if let error { Section { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red) } }
            }
            .scrollDismissesKeyboard(.interactively)
            .disabled(isPairing)
            .navigationTitle("Pair a computer")
            .navigationBarTitleDisplayMode(.inline)
            .companionSheetChrome(kind: .editing, dismissDisabled: isPairing, onDismiss: {
                CompanionUIActions.record(.cancel, on: .pairing)
                dismiss()
            }, confirm: .init(title: "Pair",
                enabled: verified && (try? AnnexEndpoint.manual(address: address, port: port)) != nil && !identity.isEmpty && !certificate.isEmpty && !pin.isEmpty && !isPairing,
                busy: isPairing, busyLabel: "Pairing computer", action: {
                    CompanionUIActions.record(.pairDesktop, on: .pairing)
                    Task { await pair() }
                }))
            .interactiveDismissDisabled(isPairing)
            .onChange(of: address) { _, _ in verified = false }
            .onChange(of: port) { _, _ in verified = false }
            .onChange(of: identity) { _, _ in verified = false }
            .onChange(of: certificate) { _, _ in verified = false }
            .task {
                #if DEBUG
                if ProcessInfo.processInfo.environment["CLUBHOUSE_COMPANION_MANUAL_TEST"] == "1",
                   let json = ProcessInfo.processInfo.environment["CLUBHOUSE_COMPANION_TEST_INVITATION"],
                   let bytes = json.data(using: .utf8),
                   let fixture = try? JSONDecoder().decode(ManualFixture.self, from: bytes) {
                    // Explicit simulator fixture only: never restore real sessions,
                    // browse the LAN, auto-verify, or print the fixture PIN.
                    address = "\(fixture.host):\(fixture.port)"; identity = fixture.hostID
                    name = fixture.name ?? "Integration computer"; pin = fixture.pin
                    return
                }
                #endif
                discovery.start()
                for await state in discovery.states() {
                    if Task.isCancelled { break }
                    nearby = state.hosts
                    discoveryError = state.errorCode
                }
            }
            .onDisappear { discovery.stop() }
    }
    #if DEBUG
    private struct ManualFixture: Decodable { let host: String; let port: UInt16; let hostID: String; let name: String?; let pin: String }
    #endif
    private func inspect() async {
        let diagnostic = AnnexTelemetry.shared.begin(.manualAddress)
        defer { diagnostic.end() }
        let inspectedAddress = address
        let inspectedPort = port
        isInspecting = true; error = nil; verified = false
        defer { isInspecting = false }
        do {
            let endpoint = try AnnexEndpoint.manual(address: inspectedAddress, port: inspectedPort)
            let candidate = try await AnnexTrustProbe.inspect(endpoint: endpoint)
            guard address == inspectedAddress, self.port == inspectedPort else { return }
            let digits = Array(candidate.sha256.uppercased())
            certificate = stride(from: 0, to: digits.count, by: 2).map { String(digits[$0..<$0 + 2]) }.joined(separator: ":")
            focused = nil
        } catch { diagnostic.fail(error); self.error = CompanionLiveService.readableError(error) }
    }

    private func pair() async {
        guard verified else { return }
        isPairing = true; error = nil
        defer { isPairing = false }
        do {
            let endpoint = try AnnexEndpoint.manual(address: address, port: port)
            let host = try TrustedAnnexHost(endpoint: endpoint, verifiedHostID: identity.trimmingCharacters(in: .whitespacesAndNewlines),
                                           verifiedCertificatePin: AnnexCertificatePin(sha256: certificate.trimmingCharacters(in: .whitespacesAndNewlines)))
            try await runtime.pair(host: host, pin: pin, name: name, remember: remember)
            pin = ""; dismiss()
        } catch { self.error = CompanionLiveService.readableError(error) }
    }
}

/// This phone's name, which a desktop shows while the phone controls it. Starts as the system name.
struct CompanionDeviceNameField: View {
    @Bindable var preferences: CompanionPreferences
    @Environment(\.companionTelemetryScreen) private var screen
    static let footer = "Your computer shows this name while this device is in control."
    var body: some View {
        TextField(preferences.systemDeviceName, text: $preferences.deviceName)
            .onSubmit { CompanionUIActions.record(.renamePhone, on: screen) }
            .autocorrectionDisabled()
            .accessibilityLabel("This device's name")
            .accessibilityIdentifier("companion.deviceName")
    }
}
