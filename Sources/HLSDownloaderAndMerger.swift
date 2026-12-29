import AVFoundation
import FFmpeg_Kit
import Foundation
import Photos

actor MergeCancellation {
    private var cancelled = false
    func cancel() { cancelled = true }
    func isCancelled() -> Bool { cancelled }
}

final class HLSDownloaderAndMerger {
    static let shared = HLSDownloaderAndMerger()
    private init() {}

    static func downloadsRoot() -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let root = docs.appendingPathComponent("Refren", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    static func sanitizeFilename(_ raw: String) -> String {
        let invalid = CharacterSet(charactersIn: "/:\\?%*|\"<>")
        let cleaned = raw.components(separatedBy: invalid).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "ReelFren Drama" : String(cleaned.prefix(80))
    }

    private func makeRequest(url: URL) -> URLRequest {
        var req = URLRequest(url: url)
        req.setValue(ReelfrenAPI.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("https://reelfren.net/", forHTTPHeaderField: "Referer")
        req.setValue("https://reelfren.net", forHTTPHeaderField: "Origin")
        return req
    }

    private func fetchBytes(url: URL) async throws -> Data {
        var lastError: Error?
        for _ in 0..<3 {
            do {
                let (data, resp) = try await URLSession.shared.data(for: makeRequest(url: url))
                if let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) {
                    return data
                }
            } catch {
                lastError = error
            }
            try? await Task.sleep(nanoseconds: 400_000_000)
        }
        throw lastError ?? NSError(domain: "Refren", code: 10, userInfo: [NSLocalizedDescriptionKey: "Failed to fetch \(url.lastPathComponent)"])
    }

    private func resolveHLSPlaylistSegments(m3u8URL: URL) async throws -> [URL] {
        let data = try await fetchBytes(url: m3u8URL)
        guard let text = String(data: data, encoding: .utf8) else {
            return []
        }
        let lines = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }

        if lines.contains(where: { $0.hasPrefix("#EXT-X-STREAM-INF:") }) {
            var bestBW = -1
            var bestURL: URL?
            for (i, line) in lines.enumerated() where line.hasPrefix("#EXT-X-STREAM-INF:") {
                let bw = line.components(separatedBy: ",")
                    .first(where: { $0.contains("BANDWIDTH=") })
                    .flatMap { Int($0.replacingOccurrences(of: "BANDWIDTH=", with: "").filter(\.isNumber)) } ?? 0
                if let nextLine = lines[(i + 1)...].first(where: { !$0.isEmpty && !$0.hasPrefix("#") }),
                   let resolved = URL(string: nextLine, relativeTo: m3u8URL)?.absoluteURL {
                    if bw >= bestBW {
                        bestBW = bw
                        bestURL = resolved
                    }
                }
            }
            if let variant = bestURL {
                return try await resolveHLSPlaylistSegments(m3u8URL: variant)
            }
        }

        var segments: [URL] = []
        for line in lines {
            if line.isEmpty || line.hasPrefix("#") { continue }
            if let segURL = URL(string: line, relativeTo: m3u8URL)?.absoluteURL {
                segments.append(segURL)
            }
        }
        return segments
    }

    private func downloadEpisodeToTSOrMP4(episode: ReelfrenEpisode, quality: String, destFolder: URL, cancellation: MergeCancellation) async throws -> URL {
        let streamURL = try await ReelfrenAPI.shared.resolveEpisodeStream(episodeURL: episode.url, preferredQuality: quality)
        let urlStr = streamURL.absoluteString.lowercased()

        if urlStr.contains(".mp4") && !urlStr.contains(".m3u8") {
            let outURL = destFolder.appendingPathComponent(String(format: "ep_%04d.mp4", episode.index))
            let data = try await fetchBytes(url: streamURL)
            try data.write(to: outURL)
            return outURL
        }

        let segments = try await resolveHLSPlaylistSegments(m3u8URL: streamURL)
        guard !segments.isEmpty else {
            throw NSError(domain: "Refren", code: 11, userInfo: [NSLocalizedDescriptionKey: "Empty HLS playlist for \(episode.title)"])
        }

        let outURL = destFolder.appendingPathComponent(String(format: "ep_%04d.ts", episode.index))
        FileManager.default.createFile(atPath: outURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: outURL)
        defer { try? handle.close() }

        for seg in segments {
            if await cancellation.isCancelled() {
                throw CancellationError()
            }
            let bytes = try await fetchBytes(url: seg)
            try handle.write(contentsOf: bytes)
        }
        return outURL
    }

    private func runFFmpeg(_ args: [String]) async -> (ok: Bool, logs: String) {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let session = FFmpegKit.execute(withArguments: args)
                let rc = session?.getReturnCode()
                let ok = ReturnCode.isSuccess(rc)
                let logs = session?.getOutput() ?? ""
                cont.resume(returning: (ok, logs))
            }
        }
    }

    private func remuxSingleTSToMP4(source: URL, destination: URL) async -> Bool {
        try? FileManager.default.removeItem(at: destination)
        let r1 = await runFFmpeg([
            "-y", "-i", source.path,
            "-c", "copy",
            "-bsf:a", "aac_adtstoasc",
            "-movflags", "+faststart",
            destination.path
        ])
        if r1.ok && FileManager.default.fileExists(atPath: destination.path) {
            return true
        }
        try? FileManager.default.removeItem(at: destination)
        let r2 = await runFFmpeg([
            "-y", "-i", source.path,
            "-c", "copy",
            "-movflags", "+faststart",
            destination.path
        ])
        return r2.ok && FileManager.default.fileExists(atPath: destination.path)
    }

    /// Downloads all selected episodes and merges them losslessly into a valid iOS Photos-compatible MP4.
    func download(
        seriesTitle: String,
        episodes: [ReelfrenEpisode],
        quality: String,
        mergeInOne: Bool,
        cancellation: MergeCancellation,
        onProgress: @escaping @Sendable (MergeProgress) -> Void
    ) async throws -> URL {
        let sorted = episodes.sorted { $0.index < $1.index }
        guard !sorted.isEmpty else {
            throw NSError(domain: "Refren", code: 12, userInfo: [NSLocalizedDescriptionKey: "No episodes selected."])
        }

        let safeTitle = Self.sanitizeFilename(seriesTitle)
        let seriesDir = Self.downloadsRoot().appendingPathComponent(safeTitle, isDirectory: true)
        try FileManager.default.createDirectory(at: seriesDir, withIntermediateDirectories: true)

        let tmpDir = seriesDir.appendingPathComponent(".tmp_\(Int(Date().timeIntervalSince1970))", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let total = sorted.count
        onProgress(MergeProgress(state: .downloading, completedEps: 0, totalEps: total, percent: 0, message: "Starting download of \(total) episodes..."))

        var partFiles: [URL] = []
        for (idx, ep) in sorted.enumerated() {
            if await cancellation.isCancelled() {
                onProgress(MergeProgress(state: .cancelled, completedEps: idx, totalEps: total, percent: 0, message: "Download cancelled."))
                throw CancellationError()
            }
            let fileURL = try await downloadEpisodeToTSOrMP4(episode: ep, quality: quality, destFolder: tmpDir, cancellation: cancellation)
            partFiles.append(fileURL)

            let doneCount = idx + 1
            let pct = mergeInOne ? min(90.0, (Double(doneCount) / Double(total)) * 90.0) : (Double(doneCount) / Double(total)) * 90.0
            onProgress(MergeProgress(
                state: .downloading,
                completedEps: doneCount,
                totalEps: total,
                percent: pct,
                message: "Downloaded \(doneCount)/\(total) (\(ep.title))"
            ))
        }

        if !mergeInOne {
            onProgress(MergeProgress(state: .merging, completedEps: total, totalEps: total, percent: 94, message: "Remuxing \(total) episodes to MP4 (lossless)..."))
            var lastSaved = seriesDir
            for (idx, part) in partFiles.enumerated() {
                let ep = sorted[idx]
                let destMP4 = seriesDir.appendingPathComponent("\(ep.title).mp4")
                if part.pathExtension.lowercased() == "mp4" {
                    try? FileManager.default.removeItem(at: destMP4)
                    try FileManager.default.moveItem(at: part, to: destMP4)
                } else {
                    _ = await remuxSingleTSToMP4(source: part, destination: destMP4)
                }
                lastSaved = destMP4
            }
            onProgress(MergeProgress(state: .completed, completedEps: total, totalEps: total, percent: 100, message: "Saved \(total) MP4 episodes to Files/Refren/\(safeTitle)", outputURL: lastSaved))
            return lastSaved
        }

        onProgress(MergeProgress(state: .merging, completedEps: total, totalEps: total, percent: 94, message: "Merging \(total) episodes into MP4 losslessly (FFmpeg)..."))

        let firstTag = String(format: "EP%02d", sorted.first!.index)
        let lastTag = String(format: "EP%02d", sorted.last!.index)
        let finalMP4 = seriesDir.appendingPathComponent("\(safeTitle) - Full (\(firstTag)-\(lastTag)).mp4")
        try? FileManager.default.removeItem(at: finalMP4)

        let listURL = tmpDir.appendingPathComponent("concat.txt")
        let listContent = partFiles
            .map { "file '\($0.path.replacingOccurrences(of: "'", with: "'\\''"))'" }
            .joined(separator: "\n")
        try listContent.write(to: listURL, atomically: true, encoding: .utf8)

        let hasTS = partFiles.contains { $0.pathExtension.lowercased() == "ts" }
        var args = ["-y", "-f", "concat", "-safe", "0", "-i", listURL.path, "-c", "copy"]
        if hasTS {
            args.append(contentsOf: ["-bsf:a", "aac_adtstoasc"])
        }
        args.append(contentsOf: ["-movflags", "+faststart", finalMP4.path])

        var res = await runFFmpeg(args)
        if !res.ok || !FileManager.default.fileExists(atPath: finalMP4.path) {
            // Retry without aac_adtstoasc in case audio stream is already ASC
            try? FileManager.default.removeItem(at: finalMP4)
            res = await runFFmpeg([
                "-y", "-f", "concat", "-safe", "0",
                "-i", listURL.path,
                "-c", "copy",
                "-movflags", "+faststart",
                finalMP4.path
            ])
        }

        guard res.ok, FileManager.default.fileExists(atPath: finalMP4.path) else {
            let tail = String(res.logs.suffix(220))
            throw NSError(domain: "Refren", code: 25, userInfo: [NSLocalizedDescriptionKey: "FFmpeg merge failed: \(tail)"])
        }

        onProgress(MergeProgress(
            state: .completed,
            completedEps: total,
            totalEps: total,
            percent: 100,
            message: "Done! Merged \(total) episodes into MP4 (Lossless · Original Quality)",
            outputURL: finalMP4
        ))
        return finalMP4
    }

    static func saveToPhotos(fileURL: URL) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            throw NSError(domain: "Refren", code: 30, userInfo: [NSLocalizedDescriptionKey: "Photos permission denied."])
        }
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: fileURL)
        }
    }
}
