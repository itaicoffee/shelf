import Foundation
import Compression

/// Minimal ZIP reader/writer: enough for EPUB (no ZIP64, no encryption).
public final class ZipArchive {
    public struct Entry {
        public let path: String
        let nameData: Data
        let flags: UInt16
        let method: UInt16
        let time: UInt16
        let date: UInt16
        let crc: UInt32
        let compressedSize: Int
        public let size: Int
        let localOffset: Int
    }

    public let data: Data
    public private(set) var entries: [Entry] = []
    private var index: [String: Int] = [:]

    public convenience init(url: URL) throws {
        try self.init(data: Data(contentsOf: url, options: .mappedIfSafe))
    }

    public init(data: Data) throws {
        self.data = data
        try parse()
    }

    private func parse() throws {
        let n = data.count
        guard n >= 22 else { throw ShelfError("Not a zip file") }
        var eocd = -1
        var i = n - 22
        let floor = max(0, n - 22 - 65_535)
        while i >= floor {
            if data.le32(i) == 0x0605_4b50 { eocd = i; break }
            i -= 1
        }
        guard eocd >= 0 else { throw ShelfError("Zip directory not found") }
        let count = Int(data.le16(eocd + 10))
        var p = Int(data.le32(eocd + 16))
        for _ in 0..<count {
            guard p + 46 <= n, data.le32(p) == 0x0201_4b50 else { throw ShelfError("Corrupt zip directory") }
            let flags = data.le16(p + 8)
            let nameLen = Int(data.le16(p + 28)), extraLen = Int(data.le16(p + 30)), commentLen = Int(data.le16(p + 32))
            let nameData = data.sub(p + 46, nameLen)
            let name = String(data: nameData, encoding: .utf8) ?? String(data: nameData, encoding: .isoLatin1) ?? ""
            let e = Entry(path: name, nameData: nameData, flags: flags, method: data.le16(p + 10),
                          time: data.le16(p + 12), date: data.le16(p + 14), crc: data.le32(p + 16),
                          compressedSize: Int(data.le32(p + 20)), size: Int(data.le32(p + 24)),
                          localOffset: Int(data.le32(p + 42)))
            index[name] = entries.count
            index[name.lowercased()] = index[name.lowercased()] ?? entries.count
            entries.append(e)
            p += 46 + nameLen + extraLen + commentLen
        }
    }

    public func entry(_ path: String) -> Entry? {
        let p = path.hasPrefix("/") ? String(path.dropFirst()) : path
        if let i = index[p] ?? index[p.lowercased()] { return entries[i] }
        if let d = p.removingPercentEncoding, let i = index[d] ?? index[d.lowercased()] { return entries[i] }
        return nil
    }

    public func read(_ path: String) -> Data? {
        guard let e = entry(path) else { return nil }
        return try? extract(e)
    }

    func rawData(_ e: Entry) throws -> Data {
        let p = e.localOffset
        guard p + 30 <= data.count, data.le32(p) == 0x0403_4b50 else { throw ShelfError("Corrupt zip entry \(e.path)") }
        let start = p + 30 + Int(data.le16(p + 26)) + Int(data.le16(p + 28))
        guard start + e.compressedSize <= data.count else { throw ShelfError("Truncated zip entry \(e.path)") }
        return data.sub(start, e.compressedSize)
    }

    public func extract(_ e: Entry) throws -> Data {
        let raw = try rawData(e)
        switch e.method {
        case 0: return raw
        case 8: return try Self.inflate(raw, size: e.size)
        default: throw ShelfError("Unsupported zip compression \(e.method)")
        }
    }

    // MARK: Compression

    static func inflate(_ src: Data, size: Int) throws -> Data {
        if size == 0 { return Data() }
        var out = Data(count: size)
        let written = out.withUnsafeMutableBytes { dst in
            src.withUnsafeBytes { s in
                compression_decode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, size,
                                          s.bindMemory(to: UInt8.self).baseAddress!, src.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard written == size else { throw ShelfError("Inflate failed") }
        return out
    }

    static func deflate(_ src: Data) -> Data? {
        if src.isEmpty { return nil }
        let cap = src.count + src.count / 8 + 1024
        var out = Data(count: cap)
        let n = out.withUnsafeMutableBytes { dst in
            src.withUnsafeBytes { s in
                compression_encode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, cap,
                                          s.bindMemory(to: UInt8.self).baseAddress!, src.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard n > 0, n < src.count else { return nil }
        out.count = n
        return out
    }

    // MARK: Writing

    /// Writes a new archive: every entry of `source` (with `replacing` substitutions, raw bytes copied
    /// untouched otherwise), followed by `adding`. Entry order is preserved, so `mimetype` stays first.
    public static func rewrite(_ source: ZipArchive, replacing: [String: Data], adding: [(String, Data)] = [],
                               to url: URL) throws {
        let w = ZipWriter()
        for e in source.entries {
            if let new = replacing[e.path] {
                w.add(e.path, new, store: e.path == "mimetype")
            } else {
                w.addRaw(nameData: e.nameData, flags: e.flags & ~0x0008, method: e.method, time: e.time, date: e.date,
                         crc: e.crc, size: e.size, raw: try source.rawData(e))
            }
        }
        for (p, d) in adding { w.add(p, d) }
        try w.finish().write(to: url, options: .atomic)
    }
}

public final class ZipWriter {
    private var out = Data()
    private var central = Data()
    private var count = 0

    public init() {}

    public func add(_ path: String, _ content: Data, store: Bool = false) {
        let crc = CRC32.checksum(content)
        if !store, let d = ZipArchive.deflate(content) {
            addRaw(nameData: Data(path.utf8), flags: 0x0800, method: 8, time: 0, date: 0x21, crc: crc, size: content.count, raw: d)
        } else {
            addRaw(nameData: Data(path.utf8), flags: 0x0800, method: 0, time: 0, date: 0x21, crc: crc, size: content.count, raw: content)
        }
    }

    func addRaw(nameData: Data, flags: UInt16, method: UInt16, time: UInt16, date: UInt16, crc: UInt32, size: Int, raw: Data) {
        let offset = out.count
        out.appendLE32(0x0403_4b50); out.appendLE16(20); out.appendLE16(flags); out.appendLE16(method)
        out.appendLE16(time); out.appendLE16(date); out.appendLE32(crc)
        out.appendLE32(UInt32(raw.count)); out.appendLE32(UInt32(size))
        out.appendLE16(UInt16(nameData.count)); out.appendLE16(0)
        out.append(nameData); out.append(raw)

        central.appendLE32(0x0201_4b50); central.appendLE16(20); central.appendLE16(20); central.appendLE16(flags)
        central.appendLE16(method); central.appendLE16(time); central.appendLE16(date); central.appendLE32(crc)
        central.appendLE32(UInt32(raw.count)); central.appendLE32(UInt32(size))
        central.appendLE16(UInt16(nameData.count)); central.appendLE16(0); central.appendLE16(0)
        central.appendLE16(0); central.appendLE16(0); central.appendLE32(0); central.appendLE32(UInt32(offset))
        central.append(nameData)
        count += 1
    }

    public func finish() -> Data {
        var d = out
        let cdOffset = d.count
        d.append(central)
        d.appendLE32(0x0605_4b50); d.appendLE16(0); d.appendLE16(0)
        d.appendLE16(UInt16(count)); d.appendLE16(UInt16(count))
        d.appendLE32(UInt32(central.count)); d.appendLE32(UInt32(cdOffset)); d.appendLE16(0)
        return d
    }
}

enum CRC32 {
    static let table: [UInt32] = (0..<256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0..<8 { c = (c & 1) != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
        return c
    }

    static func checksum(_ data: Data) -> UInt32 {
        var c: UInt32 = 0xFFFF_FFFF
        data.withUnsafeBytes { buf in
            for b in buf { c = table[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8) }
        }
        return c ^ 0xFFFF_FFFF
    }
}
