// Generates integration_test/assets/sample_audio_only.mp4: an .mp4 with an AAC
// audio track and no video track at all, which every entry point must report
// as an unsupported video. The first second of sample_audio.mp4's AAC track is
// copied through without re-encoding; its video track is left out.
//
// Native AVFoundation only (macOS):
//
//   cd example
//   swift integration_test/tools/make_audio_only.swift \
//     integration_test/assets/sample_audio.mp4 integration_test/assets/sample_audio_only.mp4

import AVFoundation

let args = CommandLine.arguments
guard args.count == 3 else {
    print("usage: make_audio_only.swift <source-with-aac> <output.mp4>")
    exit(2)
}
let source = AVURLAsset(url: URL(fileURLWithPath: args[1]))
let output = URL(fileURLWithPath: args[2])
try? FileManager.default.removeItem(at: output)

guard let audioTrack = source.tracks(withMediaType: .audio).first,
      let format = audioTrack.formatDescriptions.first.map({ $0 as! CMFormatDescription }),
      CMFormatDescriptionGetMediaSubType(format) == kAudioFormatMPEG4AAC else {
    print("source needs an AAC audio track")
    exit(1)
}

let reader = try AVAssetReader(asset: source)
reader.timeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: 1, preferredTimescale: 600))
let audioOut = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: nil)
reader.add(audioOut)

let writer = try AVAssetWriter(outputURL: output, fileType: .mp4)
let audioIn = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: format)
audioIn.expectsMediaDataInRealTime = false
writer.add(audioIn)

reader.startReading()
writer.startWriting()
writer.startSession(atSourceTime: .zero)
let finished = DispatchSemaphore(value: 0)
audioIn.requestMediaDataWhenReady(on: DispatchQueue(label: "audio")) {
    while audioIn.isReadyForMoreMediaData {
        guard let buffer = audioOut.copyNextSampleBuffer() else {
            audioIn.markAsFinished()
            finished.signal()
            return
        }
        guard audioIn.append(buffer) else {
            print("append failed: \(String(describing: writer.error))")
            exit(1)
        }
    }
}
finished.wait()

let done = DispatchSemaphore(value: 0)
writer.finishWriting { done.signal() }
done.wait()
guard writer.status == .completed else {
    print("write failed: \(String(describing: writer.error))")
    exit(1)
}
let bytes = (try? FileManager.default.attributesOfItem(atPath: output.path)[.size]) ?? 0
print("wrote \(output.path) (\(bytes) bytes)")
