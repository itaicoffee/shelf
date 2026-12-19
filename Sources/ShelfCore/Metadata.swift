import Foundation
import PDFKit

public struct ExtractedBook: Sendable {
    public var meta: BookMetadata
    public var cover: Data?
    public var encrypted = false
}

public enum MetadataIO {
    public static func read(_ url: URL, format: BookFormat) throws -> ExtractedBook {
        var ex = try readRaw(url, format: format)
        ex.meta.authors = ex.meta.authors.map(TitleCleaner.author)
        ex.meta.title = TitleCleaner.clean(ex.meta.title, authors: ex.meta.authors)
        return ex
    }

    static func readRaw(_ url: URL, format: BookFormat) throws -> ExtractedBook {
        let fallback = FileNaming.titleFromFilename(url)
        switch format {
        case .epub:
            let e = try EPUB(url: url)
            var m = e.metadata()
            if m.title == "Untitled" { m.title = fallback }
            return ExtractedBook(meta: m, cover: e.coverData())
        case .mobi, .azw, .azw3:
            let f = try MOBIFile(url: url)
            return ExtractedBook(meta: f.metadata(fallbackTitle: fallback), cover: f.coverData(), encrypted: f.isEncrypted)
        case .pdf:
            guard let doc = PDFDocument(url: url) else { throw ShelfError("Could not open PDF") }
            let a = doc.documentAttributes ?? [:]
            func str(_ k: PDFDocumentAttribute) -> String? {
                (a[k] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            }
            var m = BookMetadata(title: fallback)
            if let t = str(.titleAttribute), !looksMachineMade(t) { m.title = t }
            m.authors = str(.authorAttribute).map(splitAuthors) ?? []
            m.summary = str(.subjectAttribute)
            m.tags = (a[PDFDocumentAttribute.keywordsAttribute] as? [String]) ?? str(.keywordsAttribute).map { $0.components(separatedBy: CharacterSet(charactersIn: ",;")) } ?? []
            if let d = a[PDFDocumentAttribute.creationDateAttribute] as? Date {
                m.published = String(Calendar(identifier: .gregorian).component(.year, from: d))
            }
            return ExtractedBook(meta: m.cleaned(), cover: pdfCover(doc), encrypted: doc.isLocked)
        case .txt:
            return ExtractedBook(meta: BookMetadata(title: fallback))
        }
    }

    /// PDF producers often stuff filenames or "Microsoft Word - doc1.docx" into the title.
    static func looksMachineMade(_ t: String) -> Bool {
        let l = t.lowercased()
        return l.hasSuffix(".pdf") || l.hasSuffix(".doc") || l.hasSuffix(".docx") || l.hasPrefix("microsoft word")
            || l == "untitled" || l.count < 2
    }

    static func pdfCover(_ doc: PDFDocument) -> Data? {
        guard !doc.isLocked, let page = doc.page(at: 0) else { return nil }
        let img = page.thumbnail(of: CGSize(width: 800, height: 1200), for: .cropBox)
        guard let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        return ImageUtil.encode(cg, type: .jpeg, quality: 0.85)
    }

    /// Embeds metadata (and cover, where the format supports it) into the file itself.
    public static func write(_ meta: BookMetadata, cover: Data?, to url: URL, format: BookFormat) throws {
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).\(url.pathExtension)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        switch format {
        case .epub:
            try EPUB(url: url).write(meta, cover: cover, to: tmp)
        case .mobi, .azw, .azw3:
            let f = try MOBIFile(url: url)
            guard !f.isEncrypted else { return }
            try f.rewritingMetadata(meta).write(to: tmp)
        case .pdf:
            guard let doc = PDFDocument(url: url), !doc.isLocked, !doc.isEncrypted else { return }
            var a = doc.documentAttributes ?? [:]
            a[PDFDocumentAttribute.titleAttribute] = meta.title
            a[PDFDocumentAttribute.authorAttribute] = meta.authors.joined(separator: "; ")
            if let s = meta.summary { a[PDFDocumentAttribute.subjectAttribute] = s }
            a[PDFDocumentAttribute.keywordsAttribute] = meta.tags
            doc.documentAttributes = a
            guard doc.write(to: tmp) else { throw ShelfError("Could not write PDF") }
        case .txt:
            return
        }
        // Sanity-check before replacing the original.
        guard (try? read(tmp, format: format)) != nil else { throw ShelfError("Rewritten file failed verification") }
        _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
    }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
