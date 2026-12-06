/// Fixed interface vocabulary only; never rewrites a saved alias or a computer's name.
enum CompanionDeviceKind: Sendable {
    case phone, tablet, other
    var sectionTitle: String { "This device" }
}
