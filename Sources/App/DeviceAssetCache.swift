import Foundation
import AgentPetCore

/// A converted asset blob and its `DeviceAssets.hash`.
struct DeviceBlob: Sendable, Equatable {
    let data: Data
    let hash: String
}

/// What a blob is built from. `source` is the pack's first frame image: a
/// reload or re-import of the pack makes a new one, while a republished pack
/// list that keeps the same pack objects does not. `clips` are the bound clip
/// indices (the idle clip for a thumbnail, all 7 moods for a pack).
struct DeviceAssetKey: Equatable {
    let source: AnyObject
    let clips: [Int]
    var version = DeviceAssets.conversionVersion

    static func == (a: Self, b: Self) -> Bool {
        a.source === b.source && a.clips == b.clips && a.version == b.version
    }
}

/// The device bridge's asset bookkeeping, kept free of AppKit and the main
/// actor so it can be tested. Per pet it remembers the last good thumbnail and
/// pack hash and keeps publishing them while a newer version converts (a
/// `pets` item without a hash tells the device "not converted yet"). Thumbnails
/// are small and kept for every pet; pack blobs live in a byte-bounded LRU and
/// are only converted for the selected pet or when a device asks for one.
struct DeviceAssetCache {
    enum Job: Equatable {
        case thumb(String)
        case pack(String)
    }

    /// A pack request waiting for its blob to be rebuilt after eviction.
    struct PendingRequest: Equatable {
        let peer: String
        let deviceID: String
        let hash: String
    }

    enum PackAnswer: Equatable {
        case send(Data)
        /// Rebuilding the blob; served from `packConverted`.
        case wait
        case ignore
    }

    static let maxPendingPerPet = 8

    let maxPackBytes: Int
    /// `key` is the latest conversion attempt; `blob` the last good output.
    private var thumbs: [String: (key: DeviceAssetKey, blob: DeviceBlob?)] = [:]
    /// `key` is the latest attempt; `hash` the last good hash and `hashKey` what built it.
    private var packs: [String: (key: DeviceAssetKey, hash: String?, hashKey: DeviceAssetKey?)] = [:]
    private var packBlobs: [String: DeviceBlob] = [:]
    /// Pet ids, least recently used first.
    private var lru: [String] = []
    private(set) var packBytes = 0
    private var pending: [String: [PendingRequest]] = [:]

    init(maxPackBytes: Int = 8 * 1024 * 1024) {
        self.maxPackBytes = maxPackBytes
    }

    func thumbHash(_ id: String) -> String? { thumbs[id]?.blob?.hash }
    func packHash(_ id: String) -> String? { packs[id]?.hash }
    var cachedPackIDs: [String] { lru }

    /// The next conversion: the selected pet's pack, then packs a device is
    /// waiting for (both only while a device is connected), then thumbnails in
    /// list order. `keys` maps pet id → its current thumbnail and pack keys.
    func nextJob(order: [String], keys: [String: (thumb: DeviceAssetKey, pack: DeviceAssetKey)],
                 selected: String?, devicesConnected: Bool) -> Job? {
        if devicesConnected {
            if let id = selected, let k = keys[id], needsPack(id, k.pack) { return .pack(id) }
            for id in order where !(pending[id] ?? []).isEmpty {
                if let k = keys[id], needsPack(id, k.pack) { return .pack(id) }
            }
        }
        for id in order where thumbs[id]?.key != keys[id]?.thumb && keys[id] != nil { return .thumb(id) }
        return nil
    }

    private func needsPack(_ id: String, _ key: DeviceAssetKey) -> Bool {
        guard let entry = packs[id], entry.key == key else { return true }
        // Evicted but asked for: rebuild (same key, so the same hash).
        return !(pending[id] ?? []).isEmpty && packBlobs[id]?.hash != entry.hash
    }

    /// A failed conversion keeps the last good blob.
    mutating func thumbConverted(_ id: String, key: DeviceAssetKey, blob: DeviceBlob?) {
        thumbs[id] = (key, blob ?? thumbs[id]?.blob)
    }

    /// Stores a finished pack and returns the waiting requests it now answers.
    /// A failed conversion keeps the last good hash and drops the waiters.
    mutating func packConverted(_ id: String, key: DeviceAssetKey, blob: DeviceBlob?) -> [PendingRequest] {
        let waiting = pending.removeValue(forKey: id) ?? []
        guard let blob else {
            packs[id] = (key, packs[id]?.hash, packs[id]?.hashKey)
            return []
        }
        packs[id] = (key, blob.hash, key)
        store(id, blob)
        return waiting.filter { $0.hash == blob.hash }
    }

    func thumbBlob(_ id: String, hash: String) -> Data? {
        guard let blob = thumbs[id]?.blob, blob.hash == hash else { return nil }
        return blob.data
    }

    /// Answers a pack request for the hash this cache publishes. An evicted
    /// blob is rebuilt when its key is still current; a hash that only an old
    /// key could rebuild is ignored (the device gets the new hash soon).
    mutating func requestPack(_ id: String, hash: String, currentKey: DeviceAssetKey?,
                              peer: String, deviceID: String) -> PackAnswer {
        guard let entry = packs[id], entry.hash == hash else { return .ignore }
        if let blob = packBlobs[id], blob.hash == hash {
            touch(id)
            return .send(blob.data)
        }
        guard let currentKey, entry.hashKey == currentKey else { return .ignore }
        let request = PendingRequest(peer: peer, deviceID: deviceID, hash: hash)
        var list = pending[id] ?? []
        if !list.contains(request), list.count < Self.maxPendingPerPet { list.append(request) }
        pending[id] = list
        return .wait
    }

    /// Forgets pets that are no longer installed.
    mutating func prune(keeping ids: Set<String>) {
        thumbs = thumbs.filter { ids.contains($0.key) }
        packs = packs.filter { ids.contains($0.key) }
        pending = pending.filter { ids.contains($0.key) }
        for id in lru where !ids.contains(id) { remove(id) }
    }

    private mutating func store(_ id: String, _ blob: DeviceBlob) {
        remove(id)
        packBlobs[id] = blob
        lru.append(id)
        packBytes += blob.data.count
        // Evict the least recently used, never the blob just stored.
        while packBytes > maxPackBytes, let oldest = lru.first, oldest != id { remove(oldest) }
    }

    private mutating func touch(_ id: String) {
        lru.removeAll { $0 == id }
        lru.append(id)
    }

    private mutating func remove(_ id: String) {
        guard let old = packBlobs.removeValue(forKey: id) else { return }
        packBytes -= old.data.count
        lru.removeAll { $0 == id }
    }
}
