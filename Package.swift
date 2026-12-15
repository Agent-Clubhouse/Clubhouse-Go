// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "ClubhouseTransport",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [.library(name: "ClubhouseTransport", targets: ["ClubhouseTransport"]),
               .library(name: "AnnexTestSupport", targets: ["AnnexTestSupport"]),
               .executable(name: "clubhouse-diagnostics-export", targets: ["DiagnosticsExportTool"]),
               .executable(name: "diagnostics-storage-probe", targets: ["DiagnosticsStorageProbe"])],
    dependencies: [
        // Consumer adoption checks only; production keeps its existing local SDK dependency.
        .package(name: "Framebriar", path: "Vendor/Framebriar"),
        // cmark-gfm block parsing (tables, task lists) for agent replies; see CompanionMarkdown.swift.
        .package(url: "https://github.com/swiftlang/swift-markdown.git", exact: "0.9.0")
    ],
    targets: [
        .target(name: "ClubhouseTransport", path: "Annex/Annex/Transport"),
        .executableTarget(name: "DiagnosticsExportTool", dependencies: ["ClubhouseTransport"], path: "Tools/DiagnosticsExport"),
        .executableTarget(name: "DiagnosticsStorageProbe", dependencies: ["ClubhouseTransport"], path: "Tests/DiagnosticsStorageProbe"),
        .target(name: "CompanionDomain", dependencies: ["ClubhouseTransport", .product(name: "Markdown", package: "swift-markdown")], path: "Annex/Annex/Companion", exclude: ["Views"], sources: ["Domain", "Adapters"]),
        .target(name: "AnnexTestSupport", dependencies: ["ClubhouseTransport"], path: "Tests/ClubhouseTransportTests/Support"),
        .testTarget(name: "FramebriarAdoptionTests", dependencies: [.product(name: "Framebriar", package: "Framebriar")], path: "Tests/FramebriarAdoption/Tests/AdoptionTests", resources: [.copy("Fixtures")]),
        .testTarget(name: "CompanionDomainTests", dependencies: ["CompanionDomain", "ClubhouseTransport", "AnnexTestSupport"], path: "Tests/CompanionDomainTests"),
        .testTarget(name: "ClubhouseTransportTests", dependencies: ["ClubhouseTransport", "AnnexTestSupport", "DiagnosticsStorageProbe", "DiagnosticsExportTool"], path: "Tests/ClubhouseTransportTests", exclude: ["Support"], resources: [.copy("Fixtures")])
    ]
)
