import AVFoundation
import CoreMedia
import VideoToolbox

/// Offline test for ClipWriter: no screen capture (and no permission) needed.
/// Encodes 4 s of synthetic video and feeds audio the way ScreenCaptureKit does
/// (non-interleaved float stereo), but only between 1 s and 2 s, so the writer
/// has to fill the gaps with silence.
///
/// Usage: WriterTest <output folder>
@main
struct WriterTest {
    static let fps = 30
    static let seconds = 4

    static func main() throws {
        let folder = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let t0 = CMTimeSubtract(ReplayRecorder.now(), CMTime(seconds: 10, preferredTimescale: 600))
        let end = CMTimeAdd(t0, CMTime(value: CMTimeValue(seconds), timescale: 1))
        let video = try makeVideo(start: t0)

        var audio: [CMSampleBuffer] = []
        var frame = 48_000
        while frame < 96_000 {
            audio.append(makeTone(start: t0, firstFrame: frame, frames: 1024))
            frame += 1024
        }

        try ClipWriter.write(video: video, audio: audio, includeAudio: true, start: t0, end: end,
                             to: folder.appendingPathComponent("gap.mp4"))
        try ClipWriter.write(video: video, audio: [], includeAudio: true, start: t0, end: end,
                             to: folder.appendingPathComponent("silent.mp4"))
        try ClipWriter.write(video: video, audio: audio, includeAudio: false, start: t0, end: end,
                             to: folder.appendingPathComponent("noaudio.mp4"))
        let hevc = try makeVideo(start: t0, codec: .hevc)
        try ClipWriter.write(video: hevc, audio: audio, includeAudio: true, start: t0, end: end,
                             to: folder.appendingPathComponent("hevc.mp4"))
        print("wrote 4 clips to \(folder.path)")
    }

    static func makeVideo(start: CMTime, codec: VideoCodec = .h264) throws -> [CMSampleBuffer] {
        let width = 640, height = 360
        let encoder = try ReplayRecorder.makeEncoder(width: width, height: height, fps: fps, codec: codec)
        var encoded: [CMSampleBuffer] = []
        let lock = NSLock()
        for i in 0..<(seconds * fps) {
            var pixelBuffer: CVPixelBuffer?
            let attributes = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()] as CFDictionary
            CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attributes, &pixelBuffer)
            guard let pixelBuffer else { throw ClipError.nothingToSave }
            CVPixelBufferLockBaseAddress(pixelBuffer, [])
            memset(CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0), Int32(16 + (i * 3) % 200),
                   CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0) * height)
            memset(CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1), 128,
                   CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1) * height / 2)
            CVPixelBufferUnlockBaseAddress(pixelBuffer, [])

            let pts = CMTimeAdd(start, CMTime(value: CMTimeValue(i), timescale: CMTimeScale(fps)))
            VTCompressionSessionEncodeFrame(encoder, imageBuffer: pixelBuffer, presentationTimeStamp: pts,
                                            duration: .invalid, frameProperties: nil, infoFlagsOut: nil) { _, _, sample in
                if let sample {
                    lock.lock(); encoded.append(sample); lock.unlock()
                }
            }
        }
        VTCompressionSessionCompleteFrames(encoder, untilPresentationTimeStamp: .invalid)
        VTCompressionSessionInvalidate(encoder)
        return encoded.sorted { $0.presentationTimeStamp < $1.presentationTimeStamp }
    }

    /// A 440 Hz tone in ScreenCaptureKit's format: 48 kHz, float32, non-interleaved stereo.
    static func makeTone(start: CMTime, firstFrame: Int, frames: Int) -> CMSampleBuffer {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 2,
            mBitsPerChannel: 32, mReserved: 0
        )
        var format: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0,
                                       magicCookie: nil, extensions: nil, formatDescriptionOut: &format)
        let pts = CMTimeAdd(start, CMTime(value: CMTimeValue(firstFrame), timescale: 48_000))
        var sample: CMSampleBuffer?
        CMAudioSampleBufferCreateWithPacketDescriptions(
            allocator: nil, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil, refcon: nil,
            formatDescription: format!, sampleCount: frames, presentationTimeStamp: pts,
            packetDescriptions: nil, sampleBufferOut: &sample
        )

        let left = UnsafeMutablePointer<Float>.allocate(capacity: frames)
        let right = UnsafeMutablePointer<Float>.allocate(capacity: frames)
        defer { left.deallocate(); right.deallocate() }
        for i in 0..<frames {
            let value = Float(0.5 * sin(2 * Double.pi * 440 * Double(firstFrame + i) / 48_000))
            left[i] = value
            right[i] = value
        }
        let list = AudioBufferList.allocate(maximumBuffers: 2)
        defer { free(list.unsafeMutablePointer) }
        list[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4), mData: left)
        list[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4), mData: right)
        CMSampleBufferSetDataBufferFromAudioBufferList(sample!, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
                                                       flags: 0, bufferList: list.unsafePointer)
        return sample!
    }
}
