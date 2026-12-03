// Generates integration_test/assets/sample_surround.mp4: the 5.1 fixture with
// its audio as six-channel AAC instead of PCM, the way 5.1 usually arrives in
// an .mp4. The video is copied through; the audio is encoded with the AAC
// channel order (MPEG 5.1 D), the one layout Apple's AAC encoder accepts for
// six channels.
//
// Native AVFoundation only (macOS), no ffmpeg:
//
//   cd example
//   swift integration_test/tools/make_surround_aac.swift \
//     integration_test/assets/sample_surround.mov integration_test/assets/sample_surround.mp4

import AVFoundation

let args = CommandLine.arguments
guard args.count == 3 else {
    print("usage: make_surround_aac.swift <5.1-pcm-source> <output.mp4>")
    exit(2)
}
let source = AVURLAsset(url: URL(fileURLWithPath: args[1]))
let output = URL(fileURLWithPath: args[2])
try? FileManager.default.removeItem(at: output)

guard let videoTrack = source.tracks(withMediaType: .video).first,
      let audioTrack = source.tracks(withMediaType: .audio).first else {
    print("source needs a video and an audio track")
    exit(1)
}

let reader = try AVAssetReader(asset: source)
let videoOut = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: nil)
let audioOut = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: [
    AVFormatIDKey: Int(kAudioFormatLinearPCM),
])
reader.add(videoOut)
reader.add(audioOut)

var layout = AudioChannelLayout()
layout.mChannelLayoutTag = kAudioChannelLayoutTag_MPEG_5_1_D
let writer = try AVAssetWriter(outputURL: output, fileType: .mp4)
let videoIn = AVAssetWriterInput(
    mediaType: .video, outputSettings: nil,
    sourceFormatHint: videoTrack.formatDescriptions.first.map { $0 as! CMFormatDescription })
videoIn.transform = videoTrack.preferredTransform
let audioIn = AVAssetWriterInput(mediaType: .audio, outputSettings: [
    AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
    AVNumberOfChannelsKey: 6,
    AVSampleRateKey: 48_000,
    AVChannelLayoutKey: Data(bytes: &layout, count: MemoryLayout<AudioChannelLayout>.size),
])
for input in [videoIn, audioIn] {
    input.expectsMediaDataInRealTime = false
    writer.add(input)
}

reader.startReading()
writer.startWriting()
writer.startSession(atSourceTime: .zero)
// Both tracks are fed at once: the writer interleaves them and stops taking one
// track while it waits for the other.
let tracks = DispatchGroup()
for (index, (output, input)) in [(videoOut, videoIn), (audioOut, audioIn)].enumerated() {
    tracks.enter()
    input.requestMediaDataWhenReady(on: DispatchQueue(label: "track\(index)")) {
        while input.isReadyForMoreMediaData {
            guard let buffer = output.copyNextSampleBuffer() else {
                input.markAsFinished()
                tracks.leave()
                return
            }
            guard input.append(buffer) else {
                print("append failed: \(String(describing: writer.error))")
                exit(1)
            }
        }
    }
}
tracks.wait()

let done = DispatchSemaphore(value: 0)
writer.finishWriting { done.signal() }
done.wait()
guard writer.status == .completed else {
    print("write failed: \(String(describing: writer.error))")
    exit(1)
}
let bytes = (try? FileManager.default.attributesOfItem(atPath: output.path)[.size]) ?? 0
print("wrote \(output.path) (\(bytes) bytes)")
