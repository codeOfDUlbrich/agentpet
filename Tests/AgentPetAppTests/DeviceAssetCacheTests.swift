import XCTest
import AgentPetCore
@testable import agentpet

final class DeviceAssetCacheTests: XCTestCase {
    private final class Image {}

    private let a = Image(), b = Image()
    private let idle = [0], moods = [0, 1, 2, 3, 4, 5, 6]

    private func keys(_ source: Image, idle: [Int]? = nil, moods: [Int]? = nil)
        -> (thumb: DeviceAssetKey, pack: DeviceAssetKey) {
        (DeviceAssetKey(source: source, clips: idle ?? self.idle), DeviceAssetKey(source: source, clips: moods ?? self.moods))
    }

    private func blob(_ byte: UInt8, size: Int = 10) -> DeviceBlob {
        let data = Data(repeating: byte, count: size)
        return DeviceBlob(data: data, hash: DeviceAssets.hash(data))
    }

    func testHashesStayWhileANewVersionConverts() {
        var cache = DeviceAssetCache()
        let k1 = keys(a)
        XCTAssertEqual(cache.nextJob(order: ["fox"], keys: ["fox": k1], selected: "fox", devicesConnected: true),
                       .pack("fox"))
        _ = cache.packConverted("fox", key: k1.pack, blob: blob(1))
        cache.thumbConverted("fox", key: k1.thumb, blob: blob(2))
        XCTAssertNil(cache.nextJob(order: ["fox"], keys: ["fox": k1], selected: "fox", devicesConnected: true))

        // A binding change: both rebuild, but the last good hashes are still published.
        let k2 = keys(a, idle: [3], moods: [3, 1, 2, 3, 4, 5, 6])
        XCTAssertEqual(cache.nextJob(order: ["fox"], keys: ["fox": k2], selected: "fox", devicesConnected: true),
                       .pack("fox"))
        XCTAssertEqual(cache.packHash("fox"), blob(1).hash)
        XCTAssertEqual(cache.thumbHash("fox"), blob(2).hash)
        // A failed conversion keeps them too.
        _ = cache.packConverted("fox", key: k2.pack, blob: nil)
        cache.thumbConverted("fox", key: k2.thumb, blob: nil)
        XCTAssertEqual(cache.packHash("fox"), blob(1).hash)
        XCTAssertEqual(cache.thumbHash("fox"), blob(2).hash)
        XCTAssertNil(cache.nextJob(order: ["fox"], keys: ["fox": k2], selected: "fox", devicesConnected: true),
                     "a failure is not retried in a loop")
    }

    func testThumbnailKeyIgnoresTheOtherMoods() {
        var cache = DeviceAssetCache()
        let k1 = keys(a)
        cache.thumbConverted("fox", key: k1.thumb, blob: blob(2))
        // Rebinding "working" changes the pack key only.
        let k2 = keys(a, moods: [0, 5, 2, 3, 4, 5, 6])
        XCTAssertEqual(k1.thumb, k2.thumb)
        XCTAssertNotEqual(k1.pack, k2.pack)
        XCTAssertNil(cache.nextJob(order: ["fox"], keys: ["fox": k2], selected: nil, devicesConnected: false))
        // A reloaded pack (new image objects) is a new source.
        XCTAssertNotEqual(keys(a).thumb, keys(b).thumb)
    }

    func testPacksOnlyForTheSelectedPetWhileADeviceIsConnected() {
        let cache = DeviceAssetCache()
        let ks = ["fox": keys(a), "owl": keys(b)]
        XCTAssertEqual(cache.nextJob(order: ["fox", "owl"], keys: ks, selected: "owl", devicesConnected: false),
                       .thumb("fox"), "thumbnails only, no packs without a device")
        XCTAssertEqual(cache.nextJob(order: ["fox", "owl"], keys: ks, selected: "owl", devicesConnected: true),
                       .pack("owl"))
        XCTAssertEqual(cache.nextJob(order: ["fox", "owl"], keys: ks, selected: nil, devicesConnected: true),
                       .thumb("fox"), "no pack for unselected pets nobody asked for")
    }

    func testPackBlobsAreAByteBoundedLRUAndRebuiltOnRequest() {
        var cache = DeviceAssetCache(maxPackBytes: 25)
        let ks = ["fox": keys(a), "owl": keys(b)]
        _ = cache.packConverted("fox", key: ks["fox"]!.pack, blob: blob(1))
        _ = cache.packConverted("owl", key: ks["owl"]!.pack, blob: blob(2, size: 20))
        XCTAssertEqual(cache.cachedPackIDs, ["owl"], "fox evicted to stay under the byte limit")
        XCTAssertLessThanOrEqual(cache.packBytes, 25)
        XCTAssertEqual(cache.packHash("fox"), blob(1).hash, "the hash outlives the blob")

        XCTAssertEqual(cache.requestPack("owl", hash: blob(2, size: 20).hash, currentKey: ks["owl"]!.pack,
                                         peer: "dev", deviceID: "pOwl"), .send(blob(2, size: 20).data))
        XCTAssertEqual(cache.requestPack("owl", hash: "0000000000000000", currentKey: ks["owl"]!.pack,
                                         peer: "dev", deviceID: "pOwl"), .ignore, "unknown hash")
        // Evicted: rebuilt for the waiting device, which is then served.
        XCTAssertEqual(cache.requestPack("fox", hash: blob(1).hash, currentKey: ks["fox"]!.pack,
                                         peer: "dev", deviceID: "pFox"), .wait)
        XCTAssertEqual(cache.nextJob(order: ["fox", "owl"], keys: ks, selected: "owl", devicesConnected: true),
                       .pack("fox"))
        let served = cache.packConverted("fox", key: ks["fox"]!.pack, blob: blob(1))
        XCTAssertEqual(served, [.init(peer: "dev", deviceID: "pFox", hash: blob(1).hash)])
        XCTAssertEqual(cache.cachedPackIDs, ["fox"])
        // An evicted hash whose bindings changed since cannot be rebuilt: ignored.
        _ = cache.packConverted("owl", key: ks["owl"]!.pack, blob: blob(2, size: 20))
        XCTAssertEqual(cache.requestPack("fox", hash: blob(1).hash, currentKey: keys(a, moods: [1, 1, 1, 1, 1, 1, 1]).pack,
                                         peer: "dev", deviceID: "pFox"), .ignore)
    }

    func testPruneForgetsRemovedPets() {
        var cache = DeviceAssetCache()
        _ = cache.packConverted("fox", key: keys(a).pack, blob: blob(1))
        cache.thumbConverted("fox", key: keys(a).thumb, blob: blob(2))
        cache.prune(keeping: ["owl"])
        XCTAssertNil(cache.packHash("fox"))
        XCTAssertNil(cache.thumbHash("fox"))
        XCTAssertEqual(cache.packBytes, 0)
    }
}
