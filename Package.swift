// swift-tools-version: 6.2
import PackageDescription
import Foundation

// CI supplies an exact-head, hash-verified passing Linux receipt before enabling
// this mode. Local/default runs still execute every test. No product source moves.
let linuxScopeURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .appendingPathComponent("scripts/ci/linux/scope.json")
let linuxScope = (try? Data(contentsOf: linuxScopeURL)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
let linuxCoveredTests = ProcessInfo.processInfo.environment["GO_CI_MAC_REMAINDER"] == "1"
    ? (linuxScope?["tests"] as? [String] ?? []).map { URL(fileURLWithPath: $0).lastPathComponent } : []


let package = Package(
    name: "ClubhouseTransport",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [.library(name: "ClubhouseTransport", targets: ["ClubhouseTransport"])],
    dependencies: [
        .package(url: "https://github.com/open-telemetry/opentelemetry-swift-core.git", exact: "2.6.0"),
        // cmark-gfm block parsing (tables, task lists) for agent replies; see CompanionMarkdown.swift.
        .package(url: "https://github.com/swiftlang/swift-markdown.git", exact: "0.9.0")
    ],
    targets: [
        .target(name: "ClubhouseTransport", dependencies: [.product(name: "OpenTelemetryApi", package: "opentelemetry-swift-core"), .product(name: "OpenTelemetrySdk", package: "opentelemetry-swift-core")], path: "Annex/Annex/Transport"),
        .target(name: "CompanionDomain", dependencies: ["ClubhouseTransport", .product(name: "Markdown", package: "swift-markdown")], path: "Annex/Annex/Companion", exclude: ["Views"], sources: ["Domain", "Adapters"]),
        .testTarget(name: "CompanionDomainTests", dependencies: ["CompanionDomain", "ClubhouseTransport"], path: "Tests/CompanionDomainTests", exclude: linuxCoveredTests),
        .testTarget(name: "ClubhouseTransportTests", dependencies: ["ClubhouseTransport"], path: "Tests/ClubhouseTransportTests", resources: [.copy("Fixtures")])
    ]
)
