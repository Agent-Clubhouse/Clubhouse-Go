import Testing
@testable import CompanionDomain

struct CompanionConnectionTests {
    @Test func everyConnectionHasOneLabelAndOnlyAnUnreachableComputerHasASymbol() {
        let cases: [(CompanionConnection, String, String?)] = [
            (.offline, "Offline", "wifi.slash"), (.failed("TLS recovery detail"), "Offline", "wifi.slash"),
            (.connecting, "Connecting", nil), (.reconnecting, "Reconnecting", nil),
            (.synchronizing, "Reconnecting", nil), (.connected, "Connected", nil)
        ]
        for (connection, label, symbol) in cases {
            #expect(connection.label == label && connection.symbol == symbol)
            #expect(connection.canOperate == (connection == .connected))
        }
        #expect(CompanionConnection.failed("TLS recovery detail").detail == "TLS recovery detail")
    }
}
