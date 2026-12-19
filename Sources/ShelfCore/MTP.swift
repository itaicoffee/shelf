import Foundation
import IOKit
import IOUSBHost

/// Minimal MTP (PTP-over-USB) client built on IOUSBHost. Synchronous; use from one background thread at a time.
/// Newer Kindles (2024+) only expose their storage this way instead of as a USB drive.
public final class MTPDevice {
    public struct Object {
        public let handle: UInt32
        public let storage: UInt32
        public let format: UInt16
        public let size: UInt64
        public let parent: UInt32
        public let name: String
        public var isFolder: Bool { format == 0x3001 }
    }

    public struct Info {
        public var manufacturer = "", model = "", version = "", serial = ""
        public var operations: Set<UInt16> = []
    }

    enum Op: UInt16 {
        case getDeviceInfo = 0x1001, openSession = 0x1002, closeSession = 0x1003, getStorageIDs = 0x1004,
             getStorageInfo = 0x1005, getObjectHandles = 0x1007, getObjectInfo = 0x1008, getObject = 0x1009,
             deleteObject = 0x100B, sendObjectInfo = 0x100C, sendObject = 0x100D, getPartialObject = 0x101B
    }

    private let iface: IOUSBHostInterface
    private let bulkIn: IOUSBHostPipe, bulkOut: IOUSBHostPipe
    private let maxPacket: Int
    private var tid: UInt32 = .max  // OpenSession must use transaction ID 0
    public private(set) var info = Info()
    public let registryID: UInt64

    // MARK: Discovery

    /// IOKit services for MTP interfaces (interface string "MTP", or Amazon's vendor-specific interface).
    public static func interfaceServices(vendorID: Int? = nil) -> [io_service_t] {
        let match = IOServiceMatching("IOUSBHostInterface") as NSMutableDictionary
        if let vendorID { match[kIOPropertyMatchKey] = ["idVendor": NSNumber(value: vendorID)] }
        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, match, &iter) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iter) }
        var out: [io_service_t] = []
        while case let s = IOIteratorNext(iter), s != 0 {
            if isMTPInterface(s) { out.append(s) } else { IOObjectRelease(s) }
        }
        return out
    }

    static func property(_ s: io_service_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(s, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    public static func isMTPInterface(_ s: io_service_t) -> Bool {
        if (property(s, "kUSBString") as? String)?.uppercased() == "MTP" { return true }
        let cls = property(s, "bInterfaceClass") as? Int, sub = property(s, "bInterfaceSubClass") as? Int
        return cls == 6 && sub == 1 // PTP still-image class
    }

    public static func productName(_ s: io_service_t) -> String? {
        var parent: io_registry_entry_t = 0
        guard IORegistryEntryGetParentEntry(s, kIOServicePlane, &parent) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(parent) }
        return property(parent, "USB Product Name") as? String ?? property(parent, "kUSBProductString") as? String
    }

    // MARK: Session

    public init(service: io_service_t) throws {
        var rid: UInt64 = 0
        IORegistryEntryGetRegistryEntryID(service, &rid)
        registryID = rid
        iface = try IOUSBHostInterface(__ioService: service, options: [], queue: nil, interestHandler: nil)
        var inPipe: IOUSBHostPipe?, outPipe: IOUSBHostPipe?, mps = 512
        let config = iface.configurationDescriptor, idesc = iface.interfaceDescriptor
        var cur = UnsafePointer<IOUSBDescriptorHeader>(OpaquePointer(idesc))
        while let ep = IOUSBGetNextEndpointDescriptor(config, idesc, cur) {
            cur = UnsafePointer<IOUSBDescriptorHeader>(OpaquePointer(ep))
            let addr = ep.pointee.bEndpointAddress, type = ep.pointee.bmAttributes & 0x3
            guard type == 2 else { continue } // bulk only; we poll nothing on the interrupt pipe
            let pipe = try iface.copyPipe(withAddress: Int(addr))
            if addr & 0x80 != 0 { inPipe = pipe } else { outPipe = pipe; mps = Int(UInt16(littleEndian: ep.pointee.wMaxPacketSize) & 0x7FF) }
        }
        guard let inPipe, let outPipe else { throw ShelfError("MTP device has no bulk endpoints") }
        bulkIn = inPipe; bulkOut = outPipe; maxPacket = max(mps, 64)
        try open()
    }

    deinit { close() }

    private func open() throws {
        let r = try transact(.openSession, [1])
        guard r.code == 0x2001 || r.code == 0x201E else { throw ShelfError(String(format: "MTP OpenSession failed (0x%04x)", r.code)) }
        let d = try transact(.getDeviceInfo, []).data
        var p = PTPReader(d)
        _ = p.u16(); _ = p.u32(); _ = p.u16(); _ = p.string(); _ = p.u16()
        info.operations = Set(p.u16Array())
        _ = p.u16Array(); _ = p.u16Array(); _ = p.u16Array(); _ = p.u16Array()
        info.manufacturer = p.string(); info.model = p.string(); info.version = p.string(); info.serial = p.string()
    }

    public func close() {
        _ = try? transact(.closeSession, [])
        iface.destroy()
    }

    // MARK: Storage & objects

    public func storageIDs() throws -> [UInt32] {
        var p = PTPReader(try transact(.getStorageIDs, []).data)
        return p.u32Array().filter { $0 & 0xFFFF != 0 } // skip storages that aren't mounted
    }

    public func storageInfo(_ id: UInt32) throws -> (capacity: UInt64, free: UInt64, label: String) {
        var p = PTPReader(try transact(.getStorageInfo, [id]).data)
        _ = p.u16(); _ = p.u16(); _ = p.u16()
        let cap = p.u64(), free = p.u64()
        _ = p.u32()
        return (cap, free, p.string())
    }

    public func children(storage: UInt32, parent: UInt32) throws -> [Object] {
        var p = PTPReader(try transact(.getObjectHandles, [storage, 0, parent]).data)
        return try p.u32Array().map(objectInfo)
    }

    public func objectInfo(_ h: UInt32) throws -> Object {
        var p = PTPReader(try transact(.getObjectInfo, [h]).data)
        let storage = p.u32(), format = p.u16(); _ = p.u16()
        let size = p.u32()
        _ = p.u16(); _ = p.u32(); _ = p.u32(); _ = p.u32(); _ = p.u32(); _ = p.u32(); _ = p.u32()
        let parent = p.u32()
        _ = p.u16(); _ = p.u32(); _ = p.u32()
        return Object(handle: h, storage: storage, format: format, size: UInt64(size), parent: parent, name: p.string())
    }

    public func download(_ h: UInt32, to url: URL) throws {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let fh = try FileHandle(forWritingTo: url)
        defer { try? fh.close() }
        let r = try transact(.getObject, [h], sink: { fh.write($0) })
        guard r.code == 0x2001 else { throw ShelfError(String(format: "MTP download failed (0x%04x)", r.code)) }
    }

    public func read(_ h: UInt32) throws -> Data {
        let r = try transact(.getObject, [h])
        guard r.code == 0x2001 else { throw ShelfError(String(format: "MTP read failed (0x%04x)", r.code)) }
        return r.data
    }

    /// First `bytes` of an object (falls back to a full read if the device lacks GetPartialObject).
    public func readHead(_ h: UInt32, bytes: Int) throws -> Data {
        if info.operations.contains(Op.getPartialObject.rawValue) {
            let r = try transact(.getPartialObject, [h, 0, UInt32(bytes)])
            if r.code == 0x2001 { return r.data }
        }
        return try read(h).prefix(bytes)
    }

    @discardableResult
    public func upload(_ data: Data, name: String, storage: UInt32, parent: UInt32, folder: Bool = false) throws -> UInt32 {
        var w = PTPWriter()
        w.u32(storage); w.u16(folder ? 0x3001 : 0x3000); w.u16(0); w.u32(UInt32(data.count))
        w.u16(0); w.u32(0); w.u32(0); w.u32(0); w.u32(0); w.u32(0); w.u32(0)
        w.u32(parent); w.u16(folder ? 1 : 0); w.u32(0); w.u32(0)
        w.string(name); w.string(""); w.string(""); w.string("")
        let r = try transact(.sendObjectInfo, [storage, parent], dataOut: w.data)
        guard r.code == 0x2001, r.params.count >= 3 else { throw ShelfError(String(format: "MTP SendObjectInfo failed (0x%04x)", r.code)) }
        if !folder {
            let r2 = try transact(.sendObject, [], dataOut: data)
            guard r2.code == 0x2001 else { throw ShelfError(String(format: "MTP SendObject failed (0x%04x)", r2.code)) }
        }
        return r.params[2]
    }

    public func delete(_ h: UInt32) throws {
        let r = try transact(.deleteObject, [h, 0])
        guard r.code == 0x2001 else { throw ShelfError(String(format: "MTP delete failed (0x%04x)", r.code)) }
    }

    // MARK: Transport

    struct Response { var code: UInt16; var params: [UInt32]; var data: Data }

    private func transact(_ op: Op, _ params: [UInt32], dataOut: Data? = nil, sink: ((Data) -> Void)? = nil) throws -> Response {
        tid &+= 1
        var cmd = PTPWriter()
        cmd.u32(UInt32(12 + 4 * params.count)); cmd.u16(1); cmd.u16(op.rawValue); cmd.u32(tid)
        params.forEach { cmd.u32($0) }
        try write(cmd.data)

        if let dataOut {
            var hdr = PTPWriter()
            hdr.u32(UInt32(12 + dataOut.count)); hdr.u16(2); hdr.u16(op.rawValue); hdr.u32(tid)
            let total = hdr.data.count + dataOut.count
            let chunk = 1 << 20
            var first = hdr.data + dataOut.prefix(chunk - hdr.data.count)
            var sent = dataOut.count >= chunk - hdr.data.count ? chunk - hdr.data.count : dataOut.count
            try write(first)
            first = Data()
            while sent < dataOut.count {
                let n = min(chunk, dataOut.count - sent)
                try write(dataOut.subdata(in: sent..<(sent + n)))
                sent += n
            }
            if total % maxPacket == 0 { try write(Data()) } // zero-length packet terminates the transfer
        }

        var data = Data()
        while true {
            let (type, code, payload) = try readContainer(sink: sink)
            if type == 2 { if sink == nil { data = payload }; continue }
            if type == 3 {
                var p = PTPReader(payload)
                var ps: [UInt32] = []
                while p.remaining >= 4 { ps.append(p.u32()) }
                return Response(code: code, params: ps, data: data)
            }
        }
    }

    private func write(_ d: Data) throws {
        var n = 0
        guard !d.isEmpty else { try bulkOut.__sendIORequest(with: nil, bytesTransferred: &n, completionTimeout: 30); return }
        let buf = try iface.ioData(withCapacity: d.count)
        d.withUnsafeBytes { buf.replaceBytes(in: NSRange(location: 0, length: d.count), withBytes: $0.baseAddress!) }
        try bulkOut.__sendIORequest(with: buf, bytesTransferred: &n, completionTimeout: 30)
    }

    private lazy var readBuffer: NSMutableData? = try? iface.ioData(withCapacity: 1 << 20)

    private func readChunk() throws -> Data {
        guard let buf = readBuffer else { throw ShelfError("MTP buffer allocation failed") }
        var n = 0
        try bulkIn.__sendIORequest(with: buf, bytesTransferred: &n, completionTimeout: 30)
        return Data(bytes: buf.bytes, count: n)
    }

    /// Reads one container; data payloads are streamed to `sink` when given.
    private func readContainer(sink: ((Data) -> Void)?) throws -> (UInt16, UInt16, Data) {
        var first = try readChunk()
        while first.isEmpty { first = try readChunk() } // stray zero-length packet
        guard first.count >= 12 else { throw ShelfError("Short MTP container") }
        let length = Int(first.le32(0)), type = first.le16(4), code = first.le16(6)
        var got = first.count
        var payload = first.subdata(in: 12..<first.count)
        if let sink, type == 2 { sink(payload); payload = Data() }
        while got < length {
            let more = try readChunk()
            if more.isEmpty { break }
            got += more.count
            if let sink, type == 2 { sink(more) } else { payload.append(more) }
        }
        return (type, code, payload)
    }
}

struct PTPReader {
    let d: Data
    var i = 0
    init(_ d: Data) { self.d = d }
    var remaining: Int { d.count - i }
    mutating func u8() -> UInt8 { guard i < d.count else { return 0 }; defer { i += 1 }; return d.u8(i) }
    mutating func u16() -> UInt16 { guard i + 2 <= d.count else { i = d.count; return 0 }; defer { i += 2 }; return d.le16(i) }
    mutating func u32() -> UInt32 { guard i + 4 <= d.count else { i = d.count; return 0 }; defer { i += 4 }; return d.le32(i) }
    mutating func u64() -> UInt64 { UInt64(u32()) | UInt64(u32()) << 32 }
    mutating func u16Array() -> [UInt16] { (0..<Int(u32())).map { _ in u16() } }
    mutating func u32Array() -> [UInt32] { (0..<Int(u32())).map { _ in u32() } }
    mutating func string() -> String {
        let n = Int(u8())
        guard n > 0 else { return "" }
        var units: [UInt16] = []
        for _ in 0..<n { units.append(u16()) }
        if units.last == 0 { units.removeLast() }
        return String(decoding: units, as: UTF16.self)
    }
}

struct PTPWriter {
    var data = Data()
    mutating func u16(_ v: UInt16) { data.appendLE16(v) }
    mutating func u32(_ v: UInt32) { data.appendLE32(v) }
    mutating func string(_ s: String) {
        guard !s.isEmpty else { data.append(0); return }
        let units = Array(s.utf16.prefix(254)) + [0]
        data.append(UInt8(units.count))
        units.forEach { u16($0) }
    }
}
