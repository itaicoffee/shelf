import Foundation

public struct MetadataCandidate: Identifiable, Sendable {
    public let id = UUID()
    public var meta: BookMetadata
    /// Tried in order; the first that loads wins.
    public var coverURLs: [URL]
    public var source: String
}

/// Looks up books on Google Books and Open Library (no API keys needed).
public enum MetadataFetcher {
    public static func search(title: String, author: String) async -> [MetadataCandidate] {
        async let g = google(title: title, author: author)
        async let o = openLibrary(title: title, author: author)
        var results = await g
        var seen = Set(results.map { TitleMatch.key($0.meta.title) + "|" + TitleMatch.normalize($0.meta.primaryAuthor) })
        for c in await o {
            let k = TitleMatch.key(c.meta.title) + "|" + TitleMatch.normalize(c.meta.primaryAuthor)
            if let i = results.firstIndex(where: { TitleMatch.key($0.meta.title) + "|" + TitleMatch.normalize($0.meta.primaryAuthor) == k }) {
                // Merge: Open Library covers are usually larger.
                results[i].coverURLs = c.coverURLs + results[i].coverURLs
                if results[i].meta.series == nil { results[i].meta.series = c.meta.series }
            } else if seen.insert(k).inserted {
                results.append(c)
            }
        }
        return results
    }

    static func get(_ url: URL) async -> [String: Any]? {
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.setValue("Shelf/1.0 (macOS ebook manager)", forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    static func google(title: String, author: String) async -> [MetadataCandidate] {
        var q = "intitle:\(title)"
        if !author.isEmpty { q += " inauthor:\(author)" }
        var c = URLComponents(string: "https://www.googleapis.com/books/v1/volumes")!
        c.queryItems = [.init(name: "q", value: q), .init(name: "maxResults", value: "8"), .init(name: "printType", value: "books")]
        guard let json = await get(c.url!), let items = json["items"] as? [[String: Any]] else { return [] }
        return items.compactMap { item in
            guard let v = item["volumeInfo"] as? [String: Any], var t = v["title"] as? String else { return nil }
            if let sub = v["subtitle"] as? String, !sub.isEmpty { t += ": " + sub }
            var m = BookMetadata(title: t, authors: v["authors"] as? [String] ?? [])
            m.publisher = v["publisher"] as? String
            m.published = v["publishedDate"] as? String
            m.summary = (v["description"] as? String).map(HTMLText.strip)
            m.language = v["language"] as? String
            m.tags = v["categories"] as? [String] ?? []
            let ids = v["industryIdentifiers"] as? [[String: String]] ?? []
            m.isbn = ids.first { $0["type"] == "ISBN_13" }?["identifier"] ?? ids.first { $0["type"] == "ISBN_10" }?["identifier"]
            var covers: [URL] = []
            if let isbn = m.isbn, let u = URL(string: "https://covers.openlibrary.org/b/isbn/\(isbn)-L.jpg?default=false") { covers.append(u) }
            if let links = v["imageLinks"] as? [String: String], let s = links["thumbnail"] ?? links["smallThumbnail"] {
                let big = s.replacingOccurrences(of: "http://", with: "https://").replacingOccurrences(of: "&edge=curl", with: "")
                if let u = URL(string: big) { covers.append(u) }
            }
            return MetadataCandidate(meta: m.cleaned(), coverURLs: covers, source: "Google Books")
        }
    }

    static func openLibrary(title: String, author: String) async -> [MetadataCandidate] {
        var found = await openLibrarySearch(["title": title, "author": author])
        if found.isEmpty { found = await openLibrarySearch(["q": "\(title) \(author)"]) }
        // search.json has no descriptions; fetch them from each work in parallel.
        return await withTaskGroup(of: (Int, String?).self) { group in
            for (i, f) in found.enumerated() {
                group.addTask {
                    guard let key = f.key, let u = URL(string: "https://openlibrary.org\(key).json"), let j = await get(u) else { return (i, nil) }
                    let d = j["description"]
                    return (i, (d as? String) ?? ((d as? [String: Any])?["value"] as? String))
                }
            }
            var out = found.map(\.candidate)
            for await (i, d) in group { if let d { out[i].meta.summary = HTMLText.strip((d.components(separatedBy: "\n----------").first ?? d)
                .replacingOccurrences(of: #"\[([^\]]+)\]\([^)]+\)"#, with: "$1", options: .regularExpression)) } }
            return out
        }
    }

    static func openLibrarySearch(_ params: [String: String]) async -> [(candidate: MetadataCandidate, key: String?)] {
        var c = URLComponents(string: "https://openlibrary.org/search.json")!
        c.queryItems = params.filter { !$0.value.trimmingCharacters(in: .whitespaces).isEmpty }.map { URLQueryItem(name: $0.key, value: $0.value) }
            + [.init(name: "limit", value: "8"),
               .init(name: "fields", value: "key,title,subtitle,author_name,first_publish_year,publisher,isbn,subject,cover_i,language,series")]
        guard let json = await get(c.url!), let docs = json["docs"] as? [[String: Any]] else { return [] }
        return docs.compactMap { d in
            guard var t = d["title"] as? String else { return nil }
            if let sub = d["subtitle"] as? String, !sub.isEmpty { t += ": " + sub }
            var m = BookMetadata(title: t, authors: d["author_name"] as? [String] ?? [])
            // Publisher/ISBN/language in search results come from an arbitrary edition — skip them.
            m.published = (d["first_publish_year"] as? Int).map(String.init)
            var seen = Set<String>()
            m.tags = Array((d["subject"] as? [String] ?? [])
                .filter { !$0.contains(":") && !$0.contains("=") && $0.count < 32 }
                .map { $0.prefix(1).uppercased() + $0.dropFirst() }
                .filter { seen.insert($0.lowercased()).inserted }
                .prefix(5))
            m.series = (d["series"] as? [String])?.first
            var covers: [URL] = []
            if let id = d["cover_i"] as? Int, let u = URL(string: "https://covers.openlibrary.org/b/id/\(id)-L.jpg") { covers.append(u) }
            return (MetadataCandidate(meta: m.cleaned(), coverURLs: covers, source: "Open Library"), d["key"] as? String)
        }
    }

    public static func downloadCover(_ c: MetadataCandidate) async -> Data? {
        for u in c.coverURLs {
            if let (d, r) = try? await URLSession.shared.data(from: u), (r as? HTTPURLResponse)?.statusCode == 200,
               d.count > 2000, ImageUtil.isImage(d) { return d }
        }
        return nil
    }
}
