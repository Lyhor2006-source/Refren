import AVFoundation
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

        // If master playlist, pick highest bandwidth variant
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

        // Direct MP4 stream
        if urlStr.contains(".mp4") && !urlStr.contains(".m3u8") {
            let outURL = destFolder.appendingPathComponent(String(format: "ep_%04d.mp4", episode.index))
            let data = try await fetchBytes(url: streamURL)
            try data.write(to: outURL)
            return outURL
        }

        // HLS playlist -> download all .ts segments in order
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

    /// Downloads all selected episodes and merges them losslessly into one file (or saves individual files if mergeInOne == false).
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
            let pct = mergeInOne ? min(92.0, (Double(doneCount) / Double(total)) * 92.0) : (Double(doneCount) / Double(total)) * 100.0
            onProgress(MergeProgress(
                state: .downloading,
                completedEps: doneCount,
                totalEps: total,
                percent: pct,
                message: "Downloaded \(doneCount)/\(total) (\(ep.title))"
            ))
        }

        if !mergeInOne {
            var lastSaved = seriesDir
            for (idx, part) in partFiles.enumerated() {
                let ep = sorted[idx]
                let dest = seriesDir.appendingPathComponent("\(ep.title).\(part.pathExtension)")
                try? FileManager.default.removeItem(at: dest)
                try FileManager.default.moveItem(at: part, to: dest)
                lastSaved = dest
            }
            onProgress(MergeProgress(state: .completed, completedEps: total, totalEps: total, percent: 100, message: "Saved \(total) episodes to Files/Refren/\(safeTitle)", outputURL: lastSaved))
            return lastSaved
        }

        onProgress(MergeProgress(state: .merging, completedEps: total, totalEps: total, percent: 95, message: "Merging \(total) episodes losslessly (no quality loss)..."))

        let firstTag = String(format: "EP%02d", sorted.first!.index)
        let lastTag = String(format: "EP%02d", sorted.last!.index)
        let allMP4 = partFiles.allSatisfy { $0.pathExtension.lowercased() == "mp4" }

        let finalURL: URL
        if allMP4 {
            finalURL = seriesDir.appendingPathComponent("\(safeTitle) - Full (\(firstTag)-\(lastTag)).mp4")
            try? FileManager.default.removeItem(at: finalURL)
            try await mergeMP4Lossless(parts: partFiles, outputURL: finalURL)
        } else {
            // Lossless MPEG-TS concatenation -> remux to MP4 via AVAssetExportPresetPassthrough if supported, else keep lossless .ts
            let combinedTS = tmpDir.appendingPathComponent("combined.ts")
            FileManager.default.createFile(atPath: combinedTS.path, contents: nil)
            let outHandle = try FileHandle(forWritingTo: combinedTS)
            for part in partFiles {
                if await cancellation.isCancelled() { throw CancellationError() }
                let inHandle = try FileHandle(forReadingFrom: part)
                while let chunk = try inHandle.read(upToCount: 4 * 1024 * 1024), !chunk.isEmpty {
                    try outHandle.write(contentsOf: chunk)
                }
                try? inHandle.close()
            }
            try? outHandle.close()

            let mp4Target = seriesDir.appendingPathComponent("\(safeTitle) - Full (\(firstTag)-\(lastTag)).mp4")
            try? FileManager.default.removeItem(at: mp4Target)
            if await remuxToMP4Passthrough(source: combinedTS, destination: mp4Target) {
                finalURL = mp4Target
            } else {
                let tsTarget = seriesDir.appendingPathComponent("\(safeTitle) - Full (\(firstTag)-\(lastTag)).ts")
                try? FileManager.default.removeItem(at: tsTarget)
                try FileManager.default.moveItem(at: combinedTS, to: tsTarget)
                finalURL = tsTarget
            }
        }

        onProgress(MergeProgress(
            state: .completed,
            completedEps: total,
            totalEps: total,
            percent: 100,
            message: "Done! Merged \(total) episodes (Lossless · Original Quality)",
            outputURL: finalURL
        ))
        return finalURL
    }

    private func mergeMP4Lossless(parts: [URL], outputURL: URL) async throws {
        let comp = AVMutableComposition()
        guard let compVideo = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw NSError(domain: "Refren", code: 20, userInfo: [NSLocalizedDescriptionKey: "Could not create video composition track."])
        }
        let compAudio = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        var cursor = CMTime.zero

        for part in parts {
            let asset = AVURLAsset(url: part)
            let duration = try await asset.load(.duration)
            let range = CMTimeRange(start: .zero, duration: duration)
            if let vTrack = try await asset.loadTracks(withMediaType: .video).first {
                try compVideo.insertTimeRange(range, of: vTrack, at: cursor)
            }
            if let aTrack = try await asset.loadTracks(withMediaType: .audio).first {
                try? compAudio?.insertTimeRange(range, of: aTrack, at: cursor)
            }
            cursor = CMTimeAdd(cursor, duration)
        }

        guard let exporter = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetPassthrough) else {
            throw NSError(domain: "Refren", code: 21, userInfo: [NSLocalizedDescriptionKey: "AVAssetExportPresetPassthrough unavailable."])
        }
        exporter.outputURL = outputURL
        exporter.outputFileType = .mp4
        exporter.shouldOptimizeForNetworkUse = true
        await exporter.export()
        if exporter.status != .completed {
            throw exporter.error ?? NSError(domain: "Refren", code: 22, userInfo: [NSLocalizedDescriptionKey: "Lossless MP4 export failed."])
        }
    }

    private func remuxToMP4Passthrough(source: URL, destination: URL) async -> Bool {
        let asset = AVURLAsset(url: source)
        guard let exporter = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
            return false
        }
        exporter.outputURL = destination
        exporter.outputFileType = .mp4
        exporter.shouldOptimizeForNetworkUse = true
        await exporter.export()
        return exporter.status == .completed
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
