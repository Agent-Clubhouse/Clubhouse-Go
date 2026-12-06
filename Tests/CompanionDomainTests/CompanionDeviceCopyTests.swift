import Testing
@testable import CompanionDomain

@Suite struct CompanionDeviceCopyTests {
    @Test(arguments: [
        (CompanionDeviceKind.phone, "This iPhone"),
        (.tablet, "This iPad"),
        (.other, "This device")
    ])
    func settingsNamesTheActualDevice(kind: CompanionDeviceKind, expected: String) {
        #expect(kind.sectionTitle == expected)
    }
}
