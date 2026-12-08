import AVFoundation
import CoreMedia
import ScreenCaptureKit
import VideoToolbox

enum VideoCodec: String, CaseIterable, Identifiable {
    case h264, hevc

    var id: String { rawValue }

    var label: String {
        switch self {
        case .h264: return "H.264 – plays everywhere"
        case .hevc: return "HEVC – smaller files"
        }
    }

    var codecType: CMVideoCodecType {
        switch self {
        case .h264: return kCMVideoCodecType_H264
        case .hevc: return kCMVideoCodecType_HEVC
        }
    }

    var profile: CFString {
        switch self {
        case .h264: return kVTProfileLevel_H264_High_AutoLevel
        case .hevc: return kVTProfileLevel_HEVC_Main_AutoLevel
        }
    }

    /// HEVC needs roughly a third less data for the same picture.
    var bitrateFactor: Double {
        switch self {
        case .h264: return 1.0
        case .hevc: return 0.65
        }
    }
}

/// What part of the screen the recorder captures.
enum CaptureTarget: Equatable {
    /// Whole display (nil = whichever display has the menu bar).
    case display(UInt32?)
    /// Only windows belonging to this application (excludes notifications and other apps).
    case application(bundleID: String)
}

/// What the recorder should capture.
struct CaptureSettings: Equatable {
    var bufferSeconds: Double
    var maxHeight: Int      // 0 = native resolution
    var fps: Int
    var captureAudio: Bool
    var captureMicrophone: Bool = false
    var microphoneID: String? = nil  // nil = system default microphone
    var target: CaptureTarget = .display(nil)
    var codec: VideoCodec = .h264
    var bitsPerPixel: Double = 0.1
}

enum ClipError: LocalizedError {
    case noDisplay
    case appNotRunning
    case encoder(OSStatus)
    case notRecording
    case nothingToSave
    case writer(String)

    var errorDescription: String? {
        switch self {
        case .noDisplay: return "No display found to record."
        case .appNotRunning: return "The selected application is not running."
        case .encoder(let status): return "Could not start the video encoder (\(status))."
        case .notRecording: return "Recording is not running."
        case .nothingToSave: return "Nothing recorded yet."
        case .writer(let message): return "Could not write the clip: \(message)"
        }
    }
}

/// Captures a display or a single application (plus system sound and optionally the microphone)
/// all the time and keeps only the last few seconds in memory: video already encoded by the
/// hardware encoder, audio as raw PCM. Saving a clip writes that buffer to an .mp4 file.
final class ReplayRecorder: NSObject, SCStreamOutput, SCStreamDelegate {
    /// Called on the main queue when capture stops by itself (permission revoked,
    /// user clicked "Stop" in the menu bar indicator, display went away, ...).
    var onUnexpectedStop: ((Error) -> Void)?

    // Everything below is only touched on `queue`.
    private let queue = DispatchQueue(label: "clipback.capture", qos: .userInteractive)
    private var stream: SCStream?
    private var encoder: VTCompressionSession?
    private var generation = 0
    private var bufferSeconds: Double = 30
    private var captureAudio = true
    private var captureMicrophone = false
    private var audioBuffersSinceStart = 0
    private var micBuffersSinceStart = 0
    private var videoRing: [CMSampleBuffer] = []
    private var audioRing: [CMSampleBuffer] = []
    private var micRing: [CMSampleBuffer] = []

    // MARK: Start / stop

    func start(_ settings: CaptureSettings) async throws {
        await stop()

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        let filter: SCContentFilter
        let targetDescription: String
        switch settings.target {
        case .display(let displayID):
            let wantedID = displayID ?? CGMainDisplayID()
            guard let display = content.displays.first(where: { $0.displayID == wantedID })
                    ?? content.displays.first(where: { $0.displayID == CGMainDisplayID() })
                    ?? content.displays.first else {
                throw ClipError.noDisplay
            }
            filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
            targetDescription = "display \(display.displayID)"
        case .application(let bundleID):
            let matchingApps = content.applications.filter { $0.bundleIdentifier == bundleID }
            guard !matchingApps.isEmpty else {
                throw ClipError.appNotRunning
            }
            guard let display = Self.display(for: bundleID, in: content)
                    ?? content.displays.first(where: { $0.displayID == CGMainDisplayID() })
                    ?? content.displays.first else {
                throw ClipError.noDisplay
            }
            filter = SCContentFilter(display: display, including: matchingApps, exceptingWindows: [])
            targetDescription = "app \(bundleID) on display \(display.displayID)"
        }

        // Output size: the filter's pixel size, scaled down to the chosen height.
        let scale = CGFloat(filter.pointPixelScale)
        var width = filter.contentRect.width * scale
        var height = filter.contentRect.height * scale
        if settings.maxHeight > 0 && height > CGFloat(settings.maxHeight) {
            width = width * CGFloat(settings.maxHeight) / height
            height = CGFloat(settings.maxHeight)
        }
        let w = max(2, Int(width / 2) * 2)
        let h = max(2, Int(height / 2) * 2)

        let config = SCStreamConfiguration()
        config.width = w
        config.height = h
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(settings.fps))
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.queueDepth = 6
        config.showsCursor = true
        config.capturesAudio = settings.captureAudio
        config.sampleRate = 48_000
        config.channelCount = 2
        config.excludesCurrentProcessAudio = true
        config.captureMicrophone = settings.captureMicrophone
        if settings.captureMicrophone {
            config.microphoneCaptureDeviceID = settings.microphoneID
        }

        let session = try Self.makeEncoder(
            width: w, height: h, fps: settings.fps,
            codec: settings.codec, bitsPerPixel: settings.bitsPerPixel
        )
        let newStream = SCStream(filter: filter, configuration: config, delegate: self)
        try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        if settings.captureAudio {
            try newStream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
        }
        if settings.captureMicrophone {
            try newStream.addStreamOutput(self, type: .microphone, sampleHandlerQueue: queue)
        }

        queue.sync {
            generation += 1
            encoder = session
            bufferSeconds = settings.bufferSeconds
            captureAudio = settings.captureAudio
            captureMicrophone = settings.captureMicrophone
            audioBuffersSinceStart = 0
            micBuffersSinceStart = 0
            videoRing.removeAll()
            audioRing.removeAll()
            micRing.removeAll()
            stream = newStream
        }

        Log.write("start capture \(targetDescription), \(w)x\(h) @\(settings.fps) fps, \(settings.codec.rawValue), " +
                  "buffer \(Int(settings.bufferSeconds)) s, sound \(settings.captureAudio ? "on" : "off"), " +
                  "mic \(settings.captureMicrophone ? "on" : "off")")
        do {
            try await newStream.startCapture()
        } catch {
            await stop()
            throw error
        }
    }

    func stop() async {
        let current: SCStream? = queue.sync {
            let s = stream
            stream = nil
            return s
        }
        if let current {
            try? await current.stopCapture()
        }
        queue.sync {
            generation += 1
            if let encoder {
                VTCompressionSessionInvalidate(encoder)
            }
            encoder = nil
            videoRing.removeAll()
            audioRing.removeAll()
            micRing.removeAll()
        }
    }

    /// Picks the display that holds the largest visible window of `bundleID`.
    private static func display(for bundleID: String, in content: SCShareableContent) -> SCDisplay? {
        let appWindows = content.windows.filter {
            $0.owningApplication?.bundleIdentifier == bundleID && $0.windowLayer == 0
        }
        let visible = appWindows.filter(\.isOnScreen)
        let candidates = visible.isEmpty ? appWindows : visible
        guard let mainWindow = candidates.max(by: {
            $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height
        }) else {
            return nil
        }
        let best = content.displays
            .map { display -> (SCDisplay, CGFloat) in
                let overlap = display.frame.intersection(mainWindow.frame)
                return (display, overlap.isNull ? 0 : overlap.width * overlap.height)
            }
            .max { $0.1 < $1.1 }
        return (best?.1 ?? 0) > 0 ? best?.0 : nil
    }

    // MARK: Saving

    /// Writes the last `seconds` of the buffer to `url`. Completion runs on a background queue.
    func saveClip(seconds: Double, to url: URL, completion: @escaping (Result<URL, Error>) -> Void) {
        queue.async {
            guard self.stream != nil else {
                completion(.failure(ClipError.notRecording))
                return
            }
            let video = self.videoRing
            let audio = self.audioRing
            let mic = self.micRing
            let includeAudio = self.captureAudio
            let includeMicrophone = self.captureMicrophone
            Log.write("save requested: \(video.count) frames, \(audio.count) audio buffers " +
                      "(\(self.audioBuffersSinceStart) since start), \(mic.count) mic buffers " +
                      "(\(self.micBuffersSinceStart) since start)")
            var end = Self.now()
            if let last = video.last?.presentationTimeStamp,
               last > end || abs(CMTimeSubtract(end, last).seconds) > 3600 {
                end = last  // clock sanity fallback
            }
            let start = CMTimeSubtract(end, CMTime(seconds: seconds, preferredTimescale: 600))

            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try ClipWriter.write(
                        video: video,
                        audio: audio,
                        microphone: mic,
                        includeAudio: includeAudio,
                        includeMicrophone: includeMicrophone,
                        start: start,
                        end: end,
                        to: url
                    )
                    completion(.success(url))
                } catch {
                    try? FileManager.default.removeItem(at: url)
                    completion(.failure(error))
                }
            }
        }
    }

    // MARK: SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard stream === self.stream, sampleBuffer.isValid else { return }
        switch type {
        case .screen:
            encode(sampleBuffer)
        case .audio:
            audioBuffersSinceStart += 1
            if audioBuffersSinceStart == 1, let format = sampleBuffer.formatDescription,
               let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee {
                Log.write("first audio buffer: \(Int(asbd.mSampleRate)) Hz, \(asbd.mChannelsPerFrame) ch, " +
                          "\(asbd.mBitsPerChannel) bit, flags \(asbd.mFormatFlags), " +
                          "\(CMSampleBufferGetNumSamples(sampleBuffer)) frames")
            }
            audioRing.append(sampleBuffer)
            prune()
        case .microphone:
            micBuffersSinceStart += 1
            if micBuffersSinceStart == 1, let format = sampleBuffer.formatDescription,
               let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee {
                Log.write("first mic buffer: \(Int(asbd.mSampleRate)) Hz, \(asbd.mChannelsPerFrame) ch, " +
                          "\(asbd.mBitsPerChannel) bit, flags \(asbd.mFormatFlags), " +
                          "\(CMSampleBufferGetNumSamples(sampleBuffer)) frames")
            }
            micRing.append(sampleBuffer)
            prune()
        @unknown default:
            break
        }
    }

    // MARK: SCStreamDelegate

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        Log.write("capture stopped: \(error.localizedDescription) (\((error as NSError).code))")
        queue.async {
            guard stream === self.stream else { return }
            self.stream = nil
            DispatchQueue.main.async { self.onUnexpectedStop?(error) }
        }
    }

    // MARK: Internals

    private func encode(_ sampleBuffer: CMSampleBuffer) {
        // ScreenCaptureKit also sends "idle" buffers without a new frame; skip those.
        guard let encoder,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let rawStatus = attachments.first?[.status] as? Int,
              SCFrameStatus(rawValue: rawStatus) == .complete,
              let pixelBuffer = sampleBuffer.imageBuffer
        else { return }

        let gen = generation
        VTCompressionSessionEncodeFrame(
            encoder,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: sampleBuffer.presentationTimeStamp,
            duration: .invalid,
            frameProperties: nil,
            infoFlagsOut: nil
        ) { [weak self] status, _, encoded in
            guard status == noErr, let encoded, let self else { return }
            self.queue.async {
                guard gen == self.generation else { return }
                self.videoRing.append(encoded)
                self.prune()
            }
        }
    }

    /// Drops everything older than the buffer length, but always keeps the video
    /// starting at a keyframe so the oldest part can still be decoded.
    private func prune() {
        let cutoff = CMTimeSubtract(Self.now(), CMTime(seconds: bufferSeconds + 2, preferredTimescale: 600))

        var keepFrom = 0
        for (i, sample) in videoRing.enumerated() {
            if sample.presentationTimeStamp > cutoff { break }
            if Self.isKeyframe(sample) { keepFrom = i }
        }
        if keepFrom > 0 { videoRing.removeFirst(keepFrom) }

        var audioCutoff = cutoff
        if let firstVideo = videoRing.first?.presentationTimeStamp, firstVideo < audioCutoff {
            audioCutoff = firstVideo
        }
        Self.pruneAudio(&audioRing, before: audioCutoff)
        Self.pruneAudio(&micRing, before: audioCutoff)
    }

    private static func pruneAudio(_ ring: inout [CMSampleBuffer], before cutoff: CMTime) {
        var drop = 0
        for sample in ring {
            if CMTimeAdd(sample.presentationTimeStamp, sample.duration) >= cutoff { break }
            drop += 1
        }
        if drop > 0 { ring.removeFirst(drop) }
    }

    /// Target bitrate in bits per second, clamped to a sane range.
    static func bitrate(width: Int, height: Int, fps: Int, codec: VideoCodec, bitsPerPixel: Double) -> Double {
        let raw = Double(width * height * fps) * bitsPerPixel * codec.bitrateFactor
        return min(max(raw, 3_000_000), 60_000_000)
    }

    static func makeEncoder(
        width: Int, height: Int, fps: Int,
        codec: VideoCodec = .h264, bitsPerPixel: Double = 0.1
    ) throws -> VTCompressionSession {
        var session: VTCompressionSession?
        let spec = [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String: true] as CFDictionary
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width),
            height: Int32(height),
            codecType: codec.codecType,
            encoderSpecification: spec,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &session
        )
        guard status == noErr, let session else { throw ClipError.encoder(status) }

        let bitrate = Self.bitrate(width: width, height: height, fps: fps, codec: codec, bitsPerPixel: bitsPerPixel)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: codec.profile)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: bitrate as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: fps as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: (fps * 2) as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: 2 as CFNumber)
        VTCompressionSessionPrepareToEncodeFrames(session)
        return session
    }

    static func now() -> CMTime {
        CMClockGetTime(CMClockGetHostTimeClock())
    }

    static func isKeyframe(_ sample: CMSampleBuffer) -> Bool {
        guard let list = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[String: Any]],
              let first = list.first
        else { return true }
        return !((first[kCMSampleAttachmentKey_NotSync as String] as? Bool) ?? false)
    }
}
