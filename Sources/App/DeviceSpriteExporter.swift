import CoreGraphics
import Foundation
import AgentPetCore

/// Converts a sprite pet into the desk device's asset blobs (P2 asset spec v1,
/// see `DeviceAssets`): the `APK1` pack with one clip per mood and the `APT1`
/// thumbnail. Pure and thread-safe; the controller runs it off the main actor.
/// The pack's fps are fixed defaults, so the user's fps slider is not an input.
enum DeviceSpriteExporter {
    /// A pack's frames (CGImage is immutable, safe to read from any thread).
    struct Clips: @unchecked Sendable {
        let clips: [[CGImage]]
    }

    /// The `APK1` pack: per mood in `DeviceAssets.moodOrder`, the bound clip
    /// index, played at `DeviceAssets.defaultFPS`. Nil if the clips are empty
    /// or the task is cancelled (checked before every frame).
    static func pack(_ source: Clips, moodClips: [Int]) -> DeviceBlob? {
        let clips = source.clips
        guard moodClips.count == DeviceAssets.moodOrder.count,
              !clips.isEmpty, clips.allSatisfy({ !$0.isEmpty }) else { return nil }
        let moods = zip(DeviceAssets.moodOrder, moodClips).map { mood, index -> DeviceAssets.MoodClip in
            let clip = min(max(index, 0), clips.count - 1)
            return DeviceAssets.MoodClip(clip: clip, frameCount: clips[clip].count,
                                         fps: DeviceAssets.defaultFPS(for: mood))
        }
        // One scale per clip, so frames of different widths do not jump in size.
        var scales: [Int: CGFloat] = [:]
        for m in moods where scales[m.clip] == nil {
            scales[m.clip] = fitScale(clips[m.clip], box: DeviceAssets.frameSize)
        }
        let blob = DeviceAssets.packBlob(moods: moods) { clip, index in
            guard !Task.isCancelled,
                  let rgba = render(clips[clip][index], box: DeviceAssets.frameSize, scale: scales[clip]!)
            else { return nil }
            return DeviceAssets.encodeRLE565(rgba)
        }
        return blob.map { DeviceBlob(data: $0, hash: DeviceAssets.hash($0)) }
    }

    /// The `APT1` thumbnail: the first frame of `idleClip`, fitted into 64×64.
    static func thumb(_ source: Clips, idleClip: Int) -> DeviceBlob? {
        guard !source.clips.isEmpty else { return nil }
        let clip = source.clips[min(max(idleClip, 0), source.clips.count - 1)]
        guard let frame = clip.first,
              let rgba = render(frame, box: DeviceAssets.thumbSize,
                                scale: fitScale([frame], box: DeviceAssets.thumbSize)) else { return nil }
        let blob = DeviceAssets.thumbBlob(rgba)
        return DeviceBlob(data: blob, hash: DeviceAssets.hash(blob))
    }

    /// The largest scale at which every frame fits a `box`² square, aspect kept.
    static func fitScale(_ frames: [CGImage], box: Int) -> CGFloat {
        frames.map { min(CGFloat(box) / CGFloat($0.width), CGFloat(box) / CGFloat($0.height)) }.min() ?? 1
    }

    /// Draws `image` at `scale` into a transparent `box`² canvas, centred
    /// horizontally and on the bottom edge: nearest-neighbour when enlarging
    /// (pet art is pixel art), high-quality filtering when shrinking.
    static func render(_ image: CGImage, box: Int, scale: CGFloat) -> DeviceAssets.RGBAImage? {
        var pixels = [UInt8](repeating: 0, count: box * box * 4)
        let w = min(CGFloat(box), (CGFloat(image.width) * scale).rounded())
        let h = min(CGFloat(box), (CGFloat(image.height) * scale).rounded())
        let drawn = pixels.withUnsafeMutableBytes { ptr -> Bool in
            guard let ctx = CGContext(data: ptr.baseAddress, width: box, height: box, bitsPerComponent: 8,
                                      bytesPerRow: box * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.interpolationQuality = scale > 1 ? .none : .high
            // CG's origin is bottom-left: y 0 puts the sprite on the bottom edge.
            ctx.draw(image, in: CGRect(x: ((CGFloat(box) - w) / 2).rounded(.down), y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return nil }
        return DeviceAssets.RGBAImage(width: box, height: box, pixels: pixels, premultiplied: true)
    }
}
