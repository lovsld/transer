import XCTest
@testable import NotchDrop

/// S4 A2：读取失败与「文件不存在」分开（SettingsLoadState 三态，S3 已立）；
/// 本组补三件事——损坏时先备份再提示（检测即备份、按内容幂等）、
/// 提示要指向备份、保存失败必须显示且不得把设置应用进运行中的服务。
/// 全部走 A1 的 injectedURL，落在 /tmp 临时目录，不碰真实设置。
final class S4SettingsCorruptTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        try XCTSkipUnless(SettingsStore.url.path.hasPrefix("/tmp/"), "only in a fake home")
        root = URL(fileURLWithPath: "/tmp/notchdrop-s4a2-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        SettingsStore.injectedURL = root.appendingPathComponent("settings.json")
    }

    override func tearDownWithError() throws {
        SettingsStore.injectedURL = nil
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    private func backupNames(in dir: URL? = nil) -> [String] {
        let d = dir ?? SettingsStore.url.deletingLastPathComponent()
        let files = (try? FileManager.default.contentsOfDirectory(at: d,
                                                                  includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.lastPathComponent.hasPrefix("settings.json.corrupt-") }
                    .map { $0.lastPathComponent }.sorted()
    }

    /// 三态必须分开：不存在 = .absent，读得出来 = .ok，读不出来 = .corrupt。
    /// 损坏绝不能伪装成「用户选了默认值」，也不存在不能报损坏。
    func testLoadStateSeparatesAbsentOkCorrupt() throws {
        guard case .absent = SettingsStore.loadState() else {
            return XCTFail("missing file must be .absent")
        }
        let good = AppSettings()
        try SettingsStore.save(good)
        guard case .ok(let loaded) = SettingsStore.loadState() else {
            return XCTFail("healthy file must be .ok")
        }
        XCTAssertEqual(loaded.archive_cold_days, good.archive_cold_days)
        try #"{"archive_cold_days": " Ninety"}"#.write(to: SettingsStore.url,
                                                        atomically: true, encoding: .utf8)
        guard case .corrupt = SettingsStore.loadState() else {
            return XCTFail("undecodable file must be .corrupt, not .absent/.ok")
        }
    }

    /// 损坏时先备份再提示：检测路径（不等用户点保存）就留下逐字节备份；
    /// 已有同内容备份时直接返回它、不再新建——备份文件名精确到秒，
    /// 同秒重复会互相覆盖，所以去重必须靠内容比对，测试也必须用
    /// 固定旧时间名的预置备份才测得出这一点。
    func testCorruptDetectionBacksUpOnceAndNoticeNamesIt() throws {
        let broken = #"{"trash_retention_days": "not-a-number"}"#
        // 场景 A：无备份 → 新建一份，逐字节等于原文件。
        try broken.write(to: SettingsStore.url, atomically: true, encoding: .utf8)
        guard case .corrupt(let reason) = SettingsStore.loadState() else {
            return XCTFail("the fixture must be corrupt")
        }
        let first = SettingsStore.backupCorruptIfNeeded()
        XCTAssertNotNil(first, "detection must back the corrupt file up before the notice")
        XCTAssertEqual(try Data(contentsOf: first!), Data(broken.utf8),
                       "the backup must be byte-exact")
        let notice = Strings.settingsCorrupt(reason, backupName: first?.lastPathComponent)
        XCTAssertTrue(notice.contains(first!.lastPathComponent),
                      "the notice must point at the backup so the user can restore")
        // 场景 B：已有一份同内容的旧备份（固定旧时间名）→ 返回它、不新建。
        let dir2 = root.appendingPathComponent("case-b")
        try FileManager.default.createDirectory(at: dir2, withIntermediateDirectories: true)
        SettingsStore.injectedURL = dir2.appendingPathComponent("settings.json")
        try broken.write(to: SettingsStore.url, atomically: true, encoding: .utf8)
        let pre = dir2.appendingPathComponent("settings.json.corrupt-2000-01-01-000000.bak")
        try broken.write(to: pre, atomically: true, encoding: .utf8)
        let got = SettingsStore.backupCorruptIfNeeded()
        XCTAssertEqual(got?.standardizedFileURL, pre.standardizedFileURL,
                       "an identical backup must be reused, not replaced")
        XCTAssertEqual(backupNames(in: dir2).count, 1,
                       "repeated detection must not pile up backups")
    }

    /// 检测备份与保存备份去重：先检测（旧备份已存在）后备盘，
    /// 同内容只留一份；旧写法（save 内联备份、不看已有）会多留一份
    /// 当前时间名的新备份。
    func testSaveAfterDetectionDoesNotDuplicateBackup() throws {
        let broken = #"{"summarize": "yes"}"#
        let dir = SettingsStore.url.deletingLastPathComponent()
        try broken.write(to: SettingsStore.url, atomically: true, encoding: .utf8)
        let pre = dir.appendingPathComponent("settings.json.corrupt-2000-01-01-000000.bak")
        try broken.write(to: pre, atomically: true, encoding: .utf8)   // 模拟检测时已备份
        try SettingsStore.save(AppSettings())   // 用户点了保存，用默认值覆盖损坏文件
        XCTAssertEqual(backupNames(in: dir), [pre.lastPathComponent],
                       "detection backup + save backup must dedup to one")
        XCTAssertNoThrow(try JSONDecoder().decode(AppSettings.self,
                                                  from: Data(contentsOf: SettingsStore.url)))
    }

    /// 保存失败要显示，且不得应用：旧写法 `try? save` 吞错、照样显示
    /// 「已保存」、还把（损坏文件读出的）默认值推进运行中的服务。
    func testSaveFailureIsReportedAndNotApplied() throws {
        // 让保存必然失败：目标路径的父目录是个普通文件，建目录必抛。
        let blocker = root.appendingPathComponent("blocker")
        try Data("x".utf8).write(to: blocker)
        SettingsStore.injectedURL = blocker.appendingPathComponent("settings.json")
        var applied = 0
        let text = SettingsSave.attempt(AppSettings()) { _ in applied += 1 }
        XCTAssertTrue(text.contains("保存失败"),
                      "a failed save must be shown, not swallowed: \(text)")
        XCTAssertEqual(applied, 0, "a failed save must not reach the running services")
        // 对照：同一函数在健康路径上显示成功并应用一次。
        SettingsStore.injectedURL = root.appendingPathComponent("settings.json")
        let ok = SettingsSave.attempt(AppSettings()) { _ in applied += 1 }
        XCTAssertTrue(ok.contains("已保存"), "healthy save must report success: \(ok)")
        XCTAssertEqual(applied, 1)
    }
}