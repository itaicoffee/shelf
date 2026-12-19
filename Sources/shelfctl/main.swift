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
case "mtp-ls":
    let services = MTPDevice.interfaceServices()
    print("MTP interfaces:", services.count, services.map { MTPDevice.productName($0) ?? "?" })
    guard let svc = services.first else { break }
    let dev = try MTPDevice(service: svc)
    print("device:", dev.info.manufacturer, dev.info.model, dev.info.version, "partial:", dev.info.operations.contains(0x101B))
    for sid in try dev.storageIDs() {
        let si = try dev.storageInfo(sid)
        print(String(format: "storage 0x%08x", sid), si.label, ByteCountFormatter.string(fromByteCount: Int64(si.free), countStyle: .file), "free of", ByteCountFormatter.string(fromByteCount: Int64(si.capacity), countStyle: .file))
        var parent: UInt32 = 0xFFFF_FFFF
        let path = args.count > 1 ? args[1].split(separator: "/").map(String.init) : []
        for comp in path {
            guard let o = try dev.children(storage: sid, parent: parent).first(where: { $0.name == comp }) else { print("no \(comp)"); break }
            parent = o.handle
        }
        for o in try dev.children(storage: sid, parent: parent) { print(o.isFolder ? "  📁" : "  📄", o.name, o.isFolder ? "" : "\(o.size)") }
    }
case "mtp-tree":
    // Every file on the first MTP Kindle (read-only), with sizes.
    guard let svc = MTPDevice.interfaceServices().first else { print("no MTP device"); break }
    let dev = try MTPDevice(service: svc)
    guard let sid = try dev.storageIDs().first else { break }
    func walk(_ h: UInt32, _ prefix: String) throws {
        for o in try dev.children(storage: sid, parent: h) {
            if o.isFolder { if o.name != "dictionaries" { try walk(o.handle, prefix + o.name + "/") } }
            else { print(o.size, prefix + o.name) }
        }
    }
    try walk(0xFFFF_FFFF, "")
case "mtp-get":
    // Copies one file off the MTP Kindle: mtp-get <device path> <local path>
    guard let svc = MTPDevice.interfaceServices().first, args.count > 2 else { print("usage: mtp-get <path> <local>"); break }
    let st = try MTPStorage(device: MTPDevice(service: svc))
    try st.copyOut(args[1], to: url(args[2]))
case "kfx-dump":
    // kfx-dump <file.kfx> [type [id]]
    let c = try KFXContainer(url: url(args[1]))
    if args.count == 2 {
        for (t, ids) in c.order.sorted(by: { $0.key < $1.key }) { print(t, ids.count, ids.prefix(4).joined(separator: " ")) }
    } else if args.count == 3 {
        for (id, v) in c.all(args[2]).prefix(3) { print("==", id); print(v.render(depth: 0, limit: 8)) }
    } else {
        print(c.fragment(args[2], args[3])?.render(depth: 0, limit: 12) ?? "none")
    }
case "kfx-find":
    // kfx-find <file.kfx> <key>: prints content entries containing key (first 3)
    let c = try KFXContainer(url: url(args[1]))
    var n = 0
    func walk(_ v: Ion) {
        guard n < 3 else { return }
        switch v.value {
        case .structure(let s):
            if s[args[2]] != nil, s["$159"] != nil, args.count < 4 || s["$159"]?.text == args[3] { n += 1; print(v.render(depth: 0, limit: 4)); return }
            s.values.forEach(walk)
        case .list(let l), .sexp(let l): l.forEach(walk)
        default: break
        }
    }
    for t in ["$259", "$260", "$391"] { for (_, v) in c.all(t) { walk(v) } }
case "kfx2epub":
    // kfx2epub <in.kfx> <out.epub>
    let r = try KFXConverter.convert(url(args[1]), to: url(args[2]))
    print(r.meta.title, "—", r.meta.authors.joined(separator: ", "), "| skipped images:", r.skippedImages)
case "kfx-raw":
    // kfx-raw <file.kfx> <id> <out>
    let c = try KFXContainer(url: url(args[1]))
    try c.raw[args[2]]?.write(to: url(args[3]))
case "kfx-survey":
    var types: [String: Int] = [:], keys: [String: Int] = [:], styleKeys: [String: Int] = [:], formats: [String: Int] = [:], frags: [String: Int] = [:]
    for a in args.dropFirst() {
        let c = try KFXContainer(url: url(a))
        for t in c.order.keys { frags[t, default: 0] += 1 }
        func walk(_ v: Ion) {
            switch v.value {
            case .structure(let s):
                if let t = s["$159"]?.text { types[t, default: 0] += 1; for k in s.keys { keys["\(t).\(k)", default: 0] += 1 } }
                s.values.forEach(walk)
            case .list(let l), .sexp(let l): l.forEach(walk)
            default: break
            }
        }
        for (_, v) in c.all("$259") { walk(v) }
        for (_, v) in c.all("$260") { walk(v) }
        for (_, v) in c.all("$608") { walk(v) }
        for (_, v) in c.all("$157") { for (k, x) in v.fields { styleKeys["\(k)=\(x.text ?? (x["$306"]?.text ?? "_"))", default: 0] += 1 } }
        for (_, v) in c.all("$164") { formats[v["$161"]?.text ?? "?", default: 0] += 1 }
    }
    print("FRAGS", frags.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }.joined(separator: " "))
    print("TYPES", types.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }.joined(separator: " "))
    print("KEYS", keys.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }.joined(separator: " "))
    print("STYLE", styleKeys.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }.joined(separator: " "))
    print("FORMATS", formats)
case "mtp-selftest":
    // Writes, reads back and deletes test files on the first MTP Kindle.
    guard let svc = MTPDevice.interfaceServices().first else { print("no MTP device"); break }
    let st = try MTPStorage(device: MTPDevice(service: svc))
    let small = Data("hello shelf \(Date())".utf8)
    try st.write(small, to: "documents/.shelf/selftest.txt")
    print("small roundtrip:", st.read("documents/.shelf/selftest.txt") == small)
    st.delete("documents/.shelf/selftest.txt")
    print("deleted:", !st.exists("documents/.shelf/selftest.txt"))
    if args.count > 1 {
        let local = url(args[1]), name = "documents/Shelf/__shelf_selftest.\(local.pathExtension)"
        let t = Date()
        try st.copyIn(local, to: name)
        let back = FileManager.default.temporaryDirectory.appendingPathComponent("selftest-back")
        try? FileManager.default.removeItem(at: back)
        try st.copyOut(name, to: back)
        print("big roundtrip:", (try Data(contentsOf: back)) == (try Data(contentsOf: local)), String(format: "%.1fs", Date().timeIntervalSince(t)))
        print("head ok:", (try? MOBIFile(data: st.readHead(name, bytes: 65536) ?? Data()))?.metadata(fallbackTitle: "?").title ?? "-")
        st.delete(name)
        print("listing Shelf:", st.listFiles(under: "documents/Shelf"))
    }
    print("free:", ByteCountFormatter.string(fromByteCount: st.freeSpace ?? 0, countStyle: .file))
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
