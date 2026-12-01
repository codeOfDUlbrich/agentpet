import Foundation

/// Sprite assets for a desk device (P2 asset spec v1, see `DeviceProtocol`):
/// RLE565 frames, the `APK1` pack blob (all moods of one pet), the `APT1`
/// thumbnail blob, their FNV-1a 64 hashes, and the binary chunk frames they
/// travel in. Pure byte work on RGBA buffers, no AppKit; the app renders the
/// sprites into `RGBAImage`s.
public enum DeviceAssets {
    /// Bump whenever the conversion output changes for the same input, so cached
    /// blobs (and the device's copies, through the hash) are rebuilt.
    public static let conversionVersion = 1

    public static let frameSize = 192
    public static let thumbSize = 64
    public static let maxFrames = 64
    public static let maxPackBytes = 2 * 1024 * 1024
    /// Pet ids on the wire (device ids are 17 bytes).
    public static let maxIDBytes = 23
    /// A binary WebSocket frame, header included.
    public static let maxChunkBytes = 8 * 1024
    static let chunkHeaderBytes = 29
    static let alphaThreshold: UInt8 = 128
    static let maxRun = 0x7FFF

    /// Clip k of a pack is mood k in this order.
    public static let moodOrder: [PetMood] = [.idle, .working, .waiting, .done, .celebrate, .sleepy, .levelup]

    /// The clip fps written into a pack: a fixed default, not the user's
    /// slider, so the slider never changes a hash. Devices play clips at
    /// `settings.animationFPS` (capped at 2 for idle and sleepy).
    public static func defaultFPS(for mood: PetMood) -> Int {
        mood == .idle || mood == .sleepy ? 2 : 8
    }

    public enum Kind: UInt8, Sendable {
        case pack = 1
        case thumb = 2

        /// The `kind` of a `request_asset` message.
        public init?(wireName: String) {
            switch wireName {
            case "pack": self = .pack
            case "thumb": self = .thumb
            default: return nil
            }
        }
    }

    /// 8-bit RGBA pixels, row-major, top row first, `width * height * 4` bytes.
    public struct RGBAImage: Equatable, Sendable {
        public var width: Int
        public var height: Int
        public var pixels: [UInt8]
        /// Colour channels already multiplied by alpha (CoreGraphics bitmaps are).
        public var premultiplied: Bool

        public init(width: Int, height: Int, pixels: [UInt8], premultiplied: Bool) {
            precondition(width > 0 && height > 0 && pixels.count == width * height * 4)
            self.width = width
            self.height = height
            self.pixels = pixels
            self.premultiplied = premultiplied
        }
    }

    // MARK: - RLE565

    /// Panel colour as the device stores it: RGB565, high byte first (`knob_rgb()`).
    static func rgb565(_ r: UInt8, _ g: UInt8, _ b: UInt8) -> UInt16 {
        (UInt16(r & 0xF8) << 8) | (UInt16(g & 0xFC) << 3) | UInt16(b >> 3)
    }

    /// One frame as RLE565 runs. Alpha < 128 is transparent; other pixels are
    /// opaque with their colour un-premultiplied.
    public static func encodeRLE565(_ image: RGBAImage) -> Data {
        let count = image.width * image.height
        var out = Data()
        out.reserveCapacity(count / 2)
        var literal: [UInt16] = []
        var transparent = 0

        func put16(_ v: UInt16) { out.append(UInt8(v & 0xFF)); out.append(UInt8(v >> 8)) }   // LE header
        func flushTransparent() {
            while transparent > 0 {
                let n = min(transparent, maxRun)
                put16(0x8000 | UInt16(n))
                transparent -= n
            }
        }
        func flushLiteral() {
            var start = 0
            while start < literal.count {
                let n = min(literal.count - start, maxRun)
                put16(UInt16(n))
                for c in literal[start..<start + n] { out.append(UInt8(c >> 8)); out.append(UInt8(c & 0xFF)) }   // BE pixel
                start += n
            }
            literal.removeAll(keepingCapacity: true)
        }

        image.pixels.withUnsafeBufferPointer { p in
            for i in 0..<count {
                let a = p[i * 4 + 3]
                if a < alphaThreshold {
                    if !literal.isEmpty { flushLiteral() }
                    transparent += 1
                    continue
                }
                if transparent > 0 { flushTransparent() }
                var r = p[i * 4], g = p[i * 4 + 1], b = p[i * 4 + 2]
                if image.premultiplied && a < 255 {
                    func un(_ c: UInt8) -> UInt8 { UInt8(min(255, (Int(c) * 255 + Int(a) / 2) / Int(a))) }
                    r = un(r); g = un(g); b = un(b)
                }
                literal.append(rgb565(r, g, b))
            }
        }
        flushTransparent()
        flushLiteral()
        return out
    }

    /// Decodes one RLE565 frame: `nil` per transparent pixel, else the panel
    /// colour. Fails on truncated data, a zero run, or runs that do not sum to
    /// exactly `width * height` within `data`.
    public static func decodeRLE565(_ data: Data, width: Int, height: Int) -> [UInt16?]? {
        let bytes = [UInt8](data)
        let count = width * height
        var out: [UInt16?] = []
        out.reserveCapacity(count)
        var i = 0
        while out.count < count {
            guard i + 2 <= bytes.count else { return nil }
            let hdr = Int(bytes[i]) | Int(bytes[i + 1]) << 8
            i += 2
            let n = hdr & maxRun
            guard n >= 1, out.count + n <= count else { return nil }
            if hdr & 0x8000 != 0 {
                out.append(contentsOf: repeatElement(nil, count: n))
            } else {
                guard i + n * 2 <= bytes.count else { return nil }
                for k in 0..<n { out.append(UInt16(bytes[i + k * 2]) << 8 | UInt16(bytes[i + k * 2 + 1])) }
                i += n * 2
            }
        }
        return i == bytes.count ? out : nil
    }

    // MARK: - Pack

    /// One mood's clip: `clip` is the source clip index (moods with the same
    /// clip share frames), `frameCount` its source frames, `fps` 1–30.
    public struct MoodClip: Equatable, Sendable {
        public var clip: Int
        public var frameCount: Int
        public var fps: Int

        public init(clip: Int, frameCount: Int, fps: Int) {
            self.clip = clip
            self.frameCount = frameCount
            self.fps = fps
        }
    }

    /// Which source frames go into the pack: per distinct clip (in order of
    /// first use), the source frame indices kept.
    struct FramePlan: Equatable {
        var clips: [Int]
        var picks: [[Int]]
    }

    /// Distinct clips with at most `cap` frames in total. Over the cap, each
    /// clip keeps a share proportional to its length (at least one frame),
    /// picked evenly across the clip.
    static func plan(_ moods: [MoodClip], cap: Int) -> FramePlan {
        var clips: [Int] = []
        var counts: [Int] = []
        for m in moods where !clips.contains(m.clip) {
            clips.append(m.clip)
            counts.append(max(m.frameCount, 1))
        }
        let total = counts.reduce(0, +)
        var budget = counts
        if total > cap {
            budget = counts.map { max(1, $0 * cap / total) }
            // Rounding to "at least one" can overshoot; take from the largest.
            while budget.reduce(0, +) > cap, let i = budget.indices.max(by: { budget[$0] < budget[$1] }),
                  budget[i] > 1 {
                budget[i] -= 1
            }
            // Hand what rounding left over to the clips that lost the most.
            var left = cap - budget.reduce(0, +)
            while left > 0, let i = budget.indices.filter({ budget[$0] < counts[$0] })
                .max(by: { counts[$0] - budget[$0] < counts[$1] - budget[$1] }) {
                budget[i] += 1
                left -= 1
            }
        }
        let picks = zip(counts, budget).map { count, keep in (0..<keep).map { $0 * count / keep } }
        return FramePlan(clips: clips, picks: picks)
    }

    /// Builds the `APK1` blob for the 7 moods in `moodOrder`. `frame(clip,
    /// index)` returns a source frame encoded with `encodeRLE565` at
    /// `frameSize`², or nil to give up (e.g. cancelled); it is called at most
    /// once per frame. Keeps at most `maxFrames` frames and, while the blob is
    /// over `maxPackBytes`, thins every clip evenly until it fits. Nil when there
    /// are not exactly 7 moods, `frame` gave up, or even one frame per clip is too big.
    public static func packBlob(moods: [MoodClip], frame: (_ clip: Int, _ index: Int) -> Data?) -> Data? {
        guard moods.count == moodOrder.count else { return nil }
        var encoded: [[Int]: Data] = [:]
        func frameData(_ clip: Int, _ index: Int) -> Data? {
            if let d = encoded[[clip, index]] { return d }
            let d = frame(clip, index)
            encoded[[clip, index]] = d
            return d
        }
        var cap = maxFrames
        while true {
            let plan = plan(moods, cap: cap)
            guard let blob = assemble(moods: moods, plan: plan, frameData: frameData) else { return nil }
            if blob.count <= maxPackBytes { return blob }
            let frames = plan.picks.reduce(0) { $0 + $1.count }
            guard frames > plan.clips.count else { return nil }
            // Shrink in proportion to the overshoot, at least by one frame.
            cap = max(plan.clips.count, min(frames - 1, frames * maxPackBytes / blob.count))
        }
    }

    private static func assemble(moods: [MoodClip], plan: FramePlan, frameData: (Int, Int) -> Data?) -> Data? {
        var first: [Int: Int] = [:]
        var frames: [Data] = []
        for (clip, picks) in zip(plan.clips, plan.picks) {
            first[clip] = frames.count
            for pick in picks {
                guard let f = frameData(clip, pick) else { return nil }
                frames.append(f)
            }
        }
        var out = Data("APK1".utf8)
        out.appendLE(UInt16(frameSize))
        out.appendLE(UInt16(frameSize))
        out.append(UInt8(moods.count))
        out.append(0)
        out.appendLE(UInt16(frames.count))
        for m in moods {
            let k = plan.clips.firstIndex(of: m.clip)!
            out.append(UInt8(min(max(m.fps, 1), 30)))
            out.append(UInt8(first[m.clip]!))
            out.append(UInt8(plan.picks[k].count))
            out.append(0)
        }
        var offset = out.count + frames.count * 8
        for f in frames {
            out.appendLE(UInt32(offset))
            out.appendLE(UInt32(f.count))
            offset += f.count
        }
        for f in frames { out.append(f) }
        return out
    }

    /// A parsed `APK1` blob (for tests and tools).
    public struct Pack: Equatable, Sendable {
        public struct Clip: Equatable, Sendable {
            public var fps: Int
            public var firstFrame: Int
            public var frameCount: Int
        }

        public var width: Int
        public var height: Int
        public var clips: [Clip]
        /// RLE565 data of each frame.
        public var frames: [Data]
    }

    /// Parses and bounds-checks an `APK1` blob.
    public static func parsePack(_ blob: Data) -> Pack? {
        let b = [UInt8](blob)
        guard b.count >= 12, b[0..<4].elementsEqual("APK1".utf8) else { return nil }
        let w = b.u16(4), h = b.u16(6), nclips = Int(b[8]), nframes = b.u16(10)
        let tableEnd = 12 + nclips * 4 + nframes * 8
        guard b.count >= tableEnd else { return nil }
        var clips: [Pack.Clip] = []
        for k in 0..<nclips {
            let o = 12 + k * 4
            let clip = Pack.Clip(fps: Int(b[o]), firstFrame: Int(b[o + 1]), frameCount: Int(b[o + 2]))
            guard clip.frameCount >= 1, clip.firstFrame + clip.frameCount <= nframes else { return nil }
            clips.append(clip)
        }
        var frames: [Data] = []
        for f in 0..<nframes {
            let o = 12 + nclips * 4 + f * 8
            let off = b.u32(o), len = b.u32(o + 4)
            guard off >= tableEnd, off + len <= b.count else { return nil }
            frames.append(Data(b[off..<off + len]))
        }
        return Pack(width: w, height: h, clips: clips, frames: frames)
    }

    // MARK: - Thumbnail

    /// The `APT1` blob: one RLE565 frame of `thumbSize`².
    public static func thumbBlob(_ image: RGBAImage) -> Data {
        var out = Data("APT1".utf8)
        out.appendLE(UInt16(image.width))
        out.appendLE(UInt16(image.height))
        out.append(encodeRLE565(image))
        return out
    }

    // MARK: - Hash and transfer

    /// 16 lowercase hex digits of FNV-1a 64 over the bytes.
    public static func hash(_ data: Data) -> String {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in data { h ^= UInt64(b); h = h &* 0x0000_0100_0000_01b3 }
        return String(format: "%016llx", h)
    }

    /// Binary frames of at most `maxChunkBytes`, offsets ascending: header
    /// `"AP"`, version, kind, u32 total length, u32 offset, the 16-char hash,
    /// u8 id length, id bytes, then the payload. Empty for an id over
    /// `maxIDBytes` or a hash that is not 16 ASCII characters.
    public static func chunks(kind: Kind, id: String, hash: String, blob: Data) -> [Data] {
        let idBytes = Array(id.utf8), hashBytes = Array(hash.utf8)
        guard !idBytes.isEmpty, idBytes.count <= maxIDBytes, hashBytes.count == 16, !blob.isEmpty else { return [] }
        let payload = chunkPayloadSize(idLength: idBytes.count)
        return stride(from: 0, to: blob.count, by: payload).map { offset in
            chunk(kind: kind, idBytes: idBytes, hashBytes: hashBytes, blob: blob, offset: offset, payload: payload)
        }
    }

    /// The chunk at `offset` (a multiple of the payload size for `id`).
    static func chunk(kind: Kind, idBytes: [UInt8], hashBytes: [UInt8], blob: Data, offset: Int, payload: Int) -> Data {
        let end = min(offset + payload, blob.count)
        var out = Data(capacity: chunkHeaderBytes + idBytes.count + end - offset)
        out.append(contentsOf: Array("AP".utf8))
        out.append(1)
        out.append(kind.rawValue)
        out.appendLE(UInt32(blob.count))
        out.appendLE(UInt32(offset))
        out.append(contentsOf: hashBytes)
        out.append(UInt8(idBytes.count))
        out.append(contentsOf: idBytes)
        out.append(blob[blob.startIndex + offset ..< blob.startIndex + end])
        return out
    }

    static func chunkPayloadSize(idLength: Int) -> Int { maxChunkBytes - chunkHeaderBytes - idLength }
}

extension Data {
    mutating func appendLE(_ v: UInt16) { append(UInt8(v & 0xFF)); append(UInt8(v >> 8)) }
    mutating func appendLE(_ v: UInt32) { for s in stride(from: 0, to: 32, by: 8) { append(UInt8((v >> UInt32(s)) & 0xFF)) } }
}

private extension Array where Element == UInt8 {
    func u16(_ o: Int) -> Int { Int(self[o]) | Int(self[o + 1]) << 8 }
    func u32(_ o: Int) -> Int { u16(o) | u16(o + 2) << 16 }
}
