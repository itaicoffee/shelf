import SwiftUI
import UniformTypeIdentifiers
import ShelfCore

struct ContentView: View {
    @Environment(LibraryStore.self) private var store
    @AppStorage("showInspector") private var showInspector = true
    @State private var dropping = false

    var body: some View {
        @Bindable var store = store
        NavigationSplitView {
            Sidebar()
                .navigationSplitViewColumnWidth(min: 200, ideal: 220, max: 280)
        } detail: {
            LibraryGrid()
                .navigationTitle(store.filter?.title ?? "All Books")
                .navigationSubtitle(subtitle)
                .inspector(isPresented: Binding(get: { showInspector && store.selection != nil },
                                                set: { if !$0 { showInspector = false } })) {
                    Group {
                        if let book = store.book(store.selection) {
                            BookInspector(book: book).id(book.id)
                        } else {
                            InspectorPlaceholder()
                        }
                    }
                    .inspectorColumnWidth(min: 280, ideal: 310, max: 400)
                }
        }
        .searchable(text: $store.search, placement: .toolbar, prompt: "Search title, author, tag")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Menu {
                    Picker("Sort By", selection: $store.sort) {
                        ForEach(SortOrder.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.inline)
                } label: {
                    Label("Sort", systemImage: "arrow.up.arrow.down")
                }
                Button { store.showImporter = true } label: { Label("Add Books", systemImage: "plus") }
                    .help("Add books (⌘O) — or just drop files anywhere")
                Button { withAnimation { showInspector.toggle() } } label: { Label("Info", systemImage: "sidebar.trailing") }
                    .help("Show or hide book details")
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            store.importURLs(urls)
            return true
        } isTargeted: { t in withAnimation(.easeOut(duration: 0.15)) { dropping = t } }
        .overlay { if dropping { DropOverlay().transition(.opacity) } }
        .overlay(alignment: .bottom) {
            if let t = store.toast {
                ToastView(toast: t).padding(.bottom, 22).transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.spring(duration: 0.35), value: store.toast)
        .fileImporter(isPresented: $store.showImporter, allowedContentTypes: Self.importTypes, allowsMultipleSelection: true) { r in
            if case .success(let urls) = r { store.importURLs(urls) }
        }
    }

    private var subtitle: String {
        let n = store.visibleBooks.count
        return n == 1 ? "1 book" : "\(n) books"
    }

    static let importTypes: [UTType] = [.epub, .pdf, .plainText, .folder]
        + ["mobi", "azw3", "azw", "kfx"].compactMap { UTType(filenameExtension: $0) }
}

// MARK: - Sidebar

struct Sidebar: View {
    @Environment(LibraryStore.self) private var store

    var body: some View {
        // Ignore deselection (clicking empty space) so a row always stays highlighted.
        List(selection: Binding(get: { store.filter }, set: { if let f = $0 { store.filter = f } })) {
            Section("Library") {
                row(.all, "books.vertical", store.books.count)
                row(.recent, "clock", nil)
            }
            Section("Kindle") {
                row(.onKindle, "checkmark.circle", store.onDevice.count)
                row(.notOnKindle, "circle.dashed", nil)
            }
            if store.formatsPresent.count > 1 {
                Section("Formats") {
                    ForEach(store.formatsPresent, id: \.self) { f in
                        row(.format(f), f == .pdf ? "doc.richtext" : f == .txt ? "doc.plaintext" : "book.closed",
                            store.books.filter { $0.format == f }.count)
                    }
                }
            }
        }
        .safeAreaInset(edge: .bottom) { KindleCard().padding(10) }
    }

    private func row(_ item: SidebarItem, _ icon: String, _ count: Int?) -> some View {
        Label(item.title, systemImage: icon)
            .badge(count ?? 0)
            .tag(item)
    }
}

struct KindleCard: View {
    @Environment(KindleController.self) private var kindle
    @State private var showFailures = false

    var body: some View {
        let connected = kindle.device != nil
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 5).fill(connected ? Color.accentColor.gradient : Color.secondary.opacity(0.25).gradient)
                    RoundedRectangle(cornerRadius: 2).fill(.white.opacity(connected ? 0.9 : 0.5)).padding(EdgeInsets(top: 4, leading: 3.5, bottom: 7, trailing: 3.5))
                }
                .frame(width: 22, height: 30)
                .symbolEffect(.pulse, isActive: kindle.syncing)
                VStack(alignment: .leading, spacing: 2) {
                    Text(kindle.device?.name ?? "Kindle").font(.system(size: 13, weight: .semibold))
                    Text(kindle.statusLine)
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer(minLength: 0)
                if let d = kindle.device, !d.isMTP, !kindle.syncing {
                    Button { kindle.eject() } label: { Image(systemName: "eject.fill") }
                        .buttonStyle(.borderless).foregroundStyle(.secondary).help("Eject Kindle (⌘E)")
                }
            }
            if let d = kindle.device {
                if kindle.syncing {
                    ProgressView(value: kindle.progress).progressViewStyle(.linear).controlSize(.small)
                } else {
                    VStack(alignment: .leading, spacing: 4) {
                        ProgressView(value: Double(max(d.total - d.free, 0)), total: Double(max(d.total, 1)))
                            .progressViewStyle(.linear).controlSize(.mini).tint(.secondary)
                        HStack {
                            Text("\(ByteCountFormatter.string(fromByteCount: d.free, countStyle: .file)) free")
                                .font(.system(size: 10)).foregroundStyle(.tertiary)
                            Spacer()
                            if !kindle.failures.isEmpty {
                                Button("\(kindle.failures.count) issue\(kindle.failures.count == 1 ? "" : "s")") { showFailures = true }
                                    .buttonStyle(.link).font(.system(size: 10))
                                    .popover(isPresented: $showFailures) {
                                        VStack(alignment: .leading, spacing: 6) {
                                            ForEach(kindle.failures, id: \.self) { Text($0).font(.caption) }
                                        }.padding().frame(maxWidth: 360)
                                    }
                            }
                        }
                    }
                    Button { kindle.sync() } label: {
                        Label("Sync Now", systemImage: "arrow.triangle.2.circlepath").frame(maxWidth: .infinity)
                    }
                    .controlSize(.regular)
                    .buttonStyle(.borderedProminent)
                }
            } else {
                Text("Plug in your Kindle with a USB cable — Shelf syncs it automatically.")
                    .font(.system(size: 11)).foregroundStyle(.tertiary)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.background.opacity(0.6)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.separator.opacity(0.6)))
        .animation(.easeInOut(duration: 0.2), value: kindle.device)
        .animation(.easeInOut(duration: 0.2), value: kindle.syncing)
    }
}

// MARK: - Grid

struct LibraryGrid: View {
    @Environment(LibraryStore.self) private var store
    @AppStorage("showInspector") private var showInspector = true
    @State private var confirmDelete: Book?

    var body: some View {
        let books = store.visibleBooks
        Group {
            if store.books.isEmpty {
                EmptyLibrary()
            } else if books.isEmpty {
                ContentUnavailableView.search(text: store.search)
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 124, maximum: 168), spacing: 26, alignment: .top)], spacing: 32) {
                        ForEach(books) { book in
                            BookCard(book: book, selected: store.selection == book.id, onDevice: store.onDevice.contains(book.id))
                                .onTapGesture(count: 2) { store.open(book) }
                                .simultaneousGesture(TapGesture().onEnded { store.selection = book.id; showInspector = true })
                                .contextMenu { menu(book) }
                        }
                    }
                    .padding(.horizontal, 26).padding(.vertical, 24)
                }
                .background { Color.clear.contentShape(Rectangle()).onTapGesture { store.selection = nil } }
            }
        }
        .focusable()
        .focusEffectDisabled()
        .onDeleteCommand { confirmDelete = store.book(store.selection) }
        .onKeyPress(.space) {
            if let b = store.book(store.selection) { store.open(b); return .handled }
            return .ignored
        }
        .confirmationDialog("Move “\(confirmDelete?.meta.title ?? "")” to the Trash?", isPresented: .init(
            get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } }), presenting: confirmDelete) { b in
            Button("Move to Trash", role: .destructive) { store.delete([b.id]) }
        } message: { _ in
            Text("It will also be removed from your Kindle at the next sync.")
        }
    }

    @ViewBuilder private func menu(_ book: Book) -> some View {
        Button("Open") { store.open(book) }
        Button("Show in Finder") { store.reveal(book) }
        Divider()
        if book.onKindle {
            Button("Remove from Kindle") { store.setOnKindle([book.id], false) }
        } else {
            Button("Send to Kindle") { store.setOnKindle([book.id], true) }
        }
        Divider()
        Button("Move to Trash…", role: .destructive) { confirmDelete = book }
    }
}

struct BookCard: View {
    let book: Book
    let selected: Bool
    let onDevice: Bool
    @State private var hover = false
    @Environment(LibraryStore.self) private var store

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Color.clear
                .aspectRatio(2 / 3, contentMode: .fit)
                .overlay { CoverView(book: book) }
                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                .overlay(alignment: .bottomLeading) {
                    if book.format != .epub {
                        Text(book.format.label)
                            .font(.system(size: 8.5, weight: .heavy)).tracking(0.5)
                            .padding(.horizontal, 5).padding(.vertical, 2.5)
                            .background(.black.opacity(0.55), in: Capsule())
                            .foregroundStyle(.white)
                            .padding(6)
                    }
                }
                .overlay(alignment: .topTrailing) { KindleBadge(onDevice: onDevice, wanted: book.onKindle).padding(5) }
                .shadow(color: .black.opacity(hover ? 0.28 : 0.18), radius: hover ? 10 : 5, y: hover ? 6 : 3)
                .background {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.accentColor, lineWidth: 3)
                        .padding(-5)
                        .opacity(selected ? 1 : 0)
                }
                .scaleEffect(hover ? 1.025 : 1, anchor: .bottom)
            VStack(alignment: .leading, spacing: 2) {
                Text(book.meta.title)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(2)
                Text(book.meta.authorLine)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .contentShape(Rectangle())
        .onHover { h in withAnimation(.spring(duration: 0.25)) { hover = h } }
        .help("\(book.meta.title) — \(book.meta.authorLine)")
    }
}

struct KindleBadge: View {
    let onDevice: Bool
    let wanted: Bool

    var body: some View {
        if onDevice {
            Image(systemName: "checkmark")
                .font(.system(size: 8, weight: .black))
                .foregroundStyle(.white)
                .frame(width: 17, height: 17)
                .background(Circle().fill(.green.gradient))
                .overlay(Circle().strokeBorder(.white.opacity(0.85), lineWidth: 1.2))
                .shadow(color: .black.opacity(0.3), radius: 2, y: 1)
                .help("On your Kindle")
        } else if wanted {
            Image(systemName: "arrow.up")
                .font(.system(size: 8, weight: .black))
                .foregroundStyle(.secondary)
                .frame(width: 17, height: 17)
                .background(Circle().fill(.regularMaterial))
                .shadow(color: .black.opacity(0.2), radius: 2, y: 1)
                .help("Goes to your Kindle at the next sync")
        }
    }
}

// MARK: - Covers

@MainActor
final class CoverCache {
    static let shared = CoverCache()
    private let cache = NSCache<NSString, NSImage>()

    func cached(_ key: String) -> NSImage? { cache.object(forKey: key as NSString) }

    func load(_ url: URL, key: String, maxPixel: Int) async -> NSImage? {
        if let i = cached(key) { return i }
        let img = await Task.detached(priority: .userInitiated) { () -> NSImage? in
            guard let d = try? Data(contentsOf: url), let cg = ImageUtil.cgImage(d, maxPixel: maxPixel) else { return nil }
            return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        }.value
        if let img { cache.setObject(img, forKey: key as NSString) }
        return img
    }
}

struct CoverView: View {
    let book: Book
    var maxPixel = 520
    var override: Data? = nil
    @Environment(LibraryStore.self) private var store
    @State private var image: NSImage?

    private var key: String { "\(book.id)-\(book.coverVersion)-\(maxPixel)" }

    var body: some View {
        ZStack {
            if let override, let ns = NSImage(data: override) {
                Image(nsImage: ns).resizable().scaledToFill()
            } else if let image {
                Image(nsImage: image).resizable().scaledToFill()
            } else {
                GeneratedCover(title: book.meta.title, author: book.meta.authorLine)
            }
            // spine shading for a little physicality
            HStack(spacing: 0) {
                LinearGradient(colors: [.black.opacity(0.22), .white.opacity(0.08), .clear], startPoint: .leading, endPoint: .trailing)
                    .frame(width: 9)
                Spacer()
            }
            .allowsHitTesting(false)
        }
        .clipped()
        .task(id: key) {
            if let c = CoverCache.shared.cached(key) { image = c; return }
            guard let url = store.coverURL(book) else { image = nil; return }
            image = await CoverCache.shared.load(url, key: key, maxPixel: maxPixel)
        }
    }
}

struct GeneratedCover: View {
    let title: String
    let author: String

    private var hue: Double {
        var h: UInt32 = 5381
        for b in title.utf8 { h = (h &* 33) &+ UInt32(b) }
        return Double(h % 360) / 360
    }

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            ZStack {
                LinearGradient(colors: [Color(hue: hue, saturation: 0.42, brightness: 0.58),
                                        Color(hue: (hue + 0.07).truncatingRemainder(dividingBy: 1), saturation: 0.55, brightness: 0.32)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                RoundedRectangle(cornerRadius: 2).strokeBorder(.white.opacity(0.25), lineWidth: max(w * 0.006, 0.5))
                    .padding(w * 0.07)
                VStack(spacing: w * 0.06) {
                    Spacer()
                    Text(title)
                        .font(.system(size: w * 0.115, weight: .semibold, design: .serif))
                        .multilineTextAlignment(.center)
                        .lineLimit(5)
                        .minimumScaleFactor(0.5)
                    Rectangle().fill(.white.opacity(0.55)).frame(width: w * 0.16, height: max(w * 0.007, 0.5))
                    Text(author.uppercased())
                        .font(.system(size: w * 0.058, weight: .medium))
                        .tracking(w * 0.008)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                        .opacity(0.8)
                    Spacer()
                }
                .foregroundStyle(.white)
                .padding(.horizontal, w * 0.14)
            }
        }
    }
}

// MARK: - Empty / drop / toast

struct EmptyLibrary: View {
    @Environment(LibraryStore.self) private var store

    var body: some View {
        VStack(spacing: 18) {
            ZStack {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .strokeBorder(style: StrokeStyle(lineWidth: 2, dash: [7, 6]))
                    .foregroundStyle(.tertiary)
                    .frame(width: 150, height: 150)
                Image(systemName: "books.vertical.fill")
                    .font(.system(size: 54))
                    .foregroundStyle(.secondary)
            }
            Text("Your shelf is empty").font(.title2.weight(.semibold))
            Text("Drop EPUB, PDF or MOBI files here — or plug in your Kindle\nand its books will come over automatically.")
                .multilineTextAlignment(.center).foregroundStyle(.secondary)
            Button("Add Books…") { store.showImporter = true }.controlSize(.large).buttonStyle(.borderedProminent)
            Text(store.root.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                .font(.caption).foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct DropOverlay: View {
    var body: some View {
        ZStack {
            Rectangle().fill(.ultraThinMaterial)
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [10, 8]))
                .padding(24)
            VStack(spacing: 12) {
                Image(systemName: "tray.and.arrow.down.fill").font(.system(size: 46)).foregroundStyle(Color.accentColor)
                Text("Drop to add to your shelf").font(.title2.weight(.semibold))
            }
        }
        .allowsHitTesting(false)
    }
}

struct ToastView: View {
    let toast: Toast
    var body: some View {
        Label(toast.text, systemImage: toast.icon)
            .font(.system(size: 13, weight: .medium))
            .padding(.horizontal, 16).padding(.vertical, 10)
            .background(.regularMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(.separator))
            .shadow(color: .black.opacity(0.15), radius: 12, y: 4)
    }
}

struct InspectorPlaceholder: View {
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "book.closed").font(.system(size: 36)).foregroundStyle(.tertiary)
            Text("Select a book").foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
