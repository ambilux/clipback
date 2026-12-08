import AVFoundation
import CoreMedia

/// Turns a snapshot of the replay buffer into an .mp4 file.
/// Video is copied as-is (already H.264), audio is encoded to AAC.
enum ClipWriter {
    static func write(
        video: [CMSampleBuffer], audio: [CMSampleBuffer], includeAudio: Bool,
        start: CMTime, end: CMTime, to url: URL
    ) throws {
        // Begin at the last keyframe at or before `start`, so the first frame can be decoded.
        // Frames before `start` end up in the file but are hidden by an edit list.
        guard let firstIndex = video.lastIndex(where: { $0.presentationTimeStamp <= start && ReplayRecorder.isKeyframe($0) })
                ?? video.firstIndex(where: ReplayRecorder.isKeyframe)
        else { throw ClipError.nothingToSave }
        let frames = Array(video[firstIndex...])
        guard let videoFormat = frames.first?.formatDescription else { throw ClipError.nothingToSave }

        let sessionStart = max(start, frames[0].presentationTimeStamp)
        // macOS only sends audio while something is playing. Rebuild one gap-free
        // track (silence in between), so there is always sound and it stays in sync.
        var sounds: [CMSampleBuffer] = []
        if includeAudio {
            let (buffers, stats) = continuousAudio(from: audio, start: sessionStart, end: end)
            sounds = buffers
            Log.write("save \(url.lastPathComponent): video \(frames.count) frames, " +
                      "audio \(stats.received) buffers received, \(stats.used) used, \(stats.failed) unreadable, " +
                      "\(stats.skipped) skipped (format), \(stats.outside) outside clip, peak \(stats.peakText)" +
                      (stats.firstFormat.map { ", format \($0)" } ?? ""))
        } else {
            Log.write("save \(url.lastPathComponent): video \(frames.count) frames, sound off")
        }

        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true

        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: videoFormat)
        videoInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(videoInput) else { throw ClipError.writer("video track rejected") }
        writer.add(videoInput)

        var audioInput: AVAssetWriterInput?
        if let audioFormat = sounds.first?.formatDescription,
           let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(audioFormat)?.pointee {
            let channels = max(1, min(Int(asbd.mChannelsPerFrame), 2))
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: asbd.mSampleRate,
                AVNumberOfChannelsKey: channels,
                AVEncoderBitRateKey: 96_000 * channels,
            ]
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings, sourceFormatHint: audioFormat)
            input.expectsMediaDataInRealTime = false
            if writer.canAdd(input) {
                writer.add(input)
                audioInput = input
            }
        }

        guard writer.startWriting() else {
            throw ClipError.writer(writer.error?.localizedDescription ?? "could not start")
        }
        writer.startSession(atSourceTime: sessionStart)

        let group = DispatchGroup()
        feed(videoInput, frames, group)
        if let audioInput { feed(audioInput, sounds, group) }

        if group.wait(timeout: .now() + 60) == .timedOut || writer.status == .failed {
            let message = writer.error?.localizedDescription ?? "timed out"
            writer.cancelWriting()
            throw ClipError.writer(message)
        }

        writer.endSession(atSourceTime: end)
        let finished = DispatchSemaphore(value: 0)
        writer.finishWriting { finished.signal() }
        finished.wait()
        guard writer.status == .completed else {
            throw ClipError.writer(writer.error?.localizedDescription ?? "could not finish")
        }
    }

    /// Mixes the captured audio buffers onto one continuous 32-bit float stereo
    /// timeline from `start` to `end` and cuts it into equal chunks.
    /// Accepts interleaved and non-interleaved float PCM (ScreenCaptureKit sends the latter).
    struct AudioStats {
        var received = 0
        var used = 0
        var failed = 0
        var skipped = 0
        var outside = 0
        var peak: Float = 0
        var firstFormat: String?

        var peakText: String {
            peak > 0 ? String(format: "%.1f dB", 20 * log10(peak)) : "silent"
        }
    }

    static func continuousAudio(from samples: [CMSampleBuffer], start: CMTime, end: CMTime)
        -> ([CMSampleBuffer], AudioStats) {
        var stats = AudioStats()
        stats.received = samples.count
        let channels = 2
        let sampleRate = samples.lazy.compactMap { streamDescription($0)?.mSampleRate }.first ?? 48_000
        let totalFrames = Int((CMTimeSubtract(end, start).seconds * sampleRate).rounded())
        guard totalFrames > 0 else { return ([], stats) }

        var pcm = [Float](repeating: 0, count: totalFrames * channels)
        for sample in samples {
            guard let formatDescription = sample.formatDescription,
                  let desc = streamDescription(sample),
                  desc.mFormatID == kAudioFormatLinearPCM,
                  desc.mSampleRate == sampleRate,
                  desc.mChannelsPerFrame > 0
            else {
                stats.skipped += 1
                continue
            }
            let format = AVAudioFormat(cmAudioFormatDescription: formatDescription)
            if stats.firstFormat == nil {
                stats.firstFormat = "\(Int(desc.mSampleRate)) Hz, \(desc.mChannelsPerFrame) ch, " +
                    "\(desc.mBitsPerChannel) bit, flags \(desc.mFormatFlags)"
            }
            let offset = Int((CMTimeSubtract(sample.presentationTimeStamp, start).seconds * sampleRate).rounded())
            let frameCount = CMSampleBufferGetNumSamples(sample)
            if frameCount <= 0 || offset + frameCount <= 0 || offset >= totalFrames {
                stats.outside += 1
                continue
            }

            // Let Core Media copy the samples into a buffer we own. This works for every
            // PCM layout (interleaved or not, contiguous memory or not).
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)) else {
                stats.failed += 1
                continue
            }
            buffer.frameLength = AVAudioFrameCount(frameCount)
            let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
                sample, at: 0, frameCount: Int32(frameCount), into: buffer.mutableAudioBufferList
            )
            guard status == noErr else {
                stats.failed += 1
                continue
            }

            let sourceChannels = Int(format.channelCount)
            let interleaved = format.isInterleaved
            func value(_ frame: Int, _ channel: Int) -> Float {
                if let data = buffer.floatChannelData {
                    return interleaved ? data[0][frame * sourceChannels + channel] : data[channel][frame]
                }
                if let data = buffer.int16ChannelData {
                    let raw = interleaved ? data[0][frame * sourceChannels + channel] : data[channel][frame]
                    return Float(raw) / 32_768
                }
                if let data = buffer.int32ChannelData {
                    let raw = interleaved ? data[0][frame * sourceChannels + channel] : data[channel][frame]
                    return Float(raw) / 2_147_483_648
                }
                return 0
            }

            for frame in 0..<frameCount {
                let target = offset + frame
                if target < 0 { continue }
                if target >= totalFrames { break }
                for c in 0..<channels {
                    let v = value(frame, min(c, sourceChannels - 1))  // mono → both sides
                    pcm[target * channels + c] = v
                    stats.peak = max(stats.peak, abs(v))
                }
            }
            stats.used += 1
        }

        var outDescription = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(4 * channels),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(4 * channels),
            mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var format: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault, asbd: &outDescription, layoutSize: 0, layout: nil,
            magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &format
        ) == noErr, let format else { return ([], stats) }

        let chunk = 4096
        var result: [CMSampleBuffer] = []
        var frame = 0
        while frame < totalFrames {
            let count = min(chunk, totalFrames - frame)
            let bytes = count * channels * 4
            var block: CMBlockBuffer?
            guard CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: bytes,
                blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                dataLength: bytes, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block
            ) == noErr, let block else { return ([], stats) }
            let copied = pcm.withUnsafeBytes { raw in
                CMBlockBufferReplaceDataBytes(
                    with: raw.baseAddress! + frame * channels * 4, blockBuffer: block,
                    offsetIntoDestination: 0, dataLength: bytes
                )
            }
            guard copied == noErr else { return ([], stats) }

            let pts = CMTimeAdd(start, CMTime(value: CMTimeValue(frame), timescale: CMTimeScale(sampleRate)))
            var sampleBuffer: CMSampleBuffer?
            guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
                sampleCount: count, presentationTimeStamp: pts, packetDescriptions: nil,
                sampleBufferOut: &sampleBuffer
            ) == noErr, let sampleBuffer else { return ([], stats) }
            result.append(sampleBuffer)
            frame += count
        }
        return (result, stats)
    }

    private static func streamDescription(_ sample: CMSampleBuffer) -> AudioStreamBasicDescription? {
        guard let format = sample.formatDescription else { return nil }
        return CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee
    }

    /// Appends all samples to one input as fast as the writer accepts them.
    private static func feed(_ input: AVAssetWriterInput, _ samples: [CMSampleBuffer], _ group: DispatchGroup) {
        group.enter()
        let queue = DispatchQueue(label: "clipback.writer.\(input.mediaType.rawValue)")
        var index = 0
        var finished = false
        input.requestMediaDataWhenReady(on: queue) {
            guard !finished else { return }
            while input.isReadyForMoreMediaData && index < samples.count {
                if !input.append(samples[index]) {
                    index = samples.count  // writer failed; stop feeding
                    break
                }
                index += 1
            }
            if index >= samples.count {
                finished = true
                input.markAsFinished()
                group.leave()
            }
        }
    }
}
