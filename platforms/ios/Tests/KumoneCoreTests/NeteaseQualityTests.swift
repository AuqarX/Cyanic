import XCTest
@testable import KumoneCore

/// 阶段4 改写：内置官方音质判定随内置实现整删，
/// 音质档位改由插件契约字符串承载。
/// 本文件改测插件档位映射（PluginModelBridge 的
/// Quality 字符串 ↔ AudioQuality），覆盖原测试的
/// 核心断言语义：未声明的档位名不冒认高档。
final class PluginQualityTierTests: XCTestCase {
    func testPluginQualityNamesMapToCyanicTiers() {
        XCTAssertEqual(PluginModelBridge.cyanicQuality("standard"), .standard)
        XCTAssertEqual(PluginModelBridge.cyanicQuality("higher"), .higher)
        XCTAssertEqual(PluginModelBridge.cyanicQuality("exhigh"), .exhigh)
        XCTAssertEqual(PluginModelBridge.cyanicQuality("lossless"), .lossless)
        XCTAssertEqual(PluginModelBridge.cyanicQuality("hires"), .hires)
        XCTAssertEqual(PluginModelBridge.cyanicQuality("jyeffect"), .atmos)
        XCTAssertEqual(PluginModelBridge.cyanicQuality("sky"), .surround)
        XCTAssertEqual(PluginModelBridge.cyanicQuality("jymaster"), .master)
    }

    func testUndeclaredPluginQualityNameIsNotClaimedAsMaster() {
        // 插件回未声明的档位名时映射为 nil，不冒认
        // 母带档（原内置测试断言的插件单路对应物）。
        XCTAssertNil(PluginModelBridge.cyanicQuality("master"))
        XCTAssertNil(PluginModelBridge.cyanicQuality(""))
        XCTAssertNil(PluginModelBridge.cyanicQuality("unknown-tier"))
    }

    func testCyanicTiersMapToPluginQualityNames() {
        XCTAssertEqual(PluginModelBridge.pluginQuality(.standard), "standard")
        XCTAssertEqual(PluginModelBridge.pluginQuality(.higher), "higher")
        XCTAssertEqual(PluginModelBridge.pluginQuality(.exhigh), "exhigh")
        XCTAssertEqual(PluginModelBridge.pluginQuality(.lossless), "lossless")
        XCTAssertEqual(PluginModelBridge.pluginQuality(.hires), "hires")
        XCTAssertEqual(PluginModelBridge.pluginQuality(.atmos), "jyeffect")
        // Coda 契约只有 sky 一档承接杜比/环绕两档。
        XCTAssertEqual(PluginModelBridge.pluginQuality(.dolby), "sky")
        XCTAssertEqual(PluginModelBridge.pluginQuality(.surround), "sky")
        XCTAssertEqual(PluginModelBridge.pluginQuality(.master), "jymaster")
    }

    func testQualityMappingRoundTripsExceptDolby() {
        for quality in AudioQuality.allCases where quality != .dolby {
            XCTAssertEqual(
                PluginModelBridge.cyanicQuality(PluginModelBridge.pluginQuality(quality)),
                quality)
        }
        // 杜比经 sky 回映射为环绕（契约无独立杜比档），
        // 如实记录不对称，不冒认还原。
        XCTAssertEqual(
            PluginModelBridge.cyanicQuality(PluginModelBridge.pluginQuality(.dolby)),
            .surround)
    }
}
