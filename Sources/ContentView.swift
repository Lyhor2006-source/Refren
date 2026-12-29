import SwiftUI
import UIKit

struct ContentView: View {
    @StateObject private var searcher = ReelfrenWebSearcher()

    @State private var selectedTab = 0
    @State private var linkInput = ""
    @State private var searchQuery = ""
    @State private var selectedProvider = "blinkdrama"
    @State private var selectedLang = "en"
    @State private var searchResults: [ReelfrenSearchItem] = []
    @State private var searchOffset = 0
    @State private var searchHasMore = false
    @State private var isSearching = false

    @State private var series: ReelfrenSeries?
    @State private var selectedQuality = "1080"
    @State private var selectedEpisodes: Set<String> = []
    @State private var mergeInOne = true
    @State private var isScraping = false
    @State private var errorMessage: String?

    @State private var progress = MergeProgress()
    @State private var activeCancellation: MergeCancellation?
    @State private var savedToast: String?
    @State private var shareURL: URL?

    var body: some View {
        TabView(selection: $selectedTab) {
            NavigationStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        scrapeCard
                        searchCard

                        if let err = errorMessage {
                            Text(err)
                                .font(.footnote.weight(.medium))
                                .foregroundColor(.red)
                                .padding(10)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color.red.opacity(0.14))
                                .cornerRadius(10)
                        }

                        if let toast = savedToast {
                            Text(toast)
                                .font(.footnote.weight(.semibold))
                                .foregroundColor(.green)
                                .padding(10)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color.green.opacity(0.14))
                                .cornerRadius(10)
                        }

                        if progress.state != .idle {
                            progressCard
                        }

                        Toggle(isOn: $mergeInOne) {
                            Label("Merge in One (Lossless · No Quality Loss)", systemImage: "film.stack")
                                .font(.subheadline.weight(.semibold))
                        }
                        .tint(.orange)
                        .padding(12)
                        .background(Color.white.opacity(0.06))
                        .cornerRadius(12)

                        if isScraping {
                            ProgressView("Scraping ReelFren...")
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 24)
                        } else if let s = series {
                            seriesSection(s)
                        }
                    }
                    .padding()
                }
                .background(Color(red: 0.05, green: 0.05, blue: 0.07).ignoresSafeArea())
                .navigationTitle("Refren")
            }
            .tabItem { Label("ReelFren", systemImage: "film") }
            .tag(0)

            DownloadsLibraryView()
                .tabItem { Label("Downloads", systemImage: "folder.fill") }
                .tag(1)
        }
        .preferredColorScheme(.dark)
        .background(
            Group {
                if !searcher.needsVerification {
                    VerificationWebSheet(webView: searcher.webView)
                        .frame(width: 1, height: 1)
                        .opacity(0.01)
                        .allowsHitTesting(false)
                }
            }
        )
        .sheet(isPresented: $searcher.needsVerification, onDismiss: {
            if !searcher.isReady {
                searcher.cancelVerification()
            }
        }) {
            NavigationStack {
                VerificationWebSheet(webView: searcher.webView)
                    .navigationTitle("Complete Verification")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel") { searcher.cancelVerification() }
                        }
                    }
            }
        }
        .sheet(item: Binding(
            get: { shareURL.map { IdentifiableURL(url: $0) } },
            set: { shareURL = $0?.url }
        )) { item in
            ShareSheet(items: [item.url])
        }
    }

    private var scrapeCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("PASTE REELFREN LINK")
                .font(.caption.weight(.bold))
                .foregroundColor(.secondary)
            HStack(spacing: 8) {
                TextField("https://reelfren.net/watch/...", text: $linkInput)
                    .textFieldStyle(.plain)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .padding(10)
                    .background(Color.white.opacity(0.08))
                    .cornerRadius(10)

                Button {
                    if let clip = UIPasteboard.general.string {
                        linkInput = clip.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                } label: {
                    Image(systemName: "doc.on.clipboard")
                        .padding(10)
                        .background(Color.white.opacity(0.1))
                        .cornerRadius(10)
                }

                Button("Scrape") {
                    Task { await scrape(url: linkInput) }
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
                .disabled(linkInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isScraping)
            }
        }
        .padding(12)
        .background(Color.white.opacity(0.05))
        .cornerRadius(14)
    }

    private var searchCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("SEARCH TITLE")
                .font(.caption.weight(.bold))
                .foregroundColor(.secondary)

            HStack(spacing: 8) {
                TextField("Search drama title (e.g. Mafia Queen)", text: $searchQuery)
                    .textFieldStyle(.plain)
                    .submitLabel(.search)
                    .onSubmit { Task { await runSearch(offset: 0, append: false) } }
                    .padding(10)
                    .background(Color.white.opacity(0.08))
                    .cornerRadius(10)

                Button {
                    Task { await runSearch(offset: 0, append: false) }
                } label: {
                    if isSearching {
                        ProgressView().tint(.black)
                    } else {
                        Text("Search").fontWeight(.semibold)
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
                .disabled(searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSearching)
            }

            HStack(spacing: 8) {
                Picker("Provider", selection: $selectedProvider) {
                    ForEach(ReelfrenProvider.all) { p in
                        Text(p.label).tag(p.id)
                    }
                }
                .pickerStyle(.menu)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.white.opacity(0.08))
                .cornerRadius(8)

                Picker("Language", selection: $selectedLang) {
                    ForEach(ReelfrenLanguage.all) { l in
                        Text(l.label).tag(l.id)
                    }
                }
                .pickerStyle(.menu)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.white.opacity(0.08))
                .cornerRadius(8)
            }

            if !searchResults.isEmpty {
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                    ForEach(searchResults) { item in
                        Button {
                            linkInput = item.watchUrl
                            Task { await scrape(url: item.watchUrl, cover: item.cover, intro: item.intro) }
                        } label: {
                            HStack(alignment: .top, spacing: 8) {
                                AsyncImage(url: URL(string: item.cover)) { img in
                                    img.resizable().scaledToFill()
                                } placeholder: {
                                    Color.white.opacity(0.1)
                                }
                                .frame(width: 44, height: 64)
                                .clipped()
                                .cornerRadius(6)

                                VStack(alignment: .leading, spacing: 4) {
                                    Text(item.title)
                                        .font(.caption.weight(.semibold))
                                        .foregroundColor(.white)
                                        .lineLimit(2)
                                        .multilineTextAlignment(.leading)
                                    Text("\(item.provider) · \(item.episodes) eps")
                                        .font(.caption2)
                                        .foregroundColor(.secondary)
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(8)
                            .background(Color.white.opacity(0.07))
                            .cornerRadius(10)
                        }
                    }
                }

                if searchHasMore {
                    Button("Load More") {
                        Task { await runSearch(offset: searchOffset + 1, append: true) }
                    }
                    .frame(maxWidth: .infinity)
                    .buttonStyle(.bordered)
                }
            }
        }
        .padding(12)
        .background(Color.white.opacity(0.05))
        .cornerRadius(14)
    }

    private var progressCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(progress.state.rawValue.uppercased())
                    .font(.caption2.weight(.heavy))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(progressColor)
                    .foregroundColor(.black)
                    .clipShape(Capsule())

                Text(progress.message)
                    .font(.caption.weight(.semibold))
                    .lineLimit(2)

                Spacer()

                Text("\(Int(progress.percent.rounded()))%")
                    .font(.subheadline.weight(.bold).monospacedDigit())
            }

            ProgressView(value: progress.percent, total: 100)
                .tint(progressColor)
                .scaleEffect(x: 1, y: 2, anchor: .center)

            HStack(spacing: 10) {
                if progress.state == .downloading || progress.state == .merging {
                    Button("Cancel", role: .destructive) {
                        Task { await activeCancellation?.cancel() }
                    }
                    .buttonStyle(.bordered)
                }
                if let out = progress.outputURL {
                    Button("Save to Photos") {
                        Task {
                            do {
                                try await HLSDownloaderAndMerger.saveToPhotos(fileURL: out)
                                savedToast = "Saved merged video to Photos."
                            } catch {
                                errorMessage = error.localizedDescription
                            }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.green)

                    Button("Share / Files") {
                        shareURL = out
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
        .padding(12)
        .background(progressColor.opacity(0.14))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(progressColor.opacity(0.45), lineWidth: 1))
        .cornerRadius(12)
    }

    private var progressColor: Color {
        switch progress.state {
        case .completed: return .green
        case .merging: return .blue
        case .error: return .red
        default: return .orange
        }
    }

    private func seriesSection(_ s: ReelfrenSeries) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                if let poster = s.poster, let url = URL(string: poster) {
                    AsyncImage(url: url) { img in
                        img.resizable().scaledToFill()
                    } placeholder: {
                        Color.white.opacity(0.1)
                    }
                    .frame(width: 72, height: 100)
                    .clipped()
                    .cornerRadius(8)
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text(s.title)
                        .font(.headline)
                    Text("\(s.provider.uppercased()) · \(s.lang.uppercased()) · \(s.episodes.count) Episodes")
                        .font(.caption)
                        .foregroundColor(.secondary)

                    Picker("Quality", selection: $selectedQuality) {
                        ForEach(s.qualities) { q in
                            Text(q.label).tag(q.value)
                        }
                    }
                    .pickerStyle(.segmented)
                }
            }

            HStack(spacing: 8) {
                Button("Select All") { selectedEpisodes = Set(s.episodes.map(\.id)) }
                    .buttonStyle(.bordered)
                Button("Clear") { selectedEpisodes.removeAll() }
                    .buttonStyle(.bordered)
                Spacer()
                Button(mergeInOne ? "Merge Selected" : "Download Selected") {
                    let chosen = s.episodes.filter { selectedEpisodes.contains($0.id) }
                    Task { await startDownload(series: s, episodes: chosen) }
                }
                .buttonStyle(.bordered)
                .disabled(selectedEpisodes.isEmpty || progress.state == .downloading || progress.state == .merging)
            }

            Button {
                Task { await startDownload(series: s, episodes: s.episodes) }
            } label: {
                Label(mergeInOne ? "Download Full & Merge Lossless (\(s.episodes.count) eps)" : "Download All (\(s.episodes.count) eps)", systemImage: "arrow.down.circle.fill")
                    .font(.subheadline.weight(.bold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .tint(.orange)
            .disabled(progress.state == .downloading || progress.state == .merging)

            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 5), spacing: 8) {
                ForEach(s.episodes) { ep in
                    let on = selectedEpisodes.contains(ep.id)
                    Button {
                        if on { selectedEpisodes.remove(ep.id) } else { selectedEpisodes.insert(ep.id) }
                    } label: {
                        Text(ep.title)
                            .font(.caption.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(on ? Color.orange : Color.white.opacity(0.08))
                            .foregroundColor(on ? .black : .white)
                            .cornerRadius(8)
                    }
                }
            }
        }
        .padding(12)
        .background(Color.white.opacity(0.05))
        .cornerRadius(14)
    }

    private func runSearch(offset: Int, append: Bool) async {
        guard !isSearching else { return }
        isSearching = true
        errorMessage = nil
        do {
            let res = try await searcher.search(query: searchQuery, provider: selectedProvider, lang: selectedLang, offset: offset)
            if append { searchResults.append(contentsOf: res.items) } else { searchResults = res.items }
            searchOffset = offset
            searchHasMore = res.hasMore
        } catch is CancellationError {
            // Ignore duplicate/cancelled search attempts
        } catch {
            errorMessage = error.localizedDescription
        }
        isSearching = false
    }

    private func scrape(url: String, cover: String? = nil, intro: String? = nil) async {
        isScraping = true
        errorMessage = nil
        do {
            let scraped = try await ReelfrenAPI.shared.scrapeSeries(rawURL: url, cachedCover: cover, cachedIntro: intro)
            series = scraped
            selectedQuality = scraped.qualities.first?.value ?? "1080"
            selectedEpisodes = Set(scraped.episodes.map(\.id))
        } catch {
            errorMessage = error.localizedDescription
        }
        isScraping = false
    }

    private func startDownload(series: ReelfrenSeries, episodes: [ReelfrenEpisode]) async {
        errorMessage = nil
        savedToast = nil
        let token = MergeCancellation()
        activeCancellation = token
        do {
            _ = try await HLSDownloaderAndMerger.shared.download(
                seriesTitle: series.title,
                episodes: episodes,
                quality: selectedQuality,
                mergeInOne: mergeInOne,
                cancellation: token
            ) { prog in
                Task { @MainActor in
                    self.progress = prog
                }
            }
        } catch is CancellationError {
            progress.state = .cancelled
        } catch {
            progress.state = .error
            progress.message = error.localizedDescription
            errorMessage = error.localizedDescription
        }
        activeCancellation = nil
    }
}

struct DownloadsLibraryView: View {
    @State private var files: [URL] = []
    @State private var shareItem: IdentifiableURL?

    var body: some View {
        NavigationStack {
            List {
                if files.isEmpty {
                    Text("No downloaded videos yet. Saved files also appear in the iOS Files app under On My iPhone → Refren.")
                        .foregroundColor(.secondary)
                } else {
                    ForEach(files, id: \.self) { file in
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(file.lastPathComponent).font(.subheadline.weight(.medium))
                                Text(file.deletingLastPathComponent().lastPathComponent).font(.caption).foregroundColor(.secondary)
                            }
                            Spacer()
                            Button {
                                shareItem = IdentifiableURL(url: file)
                            } label: {
                                Image(systemName: "square.and.arrow.up")
                            }
                        }
                    }
                    .onDelete { offsets in
                        for idx in offsets {
                            try? FileManager.default.removeItem(at: files[idx])
                        }
                        reload()
                    }
                }
            }
            .navigationTitle("Downloads")
            .onAppear(perform: reload)
            .refreshable { reload() }
            .sheet(item: $shareItem) { item in
                ShareSheet(items: [item.url])
            }
        }
    }

    private func reload() {
        let root = HLSDownloaderAndMerger.downloadsRoot()
        let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey])
        var found: [URL] = []
        while let url = enumerator?.nextObject() as? URL {
            let ext = url.pathExtension.lowercased()
            if ext == "mp4" || ext == "ts" {
                found.append(url)
            }
        }
        files = found.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
}

struct IdentifiableURL: Identifiable {
    let id = UUID()
    let url: URL
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
