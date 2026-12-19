import XCTest
@testable import ShelfCore

final class ShelfCoreTests: XCTestCase {
    var tmp: URL!

    override func setUp() {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("shelf-tests-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: tmp) }

    static let pngRed: Data = {
        let ctx = CGContext(data: nil, width: 300, height: 450, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(red: 0.8, green: 0.1, blue: 0.1, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: 300, height: 450))
        return ImageUtil.encode(ctx.makeImage()!, type: .png)!
    }()

    func makeEPUB(_ name: String = "test.epub") -> URL {
        let w = ZipWriter()
        w.add("mimetype", Data("application/epub+zip".utf8), store: true)
        w.add("META-INF/container.xml", Data("""
        <?xml version="1.0"?><container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
        <rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles></container>
        """.utf8))
        w.add("OEBPS/content.opf", Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" version="2.0" unique-identifier="id">
          <metadata xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:opf="http://www.idpf.org/2007/opf">
            <dc:title>Test Book: A Subtitle</dc:title>
            <dc:creator opf:role="aut">Ada Lovelace</dc:creator>
            <dc:creator opf:role="edt">Some Editor</dc:creator>
            <dc:identifier id="id" opf:scheme="ISBN">978-0-306-40615-7</dc:identifier>
            <dc:language>en</dc:language>
            <dc:subject>Testing</dc:subject>
            <meta name="calibre:series" content="Test Series"/><meta name="calibre:series_index" content="2"/>
            <meta name="cover" content="cov"/>
          </metadata>
          <manifest>
            <item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>
            <item id="css" href="style/s.css" media-type="text/css"/>
            <item id="cov" href="images/cover.png" media-type="image/png"/>
            <item id="pic" href="images/pic.png" media-type="image/png"/>
            <item id="c1" href="text/ch1.xhtml" media-type="application/xhtml+xml"/>
            <item id="c2" href="text/ch2.xhtml" media-type="application/xhtml+xml"/>
          </manifest>
          <spine toc="ncx"><itemref idref="c1"/><itemref idref="c2"/></spine>
        </package>
        """.utf8))
        w.add("OEBPS/toc.ncx", Data("""
        <?xml version="1.0"?><ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1"><navMap>
        <navPoint id="n1"><navLabel><text>Chapter One</text></navLabel><content src="text/ch1.xhtml"/></navPoint>
        <navPoint id="n2"><navLabel><text>Chapter Two</text></navLabel><content src="text/ch2.xhtml#sec"/></navPoint>
        </navMap></ncx>
        """.utf8))
        w.add("OEBPS/style/s.css", Data(".it { font-style: italic } p.c { text-align: center } .gone { display:none } @media print { .x { font-weight: bold } }".utf8))
        w.add("OEBPS/images/cover.png", Self.pngRed)
        w.add("OEBPS/images/pic.png", Self.pngRed)
        // Long body to cross several 4096-byte records with multibyte characters.
        let filler = String(repeating: "Ünïcødé “quotes” — and ☃ snowmen. ", count: 400)
        w.add("OEBPS/text/ch1.xhtml", Data("""
        <?xml version="1.0" encoding="utf-8"?><html xmlns="http://www.w3.org/1999/xhtml"><head><title>c1</title></head>
        <body><h1>Chapter One</h1><p>Hello&nbsp;<span class="it">italic</span> <a href="ch2.xhtml#sec">jump</a></p>
        <p class="c">* * *</p><p class="gone">HIDDEN</p><img src="../images/pic.png" alt=""/><p>\(filler)</p></body></html>
        """.utf8))
        // Deliberately sloppy HTML to exercise the tidy fallback.
        w.add("OEBPS/text/ch2.xhtml", Data("<html><body><h2 id=sec>Chapter Two<p>unclosed &amp; <b>bold<br>end</body></html>".utf8))
        let url = tmp.appendingPathComponent(name)
        try! w.finish().write(to: url)
        return url
    }

    func testPalmDocRoundTrip() {
        var samples = [Data(), Data("a".utf8), Data(String(repeating: "the quick brown fox ", count: 300).utf8)]
        var rng = SystemRandomNumberGenerator()
        samples.append(Data((0..<4096).map { _ in UInt8.random(in: 0...255, using: &rng) }))
        samples.append(Data(String(repeating: "Ünïcødé ☃ ", count: 500).utf8.prefix(4096)))
        for s in samples {
            let c = PalmDoc.compress(s)
            XCTAssertEqual(PalmDoc.decompress(c), s)
        }
        let text = Data(String(repeating: "the quick brown fox ", count: 200).utf8.prefix(4096))
        XCTAssertLessThan(PalmDoc.compress(text).count, text.count / 2)
    }

    func testEPUBReadMetadata() throws {
        let e = try EPUB(url: makeEPUB())
        let m = e.metadata()
        XCTAssertEqual(m.title, "Test Book: A Subtitle")
        XCTAssertEqual(m.authors, ["Ada Lovelace"])
        XCTAssertEqual(m.isbn, "9780306406157")
        XCTAssertEqual(m.series, "Test Series")
        XCTAssertEqual(m.seriesIndex, 2)
        XCTAssertEqual(m.tags, ["Testing"])
        XCTAssertNotNil(e.coverData())
        XCTAssertEqual(e.tableOfContents().map(\.title), ["Chapter One", "Chapter Two"])
    }

    func testEPUBWriteMetadataRoundTrip() throws {
        let src = makeEPUB()
        var m = try EPUB(url: src).metadata()
        m.title = "Renamed & <Escaped>"
        m.authors = ["Grace Hopper", "Alan Turing"]
        m.series = nil
        m.summary = "A summary."
        let out = tmp.appendingPathComponent("out.epub")
        try EPUB(url: src).write(m, cover: Self.pngRed, to: out)
        let z = try ZipArchive(url: out)
        XCTAssertEqual(z.entries.first?.path, "mimetype")
        let back = try EPUB(url: out).metadata()
        XCTAssertEqual(back.title, "Renamed & <Escaped>")
        XCTAssertEqual(back.authors, ["Grace Hopper", "Alan Turing"])
        XCTAssertNil(back.series)
        XCTAssertEqual(back.summary, "A summary.")
        XCTAssertNotNil(try EPUB(url: out).coverData())
        // untouched entries survive byte-for-byte
        XCTAssertEqual(z.read("OEBPS/images/pic.png"), Self.pngRed)
    }

    func testConvertToMOBI() throws {
        let src = makeEPUB()
        let ex = try MetadataIO.read(src, format: .epub)
        let out = tmp.appendingPathComponent("t.mobi")
        try MOBIWriter.convert(epub: src, meta: ex.meta, cover: ex.cover, asin: "SHELFX", to: out)
        let f = try MOBIFile(url: out)
        let m = f.metadata(fallbackTitle: "")
        XCTAssertEqual(m.title, "Test Book: A Subtitle")
        XCTAssertEqual(m.authors, ["Ada Lovelace"])
        XCTAssertEqual(f.asin, "SHELFX")
        XCTAssertNotNil(f.coverData())

        // Decompress all text records (stripping the multibyte trailing entry) and check content.
        let h = f.header!
        var text = Data()
        for i in 1...Int(h.textRecordCount) {
            var r = f.record(i)
            let trail = Int(r.last! & 3) + 1
            r = r.prefix(r.count - trail)
            text.append(PalmDoc.decompress(r))
        }
        XCTAssertEqual(text.count, Int(h.textLength))
        let html = try XCTUnwrap(String(data: text, encoding: .utf8))
        XCTAssertTrue(html.contains("<i>italic</i>"))
        XCTAssertTrue(html.contains("<p align=\"center\">* * *</p>"))
        XCTAssertFalse(html.contains("HIDDEN"))
        XCTAssertTrue(html.contains("recindex=\"00002\""))
        XCTAssertTrue(html.contains("Hello\u{00A0}"))
        XCTAssertTrue(html.contains("unclosed &amp; <b>bold"))
        XCTAssertTrue(html.contains("Chapter Two"))
        // the link to ch2#sec points at the h2
        let fp = try XCTUnwrap(firstMatch(#"<a filepos=(\d{10})>jump"#, in: html))
        let target = html.utf8.dropFirst(Int(fp)!).prefix(20)
        XCTAssertTrue(String(decoding: target, as: UTF8.self).hasPrefix("<h2"), String(decoding: target, as: UTF8.self))
    }

    func testMOBIRewriteMetadata() throws {
        let src = makeEPUB()
        let ex = try MetadataIO.read(src, format: .epub)
        let out = tmp.appendingPathComponent("t.mobi")
        try MOBIWriter.convert(epub: src, meta: ex.meta, cover: ex.cover, asin: "SHELFX", to: out)
        var m = ex.meta
        m.title = "A Much Longer Title Than Before, To Shift Records"
        m.authors = ["Someone Else"]
        let data = try MOBIFile(url: out).rewritingMetadata(m)
        let f = try MOBIFile(data: data)
        XCTAssertEqual(f.metadata(fallbackTitle: "").title, m.title)
        XCTAssertEqual(f.metadata(fallbackTitle: "").authors, ["Someone Else"])
        XCTAssertEqual(f.header?.fullName, m.title)
        XCTAssertNotNil(f.coverData(), "image records must still line up")
        XCTAssertEqual(f.asin, "SHELFX")
    }

    func testTitleMatchingAndCleaning() {
        XCTAssertTrue(TitleMatch.matches(libraryTitle: "Moby-Dick: Or, The Whale",
                                         deviceTitle: "Melville, Herman - Moby-Dick_ Or, The Whale-Penguin Classics (2003)"))
        XCTAssertTrue(TitleMatch.matches(libraryTitle: "Middlemarch", deviceTitle: "Middlemarch"))
        XCTAssertFalse(TitleMatch.matches(libraryTitle: "Dracula", deviceTitle: "The Odyssey"))
        XCTAssertFalse(TitleMatch.matches(libraryTitle: "It", deviceTitle: "It Ends With Us"))
        XCTAssertEqual(TitleCleaner.clean("Melville, Herman - Moby Dick (2003) - libgen.li", authors: ["Herman Melville"]), "Moby Dick")
        XCTAssertEqual(TitleCleaner.clean("Walden_ Or, Life in the Woods", authors: []), "Walden: Or, Life in the Woods")
        XCTAssertEqual(TitleCleaner.clean("Walden -- Thoreau -- 9780000000000 -- Anna’s Archive", authors: []), "Walden")
        XCTAssertEqual(TitleCleaner.author("Austen, Jane"), "Jane Austen")
        XCTAssertEqual(TitleCleaner.author("Martin Luther King, Jr."), "Martin Luther King, Jr.")
        XCTAssertEqual(FileNaming.titleFromFilename(URL(fileURLWithPath: "/x/Notes-cdeKey_0123456789ABCDEF0123456789ABCDEF.pdf")), "Notes")
    }

    /// Full round trip against a fake Kindle volume: push, user deletes on device, pull imports, tombstones remove.
    func testSyncAgainstFakeKindle() throws {
        let fm = FileManager.default
        let vol = tmp.appendingPathComponent("Kindle")
        try fm.createDirectory(at: vol.appendingPathComponent("documents/Downloads/Items01"), withIntermediateDirectories: true)
        try fm.createDirectory(at: vol.appendingPathComponent("system/thumbnails"), withIntermediateDirectories: true)
        XCTAssertTrue(KindleSync.isKindle(vol))

        let files = LibraryFiles(root: tmp.appendingPathComponent("books"))
        var books = [try files.importFile(makeEPUB("a.epub"), move: false, onKindle: true)]
        XCTAssertTrue(fm.fileExists(atPath: files.url(books[0]).path))
        XCTAssertEqual(books[0].path, "Ada Lovelace/Test Book - A Subtitle.epub")

        // A Kindle-only MOBI (not in the library) should come back to the Mac.
        let other = tmp.appendingPathComponent("other.mobi")
        var om = BookMetadata(title: "Kindle Only Book", authors: ["K. Author"])
        try MOBIWriter.convert(epub: makeEPUB("b.epub"), meta: om, cover: nil, asin: "X", to: other)
        try fm.copyItem(at: other, to: vol.appendingPathComponent("documents/Downloads/Items01/Kindle Only Book_ABCDEFGHIJKL.azw3"))

        var s = KindleSync(volume: vol)
        let imported = s.pull(books: books, tombstones: [], files: files, importEnabled: true) { _, _ in }
        XCTAssertEqual(imported.map(\.meta.title), ["Kindle Only Book"])
        books += imported
        s.push(books: books, files: files) { _, _ in }
        XCTAssertEqual(s.summary.sent, 1)
        XCTAssertEqual(s.summary.onDevice.count, 2)
        let pushed = vol.appendingPathComponent("documents/Shelf/Test Book - A Subtitle - Ada Lovelace.mobi")
        XCTAssertTrue(fm.fileExists(atPath: pushed.path))
        XCTAssertTrue(fm.fileExists(atPath: vol.appendingPathComponent("system/thumbnails/thumbnail_\(books[0].kindleKey)_EBOK_portrait.jpg").path))

        // Second sync is a no-op.
        s = KindleSync(volume: vol)
        XCTAssertTrue(s.pull(books: books, tombstones: [], files: files, importEnabled: true) { _, _ in }.isEmpty)
        s.push(books: books, files: files) { _, _ in }
        XCTAssertEqual(s.summary.text, "Up to date")

        // Edit metadata → re-pushed under the new name.
        books[0] = try files.applyMetadata(books[0], meta: { var m = books[0].meta; m.title = "New Name"; return m }(), newCover: nil)
        books[0].modifiedAt = Date().addingTimeInterval(5)
        s = KindleSync(volume: vol)
        _ = s.pull(books: books, tombstones: [], files: files, importEnabled: true) { _, _ in }
        s.push(books: books, files: files) { _, _ in }
        XCTAssertEqual(s.summary.updated, 1)
        XCTAssertFalse(fm.fileExists(atPath: pushed.path))
        XCTAssertTrue(fm.fileExists(atPath: vol.appendingPathComponent("documents/Shelf/New Name - Ada Lovelace.mobi").path))
        XCTAssertEqual(try EPUB(url: files.url(books[0])).metadata().title, "New Name", "metadata embedded in the library file")

        // User deletes the pushed book on the Kindle → it is turned off, not re-sent.
        try fm.removeItem(at: vol.appendingPathComponent("documents/Shelf/New Name - Ada Lovelace.mobi"))
        s = KindleSync(volume: vol)
        _ = s.pull(books: books, tombstones: [], files: files, importEnabled: true) { _, _ in }
        XCTAssertEqual(s.summary.turnedOff, [books[0].id])
        books[0].onKindle = false
        s.push(books: books, files: files) { _, _ in }
        XCTAssertEqual(s.summary.sent, 0)

        // Deleting the imported book from the library removes it from the Kindle.
        let gone = books.removeLast()
        s = KindleSync(volume: vol)
        _ = s.pull(books: books, tombstones: [gone.id], files: files, importEnabled: true) { _, _ in }
        XCTAssertEqual(s.summary.removed, 1)
        XCTAssertFalse(fm.fileExists(atPath: vol.appendingPathComponent("documents/Downloads/Items01/Kindle Only Book_ABCDEFGHIJKL.azw3").path))
        _ = om
        om.title = ""
    }
}
