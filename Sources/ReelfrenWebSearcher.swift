import Foundation
import SwiftUI
import WebKit

@MainActor
final class ReelfrenWebSearcher: NSObject, ObservableObject, WKNavigationDelegate {
    @Published var needsVerification = false
    @Published var isReady = false

    let webView: WKWebView
    private var readyContinuations: [CheckedContinuation<Void, Error>] = []
    private var isLoadingSession = false
    private var pollTimer: Timer?

    override init() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        self.webView = WKWebView(frame: .zero, configuration: config)
        super.init()
        self.webView.navigationDelegate = self
        self.webView.customUserAgent = ReelfrenAPI.userAgent
    }

    func ensureSession(lang: String = "en", forceReload: Bool = false) async throws {
        if !forceReload, isReady, let host = webView.url?.host, host.contains("reelfren.net") {
            let title = (try? await webView.evaluateJavaScript("document.title") as? String) ?? ""
            if !title.lowercased().contains("just a moment") {
                return
            }
        }

        if !forceReload && isLoadingSession {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                self.readyContinuations.append(cont)
            }
            return
        }

        isLoadingSession = true
        let targetURL = URL(string: "https://reelfren.net/search?lang=\(lang)")!
        webView.load(URLRequest(url: targetURL))

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            self.readyContinuations.append(cont)
            self.pollTimer?.invalidate()
            self.pollTimer = Timer.scheduledTimer(withTimeInterval: 0.7, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    await self?.checkPageReady()
                }
            }
        }
    }

    private func resumeAll(returning: Void) {
        isLoadingSession = false
        pollTimer?.invalidate()
        let list = readyContinuations
        readyContinuations.removeAll()
        for c in list { c.resume(returning: ()) }
    }

    private func resumeAll(throwing error: Error) {
        isLoadingSession = false
        pollTimer?.invalidate()
        let list = readyContinuations
        readyContinuations.removeAll()
        for c in list { c.resume(throwing: error) }
    }

    private func checkPageReady() async {
        guard !readyContinuations.isEmpty else {
            pollTimer?.invalidate()
            isLoadingSession = false
            return
        }
        let title = ((try? await webView.evaluateJavaScript("document.title") as? String) ?? "").lowercased()
        let host = webView.url?.host?.lowercased() ?? ""
        if title.contains("just a moment") || title.contains("attention required") {
            if !needsVerification {
                needsVerification = true
            }
            return
        }
        if host.contains("reelfren.net"), !title.isEmpty {
            let len = (try? await webView.evaluateJavaScript("document.body ? document.body.innerText.length : 0") as? Int) ?? 0
            if len > 80 {
                isReady = true
                needsVerification = false
                resumeAll(returning: ())
            }
        }
    }

    func cancelVerification() {
        needsVerification = false
        resumeAll(throwing: NSError(domain: "Refren", code: 1, userInfo: [NSLocalizedDescriptionKey: "Verification cancelled."]))
    }

    func search(query: String, provider: String, lang: String, offset: Int = 0) async throws -> (items: [ReelfrenSearchItem], hasMore: Bool) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ([], false) }

        try await ensureSession(lang: lang, forceReload: false)

        var comps = URLComponents()
        comps.path = "/api/search"
        comps.queryItems = [
            URLQueryItem(name: "q", value: trimmed),
            URLQueryItem(name: "provider", value: provider),
            URLQueryItem(name: "lang", value: lang),
            URLQueryItem(name: "offset", value: String(offset)),
            URLQueryItem(name: "cv", value: "shell-data-v1")
        ]
        let path = comps.string ?? "/api/search"
        let js = """
        const res = await fetch(\(try JSONEncoder().encode(path).utf8String), {
            credentials: 'include',
            headers: { 'accept': 'application/json, text/plain, */*' }
        });
        const text = await res.text();
        return JSON.stringify({ status: res.status, ok: res.ok, text });
        """

        let raw = try await webView.callAsyncJavaScript(js, arguments: [:], in: nil, contentWorld: .page) as? String ?? ""
        guard let data = raw.data(using: .utf8),
              let env = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NSError(domain: "Refren", code: 2, userInfo: [NSLocalizedDescriptionKey: "Invalid search response."])
        }

        let status = env["status"] as? Int ?? 0
        let text = env["text"] as? String ?? ""
        if status == 403 || text.contains("Just a moment...") || text.contains("cf_chl_opt") {
            isReady = false
            try await ensureSession(lang: lang, forceReload: true)
            let retryRaw = try await webView.callAsyncJavaScript(js, arguments: [:], in: nil, contentWorld: .page) as? String ?? ""
            guard let retryData = retryRaw.data(using: .utf8),
                  let retryEnv = try JSONSerialization.jsonObject(with: retryData) as? [String: Any],
                  let retryText = retryEnv["text"] as? String else {
                throw NSError(domain: "Refren", code: 3, userInfo: [NSLocalizedDescriptionKey: "Verification required."])
            }
            return try parseSearchPayload(retryText, defaultProvider: provider, lang: lang)
        }

        return try parseSearchPayload(text, defaultProvider: provider, lang: lang)
    }

    private func parseSearchPayload(_ text: String, defaultProvider: String, lang: String) throws -> (items: [ReelfrenSearchItem], hasMore: Bool) {
        guard let jsonData = text.data(using: .utf8),
              let obj = try JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else {
            throw NSError(domain: "Refren", code: 4, userInfo: [NSLocalizedDescriptionKey: "Failed to parse ReelFren search JSON."])
        }
        let hasMore = obj["hasMore"] as? Bool ?? false
        let arr = obj["data"] as? [[String: Any]] ?? []
        let items: [ReelfrenSearchItem] = arr.compactMap { d in
            let id = String(describing: d["id"] ?? "")
            guard !id.isEmpty else { return nil }
            let prov = (d["provider"] as? String ?? defaultProvider).lowercased()
            let title = d["title"] as? String ?? id
            let cover = d["cover"] as? String ?? ""
            let intro = d["intro"] as? String ?? ""
            let eps = d["episodes"] as? Int ?? 0
            let slug = ReelfrenAPI.slugify(title)
            let watchUrl = "https://reelfren.net/watch/\(prov)/\(id)-\(slug)?ep=1&lang=\(lang)"
            return ReelfrenSearchItem(id: "\(prov)_\(id)", provider: prov, title: title, cover: cover, intro: intro, episodes: eps, watchUrl: watchUrl)
        }
        return (items, hasMore)
    }
}

private extension Data {
    var utf8String: String { String(data: self, encoding: .utf8) ?? "\"\"" }
}

struct VerificationWebSheet: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
