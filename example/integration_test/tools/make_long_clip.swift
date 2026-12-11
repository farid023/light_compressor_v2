// Generates integration_test/assets/sample_long.mp4: a 60 s, 320x240, 30 fps
// H.264 clip with no audio, small on disk but with many frames. It exists for
// the faststart test: without the option, Android's output must have `moov`
// AFTER `mdat`, so that `faststart: true` really has to move it. With the
// short samples it doesn't: MediaMuxer fits their `moov` into the space it
// reserves after `ftyp` and writes `[ftyp, moov, free, mdat]` itself.
//
// Why 60 s. MediaMuxer's MPEG4Writer (the same in android13-release and main:
// https://android.googlesource.com/platform/frameworks/av/+/refs/heads/main/media/libstagefright/MPEG4Writer.cpp)
// reserves a `free` box of mInMemoryCacheSize bytes after `ftyp`, from
// estimateMoovBoxSize(bitRate). MediaMuxer sets no bit rate, file size limit
// or duration limit (its file meta holds only kKeyRealTimeRecording and
// kKeyRotation), so the estimate is the floor: MIN_MOOV_BOX_SIZE = 3 KiB plus
// mMoovExtraSize, which addDeviceMeta() sets to 66 + sizeof
// "com.android.version" (20) + strlen(ro.build.version.release) + 32, i.e.
// 3072 + 120 = 3192 bytes on Android 13. The finished `moov` goes there only
// while 8 + its size <= that reservation (MPEG4Writer::write), so at most
// 3184 bytes; otherwise it is written after `mdat`.
//
// The output's `moov` grows with its samples: 4 bytes per frame in `stsz`,
// plus 4 per sync frame in `stss` and 4 per chunk in `stco` (the plugin asks
// for a keyframe every second, MPEG4Writer cuts a chunk about every second),
// over roughly 800 bytes of fixed boxes (mvhd, tkhd, mdhd, hdlr, stsd + avcC,
// stts, stsc, the meta key). That is ~128 bytes per second at 30 fps, so a
// clip passes that 3184-byte limit at about 19 s (the 4 s samples stay far
// below it). At 60 s the output has 1800 frames: `stsz` alone is 7220 bytes
// and `moov` about 8.5 KB, ~2.7x the reservation. Even if the encoder dropped
// half the frames, `stsz` alone (3620 bytes) would still not fit.
//
// The picture is drawn here, no source needed: a background whose colour
// drifts slowly, a square sliding across it and a bar that grows every frame.
// Every frame differs a little from the last, so no frame is a pure repeat,
// yet it all predicts well and the file stays small (about 180 KB).
//
// Native AVFoundation only (macOS), no ffmpeg:
//
//   cd example
//   swift integration_test/tools/make_long_clip.swift integration_test/assets/sample_long.mp4

import AVFoundation
import CoreGraphics

let args = CommandLine.arguments
guard args.count == 2 else {
    print("usage: make_long_clip.swift <output.mp4>")
    exit(2)
}
let output = URL(fileURLWithPath: args[1])
try? FileManager.default.removeItem(at: output)

let width = 320
let height = 240
let fps: Int32 = 30
let seconds = 60
let frameCount = Int(fps) * seconds

let writer = try AVAssetWriter(outputURL: output, fileType: .mp4)
let videoIn = AVAssetWriterInput(mediaType: .video, outputSettings: [
    AVVideoCodecKey: AVVideoCodecType.h264,
    AVVideoWidthKey: width,
    AVVideoHeightKey: height,
    AVVideoCompressionPropertiesKey: [
        AVVideoAverageBitRateKey: 150_000,
        AVVideoExpectedSourceFrameRateKey: Int(fps),
        AVVideoMaxKeyFrameIntervalKey: 2 * Int(fps),
        AVVideoAllowFrameReorderingKey: false,
        AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
    ],
    AVVideoColorPropertiesKey: [
        AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
        AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
        AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
    ],
])
videoIn.expectsMediaDataInRealTime = false
let adaptor = AVAssetWriterInputPixelBufferAdaptor(
    assetWriterInput: videoIn,
    sourcePixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferWidthKey as String: width,
        kCVPixelBufferHeightKey as String: height,
    ])
writer.add(videoIn)

/// Draws frame [index] into [buffer].
func draw(_ index: Int, into buffer: CVPixelBuffer) {
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    let context = CGContext(
        data: CVPixelBufferGetBaseAddress(buffer),
        width: width, height: height, bitsPerComponent: 8,
        bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
            | CGBitmapInfo.byteOrder32Little.rawValue)!
    let t = Double(index) / Double(frameCount)

    // Background: a colour that drifts through the whole clip.
    context.setFillColor(red: 0.2 + 0.3 * t, green: 0.35, blue: 0.6 - 0.3 * t, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))

    // A square sliding left to right, 2 px a frame, wrapping around.
    let side = 48
    let x = (index * 2) % (width + side) - side
    let y = 60 + (index / 4) % (height - 120)
    context.setFillColor(red: 0.95, green: 0.85, blue: 0.2, alpha: 1)
    context.fill(CGRect(x: x, y: y, width: side, height: side))

    // A bar along the bottom that grows a pixel every frame.
    context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
    context.fill(CGRect(x: 0, y: 8, width: index % width + 1, height: 6))
}

writer.startWriting()
writer.startSession(atSourceTime: .zero)
let finished = DispatchSemaphore(value: 0)
var next = 0
videoIn.requestMediaDataWhenReady(on: DispatchQueue(label: "video")) {
    while videoIn.isReadyForMoreMediaData {
        guard next < frameCount else {
            videoIn.markAsFinished()
            finished.signal()
            return
        }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer)
        guard let buffer else {
            print("no pixel buffer")
            exit(1)
        }
        draw(next, into: buffer)
        let time = CMTime(value: CMTimeValue(next), timescale: fps)
        guard adaptor.append(buffer, withPresentationTime: time) else {
            print("append failed: \(String(describing: writer.error))")
            exit(1)
        }
        next += 1
    }
}
finished.wait()

let done = DispatchSemaphore(value: 0)
writer.endSession(atSourceTime: CMTime(value: CMTimeValue(frameCount), timescale: fps))
writer.finishWriting { done.signal() }
done.wait()
guard writer.status == .completed else {
    print("write failed: \(String(describing: writer.error))")
    exit(1)
}
let bytes = (try? FileManager.default.attributesOfItem(atPath: output.path)[.size]) ?? 0
print("wrote \(output.path) (\(frameCount) frames, \(seconds) s, \(bytes) bytes)")
