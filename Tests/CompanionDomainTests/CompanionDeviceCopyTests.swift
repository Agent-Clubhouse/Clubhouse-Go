import Testing
@testable import CompanionDomain

@Suite struct CompanionDeviceCopyTests {
    struct Case: Sendable {
        let kind: CompanionDeviceKind
        let sectionTitle: String
        let displayName: String
        let symbol: String
    }

    @Test(arguments: [
        Case(kind: .phone, sectionTitle: "This iPhone", displayName: "iPhone", symbol: "iphone"),
        Case(kind: .tablet, sectionTitle: "This iPad", displayName: "iPad", symbol: "ipad"),
        Case(kind: .other, sectionTitle: "This device", displayName: "this device", symbol: "ipad.and.iphone")
    ])
    func settingsNamesAndSymbolsMatchTheActualDevice(item: Case) {
        #expect(item.kind.sectionTitle == item.sectionTitle)
        #expect(item.kind.displayName == item.displayName)
        #expect(item.kind.symbol == item.symbol)
        #expect(CompanionVoiceRoute.receiver.label(for: item.kind) == item.displayName)
    }
}
