import Foundation
import ShelfCore

// Developer CLI for exercising ShelfCore without the UI.
//   shelfctl inspect <file>…
//   shelfctl convert <in.epub> <out.mobi>
//   shelfctl scan <kindle-volume>
//   shelfctl retitle <file> <new title>
//   shelfctl fetch <title> [author]
//   shelfctl sync <library-dir> <kindle-volume> [--no-import]

let args = Array(CommandLine.arguments.dropFirst())
func url(_ s: String) -> URL { URL(fileURLWithPath: (s as NSString).expandingTildeInPath) }
func show(_ m: BookMetadata) {
    print("  title:     \(m.title)\n  authors:   \(m.authors.joined(separator: " | "))")
    if let s = m.series { print("  series:    \(s) #\(m.seriesIndex.map { String($0) } ?? "?")") }
    for (k, v) in [("publisher", m.publisher), ("published", m.published), ("language", m.language), ("isbn", m.isbn)] {
        if let v { print("  \(k.padding(toLength: 10, withPad: " ", startingAt: 0)) \(v)") }
    }
    if !m.tags.isEmpty { print("  tags:      \(m.tags.joined(separator: ", "))") }
    if let s = m.summary { print("  summary:   \(s.prefix(100).replacingOccurrences(of: "\n", with: " "))…") }
}

switch args.first {
case "inspect":
    for p in args.dropFirst() {
        let u = url(p)
        guard let f = BookFormat(url: u) else { print("skip \(p)"); continue }
        do {
            let ex = try MetadataIO.read(u, format: f)
            print("\(u.lastPathComponent) [\(f.label)]\(ex.encrypted ? " ENCRYPTED" : "") cover=\(ex.cover?.count ?? 0)B")
            show(ex.meta)
        } catch { print("\(u.lastPathComponent): ERROR \(error.localizedDescription)") }
    }
case "convert":
    let src = url(args[1]), dst = url(args[2])
    let ex = try MetadataIO.read(src, format: .epub)
    let t = Date()
    try MOBIWriter.convert(epub: src, meta: ex.meta, cover: ex.cover, asin: "SHELFTEST", to: dst)
    print("converted in \(String(format: "%.2f", Date().timeIntervalSince(t)))s → \(dst.path)")
case "scan":
    let s = KindleSync(volume: url(args[1]))
    for f in s.scan() { print("\(f.importable ? "↓" : f.encrypted ? "🔒" : "·") [\(f.ext)] \(f.title)") }
case "sync":
    let files = LibraryFiles(root: url(args[1]))
    var db = files.loadDB()
    let s = KindleSync(volume: url(args[2]))
    let imported = s.pull(books: db.books, tombstones: db.tombstones, files: files, importEnabled: !args.contains("--no-import")) { m, _ in print("  … \(m)") }
    db.books += imported
    for id in s.summary.turnedOff { if let i = db.books.firstIndex(where: { $0.id == id }) { db.books[i].onKindle = false } }
    s.push(books: db.books, files: files) { m, _ in print("  … \(m)") }
    db.onDevice = s.summary.onDevice
    try files.saveDB(db)
    print(s.summary.text, s.summary.failures)
case "retitle":
    let u = url(args[1]); let f = BookFormat(url: u)!
    var m = try MetadataIO.read(u, format: f).meta
    m.title = args[2]; m.authors = ["Test Author"]
    try MetadataIO.write(m, cover: nil, to: u, format: f)
    show(try MetadataIO.read(u, format: f).meta)
case "fetch":
    let sem = DispatchSemaphore(value: 0)
    Task {
        for c in await MetadataFetcher.search(title: args[1], author: args.count > 2 ? args[2] : "") {
            print("[\(c.source)] covers=\(c.coverURLs.count)"); show(c.meta)
        }
        sem.signal()
    }
    sem.wait()
default:
    print("usage: shelfctl inspect|convert|scan|sync …")
}
