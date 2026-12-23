import Foundation
import Testing
import ClubhouseTransport

@Suite struct HexTests {
    @Test func everyByteReadsAsTwoLowercaseDigits() {
        let bytes = Array(UInt8.min ... .max)
        #expect(bytes.lowercaseHex == bytes.map { String(format: "%02x", $0) }.joined())
        #expect([UInt8]().lowercaseHex.isEmpty)
        #expect(Data([0, 0x0a, 0xff]).lowercaseHex == "000aff")
    }
}
