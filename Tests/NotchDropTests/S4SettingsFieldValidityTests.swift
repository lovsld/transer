import XCTest
import AppKit
@testable import NotchDrop

/// S4 A8：清理无效字段。
/// 1. transcribe.mode 默认统一 local；已存 cloud 但没填地址按 local 处理，
///    填了地址的不动。
/// 2. ask_vector_threshold / ask_bm25_threshold / search_min_cosine：设置里
///    写了就优先使用，没写才用标定值或默认值；「没写」与「写了默认值」可区分。
/// 3. output_dir 接到 file 模式输出目录：环境变量 > 设置 > 默认值。
/// 全部走注入口与独立临时目录，不读写真实设置、不访问外网。
final class S4SettingsFieldValidityTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = URL(fileURLWithPath: "/tmp/notchdrop-s4a8-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        SettingsStore.injectedURL = dir.appendingPathComponent("settings.json")
        Keychain.injectedService = "io.lovsld.notchdrop.s4a8-\(UUID().uuidString)"
    }

    override func tearDownWithError() throws {
        Keychain.injectedService = nil
        SettingsStore.injectedURL = nil
        try? FileManager.default.removeItem(at: dir)
    }

    private func writeSettings(_ json: String) throws {
        try json.write(to: SettingsStore.url, atomically: true, encoding: .utf8)
    }

    // MARK: 1. transcribe.mode

    func testTranscribeModeDefaultsToLocal() {
        XCTAssertEqual(AppSettings().transcribe.mode, "local",
                       "默认必须与「没有设置文件」一致：local（数据留在本机）")
    }

    func testSavedCloudWithoutAddressLoadsAsLocal() throws {
        try writeSettings(#"{"transcribe":{"mode":"cloud","base_url":""}}"#)
        XCTAssertEqual(SettingsStore.load().transcribe.mode, "local",
                       "cloud 但没填地址 → 按 local 处理")
        try writeSettings(#"{"transcribe":{"mode":"cloud","base_url":"   "}}"#)
        XCTAssertEqual(SettingsStore.load().transcribe.mode, "local",
                       "空白地址同样视为没填")
    }

    func testSavedCloudWithAddressIsKept() throws {
        try writeSettings(#"{"transcribe":{"mode":"cloud","base_url":"https://api.example"}}"#)
        XCTAssertEqual(SettingsStore.load().transcribe.mode, "cloud",
                       "填了地址的 cloud 不动")
    }

    func testSaveSelfHealsCloudWithoutAddress() throws {
        try writeSettings(#"{"transcribe":{"mode":"cloud","base_url":""}}"#)
        let s = SettingsStore.load()
        try SettingsStore.save(s)
        let data = try Data(contentsOf: SettingsStore.url)
        let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let t = obj?["transcribe"] as? [String: Any]
        XCTAssertEqual(t?["mode"] as? String, "local",
                       "下次保存把归一化结果写回文件（自愈）")
    }

    // MARK: 2. 三个阈值：没写 vs 写了

    func testUnwrittenThresholdsDecodeAsNil() throws {
        try writeSettings(#"{"summarize":true}"#)
        let s = SettingsStore.load()
        XCTAssertNil(s.ask_vector_threshold, "没写 = nil，不是默认值")
        XCTAssertNil(s.ask_bm25_threshold)
        XCTAssertNil(s.search_min_cosine)
        XCTAssertNil(AppSettings().ask_vector_threshold)
        XCTAssertNil(AppSettings().ask_bm25_threshold)
        XCTAssertNil(AppSettings().search_min_cosine)
    }

    func testExplicitDefaultValuedThresholdIsDistinguishable() throws {
        try writeSettings(#"{"ask_vector_threshold":0.35,"ask_bm25_threshold":0.8,"search_min_cosine":0.25}"#)
        let s = SettingsStore.load()
        XCTAssertNotNil(s.ask_vector_threshold, "写了默认值 ≠ 没写：必须非 nil")
        XCTAssertEqual(s.ask_vector_threshold, AppSettings.defaultAskVectorThreshold)
        XCTAssertEqual(s.ask_bm25_threshold, AppSettings.defaultAskBM25Threshold)
        XCTAssertEqual(s.search_min_cosine, AppSettings.defaultSearchMinCosine)
    }

    func testRoundTripKeepsWrittenAndAbsentKeysApart() throws {
        let enc = JSONEncoder()
        let bare = try enc.encode(AppSettings())
        let bareObj = try JSONSerialization.jsonObject(with: bare) as? [String: Any]
        XCTAssertNil(bareObj?["ask_vector_threshold"], "没写 → 编码后键缺席")
        XCTAssertNil(bareObj?["ask_bm25_threshold"])
        XCTAssertNil(bareObj?["search_min_cosine"])

        var s = AppSettings()
        s.ask_vector_threshold = 0.35
        let withVal = try enc.encode(s)
        let obj = try JSONSerialization.jsonObject(with: withVal) as? [String: Any]
        XCTAssertEqual(obj?["ask_vector_threshold"] as? Double, 0.35,
                       "写了默认值 → 编码后键存在")
    }

    func testThresholdResolutionPriority() throws {
        let store = CalibrationStore(url: dir.appendingPathComponent("calibration.json"))
        let model = "model-a"

        // 没写、没标定 → 内置默认值。
        let thBare = store.thresholds(for: model, settings: AppSettings())
        XCTAssertFalse(thBare.calibrated)
        XCTAssertEqual(thBare.searchMinCosine, AppSettings.defaultSearchMinCosine)
        XCTAssertEqual(thBare.askVectorThreshold, AppSettings.defaultAskVectorThreshold)
        XCTAssertEqual(thBare.askBM25Threshold, AppSettings.defaultAskBM25Threshold)

        // 没写、有标定记录 → 标定值。
        try store.save(.init(search_min_cosine: 0.11, ask_vector_threshold: 0.22,
                             ask_bm25_threshold: 0.33, calibrated: true), for: model)
        let thCal = store.thresholds(for: model, settings: AppSettings())
        XCTAssertTrue(thCal.calibrated)
        XCTAssertEqual(thCal.searchMinCosine, 0.11)
        XCTAssertEqual(thCal.askVectorThreshold, 0.22)
        XCTAssertEqual(thCal.askBM25Threshold, 0.33)

        // 写了 → 优先于标定值（逐字段）。
        var s = AppSettings()
        s.ask_vector_threshold = 0.99
        let thExplicit = store.thresholds(for: model, settings: s)
        XCTAssertTrue(thExplicit.calibrated, "calibrated 仍表示有测量记录")
        XCTAssertEqual(thExplicit.askVectorThreshold, 0.99, "设置里写了就优先使用")
        XCTAssertEqual(thExplicit.searchMinCosine, 0.11, "没写的字段仍用标定值")
        XCTAssertEqual(thExplicit.askBM25Threshold, 0.33)

        // 记录存在但 calibrated=false 且没写 → 默认值，不算标定。
        try store.save(.init(search_min_cosine: 0.11, ask_vector_threshold: 0.22,
                             ask_bm25_threshold: 0.33, calibrated: false), for: model)
        let thUncal = store.thresholds(for: model, settings: AppSettings())
        XCTAssertFalse(thUncal.calibrated)
        XCTAssertEqual(thUncal.searchMinCosine, AppSettings.defaultSearchMinCosine)
    }

    // MARK: 3. output_dir 优先级

    func testResolveFolderPriority() {
        let home = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("NotchDropOut").standardizedFileURL
        let envWin = Output.resolveFolder(env: "/tmp/s4/out", settingsDir: "/tmp/s4/settings-dir")
        XCTAssertEqual(envWin.standardizedFileURL.path, "/tmp/s4/out",
                       "环境变量最优先")
        let settingsWin = Output.resolveFolder(env: nil, settingsDir: "/tmp/s4/settings-dir")
        XCTAssertEqual(settingsWin.standardizedFileURL.path, "/tmp/s4/settings-dir",
                       "设置次之")
        XCTAssertEqual(Output.resolveFolder(env: "", settingsDir: "/tmp/s4/settings-dir")
            .standardizedFileURL.path, "/tmp/s4/settings-dir",
                       "空环境变量视为未设置")
        XCTAssertEqual(Output.resolveFolder(env: nil, settingsDir: "").standardizedFileURL, home,
                       "都没有 → 默认 ~/NotchDropOut")
        XCTAssertEqual(Output.resolveFolder(env: "", settingsDir: "").standardizedFileURL, home)
    }
}