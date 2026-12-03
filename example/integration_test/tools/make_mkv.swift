// Generates the Matroska fixtures (integration_test/assets/sample_*.mkv) from
// the bundled MP4 clips: the H.264/HEVC and AAC samples are copied into an
// .mkv without re-encoding. Native AVFoundation only (macOS), no ffmpeg or
// mkvmerge.
//
//   cd example
//   swift integration_test/tools/make_mkv.swift <video.mp4> <audio.mp4|-> <out.mkv> [options]
//
// Options (each one exercises a different part of a Matroska reader):
//   --seconds N         keep about N seconds (ends at the first keyframe past N)
//   --frames N          keep only the first N video frames (not decodable on
//                       their own; for the unsupported-codec fixture)
//   --codec-id ID       write this CodecID for the video track; an unsupported
//                       one makes the "unsupported codec" fixture
//   --block-groups      write BlockGroup/Block instead of SimpleBlock
//   --unknown-sizes     write the Segment and Clusters with an unknown size, as a
//                       live recording does
//   --lacing xiph|ebml  pack four AAC frames per block with that lacing
//   --colour            copy the video's colour tags, and HDR10 metadata if
//                       any, into a Colour element
//
// The fixtures are made with:
//
//   swift integration_test/tools/make_mkv.swift integration_test/assets/sample_audio.mp4 \
//     integration_test/assets/sample_audio.mp4 integration_test/assets/sample_h264.mkv \
//     --seconds 2 --lacing xiph
//   swift integration_test/tools/make_mkv.swift integration_test/assets/sample_hdr.mp4 \
//     integration_test/assets/sample_audio.mp4 integration_test/assets/sample_hevc_hdr.mkv \
//     --block-groups --unknown-sizes --lacing ebml --colour
//   swift integration_test/tools/make_mkv.swift integration_test/assets/sample_hdr_pq.mp4 - \
//     integration_test/assets/sample_hevc_pq.mkv --colour
//   swift integration_test/tools/make_mkv.swift integration_test/assets/sample_audio.mp4 - \
//     integration_test/assets/sample_unsupported.mkv --frames 3 --codec-id V_REAL/RV40

import AVFoundation

// MARK: - Arguments

var positional: [String] = []
var seconds: Double?
var frameLimit: Int?
var codecIDOverride: String?
var blockGroups = false
var unknownSizes = false
var lacing: String?
var copyColour = false
var argIndex = 1
let argv = CommandLine.arguments
while argIndex < argv.count {
    let arg = argv[argIndex]
    switch arg {
    case "--seconds": argIndex += 1; seconds = Double(argv[argIndex])
    case "--frames": argIndex += 1; frameLimit = Int(argv[argIndex])
    case "--codec-id": argIndex += 1; codecIDOverride = argv[argIndex]
    case "--block-groups": blockGroups = true
    case "--unknown-sizes": unknownSizes = true
    case "--lacing": argIndex += 1; lacing = argv[argIndex]
    case "--colour": copyColour = true
    default: positional.append(arg)
    }
    argIndex += 1
}
guard positional.count == 3 else {
    print("usage: make_mkv.swift <video.mp4> <audio.mp4|-> <out.mkv> [options]")
    exit(2)
}

// MARK: - Reading the MP4 samples

struct Packet {
    var data: Data
    var pts: Double  // seconds
    var dts: Double  // seconds; decode order for video
    var key: Bool
}

func bytes(of sampleBuffer: CMSampleBuffer) -> Data? {
    guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { return nil }
    let length = CMBlockBufferGetDataLength(block)
    var data = Data(count: length)
    data.withUnsafeMutableBytes { raw in
        _ = CMBlockBufferCopyDataBytes(
            block, atOffset: 0, dataLength: length, destination: raw.baseAddress!)
    }
    return data
}

func readVideo(_ url: URL) -> (CMVideoFormatDescription, [Packet]) {
    let asset = AVURLAsset(url: url)
    let track = asset.tracks(withMediaType: .video).first!
    let reader = try! AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
    reader.add(output)
    reader.startReading()
    var packets: [Packet] = []
    while let buffer = output.copyNextSampleBuffer() {
        guard CMSampleBufferGetNumSamples(buffer) > 0, let data = bytes(of: buffer) else { continue }
        let pts = CMSampleBufferGetPresentationTimeStamp(buffer).seconds
        let decode = CMSampleBufferGetDecodeTimeStamp(buffer)
        var key = true
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false)
            as? [[CFString: Any]], let first = attachments.first,
           let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool {
            key = !notSync
        }
        packets.append(Packet(
            data: data, pts: pts,
            dts: decode.isValid ? decode.seconds : pts, key: key))
    }
    return (track.formatDescriptions.first as! CMVideoFormatDescription, packets)
}

func readAudio(_ url: URL) -> (CMAudioFormatDescription, [Packet]) {
    let asset = AVURLAsset(url: url)
    let track = asset.tracks(withMediaType: .audio).first!
    let format = track.formatDescriptions.first as! CMAudioFormatDescription
    let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)!.pointee
    let frameSeconds = Double(asbd.mFramesPerPacket) / asbd.mSampleRate
    let reader = try! AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
    reader.add(output)
    reader.startReading()
    var packets: [Packet] = []
    while let buffer = output.copyNextSampleBuffer() {
        guard let data = bytes(of: buffer) else { continue }
        let start = CMSampleBufferGetPresentationTimeStamp(buffer).seconds
        var descriptions: UnsafePointer<AudioStreamPacketDescription>?
        var size = 0
        CMSampleBufferGetAudioStreamPacketDescriptionsPtr(
            buffer, packetDescriptionsPointerOut: &descriptions, sizeOut: &size)
        let count = size / MemoryLayout<AudioStreamPacketDescription>.stride
        for i in 0..<count {
            let d = descriptions![i]
            let from = Int(d.mStartOffset)
            let slice = data.subdata(in: from..<(from + Int(d.mDataByteSize)))
            let pts = start + Double(i) * frameSeconds
            packets.append(Packet(data: slice, pts: pts, dts: pts, key: true))
        }
    }
    return (format, packets)
}

/// The AudioSpecificConfig inside an MP4 AAC magic cookie (an ES_Descriptor).
func audioSpecificConfig(_ format: CMAudioFormatDescription) -> Data {
    var size = 0
    let cookie = CMAudioFormatDescriptionGetMagicCookie(format, sizeOut: &size)!
    let b = [UInt8](UnsafeBufferPointer(start: cookie.assumingMemoryBound(to: UInt8.self), count: size))
    var i = 0
    func length() -> Int {
        var n = 0
        while true {
            let byte = b[i]; i += 1
            n = (n << 7) | Int(byte & 0x7f)
            if byte & 0x80 == 0 { return n }
        }
    }
    while i < b.count {
        let tag = b[i]; i += 1
        let n = length()
        switch tag {
        case 0x03: i += 3  // ES_ID + flags; its children follow
        case 0x04: i += 13  // DecoderConfigDescriptor fields; DSI follows
        case 0x05: return Data(b[i..<(i + n)])
        default: i += n
        }
    }
    fatalError("no AudioSpecificConfig in the cookie")
}

// MARK: - EBML writing

func idBytes(_ id: UInt32) -> [UInt8] {
    let count = id > 0xFF_FFFF ? 4 : id > 0xFFFF ? 3 : id > 0xFF ? 2 : 1
    return (0..<count).reversed().map { UInt8((id >> (8 * UInt32($0))) & 0xFF) }
}

func vint(_ value: UInt64, length fixed: Int? = nil) -> [UInt8] {
    var length = fixed ?? 1
    if fixed == nil {
        while value >= (UInt64(1) << (7 * UInt64(length))) - 1 { length += 1 }
    }
    let marked = value | (UInt64(1) << (7 * UInt64(length)))
    return (0..<length).reversed().map { UInt8((marked >> (8 * UInt64($0))) & 0xFF) }
}

let unknownSize: [UInt8] = [0x01, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]

func element(_ id: UInt32, _ payload: [UInt8]) -> [UInt8] {
    idBytes(id) + vint(UInt64(payload.count)) + payload
}

func uintElement(_ id: UInt32, _ value: UInt64) -> [UInt8] {
    var bytes: [UInt8] = []
    var v = value
    repeat { bytes.insert(UInt8(v & 0xFF), at: 0); v >>= 8 } while v > 0
    return element(id, bytes)
}

func floatElement(_ id: UInt32, _ value: Double) -> [UInt8] {
    let bits = value.bitPattern
    return element(id, (0..<8).reversed().map { UInt8((bits >> (8 * UInt64($0))) & 0xFF) })
}

func stringElement(_ id: UInt32, _ value: String) -> [UInt8] {
    element(id, Array(value.utf8))
}

// MARK: - Building the file

let videoURL = URL(fileURLWithPath: positional[0])
let audioURL = positional[1] == "-" ? nil : URL(fileURLWithPath: positional[1])
let outURL = URL(fileURLWithPath: positional[2])

var (videoFormat, videoPackets) = readVideo(videoURL)
var audio: (CMAudioFormatDescription, [Packet])? = audioURL.map(readAudio)

if let seconds {
    // Cut in decode order at the first keyframe past `seconds`, so every kept
    // frame's references are kept too.
    if let cut = videoPackets.indices.first(where: { $0 > 0 && videoPackets[$0].key && videoPackets[$0].pts >= seconds }) {
        videoPackets = Array(videoPackets[..<cut])
    }
}
if let frameLimit { videoPackets = Array(videoPackets.prefix(frameLimit)) }
let videoEnd = videoPackets.map(\.pts).max()! + 1.0 / 30
if var a = audio {
    a.1 = a.1.filter { $0.pts < videoEnd }
    audio = a
}

let subtype = CMFormatDescriptionGetMediaSubType(videoFormat)
let atoms = CMFormatDescriptionGetExtension(
    videoFormat, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms)
    as! [String: Any]
let (codecID, codecPrivate): (String, Data) = subtype == kCMVideoCodecType_HEVC
    ? ("V_MPEGH/ISO/HEVC", atoms["hvcC"] as! Data)
    : ("V_MPEG4/ISO/AVC", atoms["avcC"] as! Data)
let dimensions = CMVideoFormatDescriptionGetDimensions(videoFormat)
let sortedPts = videoPackets.map(\.pts).sorted()
let frameSeconds = (sortedPts.last! - sortedPts.first!) / Double(max(sortedPts.count - 1, 1))

var videoSettings = uintElement(0xB0, UInt64(dimensions.width))
    + uintElement(0xBA, UInt64(dimensions.height))
if copyColour {
    func code(_ key: CFString, _ table: [CFString: UInt64]) -> UInt64? {
        guard let value = CMFormatDescriptionGetExtension(videoFormat, extensionKey: key) as? String
        else { return nil }
        return table.first { ($0.key as String) == value }?.value
    }
    var colour: [UInt8] = []
    if let m = code(kCMFormatDescriptionExtension_YCbCrMatrix, [
        kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2: 1, kCMFormatDescriptionYCbCrMatrix_ITU_R_2020: 9,
    ]) { colour += uintElement(0x55B1, m) }
    colour += uintElement(0x55B9, 1)  // broadcast range
    if let t = code(kCMFormatDescriptionExtension_TransferFunction, [
        kCMFormatDescriptionTransferFunction_ITU_R_709_2: 1,
        kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ: 16,
        kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG: 18,
    ]) { colour += uintElement(0x55BA, t) }
    if let p = code(kCMFormatDescriptionExtension_ColorPrimaries, [
        kCMFormatDescriptionColorPrimaries_ITU_R_709_2: 1, kCMFormatDescriptionColorPrimaries_ITU_R_2020: 9,
    ]) { colour += uintElement(0x55BB, p) }
    // HDR10 static metadata. In the format description it is SMPTE ST 2086 /
    // CTA-861.3 bytes; Matroska keeps the same values as numbers.
    if let mdcv = CMFormatDescriptionGetExtension(
        videoFormat, extensionKey: kCMFormatDescriptionExtension_MasteringDisplayColorVolume) as? Data,
       mdcv.count == 24 {
        let b = [UInt8](mdcv)
        func u16(_ i: Int) -> Double { Double(UInt16(b[i]) << 8 | UInt16(b[i + 1])) }
        func u32(_ i: Int) -> Double { u16(i) * 65536 + u16(i + 2) }
        // G, B, R and the white point (x, y in 0.00002 units), then max and
        // min luminance (0.0001 cd/m²).
        let ids: [UInt32] = [0x55D3, 0x55D4, 0x55D5, 0x55D6, 0x55D1, 0x55D2, 0x55D7, 0x55D8]
        var mastering: [UInt8] = []
        for (k, id) in ids.enumerated() { mastering += floatElement(id, u16(2 * k) * 0.00002) }
        mastering += floatElement(0x55D9, u32(16) * 0.0001) + floatElement(0x55DA, u32(20) * 0.0001)
        colour += element(0x55D0, mastering)
    }
    if let cll = CMFormatDescriptionGetExtension(
        videoFormat, extensionKey: kCMFormatDescriptionExtension_ContentLightLevelInfo) as? Data,
       cll.count == 4 {
        let b = [UInt8](cll)
        colour += uintElement(0x55BC, UInt64(b[0]) << 8 | UInt64(b[1]))
            + uintElement(0x55BD, UInt64(b[2]) << 8 | UInt64(b[3]))
    }
    videoSettings += element(0x55B0, colour)
}

var tracks = element(0xAE,
    uintElement(0xD7, 1) + uintElement(0x73C5, 1) + uintElement(0x83, 1)
        + stringElement(0x86, codecIDOverride ?? codecID)
        + element(0x63A2, [UInt8](codecPrivate))
        + uintElement(0x23E383, UInt64((frameSeconds * 1e9).rounded()))
        + element(0xE0, videoSettings))
if let (format, _) = audio {
    let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)!.pointee
    let frameNs = Double(asbd.mFramesPerPacket) / asbd.mSampleRate * 1e9
    tracks += element(0xAE,
        uintElement(0xD7, 2) + uintElement(0x73C5, 2) + uintElement(0x83, 2)
            + stringElement(0x86, "A_AAC")
            + element(0x63A2, [UInt8](audioSpecificConfig(format)))
            + uintElement(0x23E383, UInt64(frameNs.rounded()))
            + element(0xE1, floatElement(0xB5, asbd.mSampleRate)
                + uintElement(0x9F, UInt64(asbd.mChannelsPerFrame))))
}

// Blocks, in the order a muxer interleaves them: by decode time.
struct Block { var track: UInt8; var frames: [Packet]; var key: Bool; var time: Double }
var blocks = videoPackets.map { Block(track: 1, frames: [$0], key: $0.key, time: $0.dts) }
if let (_, packets) = audio {
    let group = lacing == nil ? 1 : 4
    for start in stride(from: 0, to: packets.count, by: group) {
        let frames = Array(packets[start..<min(start + group, packets.count)])
        blocks.append(Block(track: 2, frames: frames, key: true, time: frames[0].pts))
    }
}
blocks.sort { $0.time < $1.time }

func ms(_ seconds: Double) -> Int64 { Int64((seconds * 1000).rounded()) }

func blockPayload(_ block: Block, clusterTime: Int64, simple: Bool) -> [UInt8] {
    let relative = Int16(ms(block.frames[0].pts) - clusterTime)
    var flags: UInt8 = simple && block.key ? 0x80 : 0
    var laceHeader: [UInt8] = []
    if block.frames.count > 1 {
        let sizes = block.frames.map(\.data.count)
        laceHeader.append(UInt8(block.frames.count - 1))
        if lacing == "ebml" {
            flags |= 0x06
            laceHeader += vint(UInt64(sizes[0]))
            for i in 1..<(sizes.count - 1) {
                let diff = sizes[i] - sizes[i - 1]
                var length = 1
                while abs(diff) >= (1 << (7 * length - 1)) - 1 { length += 1 }
                let bias = (1 << (7 * length - 1)) - 1
                laceHeader += vint(UInt64(diff + bias), length: length)
            }
        } else {
            flags |= 0x02
            for size in sizes.dropLast() {
                laceHeader += [UInt8](repeating: 255, count: size / 255) + [UInt8(size % 255)]
            }
        }
    }
    let data = block.frames.reduce(Data()) { $0 + $1.data }
    return vint(UInt64(block.track)) + [UInt8(UInt16(bitPattern: relative) >> 8),
        UInt8(UInt16(bitPattern: relative) & 0xFF), flags] + laceHeader + [UInt8](data)
}

// A new cluster at each video keyframe, or after a second.
var clusters: [[UInt8]] = []
var current: [UInt8] = []
var clusterTime: Int64 = 0
func closeCluster() {
    guard !current.isEmpty else { return }
    let body = uintElement(0xE7, UInt64(clusterTime)) + current
    clusters.append(unknownSizes ? idBytes(0x1F43_B675) + unknownSize + body : element(0x1F43_B675, body))
    current = []
}
for block in blocks {
    let time = ms(block.frames[0].pts)
    if current.isEmpty || (block.track == 1 && block.key) || time - clusterTime > 1000 {
        closeCluster()
        clusterTime = max(0, time)
    }
    if blockGroups {
        var group = element(0xA1, blockPayload(block, clusterTime: clusterTime, simple: false))
        if !block.key { group += element(0xFB, [0xFF]) }  // ReferenceBlock -1
        current += element(0xA0, group)
    } else {
        current += element(0xA3, blockPayload(block, clusterTime: clusterTime, simple: true))
    }
}
closeCluster()

let info = element(0x1549_A966,
    uintElement(0x2A_D7B1, 1_000_000)
        + stringElement(0x4D80, "make_mkv.swift") + stringElement(0x5741, "make_mkv.swift")
        + floatElement(0x4489, Double(ms(videoEnd))))
let segmentBody = info + element(0x1654_AE6B, tracks) + clusters.flatMap { $0 }
let header = element(0x1A45_DFA3,
    uintElement(0x4286, 1) + uintElement(0x42F7, 1) + uintElement(0x42F2, 4)
        + uintElement(0x42F3, 8) + stringElement(0x4282, "matroska")
        + uintElement(0x4287, 4) + uintElement(0x4285, 2))
let segment = unknownSizes
    ? idBytes(0x1853_8067) + unknownSize + segmentBody
    : element(0x1853_8067, segmentBody)

try Data(header + segment).write(to: outURL)
let reordered = zip(videoPackets.map(\.pts), sortedPts).contains { $0 != $1 }
print("wrote \(outURL.path) (\(header.count + segment.count) bytes): \(codecIDOverride ?? codecID), "
    + "\(videoPackets.count) video frames (B-frames: \(reordered)), "
    + "\(audio?.1.count ?? 0) audio frames, \(clusters.count) clusters")
