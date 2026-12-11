import AudioToolbox
import AVFoundation
import CoreMedia
import Foundation

// Matroska (.mkv) input. AVFoundation can't open Matroska at all, so a
// Matroska file's H.264/HEVC video and AAC audio are copied, without
// re-encoding, into an .mp4 that the rest of the plugin opens instead.
//
// The reader follows the Matroska spec (RFC 9559) for what such files use:
// SimpleBlock and BlockGroup, Xiph / EBML / fixed lacing, unknown-size Segment
// and Clusters (live recordings), header stripping, and the Colour element.
// Matroska stores presentation timestamps only, so with B-frames the decode
// timestamps are rebuilt from the whole track (see `writeTracks`).

/// Why a Matroska file can't be opened.
enum MatroskaError: Error {
    /// A codec or feature this reader doesn't handle.
    case unsupported(String)
    /// The file is damaged.
    case invalid(String)
    /// The caller cancelled while the tracks were being copied.
    case cancelled
    /// The copy clearly doesn't fit in the free space (see `FreeSpace`).
    case noSpace(String)

    var message: String {
        switch self {
        case .unsupported(let message), .invalid(let message), .noSpace(let message):
            return message
        case .cancelled: return "Cancelled."
        }
    }
}

extension MatroskaError: LocalizedError {
    var errorDescription: String? { message }
}

/// Opens Matroska files for AVFoundation: [playableURL] returns the file
/// itself, or for a Matroska file an .mp4 copy of its tracks, made once and
/// reused by media info, thumbnails and compression.
enum MatroskaSource {
    /// Where the copies live; [clearCache] removes it.
    static var cacheDirectory: URL {
        URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("light_compressor_mkv", isDirectory: true)
    }

    /// Part of the cache key: bump it when the copies change, so older ones
    /// aren't reused.
    private static let formatVersion = 1
    /// A copy unused for this long is removed when the next one is made.
    private static let maxAge: TimeInterval = 24 * 60 * 60
    private static let lock = NSLock()
    private static var inProgress: [String: DispatchGroup] = [:]

    /// Whether the file starts with an EBML header, as every Matroska file does.
    static func isMatroska(_ url: URL) -> Bool {
        guard url.isFileURL, let reader = try? MatroskaFileReader(path: url.path),
              reader.length >= 4,
              let magic = try? reader.bytes(at: 0, count: 4) else {
            return false
        }
        return magic == [0x1A, 0x45, 0xDF, 0xA3]
    }

    /// The file AVFoundation should open for [url]. Copying a large Matroska
    /// file takes a while, so call this off the main thread. A second caller
    /// for the same file waits for the first one's copy.
    static func playableURL(
        for url: URL,
        isCancelled: @escaping () -> Bool = { false }
    ) throws -> URL {
        guard isMatroska(url) else { return url }
        let key = try cacheKey(url)
        let directory = cacheDirectory
        let destination = directory.appendingPathComponent("\(key).mp4")
        while true {
            lock.lock()
            if FileManager.default.fileExists(atPath: destination.path) {
                lock.unlock()
                // Mark it as used, so pruning keeps it.
                try? FileManager.default.setAttributes(
                    [.modificationDate: Date()], ofItemAtPath: destination.path)
                return destination
            }
            if let running = inProgress[key] {
                lock.unlock()
                running.wait()
                continue  // made by the other caller, or it failed: look again
            }
            let group = DispatchGroup()
            group.enter()
            inProgress[key] = group
            lock.unlock()
            defer {
                lock.lock()
                inProgress[key] = nil
                lock.unlock()
                group.leave()
            }

            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true)
            pruneCache(keeping: key)
            let partial = directory.appendingPathComponent(
                "\(key)-\(UUID().uuidString).partial.mp4")
            do {
                try MatroskaRemuxer(source: url).remux(to: partial, isCancelled: isCancelled)
                try FileManager.default.moveItem(at: partial, to: destination)
            } catch {
                try? FileManager.default.removeItem(at: partial)
                throw error
            }
            return destination
        }
    }

    /// Removes every copy. A copy being made right now fails.
    static func clearCache() {
        try? FileManager.default.removeItem(at: cacheDirectory)
    }

    /// The same file, unchanged, gets the same copy.
    private static func cacheKey(_ url: URL) throws -> String {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325  // FNV-1a
        for byte in "\(formatVersion)|\(url.path)|\(size)|\(modified)".utf8 {
            hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01b3
        }
        return String(format: "%016llx", hash)
    }

    private static func pruneCache(keeping key: String) {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: cacheDirectory, includingPropertiesForKeys: [.contentModificationDateKey])
        else { return }
        let cutoff = Date().addingTimeInterval(-maxAge)
        for file in files where !file.lastPathComponent.hasPrefix(key) {
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate
            if let modified, modified < cutoff {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }
}

// MARK: - Reading the file

/// Positioned reads from a file (pread), with a read-ahead window for the many
/// small reads of element headers. One reader per thread.
final class MatroskaFileReader {
    let length: UInt64
    private let descriptor: Int32
    private var window: [UInt8] = []
    private var windowStart: UInt64 = 0
    private static let windowSize: UInt64 = 64 * 1024

    init(path: String) throws {
        descriptor = open(path, O_RDONLY)
        guard descriptor >= 0 else {
            throw MatroskaError.invalid("The Matroska file could not be opened.")
        }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else {
            close(descriptor)
            throw MatroskaError.invalid("The Matroska file could not be opened.")
        }
        length = UInt64(info.st_size)
    }

    deinit {
        close(descriptor)
    }

    /// Exactly [count] bytes at [offset].
    func bytes(at offset: UInt64, count: Int) throws -> [UInt8] {
        guard count > 0 else { return [] }
        guard offset + UInt64(count) <= length else {
            throw MatroskaError.invalid("The Matroska file ends early.")
        }
        if count > 4096 {
            var out = [UInt8](repeating: 0, count: count)
            try out.withUnsafeMutableBytes {
                try read(into: $0.baseAddress!, at: offset, count: count)
            }
            return out
        }
        if offset < windowStart || offset + UInt64(count) > windowStart + UInt64(window.count) {
            let size = Int(min(Self.windowSize, length - offset))
            var fresh = [UInt8](repeating: 0, count: size)
            try fresh.withUnsafeMutableBytes {
                try read(into: $0.baseAddress!, at: offset, count: size)
            }
            window = fresh
            windowStart = offset
        }
        let from = Int(offset - windowStart)
        return Array(window[from..<(from + count)])
    }

    /// Fills [buffer] with [count] bytes from [offset].
    func read(into buffer: UnsafeMutableRawPointer, at offset: UInt64, count: Int) throws {
        var done = 0
        while done < count {
            let n = pread(descriptor, buffer + done, count - done, off_t(offset) + off_t(done))
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { throw MatroskaError.invalid("The Matroska file could not be read.") }
            done += n
        }
    }
}

/// An EBML element: its ID and where its data is.
private struct Element {
    let id: UInt32
    let dataStart: UInt64
    /// nil for an unknown size (a live recording's Segment or Cluster).
    let size: UInt64?

    var end: UInt64? { size.map { dataStart + $0 } }
}

private extension MatroskaFileReader {
    func element(at offset: UInt64) throws -> Element {
        let first = try bytes(at: offset, count: 1)[0]
        let idLength = first.leadingZeroBitCount + 1
        guard first != 0, idLength <= 4 else {
            throw MatroskaError.invalid("The Matroska file is damaged.")
        }
        var id: UInt32 = 0
        for byte in try bytes(at: offset, count: idLength) { id = id << 8 | UInt32(byte) }
        let (size, sizeLength) = try vint(at: offset + UInt64(idLength))
        return Element(id: id, dataStart: offset + UInt64(idLength + sizeLength), size: size)
    }

    /// An EBML variable-length integer and its length in bytes; the value is
    /// nil when all its bits are set (an unknown size).
    func vint(at offset: UInt64) throws -> (UInt64?, Int) {
        let first = try bytes(at: offset, count: 1)[0]
        guard first != 0 else { throw MatroskaError.invalid("The Matroska file is damaged.") }
        let length = first.leadingZeroBitCount + 1
        let raw = try bytes(at: offset, count: length)
        var value = UInt64(raw[0] & (0xFF >> length))
        for byte in raw.dropFirst() { value = value << 8 | UInt64(byte) }
        let allOnes = (UInt64(1) << (7 * UInt64(length))) - 1
        return (value == allOnes ? nil : value, length)
    }

    func uint(_ element: Element) throws -> UInt64 {
        guard let size = element.size, size <= 8 else {
            throw MatroskaError.invalid("The Matroska file is damaged.")
        }
        return try bytes(at: element.dataStart, count: Int(size)).reduce(0) { $0 << 8 | UInt64($1) }
    }

    func float(_ element: Element) throws -> Double {
        let bits = try uint(element)
        switch element.size {
        case 4: return Double(Float(bitPattern: UInt32(bits)))
        case 8: return Double(bitPattern: bits)
        default: return 0
        }
    }

    func data(_ element: Element) throws -> [UInt8] {
        guard let size = element.size else { throw MatroskaError.invalid("The Matroska file is damaged.") }
        return try bytes(at: element.dataStart, count: Int(size))
    }

    func string(_ element: Element) throws -> String {
        String(decoding: try data(element).prefix { $0 != 0 }, as: UTF8.self)
    }

    /// Calls [body] with each child of [element], which must have a known size.
    func children(of element: Element, _ body: (Element) throws -> Void) throws {
        guard let end = element.end else { throw MatroskaError.invalid("The Matroska file is damaged.") }
        var position = element.dataStart
        while position < end {
            let child = try self.element(at: position)
            guard let childEnd = child.end, childEnd <= end else {
                throw MatroskaError.invalid("The Matroska file is damaged.")
            }
            try body(child)
            position = childEnd
        }
    }
}

// MARK: - Indexing the tracks

/// One frame of a track: where its bytes are and when it is shown.
private struct Frame {
    let offset: UInt64
    let size: Int
    /// Presentation time in nanoseconds.
    let time: Int64
    let key: Bool
}

private struct Track {
    var number: UInt64 = 0
    var type: UInt64 = 0
    var codecID = ""
    var codecPrivate: [UInt8]?
    var defaultDuration: UInt64?
    var enabled = true
    var isDefault = true
    var width = 0
    var height = 0
    var sampleRate = 8000.0
    var channels = 1
    var matrix: UInt64?
    var transfer: UInt64?
    var primaries: UInt64?
    var range: UInt64?
    var maxCLL: UInt64?
    var maxFALL: UInt64?
    var mastering: [UInt32: Double] = [:]
    /// Bytes removed from the start of every frame (header stripping).
    var strippedHeader: [UInt8] = []
    /// Compressed (other than header stripping) or encrypted frames.
    var encoded = false
    /// Frame duration in nanoseconds, for the frames of a laced block.
    var frameDuration: Int64 = 0
}

/// Matroska element IDs used here.
private enum ID {
    static let ebml: UInt32 = 0x1A45_DFA3
    static let docType: UInt32 = 0x4282
    static let segment: UInt32 = 0x1853_8067
    static let seekHead: UInt32 = 0x114D_9B74
    static let info: UInt32 = 0x1549_A966
    static let timestampScale: UInt32 = 0x2A_D7B1
    static let tracks: UInt32 = 0x1654_AE6B
    static let trackEntry: UInt32 = 0xAE
    static let trackNumber: UInt32 = 0xD7
    static let trackType: UInt32 = 0x83
    static let flagEnabled: UInt32 = 0xB9
    static let flagDefault: UInt32 = 0x88
    static let defaultDuration: UInt32 = 0x23_E383
    static let codecID: UInt32 = 0x86
    static let codecPrivate: UInt32 = 0x63A2
    static let video: UInt32 = 0xE0
    static let pixelWidth: UInt32 = 0xB0
    static let pixelHeight: UInt32 = 0xBA
    static let colour: UInt32 = 0x55B0
    static let matrix: UInt32 = 0x55B1
    static let range: UInt32 = 0x55B9
    static let transfer: UInt32 = 0x55BA
    static let primaries: UInt32 = 0x55BB
    static let maxCLL: UInt32 = 0x55BC
    static let maxFALL: UInt32 = 0x55BD
    static let mastering: UInt32 = 0x55D0
    static let audio: UInt32 = 0xE1
    static let samplingFrequency: UInt32 = 0xB5
    static let channels: UInt32 = 0x9F
    static let contentEncodings: UInt32 = 0x6D80
    static let contentEncoding: UInt32 = 0x6240
    static let contentEncodingType: UInt32 = 0x5033
    static let contentCompression: UInt32 = 0x5034
    static let contentCompAlgo: UInt32 = 0x4254
    static let contentCompSettings: UInt32 = 0x4255
    static let cluster: UInt32 = 0x1F43_B675
    static let timestamp: UInt32 = 0xE7
    static let simpleBlock: UInt32 = 0xA3
    static let blockGroup: UInt32 = 0xA0
    static let block: UInt32 = 0xA1
    static let referenceBlock: UInt32 = 0xFB
    static let cues: UInt32 = 0x1C53_BB6B
    static let chapters: UInt32 = 0x1043_A770
    static let tags: UInt32 = 0x1254_C367
    static let attachments: UInt32 = 0x1941_A469

    /// Elements that end an unknown-size Cluster.
    static let levelOne: Set<UInt32> = [
        ebml, segment, seekHead, info, tracks, cluster, cues, chapters, tags, attachments,
    ]
}

/// The chosen video and audio track of a Matroska file, and where each of
/// their frames is. Payloads are read later, while writing.
private final class MatroskaIndex {
    private(set) var video = Track()
    private(set) var audio: Track?
    private(set) var videoFormat: CMVideoFormatDescription!
    private(set) var audioFormat: CMAudioFormatDescription?
    private(set) var videoFrames: [Frame] = []
    private(set) var audioFrames: [Frame] = []

    private let reader: MatroskaFileReader
    private var timestampScale: UInt64 = 1_000_000
    private var tracks: [Track] = []
    private var tracksChosen = false

    private static let videoCodecs = ["V_MPEG4/ISO/AVC", "V_MPEGH/ISO/HEVC"]

    init(reader: MatroskaFileReader) {
        self.reader = reader
    }

    func build(isCancelled: () -> Bool) throws {
        let header = try reader.element(at: 0)
        guard header.id == ID.ebml, let headerEnd = header.end else {
            throw MatroskaError.invalid("Not a Matroska file.")
        }
        var docType = "matroska"
        try reader.children(of: header) { if $0.id == ID.docType { docType = try reader.string($0) } }
        guard docType == "matroska" || docType == "webm" else {
            throw MatroskaError.unsupported("Matroska files of type \"\(docType)\" aren't supported.")
        }

        var position = headerEnd
        var segment: Element?
        while position < reader.length {
            let element = try reader.element(at: position)
            if element.id == ID.segment { segment = element; break }
            guard let end = element.end else { throw MatroskaError.invalid("The Matroska file is damaged.") }
            position = end
        }
        guard let segment else { throw MatroskaError.invalid("The Matroska file has no segment.") }

        // A recording cut short ends early: keep what is there.
        let segmentEnd = min(segment.end ?? reader.length, reader.length)
        position = segment.dataStart
        while position + 2 <= segmentEnd {
            if isCancelled() { throw MatroskaError.cancelled }
            guard let element = try? reader.element(at: position) else { break }
            switch element.id {
            case ID.info:
                try reader.children(of: element) {
                    if $0.id == ID.timestampScale { timestampScale = max(1, try reader.uint($0)) }
                }
            case ID.tracks:
                try reader.children(of: element) {
                    if $0.id == ID.trackEntry { tracks.append(try parseTrack($0)) }
                }
                try chooseTracks()
            case ID.cluster:
                guard tracksChosen else {
                    throw MatroskaError.invalid("The Matroska file has no track list before its frames.")
                }
                position = try parseCluster(element, limit: segmentEnd)
                continue
            default:
                break
            }
            guard let end = element.end else { throw MatroskaError.invalid("The Matroska file is damaged.") }
            position = end
        }
        guard tracksChosen else { throw MatroskaError.invalid("The Matroska file has no track list.") }

        // Decoding has to start at a keyframe.
        if let firstKey = videoFrames.firstIndex(where: { $0.key }) {
            videoFrames.removeFirst(firstKey)
        } else {
            videoFrames = []
        }
        guard !videoFrames.isEmpty else {
            throw MatroskaError.invalid("The Matroska file has no video frames.")
        }
    }

    // MARK: Tracks

    private func parseTrack(_ entry: Element) throws -> Track {
        var track = Track()
        try reader.children(of: entry) { e in
            switch e.id {
            case ID.trackNumber: track.number = try reader.uint(e)
            case ID.trackType: track.type = try reader.uint(e)
            case ID.flagEnabled: track.enabled = try reader.uint(e) != 0
            case ID.flagDefault: track.isDefault = try reader.uint(e) != 0
            case ID.defaultDuration: track.defaultDuration = try reader.uint(e)
            case ID.codecID: track.codecID = try reader.string(e)
            case ID.codecPrivate: track.codecPrivate = try reader.data(e)
            case ID.video:
                try reader.children(of: e) { v in
                    switch v.id {
                    case ID.pixelWidth: track.width = Int(try reader.uint(v))
                    case ID.pixelHeight: track.height = Int(try reader.uint(v))
                    case ID.colour: try parseColour(v, into: &track)
                    default: break
                    }
                }
            case ID.audio:
                try reader.children(of: e) { a in
                    switch a.id {
                    case ID.samplingFrequency: track.sampleRate = try reader.float(a)
                    case ID.channels: track.channels = Int(try reader.uint(a))
                    default: break
                    }
                }
            case ID.contentEncodings:
                try reader.children(of: e) { encoding in
                    guard encoding.id == ID.contentEncoding else { return }
                    try parseContentEncoding(encoding, into: &track)
                }
            default:
                break
            }
        }
        return track
    }

    private func parseColour(_ colour: Element, into track: inout Track) throws {
        try reader.children(of: colour) { c in
            switch c.id {
            case ID.matrix: track.matrix = try reader.uint(c)
            case ID.range: track.range = try reader.uint(c)
            case ID.transfer: track.transfer = try reader.uint(c)
            case ID.primaries: track.primaries = try reader.uint(c)
            case ID.maxCLL: track.maxCLL = try reader.uint(c)
            case ID.maxFALL: track.maxFALL = try reader.uint(c)
            case ID.mastering:
                try reader.children(of: c) { m in track.mastering[m.id] = try reader.float(m) }
            default: break
            }
        }
    }

    /// Header stripping is the one content encoding handled: anything else
    /// (zlib, encryption) marks the track as unreadable.
    private func parseContentEncoding(_ encoding: Element, into track: inout Track) throws {
        var type: UInt64 = 0
        var algorithm: UInt64 = 0  // zlib is the default
        var settings: [UInt8] = []
        try reader.children(of: encoding) { e in
            switch e.id {
            case ID.contentEncodingType: type = try reader.uint(e)
            case ID.contentCompression:
                try reader.children(of: e) { c in
                    if c.id == ID.contentCompAlgo { algorithm = try reader.uint(c) }
                    if c.id == ID.contentCompSettings { settings = try reader.data(c) }
                }
            default: break
            }
        }
        if type == 0 && algorithm == 3 {
            track.strippedHeader += settings
        } else {
            track.encoded = true
        }
    }

    /// Picks the default (else the first) video track, and likewise an audio
    /// track, and builds their format descriptions — so an unsupported file
    /// fails before its frames are read.
    private func chooseTracks() throws {
        tracksChosen = true
        func preferred(_ type: UInt64) -> [Track] {
            let all = tracks.filter { $0.type == type && $0.enabled }
            return all.filter { $0.isDefault } + all.filter { !$0.isDefault }
        }

        let videos = preferred(1)
        guard !videos.isEmpty else {
            throw MatroskaError.unsupported("The Matroska file has no video track.")
        }
        guard var chosen = videos.first(where: {
            Self.videoCodecs.contains($0.codecID) && $0.codecPrivate != nil
                && $0.width > 0 && $0.height > 0 && !$0.encoded
        }) else {
            let codec = videos[0].codecID
            throw MatroskaError.unsupported(videos[0].encoded
                ? "Compressed or encrypted Matroska tracks aren't supported."
                : "Matroska video in \(codec) isn't supported, only H.264 and HEVC.")
        }
        chosen.frameDuration = Int64(chosen.defaultDuration ?? 0)
        videoFormat = try Self.videoFormat(chosen)
        video = chosen

        let audios = preferred(2)
        guard !audios.isEmpty else { return }
        for candidate in audios where !candidate.encoded {
            guard let format = try Self.audioFormat(candidate) else { continue }
            let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)!.pointee
            var track = candidate
            track.frameDuration = Int64(
                (Double(asbd.mFramesPerPacket) / asbd.mSampleRate * 1e9).rounded())
            audio = track
            audioFormat = format
            return
        }
        throw MatroskaError.unsupported(
            "Matroska audio in \(audios[0].codecID) isn't supported, only AAC.")
    }

    // MARK: Clusters and blocks

    /// Indexes a cluster's blocks and returns where the cluster ends.
    private func parseCluster(_ cluster: Element, limit: UInt64) throws -> UInt64 {
        let end = min(cluster.end ?? limit, reader.length)
        var clusterTime: UInt64 = 0
        var position = cluster.dataStart
        while position + 2 <= end {
            guard let child = try? reader.element(at: position) else { return end }
            // An unknown-size cluster runs until the next top-level element.
            if cluster.size == nil && ID.levelOne.contains(child.id) { return position }
            guard let childEnd = child.end, childEnd <= end else { return end }  // cut short
            switch child.id {
            case ID.timestamp:
                clusterTime = try reader.uint(child)
            case ID.simpleBlock:
                try addBlock(child, clusterTime: clusterTime, simple: true, key: false)
            case ID.blockGroup:
                var block: Element?
                var referencesOthers = false
                try reader.children(of: child) { e in
                    if e.id == ID.block { block = e }
                    if e.id == ID.referenceBlock { referencesOthers = true }
                }
                if let block {
                    try addBlock(block, clusterTime: clusterTime, simple: false, key: !referencesOthers)
                }
            default:
                break
            }
            position = childEnd
        }
        return end
    }

    private func addBlock(_ block: Element, clusterTime: UInt64, simple: Bool, key: Bool) throws {
        guard let blockEnd = block.end else { throw MatroskaError.invalid("The Matroska file is damaged.") }
        let (number, numberLength) = try reader.vint(at: block.dataStart)
        let isVideo = number == video.number
        guard isVideo || (audio != nil && number == audio!.number) else { return }
        let track = isVideo ? video : audio!

        var position = block.dataStart + UInt64(numberLength)
        let head = try reader.bytes(at: position, count: 3)
        position += 3
        let relative = Int16(bitPattern: UInt16(head[0]) << 8 | UInt16(head[1]))
        let flags = head[2]
        let time = (Int64(clusterTime) + Int64(relative)) * Int64(timestampScale)
        let isKey = simple ? flags & 0x80 != 0 : key

        // Frame sizes, per the lacing (RFC 9559, 10.3).
        var sizes: [Int] = []
        let lacing = (flags >> 1) & 3
        if lacing != 0 {
            let count = Int(try reader.bytes(at: position, count: 1)[0]) + 1
            position += 1
            switch lacing {
            case 1:  // Xiph: each size as a run of 255s plus a remainder
                for _ in 0..<(count - 1) {
                    var size = 0
                    while true {
                        let byte = try reader.bytes(at: position, count: 1)[0]
                        position += 1
                        size += Int(byte)
                        if byte != 255 { break }
                    }
                    sizes.append(size)
                }
            case 3:  // EBML: the first size, then signed differences
                if count > 1 {
                    let (first, firstLength) = try reader.vint(at: position)
                    position += UInt64(firstLength)
                    guard let first else { throw MatroskaError.invalid("The Matroska file is damaged.") }
                    sizes.append(Int(first))
                    for _ in 0..<max(0, count - 2) {
                        let (raw, length) = try reader.vint(at: position)
                        position += UInt64(length)
                        guard let raw else { throw MatroskaError.invalid("The Matroska file is damaged.") }
                        let bias = (Int64(1) << (7 * Int64(length) - 1)) - 1
                        sizes.append(sizes[sizes.count - 1] + Int(Int64(raw) - bias))
                    }
                }
            default:  // fixed: equal sizes
                guard position <= blockEnd else { throw MatroskaError.invalid("The Matroska file is damaged.") }
                let each = Int(blockEnd - position) / count
                sizes = Array(repeating: each, count: count - 1)
            }
        }
        guard position <= blockEnd else { throw MatroskaError.invalid("The Matroska file is damaged.") }
        sizes.append(Int(blockEnd - position) - sizes.reduce(0, +))
        guard sizes.allSatisfy({ $0 >= 0 }) else {
            throw MatroskaError.invalid("The Matroska file is damaged.")
        }

        for (i, size) in sizes.enumerated() {
            if size > 0 {
                let frame = Frame(
                    offset: position, size: size,
                    time: time + Int64(i) * track.frameDuration, key: isKey)
                if isVideo { videoFrames.append(frame) } else { audioFrames.append(frame) }
            }
            position += UInt64(size)
        }
    }

    // MARK: Format descriptions

    private static func videoFormat(_ track: Track) throws -> CMVideoFormatDescription {
        let isHEVC = track.codecID == "V_MPEGH/ISO/HEVC"
        var extensions: [CFString: Any] = [
            kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms:
                [isHEVC ? "hvcC" : "avcC": Data(track.codecPrivate!)],
        ]
        if let value = track.primaries.flatMap(colorPrimaries) {
            extensions[kCMFormatDescriptionExtension_ColorPrimaries] = value
        }
        if let value = track.transfer.flatMap(transferFunction) {
            extensions[kCMFormatDescriptionExtension_TransferFunction] = value
        }
        if let value = track.matrix.flatMap(yCbCrMatrix) {
            extensions[kCMFormatDescriptionExtension_YCbCrMatrix] = value
        }
        if track.range == 2 {
            extensions[kCMFormatDescriptionExtension_FullRangeVideo] = true
        }
        if let value = masteringDisplay(track) {
            extensions[kCMFormatDescriptionExtension_MasteringDisplayColorVolume] = value
        }
        if let cll = track.maxCLL, let fall = track.maxFALL {
            let a = UInt16(clamping: cll), b = UInt16(clamping: fall)
            extensions[kCMFormatDescriptionExtension_ContentLightLevelInfo] =
                Data([UInt8(a >> 8), UInt8(a & 0xFF), UInt8(b >> 8), UInt8(b & 0xFF)])
        }
        var format: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: isHEVC ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264,
            width: Int32(track.width), height: Int32(track.height),
            extensions: extensions as CFDictionary, formatDescriptionOut: &format)
        guard status == noErr, let format else {
            throw MatroskaError.unsupported("The Matroska video track's setup can't be read.")
        }
        return format
    }

    // ISO/IEC 23091-2 codes, as Matroska's Colour element uses them.
    private static func colorPrimaries(_ code: UInt64) -> CFString? {
        switch code {
        case 1: return kCMFormatDescriptionColorPrimaries_ITU_R_709_2
        case 5: return kCMFormatDescriptionColorPrimaries_EBU_3213
        case 6, 7: return kCMFormatDescriptionColorPrimaries_SMPTE_C
        case 9: return kCMFormatDescriptionColorPrimaries_ITU_R_2020
        case 12: return kCMFormatDescriptionColorPrimaries_P3_D65
        default: return nil
        }
    }

    private static func transferFunction(_ code: UInt64) -> CFString? {
        switch code {
        case 1, 6, 14, 15: return kCMFormatDescriptionTransferFunction_ITU_R_709_2
        case 16: return kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ
        case 18: return kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG
        default: return nil
        }
    }

    private static func yCbCrMatrix(_ code: UInt64) -> CFString? {
        switch code {
        case 1: return kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2
        case 5, 6: return kCMFormatDescriptionYCbCrMatrix_ITU_R_601_4
        case 9, 10: return kCMFormatDescriptionYCbCrMatrix_ITU_R_2020
        default: return nil
        }
    }

    /// SMPTE ST 2086, big-endian: the G, B and R primaries and the white point
    /// (x, y in 0.00002 units), then max and min luminance (0.0001 cd/m²).
    private static func masteringDisplay(_ track: Track) -> Data? {
        let chromaticities: [UInt32] = [
            0x55D3, 0x55D4, 0x55D5, 0x55D6, 0x55D1, 0x55D2, 0x55D7, 0x55D8,
        ]
        let values = chromaticities.compactMap { track.mastering[$0] }
        guard values.count == chromaticities.count,
              let maxLuminance = track.mastering[0x55D9],
              let minLuminance = track.mastering[0x55DA] else { return nil }
        var bytes: [UInt8] = []
        for value in values {
            let v = UInt16(clamping: Int((value / 0.00002).rounded()))
            bytes += [UInt8(v >> 8), UInt8(v & 0xFF)]
        }
        for value in [maxLuminance, minLuminance] {
            let v = UInt32(clamping: Int64((value / 0.0001).rounded()))
            bytes += [UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]
        }
        return Data(bytes)
    }

    /// The format of an AAC track, or nil for any other codec.
    private static func audioFormat(_ track: Track) throws -> CMAudioFormatDescription? {
        guard let config = audioSpecificConfig(track) else { return nil }
        let esds = esDescriptor(config)
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let status = esds.withUnsafeBytes {
            AudioFormatGetProperty(
                kAudioFormatProperty_ASBDFromESDS, UInt32(esds.count), $0.baseAddress, &size, &asbd)
        }
        guard status == noErr, asbd.mSampleRate > 0, asbd.mFramesPerPacket > 0 else {
            throw MatroskaError.unsupported("The Matroska AAC track's setup can't be read.")
        }

        // AAC's own channel order, for more than two channels.
        let tags: [UInt32: AudioChannelLayoutTag] = [
            3: kAudioChannelLayoutTag_AAC_3_0, 4: kAudioChannelLayoutTag_AAC_4_0,
            5: kAudioChannelLayoutTag_AAC_5_0, 6: kAudioChannelLayoutTag_AAC_5_1,
            8: kAudioChannelLayoutTag_AAC_7_1,
        ]
        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = tags[asbd.mChannelsPerFrame] ?? 0
        let layoutSize = layout.mChannelLayoutTag == 0 ? 0 : MemoryLayout<AudioChannelLayout>.size

        var format: CMAudioFormatDescription?
        let created = esds.withUnsafeBytes { cookie in
            withUnsafePointer(to: &layout) { layoutPointer in
                CMAudioFormatDescriptionCreate(
                    allocator: kCFAllocatorDefault, asbd: &asbd,
                    layoutSize: layoutSize, layout: layoutSize == 0 ? nil : layoutPointer,
                    magicCookieSize: esds.count, magicCookie: cookie.baseAddress,
                    extensions: nil, formatDescriptionOut: &format)
            }
        }
        guard created == noErr, let format else {
            throw MatroskaError.unsupported("The Matroska AAC track's setup can't be read.")
        }
        return format
    }

    /// The AudioSpecificConfig: CodecPrivate for A_AAC; built from the
    /// track's sample rate and channels for the older A_AAC/MPEG4/LC-style IDs.
    private static func audioSpecificConfig(_ track: Track) -> [UInt8]? {
        if track.codecID == "A_AAC" {
            return (track.codecPrivate?.count ?? 0) >= 2 ? track.codecPrivate : nil
        }
        guard track.codecID.hasPrefix("A_AAC/") else { return nil }
        let objectTypes: [String: UInt16] = ["MAIN": 1, "LC": 2, "SSR": 3, "LTP": 4]
        let profile = track.codecID.split(separator: "/").dropFirst(2).first.map(String.init) ?? "LC"
        let rates: [Double] = [
            96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350,
        ]
        guard let objectType = objectTypes[profile],
              let rateIndex = rates.firstIndex(of: track.sampleRate),
              (1...7).contains(track.channels) else { return nil }
        let config = objectType << 11 | UInt16(rateIndex) << 7 | UInt16(track.channels) << 3
        return [UInt8(config >> 8), UInt8(config & 0xFF)]
    }

    /// An MPEG-4 ES_Descriptor around [config], the magic cookie AVFoundation
    /// gives AAC in an .mp4.
    private static func esDescriptor(_ config: [UInt8]) -> [UInt8] {
        func descriptor(_ tag: UInt8, _ body: [UInt8]) -> [UInt8] {
            let n = body.count
            return [
                tag, 0x80 | UInt8((n >> 21) & 0x7F), 0x80 | UInt8((n >> 14) & 0x7F),
                0x80 | UInt8((n >> 7) & 0x7F), UInt8(n & 0x7F),
            ] + body
        }
        // Object type AAC (0x40), audio stream (0x15), then buffer size and
        // bitrates left at 0.
        let decoderConfig = descriptor(
            0x04, [0x40, 0x15] + [UInt8](repeating: 0, count: 11) + descriptor(0x05, config))
        return descriptor(0x03, [0, 0, 0] + decoderConfig + descriptor(0x06, [0x02]))
    }
}

// MARK: - Writing the .mp4

/// Copies a Matroska file's video and audio into an .mp4, without re-encoding.
final class MatroskaRemuxer {
    private let source: URL

    init(source: URL) {
        self.source = source
    }

    func remux(to destination: URL, isCancelled: @escaping () -> Bool) throws {
        let index = MatroskaIndex(reader: try MatroskaFileReader(path: source.path))
        try index.build(isCancelled: isCancelled)
        try writeTracks(index, to: destination, isCancelled: isCancelled)
    }

    private func writeTracks(
        _ index: MatroskaIndex, to destination: URL, isCancelled: @escaping () -> Bool
    ) throws {
        let ns: Int32 = 1_000_000_000
        let video = index.videoFrames

        // Decode timestamps. Matroska keeps presentation times only, in decode
        // order; with B-frames they are out of order. The i-th smallest time,
        // shifted back by the reordering delay, gives increasing decode times
        // that never come after a frame's presentation time.
        let sorted = video.map(\.time).sorted()
        var delay: Int64 = 0
        for (i, frame) in video.enumerated() { delay = max(delay, sorted[i] - frame.time) }
        var decodeTimes = sorted.map { $0 - delay }
        for i in decodeTimes.indices.dropFirst() where decodeTimes[i] <= decodeTimes[i - 1] {
            decodeTimes[i] = decodeTimes[i - 1] + 1  // equal times in a damaged file
        }
        let lastDuration = index.video.defaultDuration.map(Int64.init)
            ?? (decodeTimes.count > 1 ? decodeTimes[decodeTimes.count - 1] - decodeTimes[decodeTimes.count - 2] : 33_333_333)

        // Audio times: Matroska rounds them (to the millisecond by default), so
        // they are counted in frames from the first one instead, following the
        // file only across a gap.
        var audioTimes: [Int64] = []
        if let audioTrack = index.audio, let first = index.audioFrames.first {
            let step = audioTrack.frameDuration
            let gap = max(Int64(100_000_000), 3 * step)
            var next = first.time
            for frame in index.audioFrames {
                if frame.time - next > gap { next = frame.time }
                audioTimes.append(next)
                next += step
            }
        }

        // Free space: the copy is the chosen tracks' frames (with any stripped
        // header put back) plus container overhead. Checked before writing, so
        // a copy that can't fit fails at once instead of near its end.
        let videoHeader = index.video.strippedHeader.count
        var copyBytes = video.reduce(0) { $0 + videoHeader + $1.size }
        if let audioTrack = index.audio, index.audioFormat != nil, !audioTimes.isEmpty {
            let audioHeader = audioTrack.strippedHeader.count
            copyBytes = index.audioFrames.reduce(copyBytes) { $0 + audioHeader + $1.size }
        }
        let neededBytes = Int64((Double(copyBytes) * FreeSpace.containerOverhead).rounded())
        let freeBytes = FreeSpace.availableBytes(at: destination.deletingLastPathComponent())
        if FreeSpace.isClearlyShort(available: freeBytes, needed: neededBytes) {
            throw MatroskaError.noSpace(
                FreeSpace.message(needed: neededBytes, available: freeBytes ?? 0))
        }

        let writer = try AVAssetWriter(outputURL: destination, fileType: .mp4)
        let videoInput = AVAssetWriterInput(
            mediaType: .video, outputSettings: nil, sourceFormatHint: index.videoFormat)
        videoInput.expectsMediaDataInRealTime = false
        videoInput.mediaTimeScale = 90_000
        guard writer.canAdd(videoInput) else {
            throw MatroskaError.unsupported("The Matroska video track can't be copied.")
        }
        writer.add(videoInput)
        var audioInput: AVAssetWriterInput?
        if let format = index.audioFormat, !audioTimes.isEmpty {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: format)
            input.expectsMediaDataInRealTime = false
            guard writer.canAdd(input) else {
                throw MatroskaError.unsupported("The Matroska audio track can't be copied.")
            }
            writer.add(input)
            audioInput = input
        }
        guard writer.startWriting() else {
            throw MatroskaError.invalid(writer.error?.localizedDescription ?? "The tracks could not be copied.")
        }
        // The timeline starts at the first video frame. Starting earlier (where
        // the audio starts, say) leaves an empty edit before the video, which
        // AVFoundation decodes as a black frame. Audio before it is cut.
        writer.startSession(atSourceTime: CMTime(value: sorted[0], timescale: ns))

        let state = RemuxState()
        let finished = DispatchSemaphore(value: 0)

        // Each track reads its own frames with its own reader, on its own queue.
        func feed(
            _ input: AVAssetWriterInput, label: String, count: Int,
            next: @escaping (Int) throws -> (CMSampleBuffer, Int)
        ) {
            var position = 0
            var done = false
            input.requestMediaDataWhenReady(on: DispatchQueue(label: label)) {
                while !done && input.isReadyForMoreMediaData {
                    if position >= count || state.stopped || isCancelled() {
                        done = true
                        if writer.status == .writing { input.markAsFinished() }
                        finished.signal()
                        return
                    }
                    do {
                        let (buffer, used) = try next(position)
                        position += used
                        if !input.append(buffer) {
                            state.fail(MatroskaError.invalid(
                                writer.error?.localizedDescription ?? "The tracks could not be copied."))
                        }
                    } catch {
                        state.fail(error)
                    }
                }
            }
        }

        let videoReader = try MatroskaFileReader(path: source.path)
        let videoPrefix = index.video.strippedHeader
        let videoFormat = index.videoFormat!
        feed(videoInput, label: "com.lightcompressor.mkv.video", count: video.count) { i in
            let frame = video[i]
            let (block, sizes) = try Self.blockBuffer(videoReader, prefix: videoPrefix, frames: [frame])
            let duration = i + 1 < decodeTimes.count ? decodeTimes[i + 1] - decodeTimes[i] : lastDuration
            var timing = CMSampleTimingInfo(
                duration: CMTime(value: max(1, duration), timescale: ns),
                presentationTimeStamp: CMTime(value: frame.time, timescale: ns),
                decodeTimeStamp: CMTime(value: decodeTimes[i], timescale: ns))
            var size = sizes[0]
            var sample: CMSampleBuffer?
            let status = CMSampleBufferCreateReady(
                allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: videoFormat,
                sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample)
            guard status == noErr, let sample else {
                throw MatroskaError.invalid("The Matroska video could not be copied.")
            }
            if !frame.key,
               let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
               CFArrayGetCount(attachments) > 0 {
                let dictionary = unsafeBitCast(
                    CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
                CFDictionarySetValue(
                    dictionary,
                    Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                    Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            }
            return (sample, 1)
        }

        if let audioInput, let audioTrack = index.audio, let audioFormat = index.audioFormat {
            let audioReader = try MatroskaFileReader(path: source.path)
            let frames = index.audioFrames
            let step = audioTrack.frameDuration
            let prefix = audioTrack.strippedHeader
            feed(audioInput, label: "com.lightcompressor.mkv.audio", count: frames.count) { i in
                // Up to 32 back-to-back packets per buffer.
                var end = i + 1
                while end < frames.count && end - i < 32 && audioTimes[end] == audioTimes[end - 1] + step {
                    end += 1
                }
                let (block, sizes) = try Self.blockBuffer(audioReader, prefix: prefix, frames: frames[i..<end])
                var offset: Int64 = 0
                let packets = sizes.map { size -> AudioStreamPacketDescription in
                    defer { offset += Int64(size) }
                    return AudioStreamPacketDescription(
                        mStartOffset: offset, mVariableFramesInPacket: 0, mDataByteSize: UInt32(size))
                }
                var sample: CMSampleBuffer?
                let status = packets.withUnsafeBufferPointer {
                    CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                        allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: audioFormat,
                        sampleCount: packets.count,
                        presentationTimeStamp: CMTime(value: audioTimes[i], timescale: ns),
                        packetDescriptions: $0.baseAddress, sampleBufferOut: &sample)
                }
                guard status == noErr, let sample else {
                    throw MatroskaError.invalid("The Matroska audio could not be copied.")
                }
                return (sample, end - i)
            }
        }

        // Wait for both tracks, but give up when the writer fails or the
        // caller cancels: the writer then stops asking for data.
        var remaining = audioInput == nil ? 1 : 2
        while remaining > 0 {
            if finished.wait(timeout: .now() + .milliseconds(250)) == .success {
                remaining -= 1
            } else if writer.status == .failed || state.stopped || isCancelled() {
                break
            }
        }
        if remaining > 0 || state.stopped || isCancelled() || writer.status != .writing {
            state.stop()
            if writer.status == .writing { writer.cancelWriting() }
            if isCancelled() { throw MatroskaError.cancelled }
            throw state.failure ?? MatroskaError.invalid(
                writer.error?.localizedDescription ?? "The tracks could not be copied.")
        }

        let written = DispatchSemaphore(value: 0)
        writer.finishWriting { written.signal() }
        written.wait()
        guard writer.status == .completed else {
            throw MatroskaError.invalid(writer.error?.localizedDescription ?? "The tracks could not be copied.")
        }
    }

    /// One block buffer holding [frames] back to back, each with [prefix] put
    /// back in front (header stripping), and the size of each.
    private static func blockBuffer<C: Collection>(
        _ reader: MatroskaFileReader, prefix: [UInt8], frames: C
    ) throws -> (CMBlockBuffer, [Int]) where C.Element == Frame {
        let sizes = frames.map { prefix.count + $0.size }
        let total = sizes.reduce(0, +)
        var block: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: total,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: total, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        var pointer: UnsafeMutablePointer<CChar>?
        if status == kCMBlockBufferNoErr, let block {
            status = CMBlockBufferGetDataPointer(
                block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: nil, dataPointerOut: &pointer)
        }
        guard status == kCMBlockBufferNoErr, let block, let pointer else {
            throw MatroskaError.invalid("Out of memory while copying the Matroska file.")
        }
        var offset = 0
        for frame in frames {
            if !prefix.isEmpty {
                prefix.withUnsafeBytes {
                    UnsafeMutableRawPointer(pointer + offset)
                        .copyMemory(from: $0.baseAddress!, byteCount: prefix.count)
                }
                offset += prefix.count
            }
            try reader.read(into: UnsafeMutableRawPointer(pointer + offset), at: frame.offset, count: frame.size)
            offset += frame.size
        }
        return (block, sizes)
    }
}

/// Failure and stop flags shared by the two track queues.
private final class RemuxState {
    private let lock = NSLock()
    private var _failure: Error?
    private var _stopped = false

    var failure: Error? {
        lock.lock(); defer { lock.unlock() }
        return _failure
    }

    var stopped: Bool {
        lock.lock(); defer { lock.unlock() }
        return _stopped
    }

    func fail(_ error: Error) {
        lock.lock(); defer { lock.unlock() }
        if _failure == nil { _failure = error }
        _stopped = true
    }

    func stop() {
        lock.lock(); defer { lock.unlock() }
        _stopped = true
    }
}
