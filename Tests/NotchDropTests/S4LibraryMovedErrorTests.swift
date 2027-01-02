import XCTest
@testable import NotchDrop

/// S4 A10：应用运行时知识库被移走，拖入失败的报错不再是
/// `WriteError error 0`（Swift 枚举转 NSError 的默认描述），而是可读文字，
/// 并带上原位置路径。三层都钉住：
///   A. 错误本身可读（LocalizedError）；
///   B. 真实触发路径——记过名的库根消失后 writeNew 抛出的错误可读；
///   C. 用户可见路径——Queue 的 finishWrite 把该错误显示为 .failure 文字。
/// 假引擎照抄 S2 的替身写法；全部走临时目录，不碰真实知识库与设置。
final class S4LibraryMovedErrorTests: XCTestCase {
    private var root: URL!
    private var queue: Queue?
    private var savedEngineDir: String?

    /// 与 QueueTests/S2Round2Tests 同款的假引擎替身：ping→pong，convert→result。
    static let script = """
    import json, os, sys
    root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    log = open(os.path.join(root, "converts"), "a")
    def out(o):
        sys.stdout.write(json.dumps(o) + "\\n"); sys.stdout.flush()
    while True:
        line = sys.stdin.readline()
        if not line: break
        m = json.loads(line)
        if m["kind"] == "ping":
            out({"kind": "pong", "id": 0})
        if m["kind"] == "convert":
            with open(os.path.join(root, "converts"), "a") as f:
                f.write(str(m["id"]) + "\\n")
            out({"kind": "result", "id": m["id"], "text": "ok"})
    """

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: "/tmp/notchdrop-s4a10-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("notch_engine"),
                                                withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".venv/bin"),
                                                withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent(".venv/bin/python"),
            withDestinationURL: URL(fileURLWithPath: "/opt/homebrew/bin/python3"))
        try Self.script.write(to: root.appendingPathComponent("notch_engine/server.py"),
                              atomically: true, encoding: .utf8)
        savedEngineDir = ProcessInfo.processInfo.environment["NOTCH_ENGINE_DIR"]
        setenv("NOTCH_ENGINE_DIR", root.path, 1)
        SettingsStore.injectedURL = root.appendingPathComponent("settings.json")
        Keychain.injectedService = "io.lovsld.notchdrop.s4a10-\(UUID().uuidString)"
    }

    override func tearDown() {
        queue?.shutdown()
        queue = nil
        if let savedEngineDir { setenv("NOTCH_ENGINE_DIR", savedEngineDir, 1) }
        SettingsStore.injectedURL = nil
        Keychain.injectedService = nil
        try? FileManager.default.removeItem(at: root)
    }

    /// 报错文字必须可读：说明库被移走、带上原位置；不得是 NSError 默认描述。
    private func assertReadable(_ desc: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(desc.contains("error 0"), "不得是默认 NSError 描述：\(desc)", file: file, line: line)
        XCTAssertTrue(desc.contains("知识库") || desc.lowercased().contains("librar"),
                      "必须说明知识库被移走：\(desc)", file: file, line: line)
    }

    // MARK: A. 错误本身可读

    func testLibraryMovedErrorDescriptionIsReadable() {
        let libRoot = URL(fileURLWithPath: "/tmp/notchdrop-s4a10-somewhere/library")
        let error = LibraryStore.WriteError.libraryMoved(libRoot)
        let desc = (error as NSError).localizedDescription
        assertReadable(desc)
        XCTAssertTrue(desc.contains(libRoot.path), "必须带上原位置路径：\(desc)")
    }

    // MARK: B. 真实触发路径

    func testWriteNewOnMovedLibraryThrowsReadableError() throws {
        let libRoot = root.appendingPathComponent("library")
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)
        LibraryRegistry.remember(libRoot.path)
        let store = LibraryStore(root: libRoot)
        // 库被整体移走（记过名的根消失）——S3 的 ensureOneDir 拒绝重建。
        try FileManager.default.removeItem(at: libRoot)
        XCTAssertThrowsError(
            try store.writeNew(id: "01S4A10TEST", title: "t", sourceType: "file",
                               source: "/tmp/x.txt", body: Data("hi".utf8))) { err in
                let desc = (err as NSError).localizedDescription
                self.assertReadable(desc)
                XCTAssertTrue(desc.contains(libRoot.path), "必须带上原位置路径：\(desc)")
            }
    }

    // MARK: C. 用户可见路径（Queue → 失败列表文字）

    func testDroppedFileFailureShowsReadableText() throws {
        let q = Queue(engineLogURL: root.appendingPathComponent("engine.log"))
        queue = q
        let movedRoot = root.appendingPathComponent("gone-library")
        // 运行中库被移走：在线路径的 writeNew 抛 libraryMoved，Queue 显示它。
        q.resultWriter = { _, _ in throw LibraryStore.WriteError.libraryMoved(movedRoot) }
        try q.start()
        q.enqueue(targets: ["/tmp/notchdrop-s4a10-none/f1.txt"])

        let deadline = Date().addingTimeInterval(25)
        while Date() < deadline && !(q.tasks.allSatisfy(\.finished)) {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertEqual(q.tasks.count, 1, "假引擎必须完成一次转换")
        guard case .failure(let text)? = q.tasks.first?.state else {
            return XCTFail("结果写入失败必须进失败列表，实际：\(String(describing: q.tasks.first?.state))")
        }
        assertReadable(text)
        XCTAssertTrue(text.contains(movedRoot.path), "必须带上原位置路径：\(text)")
    }
}