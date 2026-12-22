/// Fixed interface vocabulary only; never rewrites a saved alias or a computer's name.
nonisolated enum CompanionDeviceKind: Sendable {
    case phone, tablet, other
    var sectionTitle: String {
        switch self {
        case .phone: "This iPhone"
        case .tablet: "This iPad"
        case .other: "This device"
        }
    }

    var displayName: String {
        switch self {
        case .phone: "iPhone"
        case .tablet: "iPad"
        case .other: "this device"
        }
    }

    var symbol: String {
        switch self {
        case .phone: "iphone"
        case .tablet: "ipad"
        case .other: "ipad.and.iphone"
        }
    }
}
