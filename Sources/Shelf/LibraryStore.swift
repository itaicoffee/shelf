import SwiftUI
import ShelfCore

enum SidebarItem: Hashable {
    case all, recent, onKindle, notOnKindle, format(BookFormat)

    var title: String {
        switch self {
        case .all: "All Books"
        case .recent: "Recently Added"
        case .onKindle: "On Kindle"
        case .notOnKindle: "Not on Kindle"
        case .format(let f): f.label
        }
    }
}

enum SortOrder: String, CaseIterable, Identifiable {
    case recent = "Recently Added", title = "Title", author = "Author"
    var id: String { rawValue }
}

struct Toast: Equatable, Identifiable {
    let id = UUID()
    let text: String
    var icon = "checkmark.circle.fill"
}

enum Prefs {
    static var autoSync: Bool { UserDefaults.standard.object(forKey: "autoSync") as? Bool ?? true }
    static var sendNewBooks: Bool { UserDefaults.standard.object(forKey: "sendNewBooks") as? Bool ?? true }
    static var importFromKindle: Bool { UserDefaults.standard.object(forKey: "importFromKindle") as? Bool ?? true }
    static var libraryRoot: URL {
        if let env = ProcessInfo.processInfo.environment["SHELF_LIBRARY"] { return URL(fileURLWithPath: env) }
        if let p = UserDefaults.standard.string(forKey: "libraryPath") { return URL(fileURLWithPath: p) }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents/books", isDirectory: true)
    }
}

@MainActor @Observable
final class LibraryStore {
    private(set) var books: [Book] = []
    private(set) var onDevice: Set<UUID> = []
    private(set) var tombstones: Set<UUID> = []
    private(set) var files: LibraryFiles
    private(set) var busy = 0

    var search = ""
    var filter: SidebarItem? = .all
    var sort: SortOrder = .recent
    var selection: UUID?
    var toast: Toast?
    var showImporter = false

    /// Called after user-initiated changes (so the Kindle can follow along).
    @ObservationIgnored var onChange: (() -> Void)?
    @ObservationIgnored private var tail: Task<Void, Never>?
    @ObservationIgnored private var watcher: FolderWatcher?
    @ObservationIgnored private var reconcileTask: Task<Void, Never>?
    @ObservationIgnored private var toastTask: Task<Void, Never>?

    init() {
        files = LibraryFiles(root: Prefs.libraryRoot)
        load()
    }

    var root: URL { files.root }

    private func load() {
        let db = files.loadDB()
        books = db.books; tombstones = db.tombstones; onDevice = db.onDevice
        watcher = FolderWatcher(url: files.root) { [weak self] in self?.scheduleReconcile() }
        scheduleReconcile(delay: 0.2)
    }

    func switchRoot(_ url: URL) {
        UserDefaults.standard.set(url.path, forKey: "libraryPath")
        enqueue { [self] in
            files = LibraryFiles(root: url)
            selection = nil
            load()
        }
    }

    // MARK: Serial work queue — every mutation of library files runs here, one at a time.

    func enqueue(_ op: @escaping @MainActor () async -> Void) {
        let prev = tail
        tail = Task { @MainActor in
            await prev?.value
            busy += 1
            await op()
            busy -= 1
        }
    }

    func exclusive<T>(_ op: @escaping @MainActor () async -> T) async -> T {
        await withCheckedContinuation { cont in enqueue { cont.resume(returning: await op()) } }
    }

    private func persist() {
        var db = LibraryDB()
        db.books = books; db.tombstones = tombstones; db.onDevice = onDevice
        do { try files.saveDB(db) } catch { show("Couldn’t save library: \(error.localizedDescription)", icon: "exclamationmark.triangle.fill") }
    }

    func show(_ text: String, icon: String = "checkmark.circle.fill") {
        toast = Toast(text: text, icon: icon)
        toastTask?.cancel()
        toastTask = Task { try? await Task.sleep(for: .seconds(3.5)); if !Task.isCancelled { toast = nil } }
    }

    // MARK: Queries

    var visibleBooks: [Book] {
        let monthAgo = Date().addingTimeInterval(-30 * 86_400)
        var list = books.filter { b in
            switch filter ?? .all {
            case .all: true
            case .recent: b.addedAt > monthAgo
            case .onKindle: onDevice.contains(b.id)
            case .notOnKindle: !onDevice.contains(b.id)
            case .format(let f): b.format == f
            }
        }
        let q = search.trimmingCharacters(in: .whitespaces)
        if !q.isEmpty {
            list = list.filter { b in
                [b.meta.title, b.meta.authorLine, b.meta.series ?? "", b.meta.tags.joined(separator: " ")]
                    .contains { $0.localizedCaseInsensitiveContains(q) }
            }
        }
        switch sort {
        case .recent: list.sort { $0.addedAt > $1.addedAt }
        case .title: list.sort { sortTitle($0).localizedStandardCompare(sortTitle($1)) == .orderedAscending }
        case .author: list.sort {
            let a = lastName($0), b = lastName($1)
            return a == b ? (($0.meta.series ?? "", $0.meta.seriesIndex ?? 0, $0.meta.title) < ($1.meta.series ?? "", $1.meta.seriesIndex ?? 0, $1.meta.title))
                          : a.localizedStandardCompare(b) == .orderedAscending
        }
        }
        return list
    }

    private func sortTitle(_ b: Book) -> String {
        let t = b.meta.title
        for a in ["The ", "A ", "An "] where t.hasPrefix(a) { return String(t.dropFirst(a.count)) }
        return t
    }

    private func lastName(_ b: Book) -> String {
        let a = b.meta.primaryAuthor
        if a.contains(",") { return a }
        return a.split(separator: " ").last.map(String.init) ?? a
    }

    var formatsPresent: [BookFormat] { BookFormat.allCases.filter { f in books.contains { $0.format == f } } }

    func book(_ id: UUID?) -> Book? { id.flatMap { id in books.first { $0.id == id } } }
    func url(_ b: Book) -> URL { files.url(b) }
    func coverURL(_ b: Book) -> URL? { b.hasCover ? files.coverURL(b.id) : nil }

    // MARK: Import

    func importURLs(_ urls: [URL]) {
        enqueue { [self] in
            let files = self.files
            var failures: [String] = []
            let found = await Task.detached { () -> [URL] in
                urls.flatMap { u -> [URL] in
                    guard u.pathExtension.lowercased() == "kfx" else { return LibraryFiles.bookFiles(in: u) }
                    // KFX (Kindle) files are converted to EPUB first.
                    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("shelf-kfx-\(UUID().uuidString)")
                    let out = dir.appendingPathComponent(u.deletingPathExtension().lastPathComponent + ".epub")
                    do {
                        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                        try KFXConverter.convert(u, to: out)
                        return [out]
                    } catch {
                        failures.append("\(u.lastPathComponent): \(error.localizedDescription)")
                        return []
                    }
                }
            }.value
            if let f = failures.first, found.isEmpty { show("Couldn’t import — \(f)", icon: "exclamationmark.triangle.fill"); return }
            guard !found.isEmpty else { show("No books found — Shelf reads EPUB, PDF, MOBI, AZW3, TXT and KFX.", icon: "questionmark.circle.fill"); return }
            let added = await importFiles(found, files: files)
            if added.count > 0 { onChange?() }
            let dupes = found.count - added.count
            if added.count == 1 { show("Added “\(added[0].meta.title)”") }
            else if added.count > 1 { show("Added \(added.count) books" + (dupes > 0 ? " · \(dupes) already here" : "")) }
            else { show(dupes == 1 ? "Already in your library" : "All \(dupes) are already in your library", icon: "books.vertical.fill") }
            if let last = added.last { selection = last.id }
        }
    }

    /// Must run inside the queue.
    private func importFiles(_ urls: [URL], files: LibraryFiles) async -> [Book] {
        let rootPath = files.root.standardizedFileURL.path + "/"
        let onKindle = Prefs.sendNewBooks
        var added: [Book] = []
        for u in urls {
            guard let format = BookFormat(url: u) else { continue }
            guard let ex = try? await Task.detached(operation: { try MetadataIO.read(u, format: format) }).value else { continue }
            if isDuplicate(ex.meta, format) { continue }
            let inside = u.standardizedFileURL.path.hasPrefix(rootPath)
            do {
                let b = try await Task.detached { try files.importFile(u, move: inside, onKindle: onKindle, extracted: ex) }.value
                books.append(b); added.append(b)
            } catch {
                NSLog("Shelf: import failed for \(u.lastPathComponent): \(error)")
            }
        }
        if !added.isEmpty { persist() }
        return added
    }

    private func isDuplicate(_ m: BookMetadata, _ f: BookFormat) -> Bool {
        let t = TitleMatch.normalize(m.title), a = TitleMatch.normalize(m.primaryAuthor)
        return books.contains { $0.format == f && TitleMatch.normalize($0.meta.title) == t && TitleMatch.normalize($0.meta.primaryAuthor) == a }
    }

    // MARK: Folder reconcile (files added/removed in Finder)

    func scheduleReconcile(delay: Double = 1.5) {
        reconcileTask?.cancel()
        reconcileTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.enqueue { [weak self] in await self?.reconcile() }
        }
    }

    private func reconcile() async {
        let files = self.files
        let onDisk = await Task.detached { Set(LibraryFiles.bookFiles(in: files.root).map(\.path)) }.value
        let tracked = Set(books.map { files.url($0).standardizedFileURL.path })
        let missing = books.filter { !onDisk.contains(files.url($0).standardizedFileURL.path) }
        var changed = false
        // If everything vanished the folder is probably unavailable; don't wipe the library.
        if !missing.isEmpty, missing.count < books.count || books.count <= 2 {
            let ids = Set(missing.map(\.id))
            books.removeAll { ids.contains($0.id) }
            tombstones.formUnion(ids)
            for id in ids { try? FileManager.default.removeItem(at: files.coverURL(id)) }
            if let s = selection, ids.contains(s) { selection = nil }
            changed = true
        }
        let new = onDisk.subtracting(tracked).map { URL(fileURLWithPath: $0) }.sorted { $0.path < $1.path }
        if !new.isEmpty {
            let added = await importFiles(new, files: files)
            if !added.isEmpty { show(added.count == 1 ? "Added “\(added[0].meta.title)” from folder" : "Added \(added.count) books from folder") }
            changed = changed || !added.isEmpty
        }
        if changed { persist(); onChange?() }
    }

    // MARK: Edits

    func save(_ book: Book, meta: BookMetadata, cover: Data?) {
        enqueue { [self] in
            let files = self.files
            do {
                let updated = try await Task.detached { try files.applyMetadata(book, meta: meta.cleaned(), newCover: cover) }.value
                if let i = books.firstIndex(where: { $0.id == book.id }) { books[i] = updated }
                persist()
                onChange?()
                show("Saved")
            } catch {
                show("Couldn’t save: \(error.localizedDescription)", icon: "exclamationmark.triangle.fill")
            }
        }
    }

    func setOnKindle(_ ids: Set<UUID>, _ value: Bool) {
        for i in books.indices where ids.contains(books[i].id) { books[i].onKindle = value }
        persist()
        onChange?()
    }

    func delete(_ ids: Set<UUID>) {
        enqueue { [self] in
            let victims = books.filter { ids.contains($0.id) }
            let files = self.files
            await Task.detached { victims.forEach(files.trash) }.value
            books.removeAll { ids.contains($0.id) }
            tombstones.formUnion(ids)
            if let s = selection, ids.contains(s) { selection = nil }
            persist()
            onChange?()
            show(victims.count == 1 ? "Moved “\(victims[0].meta.title)” to Trash" : "Moved \(victims.count) books to Trash", icon: "trash.fill")
        }
    }

    // MARK: Kindle results

    func applyPull(_ imported: [Book], turnedOff: Set<UUID>) {
        books.append(contentsOf: imported)
        for i in books.indices where turnedOff.contains(books[i].id) { books[i].onKindle = false }
        if !imported.isEmpty || !turnedOff.isEmpty { persist() }
    }

    func setOnDevice(_ ids: Set<UUID>) {
        onDevice = ids
        persist()
    }

    func open(_ b: Book) { NSWorkspace.shared.open(url(b)) }
    func reveal(_ b: Book) { NSWorkspace.shared.activateFileViewerSelecting([url(b)]) }
}

/// FSEvents wrapper that ignores Shelf's own `.shelf/` bookkeeping.
final class FolderWatcher {
    private var stream: FSEventStreamRef?
    private let handler: () -> Void

    init(url: URL, handler: @escaping () -> Void) {
        self.handler = handler
        var ctx = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let cb: FSEventStreamCallback = { _, info, count, paths, _, _ in
            guard let info else { return }
            let me = Unmanaged<FolderWatcher>.fromOpaque(info).takeUnretainedValue()
            let list = unsafeBitCast(paths, to: NSArray.self) as? [String] ?? []
            if list.prefix(count).contains(where: { !$0.contains("/.shelf/") && !$0.hasSuffix("/.shelf") && !$0.contains("/.DS_Store") }) { me.handler() }
        }
        stream = FSEventStreamCreate(nil, cb, &ctx, [url.path] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 1.0,
                                     FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents))
        if let stream {
            FSEventStreamSetDispatchQueue(stream, .main)
            FSEventStreamStart(stream)
        }
    }

    deinit {
        if let stream { FSEventStreamStop(stream); FSEventStreamInvalidate(stream); FSEventStreamRelease(stream) }
    }
}
