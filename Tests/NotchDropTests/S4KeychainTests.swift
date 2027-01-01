import XCTest
@testable import NotchDrop

/// S4 A3：密钥改用更新而不是先删后加、检查返回值、支持清除密钥。
/// 安全规则：服务名必须可注入——全部测试用独立测试服务名，tearDown
/// 清掉自建条目，绝不读写 io.lovsld.notchdrop。
/// 注：SecItem* 的失败分支（钥匙串上锁/无会话）无法在测试里注入，
/// 「更新失败时旧值仍在」属结构性保证，记入交接文件「未验证」。
final class S4KeychainTests: XCTestCase {
    override func setUpWithError() throws {
        Keychain.injectedService = "io.lovsld.notchdrop.s4tests-\(UUID().uuidString)"
        // 钥匙串可能不可用（上锁/无会话）——探测一次，不行就整体跳过。
        guard Keychain.set("probe", account: "probe") else {
            throw XCTSkip("keychain unavailable in this environment")
        }
        Keychain.delete("probe")
    }

    override func tearDownWithError() throws {
        for acct in ["roundtrip", "update", "clear", "setorclear"] { Keychain.delete(acct) }
        Keychain.injectedService = nil
    }

    /// 写入 → 读回，且 set/delete 的返回值表示成败（旧代码两个返回值
    /// 都丢弃，调用方无从知道失败）。
    func testSetGetRoundTripReturnsSuccess() throws {
        XCTAssertTrue(Keychain.set("sk-test-1", account: "roundtrip"))
        XCTAssertEqual(Keychain.get("roundtrip"), "sk-test-1")
    }

    /// 已存在时走更新而不是先删后加：两次 set 之后读回第二个值，
    /// 且条目仍可读（更新路径没有把条目弄丢）。
    func testSetTwiceUpdatesInPlace() throws {
        XCTAssertTrue(Keychain.set("v1", account: "update"))
        XCTAssertTrue(Keychain.set("v2", account: "update"))
        XCTAssertEqual(Keychain.get("update"), "v2")
    }

    /// 清除密钥：delete 之后读不到；再删一次不是错误（幂等）。
    func testDeleteClearsAndIsIdempotent() throws {
        XCTAssertTrue(Keychain.set("x", account: "clear"))
        XCTAssertTrue(Keychain.delete("clear"))
        XCTAssertNil(Keychain.get("clear"))
        XCTAssertTrue(Keychain.delete("clear"), "deleting a missing key must not error")
    }

    /// 空值 = 清除。旧接线「字段非空才 set」意味着用户清空密钥字段后
    /// 旧密钥仍然留在钥匙串里——这里把「清空字段 → 旧密钥被清除」钉死。
    func testSetOrClearEmptyValueRemovesStoredKey() throws {
        XCTAssertTrue(Keychain.setOrClear("keep-me", account: "setorclear"))
        XCTAssertEqual(Keychain.get("setorclear"), "keep-me")
        XCTAssertTrue(Keychain.setOrClear("", account: "setorclear"),
                      "clearing must report success")
        XCTAssertNil(Keychain.get("setorclear"),
                     "an empty field must clear the stored key, not keep the old one")
        XCTAssertTrue(Keychain.setOrClear("back", account: "setorclear"))
        XCTAssertEqual(Keychain.get("setorclear"), "back")
    }
}