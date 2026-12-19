import Foundation

/// Reader + metadata rewriter for MOBI / AZW / AZW3 (PalmDB "BOOKMOBI").
public struct MOBIFile {
    public let data: Data
    public let offsets: [Int]

    public init(url: URL) throws { try self.init(data: Data(contentsOf: url, options: .mappedIfSafe)) }

    public init(data: Data) throws {
        guard data.count > 78 + 8, data.sub(60, 8) == Data("BOOKMOBI".utf8) || data.sub(60, 8) == Data("TEXtREAd".utf8) else {
            throw ShelfError("Not a MOBI file")
        }
        self.data = data
        let n = Int(data.be16(76))
        guard 78 + n * 8 <= data.count else { throw ShelfError("Corrupt MOBI record table") }
        offsets = (0..<n).map { Int(data.be32(78 + $0 * 8)) }
    }

    public var recordCount: Int { offsets.count }

    public func record(_ i: Int) -> Data {
        let start = offsets[i], end = i + 1 < offsets.count ? offsets[i + 1] : data.count
        guard start <= end, end <= data.count else { return Data() }
        return data.sub(start, end - start)
    }

    public var header: MOBIHeader? { MOBIHeader(record(0)) }

    public var isEncrypted: Bool { (header?.encryption ?? 0) != 0 }

    public func metadata(fallbackTitle: String) -> BookMetadata {
        guard let h = header else { return BookMetadata(title: fallbackTitle) }
        var m = BookMetadata(title: h.exthString(503) ?? h.fullName ?? fallbackTitle)
        m.authors = h.exthStrings(100).flatMap(splitAuthors)
        m.publisher = h.exthString(101)
        m.summary = h.exthString(103).map(HTMLText.strip)
        m.isbn = h.exthString(104)?.filter { $0.isNumber || $0 == "X" }
        m.tags = h.exthStrings(105).flatMap { $0.split(separator: ";").map { String($0) } }
        m.published = h.exthString(106).map { String($0.prefix(10)) }
        m.language = h.exthString(524)
        return m.cleaned()
    }

    public func coverData() -> Data? {
        guard let h = header, h.firstImageIndex != 0xFFFF_FFFF else { return nil }
        for type in [201, 202] as [UInt32] {
            if let off = h.exthInt(type), off != 0xFFFF_FFFF {
                let idx = Int(h.firstImageIndex) + Int(off)
                if idx < recordCount { let r = record(idx); if ImageUtil.isImage(r) { return r } }
            }
        }
        return nil
    }

    public var asin: String? { header?.exthString(113) ?? header?.exthString(504) }
    public var cdeType: String? { header?.exthString(501) }

    /// Returns a copy of the file with new metadata in every header record (MOBI6 and KF8 parts).
    public func rewritingMetadata(_ meta: BookMetadata) throws -> Data {
        guard let h0 = header else { throw ShelfError("No MOBI header") }
        var records = (0..<recordCount).map(record)
        records[0] = h0.rebuilt(with: meta)
        if let kf8 = h0.exthInt(121), kf8 != 0xFFFF_FFFF, Int(kf8) < recordCount, let hk = MOBIHeader(records[Int(kf8)]) {
            records[Int(kf8)] = hk.rebuilt(with: meta)
        }
        var out = data.sub(0, 78)
        var offset = 78 + records.count * 8 + 2
        for (i, r) in records.enumerated() {
            out.appendBE32(UInt32(offset)); out.append(0); out.append(UInt8(((2 * i) >> 16) & 0xFF)); out.appendBE16(UInt16((2 * i) & 0xFFFF))
            offset += r.count
        }
        out.append(contentsOf: [0, 0])
        for r in records { out.append(r) }
        return out
    }
}

func splitAuthors(_ s: String) -> [String] {
    s.components(separatedBy: CharacterSet(charactersIn: ";&")).flatMap { $0.components(separatedBy: " and ") }
        .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
}

public struct MOBIHeader {
    public var record: Data
    public let compression: UInt16
    public let textLength: UInt32
    public let textRecordCount: UInt16
    public let encryption: UInt16
    public let headerLength: Int
    public let encoding: UInt32
    public let version: UInt32
    public let firstImageIndex: UInt32
    public let extraFlags: UInt32
    public var exth: [(UInt32, Data)] = []

    public init?(_ r: Data) {
        guard r.count >= 16 + 0x18 else { return nil }
        record = r
        compression = r.be16(0); textLength = r.be32(4); textRecordCount = r.be16(8); encryption = r.be16(12)
        guard r.sub(16, 4) == Data("MOBI".utf8) else {
            headerLength = 0; encoding = 1252; version = 0; firstImageIndex = 0xFFFF_FFFF; extraFlags = 0
            return
        }
        headerLength = Int(r.be32(20))
        encoding = r.be32(28)
        version = r.be32(36)
        firstImageIndex = r.count >= 0x70 ? r.be32(0x6C) : 0xFFFF_FFFF
        extraFlags = (headerLength >= 0xE4 && r.count >= 0xF4) ? UInt32(r.be16(0xF2)) : 0
        let exthStart = 16 + headerLength
        if r.count >= 0x84, r.be32(0x80) & 0x40 != 0, exthStart + 12 <= r.count, r.sub(exthStart, 4) == Data("EXTH".utf8) {
            let count = Int(r.be32(exthStart + 8))
            var p = exthStart + 12
            for _ in 0..<count {
                guard p + 8 <= r.count else { break }
                let type = r.be32(p), len = Int(r.be32(p + 4))
                guard len >= 8, p + len <= r.count else { break }
                exth.append((type, r.sub(p + 8, len - 8)))
                p += len
            }
        }
    }

    func decode(_ d: Data) -> String? {
        let s = encoding == 65001 ? String(data: d, encoding: .utf8) : String(data: d, encoding: .windowsCP1252)
        return s?.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\0")))
    }

    public func exthStrings(_ type: UInt32) -> [String] { exth.filter { $0.0 == type }.compactMap { decode($0.1) }.filter { !$0.isEmpty } }
    public func exthString(_ type: UInt32) -> String? { exthStrings(type).first }
    public func exthInt(_ type: UInt32) -> UInt32? {
        guard let d = exth.first(where: { $0.0 == type })?.1, d.count >= 4 else { return nil }
        return d.be32(0)
    }

    public var fullName: String? {
        guard headerLength > 0, record.count >= 0x5C else { return nil }
        let off = Int(record.be32(0x54)), len = Int(record.be32(0x58))
        guard off + len <= record.count, len > 0 else { return nil }
        return decode(record.sub(off, len))
    }

    /// Record 0 with EXTH and full name replaced.
    func rebuilt(with meta: BookMetadata) -> Data {
        guard headerLength > 0 else { return record }
        let replaced: Set<UInt32> = [100, 101, 103, 104, 105, 106, 503, 524]
        var items = exth.filter { !replaced.contains($0.0) }
        func s(_ t: UInt32, _ v: String?) { if let v, !v.isEmpty { items.append((t, Data(v.utf8))) } }
        s(503, meta.title)
        for a in meta.authors { s(100, a) }
        s(101, meta.publisher); s(103, meta.summary); s(104, meta.isbn)
        for t in meta.tags { s(105, t) }
        s(106, meta.published); s(524, meta.language)
        // Strings are written as UTF-8; force the encoding so old CP1252 files read back correctly.
        var head = record.sub(0, 16 + headerLength)
        head.setBE32(28, 65001)
        head.setBE32(0x80, head.be32(0x80) | 0x40)
        var ex = MOBIHeader.exthBlock(items)
        let title = Data(meta.title.utf8)
        head.setBE32(0x54, UInt32(head.count + ex.count))
        head.setBE32(0x58, UInt32(title.count))
        ex.append(title)
        ex.append(contentsOf: [0, 0])
        while (head.count + ex.count) % 4 != 0 { ex.append(0) }
        return head + ex
    }

    static func exthBlock(_ items: [(UInt32, Data)]) -> Data {
        var body = Data()
        for (t, d) in items { body.appendBE32(t); body.appendBE32(UInt32(d.count + 8)); body.append(d) }
        var ex = Data("EXTH".utf8)
        ex.appendBE32(UInt32(body.count + 12)); ex.appendBE32(UInt32(items.count)); ex.append(body)
        while ex.count % 4 != 0 { ex.append(0) }
        return ex
    }
}

// MARK: - PalmDOC LZ77

public enum PalmDoc {
    public static func compress(_ input: Data) -> Data {
        let src = [UInt8](input)
        let n = src.count
        var out = [UInt8](); out.reserveCapacity(n)
        var head = [Int](repeating: -1, count: 1 << 14)
        var prev = [Int](repeating: -1, count: n)
        @inline(__always) func hash(_ i: Int) -> Int { ((Int(src[i]) << 7) ^ (Int(src[i + 1]) << 4) ^ Int(src[i + 2])) & 0x3FFF }
        func insert(_ i: Int) { if i + 2 < n { let h = hash(i); prev[i] = head[h]; head[h] = i } }

        var i = 0
        while i < n {
            if i + 3 <= n {
                var bestLen = 0, bestDist = 0
                var cand = head[hash(i)]
                var steps = 0
                while cand >= 0, i - cand <= 2047, steps < 64 {
                    let maxLen = min(10, n - i, i - cand)
                    var l = 0
                    while l < maxLen, src[cand + l] == src[i + l] { l += 1 }
                    if l > bestLen { bestLen = l; bestDist = i - cand; if l == 10 { break } }
                    cand = prev[cand]; steps += 1
                }
                if bestLen >= 3 {
                    let code = 0x8000 | (bestDist << 3) | (bestLen - 3)
                    out.append(UInt8(code >> 8)); out.append(UInt8(code & 0xFF))
                    for k in 0..<bestLen { insert(i + k) }
                    i += bestLen
                    continue
                }
            }
            let c = src[i]
            if c == 0x20, i + 1 < n, src[i + 1] >= 0x40, src[i + 1] < 0x80 {
                out.append(src[i + 1] ^ 0x80)
                insert(i); insert(i + 1)
                i += 2
                continue
            }
            if c == 0 || (c >= 0x09 && c < 0x80) {
                out.append(c); insert(i); i += 1
                continue
            }
            var j = i
            while j < n, j - i < 8, !(src[j] == 0 || (src[j] >= 0x09 && src[j] < 0x80)) { j += 1 }
            out.append(UInt8(j - i))
            out.append(contentsOf: src[i..<j])
            for k in i..<j { insert(k) }
            i = j
        }
        return Data(out)
    }

    public static func decompress(_ input: Data) -> Data {
        let src = [UInt8](input)
        var out = [UInt8]()
        var i = 0
        while i < src.count {
            let c = src[i]; i += 1
            if c >= 1, c <= 8 {
                let end = min(src.count, i + Int(c)); out.append(contentsOf: src[i..<end]); i = end
            } else if c < 0x80 {
                out.append(c)
            } else if c >= 0xC0 {
                out.append(0x20); out.append(c ^ 0x80)
            } else if i < src.count {
                let code = (Int(c) << 8) | Int(src[i]); i += 1
                let dist = (code >> 3) & 0x7FF, len = (code & 7) + 3
                guard dist > 0, dist <= out.count else { continue }
                for _ in 0..<len { out.append(out[out.count - dist]) }
            }
        }
        return Data(out)
    }
}
