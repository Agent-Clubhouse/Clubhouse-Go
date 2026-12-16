import SwiftUI
import UIKit

/// The framework reads the protected, sanitized file after an explicit Share tap.
/// Completion (including cancel) releases the single app-owned artifact lease.
struct CompanionDiagnosticsShareView: UIViewControllerRepresentable {
    let file: URL
    let completed: @MainActor () -> Void
    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [file], applicationActivities: nil)
        controller.view.accessibilityIdentifier = "diagnostics-performance-native-share"
        controller.completionWithItemsHandler = { _, _, _, _ in Task { @MainActor in completed() } }
        return controller
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
    static func dismantleUIViewController(_ controller: UIActivityViewController, coordinator: ()) {
        controller.completionWithItemsHandler = nil
        controller.activityItemsConfiguration = nil
    }
}
