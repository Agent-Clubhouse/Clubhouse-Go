// swift-tools-version: 6.2
import PackageDescription
import Foundation

// Test-only override lets the same consumer checks run against an immutable pre-upgrade SDK copy.
let sdk = ProcessInfo.processInfo.environment["FRAMEBRIAR_ADOPTION_SDK"] ?? "../../Vendor/Framebriar"
let package = Package(name: "FramebriarAdoption", platforms: [.macOS(.v14)],
    dependencies: [.package(name: "Framebriar", path: sdk)],
    targets: [.testTarget(name: "AdoptionTests", dependencies: [.product(name: "Framebriar", package: "Framebriar")], resources: [.copy("Fixtures")])])
