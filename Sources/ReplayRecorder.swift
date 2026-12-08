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
/// hardware encoder, audio copied into lightweight PCM chunks. Saving a clip writes that buffer
/// to an .mp4 file.
final class ReplayRecorder: NSObject, SCStreamOutput, SCStreamDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    /// Called on the main queue when capture stops by itself (permission revoked,
    /// user clicked "Stop" in the menu bar indicator, display went away, ...).
    var onUnexpectedStop: ((Error) -> Void)?

    // Separate queues keep video encoding, system audio and microphone capture from blocking each other.
    // Lock order if ever nested: videoQueue → audioQueue → micQueue.
    private let videoQueue = DispatchQueue(label: "clipback.video", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "clipback.audio", qos: .userInteractive)
    private let micQueue = DispatchQueue(label: "clipback.mic", qos: .userInteractive)

    // videoQueue state
    private var stream: SCStream?
    private var encoder: VTCompressionSession?
    private var generation = 0
    private var bufferSeconds: Double = 30
    private var captureAudio = true
    private var captureMicrophone = false
    private var videoRing: [CMSampleBuffer] = []

    // audioQueue state
    private weak var activeAudioStream: SCStream?
    private var audioBufferSeconds: Double = 30
    private var audioBuffersSinceStart = 0
    private var audioRing: [AudioChunk] = []

    // micQueue state
    private var micSession: AVCaptureSession?
    private var micClock: CMClock?
    private var micBufferSeconds: Double = 30
    private var micBuffersSinceStart = 0
    private var micRing: [AudioChunk] = []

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
        // Microphone is captured separately via AVCaptureSession so ScreenCaptureKit's
        // buffer pool and video pipeline cannot starve or chop the mic audio.
        config.captureMicrophone = false

        let session = try Self.makeEncoder(
            width: w, height: h, fps: settings.fps,
            codec: settings.codec, bitsPerPixel: settings.bitsPerPixel
        )
        let newStream = SCStream(filter: filter, configuration: config, delegate: self)
        try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)
        if settings.captureAudio {
            try newStream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
        }

        let newMicSession: AVCaptureSession? = settings.captureMicrophone
            ? startMicrophoneSession(deviceID: settings.microphoneID)
            : nil

        videoQueue.sync {
            generation += 1
            encoder = session
            bufferSeconds = settings.bufferSeconds
            captureAudio = settings.captureAudio
            captureMicrophone = newMicSession != nil
            videoRing.removeAll()
            stream = newStream
        }
        audioQueue.sync {
            activeAudioStream = newStream
            audioBufferSeconds = settings.bufferSeconds
            audioBuffersSinceStart = 0
            audioRing.removeAll()
        }
        micQueue.sync {
            micSession = newMicSession
            micClock = newMicSession?.synchronizationClock
            micBufferSeconds = settings.bufferSeconds
            micBuffersSinceStart = 0
            micRing.removeAll()
        }

        Log.write("start capture \(targetDescription), \(w)x\(h) @\(settings.fps) fps, \(settings.codec.rawValue), " +
                  "buffer \(Int(settings.bufferSeconds)) s, sound \(settings.captureAudio ? "on" : "off"), " +
                  "mic \(newMicSession != nil ? "on" : "off")")
        do {
            try await newStream.startCapture()
        } catch {
            await stop()
            throw error
        }
    }

    private func startMicrophoneSession(deviceID: String?) -> AVCaptureSession? {
        let device = deviceID.flatMap { AVCaptureDevice(uniqueID: $0) }
            ?? AVCaptureDevice.default(for: .audio)
        guard let device else {
            Log.write("mic capture skipped: no audio input device found")
            return nil
        }
        let session = AVCaptureSession()
        do {
            let input = try AVCaptureDeviceInput(device: device)
            let output = AVCaptureAudioDataOutput()
            output.setSampleBufferDelegate(self, queue: micQueue)
            guard session.canAddInput(input), session.canAddOutput(output) else {
                Log.write("mic capture skipped: could not configure AVCaptureSession")
                return nil
            }
            session.addInput(input)
            session.addOutput(output)
            session.startRunning()
            return session
        } catch {
            Log.write("mic capture failed to start: \(error.localizedDescription)")
            return nil
        }
    }

    func stop() async {
        let currentStream: SCStream? = videoQueue.sync {
            let s = stream
            stream = nil
            return s
        }
        audioQueue.sync {
            activeAudioStream = nil
        }
        let currentMic: AVCaptureSession? = micQueue.sync {
            let m = micSession
            micSession = nil
            micClock = nil
            return m
        }
        currentMic?.stopRunning()
        if let currentStream {
            try? await currentStream.stopCapture()
        }
        videoQueue.sync {
            generation += 1
            if let encoder {
                VTCompressionSessionInvalidate(encoder)
            }
            encoder = nil
            videoRing.removeAll()
        }
        audioQueue.sync {
            audioRing.removeAll()
        }
        micQueue.sync {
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
        videoQueue.async {
            guard self.stream != nil else {
                completion(.failure(ClipError.notRecording))
                return
            }
            let video = self.videoRing
            let includeAudio = self.captureAudio
            let includeMicrophone = self.captureMicrophone
            let (audio, audioTotal) = self.audioQueue.sync { (self.audioRing, self.audioBuffersSinceStart) }
            let (mic, micTotal) = self.micQueue.sync { (self.micRing, self.micBuffersSinceStart) }
            Log.write("save requested: \(video.count) frames, \(audio.count) audio buffers " +
                      "(\(audioTotal) since start), \(mic.count) mic buffers (\(micTotal) since start)")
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
        guard sampleBuffer.isValid else { return }
        switch type {
        case .screen:
            guard stream === self.stream else { return }
            encode(sampleBuffer)
        case .audio:
            guard stream === self.activeAudioStream else { return }
            guard let chunk = AudioChunk(sampleBuffer: sampleBuffer) else { return }
            audioBuffersSinceStart += 1
            if audioBuffersSinceStart == 1 {
                Log.write("first audio buffer: \(Int(chunk.sampleRate)) Hz, \(chunk.channels) ch, " +
                          "\(chunk.frameCount) frames")
            }
            audioRing.append(chunk)
            let cutoff = CMTimeSubtract(Self.now(), CMTime(seconds: audioBufferSeconds + 4, preferredTimescale: 600))
            Self.pruneChunks(&audioRing, before: cutoff)
        case .microphone:
            break
        @unknown default:
            break
        }
    }

    // MARK: AVCaptureAudioDataOutputSampleBufferDelegate

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard micSession != nil, sampleBuffer.isValid else { return }
        var pts = sampleBuffer.presentationTimeStamp
        if let clock = micClock {
            pts = CMSyncConvertTime(pts, from: clock, to: CMClockGetHostTimeClock())
        }
        guard let chunk = AudioChunk(sampleBuffer: sampleBuffer, pts: pts) else { return }
        micBuffersSinceStart += 1
        if micBuffersSinceStart == 1 {
            let delta = CMTimeSubtract(pts, Self.now()).seconds
            Log.write(String(format: "first mic buffer: %d Hz, %d ch, %d frames (sync offset %+.2f s)",
                             Int(chunk.sampleRate), chunk.channels, chunk.frameCount, delta))
        }
        micRing.append(chunk)
        let cutoff = CMTimeSubtract(Self.now(), CMTime(seconds: micBufferSeconds + 4, preferredTimescale: 600))
        Self.pruneChunks(&micRing, before: cutoff)
    }

    // MARK: SCStreamDelegate

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        Log.write("capture stopped: \(error.localizedDescription) (\((error as NSError).code))")
        videoQueue.async {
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
            self.videoQueue.async {
                guard gen == self.generation else { return }
                self.videoRing.append(encoded)
                self.pruneVideo()
            }
        }
    }

    /// Drops video frames older than the buffer length (plus 4 s margin so a keyframe
    /// always exists at or before `start`), always cutting at a keyframe.
    private func pruneVideo() {
        let cutoff = CMTimeSubtract(Self.now(), CMTime(seconds: bufferSeconds + 4, preferredTimescale: 600))
        var keepFrom = 0
        for (i, sample) in videoRing.enumerated() {
            if sample.presentationTimeStamp > cutoff { break }
            if Self.isKeyframe(sample) { keepFrom = i }
        }
        if keepFrom > 0 { videoRing.removeFirst(keepFrom) }
    }

    private static func pruneChunks(_ ring: inout [AudioChunk], before cutoff: CMTime) {
        guard let first = ring.first, first.endTime < cutoff else { return }
        var drop = 0
        for chunk in ring {
            if chunk.endTime >= cutoff { break }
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
