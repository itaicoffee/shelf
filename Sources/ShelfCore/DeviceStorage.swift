import Foundation
import IOKit

/// Path-based access to a Kindle's storage. Paths are relative to the device root, e.g. "documents/Shelf/x.mobi".
public protocol DeviceStorage: AnyObject {
    var manifestPath: String { get }
    var supportsThumbnails: Bool { get }
    var freeSpace: Int64? { get }
    var totalSpace: Int64? { get }
    func exists(_ path: String) -> Bool
    func read(_ path: String) -> Data?
    func readHead(_ path: String, bytes: Int) -> Data?
    /// Writes (replacing any existing file), creating parent folders.
    func write(_ data: Data, to path: String) throws
    func copyIn(_ local: URL, to path: String) throws
    func copyOut(_ path: String, to local: URL) throws
    /// A local URL for the file when the device is a mounted volume (lets imports skip a temp copy).
    func localURL(_ path: String) -> URL?
    func delete(_ path: String)
    /// Recursive file list under `dir`, skipping hidden entries, `.sdr` sidecars and `dictionaries`.
    func listFiles(under dir: String) -> [String]
}

// MARK: - Mounted volume (USB mass storage Kindles)

public final class VolumeStorage: DeviceStorage {
    public let root: URL
    public init(root: URL) { self.root = root }

    public var manifestPath: String { ".shelf/manifest.json" }
    public var supportsThumbnails: Bool { exists("system/thumbnails") }
    public var freeSpace: Int64? {
        (try? root.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity).map { Int64($0) }
    }

    public var totalSpace: Int64? {
        (try? root.resourceValues(forKeys: [.volumeTotalCapacityKey]).volumeTotalCapacity).map { Int64($0) }
    }

    func url(_ p: String) -> URL { root.appendingPathComponent(p) }
    public func exists(_ p: String) -> Bool { FileManager.default.fileExists(atPath: url(p).path) }
    public func read(_ p: String) -> Data? { try? Data(contentsOf: url(p)) }
    public func readHead(_ p: String, bytes: Int) -> Data? {
        guard let h = try? FileHandle(forReadingFrom: url(p)) else { return nil }
        defer { try? h.close() }
        return try? h.read(upToCount: bytes)
    }
    public func write(_ d: Data, to p: String) throws {
        try FileManager.default.createDirectory(at: url(p).deletingLastPathComponent(), withIntermediateDirectories: true)
        try d.write(to: url(p), options: .atomic)
    }
    public func copyIn(_ local: URL, to p: String) throws {
        let fm = FileManager.default, dest = url(p)
        try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        let tmp = dest.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).part")
        try fm.copyItem(at: local, to: tmp)
        if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
        try fm.moveItem(at: tmp, to: dest)
    }
    public func copyOut(_ p: String, to local: URL) throws { try FileManager.default.copyItem(at: url(p), to: local) }
    public func localURL(_ p: String) -> URL? { url(p) }
    public func delete(_ p: String) { try? FileManager.default.removeItem(at: url(p)) }
    public func listFiles(under dir: String) -> [String] {
        let base = url(dir)
        guard let e = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return [] }
        var out: [String] = []
        let rootPath = root.standardizedFileURL.path
        while let u = e.nextObject() as? URL {
            let name = u.lastPathComponent
            if u.pathExtension.lowercased() == "sdr" || name == "dictionaries" { e.skipDescendants(); continue }
            var isDir: ObjCBool = false
            FileManager.default.fileExists(atPath: u.path, isDirectory: &isDir)
            if !isDir.boolValue { out.append(String(u.standardizedFileURL.path.dropFirst(rootPath.count + 1))) }
        }
        return out
    }
}

// MARK: - MTP (2024+ Kindles)

public final class MTPStorage: DeviceStorage {
    public let device: MTPDevice
    let storage: UInt32
    private var childCache: [UInt32: [MTPDevice.Object]] = [:]
    static let root: UInt32 = 0xFFFF_FFFF

    public init(device: MTPDevice) throws {
        guard let s = try device.storageIDs().first else { throw ShelfError("Kindle storage isn’t available — unlock the Kindle and try again") }
        self.device = device
        storage = s
    }

    /// Opens the Kindle with the given IORegistry entry ID.
    public convenience init(registryID: UInt64) throws {
        let svc = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(registryID))
        guard svc != 0 else { throw ShelfError("Kindle disconnected") }
        defer { IOObjectRelease(svc) }
        try self.init(device: MTPDevice(service: svc))
    }

    public var manifestPath: String { "documents/.shelf/manifest.json" }
    public var supportsThumbnails: Bool { false }
    public var freeSpace: Int64? { (try? device.storageInfo(storage)).map { Int64($0.free) } }
    public var totalSpace: Int64? { (try? device.storageInfo(storage)).map { Int64($0.capacity) } }

    func children(_ parent: UInt32) -> [MTPDevice.Object] {
        if let c = childCache[parent] { return c }
        let c = (try? device.children(storage: storage, parent: parent)) ?? []
        childCache[parent] = c
        return c
    }

    func object(_ path: String) -> MTPDevice.Object? {
        var parent = Self.root
        var obj: MTPDevice.Object?
        for comp in path.split(separator: "/") {
            guard let o = children(parent).first(where: { $0.name == comp }) else { return nil }
            obj = o; parent = o.handle
        }
        return obj
    }

    func folder(_ path: String, create: Bool) throws -> UInt32 {
        var parent = Self.root
        for comp in path.split(separator: "/").map(String.init) {
            if let o = children(parent).first(where: { $0.name == comp && $0.isFolder }) { parent = o.handle; continue }
            guard create else { throw ShelfError("No folder \(path)") }
            let h = try device.upload(Data(), name: comp, storage: storage, parent: parent, folder: true)
            childCache[parent] = nil
            parent = h
        }
        return parent
    }

    public func exists(_ p: String) -> Bool { object(p) != nil }
    public func read(_ p: String) -> Data? { object(p).flatMap { try? device.read($0.handle) } }
    public func readHead(_ p: String, bytes: Int) -> Data? { object(p).flatMap { try? device.readHead($0.handle, bytes: bytes) } }

    public func write(_ d: Data, to p: String) throws {
        let dir = (p as NSString).deletingLastPathComponent, name = (p as NSString).lastPathComponent
        let parent = try folder(dir, create: true)
        if let old = children(parent).first(where: { $0.name == name }) { try device.delete(old.handle) }
        try device.upload(d, name: name, storage: storage, parent: parent)
        childCache[parent] = nil
    }

    public func copyIn(_ local: URL, to p: String) throws { try write(Data(contentsOf: local), to: p) }

    public func copyOut(_ p: String, to local: URL) throws {
        guard let o = object(p) else { throw ShelfError("Not on Kindle: \(p)") }
        try device.download(o.handle, to: local)
    }

    public func localURL(_ p: String) -> URL? { nil }

    public func delete(_ p: String) {
        guard let o = object(p) else { return }
        try? device.delete(o.handle)
        childCache[o.parent] = nil
    }

    public func listFiles(under dir: String) -> [String] {
        guard let start = dir.isEmpty ? Self.root : object(dir)?.handle else { return [] }
        var out: [String] = []
        func walk(_ h: UInt32, _ prefix: String) {
            for o in children(h) where !o.name.hasPrefix(".") {
                if o.isFolder {
                    if o.name.lowercased().hasSuffix(".sdr") || o.name == "dictionaries" { continue }
                    walk(o.handle, prefix + o.name + "/")
                } else {
                    out.append(prefix + o.name)
                }
            }
        }
        walk(start, dir.isEmpty ? "" : dir + "/")
        return out
    }
}
