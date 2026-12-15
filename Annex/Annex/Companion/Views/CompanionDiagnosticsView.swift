import SwiftUI
import ClubhouseTransport

/// Explicit capture, reviewed local export and separately consented collector export.
struct CompanionDiagnosticsView: View {
    private let store: CompanionStore?
    private let exporter: AnnexOTLPExporter?
    @State private var exportHealth: AnnexOTLPExporter.Health?
    init(exporter: AnnexOTLPExporter? = nil, store: CompanionStore? = nil) { self.exporter = exporter; self.store = store }
    @State private var settings = AnnexDiagnosticSettings.shared
    @State private var snapshot = AnnexTelemetry.shared.snapshot()
    @State private var callStarts = CompanionSystemCallReceiptLog.entries
    @State private var reviewedExport: String?
    @State private var exportError = false
    @State private var exportGeneration = 0
    var body: some View {
        List {
            Section {
                Picker("Capture", selection: Binding(get: { settings.mode }, set: {
                    if $0 != settings.mode { CompanionUIActions.record(.selectDiagnosticCapture, on: .connectionDiagnostics) }
                    settings.select($0); refresh(); reviewedExport = nil
                })) {
                    ForEach(AnnexDiagnosticCaptureMode.allCases, id: \.self) { mode in
                        Text(mode.label).tag(mode)
                    }
                }.accessibilityIdentifier("diagnostics.capture")
                Text("Off by default. This session stops on app restart; Always remembers collection on future launches. Both keep only bounded traces in memory. No messages, addresses, paths, credentials or screenshots. Off clears traces. Collection also sends random W3C trace IDs to your paired computer for correlation, never to a collector automatically.")
                    .font(.caption).foregroundStyle(.secondary)
                if AnnexTelemetry.shared.capturesForEnrollment {
                    Text("You're enrolled in developer feedback, so these diagnostics are also captured, with random trace IDs sent to your paired computer, and sent to the developer as telemetry, even with Capture off. Clearing enrollment in Settings stops it.")
                        .font(.caption).foregroundStyle(.secondary).accessibilityIdentifier("diagnostics.enrollment-capture")
                }
            }
            Section("Export") {
                Label(settings.remoteEnabled ? (settings.mode == .off ? "Collector paused (capture off)" : "Collector export enabled") : "Remote export disabled", systemImage: settings.remoteEnabled ? "network" : "network.slash")
                if let exportHealth {
                    Text("Collector accepted: \(exportHealth.delivered) · dropped: \(exportHealth.dropped) · latest result: \(exportHealth.failure.rawValue)")
                        .font(.caption)
                    Text("Acceptance does not prove downstream ingestion. Refresh to update; counts are process-local.").font(.caption).foregroundStyle(.secondary)
                }
                NavigationLink("Tracing destination") { CompanionTelemetryDestinationView() }
                Text("A tracing collector is separate from developer feedback. Collection alone does not enable sharing. You can also review a sanitized JSON snapshot before sharing it yourself.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Review diagnostic export") {
                    CompanionUIActions.record(.openDiagnosticExport, on: .connectionDiagnostics)
                    do {
                        reviewedExport = String(decoding: try AnnexTelemetry.shared.exportJSON(), as: UTF8.self)
                    } catch { exportError = true }
                }.disabled(snapshot.records.isEmpty)
                Button("Review local performance log") {
                    exportGeneration += 1
                    let generation = exportGeneration
                    Task {
                        if let store {
                            let records = CompanionPerformance.drain(store: store, lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled,
                                                                     thermal: ProcessInfo.processInfo.thermalState.rawValue)
                            try? await AnnexPerformanceLog.shared.append(records)
                        }
                        do {
                            let bytes = try await AnnexPerformanceLog.shared.export()
                            guard generation == exportGeneration else { return }
                            reviewedExport = String(decoding: bytes, as: UTF8.self)
                        } catch { if generation == exportGeneration { exportError = true } }
                    }
                }
                Text("Chat performance counts, sizes and stalls stay on this device in a rotating 1 MB log. No chat content or names. Review and share only when you choose; never sent as automatic telemetry.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Clear captured diagnostics", role: .destructive) {
                    CompanionUIActions.record(.clearDiagnostics, on: .connectionDiagnostics)
                    exportGeneration += 1; settings.clear(); reviewedExport = nil; refresh()
                    Task { do { try await CompanionPerformance.clearAll() } catch { exportError = true } }
                }
            }
            Section("Recent operations") {
                Text("\(snapshot.records.count) retained · \(snapshot.dropped) dropped at capacity")
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(snapshot.records.reversed()) { record in
                    DisclosureGroup {
                        Text("Trace \(record.traceID)").font(.caption.monospaced()).textSelection(.enabled)
                        Text("\(record.serviceName) · \(record.serviceInstanceID)").font(.caption.monospaced())
                        ForEach(record.identifiers.keys.sorted(), id: \.self) { key in
                            LabeledContent(key, value: record.identifiers[key] ?? "").font(.caption.monospaced())
                        }
                        ForEach(record.measurements.keys.sorted(), id: \.self) { key in
                            LabeledContent(key, value: String(format: "%.1f", record.measurements[key] ?? 0))
                        }
                        if !record.events.isEmpty { Text(record.events.joined(separator: ", ")).font(.caption) }
                    } label: {
                        VStack(alignment: .leading) {
                            Text(record.operation.rawValue)
                            Text("\(record.durationMs, specifier: "%.1f") ms · \(record.failure.rawValue)")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            // #1073: local only. Not part of the export above, the collector or developer feedback.
            Section {
                if callStarts.isEmpty {
                    Text("No voice call started since the app opened.").font(.caption).foregroundStyle(.secondary)
                }
                ForEach(callStarts.reversed(), id: \.attempt) { receipt in
                    Text(receipt.readout).font(.caption.monospaced()).textSelection(.enabled)
                        .accessibilityIdentifier("diagnostics.call-start.\(receipt.attempt)")
                }
            } header: {
                Text("Call start receipts")
            } footer: {
                Text("How each voice call's start went with the system call screen since the app opened. Only fixed steps, reasons and error codes. Kept on this device in memory, never exported or sent.")
            }
        }
        .navigationTitle("Diagnostics")
        .companionTelemetryScreen(.connectionDiagnostics)
        .toolbar {
            Button("Refresh", systemImage: "arrow.clockwise") {
                CompanionUIActions.record(.refresh, on: .connectionDiagnostics)
                refresh()
            }.companionToolbarSecondary()
        }
        .onAppear(perform: refresh)
        .sheet(isPresented: Binding(get: { reviewedExport != nil }, set: { if !$0 { reviewedExport = nil } })) {
            NavigationStack {
                ScrollView {
                    Text(reviewedExport ?? "").font(.caption.monospaced()).textSelection(.enabled).padding()
                        .accessibilityIdentifier("diagnostics-export-json")
                }
                    .navigationTitle("Review export")
                    .companionSheetChrome(kind: .readOnly, onDismiss: {
                        CompanionUIActions.record(.done, on: .diagnosticsExport)
                        reviewedExport = nil
                    })
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            if let reviewedExport { ShareLink(item: reviewedExport).companionToolbarSecondary() }
                        }
                    }
            }
        }
        .alert("Could not prepare bounded export", isPresented: $exportError) {
            Button("OK") { CompanionUIActions.record(.close, on: .connectionDiagnostics) }
        }
    }
    private func refresh() {
        snapshot = AnnexTelemetry.shared.snapshot()
        callStarts = CompanionSystemCallReceiptLog.entries
        Task { exportHealth = await exporter?.health() }
    }
}

struct CompanionTelemetryDestinationView: View {
    @State private var settings = AnnexDiagnosticSettings.shared
    @State private var address = ""
    @State private var error = false
    @State private var confirm = false
    var body: some View {
        Form {
            Section("Separate tracing backend") {
                Text("Use an existing HTTPS OTLP/HTTP JSON collector that forwards to your App Insights instance. An App Insights connection string is not an OTLP URL. This configuration is independent of developer feedback.")
                TextField("https://collector.example/v1/traces", text: $address)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                Button("Save destination without enabling") {
                    CompanionUIActions.record(.saveTelemetryDestination, on: .telemetryDestination)
                    do { try settings.configureDestination(address: address.trimmingCharacters(in: .whitespacesAndNewlines)); error = false }
                    catch { self.error = true }
                }
                Text("HTTPS and the complete /v1/traces route are required. No secrets in the URL. This route uses standard TLS trust, refuses redirects, and sends no authorization credentials. A collector requiring authentication needs a separately approved auth adapter.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let destination = settings.destination {
                Section("Reviewed destination") {
                    Text(destination.endpoint.absoluteString).font(.caption).textSelection(.enabled)
                    Text("Backend reference: \(destination.backendReference.uuidString.lowercased())").font(.caption.monospaced())
                    Button(settings.remoteEnabled ? "Disable collector export" : "Enable reviewed collector export") {
                        CompanionUIActions.record(.toggleCollectorExport, on: .telemetryDestination)
                        if settings.remoteEnabled { settings.setRemoteEnabled(false) } else { confirm = true }
                    }
                    Button("Remove destination", role: .destructive) {
                        CompanionUIActions.record(.removeTelemetryDestination, on: .telemetryDestination)
                        settings.removeDestination(); address = ""
                    }
                }
            }
            if error { Text("Enter an HTTPS traces endpoint without credentials, query parameters or fragments.").foregroundStyle(.red) }
        }
        .navigationTitle("Tracing destination")
        .onAppear { address = settings.destination?.endpoint.absoluteString ?? "" }
        .confirmationDialog("Send future sanitized traces to this collector?", isPresented: $confirm, titleVisibility: .visible) {
            Button("I verified this collector — enable export") {
                CompanionUIActions.record(.confirm, on: .telemetryDestination)
                settings.setRemoteEnabled(true)
            }
        } message: {
            Text("Confirm you control this destination and it accepts OTLP/HTTP JSON. Only traces collected after enabling are sent, while the app is active or finishing up as it moves to the background. Nothing from feedback enrollment is reused. Previously captured traces are excluded. Failed batches have bounded retries and may be dropped.")
        }
    }
}
