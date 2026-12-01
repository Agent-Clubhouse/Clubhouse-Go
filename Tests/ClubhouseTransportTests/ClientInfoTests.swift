import Testing
@testable import ClubhouseTransport

@Test func clientInfoValidValuesAndPlatforms() {
    #expect(AnnexClientInfo.header(version: "2.0.0+beta-1", build: "125_test", isPad: false) ==
            "app=clubhouse-go; version=2.0.0+beta-1; build=125_test; platform=ios; protocol=1")
    #expect(AnnexClientInfo.header(version: "2", build: nil, isPad: true) ==
            "app=clubhouse-go; version=2; platform=ipados; protocol=1")
}

@Test func clientInfoDropsInvalidAndMissingFields() {
    for invalid in ["", "a b", "a;b", "a=b", "é", "a\r\nb", String(repeating: "a", count: 65)] {
        #expect(AnnexClientInfo.header(version: invalid, build: invalid, isPad: false) ==
                "app=clubhouse-go; platform=ios; protocol=1")
    }
    #expect(AnnexClientInfo.header(version: nil, build: nil, isPad: false, protocolVersion: 0) ==
            "app=clubhouse-go; platform=ios")
    let longest = AnnexClientInfo.header(version: String(repeating: "a", count: 64), build: String(repeating: "b", count: 64), isPad: true, protocolVersion: 1000)
    #expect(longest.contains("version="))
    #expect(longest.utf8.count <= 512)
}
