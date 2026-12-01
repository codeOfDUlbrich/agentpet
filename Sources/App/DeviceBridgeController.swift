import Foundation
import Combine
import AgentPetCore

/// Mirrors the home pet to external desk devices on the local network (a
/// small round display, see `DeviceProtocol`). Off by default; while on, it
/// runs a `DeviceBridgeServer` and pushes the pet's state, care stats, pet
/// list and display settings whenever one of them changes.
///
/// Privacy: there is no pairing yet, so any device on the local network can
/// read what is pushed. Agent messages, session ids and titles are never sent;
/// project names only with `shareProjects` on.
///
/// Sprites (`DeviceSpriteExporter`, `DeviceAssetCache`): converted off the
/// main actor, one at a time. Every pet's thumbnail is converted up front;
/// packs only for the selected pet and for packs a device asks for, and only
/// while a device is connected. Pack blobs are kept in a byte-bounded LRU. A
/// pet's last good hashes stay in the pet list while a newer version
/// converts. A device asks for a blob with `request_asset` (a read, so served
/// before pairing) and gets it only for the hash the list carries.
///
/// Read-only: commands from a device (`select_pet`, `set_setting`, `pet_tap`)
/// are decoded and logged but NOT applied. There is no authentication between
/// host and device yet, so applying them would let any peer on the LAN change
/// the user's pet and settings. They get applied once devices are paired.
@MainActor
final class DeviceBridgeController: ObservableObject {
    static let shared = DeviceBridgeController()

    private static let enabledKey = "agentpet.device.enabled"
    private static let portKey = "agentpet.device.port"
    private static let shareProjectsKey = "agentpet.device.shareProjects"
    /// Coalesces bursts of changes (a session event touches several sources).
    private static let pushDelay: UInt64 = 100_000_000
    /// Hunger and "today" move with the clock even when nothing is fed.
    private static let clockRefresh: TimeInterval = 60
    /// Seconds before each listen retry after a failure; the last one repeats.
    private static let retryDelays: [TimeInterval] = [2, 5, 15, 30]

    @Published var enabled: Bool = UserDefaults.standard.bool(forKey: DeviceBridgeController.enabledKey) {
        didSet {
            guard enabled != oldValue else { return }
            UserDefaults.standard.set(enabled, forKey: Self.enabledKey)
            enabled ? start() : stop()
        }
    }
    /// Whether devices see project names next to the agents. Off by default.
    @Published var shareProjects: Bool = UserDefaults.standard.bool(forKey: DeviceBridgeController.shareProjectsKey) {
        didSet {
            UserDefaults.standard.set(shareProjects, forKey: Self.shareProjectsKey)
            if server != nil { schedulePush() }
        }
    }
    @Published private(set) var status = DeviceBridgeServer.Status(phase: .stopped, devices: 0)

    /// Device pet id → real pet id, for applying device commands once pairing exists (P3).
    private(set) var petIDsByDeviceID: [String: String] = [:]

    /// TCP port, `agentpet.device.port` when set to a valid port.
    var port: UInt16 {
        let saved = UserDefaults.standard.integer(forKey: Self.portKey)
        return (1...65535).contains(saved) ? UInt16(saved) : DeviceProtocol.defaultPort
    }

    private var server: DeviceBridgeServer?
    private var observers = Set<AnyCancellable>()
    private var homeState: PetWindowController.WindowState?
    private var pushScheduled = false
    private var retryAttempt = 0
    private var retryTask: Task<Void, Never>?

    private var assets = DeviceAssetCache()
    /// The one conversion running, if any, and its token (a stopped or
    /// replaced conversion's result is dropped).
    private var assetTask: Task<Void, Never>?
    private var assetToken = 0
    /// The keys the running conversion was started with (they hold the pack's
    /// image, so they stay on the main actor).
    private var assetJobKey: (thumb: DeviceAssetKey, pack: DeviceAssetKey)?

    /// Starts the bridge when it is enabled (called at launch and on the toggle).
    func start() {
        guard enabled, server == nil else { return }
        if observers.isEmpty { observe() }
        startServer()
    }

    func stop() {
        retryTask?.cancel()
        retryTask = nil
        retryAttempt = 0
        server?.stop()
        server = nil
        observers.removeAll()
        assetTask?.cancel()
        assetTask = nil
        assetJobKey = nil
        assetToken += 1
        assets = DeviceAssetCache()
        status = .init(phase: .stopped, devices: 0)
    }

    /// The home pet's final displayed state, from `PetController`'s window sync.
    func homeStateChanged(_ state: PetWindowController.WindowState) {
        homeState = state
        if server != nil { schedulePush() }
    }

    // MARK: - Private

    private func startServer() {
        retryTask?.cancel()
        retryTask = nil
        let server = DeviceBridgeServer(port: port)
        do {
            // Main-queue hops keep the status updates in order.
            try server.start(onStatus: { [weak server] status in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let server else { return }
                        DeviceBridgeController.shared.serverStatusChanged(status, from: server)
                    }
                }
            }, onMessage: { message, peer in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { DeviceBridgeController.shared.received(message, from: peer) }
                }
            })
        } catch {
            NSLog("[AgentPet] device bridge: cannot listen on port %d: %@", Int(port), "\(error)")
            status = .init(phase: .failed(error.localizedDescription), devices: 0)
            scheduleRetry()
            return
        }
        self.server = server
        schedulePush()
    }

    private func serverStatusChanged(_ newStatus: DeviceBridgeServer.Status, from source: DeviceBridgeServer) {
        guard source === server else { return }   // a stopped or replaced server
        let deviceArrived = status.devices == 0 && newStatus.devices > 0
        status = newStatus
        if deviceArrived { schedulePush() }   // packs are only converted while a device is connected
        switch newStatus.phase {
        case .listening:
            retryAttempt = 0
        case .failed(let reason):
            NSLog("[AgentPet] device bridge: listener failed: %@", reason)
            server?.stop()
            server = nil
            scheduleRetry()
        default:
            break
        }
    }

    private func scheduleRetry() {
        let delay = Self.retryDelays[min(retryAttempt, Self.retryDelays.count - 1)]
        retryAttempt += 1
        retryTask?.cancel()
        retryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, !Task.isCancelled, self.enabled, self.server == nil else { return }
            self.startServer()
        }
    }

    private func observe() {
        let pet = PetController.shared
        let store = ImagePetStore.shared
        let sound = SoundSettings.shared
        let changes: [AnyPublisher<Void, Never>] = [
            PetCareController.shared.$states.map { _ in }.eraseToAnyPublisher(),
            store.$packs.map { _ in }.eraseToAnyPublisher(),
            store.$nameOverrides.map { _ in }.eraseToAnyPublisher(),
            pet.$selectedPetID.map { _ in }.eraseToAnyPublisher(),
            pet.$showChat.map { _ in }.eraseToAnyPublisher(),
            pet.$animationsEnabled.map { _ in }.eraseToAnyPublisher(),
            pet.$animationFPS.map { _ in }.eraseToAnyPublisher(),
            sound.$waitingEnabled.map { _ in }.eraseToAnyPublisher(),
            sound.$doneEnabled.map { _ in }.eraseToAnyPublisher(),
            ProjectNameStore.shared.$names.map { _ in }.eraseToAnyPublisher(),
            PetBindingsStore.shared.objectWillChange.map { _ in }.eraseToAnyPublisher(),
            Timer.publish(every: Self.clockRefresh, on: .main, in: .common).autoconnect()
                .map { _ in }.eraseToAnyPublisher(),
        ]
        // @Published fires before the new value is stored; the delayed push reads it after.
        Publishers.MergeMany(changes)
            .sink { [weak self] in self?.schedulePush() }
            .store(in: &observers)
    }

    private func schedulePush() {
        guard !pushScheduled else { return }
        pushScheduled = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.pushDelay)
            guard let self else { return }
            self.pushScheduled = false
            self.push()
        }
    }

    /// Publishes every message; the server sends only the ones that changed.
    private func push() {
        guard let server else { return }
        let pet = PetController.shared
        let store = ImagePetStore.shared
        let home = homeState ?? PetWindowController.WindowState(
            petID: pet.selectedPetID, mood: pet.mood, sessions: [], count: 0, chatLine: pet.chatLine)
        let petID = home.petID ?? pet.selectedPetID
        // Every agent the app knows about is active, in all modes (the single
        // bubble keeps no session list, Split mode spreads them over windows).
        let sessions = pet.latestSessions.filter { $0.state != .idle && $0.state != .registered }
        let now = Date()

        petIDsByDeviceID = Dictionary(
            store.packs.map { (DeviceProtocol.devicePetID($0.id), $0.id) }, uniquingKeysWith: { first, _ in first })
        assets.prune(keeping: Set(store.packs.map(\.id)))
        server.publish(.pets, DeviceProtocol.encode(DeviceProtocol.pets(
            store.packs.map { pack in
                DevicePetsMessage.Item(id: pack.id, name: store.displayName(for: pack.id),
                                       assetHash: assets.packHash(pack.id), thumbHash: assets.thumbHash(pack.id))
            },
            selectedID: pet.selectedPetID)))
        server.publish(.settings, DeviceProtocol.encode(DeviceProtocol.settings(
            animationsEnabled: pet.animationsEnabled,
            animationFPS: pet.animationFPS,
            showChat: pet.showChat,
            // No global mute exists; both event sounds off is the closest thing.
            soundMuted: !SoundSettings.shared.waitingEnabled && !SoundSettings.shared.doneEnabled)))
        server.publish(.care, DeviceProtocol.encode(DeviceProtocol.care(
            PetCareController.shared.state(for: petID), now: now)))
        server.publish(.state, DeviceProtocol.encode(DeviceProtocol.state(
            petID: petID, mood: home.mood, displayedLine: home.chatLine, sessions: sessions,
            multiAgentBubble: BubbleSettings.shared.multiAgentBubbleEnabled,
            shareProjects: shareProjects, projectNames: ProjectNameStore.shared.names)))
        convertNextAssets()
    }

    // MARK: - Sprite assets

    /// The thumbnail and pack keys of a pack under the current bindings.
    private func assetKeys(_ pack: ImagePetPack) -> (thumb: DeviceAssetKey, pack: DeviceAssetKey)? {
        guard let source = pack.clips.first?.first else { return nil }
        let bindings = PetBindingsStore.shared
        let clips = DeviceAssets.moodOrder.map {
            bindings.clipIndex(packId: pack.id, clipCount: pack.clipCount, mood: $0)
        }
        return (DeviceAssetKey(source: source, clips: [clips[0]]), DeviceAssetKey(source: source, clips: clips))
    }

    /// Starts the next conversion `DeviceAssetCache.nextJob` picks, if none runs.
    private func convertNextAssets() {
        guard server != nil, assetTask == nil else { return }
        let packs = ImagePetStore.shared.packs
        var keys: [String: (thumb: DeviceAssetKey, pack: DeviceAssetKey)] = [:]
        for pack in packs { keys[pack.id] = assetKeys(pack) }
        guard let job = assets.nextJob(order: packs.map(\.id), keys: keys,
                                       selected: PetController.shared.selectedPetID,
                                       devicesConnected: status.devices > 0) else { return }
        let id: String
        switch job { case .thumb(let i), .pack(let i): id = i }
        guard let pack = ImagePetStore.shared.pack(id: id), let key = keys[id] else { return }
        let source = DeviceSpriteExporter.Clips(
            clips: pack.clips.map { $0.compactMap { $0.cgImage(forProposedRect: nil, context: nil, hints: nil) } })
        assetToken += 1
        assetJobKey = key
        let token = assetToken
        let idleClip = key.thumb.clips[0], moodClips = key.pack.clips
        assetTask = Task.detached(priority: .utility) {
            let blob: DeviceBlob?
            switch job {
            case .thumb: blob = DeviceSpriteExporter.thumb(source, idleClip: idleClip)
            case .pack: blob = DeviceSpriteExporter.pack(source, moodClips: moodClips)
            }
            guard !Task.isCancelled else { return }
            await MainActor.run {
                DeviceBridgeController.shared.assetConverted(job, blob: blob, token: token)
            }
        }
    }

    private func assetConverted(_ job: DeviceAssetCache.Job, blob: DeviceBlob?, token: Int) {
        guard token == assetToken, let key = assetJobKey else { return }
        assetTask = nil
        assetJobKey = nil
        switch job {
        case .thumb(let id):
            if blob == nil { NSLog("[AgentPet] device bridge: could not convert the thumbnail of %@", id) }
            assets.thumbConverted(id, key: key.thumb, blob: blob)
        case .pack(let id):
            if blob == nil { NSLog("[AgentPet] device bridge: could not convert the sprites of %@", id) }
            if let blob {
                for r in assets.packConverted(id, key: key.pack, blob: blob) {
                    server?.sendAsset(.pack, id: r.deviceID, hash: r.hash, blob: blob.data, to: r.peer)
                }
            } else {
                _ = assets.packConverted(id, key: key.pack, blob: nil)
            }
        }
        schedulePush()   // sends new hashes and starts the next conversion
    }

    /// Serves a blob when the device names a known pet and the hash the pet list carries.
    private func serveAsset(kind: DeviceAssets.Kind?, id: String?, hash: String?, to peer: String) {
        guard let kind, let id, let hash, let server,
              let petID = petIDsByDeviceID[id], let pack = ImagePetStore.shared.pack(id: petID) else { return }
        switch kind {
        case .thumb:
            if let blob = assets.thumbBlob(petID, hash: hash) {
                server.sendAsset(.thumb, id: id, hash: hash, blob: blob, to: peer)
            }
        case .pack:
            switch assets.requestPack(petID, hash: hash, currentKey: assetKeys(pack)?.pack, peer: peer, deviceID: id) {
            case .send(let blob): server.sendAsset(.pack, id: id, hash: hash, blob: blob, to: peer)
            case .wait: convertNextAssets()
            case .ignore: break   // stale: the device asks again after the next pet list
            }
        }
    }

    private func received(_ message: DeviceMessage, from peer: String) {
        switch message {
        case .hello(let proto, let deviceID):
            NSLog("[AgentPet] device bridge: %@ connected (device %@, protocol %@)",
                  peer, String((deviceID ?? "?").prefix(32)), proto.map(String.init) ?? "?")
        case .requestAsset(let kind, let id, let hash):
            serveAsset(kind: kind, id: id, hash: hash, to: peer)
        default:
            // Read-only until host/device authentication exists: any LAN peer can
            // connect, so a command is never applied, only logged (type only).
            NSLog("[AgentPet] device bridge: ignored %@ from %@ (device commands are read-only for now)",
                  message.typeName, peer)
        }
    }
}
