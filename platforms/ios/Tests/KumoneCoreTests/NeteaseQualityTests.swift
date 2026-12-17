import XCTest
@testable import KumoneCore

final class NeteaseQualityTests: XCTestCase {
    func testNeteaseEchoedLevelWithoutConcreteMetadataIsNotClaimedAsMaster() {
        let json = """
        {
          "id": 1,
          "url": "https://example.com/track",
          "br": 0,
          "size": 0,
          "level": "jymaster",
          "fee": 0,
          "time": 180000
        }
        """.data(using: .utf8)!
        let data = try! JSONDecoder().decode(SongURLData.self, from: json)

        XCTAssertNil(NeteaseAPI.officialQuality(for: data))
    }
}
