import Foundation

struct ParsedReelfrenURL {
    let provider: String
    let id: String
    let slug: String
    let ep: Int
    let lang: String
    let server: String
}

struct VideoAPIQuality: Decodable {
    let label: String?
    let url: String?
    let format: String?
}

struct VideoAPIResponse: Decodable {
    let title: String?
    let episodeNumber: Int?
    let totalEpisodes: Int?
    let locked: Bool?
    let videoUrl: String?
    let qualityList: [VideoAPIQuality]?
    let sourceServer: String?
    let error: String?
}

enum ReelfrenAPIError: LocalizedError {
    case invalidURL
    case httpError(Int)
    case apiError(String)
    case noStream

    var errorDescription: String? {
        switch self {
        case .invalidURL: return "Invalid ReelFren watch or drama link."
        case .httpError(let code): return "ReelFren API returned HTTP \(code)."
        case .apiError(let msg): return msg
        case .noStream: return "No playable stream URL found for this episode."
        }
    }
}

final class ReelfrenAPI {
    static let shared = ReelfrenAPI()
    static let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1"

    private init() {}

    static func slugify(_ title: String) -> String {
        let lower = title.lowercased()
        let allowed = lower.map { ($0.isASCII && ($0.isLetter || $0.isNumber)) ? $0 : "-" }
        let collapsed = String(allowed)
            .split(separator: "-", omittingEmptySubsequences: true)
            .joined(separator: "-")
        return collapsed.isEmpty ? "drama" : collapsed
    }

    static func parseURL(_ raw: String) -> ParsedReelfrenURL? {
        guard let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              let host = url.host?.lowercased(),
              host == "reelfren.net" || host.hasSuffix(".reelfren.net") else {
            return nil
        }
        let comps = url.pathComponents.filter { $0 != "/" }
        guard comps.count >= 3, comps[0].lowercased() == "watch" || comps[0].lowercased() == "drama" else {
            return nil
        }
        let provider = comps[1].lowercased()
        let idSlug = comps[2]
        var id = idSlug
        var slug = ""
        if let dash = idSlug.firstIndex(of: "-") {
            id = String(idSlug[..<dash])
            slug = String(idSlug[idSlug.index(after: dash)...])
        }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let qDict = Dictionary(uniqueKeysWithValues: query.compactMap { item -> (String, String)? in
            guard let v = item.value else { return nil }
            return (item.name, v)
        })
        if let qId = qDict["id"], !qId.isEmpty { id = qId }
        let ep = max(1, Int(qDict["ep"] ?? "1") ?? 1)
        let lang = qDict["lang"] ?? "en"
        let server = qDict["server"] ?? "1"
        return ParsedReelfrenURL(provider: provider, id: id, slug: slug, ep: ep, lang: lang, server: server)
    }

    static func normalizeStreamURL(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") {
            return trimmed
        }
        if trimmed.hasPrefix("/api/proxy/") {
            return "https://proxy.reelfren.net\(trimmed)"
        }
        if trimmed.hasPrefix("/") {
            return "https://api.reelfren.net\(trimmed)"
        }
        return trimmed
    }

    func fetchVideoAPI(provider: String, id: String, ep: Int, lang: String, server: String = "1") async throws -> VideoAPIResponse {
        var comps = URLComponents(string: "https://api.reelfren.net/api/video")!
        comps.queryItems = [
            URLQueryItem(name: "provider", value: provider),
            URLQueryItem(name: "id", value: id),
            URLQueryItem(name: "ep", value: String(ep)),
            URLQueryItem(name: "lang", value: lang),
            URLQueryItem(name: "server", value: server),
            URLQueryItem(name: "cv", value: "v21")
        ]
        var req = URLRequest(url: comps.url!)
        req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("https://reelfren.net", forHTTPHeaderField: "Origin")
        req.setValue("https://reelfren.net/", forHTTPHeaderField: "Referer")
        req.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse else { throw ReelfrenAPIError.httpError(0) }
        guard (200...299).contains(http.statusCode) else { throw ReelfrenAPIError.httpError(http.statusCode) }
        let decoded = try JSONDecoder().decode(VideoAPIResponse.self, from: data)
        if let err = decoded.error, !err.isEmpty {
            throw ReelfrenAPIError.apiError(err)
        }
        return decoded
    }

    func scrapeSeries(rawURL: String, cachedCover: String? = nil, cachedIntro: String? = nil) async throws -> ReelfrenSeries {
        guard let parsed = Self.parseURL(rawURL) else {
            throw ReelfrenAPIError.invalidURL
        }
        let attempts: [(Int, String)] = [
            (parsed.ep, parsed.server),
            (1, parsed.server),
            (1, parsed.server == "2" ? "1" : "2")
        ]
        var response: VideoAPIResponse?
        var lastError: Error?
        for (ep, srv) in attempts {
            do {
                let candidate = try await fetchVideoAPI(provider: parsed.provider, id: parsed.id, ep: ep, lang: parsed.lang, server: srv)
                if candidate.title != nil || candidate.totalEpisodes != nil || candidate.videoUrl != nil {
                    response = candidate
                    break
                }
            } catch {
                lastError = error
            }
        }
        guard let data = response else {
            throw lastError ?? ReelfrenAPIError.noStream
        }

        let title = data.title ?? (parsed.slug.isEmpty ? "\(parsed.provider) \(parsed.id)" : parsed.slug.replacingOccurrences(of: "-", with: " "))
        let total = max(1, data.totalEpisodes ?? parsed.ep)
        let slug = parsed.slug.isEmpty ? Self.slugify(title) : parsed.slug

        var qDict: [Int: ReelfrenQuality] = [:]
        for q in data.qualityList ?? [] {
            let digits = (q.label ?? "").filter(\.isNumber)
            if let h = Int(digits), h >= 144, h <= 2160 {
                qDict[h] = ReelfrenQuality(value: String(h), label: h >= 2160 ? "4K" : "\(h)P")
            }
        }
        let qualities = qDict.isEmpty
            ? [ReelfrenQuality(value: "1080", label: "1080P"), ReelfrenQuality(value: "720", label: "720P"), ReelfrenQuality(value: "480", label: "480P")]
            : qDict.keys.sorted(by: >).compactMap { qDict[$0] }

        let episodes = (1...total).map { i in
            ReelfrenEpisode(
                id: "rf_\(parsed.provider)_\(parsed.id)_ep\(i)",
                index: i,
                title: String(format: "EP%02d", i),
                url: "https://reelfren.net/watch/\(parsed.provider)/\(parsed.id)-\(slug)?ep=\(i)&lang=\(parsed.lang)"
            )
        }

        return ReelfrenSeries(
            id: "rf_\(parsed.provider)_\(parsed.id)",
            provider: parsed.provider,
            dramaId: parsed.id,
            lang: parsed.lang,
            title: title,
            synopsis: cachedIntro,
            poster: cachedCover,
            qualities: qualities,
            episodes: episodes
        )
    }

    func resolveEpisodeStream(episodeURL: String, preferredQuality: String = "1080") async throws -> URL {
        guard let parsed = Self.parseURL(episodeURL) else {
            throw ReelfrenAPIError.invalidURL
        }
        let servers = [parsed.server, parsed.server == "2" ? "1" : "2"]
        var response: VideoAPIResponse?
        var lastError: Error?
        for srv in servers {
            do {
                let candidate = try await fetchVideoAPI(provider: parsed.provider, id: parsed.id, ep: parsed.ep, lang: parsed.lang, server: srv)
                if candidate.videoUrl != nil || !(candidate.qualityList ?? []).isEmpty {
                    response = candidate
                    break
                }
            } catch {
                lastError = error
            }
        }
        guard let data = response else {
            throw lastError ?? ReelfrenAPIError.noStream
        }

        let prefH = Int(preferredQuality.filter(\.isNumber)) ?? 1080
        var chosen = ""
        let list = (data.qualityList ?? []).compactMap { item -> (Int, String)? in
            guard let raw = item.url, !raw.isEmpty else { return nil }
            let h = Int((item.label ?? "").filter(\.isNumber)) ?? 0
            return (h, Self.normalizeStreamURL(raw))
        }
        if !list.isEmpty {
            let under = list.filter { $0.0 > 0 && $0.0 <= prefH }.sorted { $0.0 > $1.0 }
            let sorted = list.sorted { $0.0 > $1.0 }
            chosen = (under.first ?? sorted.first)!.1
        } else if let direct = data.videoUrl, !direct.isEmpty {
            chosen = Self.normalizeStreamURL(direct)
        }

        guard let url = URL(string: chosen) else {
            throw ReelfrenAPIError.noStream
        }
        return url
    }
}
