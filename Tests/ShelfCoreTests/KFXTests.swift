import XCTest
@testable import ShelfCore

/// Builds a tiny KFX container in memory (Ion binary + CONT/ENTY framing) and converts it.
final class KFXTests: XCTestCase {
    // MARK: Minimal Ion binary writer

    enum V {
        case int(Int), str(String), sym(String), list([V]), strct([(String, V)])
    }

    final class Writer {
        static let yjMax = 900
        var locals: [String] = []

        func id(_ s: String) -> Int {
            if let n = IonSymbols.system.firstIndex(of: s) { return n + 1 }
            if s.hasPrefix("$"), let n = Int(s.dropFirst()) { return n }
            if let i = locals.firstIndex(of: s) { return Self.yjMax + 1 + i }
            locals.append(s)
            return Self.yjMax + locals.count
        }

        static func varUInt(_ v: Int) -> [UInt8] {
            var out = [UInt8(v & 0x7F) | 0x80], v = v >> 7
            while v > 0 { out.insert(UInt8(v & 0x7F), at: 0); v >>= 7 }
            return out
        }

        static func uintBytes(_ v: Int) -> [UInt8] {
            var out: [UInt8] = [], v = v
            while v > 0 { out.insert(UInt8(v & 0xFF), at: 0); v >>= 8 }
            return out
        }

        static func typed(_ t: UInt8, _ payload: [UInt8]) -> [UInt8] {
            payload.count < 14 ? [t << 4 | UInt8(payload.count)] + payload : [t << 4 | 14] + varUInt(payload.count) + payload
        }

        func encode(_ v: V) -> [UInt8] {
            switch v {
            case .int(let i): return Self.typed(2, Self.uintBytes(i))
            case .str(let s): return Self.typed(8, Array(s.utf8))
            case .sym(let s): return Self.typed(7, Self.uintBytes(id(s)))
            case .list(let l): return Self.typed(11, l.flatMap(encode))
            case .strct(let f): return Self.typed(13, f.flatMap { Self.varUInt(id($0.0)) + encode($0.1) })
            }
        }

        func annotated(_ ann: String, _ v: V) -> [UInt8] {
            let a = Self.varUInt(id(ann))
            return Self.typed(14, Self.varUInt(a.count) + a + encode(v))
        }
    }

    static let bvm: [UInt8] = [0xE0, 0x01, 0x00, 0xEA]

    func makeKFX() -> Data {
        let w = Writer()
        var frags: [(id: String, type: String, value: V)] = [
            ("content_1", "$145", .strct([("name", .sym("content_1")), ("$146", .list([
                .str("Chapter One"), .str("It was a dark and stormy night & more."), .str("See the end."), .str("The End")]))])),
            ("s1", "$157", .strct([("$173", .sym("s1")), ("$12", .sym("$382"))])),
            ("a1", "$266", .strct([("$180", .sym("a1")), ("$183", .strct([("$155", .int(13)), ("$143", .int(0))]))])),
            ("l1", "$259", .strct([("$176", .sym("l1")), ("$146", .list([
                .strct([("$159", .sym("$269")), ("$155", .int(10)), ("$790", .int(1)),
                        ("$145", .strct([("name", .sym("content_1")), ("$403", .int(0))]))]),
                .strct([("$159", .sym("$269")), ("$155", .int(11)),
                        ("$145", .strct([("name", .sym("content_1")), ("$403", .int(1))])),
                        ("$142", .list([.strct([("$143", .int(18)), ("$144", .int(6)), ("$157", .sym("s1"))])]))]),
                .strct([("$159", .sym("$269")), ("$155", .int(12)),
                        ("$145", .strct([("name", .sym("content_1")), ("$403", .int(2))])),
                        ("$142", .list([.strct([("$143", .int(4)), ("$144", .int(7)), ("$179", .sym("a1"))])]))]),
                .strct([("$159", .sym("$269")), ("$155", .int(13)), ("$790", .int(2)),
                        ("$145", .strct([("name", .sym("content_1")), ("$403", .int(3))]))]),
            ]))])),
            ("c1", "$260", .strct([("$174", .sym("c1")), ("$141", .list([.strct([("$159", .sym("$269")), ("$155", .int(9)), ("$176", .sym("l1"))])]))])),
            ("$538", "$538", .strct([("$169", .list([.strct([("$178", .sym("$351")), ("$170", .list([.sym("c1")]))])]))])),
            ("$490", "$490", .strct([("$491", .list([.strct([("$495", .str("kindle_title_metadata")), ("$258", .list([
                .strct([("$492", .str("title")), ("$307", .str("A Test Story -- Jane Writer -- Some Site"))]),
                .strct([("$492", .str("author")), ("$307", .str("Jane Writer"))]),
                .strct([("$492", .str("language")), ("$307", .str("en"))]),
            ]))])]))])),
        ]
        // Encode entity payloads first so every local symbol is known before the symbol table.
        let header = Self.bvm + w.encode(.strct([("$410", .int(0)), ("$411", .int(0))]))
        var entities: [(id: Int, type: Int, data: [UInt8])] = []
        for f in frags {
            let payload = Self.bvm + w.encode(f.value)
            let enty = Array("ENTY".utf8) + [1, 0] + le32(10 + header.count) + header + payload
            entities.append((w.id(f.id), w.id(f.type), enty))
        }
        frags.removeAll()
        let symtab = Self.bvm + w.annotated("$ion_symbol_table", .strct([
            ("imports", .list([.strct([("name", .str("YJ_symbols")), ("version", .int(10)), ("max_id", .int(Writer.yjMax))])])),
            ("symbols", .list(w.locals.map { .str($0) })),
        ]))
        let indexLen = entities.count * 24
        let symOff = 18 + indexLen
        var infoFields: [(String, V)] = [("$409", .str("CR!TEST")), ("$410", .int(0)), ("$411", .int(0)),
                                         ("$413", .int(18)), ("$414", .int(indexLen)),
                                         ("$415", .int(symOff)), ("$416", .int(symtab.count))]
        let info = Self.bvm + w.encode(.strct(infoFields))
        infoFields.removeAll()
        let headerLen = symOff + symtab.count + info.count
        var index: [UInt8] = [], body: [UInt8] = []
        for e in entities {
            index += le32(e.id) + le32(e.type) + le64(body.count) + le64(e.data.count)
            body += e.data
        }
        var out = Array("CONT".utf8) + [2, 0] + le32(headerLen) + le32(symOff + symtab.count) + le32(info.count)
        out += index + symtab + info + body
        return Data(out)
    }

    func le32(_ v: Int) -> [UInt8] { (0..<4).map { UInt8((v >> ($0 * 8)) & 0xFF) } }
    func le64(_ v: Int) -> [UInt8] { (0..<8).map { UInt8((v >> ($0 * 8)) & 0xFF) } }

    // MARK: Tests

    func testKFXToEPUB() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let src = dir.appendingPathComponent("test.kfx"), out = dir.appendingPathComponent("test.epub")
        try makeKFX().write(to: src)

        let c = try KFXContainer(url: src)
        XCTAssertEqual(c.fragment("$145", "content_1")?["$146"]?.list.count, 4)

        try KFXConverter.convert(src, to: out)
        let ex = try MetadataIO.read(out, format: .epub)
        XCTAssertEqual(ex.meta.title, "A Test Story")
        XCTAssertEqual(ex.meta.authors, ["Jane Writer"])

        let zip = try ZipArchive(url: out)
        let html = String(decoding: try zip.extract(zip.entry("OEBPS/part0000.xhtml")!), as: UTF8.self)
        XCTAssertTrue(html.contains("<h1 id=\"e10\">Chapter One</h1>"), html)
        XCTAssertTrue(html.contains("<i><span class=\"ks1\">stormy</span></i>"), html)
        XCTAssertTrue(html.contains("&amp; more."))
        XCTAssertTrue(html.contains("<a href=\"part0000.xhtml#e13\">the end</a>"), html)
        XCTAssertNotNil(try? XMLDocument(data: Data(html.utf8)), "XHTML must be well-formed")
        let nav = String(decoding: try zip.extract(zip.entry("OEBPS/nav.xhtml")!), as: UTF8.self)
        XCTAssertTrue(nav.contains("Chapter One"))
    }

    func testKFXRejectsDRM() {
        let drm = Data([0xEA, 0x44, 0x52, 0x4D, 0x49, 0x4F, 0x4E, 0xEE, 0, 0, 0, 0])
        XCTAssertTrue(KFXContainer.isDRMProtected(drm))
        XCTAssertThrowsError(try KFXContainer(data: drm))
        XCTAssertEqual(TitleCleaner.clean("Middlemarch_ A Study of Provincial Life (Oxford World Classics", authors: []), "Middlemarch: A Study of Provincial Life")
        XCTAssertEqual(TitleCleaner.clean("The Odyssey - Homer", authors: ["Homer"]), "The Odyssey")
    }
}
