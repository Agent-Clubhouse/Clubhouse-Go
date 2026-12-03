#if DEBUG
import SwiftUI

struct CompanionHTMLFixtureGallery: View {
    private let acceptance = ["a-cdn-chart.html", "b-web-font-image.html", "c-inline-report.html", "d-agent-dashboard.html"]
    var body: some View {
        NavigationStack {
            List {
                Section("Sample acceptance pages") { ForEach(acceptance, id: \.self) { link($0) } }
                Section("Isolated hostile fixtures") {
                    ForEach(CompanionHTMLFixtureSample.sources.keys.sorted().filter { !acceptance.contains($0) }, id: \.self) { link($0) }
                }
                NavigationLink("HTML remote permissions") { CompanionHTMLPermissionSettings() }
            }.navigationTitle("HTML fixture gallery")
        }
    }
    private func link(_ name: String) -> some View {
        NavigationLink(name) {
            CompanionHTMLFileView(content: .init(kind: "text", name: name, mimeType: "text/html", text: CompanionHTMLFixtureSample.sources[name]),
                identity: .init(hostID: "fixture-host", pairingScope: "fixture-pairing", projectID: "fixture-project", desktopPath: "/fixtures/" + name))
                .padding().navigationTitle(name).navigationBarTitleDisplayMode(.inline)
        }
    }
}
#endif
