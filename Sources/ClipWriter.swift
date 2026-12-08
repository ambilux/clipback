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
            var (micPCM, stats) = renderTrack(
                from: microphone, start: start, totalFrames: totalFrames, sampleRate: sampleRate, channels: channels
            )
            micStats = stats
            // 1. High-pass filter at 85 Hz removes low desk thumps, breath puffs and fan hum.
            Self.highPassFilter(&micPCM, channels: channels, sampleRate: sampleRate, cutoffHz: 85)
            // 2. Gentle voice boost from active speech loudness (capped at +9.5 dB so room
            //    noise stays quiet), paired with a smooth envelope limiter capped at -3.7 dB
            //    so sudden clicks or bumps never distort or get painfully loud.
            let micGain = Self.speechGain(for: micPCM, channels: channels, sampleRate: sampleRate)
            Self.mixMicrophone(micPCM, into: &pcm, gain: micGain, channels: channels, sampleRate: sampleRate)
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
    /// Contiguous chunks are stitched seamlessly without 1-sample rounding gaps
    /// so resampling (e.g. 44.1 kHz → 48 kHz) never introduces clicks or crackles.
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
        var lastEndFrame: Int?

        for idx in chunks.indices {
            let chunk = chunks[idx]
            if stats.firstFormat == nil {
                stats.firstFormat = "\(Int(chunk.sampleRate)) Hz, \(chunk.channels) ch"
            }
            let frameCount = chunk.frameCount
            let srcRate = chunk.sampleRate
            guard frameCount > 0, srcRate > 0 else { continue }

            let rawStart = Int((CMTimeSubtract(chunk.pts, start).seconds * sampleRate).rounded())
            let rawEnd = Int((CMTimeSubtract(chunk.endTime, start).seconds * sampleRate).rounded())
            let nominalOut = Int((Double(frameCount) * sampleRate / srcRate).rounded())

            // Snap to the previous chunk's end if within ±16 samples (~0.3 ms) so
            // 44.1 → 48 kHz rounding or tiny CoreAudio timestamp jitter never leaves
            // a 1-sample zero gap (which causes audible clicks/crackles).
            let offset: Int
            if let prevEnd = lastEndFrame, abs(rawStart - prevEnd) <= 16 {
                offset = prevEnd
            } else {
                offset = rawStart
            }
            let endFrame = max(offset + 1, rawEnd > offset ? rawEnd : offset + max(1, nominalOut))
            let outCount = endFrame - offset
            lastEndFrame = endFrame

            if offset + outCount <= 0 || offset >= totalFrames {
                stats.outside += 1
                continue
            }

            // Look ahead to the next chunk's first sample for smooth boundary interpolation
            // when resampling contiguous audio.
            let nextChunk: AudioChunk? = (idx + 1 < chunks.count) ? chunks[idx + 1] : nil
            let nextIsContiguous: Bool = {
                guard let next = nextChunk, next.frameCount > 0, next.channels == chunk.channels else { return false }
                let nextStart = Int((CMTimeSubtract(next.pts, start).seconds * sampleRate).rounded())
                return abs(nextStart - endFrame) <= 16
            }()

            let sourceChannels = chunk.channels
            let samples = chunk.samples
            if outCount == frameCount {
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
                let ratio = Double(frameCount) / Double(outCount)
                for outFrame in 0..<outCount {
                    let target = offset + outFrame
                    if target < 0 { continue }
                    if target >= totalFrames { break }
                    let srcPos = Double(outFrame) * ratio
                    let i0 = min(Int(srcPos), frameCount - 1)
                    let frac = Float(srcPos - Double(i0))
                    for c in 0..<channels {
                        let sc = min(c, sourceChannels - 1)
                        let s0 = samples[i0 * sourceChannels + sc]
                        let s1: Float
                        if i0 + 1 < frameCount {
                            s1 = samples[(i0 + 1) * sourceChannels + sc]
                        } else if nextIsContiguous, let next = nextChunk {
                            s1 = next.samples[sc]
                        } else {
                            s1 = s0
                        }
                        let v = s0 * (1 - frac) + s1 * frac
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

    /// Single-pole high-pass filter to attenuate low-frequency rumble, desk bumps and air puffs.
    private static func highPassFilter(_ pcm: inout [Float], channels: Int, sampleRate: Double, cutoffHz: Double) {
        let rc = 1.0 / (2.0 * Double.pi * cutoffHz)
        let dt = 1.0 / sampleRate
        let alpha = Float(rc / (rc + dt))
        var prevIn = [Float](repeating: 0, count: channels)
        var prevOut = [Float](repeating: 0, count: channels)
        let frames = pcm.count / channels
        for f in 0..<frames {
            let base = f * channels
            for c in 0..<channels {
                let x = pcm[base + c]
                let y = alpha * (prevOut[c] + x - prevIn[c])
                prevIn[c] = x
                prevOut[c] = y
                pcm[base + c] = y
            }
        }
    }

    /// Estimates a gentle voice gain from 50 ms active-speech RMS windows (90th percentile),
    /// ignoring silence and brief transients like keyboard taps. Capped at +9.5 dB (3x).
    private static func speechGain(for pcm: [Float], channels: Int, sampleRate: Double) -> Float {
        let windowFrames = max(1, Int(sampleRate * 0.05))
        let step = windowFrames * channels
        guard step > 0, pcm.count >= step else { return 1.0 }
        var activeRMS: [Float] = []
        var offset = 0
        while offset + step <= pcm.count {
            var sumSq: Float = 0
            // Measure channel 0 (mono mic is duplicated across channels).
            var i = offset
            let end = offset + step
            while i < end {
                let s = pcm[i]
                sumSq += s * s
                i += channels
            }
            let rms = sqrtf(sumSq / Float(windowFrames))
            if rms > 0.005 { activeRMS.append(rms) }
            offset += step
        }
        guard !activeRMS.isEmpty else { return 1.0 }
        activeRMS.sort()
        let p90 = activeRMS[min(activeRMS.count - 1, Int(Double(activeRMS.count - 1) * 0.9))]
        return min(3.0, max(1.0, 0.08 / p90))
    }

    /// Mixes microphone PCM into the main buffer through a smooth envelope limiter
    /// (1 ms attack, 120 ms release, -3.7 dB ceiling) so loud clicks or bumps are
    /// attenuated smoothly instead of distorting or hurting the ears.
    private static func mixMicrophone(
        _ micPCM: [Float],
        into pcm: inout [Float],
        gain: Float,
        channels: Int,
        sampleRate: Double
    ) {
        let ceiling: Float = 0.65
        let attack = expf(-1.0 / Float(0.001 * sampleRate))
        let release = expf(-1.0 / Float(0.120 * sampleRate))
        var env: Float = 0
        let frames = min(micPCM.count, pcm.count) / channels
        for f in 0..<frames {
            let base = f * channels
            var framePeak: Float = 0
            for c in 0..<channels {
                framePeak = max(framePeak, abs(micPCM[base + c] * gain))
            }
            if framePeak > env {
                env = attack * env + (1 - attack) * framePeak
            } else {
                env = release * env + (1 - release) * framePeak
            }
            let limitGain: Float = env > ceiling ? (ceiling / env) : 1.0
            let totalGain = gain * limitGain
            for c in 0..<channels {
                let micSample = max(-ceiling, min(ceiling, micPCM[base + c] * totalGain))
                pcm[base + c] = max(-1, min(1, pcm[base + c] + micSample))
            }
        }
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
