import XCTest
@testable import AgentPetCore

final class DeviceAssetsTests: XCTestCase {

    // MARK: - Helpers

    /// An image from a closure giving (r, g, b, a) per pixel, straight alpha.
    private func image(_ w: Int, _ h: Int, premultiplied: Bool = false,
                       _ pixel: (Int, Int) -> (UInt8, UInt8, UInt8, UInt8)) -> DeviceAssets.RGBAImage {
        var px: [UInt8] = []
        for y in 0..<h {
            for x in 0..<w {
                let (r, g, b, a) = pixel(x, y)
                px += [r, g, b, a]
            }
        }
        return DeviceAssets.RGBAImage(width: w, height: h, pixels: px, premultiplied: premultiplied)
    }

    /// Run lengths and kinds (true = transparent) of an RLE565 frame.
    private func runs(_ data: Data) -> [(transparent: Bool, length: Int)] {
        let b = [UInt8](data)
        var i = 0
        var out: [(Bool, Int)] = []
        while i + 2 <= b.count {
            let hdr = Int(b[i]) | Int(b[i + 1]) << 8
            i += 2
            let transparent = hdr & 0x8000 != 0
            let n = hdr & 0x7FFF
            out.append((transparent, n))
            if !transparent { i += n * 2 }
        }
        return out
    }

    private func expected(_ img: DeviceAssets.RGBAImage) -> [UInt16?] {
        stride(from: 0, to: img.pixels.count, by: 4).map { i in
            img.pixels[i + 3] < 128 ? nil
                : DeviceAssets.rgb565(img.pixels[i], img.pixels[i + 1], img.pixels[i + 2])
        }
    }

    private func le32(_ b: [UInt8], _ o: Int) -> Int {
        Int(b[o]) | Int(b[o + 1]) << 8 | Int(b[o + 2]) << 16 | Int(b[o + 3]) << 24
    }

    // MARK: - RLE565

    func testPanelByteOrderMatchesKnobRGB() {
        // knob_rgb(255, 0, 0) == 0xF800 byte-swapped: bytes F8 00 in memory.
        let red = image(1, 1) { _, _ in (255, 0, 0, 255) }
        XCTAssertEqual([UInt8](DeviceAssets.encodeRLE565(red)), [0x01, 0x00, 0xF8, 0x00])
        let blue = image(1, 1) { _, _ in (0, 0, 255, 255) }
        XCTAssertEqual([UInt8](DeviceAssets.encodeRLE565(blue)), [0x01, 0x00, 0x00, 0x1F])
        let green = image(1, 1) { _, _ in (0, 255, 0, 255) }
        XCTAssertEqual([UInt8](DeviceAssets.encodeRLE565(green)), [0x01, 0x00, 0x07, 0xE0])
    }

    func testRoundTrip() {
        let img = image(37, 23) { x, y in
            (UInt8(x * 7 & 0xFF), UInt8(y * 11 & 0xFF), UInt8((x ^ y) * 5 & 0xFF), (x + y) % 5 == 0 ? 0 : 255)
        }
        let data = DeviceAssets.encodeRLE565(img)
        let decoded = DeviceAssets.decodeRLE565(data, width: 37, height: 23)
        XCTAssertEqual(decoded, expected(img))
        XCTAssertEqual(runs(data).reduce(0) { $0 + $1.length }, 37 * 23)
        XCTAssertTrue(runs(data).allSatisfy { $0.length >= 1 })
    }

    func testAllTransparentFrame() {
        let img = image(192, 192) { _, _ in (255, 255, 255, 127) }
        let data = DeviceAssets.encodeRLE565(img)
        // 36864 pixels > 0x7FFF: two transparent runs, no pixel data.
        XCTAssertEqual(runs(data).map(\.transparent), [true, true])
        XCTAssertEqual(runs(data).map(\.length), [0x7FFF, 192 * 192 - 0x7FFF])
        XCTAssertEqual(data.count, 4)
        XCTAssertEqual(DeviceAssets.decodeRLE565(data, width: 192, height: 192), Array(repeating: nil, count: 192 * 192))
    }

    func testAllOpaqueFrame() {
        let img = image(192, 192) { x, y in (UInt8(x), UInt8(y), 128, 128) }
        let data = DeviceAssets.encodeRLE565(img)
        XCTAssertEqual(runs(data).map(\.transparent), [false, false])
        XCTAssertEqual(runs(data).map(\.length), [0x7FFF, 192 * 192 - 0x7FFF])
        XCTAssertEqual(data.count, 4 + 192 * 192 * 2)
        XCTAssertEqual(DeviceAssets.decodeRLE565(data, width: 192, height: 192), expected(img))
    }

    func testRunsCrossRows() {
        // 4×3: the last two pixels of row 0 and the first two of row 1 are opaque.
        let img = image(4, 3) { x, y in (10, 20, 30, (y == 0 && x >= 2) || (y == 1 && x < 2) ? 255 : 0) }
        let r = runs(DeviceAssets.encodeRLE565(img))
        XCTAssertEqual(r.map(\.transparent), [true, false, true])
        XCTAssertEqual(r.map(\.length), [2, 4, 6])
    }

    func testUnpremultipliesAndThresholdsAlpha() {
        // Premultiplied (100, 50, 0) at alpha 128 is straight (199, 100, 0); alpha 127 is transparent.
        let img = image(2, 1, premultiplied: true) { x, _ in x == 0 ? (100, 50, 0, 128) : (60, 60, 60, 127) }
        let decoded = DeviceAssets.decodeRLE565(DeviceAssets.encodeRLE565(img), width: 2, height: 1)
        XCTAssertEqual(decoded, [DeviceAssets.rgb565(199, 100, 0), nil])
        XCTAssertNotEqual(decoded?[0], DeviceAssets.rgb565(100, 50, 0))
    }

    func testDecoderRejectsBadRuns() {
        XCTAssertNil(DeviceAssets.decodeRLE565(Data([0x00, 0x80]), width: 1, height: 1))      // zero run
        XCTAssertNil(DeviceAssets.decodeRLE565(Data([0x03, 0x80]), width: 1, height: 1))      // too long
        XCTAssertNil(DeviceAssets.decodeRLE565(Data([0x01, 0x00, 0xF8]), width: 1, height: 1)) // truncated
    }

    // MARK: - Pack

    /// Seven moods: idle/sleepy share clip 0, the rest use clips 1…5.
    private let moods: [DeviceAssets.MoodClip] = [
        .init(clip: 0, frameCount: 4, fps: 2), .init(clip: 1, frameCount: 6, fps: 8),
        .init(clip: 2, frameCount: 3, fps: 8), .init(clip: 3, frameCount: 5, fps: 8),
        .init(clip: 4, frameCount: 2, fps: 8), .init(clip: 0, frameCount: 4, fps: 1),
        .init(clip: 5, frameCount: 1, fps: 40),
    ]

    /// A tiny distinct frame per (clip, index): one opaque pixel whose colour encodes both.
    private func frame(_ clip: Int, _ index: Int) -> Data {
        DeviceAssets.encodeRLE565(image(2, 1) { x, _ in (UInt8(clip * 8), UInt8(index * 4), 0, x == 0 ? 255 : 0) })
    }

    func testPackLayout() throws {
        var calls: [[Int]] = []
        let blob = try XCTUnwrap(DeviceAssets.packBlob(moods: moods) { calls.append([$0, $1]); return frame($0, $1) })
        let b = [UInt8](blob)
        XCTAssertEqual(Array(b[0..<4]), Array("APK1".utf8))
        XCTAssertEqual(Array(b[4..<12]), [192, 0, 192, 0, 7, 0, 21, 0])   // w, h, nclips, reserved, nframes
        // Clip table: idle and sleepy share frames 0…3; levelup's fps is clamped to 30.
        let table = (0..<7).map { Array(b[12 + $0 * 4 ..< 16 + $0 * 4]) }
        XCTAssertEqual(table, [[2, 0, 4, 0], [8, 4, 6, 0], [8, 10, 3, 0], [8, 13, 5, 0],
                               [8, 18, 2, 0], [1, 0, 4, 0], [30, 20, 1, 0]])
        // Frame table: offsets from blob start, contiguous after the table.
        var offset = 12 + 7 * 4 + 21 * 8
        for f in 0..<21 {
            XCTAssertEqual(le32(b, 40 + f * 8), offset)
            let len = le32(b, 44 + f * 8)
            offset += len
        }
        XCTAssertEqual(offset, b.count)
        XCTAssertEqual(calls.count, 21, "each frame encoded once, shared clips not twice")

        let pack = try XCTUnwrap(DeviceAssets.parsePack(blob))
        XCTAssertEqual(pack.clips[0], pack.clips[5].with(fps: 2))
        XCTAssertEqual(pack.frames[pack.clips[1].firstFrame + 2], frame(1, 2))
    }

    func testFrameCapSubsamplesEachClipEvenly() throws {
        let long: [DeviceAssets.MoodClip] = [
            .init(clip: 0, frameCount: 40, fps: 2), .init(clip: 1, frameCount: 40, fps: 8),
            .init(clip: 2, frameCount: 10, fps: 8), .init(clip: 3, frameCount: 1, fps: 8),
            .init(clip: 1, frameCount: 40, fps: 8), .init(clip: 0, frameCount: 40, fps: 1),
            .init(clip: 4, frameCount: 9, fps: 8),
        ]
        var used: [Int: [Int]] = [:]
        let blob = try XCTUnwrap(DeviceAssets.packBlob(moods: long) { used[$0, default: []].append($1); return frame($0, $1) })
        let pack = try XCTUnwrap(DeviceAssets.parsePack(blob))
        XCTAssertEqual(pack.frames.count, DeviceAssets.maxFrames)
        XCTAssertEqual(pack.clips.map(\.frameCount).reduce(0, +) - pack.clips[4].frameCount - pack.clips[5].frameCount,
                       DeviceAssets.maxFrames)
        XCTAssertEqual(pack.clips[3].frameCount, 1, "every clip keeps at least one frame")
        // Picks are spread over the whole clip, first frame included.
        let idle = try XCTUnwrap(used[0])
        XCTAssertEqual(idle.first, 0)
        XCTAssertGreaterThan(idle.last ?? 0, 30)
        XCTAssertEqual(idle, idle.sorted())
        XCTAssertEqual(Set(idle).count, idle.count)
    }

    func testPlanUnderTheCapKeepsEveryFrame() {
        let plan = DeviceAssets.plan(moods, cap: 64)
        XCTAssertEqual(plan.clips, [0, 1, 2, 3, 4, 5])
        XCTAssertEqual(plan.picks, [[0, 1, 2, 3], [0, 1, 2, 3, 4, 5], [0, 1, 2], [0, 1, 2, 3, 4], [0, 1], [0]])
    }

    func testPackStaysUnderTwoMiB() throws {
        XCTAssertEqual(DeviceAssets.maxPackBytes, 2 * 1024 * 1024)
        // 64 noisy full-canvas frames would be ~4.7 MB; the builder thins every clip until it fits.
        let noisy = image(192, 192) { x, y in (UInt8(x), UInt8(y), UInt8((x * y) & 0xFF), 255) }
        let full = DeviceAssets.encodeRLE565(noisy)
        let many = (0..<7).map { DeviceAssets.MoodClip(clip: $0, frameCount: 20, fps: 8) }
        let blob = try XCTUnwrap(DeviceAssets.packBlob(moods: many) { _, _ in full })
        XCTAssertLessThanOrEqual(blob.count, DeviceAssets.maxPackBytes)
        let pack = try XCTUnwrap(DeviceAssets.parsePack(blob))
        XCTAssertLessThan(pack.frames.count, DeviceAssets.maxFrames)
        XCTAssertTrue(pack.clips.allSatisfy { $0.frameCount >= 1 })
        XCTAssertGreaterThan(pack.frames.count, 20, "thinned only as far as needed")
        let counts = pack.clips.map(\.frameCount)
        XCTAssertLessThanOrEqual(counts.max()! - counts.min()!, 1, "equal clips are thinned evenly")
    }

    func testPackGivesUpWhenAFrameFails() {
        XCTAssertNil(DeviceAssets.packBlob(moods: moods) { clip, index in clip == 2 ? nil : frame(clip, index) })
    }

    func testDefaultFPS() {
        XCTAssertEqual(DeviceAssets.moodOrder.map(DeviceAssets.defaultFPS(for:)), [2, 8, 8, 8, 8, 2, 8])
    }

    func testPackNeedsSevenMoods() {
        XCTAssertNil(DeviceAssets.packBlob(moods: Array(moods.prefix(6))) { frame($0, $1) })
    }

    // MARK: - Thumbnail and hash

    func testThumbLayout() {
        let thumb = DeviceAssets.thumbBlob(image(64, 64) { _, _ in (0, 0, 0, 0) })
        XCTAssertEqual([UInt8](thumb), Array("APT1".utf8) + [64, 0, 64, 0, 0x00, 0x90])   // one run of 4096
    }

    func testHashIsFNV1a64Hex() {
        XCTAssertEqual(DeviceAssets.hash(Data()), "cbf29ce484222325")
        XCTAssertEqual(DeviceAssets.hash(Data("a".utf8)), "af63dc4c8601ec8c")
        // Same function as the pet ids.
        XCTAssertEqual("p" + DeviceAssets.hash(Data("fox".utf8)), DeviceProtocol.devicePetID("fox"))
    }

    // MARK: - Chunks

    func testChunkHeader() throws {
        let blob = Data((0..<100).map { UInt8($0) })
        let chunks = DeviceAssets.chunks(kind: .thumb, id: "p0123456789abcdef", hash: "00112233445566ff", blob: blob)
        XCTAssertEqual(chunks.count, 1)
        let c = [UInt8](chunks[0])
        XCTAssertEqual(Array(c[0..<4]), [0x41, 0x50, 1, 2])          // "AP", version 1, kind thumb
        XCTAssertEqual(le32(c, 4), 100)                               // total_len
        XCTAssertEqual(le32(c, 8), 0)                                 // offset
        XCTAssertEqual(String(decoding: c[12..<28], as: UTF8.self), "00112233445566ff")
        XCTAssertEqual(c[28], 17)
        XCTAssertEqual(String(decoding: c[29..<46], as: UTF8.self), "p0123456789abcdef")
        XCTAssertEqual(Array(c[46...]), [UInt8](blob))
    }

    func testChunksReassembleToTheBlob() {
        let blob = Data((0..<50_000).map { UInt8(truncatingIfNeeded: $0 * 31) })
        let id = "p0123456789abcdef"
        let chunks = DeviceAssets.chunks(kind: .pack, id: id, hash: DeviceAssets.hash(blob), blob: blob)
        XCTAssertEqual(chunks.count, 7)
        var out = Data()
        for c in chunks {
            let b = [UInt8](c)
            XCTAssertLessThanOrEqual(c.count, DeviceAssets.maxChunkBytes)
            XCTAssertEqual(b[3], 1)
            XCTAssertEqual(le32(b, 4), blob.count)
            XCTAssertEqual(le32(b, 8), out.count, "in order, no gaps")
            out.append(contentsOf: b[(29 + id.utf8.count)...])
        }
        XCTAssertEqual(out, blob)
        XCTAssertEqual(chunks.dropLast().map(\.count), Array(repeating: DeviceAssets.maxChunkBytes, count: 6))
    }

    func testChunksRejectBadIDOrHash() {
        XCTAssertTrue(DeviceAssets.chunks(kind: .pack, id: String(repeating: "x", count: 24),
                                          hash: "0011223344556677", blob: Data([1])).isEmpty)
        XCTAssertEqual(DeviceAssets.chunks(kind: .pack, id: String(repeating: "x", count: 23),
                                           hash: "0011223344556677", blob: Data([1])).count, 1)
        XCTAssertTrue(DeviceAssets.chunks(kind: .pack, id: "", hash: "0011223344556677", blob: Data([1])).isEmpty)
        XCTAssertTrue(DeviceAssets.chunks(kind: .pack, id: "p", hash: "short", blob: Data([1])).isEmpty)
    }
}

private extension DeviceAssets.Pack.Clip {
    func with(fps: Int) -> Self {
        var c = self
        c.fps = fps
        return c
    }
}
