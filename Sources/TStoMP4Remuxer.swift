import AVFoundation
import CoreMedia
import Foundation

/// Pure-Swift lossless MPEG-TS (H.264 + AAC) -> MP4 remuxer using Apple's native AVAssetWriter passthrough.
/// Zero external frameworks, zero re-encoding, zero quality loss, 100% iOS Photos compatible.
final class TStoMP4Remuxer {
    private static let aacSampleRates: [Double] = [
        96000, 88200, 64000, 48000, 44100, 32000,
        24000, 22050, 16000, 12000, 11025, 8000, 7350
    ]

    private struct VideoFrame {
        let avccData: Data
        let pts: Int64 // 90kHz ticks
        let dts: Int64 // 90kHz ticks
        let isKeyframe: Bool
    }

    private struct AudioFrame {
        let rawAAC: Data
        let pts: Int64 // 90kHz ticks
        let sampleRate: Double
        let channels: UInt32
    }

    private struct DemuxedEpisode {
        let sps: Data?
        let pps: Data?
        let sampleRate: Double
        let channels: UInt32
        let videoFrames: [VideoFrame]
        let audioFrames: [AudioFrame]
        let durationTicks: Int64
    }

    enum RemuxError: LocalizedError {
        case noTracksFound
        case formatDescFailed(OSStatus)
        case writerFailed(String)

        var errorDescription: String? {
            switch self {
            case .noTracksFound: return "No H.264 video track found in TS stream."
            case .formatDescFailed(let s): return "Could not create media format description (\(s))."
            case .writerFailed(let msg): return "MP4 writer failed: \(msg)"
            }
        }
    }

    /// Remuxes one or more MPEG-TS files into a single lossless `.mp4` file.
    static func remux(tsFiles: [URL], outputMP4: URL) async throws {
        var firstSPS: Data?
        var firstPPS: Data?
        var firstSampleRate: Double = 44100
        var firstChannels: UInt32 = 2
        var hasAudio = false

        var allVideo: [VideoFrame] = []
        var allAudio: [AudioFrame] = []
        var timelineOffsetTicks: Int64 = 0

        for url in tsFiles {
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            let ep = demuxTS(data: data)
            if firstSPS == nil, let s = ep.sps { firstSPS = s }
            if firstPPS == nil, let p = ep.pps { firstPPS = p }
            if !hasAudio, !ep.audioFrames.isEmpty {
                hasAudio = true
                firstSampleRate = ep.sampleRate
                firstChannels = ep.channels
            }

            let minVideo = ep.videoFrames.map(\.dts).min() ?? Int64.max
            let minAudio = ep.audioFrames.map(\.pts).min() ?? Int64.max
            let epStart = min(minVideo, minAudio)
            guard epStart != Int64.max else { continue }

            let shift = timelineOffsetTicks - epStart
            for vf in ep.videoFrames {
                allVideo.append(VideoFrame(
                    avccData: vf.avccData,
                    pts: max(0, vf.pts + shift),
                    dts: max(0, vf.dts + shift),
                    isKeyframe: vf.isKeyframe
                ))
            }
            for af in ep.audioFrames {
                allAudio.append(AudioFrame(
                    rawAAC: af.rawAAC,
                    pts: max(0, af.pts + shift),
                    sampleRate: af.sampleRate,
                    channels: af.channels
                ))
            }
            timelineOffsetTicks += max(ep.durationTicks, 3000)
        }

        guard let sps = firstSPS, let pps = firstPPS, !allVideo.isEmpty else {
            throw RemuxError.noTracksFound
        }

        let videoFormatDesc = try makeH264FormatDescription(sps: sps, pps: pps)
        let audioFormatDesc = hasAudio ? try makeAACFormatDescription(sampleRate: firstSampleRate, channels: firstChannels) : nil

        try? FileManager.default.removeItem(at: outputMP4)
        let writer = try AVAssetWriter(outputURL: outputMP4, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true

        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: videoFormatDesc)
        videoInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(videoInput) else {
            throw RemuxError.writerFailed("Cannot add passthrough video input.")
        }
        writer.add(videoInput)

        var audioInput: AVAssetWriterInput?
        if let aDesc = audioFormatDesc {
            let aIn = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: aDesc)
            aIn.expectsMediaDataInRealTime = false
            if writer.canAdd(aIn) {
                writer.add(aIn)
                audioInput = aIn
            }
        }

        guard writer.startWriting() else {
            throw RemuxError.writerFailed(writer.error?.localizedDescription ?? "startWriting failed")
        }
        writer.startSession(atSourceTime: .zero)

        // Feed video and audio concurrently via requestMediaDataWhenReady so AVAssetWriter can interleave without deadlocking
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let group = DispatchGroup()

            group.enter()
            let videoQueue = DispatchQueue(label: "com.refren.remux.video")
            var vIdx = 0
            var lastVideoDTS: Int64 = -1
            var videoFinished = false
            videoInput.requestMediaDataWhenReady(on: videoQueue) {
                while videoInput.isReadyForMoreMediaData {
                    if writer.status != .writing || vIdx >= allVideo.count {
                        if !videoFinished {
                            videoFinished = true
                            videoInput.markAsFinished()
                            group.leave()
                        }
                        return
                    }
                    let vf = allVideo[vIdx]
                    vIdx += 1
                    let safeDTS = vf.dts <= lastVideoDTS ? (lastVideoDTS + 1) : vf.dts
                    lastVideoDTS = safeDTS
                    let safePTS = max(vf.pts, safeDTS)
                    if let sample = makeVideoSampleBuffer(
                        data: vf.avccData,
                        formatDesc: videoFormatDesc,
                        pts: CMTime(value: safePTS, timescale: 90000),
                        dts: CMTime(value: safeDTS, timescale: 90000),
                        isKeyframe: vf.isKeyframe
                    ) {
                        if !videoInput.append(sample) {
                            if !videoFinished {
                                videoFinished = true
                                videoInput.markAsFinished()
                                group.leave()
                            }
                            return
                        }
                    }
                }
            }

            if let aIn = audioInput, let aDesc = audioFormatDesc, !allAudio.isEmpty {
                group.enter()
                let audioQueue = DispatchQueue(label: "com.refren.remux.audio")
                var aIdx = 0
                var lastAudioPTS: Int64 = -1
                let frameDurTicks = max(1, Int64((1024.0 / firstSampleRate) * 90000.0))
                var audioFinished = false
                aIn.requestMediaDataWhenReady(on: audioQueue) {
                    while aIn.isReadyForMoreMediaData {
                        if writer.status != .writing || aIdx >= allAudio.count {
                            if !audioFinished {
                                audioFinished = true
                                aIn.markAsFinished()
                                group.leave()
                            }
                            return
                        }
                        let af = allAudio[aIdx]
                        aIdx += 1
                        let safePTS = af.pts <= lastAudioPTS ? (lastAudioPTS + frameDurTicks) : af.pts
                        lastAudioPTS = safePTS
                        if let sample = makeAudioSampleBuffer(
                            data: af.rawAAC,
                            formatDesc: aDesc,
                            pts: CMTime(value: safePTS, timescale: 90000),
                            duration: CMTime(value: 1024, timescale: CMTimeScale(firstSampleRate))
                        ) {
                            if !aIn.append(sample) {
                                if !audioFinished {
                                    audioFinished = true
                                    aIn.markAsFinished()
                                    group.leave()
                                }
                                return
                            }
                        }
                    }
                }
            } else if let aIn = audioInput {
                aIn.markAsFinished()
            }

            group.notify(queue: DispatchQueue.global(qos: .userInitiated)) {
                cont.resume()
            }
        }

        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            writer.finishWriting { cont.resume() }
        }

        if writer.status != .completed {
            throw RemuxError.writerFailed(writer.error?.localizedDescription ?? "finishWriting status \(writer.status.rawValue)")
        }
    }

    // MARK: - MPEG-TS Demuxer

    private static func demuxTS(data: Data) -> DemuxedEpisode {
        let count = data.count
        var pmtPID: UInt16 = 0
        var videoPID: UInt16 = 0
        var audioPID: UInt16 = 0

        var videoPES = Data()
        var audioPES = Data()

        var sps: Data?
        var pps: Data?
        var sampleRate: Double = 44100
        var channels: UInt32 = 2
        var videoFrames: [VideoFrame] = []
        var audioFrames: [AudioFrame] = []

        func flushVideoPES() {
            guard videoPES.count > 14 else { videoPES.removeAll(keepingCapacity: true); return }
            if let (pts, dts, es) = parsePES(videoPES) {
                var avcc = Data()
                var isIDR = false
                for nal in splitAnnexB(es) {
                    guard !nal.isEmpty else { continue }
                    let nalType = nal[0] & 0x1F
                    if nalType == 7 {
                        if sps == nil { sps = nal }
                    } else if nalType == 8 {
                        if pps == nil { pps = nal }
                    } else if nalType == 9 {
                        continue // Access Unit Delimiter
                    } else {
                        if nalType == 5 { isIDR = true }
                        var len = UInt32(nal.count).bigEndian
                        withUnsafeBytes(of: &len) { avcc.append(contentsOf: $0) }
                        avcc.append(nal)
                    }
                }
                if !avcc.isEmpty {
                    videoFrames.append(VideoFrame(avccData: avcc, pts: pts, dts: dts, isKeyframe: isIDR))
                }
            }
            videoPES.removeAll(keepingCapacity: true)
        }

        func flushAudioPES() {
            guard audioPES.count > 14 else { audioPES.removeAll(keepingCapacity: true); return }
            if let (pts, _, es) = parsePES(audioPES) {
                let parsed = parseADTSFrames(es, basePTS: pts)
                for f in parsed {
                    sampleRate = f.sampleRate
                    channels = f.channels
                    audioFrames.append(f)
                }
            }
            audioPES.removeAll(keepingCapacity: true)
        }

        data.withUnsafeBytes { rawBuf in
            guard let ptr = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return }
            var offset = 0
            // Find first 0x47 sync byte
            while offset + 188 <= count && ptr[offset] != 0x47 {
                offset += 1
            }

            while offset + 188 <= count {
                if ptr[offset] != 0x47 {
                    offset += 1
                    continue
                }
                let b1 = ptr[offset + 1]
                let b2 = ptr[offset + 2]
                let b3 = ptr[offset + 3]

                let pusi = (b1 & 0x40) != 0
                let pid = (UInt16(b1 & 0x1F) << 8) | UInt16(b2)
                let afc = (b3 >> 4) & 0x03

                var payloadStart = offset + 4
                if afc == 0 || afc == 2 {
                    offset += 188
                    continue
                }
                if afc == 3 {
                    let afLen = Int(ptr[offset + 4])
                    payloadStart = offset + 5 + afLen
                }
                let packetEnd = offset + 188
                if payloadStart < packetEnd {
                    if pid == 0x0000 && pmtPID == 0 {
                        var p = payloadStart
                        if pusi { p += 1 + Int(ptr[p]) }
                        if p + 12 <= packetEnd && ptr[p] == 0x00 {
                            let secLen = (Int(ptr[p + 1] & 0x0F) << 8) | Int(ptr[p + 2])
                            let tableEnd = min(packetEnd, p + 3 + secLen - 4)
                            var cur = p + 8
                            while cur + 4 <= tableEnd {
                                let progNum = (UInt16(ptr[cur]) << 8) | UInt16(ptr[cur + 1])
                                let progPID = (UInt16(ptr[cur + 2] & 0x1F) << 8) | UInt16(ptr[cur + 3])
                                if progNum != 0 {
                                    pmtPID = progPID
                                    break
                                }
                                cur += 4
                            }
                        }
                    } else if pid == pmtPID && pmtPID != 0 && (videoPID == 0 || audioPID == 0) {
                        var p = payloadStart
                        if pusi { p += 1 + Int(ptr[p]) }
                        if p + 12 <= packetEnd && ptr[p] == 0x02 {
                            let secLen = (Int(ptr[p + 1] & 0x0F) << 8) | Int(ptr[p + 2])
                            let progInfoLen = (Int(ptr[p + 10] & 0x0F) << 8) | Int(ptr[p + 11])
                            let tableEnd = min(packetEnd, p + 3 + secLen - 4)
                            var cur = p + 12 + progInfoLen
                            while cur + 5 <= tableEnd {
                                let streamType = ptr[cur]
                                let elemPID = (UInt16(ptr[cur + 1] & 0x1F) << 8) | UInt16(ptr[cur + 2])
                                let esInfoLen = (Int(ptr[cur + 3] & 0x0F) << 8) | Int(ptr[cur + 4])
                                if streamType == 0x1B && videoPID == 0 {
                                    videoPID = elemPID
                                } else if streamType == 0x0F && audioPID == 0 {
                                    audioPID = elemPID
                                }
                                cur += 5 + esInfoLen
                            }
                        }
                    } else if pid == videoPID && videoPID != 0 {
                        if pusi { flushVideoPES() }
                        videoPES.append(ptr.advanced(by: payloadStart), count: packetEnd - payloadStart)
                    } else if pid == audioPID && audioPID != 0 {
                        if pusi { flushAudioPES() }
                        audioPES.append(ptr.advanced(by: payloadStart), count: packetEnd - payloadStart)
                    }
                }
                offset += 188
            }
        }

        flushVideoPES()
        flushAudioPES()

        let minT = min(videoFrames.map(\.pts).min() ?? 0, audioFrames.map(\.pts).min() ?? Int64.max)
        let maxT = max(videoFrames.map(\.pts).max() ?? 0, audioFrames.map(\.pts).max() ?? 0)
        let dur = max(0, maxT - (minT == Int64.max ? 0 : minT)) + 3000

        return DemuxedEpisode(
            sps: sps,
            pps: pps,
            sampleRate: sampleRate,
            channels: channels,
            videoFrames: videoFrames,
            audioFrames: audioFrames,
            durationTicks: dur
        )
    }

    private static func parsePES(_ pes: Data) -> (pts: Int64, dts: Int64, es: Data)? {
        guard pes.count >= 9, pes[0] == 0x00, pes[1] == 0x00, pes[2] == 0x01 else { return nil }
        let ptsDtsFlags = (pes[7] >> 6) & 0x03
        let headerLen = Int(pes[8])
        let esStart = 9 + headerLen
        guard esStart < pes.count else { return nil }

        var pts: Int64 = 0
        var dts: Int64 = 0
        if ptsDtsFlags >= 2 && pes.count >= 14 {
            pts = decodeTimestamp(pes, offset: 9)
            dts = pts
        }
        if ptsDtsFlags == 3 && pes.count >= 19 {
            dts = decodeTimestamp(pes, offset: 14)
        }
        return (pts, dts, pes.subdata(in: esStart..<pes.count))
    }

    private static func decodeTimestamp(_ data: Data, offset: Int) -> Int64 {
        let b0 = Int64(data[offset])
        let b1 = Int64(data[offset + 1])
        let b2 = Int64(data[offset + 2])
        let b3 = Int64(data[offset + 3])
        let b4 = Int64(data[offset + 4])
        return ((b0 & 0x0E) << 29) | (b1 << 22) | ((b2 & 0xFE) << 14) | (b3 << 7) | (b4 >> 1)
    }

    private static func splitAnnexB(_ data: Data) -> [Data] {
        var result: [Data] = []
        let bytes = [UInt8](data)
        let n = bytes.count
        var i = 0
        var nalStart = -1

        while i < n {
            let is4 = (i + 3 < n && bytes[i] == 0 && bytes[i + 1] == 0 && bytes[i + 2] == 0 && bytes[i + 3] == 1)
            let is3 = !is4 && (i + 2 < n && bytes[i] == 0 && bytes[i + 1] == 0 && bytes[i + 2] == 1)
            if is4 || is3 {
                if nalStart >= 0 && i > nalStart {
                    result.append(Data(bytes[nalStart..<i]))
                }
                i += is4 ? 4 : 3
                nalStart = i
            } else {
                i += 1
            }
        }
        if nalStart >= 0 && n > nalStart {
            result.append(Data(bytes[nalStart..<n]))
        }
        return result
    }

    private static func parseADTSFrames(_ data: Data, basePTS: Int64) -> [AudioFrame] {
        var frames: [AudioFrame] = []
        let bytes = [UInt8](data)
        let n = bytes.count
        var i = 0
        var frameIdx = 0

        while i + 7 <= n {
            if bytes[i] == 0xFF && (bytes[i + 1] & 0xF0) == 0xF0 {
                let protectionAbsent = bytes[i + 1] & 0x01
                let headerLen = protectionAbsent == 1 ? 7 : 9
                let freqIdx = Int((bytes[i + 2] >> 2) & 0x0F)
                let chanCfg = UInt32(((bytes[i + 2] & 0x01) << 2) | ((bytes[i + 3] >> 6) & 0x03))
                let frameLen = (Int(bytes[i + 3] & 0x03) << 11) | (Int(bytes[i + 4]) << 3) | Int(bytes[i + 5] >> 5)

                guard frameLen > headerLen, i + frameLen <= n else { break }
                let sr = (freqIdx < aacSampleRates.count) ? aacSampleRates[freqIdx] : 44100.0
                let ch = chanCfg == 0 ? 2 : chanCfg
                let rawAAC = Data(bytes[(i + headerLen)..<(i + frameLen)])
                let framePTS = basePTS + Int64(Double(frameIdx) * (1024.0 / sr) * 90000.0)
                frames.append(AudioFrame(rawAAC: rawAAC, pts: framePTS, sampleRate: sr, channels: ch))
                i += frameLen
                frameIdx += 1
            } else {
                i += 1
            }
        }
        return frames
    }

    // MARK: - CoreMedia Helpers

    private static func makeH264FormatDescription(sps: Data, pps: Data) throws -> CMVideoFormatDescription {
        var formatDesc: CMVideoFormatDescription?
        let status: OSStatus = sps.withUnsafeBytes { spsBuf in
            pps.withUnsafeBytes { ppsBuf in
                guard let spsPtr = spsBuf.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let ppsPtr = ppsBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                    return -1
                }
                let pointers: [UnsafePointer<UInt8>] = [spsPtr, ppsPtr]
                let sizes: [Int] = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: 2,
                    parameterSetPointers: pointers,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &formatDesc
                )
            }
        }
        guard status == noErr, let desc = formatDesc else {
            throw RemuxError.formatDescFailed(status)
        }
        return desc
    }

    private static func makeAACFormatDescription(sampleRate: Double, channels: UInt32) throws -> CMAudioFormatDescription {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: 1024,
            mBytesPerFrame: 0,
            mChannelsPerFrame: channels,
            mBitsPerChannel: 0,
            mReserved: 0
        )
        var desc: CMAudioFormatDescription?
        let status = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &desc
        )
        guard status == noErr, let out = desc else {
            throw RemuxError.formatDescFailed(status)
        }
        return out
    }

    private static func makeVideoSampleBuffer(
        data: Data,
        formatDesc: CMVideoFormatDescription,
        pts: CMTime,
        dts: CMTime,
        isKeyframe: Bool
    ) -> CMSampleBuffer? {
        var blockBuffer: CMBlockBuffer?
        let count = data.count
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: count,
            flags: 0,
            blockBufferOut: &blockBuffer
        ) == kCMBlockBufferNoErr, let block = blockBuffer else { return nil }

        let copyStatus = data.withUnsafeBytes { ptr in
            CMBlockBufferReplaceDataBytes(with: ptr.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: count)
        }
        guard copyStatus == kCMBlockBufferNoErr else { return nil }

        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: pts, decodeTimeStamp: dts)
        var sampleSize = count
        var sampleBuffer: CMSampleBuffer?
        guard CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: formatDesc,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        ) == noErr, let sb = sampleBuffer else { return nil }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true) {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                Unmanaged.passUnretained(isKeyframe ? kCFBooleanFalse : kCFBooleanTrue).toOpaque()
            )
        }
        return sb
    }

    private static func makeAudioSampleBuffer(
        data: Data,
        formatDesc: CMAudioFormatDescription,
        pts: CMTime,
        duration: CMTime
    ) -> CMSampleBuffer? {
        var blockBuffer: CMBlockBuffer?
        let count = data.count
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: count,
            flags: 0,
            blockBufferOut: &blockBuffer
        ) == kCMBlockBufferNoErr, let block = blockBuffer else { return nil }

        let copyStatus = data.withUnsafeBytes { ptr in
            CMBlockBufferReplaceDataBytes(with: ptr.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: count)
        }
        guard copyStatus == kCMBlockBufferNoErr else { return nil }

        var timing = CMSampleTimingInfo(duration: duration, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var sampleSize = count
        var sampleBuffer: CMSampleBuffer?
        guard CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: formatDesc,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        ) == noErr else { return nil }

        return sampleBuffer
    }
}
