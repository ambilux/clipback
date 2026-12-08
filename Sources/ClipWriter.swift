import AVFoundation
import CoreMedia

/// Owned PCM audio chunk copied immediately out of ScreenCaptureKit / AVCaptureSession
/// so system buffer pools are never held across the replay window.
struct AudioChunk {
    let pts: CMTime
    let duration: CMTime
    let sampleRate: Double
    let channels: Int
    let frameCount: Int
    /// Interleaved 32-bit float samples (`frameCount * channels`).
    let samples: [Float]

    var endTime: CMTime { CMTimeAdd(pts, duration) }

    init?(sampleBuffer: CMSampleBuffer, pts overridePTS: CMTime? = nil) {
        guard let formatDescription = sampleBuffer.formatDescription,
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(formatDescription)?.pointee,
              asbd.mFormatID == kAudioFormatLinearPCM,
              asbd.mSampleRate > 0,
              asbd.mChannelsPerFrame > 0 else { return nil }
        let frames = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frames > 0 else { return nil }

        let format = AVAudioFormat(cmAudioFormatDescription: formatDescription)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else {
            return nil
        }
        buffer.frameLength = AVAudioFrameCount(frames)
        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sampleBuffer, at: 0, frameCount: Int32(frames), into: buffer.mutableAudioBufferList
        )
        guard status == noErr else { return nil }

        let ch = Int(format.channelCount)
        let interleaved = format.isInterleaved
        var out: [Float]
        if let data = buffer.floatChannelData {
            if interleaved || ch == 1 {
                out = Array(UnsafeBufferPointer(start: data[0], count: frames * ch))
            } else {
                out = [Float](repeating: 0, count: frames * ch)
                for f in 0..<frames {
                    for c in 0..<ch {
                        out[f * ch + c] = data[c][f]
                    }
                }
            }
        } else if let data = buffer.int16ChannelData {
            out = [Float](repeating: 0, count: frames * ch)
            for f in 0..<frames {
                for c in 0..<ch {
                    let raw = interleaved ? data[0][f * ch + c] : data[c][f]
                    out[f * ch + c] = Float(raw) / 32_768
                }
            }
        } else if let data = buffer.int32ChannelData {
            out = [Float](repeating: 0, count: frames * ch)
            for f in 0..<frames {
                for c in 0..<ch {
                    let raw = interleaved ? data[0][f * ch + c] : data[c][f]
                    out[f * ch + c] = Float(raw) / 2_147_483_648
                }
            }
        } else {
            return nil
        }

        let resolvedPTS = overridePTS ?? sampleBuffer.presentationTimeStamp
        let dur = sampleBuffer.duration.isValid && sampleBuffer.duration.seconds > 0
            ? sampleBuffer.duration
            : CMTime(value: CMTimeValue(frames), timescale: CMTimeScale(asbd.mSampleRate))
        self.pts = resolvedPTS
        self.duration = dur
        self.sampleRate = asbd.mSampleRate
        self.channels = ch
        self.frameCount = frames
        self.samples = out
    }
}

/// Turns a snapshot of the replay buffer into an .mp4 file.
/// Video is copied as-is (already H.264), audio is encoded to AAC.
enum ClipWriter {
    static func write(
        video: [CMSampleBuffer],
        audio: [AudioChunk],
        microphone: [AudioChunk] = [],
        includeAudio: Bool,
        includeMicrophone: Bool = false,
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
        // track (silence in between) and mix the microphone into it if enabled,
        // so there is always sound and everything stays in sync.
        var sounds: [CMSampleBuffer] = []
        if includeAudio || includeMicrophone {
            let (buffers, audioStats, micStats) = continuousAudio(
                system: includeAudio ? audio : [],
                microphone: includeMicrophone ? microphone : [],
                start: sessionStart,
                end: end
            )
            sounds = buffers
            var parts = ["video \(frames.count) frames"]
            if includeAudio { parts.append("audio \(audioStats.summary)") }
            if includeMicrophone { parts.append("mic \(micStats.summary)") }
            Log.write("save \(url.lastPathComponent): \(parts.joined(separator: ", "))")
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

    /// Mixes the captured system and microphone audio buffers onto one continuous
    /// 48 kHz 32-bit float stereo timeline from `start` to `end` and cuts it into
    /// equal chunks. Accepts interleaved and non-interleaved PCM (ScreenCaptureKit
    /// sends the latter) and resamples microphones whose native rate isn't 48 kHz.
    struct AudioStats {
        var received = 0
        var used = 0
        var outside = 0
        var usedSeconds: Double = 0
        var peak: Float = 0
        var firstFormat: String?

        var peakText: String {
            peak > 0 ? String(format: "%.1f dB", 20 * log10(peak)) : "silent"
        }

        var summary: String {
            String(format: "%d buffers (%d used, %.1f s, %d outside), peak %@",
                   received, used, usedSeconds, outside, peakText) +
            (firstFormat.map { ", format \($0)" } ?? "")
        }
    }

    static func continuousAudio(
        system: [AudioChunk],
        microphone: [AudioChunk] = [],
        start: CMTime,
        end: CMTime
    ) -> ([CMSampleBuffer], AudioStats, AudioStats) {
        let channels = 2
        let sampleRate = 48_000.0
        let totalFrames = Int((CMTimeSubtract(end, start).seconds * sampleRate).rounded())
        guard totalFrames > 0 else { return ([], AudioStats(), AudioStats()) }

        var (pcm, audioStats) = renderTrack(
            from: system, start: start, totalFrames: totalFrames, sampleRate: sampleRate, channels: channels
        )
        let micStats: AudioStats
        if !microphone.isEmpty {
            let (micPCM, stats) = renderTrack(
                from: microphone, start: start, totalFrames: totalFrames, sampleRate: sampleRate, channels: channels
            )
            micStats = stats
            // Raw macOS microphone input typically peaks around -18 to -26 dB, much quieter
            // than system audio. Gently boost real speech toward -6 dB at save time (capped
            // at +12 dB so quiet room noise is never amplified into loud hiss).
            let micGain: Float = stats.peak > 0.015 ? min(4.0, max(1.0, 0.5 / stats.peak)) : 1.0
            for i in 0..<pcm.count {
                pcm[i] = max(-1, min(1, pcm[i] + micPCM[i] * micGain))
            }
        } else {
            micStats = AudioStats()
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
        ) == noErr, let format else { return ([], audioStats, micStats) }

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
            ) == noErr, let block else { return ([], audioStats, micStats) }
            let copied = pcm.withUnsafeBytes { raw in
                CMBlockBufferReplaceDataBytes(
                    with: raw.baseAddress! + frame * channels * 4, blockBuffer: block,
                    offsetIntoDestination: 0, dataLength: bytes
                )
            }
            guard copied == noErr else { return ([], audioStats, micStats) }

            let pts = CMTimeAdd(start, CMTime(value: CMTimeValue(frame), timescale: CMTimeScale(sampleRate)))
            var sampleBuffer: CMSampleBuffer?
            guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
                sampleCount: count, presentationTimeStamp: pts, packetDescriptions: nil,
                sampleBufferOut: &sampleBuffer
            ) == noErr, let sampleBuffer else { return ([], audioStats, micStats) }
            result.append(sampleBuffer)
            frame += count
        }
        return (result, audioStats, micStats)
    }

    /// Places one stream's chunks onto a `sampleRate` stereo float timeline,
    /// linearly resampling chunks whose native rate differs from `sampleRate`.
    private static func renderTrack(
        from chunks: [AudioChunk],
        start: CMTime,
        totalFrames: Int,
        sampleRate: Double,
        channels: Int
    ) -> ([Float], AudioStats) {
        var stats = AudioStats()
        stats.received = chunks.count
        var pcm = [Float](repeating: 0, count: totalFrames * channels)
        for chunk in chunks {
            if stats.firstFormat == nil {
                stats.firstFormat = "\(Int(chunk.sampleRate)) Hz, \(chunk.channels) ch"
            }
            let frameCount = chunk.frameCount
            let srcRate = chunk.sampleRate
            let sameRate = abs(srcRate - sampleRate) < 1
            let outCount = sameRate ? frameCount : Int((Double(frameCount) * sampleRate / srcRate).rounded())
            let offset = Int((CMTimeSubtract(chunk.pts, start).seconds * sampleRate).rounded())
            if frameCount <= 0 || outCount <= 0 || offset + outCount <= 0 || offset >= totalFrames {
                stats.outside += 1
                continue
            }

            let sourceChannels = chunk.channels
            let samples = chunk.samples
            if sameRate {
                for frame in 0..<frameCount {
                    let target = offset + frame
                    if target < 0 { continue }
                    if target >= totalFrames { break }
                    for c in 0..<channels {
                        let v = samples[frame * sourceChannels + min(c, sourceChannels - 1)]
                        pcm[target * channels + c] = v
                        stats.peak = max(stats.peak, abs(v))
                    }
                }
            } else {
                let ratio = srcRate / sampleRate
                for outFrame in 0..<outCount {
                    let target = offset + outFrame
                    if target < 0 { continue }
                    if target >= totalFrames { break }
                    let srcPos = Double(outFrame) * ratio
                    let i0 = min(Int(srcPos), frameCount - 1)
                    let i1 = min(i0 + 1, frameCount - 1)
                    let frac = Float(srcPos - Double(i0))
                    for c in 0..<channels {
                        let sc = min(c, sourceChannels - 1)
                        let v = samples[i0 * sourceChannels + sc] * (1 - frac)
                              + samples[i1 * sourceChannels + sc] * frac
                        pcm[target * channels + c] = v
                        stats.peak = max(stats.peak, abs(v))
                    }
                }
            }
            stats.used += 1
            stats.usedSeconds += Double(frameCount) / srcRate
        }
        return (pcm, stats)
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
