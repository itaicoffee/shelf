import SwiftUI
import UniformTypeIdentifiers
import ShelfCore

/// Editable string mirror of BookMetadata (so typing "Ada &" isn't fought by parsing).
struct Draft: Equatable {
    var title, authors, series, seriesIndex, publisher, published, language, isbn, tags, summary: String

    init(_ m: BookMetadata) {
        title = m.title; authors = m.authors.joined(separator: " & "); series = m.series ?? ""
        seriesIndex = m.seriesIndex.map { $0 == $0.rounded() ? String(Int($0)) : String($0) } ?? ""
        publisher = m.publisher ?? ""; published = m.published ?? ""; language = m.language ?? ""
        isbn = m.isbn ?? ""; tags = m.tags.joined(separator: ", "); summary = m.summary ?? ""
    }

    var meta: BookMetadata {
        BookMetadata(title: title, authors: authors.components(separatedBy: "&"), series: series,
                     seriesIndex: Double(seriesIndex.replacingOccurrences(of: ",", with: ".")),
                     publisher: publisher, published: published, language: language,
                     tags: tags.components(separatedBy: ","), summary: summary, isbn: isbn).cleaned()
    }
}

struct BookInspector: View {
    let book: Book
    @Environment(LibraryStore.self) private var store
    @Environment(KindleController.self) private var kindle
    @State private var draft: Draft
    @State private var newCover: Data?
    @State private var fetching = false
    @State private var confirmDelete = false
    @State private var coverTargeted = false

    init(book: Book) {
        self.book = book
        _draft = State(initialValue: Draft(book.meta))
    }

    private var dirty: Bool { draft.meta != book.meta || newCover != nil }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                cover
                fields
                kindleRow
                info
                actions
            }
            .padding(18)
        }
        .safeAreaInset(edge: .bottom) {
            if dirty {
                HStack {
                    Button("Revert") { draft = Draft(book.meta); newCover = nil }
                    Spacer()
                    Button("Save Changes") { save() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut("s")
                }
                .padding(12)
                .background(.bar)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.2), value: dirty)
        .onChange(of: book.meta) { _, m in if !dirty || draft.meta == m { draft = Draft(m) } }
        .sheet(isPresented: $fetching) {
            FetchSheet(title: draft.title, author: draft.authors.components(separatedBy: "&").first ?? "") { c, cover in
                apply(c, cover: cover)
            }
        }
        .confirmationDialog("Move “\(book.meta.title)” to the Trash?", isPresented: $confirmDelete) {
            Button("Move to Trash", role: .destructive) { store.delete([book.id]) }
        } message: {
            Text("It will also be removed from your Kindle at the next sync.")
        }
    }

    private var cover: some View {
        HStack {
            Spacer()
            Color.clear
                .frame(width: 168, height: 252)
                .overlay { CoverView(book: book, maxPixel: 900, override: newCover) }
                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                .shadow(color: .black.opacity(0.25), radius: 12, y: 6)
                .overlay {
                    if coverTargeted {
                        RoundedRectangle(cornerRadius: 5).strokeBorder(Color.accentColor, lineWidth: 3)
                    }
                }
                .dropDestination(for: URL.self) { urls, _ in
                    guard let u = urls.first, let d = try? Data(contentsOf: u), ImageUtil.isImage(d) else { return false }
                    newCover = d
                    return true
                } isTargeted: { coverTargeted = $0 }
                .contextMenu {
                    Button("Choose Cover Image…") { chooseCover() }
                    if newCover != nil { Button("Undo Cover Change") { newCover = nil } }
                }
                .help("Drop an image here to replace the cover")
            Spacer()
        }
        .padding(.top, 4)
    }

    private var fields: some View {
        VStack(alignment: .leading, spacing: 10) {
            field("Title") { TextField("Title", text: $draft.title, axis: .vertical).font(.system(size: 14, weight: .semibold)) }
            field("Authors") { TextField("Author & Co-author", text: $draft.authors) }
            HStack(alignment: .bottom, spacing: 8) {
                field("Series") { TextField("—", text: $draft.series) }
                field("#") { TextField("", text: $draft.seriesIndex) }.frame(width: 44)
            }
            HStack(spacing: 8) {
                field("Published") { TextField("—", text: $draft.published) }
                field("Language") { TextField("—", text: $draft.language) }.frame(width: 76)
            }
            field("Publisher") { TextField("—", text: $draft.publisher) }
            field("ISBN") { TextField("—", text: $draft.isbn) }
            field("Tags") { TextField("comma, separated", text: $draft.tags) }
            field("Description") {
                TextEditor(text: $draft.summary)
                    .font(.system(size: 12))
                    .scrollContentBackground(.hidden)
                    .frame(minHeight: 90, maxHeight: 220)
                    .padding(4)
                    .background(RoundedRectangle(cornerRadius: 6).fill(.background.opacity(0.5)))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.separator))
            }
            Button { fetching = true } label: {
                Label("Find Metadata & Cover Online…", systemImage: "wand.and.stars").frame(maxWidth: .infinity)
            }
            .controlSize(.regular)
        }
        .textFieldStyle(.roundedBorder)
    }

    private func field<C: View>(_ label: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label.uppercased()).font(.system(size: 9.5, weight: .semibold)).tracking(0.6).foregroundStyle(.secondary)
            content()
        }
    }

    private var kindleRow: some View {
        let onDevice = store.onDevice.contains(book.id)
        return HStack(spacing: 10) {
            Image(systemName: onDevice ? "checkmark.circle.fill" : book.onKindle ? "arrow.up.circle" : "circle.dashed")
                .font(.system(size: 18))
                .foregroundStyle(onDevice ? .green : .secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text("Keep on Kindle").font(.system(size: 13, weight: .medium))
                Text(kindleCaption(onDevice)).font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Spacer()
            Toggle("", isOn: Binding(get: { book.onKindle }, set: { store.setOnKindle([book.id], $0) }))
                .toggleStyle(.switch).labelsHidden().controlSize(.small)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.quaternary.opacity(0.6)))
    }

    private func kindleCaption(_ onDevice: Bool) -> String {
        switch (book.onKindle, onDevice) {
        case (true, true): book.format == .epub ? "On your Kindle (converted to MOBI)" : "On your Kindle"
        case (true, false): kindle.device == nil ? "Will be sent when you connect" : "Sending at next sync"
        case (false, true): "Will be removed at next sync"
        case (false, false): "Only on this Mac"
        }
    }

    private var info: some View {
        VStack(alignment: .leading, spacing: 5) {
            infoRow("Format", book.format.label)
            infoRow("Size", ByteCountFormatter.string(fromByteCount: book.fileSize, countStyle: .file))
            infoRow("Added", book.addedAt.formatted(date: .abbreviated, time: .omitted))
            infoRow("File", book.path)
        }
        .font(.system(size: 11))
    }

    private func infoRow(_ k: String, _ v: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(k).foregroundStyle(.secondary).frame(width: 50, alignment: .leading)
            Text(v).textSelection(.enabled).lineLimit(3).truncationMode(.middle)
        }
    }

    private var actions: some View {
        HStack(spacing: 8) {
            Button { store.open(book) } label: { Label("Open", systemImage: "book") }
            Button { store.reveal(book) } label: { Label("Finder", systemImage: "folder") }
            Spacer()
            Button(role: .destructive) { confirmDelete = true } label: { Image(systemName: "trash") }
                .help("Move to Trash")
        }
        .controlSize(.small)
    }

    private func save() {
        store.save(book, meta: draft.meta, cover: newCover)
        newCover = nil
    }

    private func apply(_ c: MetadataCandidate, cover: Data?) {
        let m = c.meta
        draft.title = m.title
        if !m.authors.isEmpty { draft.authors = m.authors.joined(separator: " & ") }
        if let v = m.series { draft.series = v }
        if let v = m.publisher { draft.publisher = v }
        if let v = m.published { draft.published = v }
        if let v = m.language { draft.language = v }
        if let v = m.isbn { draft.isbn = v }
        if let v = m.summary { draft.summary = v }
        if !m.tags.isEmpty { draft.tags = m.tags.joined(separator: ", ") }
        if let cover { newCover = cover }
    }

    private func chooseCover() {
        let p = NSOpenPanel()
        p.allowedContentTypes = [.image]
        if p.runModal() == .OK, let u = p.url, let d = try? Data(contentsOf: u) { newCover = d }
    }
}

// MARK: - Online lookup

struct FetchSheet: View {
    @State var title: String
    @State var author: String
    let onPick: (MetadataCandidate, Data?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var results: [MetadataCandidate] = []
    @State private var loading = false
    @State private var applying: UUID?
    @State private var searched = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                TextField("Title", text: $title).onSubmit(search)
                TextField("Author", text: $author).frame(width: 170).onSubmit(search)
                Button("Search", action: search).keyboardShortcut(.defaultAction)
            }
            .textFieldStyle(.roundedBorder)
            .padding(14)
            Divider()
            ZStack {
                if loading {
                    ProgressView()
                } else if results.isEmpty {
                    Text(searched ? "No matches. Try a shorter title." : "").foregroundStyle(.secondary)
                } else {
                    List(results) { c in
                        Button { pick(c) } label: { ResultRow(c: c, busy: applying == c.id) }
                            .buttonStyle(.plain)
                            .disabled(applying != nil)
                    }
                    .listStyle(.inset)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack {
                Text("Google Books · Open Library").font(.caption).foregroundStyle(.tertiary)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(12)
        }
        .frame(width: 600, height: 520)
        .task { search() }
    }

    private func search() {
        loading = true
        Task {
            results = await MetadataFetcher.search(title: title, author: author)
            loading = false; searched = true
        }
    }

    private func pick(_ c: MetadataCandidate) {
        applying = c.id
        Task {
            let cover = await MetadataFetcher.downloadCover(c)
            onPick(c, cover)
            dismiss()
        }
    }
}

private struct ResultRow: View {
    let c: MetadataCandidate
    let busy: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            FallbackImage(urls: c.coverURLs)
                .frame(width: 48, height: 72)
                .clipShape(RoundedRectangle(cornerRadius: 3))
                .shadow(color: .black.opacity(0.2), radius: 2, y: 1)
            VStack(alignment: .leading, spacing: 3) {
                Text(c.meta.title).font(.system(size: 13, weight: .semibold)).lineLimit(2)
                Text(c.meta.authorLine).font(.system(size: 12)).foregroundStyle(.secondary)
                Text([c.meta.published.map { String($0.prefix(4)) }, c.meta.publisher, c.source].compactMap { $0 }.joined(separator: " · "))
                    .font(.system(size: 11)).foregroundStyle(.tertiary)
                if let s = c.meta.summary {
                    Text(s).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            Spacer()
            if busy { ProgressView().controlSize(.small) }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }
}

/// AsyncImage that falls through a list of URLs.
private struct FallbackImage: View {
    let urls: [URL]
    @State private var index = 0

    var body: some View {
        if index < urls.count {
            AsyncImage(url: urls[index]) { phase in
                switch phase {
                case .success(let img): img.resizable().scaledToFill()
                case .failure: Color.secondary.opacity(0.15).onAppear { index += 1 }
                default: Color.secondary.opacity(0.1)
                }
            }
        } else {
            ZStack {
                Color.secondary.opacity(0.15)
                Image(systemName: "book.closed").foregroundStyle(.tertiary)
            }
        }
    }
}
