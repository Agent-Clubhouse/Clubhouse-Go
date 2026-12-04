#if DEBUG
import SwiftUI

struct CompanionHTMLFixtureGallery: View {
    private let acceptance = ["a-cdn-chart.html", "b-web-font-image.html", "c-inline-report.html", "d-agent-dashboard.html"]
    private let supplements = [
        "file-input-probe.html": "<h1>File access probe</h1><input type='file' aria-label='Choose file for probe'>",
        "interaction-probe.html": "<h1>Native interaction probe</h1><a href='https://navigation.html-preview-test.invalid/never-opened'>Blocked preview link</a><p>Text selection uses Source instead.</p>"
    ]
    var body: some View {
        NavigationStack {
            List {
                Section("Sample acceptance pages") { ForEach(acceptance, id: \.self) { link($0) } }
                Section("Native interaction probes") { ForEach(supplements.keys.sorted(), id: \.self) { link($0) } }
                Section("Isolated hostile fixtures") {
                    ForEach(CompanionHTMLFixtureSample.sources.keys.sorted().filter { !acceptance.contains($0) }, id: \.self) { link($0) }
                }
                NavigationLink("HTML remote permissions") { CompanionHTMLPermissionSettings() }
            }.navigationTitle("HTML fixture gallery")
        }
    }
    private func link(_ name: String) -> some View {
        NavigationLink(name) {
            CompanionHTMLFileView(content: .init(kind: "text", name: name, mimeType: "text/html", text: CompanionHTMLFixtureSample.sources[name] ?? supplements[name]),
                identity: .init(hostID: "fixture-host", pairingScope: "fixture-pairing", projectID: "fixture-project", desktopPath: "/fixtures/" + name))
                .padding().navigationTitle(name).navigationBarTitleDisplayMode(.inline)
        }
    }
}
#endif
