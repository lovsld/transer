import XCTest
@testable import NotchDrop

/// S1 (共用服务与索引调度) acceptance tests — each defect gets its failing
/// test first, then the fix. Production-assembly cases build AppServices
/// itself (no second wiring in the test).
final class ServicesTests: XCTestCase {

    private var root: URL!

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: "/tmp/notchdrop-s1tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: A. deleteDocument ordering + orphan cleanup

    /// One document, two chunks, one vector row per chunk. After
    /// deleteDocument the vectors table must hold NOTHING for those chunk
    /// ids — queried DIRECTLY by chunk id (the old JOIN-through-chunks
    /// check always read 0 because the chunks were already gone).
    func testDeleteDocumentLeavesNoOrphanVectors() throws {
        let idx = try IndexStore(path: root.appendingPathComponent("index.sqlite").path)
        let (docId, chunkIds) = try seedDocWithVectors(idx, docId: "orphan-doc",
                                                       vectors: [[1, 0, 0], [0, 1, 0]])
        try idx.deleteDocument(id: docId)
        for cid in chunkIds {
            var n = -1
            _ = try idx.db.stmt("SELECT COUNT(*) FROM vectors WHERE chunk_id=?")
                .bind(1, cid).each { n = $0.int(0) }
            XCTAssertEqual(n, 0, "orphan vector left for chunk \(cid)")
        }
    }

    /// Pre-existing residue (chunks gone, vectors behind) is cleaned at
    /// startup by cleanupOrphanVectors — live vectors survive.
    func testCleanupOrphanVectorsRemovesResidueOnly() throws {
        let idx = try IndexStore(path: root.appendingPathComponent("index.sqlite").path)
        let (docId, chunkIds) = try seedDocWithVectors(idx, docId: "keep-doc",
                                                       vectors: [[1, 0, 0], [0, 1, 0]])
        // Simulate the old bug's residue: delete the chunk rows but leave
        // their vectors (what deleteDocument used to produce).
        try idx.db.exec("DELETE FROM chunks WHERE doc_id='\(docId)'")
        // Plus a never-referenced vector row.
        try idx.db.stmt("INSERT INTO vectors(chunk_id,model,vec) VALUES(999999,'m',?)")
            .bind(1, EmbeddingCache.encode([0, 0, 1])).run()
        let removed = try idx.cleanupOrphanVectors()
        XCTAssertEqual(removed, chunkIds.count + 1)
        var live = -1
        _ = try idx.db.stmt("SELECT COUNT(*) FROM vectors WHERE chunk_id=?")
            .bind(1, chunkIds[0]).each { live = $0.int(0) }
        XCTAssertEqual(live, 0, "the residue for a live chunk id must be gone")
        var ghost = -1
        _ = try idx.db.stmt("SELECT COUNT(*) FROM vectors WHERE chunk_id=999999")
            .each { ghost = $0.int(0) }
        XCTAssertEqual(ghost, 0)
    }

    // MARK: fixtures

    /// One indexed document with one chunk (and vector row) per entry in
    /// `vectors`; returns (docId, chunk ids in insertion order).
    private func seedDocWithVectors(_ idx: IndexStore, docId: String,
                                    vectors: [[Float]]) throws -> (String, [Int]) {
        let now = Int(Date().timeIntervalSince1970)
        try idx.db.transaction { db in
            try db.stmt("""
                INSERT INTO documents(id,path,title,source_type,source,created,content_hash,
                    language,category,status,generated,kind,enriched_by,embedding_model,indexed_at)
                VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                """)
                .bind(1, docId).bind(2, "\(root.path)/library/2026/12/\(docId).md")
                .bind(3, docId).bind(4, "file").bind(5, "/src/\(docId)")
                .bind(6, now).bind(7, "h\(docId)").bind(8, "zh").bind(9, "misc")
                .bind(10, "indexed").bind(11, 0).bind(12, "original")
                .bind(13, "").bind(14, "m").bind(15, now).run()
            for (i, v) in vectors.enumerated() {
                try db.stmt("INSERT INTO chunks(doc_id,ordinal,text,dim) VALUES(?,?,?,?)")
                    .bind(1, docId).bind(2, i).bind(3, "内容 \(docId) \(i)").bind(4, 0).run()
                let cid = db.lastInsertRowId
                try db.stmt("INSERT INTO chunks_fts(tokens,doc_id,chunk_id) VALUES(?,?,?)")
                    .bind(1, Tokenizer.ftsValue("内容")).bind(2, docId).bind(3, cid).run()
                try db.stmt("INSERT INTO vectors(chunk_id,model,vec) VALUES(?,?,?)")
                    .bind(1, cid).bind(2, "m").bind(3, EmbeddingCache.encode(v)).run()
            }
        }
        var ids: [Int] = []
        _ = try idx.db.stmt("SELECT id FROM chunks WHERE doc_id=? ORDER BY ordinal")
            .bind(1, docId).each { ids.append($0.int(0)) }
        XCTAssertEqual(ids.count, vectors.count)
        return (docId, ids)
    }
}