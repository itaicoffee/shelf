import SwiftUI
import ShelfCore

@MainActor @Observable
final class KindleController {
    struct Device: Equatable {
        let url: URL
        var name: String
        var free: Int64
        var total: Int64
    }

    private(set) var device: Device?
    private(set) var syncing = false
    private(set) var progress: Double = 0
    private(set) var message = ""
    private(set) var lastSummary: String?
    private(set) var lastSync: Date?
    private(set) var failures: [String] = []

    @ObservationIgnored private let store: LibraryStore
    @ObservationIgnored private var pending = false
    @ObservationIgnored private var debounce: Task<Void, Never>?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    init(store: LibraryStore) {
        self.store = store
        guard ProcessInfo.processInfo.environment["SHELF_NO_KINDLE"] == nil else { return }
        let nc = NSWorkspace.shared.notificationCenter
        observers.append(nc.addObserver(forName: NSWorkspace.didMountNotification, object: nil, queue: .main) { [weak self] n in
            guard let url = n.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
            MainActor.assumeIsolated { self?.consider(url) }
        })
        for name in [NSWorkspace.didUnmountNotification, NSWorkspace.willUnmountNotification] {
            observers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] n in
                guard let url = n.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
                MainActor.assumeIsolated {
                    if self?.device?.url.standardizedFileURL == url.standardizedFileURL { self?.device = nil }
                }
            })
        }
        store.onChange = { [weak self] in self?.libraryChanged() }
        // Look for a Kindle that was already plugged in at launch.
        Task { @MainActor in
            if let override = ProcessInfo.processInfo.environment["SHELF_KINDLE_PATH"] {
                consider(URL(fileURLWithPath: override))
            } else {
                for v in FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: [.skipHiddenVolumes]) ?? [] {
                    consider(v)
                }
            }
        }
    }

    private func consider(_ url: URL) {
        guard device == nil, KindleSync.isKindle(url) else { return }
        device = Device(url: url, name: deviceName(url), free: 0, total: 0)
        refreshSpace()
        if Prefs.autoSync { sync() }
    }

    private func deviceName(_ url: URL) -> String {
        let v = (try? String(contentsOf: url.appendingPathComponent("system/version.txt"), encoding: .utf8)) ?? ""
        if v.contains("Kindle") { return "Kindle" }
        return url.lastPathComponent
    }

    private func refreshSpace() {
        guard let d = device, let r = try? d.url.resourceValues(forKeys: [.volumeAvailableCapacityKey, .volumeTotalCapacityKey]) else { return }
        device?.free = Int64(r.volumeAvailableCapacity ?? 0)
        device?.total = Int64(r.volumeTotalCapacity ?? 0)
    }

    private func libraryChanged() {
        guard device != nil, Prefs.autoSync else { return }
        if syncing { pending = true; return }
        debounce?.cancel()
        debounce = Task { try? await Task.sleep(for: .seconds(3)); if !Task.isCancelled { sync() } }
    }

    func sync() {
        guard let device else { return }
        if syncing { pending = true; return }
        syncing = true; progress = 0; message = "Syncing…"; failures = []
        let vol = device.url
        let importOn = Prefs.importFromKindle
        let report: (String, Double, Double, Double) -> Void = { [weak self] m, p, lo, hi in
            Task { @MainActor in self?.message = m; self?.progress = lo + p * (hi - lo) }
        }
        Task { [self] in
            let engine = KindleSync(volume: vol)
            await store.exclusive { [self] in
                let books = store.books, tombs = store.tombstones, files = store.files
                let imported = await Task.detached {
                    engine.pull(books: books, tombstones: tombs, files: files, importEnabled: importOn) { report($0, $1, 0, 0.3) }
                }.value
                store.applyPull(imported, turnedOff: engine.summary.turnedOff)
            }
            let books = store.books, files = store.files
            await Task.detached {
                engine.push(books: books, files: files) { report($0, $1, 0.3, 1) }
            }.value
            if self.device != nil { store.setOnDevice(engine.summary.onDevice) }
            let s = engine.summary
            lastSummary = s.text
            failures = s.failures
            lastSync = Date()
            syncing = false
            progress = 1
            refreshSpace()
            if s.received + s.sent + s.updated + s.removed > 0 || !s.failures.isEmpty {
                store.show("Kindle: \(s.text)", icon: s.failures.isEmpty ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
            }
            if pending { pending = false; sync() }
        }
    }

    func eject() {
        guard let d = device, !syncing else { return }
        Task.detached {
            do {
                try NSWorkspace.shared.unmountAndEjectDevice(at: d.url)
            } catch {
                await MainActor.run { self.store.show("Couldn’t eject: \(error.localizedDescription)", icon: "exclamationmark.triangle.fill") }
            }
        }
    }

    var statusLine: String {
        guard device != nil else { return "Not connected" }
        if syncing { return message }
        if let s = lastSummary, let t = lastSync {
            return "\(s) · \(t.formatted(.relative(presentation: .named)))"
        }
        return "Connected"
    }
}
