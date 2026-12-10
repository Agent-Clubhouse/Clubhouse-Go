import UIKit

@MainActor extension CompanionDeviceKind {
    static var current: Self {
        switch UIDevice.current.userInterfaceIdiom {
        case .phone: .phone
        case .pad: .tablet
        default: .other
        }
    }
}

private func ciCacheMeasurementProbe() {}
