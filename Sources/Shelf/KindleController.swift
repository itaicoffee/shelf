import SwiftUI
import IOKit
import ShelfCore

@MainActor @Observable
final class KindleController {
    enum Kind: Equatable {
        case volume(URL)   // USB mass storage Kindles
        case mtp(UInt64)   // 2024+ Kindles (IORegistry entry ID of the MTP interface)
    }

    struct Device: Equatable {
        let kind: Kind
        var name: String
        var free: Int64
        var total: Int64
        var isMTP: Bool { if case .mtp = kind { true } else { false } }
    }

    private(set) var device: Device?
    private(set) var syncing = false
    private(set) var progress: Double = 0
    private(set) var message = ""
    private(set) var lastSummary: String?
    private(set) var lastSync: Date?
    private(set) var failures: [String] = []

    static let amazonVendorID = 0x1949

    @ObservationIgnored private let store: LibraryStore
    @ObservationIgnored private var pending = false
    @ObservationIgnored private var debounce: Task<Void, Never>?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var notifyPort: IONotificationPortRef?
    @ObservationIgnored private var addedIter: io_iterator_t = 0
    @ObservationIgnored private var removedIter: io_iterator_t = 0

    init(store: LibraryStore) {
        self.store = store
        guard ProcessInfo.processInfo.environment["SHELF_NO_KINDLE"] == nil else { return }
        let nc = NSWorkspace.shared.notificationCenter
        observers.append(nc.addObserver(forName: NSWorkspace.didMountNotification, object: nil, queue: .main) { [weak self] n in
            guard let url = n.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
            MainActor.assumeIsolated { self?.considerVolume(url) }
        })
        for name in [NSWorkspace.didUnmountNotification, NSWorkspace.willUnmountNotification] {
            observers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] n in
                guard let url = n.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
                MainActor.assumeIsolated {
                    if self?.device?.kind == .volume(url) || self?.device?.kind == .volume(url.standardizedFileURL) { self?.device = nil }
                }
            })
        }
        store.onChange = { [weak self] in self?.libraryChanged() }
        Task { @MainActor in
            if let override = ProcessInfo.processInfo.environment["SHELF_KINDLE_PATH"] {
                considerVolume(URL(fileURLWithPath: override))
                return
            }
            for v in FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: [.skipHiddenVolumes]) ?? [] {
                considerVolume(v)
            }
            watchUSB()
        }
    }

    // MARK: Detection

    private func considerVolume(_ url: URL) {
        guard device == nil, KindleSync.isKindle(url) else { return }
        attach(Device(kind: .volume(url), name: volumeName(url), free: 0, total: 0))
    }

    private func volumeName(_ url: URL) -> String {
        let v = (try? String(contentsOf: url.appendingPathComponent("system/version.txt"), encoding: .utf8)) ?? ""
        return v.contains("Kindle") ? "Kindle" : url.lastPathComponent
    }

    /// IOKit notifications for Amazon MTP interfaces appearing/disappearing.
    private func watchUSB() {
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        notifyPort = port
        IONotificationPortSetDispatchQueue(port, .main)
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        func matching() -> CFDictionary {
            let m = IOServiceMatching("IOUSBHostInterface") as NSMutableDictionary
            m[kIOPropertyMatchKey] = ["idVendor": NSNumber(value: Self.amazonVendorID)] // plain idVendor keys don't match interface nubs
            return m
        }
        let onAdd: IOServiceMatchingCallback = { ctx, iter in
            let me = Unmanaged<KindleController>.fromOpaque(ctx!).takeUnretainedValue()
            MainActor.assumeIsolated { me.drainAdded(iter) }
        }
        let onRemove: IOServiceMatchingCallback = { ctx, iter in
            let me = Unmanaged<KindleController>.fromOpaque(ctx!).takeUnretainedValue()
            MainActor.assumeIsolated { me.drainRemoved(iter) }
        }
        IOServiceAddMatchingNotification(port, kIOFirstMatchNotification, matching(), onAdd, ctx, &addedIter)
        drainAdded(addedIter) // also arms the notification
        IOServiceAddMatchingNotification(port, kIOTerminatedNotification, matching(), onRemove, ctx, &removedIter)
        drainRemoved(removedIter)
    }

    private func drainAdded(_ iter: io_iterator_t) {
        while case let s = IOIteratorNext(iter), s != 0 {
            defer { IOObjectRelease(s) }
            guard device == nil, MTPDevice.isMTPInterface(s) else { continue }
            var id: UInt64 = 0
            IORegistryEntryGetRegistryEntryID(s, &id)
            attach(Device(kind: .mtp(id), name: MTPDevice.productName(s) ?? "Kindle", free: 0, total: 0))
        }
    }

    private func drainRemoved(_ iter: io_iterator_t) {
        while case let s = IOIteratorNext(iter), s != 0 {
            var id: UInt64 = 0
            IORegistryEntryGetRegistryEntryID(s, &id)
            IOObjectRelease(s)
            if device?.kind == .mtp(id) { device = nil }
        }
    }

    private func attach(_ d: Device) {
        device = d
        if Prefs.autoSync { sync() } else { refreshSpace() }
    }

    nonisolated private static func openStorage(_ kind: Kind) throws -> DeviceStorage {
        switch kind {
        case .volume(let url): return VolumeStorage(root: url)
        case .mtp(let id): return try MTPStorage(registryID: id)
        }
    }

    private func refreshSpace() {
        guard let kind = device?.kind, !syncing else { return }
        Task {
            let space = await Task.detached { () -> (Int64?, Int64?)? in
                guard let s = try? Self.openStorage(kind) else { return nil }
                return (s.freeSpace, s.totalSpace)
            }.value
            if let space, device?.kind == kind { device?.free = space.0 ?? 0; device?.total = space.1 ?? 0 }
        }
    }

    // MARK: Sync

    private func libraryChanged() {
        guard device != nil, Prefs.autoSync else { return }
        if syncing { pending = true; return }
        debounce?.cancel()
        debounce = Task { try? await Task.sleep(for: .seconds(3)); if !Task.isCancelled { sync() } }
    }

    func sync() {
        guard let device else { return }
        if syncing { pending = true; return }
        syncing = true; progress = 0; message = "Connecting…"; failures = []
        let kind = device.kind
        let importOn = Prefs.importFromKindle
        let report: (String, Double, Double, Double) -> Void = { [weak self] m, p, lo, hi in
            Task { @MainActor in self?.message = m; self?.progress = lo + p * (hi - lo) }
        }
        Task { [self] in
            let opened = await Task.detached { () -> Result<KindleSync, Error> in
                Result { KindleSync(storage: try Self.openStorage(kind)) }
            }.value
            guard case .success(let engine) = opened else {
                if case .failure(let e) = opened { failures = [e.localizedDescription] }
                lastSummary = "Couldn’t connect"
                syncing = false
                return
            }
            await store.exclusive { [self] in
                let books = store.books, tombs = store.tombstones, files = store.files
                let imported = await Task.detached {
                    engine.pull(books: books, tombstones: tombs, files: files, importEnabled: importOn) { report($0, $1, 0, 0.3) }
                }.value
                store.applyPull(imported, turnedOff: engine.summary.turnedOff)
            }
            let books = store.books, files = store.files
            let space = await Task.detached { () -> (Int64?, Int64?) in
                engine.push(books: books, files: files) { report($0, $1, 0.3, 1) }
                return (engine.storage.freeSpace, engine.storage.totalSpace)
            }.value
            if self.device?.kind == kind {
                store.setOnDevice(engine.summary.onDevice)
                self.device?.free = space.0 ?? 0
                self.device?.total = space.1 ?? 0
            }
            let s = engine.summary
            lastSummary = s.text
            failures = s.failures
            lastSync = Date()
            syncing = false
            progress = 1
            if s.received + s.sent + s.updated + s.removed > 0 || !s.failures.isEmpty {
                store.show("Kindle: \(s.text)", icon: s.failures.isEmpty ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
            }
            if pending { pending = false; sync() }
        }
    }

    /// Unmounts a USB-drive Kindle. MTP Kindles need no eject — they're safe to unplug whenever Shelf is idle.
    func eject() {
        guard let d = device, !syncing, case .volume(let url) = d.kind else { return }
        Task.detached {
            do {
                try NSWorkspace.shared.unmountAndEjectDevice(at: url)
            } catch {
                await MainActor.run { self.store.show("Couldn’t eject: \(error.localizedDescription)", icon: "exclamationmark.triangle.fill") }
            }
        }
    }

    var statusLine: String {
        guard let d = device else { return "Not connected" }
        if syncing { return message }
        if let s = lastSummary, let t = lastSync {
            return "\(s) · \(t.formatted(.relative(presentation: .named)))" + (d.isMTP ? " · safe to unplug" : "")
        }
        return lastSummary ?? "Connected"
    }
}
