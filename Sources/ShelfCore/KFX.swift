import Foundation

// Amazon KFX ("KF10") reading: Ion binary values inside a CONT container of fragments.
// Only DRM-free containers (Send-to-Kindle personal documents) are supported; DRMION files are refused.

// MARK: - Ion values

public indirect enum Ion: CustomStringConvertible {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case symbol(String)
    case string(String)
    case blob(Data)
    case list([Ion])
    case sexp([Ion])
    case structure([String: Ion])
    case annotated([String], Ion)

    public var value: Ion { if case .annotated(_, let v) = self { return v.value } else { return self } }
    public var annotations: [String] { if case .annotated(let a, _) = self { return a } else { return [] } }

    public subscript(key: String) -> Ion? { if case .structure(let s) = value { return s[key] } else { return nil } }
    public var fields: [String: Ion] { if case .structure(let s) = value { return s } else { return [:] } }
    public var list: [Ion] {
        switch value { case .list(let l), .sexp(let l): return l; default: return [] }
    }
    /// String or symbol text.
    public var text: String? {
        switch value { case .string(let s), .symbol(let s): return s; default: return nil }
    }
    public var int: Int? {
        switch value { case .int(let i): return i; case .double(let d): return Int(d); default: return nil }
    }
    public var number: Double? {
        switch value { case .int(let i): return Double(i); case .double(let d): return d; default: return nil }
    }
    public var bool: Bool? { if case .bool(let b) = value { return b } else { return nil } }

    public var description: String { render(depth: 0, limit: 6) }

    public func render(depth: Int, limit: Int) -> String {
        let pad = String(repeating: "  ", count: depth + 1)
        switch self {
        case .null: return "null"
        case .bool(let b): return "\(b)"
        case .int(let i): return "\(i)"
        case .double(let d): return "\(d)"
        case .symbol(let s): return s
        case .string(let s): return "\"" + (s.count > 120 ? String(s.prefix(120)) + "…" : s) + "\""
        case .blob(let d): return "<blob \(d.count)>"
        case .annotated(let a, let v): return a.joined(separator: "::") + "::" + v.render(depth: depth, limit: limit)
        case .list(let l), .sexp(let l):
            if l.isEmpty { return "[]" }
            if depth >= limit { return "[…\(l.count)]" }
            let shown = l.prefix(12).map { pad + $0.render(depth: depth + 1, limit: limit) }
            return "[\n" + shown.joined(separator: ",\n") + (l.count > 12 ? ",\n\(pad)…(\(l.count) total)" : "") + "]"
        case .structure(let s):
            if s.isEmpty { return "{}" }
            if depth >= limit { return "{…}" }
            return "{\n" + s.keys.sorted().map { pad + $0 + ": " + s[$0]!.render(depth: depth + 1, limit: limit) }.joined(separator: ",\n") + "}"
        }
    }
}

// MARK: - Ion binary reader

struct IonSymbols {
    static let system = ["$ion", "$ion_1_0", "$ion_symbol_table", "name", "version", "imports", "symbols", "max_id", "$ion_shared_symbol_table"]
    var names: [String]

    /// System symbols, then the YJ_symbols shared table (named "$<id>") up to `yjMaxID`.
    init(yjMaxID: Int = 900) {
        names = [""] + Self.system + (10..<max(10, yjMaxID + 1)).map { "$\($0)" }
    }

    func name(_ id: Int) -> String { id < names.count ? names[id] : "$\(id)" }
}

struct IonReader {
    let d: [UInt8]
    var p: Int
    let end: Int
    let syms: IonSymbols

    init(_ bytes: [UInt8], from: Int = 0, to: Int? = nil, symbols: IonSymbols) {
        d = bytes; p = from; end = min(to ?? bytes.count, bytes.count); syms = symbols
    }

    var atEnd: Bool { p >= end }

    mutating func byte() throws -> UInt8 {
        guard p < end else { throw ShelfError("Truncated Ion data") }
        defer { p += 1 }
        return d[p]
    }

    mutating func varUInt() throws -> Int {
        var v = 0
        while true {
            let b = try byte()
            v = (v << 7) | Int(b & 0x7F)
            if b & 0x80 != 0 { return v }
        }
    }

    mutating func varInt() throws -> Int {
        var b = try byte()
        let negative = b & 0x40 != 0
        var v = Int(b & 0x3F)
        while b & 0x80 == 0 {
            b = try byte()
            v = (v << 7) | Int(b & 0x7F)
        }
        return negative ? -v : v
    }

    mutating func uint(_ n: Int) throws -> Int {
        var v = 0
        for _ in 0..<n { v = (v &<< 8) | Int(try byte()) }
        return v
    }

    /// Reads the next value; skips version markers and NOP padding. Returns nil at the end.
    mutating func next() throws -> Ion? {
        while p < end {
            if p + 4 <= end, d[p] == 0xE0, d[p + 1] == 0x01, d[p + 2] == 0x00, d[p + 3] == 0xEA { p += 4; continue }
            if let v = try value() { return v }
        }
        return nil
    }

    /// One value, or nil for NOP padding.
    mutating func value() throws -> Ion? {
        let td = try byte()
        let t = td >> 4
        var l = Int(td & 0x0F)
        if l == 15 { return t == 0 ? nil : .null } // typed nulls
        if t == 1 { return .bool(l == 1) }
        if l == 14 { l = try varUInt() }
        if t == 13, l == 1 { l = try varUInt() } // sorted struct
        let start = p, stop = p + l
        guard stop <= end else { throw ShelfError("Truncated Ion value") }
        defer { p = stop }
        switch t {
        case 0: return nil
        case 2: return .int(try uint(l))
        case 3: return .int(-(try uint(l)))
        case 4:
            if l == 0 { return .double(0) }
            let bits = try uint(l)
            return .double(l == 4 ? Double(Float(bitPattern: UInt32(truncatingIfNeeded: bits))) : Double(bitPattern: UInt64(bitPattern: Int64(bits))))
        case 5:
            if l == 0 { return .double(0) }
            let exp = try varInt()
            var coef = 0, neg = false
            if p < stop {
                let first = try byte()
                neg = first & 0x80 != 0
                coef = Int(first & 0x7F)
                while p < stop { coef = (coef << 8) | Int(try byte()) }
            }
            let v = Double(neg ? -coef : coef) * pow(10, Double(exp))
            return .double((v * 1e6).rounded() / 1e6)
        case 6: return .string("")  // timestamps aren't needed
        case 7: return .symbol(syms.name(try uint(l)))
        case 8: return .string(String(decoding: d[start..<stop], as: UTF8.self))
        case 9, 10: return .blob(Data(d[start..<stop]))
        case 11, 12:
            var sub = IonReader(d, from: start, to: stop, symbols: syms)
            var items: [Ion] = []
            while !sub.atEnd { if let v = try sub.value() { items.append(v) } }
            return t == 11 ? .list(items) : .sexp(items)
        case 13:
            var sub = IonReader(d, from: start, to: stop, symbols: syms)
            var s: [String: Ion] = [:]
            while !sub.atEnd {
                let key = syms.name(try sub.varUInt())
                if let v = try sub.value() { s[key] = v }
            }
            return .structure(s)
        case 14:
            let annLen = try varUInt()
            let annEnd = p + annLen
            var anns: [String] = []
            while p < annEnd { anns.append(syms.name(try varUInt())) }
            return .annotated(anns, try value() ?? .null)
        default:
            throw ShelfError("Bad Ion type \(t)")
        }
    }
}

// MARK: - KFX container

public struct KFXContainer {
    public static let rawTypes: Set<String> = ["$417", "$418"]

    /// fragments[type][id]
    public private(set) var fragments: [String: [String: Ion]] = [:]
    /// Raw media (images, fonts) by fragment id.
    public private(set) var raw: [String: Data] = [:]
    /// Fragment ids in container order, per type.
    public private(set) var order: [String: [String]] = [:]

    public static func isDRMProtected(_ head: Data) -> Bool { head.starts(with: [0xEA, 0x44, 0x52, 0x4D, 0x49, 0x4F, 0x4E, 0xEE]) }
    public static func isKFX(_ head: Data) -> Bool { head.starts(with: Array("CONT".utf8)) }

    public init(url: URL) throws { try self.init(data: Data(contentsOf: url)) }

    public init(data: Data) throws {
        if Self.isDRMProtected(data) { throw ShelfError("This book is DRM-protected") }
        guard Self.isKFX(data), data.count >= 18 else { throw ShelfError("Not a KFX file") }
        let b = [UInt8](data)
        func u32(_ o: Int) -> Int { Int(b[o]) | Int(b[o + 1]) << 8 | Int(b[o + 2]) << 16 | Int(b[o + 3]) << 24 }
        func u64(_ o: Int) -> Int { u32(o) | u32(o + 4) << 32 }
        let headerLen = u32(6), infoOff = u32(10), infoLen = u32(14)
        guard infoOff + infoLen <= b.count else { throw ShelfError("Corrupt KFX header") }

        var syms = IonSymbols()
        var r = IonReader(b, from: infoOff, to: infoOff + infoLen, symbols: syms)
        guard let info = try r.next() else { throw ShelfError("Corrupt KFX header") }
        if let drm = info["$411"]?.int, drm != 0 { throw ShelfError("This book is DRM-protected") }
        if let comp = info["$410"]?.int, comp != 0 { throw ShelfError("Compressed KFX isn’t supported") }

        if let off = info["$415"]?.int, let len = info["$416"]?.int, len > 0, off + len <= b.count {
            var sr = IonReader(b, from: off, to: off + len, symbols: IonSymbols(yjMaxID: 0))
            if let table = try sr.next() {
                var yjMax = 9
                for imp in table["imports"]?.list ?? [] where imp["name"]?.text == "YJ_symbols" {
                    yjMax = imp["max_id"]?.int ?? yjMax
                }
                syms = IonSymbols(yjMaxID: yjMax)
                syms.names += (table["symbols"]?.list ?? []).map { $0.text ?? "" }
            }
        }

        guard let idxOff = info["$413"]?.int, let idxLen = info["$414"]?.int else { throw ShelfError("KFX has no index") }
        var o = idxOff
        while o + 24 <= idxOff + idxLen, o + 24 <= b.count {
            let id = syms.name(u32(o)), type = syms.name(u32(o + 4))
            let start = headerLen + u64(o + 8), len = u64(o + 16)
            o += 24
            guard start + 10 <= b.count, start + len <= b.count, b[start..<start + 4].elementsEqual("ENTY".utf8) else { continue }
            let payload = start + u32(start + 6)
            if Self.rawTypes.contains(type) {
                raw[id] = Data(b[payload..<start + len])
            } else {
                var er = IonReader(b, from: payload, to: start + len, symbols: syms)
                guard let v = try? er.next() else { continue }
                fragments[type, default: [:]][id] = v.value
            }
            order[type, default: []].append(id)
        }
    }

    public func fragment(_ type: String, _ id: String) -> Ion? { fragments[type]?[id] }
    public func all(_ type: String) -> [(String, Ion)] {
        (order[type] ?? []).compactMap { id in fragments[type]?[id].map { (id, $0) } }
    }
}
