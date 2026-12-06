/// Fixed interface vocabulary only; never rewrites a saved alias or a computer's name.
enum CompanionDeviceKind: Sendable {
    case phone, tablet, other
    var sectionTitle: String {
        switch self {
        case .phone: "This iPhone"
        case .tablet: "This iPad"
        case .other: "This device"
        }
    }
}
