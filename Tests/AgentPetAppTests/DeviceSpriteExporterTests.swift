import XCTest
import CoreGraphics
import AgentPetCore
@testable import agentpet

final class DeviceSpriteExporterTests: XCTestCase {

    /// A solid opaque image of `w`×`h` in one colour.
    private func solid(_ w: Int, _ h: Int, r: CGFloat = 1, g: CGFloat = 0, b: CGFloat = 0) -> CGImage {
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(red: r, green: g, blue: b, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()!
    }

    /// The opaque pixels' bounding box (x0, y0, x1, y1), top row = 0, exclusive ends.
    private func opaqueBounds(_ img: DeviceAssets.RGBAImage) -> (Int, Int, Int, Int)? {
        var x0 = Int.max, y0 = Int.max, x1 = -1, y1 = -1
        for y in 0..<img.height {
            for x in 0..<img.width where img.pixels[(y * img.width + x) * 4 + 3] >= 128 {
                x0 = min(x0, x); y0 = min(y0, y); x1 = max(x1, x + 1); y1 = max(y1, y + 1)
            }
        }
        return x1 < 0 ? nil : (x0, y0, x1, y1)
    }

    func testTallFrameIsCentredAndFillsTheHeight() throws {
        let frame = solid(10, 20)
        let img = try XCTUnwrap(DeviceSpriteExporter.render(
            frame, box: 192, scale: DeviceSpriteExporter.fitScale([frame], box: 192)))
        let b = try XCTUnwrap(opaqueBounds(img))
        XCTAssertEqual(b.0, 48); XCTAssertEqual(b.2, 144)   // 96 wide, centred
        XCTAssertEqual(b.1, 0); XCTAssertEqual(b.3, 192)
    }

    func testWideFrameSitsOnTheBottomEdge() throws {
        let frame = solid(20, 10)
        let img = try XCTUnwrap(DeviceSpriteExporter.render(
            frame, box: 192, scale: DeviceSpriteExporter.fitScale([frame], box: 192)))
        let b = try XCTUnwrap(opaqueBounds(img))
        XCTAssertEqual(b.0, 0); XCTAssertEqual(b.2, 192)
        XCTAssertEqual(b.1, 96); XCTAssertEqual(b.3, 192)
    }

    func testEnlargingIsNearestNeighbour() throws {
        // A 2×1 frame, red | blue: at 96× each half stays one solid colour, no blend at the seam.
        let ctx = CGContext(data: nil, width: 2, height: 1, bitsPerComponent: 8, bytesPerRow: 8,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
        ctx.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        ctx.fill(CGRect(x: 1, y: 0, width: 1, height: 1))
        let img = try XCTUnwrap(DeviceSpriteExporter.render(ctx.makeImage()!, box: 192, scale: 96))
        let row = 191 * 192 * 4
        let colours = Set((0..<192).map { x in img.pixels[row + x * 4 ..< row + x * 4 + 3].map { $0 } })
        XCTAssertEqual(colours, [[255, 0, 0], [0, 0, 255]])
    }

    func testPackSharesClipsAndUsesFixedFPS() throws {
        let clips = DeviceSpriteExporter.Clips(
            clips: [[solid(16, 16), solid(16, 16, r: 0, g: 1)], [solid(8, 16, r: 0, b: 1)]])
        let blob = try XCTUnwrap(DeviceSpriteExporter.pack(clips, moodClips: [0, 1, 1, 0, 1, 0, 1]))
        let pack = try XCTUnwrap(DeviceAssets.parsePack(blob.data))
        XCTAssertEqual(pack.frames.count, 3)
        XCTAssertEqual(pack.clips.map(\.firstFrame), [0, 2, 2, 0, 2, 0, 2])
        // Fixed defaults, whatever the user's fps slider says: the slider is not an input.
        XCTAssertEqual(pack.clips.map(\.fps), [2, 8, 8, 8, 8, 2, 8])
        XCTAssertEqual(blob.hash, DeviceAssets.hash(blob.data))
        XCTAssertEqual(DeviceSpriteExporter.pack(clips, moodClips: [0, 1, 1, 0, 1, 0, 1]), blob, "deterministic")
    }

    func testThumbIsTheIdleClipsFirstFrame() throws {
        let clips = DeviceSpriteExporter.Clips(clips: [[solid(16, 16)], [solid(16, 16, r: 0, g: 1)]])
        let thumb = try XCTUnwrap(DeviceSpriteExporter.thumb(clips, idleClip: 1))
        XCTAssertEqual([UInt8](thumb.data.prefix(8)), Array("APT1".utf8) + [64, 0, 64, 0])
        let pixels = try XCTUnwrap(DeviceAssets.decodeRLE565(thumb.data.dropFirst(8), width: 64, height: 64))
        XCTAssertEqual(Set(pixels), [UInt16(0x07E0)])   // all green
    }
}
