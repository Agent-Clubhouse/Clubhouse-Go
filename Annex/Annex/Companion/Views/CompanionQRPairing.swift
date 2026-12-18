import SwiftUI
import ClubhouseTransport
import AVFoundation
import Vision
import VisionKit

/// Full-screen camera that looks for the pairing code shown in the desktop's Annex settings.
struct CompanionQRScannerView: View {
    var onFound: (CompanionPairingLink) -> Void
    var onCancel: () -> Void
    @State private var access: AVAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .video)
    @State private var message: String?
    @Environment(\.companionPalette) private var palette

    var body: some View {
        let canScan = access == .authorized && DataScannerViewController.isSupported
        let waitingForPermission = access == .notDetermined && DataScannerViewController.isSupported
        ZStack {
            Color.black.ignoresSafeArea()
            if canScan {
                CompanionCodeScanner { handle($0) }.ignoresSafeArea()
            } else if waitingForPermission {
                ProgressView().tint(.white)
            }
            GlassEffectContainer(spacing: 4) {
                VStack(spacing: 16) {
                    HStack {
                        Spacer()
                        Button("Cancel", systemImage: "xmark") {
                            CompanionUIActions.record(.cancel, on: .pairing)
                            onCancel()
                        }
                        .labelStyle(.iconOnly).font(.title3).frame(width: 44, height: 44)
                        .foregroundStyle(.white)
                        .buttonStyle(.glass).buttonBorderShape(.circle)
                        .accessibilityIdentifier("qr-scanner-cancel")
                    }
                    if canScan || waitingForPermission {
                        Spacer()
                        if canScan {
                            VStack(spacing: 6) {
                                Text("Point at the code on your computer").font(.title3.bold())
                                Text(message ?? "In Clubhouse, open Settings → Annex.").font(.subheadline)
                            }
                            .foregroundStyle(Color(palette.label)).multilineTextAlignment(.center)
                            .padding(.horizontal, 20).padding(.vertical, 14)
                            .companionFloatingSurface()
                            .accessibilityIdentifier("qr-scanner-instructions")
                        }
                    } else {
                        ViewThatFits(in: .vertical) {
                            unavailableContent
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                            ScrollView {
                                unavailableContent
                                    .frame(maxWidth: .infinity)
                            }
                            .scrollBounceBehavior(.basedOnSize)
                        }
                    }
                    Button("Pair manually") {
                        CompanionUIActions.record(.enterPairingAddress, on: .pairing)
                        onCancel()
                    }
                    .foregroundStyle(.white)
                    .buttonStyle(.glass).controlSize(.large)
                    .accessibilityIdentifier("qr-scanner-pair-manually")
                }
                .padding(20)
            }
        }
        .environment(\.colorScheme, .dark)
        .task {
            // A device that can't scan has no use for the camera, so it isn't asked for.
            guard access == .notDetermined, DataScannerViewController.isSupported else { return }
            _ = await AVCaptureDevice.requestAccess(for: .video)
            access = AVCaptureDevice.authorizationStatus(for: .video)
        }
    }

    private var unavailableContent: some View {
        ContentUnavailableView {
            Label("Camera unavailable", systemImage: "camera")
        } description: {
            Text(DataScannerViewController.isSupported
                 ? "Allow camera access for Clubhouse Go in Settings, or pair manually."
                 : "This device can't scan codes. Pair manually instead.")
        } actions: {
            if DataScannerViewController.isSupported, let url = URL(string: UIApplication.openSettingsURLString) {
                Link("Open Settings", destination: url).buttonStyle(.glassProminent).companionProminentLabel()
            }
        }
        .foregroundStyle(.white)
        .accessibilityIdentifier("qr-scanner-unavailable")
    }

    private func handle(_ payload: String) {
        if let link = CompanionPairingLink(string: payload) { onFound(link) }
        else if CompanionPairingLink.needsNewerApp(string: payload) { message = CompanionPairingLink.needsUpdateMessage }
        else { message = "That isn't a Clubhouse pairing code. Use the one in Settings → Annex." }
    }
}

private struct CompanionCodeScanner: UIViewControllerRepresentable {
    var onCode: (String) -> Void

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])], qualityLevel: .balanced,
                                                recognizesMultipleItems: false, isHighFrameRateTrackingEnabled: false,
                                                isPinchToZoomEnabled: true, isGuidanceEnabled: true, isHighlightingEnabled: true)
        scanner.delegate = context.coordinator
        return scanner
    }

    func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {
        context.coordinator.onCode = onCode
        if !scanner.isScanning { try? scanner.startScanning() }
    }

    static func dismantleUIViewController(_ scanner: DataScannerViewController, coordinator: Coordinator) { scanner.stopScanning() }

    func makeCoordinator() -> Coordinator { Coordinator(onCode: onCode) }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        var onCode: (String) -> Void
        init(onCode: @escaping (String) -> Void) { self.onCode = onCode }
        func dataScanner(_ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
            for case .barcode(let code) in addedItems {
                if let payload = code.payloadStringValue { onCode(payload); return }
            }
        }
    }
}

/// Review the proposed desktop and the app-recorded invitation source before pairing.
struct CompanionInvitationView: View {
    let runtime: CompanionRuntime
    let invitation: CompanionPairingInvitation
    private var link: CompanionPairingLink { invitation.link }
    var onScanAgain: () -> Void
    var onCancel: () -> Void
    var onPaired: () -> Void
    @State private var remember: Bool
    @State private var pairingTask: Task<Void, Never>?
    @State private var isPairing = false
    @State private var error: String?
    @Environment(\.companionPalette) private var palette

    init(runtime: CompanionRuntime, invitation: CompanionPairingInvitation, onScanAgain: @escaping () -> Void, onCancel: @escaping () -> Void, onPaired: @escaping () -> Void) {
        self.runtime = runtime; self.invitation = invitation
        self.onScanAgain = onScanAgain; self.onCancel = onCancel; self.onPaired = onPaired
        _remember = State(initialValue: invitation.rememberByDefault)
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                Image(systemName: "laptopcomputer").font(.system(size: 38)).foregroundStyle(Color(palette.tint))
                    .frame(width: 76, height: 76).background(Color(palette.tintSoft), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                VStack(spacing: 4) {
                    Text(link.name ?? "Your computer").font(.title2.bold()).multilineTextAlignment(.center)
                    Text("\(link.hosts[0]) · port \(String(link.port))").font(.subheadline).foregroundStyle(Color(palette.secondaryLabel))
                }
                VStack(alignment: .leading, spacing: 10) {
                    Label(invitation.origin == .camera ? "Scanned pairing code" : "Unverified invitation", systemImage: "qrcode")
                        .font(.subheadline.weight(.semibold)).accessibilityIdentifier("invitation-origin")
                    Text(invitation.origin == .camera
                         ? "Continue only if you scanned this code from Clubhouse on the computer you intend to pair. A code alone doesn't verify who owns the computer."
                         : "Compare these fingerprints with Settings → Annex on the computer you intend to pair. The name and address in this invitation are unverified.")
                        .font(.caption)
                    Text("Identity").font(.caption).foregroundStyle(Color(palette.secondaryLabel))
                    Text(invitation.identityFingerprint).font(.caption.monospaced()).textSelection(.enabled).accessibilityIdentifier("invitation-identity")
                    Text("Certificate SHA-256").font(.caption).foregroundStyle(Color(palette.secondaryLabel))
                    Text(invitation.certificateFingerprint).font(.caption.monospaced()).textSelection(.enabled).accessibilityIdentifier("invitation-certificate")
                    if invitation.origin == .externalLink {
                        Toggle("I compared both fingerprints on my computer", isOn: Binding(get: { invitation.comparisonConfirmed }, set: {
                            runtime.compareInvitation(invitation.id, confirmed: $0)
                        })).accessibilityIdentifier("invitation-comparison")
                        Text("This is your confirmation to continue, not an independent identity check.").font(.caption)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16).background(Color(palette.card), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                VStack(alignment: .leading, spacing: 6) {
                    Text("This device").font(.caption).foregroundStyle(Color(palette.secondaryLabel))
                    CompanionDeviceNameField(preferences: runtime.preferences).font(.body)
                    Text(CompanionDeviceNameField.footer).font(.caption).foregroundStyle(Color(palette.secondaryLabel))
                }
                .padding(16).background(Color(palette.card), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                VStack(alignment: .leading, spacing: 6) {
                    Toggle("Remember this computer", isOn: Binding(get: { remember }, set: {
                        guard $0 != remember else { return }
                        CompanionUIActions.record(.toggleRememberDesktop, on: .pairing)
                        remember = $0
                    }))
                    .accessibilityIdentifier("invitation-remember")
                    Text(remember ? "Reconnects on its own next time." : "Pairing ends when you close the app.")
                        .font(.caption).foregroundStyle(Color(palette.secondaryLabel))
                }
                .padding(16).background(Color(palette.card), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                Text("Pairing lets this device control Clubhouse agents on this computer.")
                    .font(.caption).foregroundStyle(Color(palette.secondaryLabel)).frame(maxWidth: .infinity, alignment: .leading)
                if let error {
                    Label(error, systemImage: "exclamationmark.triangle").font(.subheadline).foregroundStyle(Color(palette.error))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                Button {
                    CompanionUIActions.record(.pairDesktop, on: .pairing)
                    pairingTask = Task { await pair() }
                } label: {
                    Group { if isPairing { ProgressView() } else { Text("Pair") } }.frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent).companionProminentLabel().controlSize(.large).disabled(isPairing || !invitation.canPair).accessibilityIdentifier("invitation-pair")
                Button("Cancel") {
                    pairingTask?.cancel(); runtime.cancelInvitation(invitation.id); onCancel()
                }.accessibilityIdentifier("invitation-cancel")
                Button("Scan again") {
                    CompanionUIActions.record(.scanPairingCode, on: .pairing)
                    onScanAgain()
                }.disabled(isPairing)
            }
            .padding(20)
        }
        .companionBackground()
        .navigationTitle("Confirm")
        .navigationBarTitleDisplayMode(.inline)
        .interactiveDismissDisabled(isPairing)
        .onDisappear {
            if runtime.pairingInvitation?.id == invitation.id { pairingTask?.cancel(); runtime.cancelInvitation(invitation.id) }
        }
    }

    private func pair() async {
        isPairing = true; error = nil
        defer { isPairing = false }
        do { try await runtime.pair(invitationID: invitation.id, remember: remember); if runtime.pairingInvitation == nil { onPaired() } }
        catch { self.error = CompanionLiveService.readableError(error) }
    }
}
