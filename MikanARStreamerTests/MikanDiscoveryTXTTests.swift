import XCTest

final class MikanDiscoveryTXTTests: XCTestCase {

    func testLowestPortFromUnsortedList() {
        XCTAssertEqual(MikanDiscoveryTXT.lowestBasePort(from: "27025,27015,27020"), 27015)
        XCTAssertEqual(MikanDiscoveryTXT.lowestBasePort(from: "27015"), 27015)
    }

    func testEmptyAndMissingValuesGiveNil() {
        XCTAssertNil(MikanDiscoveryTXT.lowestBasePort(from: ""))
        XCTAssertNil(MikanDiscoveryTXT.lowestBasePort(from: nil))
        XCTAssertNil(MikanDiscoveryTXT.lowestBasePort(from: " , ,"))
    }

    func testWebsocketPort() {
        XCTAssertEqual(MikanDiscoveryTXT.websocketPort(from: "8080"), 8080)
        XCTAssertEqual(MikanDiscoveryTXT.websocketPort(from: " 9090 "), 9090)
        XCTAssertNil(MikanDiscoveryTXT.websocketPort(from: nil))
        XCTAssertNil(MikanDiscoveryTXT.websocketPort(from: ""))
        XCTAssertNil(MikanDiscoveryTXT.websocketPort(from: "0"))
        XCTAssertNil(MikanDiscoveryTXT.websocketPort(from: "70000"))
        XCTAssertNil(MikanDiscoveryTXT.websocketPort(from: "abc"))
    }

    func testGarbageEntriesAreSkipped() {
        XCTAssertEqual(MikanDiscoveryTXT.lowestBasePort(from: "abc,,27020, 27018 ,0,70000,-5"), 27018)
        XCTAssertNil(MikanDiscoveryTXT.lowestBasePort(from: "abc,0,65536"))
    }
}
