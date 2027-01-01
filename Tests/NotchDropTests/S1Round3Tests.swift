import XCTest
import Observation
@testable import NotchDrop

/// S1 第 3 轮 review 的参考测试。每条都用信号量卡住时序，不靠循环碰运气。
/// 在 124998a 上：标「现在会失败」的 3 条是待修问题，其余应当通过；
/// 把对应的旧缺陷放回去，其余各条会失败。
final class S1Round3Tests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: "/tmp/notchdrop-s1r3-\(UUID().uuidString)")
        // S3: ensureDirs() creates the six directories only on FIRST use — a
        // root that already exists takes the .missing branch and creates
        // nothing. Creating the root here and letting ensureDirs() populate it
        // is what a real first launch looks like.
        _ = try LibraryStore(root: root).ensureDirs()
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func waitUntil(_ cond: () -> Bool, _ message: String) {
        let deadline = Date().addingTimeInterval(10)
        while !cond(), Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        XCTAssertTrue(cond(), message)
    }

    private final class GateEmbed: ModelProvider {
        let capability = "embedding"; var baseURL = "stub"; var model: String
        var isConfigured: Bool { !model.isEmpty }
        let onEmbed: (() -> Void)?; let fails: Bool
        init(_ m: String, fails: Bool = false, onEmbed: (() -> Void)? = nil) {
            model = m; self.fails = fails; self.onEmbed = onEmbed
        }
        func chat(messages: [[String: Any]], maxTokens: Int,
                  completion: @escaping (Result<ChatReply, Error>) -> Void) {
            completion(.failure(GatewayError.notConfigured("chat")))
        }
        func embed(texts: [String], completion: @escaping (Result<[[Float]], Error>) -> Void) {
            let n = texts.count, hook = onEmbed, fails = self.fails
            DispatchQueue.global().async {
                hook?()
                if fails { completion(.failure(GatewayError.notConfigured("embedding"))); return }
                completion(.success((0..<n).map { _ in [1, 0, 0, 1] }))
            }
        }
        func testConnection(completion: @escaping (Result<String, Error>) -> Void) { completion(.success("")) }
    }

    private func embedSettings(_ m: String) -> AppSettings {
        var s = AppSettings(); s.library_dir = root.path
        s.embedding.model = m; s.embedding.base_url = m.isEmpty ? "" : "http://a.test/v1"
        return s
    }

    /// 3a: while another thread is inside db.critical the matrix must not switch.
    func testReloadMatrixWaitsForCritical() throws {
        let services = try AppServices(settings: embedSettings("m1"))
        let inside = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let g = DispatchGroup()
        g.enter()
        DispatchQueue.global().async {
            services.index.db.critical { inside.signal(); release.wait() }
            g.leave()
        }
        inside.wait()
        g.enter()
        DispatchQueue.global().async { services.reloadMatrix(model: "m2"); g.leave() }
        Thread.sleep(forTimeInterval: 0.2)
        let during = services.vectors.currentModel
        release.signal(); g.wait()
        XCTAssertEqual(during, "m1", "the switch must wait for db.critical")
        XCTAssertEqual(services.vectors.currentModel, "m2")
    }

    /// 3c: settings updated while a provider is being built must win.
    func testProviderBuildNeverInstallsStaleConfig() throws {
        let gw = ModelGateway(settings: embedSettings("m1"))
        let building = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        var first = true
        gw.providerFactory = { _, st in
            if first { first = false; building.signal(); release.wait() }
            return GateEmbed(st.model)
        }
        let g = DispatchGroup()
        g.enter(); DispatchQueue.global().async { _ = gw.provider("embedding"); g.leave() }
        building.wait()
        g.enter(); DispatchQueue.global().async { gw.updateSettings(self.embedSettings("m2")); g.leave() }
        Thread.sleep(forTimeInterval: 0.2)
        release.signal(); g.wait()
        XCTAssertEqual(gw.provider("embedding").model, "m2")
    }

    /// 3d: the matrix switches while the query embedding is in flight.
    func testSearchDropsVectorSideAfterSwitch() throws {
        let services = try AppServices(settings: embedSettings("m1"))
        services.gateway.setProvider(GateEmbed("m1"))
        try services.lib.writeNew(id: "d1", title: "t", sourceType: "file", source: "/s/1", body: Data("天文".utf8))
        try services.indexer!.sweepInbox()
        XCTAssertEqual(services.indexer!.run().processed, 1)
        XCTAssertEqual(services.search.search(query: "苹果", limit: 5, offset: 0).hits.count, 1, "precondition: vector-only hit")
        try services.index.db.stmt("INSERT OR REPLACE INTO vectors(chunk_id,model,vec) SELECT chunk_id,'m2',vec FROM vectors WHERE model='m1'").run()
        services.gateway.setProvider(GateEmbed("m1", onEmbed: { services.reloadMatrix(model: "m2") }))
        try services.index.db.stmt("INSERT INTO chunks(doc_id,ordinal,text,dim) VALUES('d1',99,'x',0)").run()
        let cid = services.index.db.lastInsertRowId
        try services.index.db.stmt("INSERT OR REPLACE INTO vectors(chunk_id,model,vec) VALUES(?,?,?)")
            .bind(1, cid).bind(2, "m1").bind(3, EmbeddingCache.encode([1, 0, 0, 1])).run()
        let r = services.search.search(query: "香蕉", limit: 5, offset: 0)
        XCTAssertEqual(services.vectors.currentModel, "m2")
        XCTAssertEqual(services.vectors.stats().loaded, 1)
        XCTAssertTrue(r.hits.isEmpty, "an m1 query vector must not score m2 rows")
    }

    /// 8 + 3b: the model switches while a document is being embedded.
    func testModelSwitchMidDocument() throws {
        let services = try AppServices(settings: embedSettings("m1"))
        var switched = false
        services.gateway.providerFactory = { cap, st in
            if cap != "embedding" { return OpenAICompatibleProvider(capability: cap, settings: st) }
            return GateEmbed(st.model, onEmbed: st.model != "m1" ? nil : {
                if !switched { switched = true; services.applySettings(self.embedSettings("m2")) } })
        }
        services.gateway.updateSettings(embedSettings("m1"))
        try services.lib.writeNew(id: "d1", title: "t", sourceType: "file", source: "/s/1", body: Data("天文".utf8))
        try services.indexer!.sweepInbox()
        let r = services.indexer!.run()
        XCTAssertEqual(r.processed, 0, "the stale-model run is retried, not marked done")
        XCTAssertEqual(services.vectors.currentModel, "m2")
        var n = -1
        _ = try services.index.db.stmt("SELECT COUNT(*) FROM vectors WHERE model='m2'").each { n = $0.int(0) }
        XCTAssertEqual(services.vectors.stats().loaded, n, "no m1 vector may sit in the m2 matrix")
    }

    /// 必改 2（现在会失败）: embedding cleared mid-embed, same model entered again.
    func testClearThenReenterSameModel() throws {
        let services = try AppServices(settings: embedSettings("m1"))
        var armed = false
        services.gateway.providerFactory = { cap, st in
            if cap != "embedding" { return OpenAICompatibleProvider(capability: cap, settings: st) }
            return GateEmbed(st.model, onEmbed: {
                if armed { armed = false; services.applySettings(self.embedSettings("")) } })
        }
        services.gateway.updateSettings(embedSettings("m1"))
        for i in 0..<5 { try services.lib.writeNew(id: "a\(i)", title: "t\(i)", sourceType: "file", source: "/s/\(i)", body: Data("内容 \(i)".utf8)) }
        try services.indexer!.sweepInbox()
        XCTAssertEqual(services.indexer!.run().processed, 5)
        XCTAssertEqual(services.vectors.stats().loaded, 5)
        armed = true
        try services.lib.writeNew(id: "b", title: "b", sourceType: "file", source: "/s/b", body: Data("在途 文档".utf8))
        try services.indexer!.sweepInbox(); _ = services.indexer!.run()
        services.applySettings(embedSettings("m1"))
        var n = -1
        _ = try services.index.db.stmt("SELECT COUNT(*) FROM vectors WHERE model='m1'").each { n = $0.int(0) }
        XCTAssertEqual(services.vectors.stats().loaded, n)
    }

    /// 1: nobody but the closure owns the store.
    func testOfflineWriterOwnsItsStore() throws {
        try LibraryStore(root: root).ensureDirs()
        let writer = NotchController.offlineResultWriter(lib: LibraryStore(root: root), outputMode: "library")
        XCTAssertTrue(FileManager.default.fileExists(atPath: try writer("/src/note.md", "内容")))
    }

    /// 2: the banner through the UNTOUCHED production wiring.
    func testBannerThroughProductionWiring() throws {
        let services = try AppServices(settings: embedSettings(""))
        services.gateway.setProvider(GateEmbed("m1", fails: true))
        let model = makeKnowledgeBaseModel(services: services)
        model.dispatchMain = { $0() }
        wireIndexingToKB(services: services, model: model)
        let sched = try XCTUnwrap(services.scheduler)
        let wired = try XCTUnwrap(sched.onPass)
        let done = DispatchSemaphore(value: 0)
        sched.onPass = { r in wired(r); done.signal() }     // wrap, do not replace
        try services.lib.writeNew(id: "d1", title: "t", sourceType: "file", source: "/s/1", body: Data("内容".utf8))
        try services.index.db.exec("CREATE TRIGGER f BEFORE UPDATE OF next_at ON jobs BEGIN SELECT RAISE(ABORT,'injected'); END")
        sched.trigger(); done.wait()
        XCTAssertNotNil(model.indexerError)
    }

    /// 7: a failures-only pass must not reload – change the DB underneath and look.
    func testFailedPassDoesNotReloadBrowse() throws {
        let services = try AppServices(settings: embedSettings(""))
        try services.lib.writeNew(id: "d1", title: "t", sourceType: "file", source: "/s/1", body: Data("内容".utf8))
        try services.indexer!.sweepInbox(); _ = services.indexer!.run()
        let model = makeKnowledgeBaseModel(services: services)
        model.dispatchMain = { $0() }
        model.loadSection(.browse)
        waitUntil({ model.browseDocs.count == 1 }, "loaded")
        try services.index.deleteDocument(id: "d1")
        var f = IndexerService.Result(); f.failed = 1
        model.refreshAfterIndexing(f)
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertEqual(model.browseDocs.count, 1)
    }

    /// 应改 3（现在会失败）: a restore that cannot enqueue must leave the document findable.
    func testRestoreEnqueueFailureKeepsDocInTrash() throws {
        let services = try AppServices(settings: embedSettings(""))
        try services.lib.writeNew(id: "d1", title: "t", sourceType: "file", source: "/s/1", body: Data("内容".utf8))
        try services.indexer!.sweepInbox(); _ = services.indexer!.run()
        XCTAssertTrue(services.trash.delete(docId: "d1"))
        try services.index.db.exec("CREATE TRIGGER f BEFORE INSERT ON jobs BEGIN SELECT RAISE(ABORT,'disk full'); END")
        XCTAssertFalse(services.trash.restore(docId: "d1"))
        XCTAssertEqual(services.trash.trashList().map(\.docId), ["d1"], "still in the trash list, so the user can retry")
    }

    /// 应改 5（现在会失败）: with the production dispatchMain, detail state is written on the main thread.
    func testDetailIsWrittenOnMainThread() throws {
        let services = try AppServices(settings: embedSettings(""))
        try services.lib.writeNew(id: "d1", title: "t", sourceType: "file", source: "/s/1", body: Data("内容".utf8))
        try services.indexer!.sweepInbox(); _ = services.indexer!.run()
        let model = makeKnowledgeBaseModel(services: services)
        let written = expectation(description: "detail written")
        var onMain = false
        withObservationTracking { _ = model.detailTitle } onChange: { onMain = Thread.isMainThread; written.fulfill() }
        model.selectDoc("d1")
        wait(for: [written], timeout: 5)
        XCTAssertTrue(onMain)
    }
}
