import XCTest
@testable import AgentPetCore

/// Runs the bridge on a free loopback port (no Bonjour) and talks to it with
/// URLSession's WebSocket client, the way the device does, or with raw TCP.
final class DeviceBridgeServerTests: XCTestCase {

    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _port: UInt16 = 0
        private var _devices = 0
        private var _messages: [DeviceMessage] = []
        private var _phases: [DeviceBridgeServer.Phase] = []

        var port: UInt16 { lock.withLock { _port } }
        var devices: Int { lock.withLock { _devices } }
        var messages: [DeviceMessage] { lock.withLock { _messages } }
        /// Every listener phase reported, for failure messages.
        var phases: [DeviceBridgeServer.Phase] { lock.withLock { _phases } }

        func status(_ s: DeviceBridgeServer.Status) {
            lock.withLock {
                _phases.append(s.phase)
                if case .listening(let p) = s.phase { _port = p }
                _devices = s.devices
            }
        }

        func message(_ m: DeviceMessage) { lock.withLock { _messages.append(m) } }
    }

    private let hello = #"{"type":"hello","proto":1,"deviceId":"test","caps":{"w":360,"h":360}}"#
    private var sessions: [URLSession] = []

    override func tearDown() {
        sessions.forEach { $0.finishTasksAndInvalidate() }
        sessions = []
        super.tearDown()
    }

    private func startServer(port: UInt16 = 0, helloTimeout: TimeInterval = 5) async throws
        -> (DeviceBridgeServer, Recorder) {
        let server = DeviceBridgeServer(port: port, advertise: false, helloTimeout: helloTimeout)
        let rec = Recorder()
        let listening = expectation(description: "listening")
        listening.assertForOverFulfill = false
        try server.start(onStatus: { s in
            rec.status(s)
            if case .listening = s.phase { listening.fulfill() }
        }, onMessage: { m, _ in rec.message(m) })
        await fulfillment(of: [listening], timeout: 3)
        XCTAssertNotEqual(rec.port, 0, "phases: \(rec.phases)")
        return (server, rec)
    }

    private func connect(_ port: UInt16) -> URLSessionWebSocketTask {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 3
        let session = URLSession(configuration: config)
        sessions.append(session)
        let task = session.webSocketTask(with: URL(string: "ws://127.0.0.1:\(port)\(DeviceProtocol.path)")!)
        task.resume()
        return task
    }

    /// A plain TCP connection that never starts the WebSocket upgrade.
    private func rawConnect(_ port: UInt16) throws -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        var timeout = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(rc, 0)
        return fd
    }

    /// Seconds until the server closes `fd` (EOF or reset); nil if it stays open past the 3 s read timeout.
    private func secondsUntilClosed(_ fd: Int32) -> TimeInterval? {
        let started = Date()
        var byte: UInt8 = 0
        let n = read(fd, &byte, 1)
        if n == 0 || (n < 0 && errno == ECONNRESET) { return Date().timeIntervalSince(started) }
        return nil
    }

    private struct ReceiveTimeout: Error {}

    /// Runs one send or receive on `task`; after 3 s it cancels the task (which
    /// ends the pending call) and throws, so a test fails instead of hanging.
    private func bounded<T: Sendable>(_ task: URLSessionWebSocketTask,
                                      _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(nanoseconds: 3_000_000_000)
                task.cancel(with: .goingAway, reason: nil)
                throw ReceiveTimeout()
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    private func send(_ task: URLSessionWebSocketTask, _ message: URLSessionWebSocketTask.Message) async throws {
        try await bounded(task) { try await task.send(message) }
    }

    /// The next text frame as a JSON object; fails instead of hanging after 3 s.
    private func receiveObject(_ task: URLSessionWebSocketTask) async throws -> [String: Any] {
        let frame = try await bounded(task) { try await task.receive() }
        guard case .string(let text) = frame else {
            XCTFail("expected a text frame")
            return [:]
        }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }

    private func waitUntil(_ condition: @escaping () -> Bool) async {
        for _ in 0..<100 where !condition() {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    private func publishSample(_ server: DeviceBridgeServer, chatLine: String = "On it!") {
        server.publish(.state, DeviceProtocol.encode(DeviceProtocol.state(
            petID: "fox", mood: .working, displayedLine: chatLine, sessions: [],
            multiAgentBubble: false, shareProjects: false)))
        server.publish(.care, DeviceProtocol.encode(DeviceProtocol.care(PetCareState(), now: Date())))
        server.publish(.pets, DeviceProtocol.encode(
            DeviceProtocol.pets([.init(id: "fox", name: "Fox")], selectedID: "fox")))
        server.publish(.settings, DeviceProtocol.encode(
            DeviceProtocol.settings(animationsEnabled: true, animationFPS: 8, showChat: true, soundMuted: false)))
    }

    func testHelloGetsFullSetThenOnlyChanges() async throws {
        let (server, rec) = try await startServer()
        defer { server.stop() }
        publishSample(server)

        let task = connect(rec.port)
        defer { task.cancel(with: .goingAway, reason: nil) }
        try await send(task, .string(hello))

        var types: [String] = []
        for _ in 0..<4 { types.append(try await receiveObject(task)["type"] as? String ?? "?") }
        XCTAssertEqual(types, ["pets", "settings", "care", "state"])
        await waitUntil { rec.devices == 1 }
        XCTAssertEqual(rec.devices, 1)
        XCTAssertEqual(rec.messages, [.hello(proto: 1, deviceID: "test")])

        // Republishing identical bytes sends nothing; the next frame is the real change.
        publishSample(server)
        publishSample(server, chatLine: "Almost there…")
        let next = try await receiveObject(task)
        XCTAssertEqual(next["type"] as? String, "state")
        XCTAssertEqual(next["chatLine"] as? String, "Almost there…")
    }

    func testCommandsAreDecodedAndGarbageIgnored() async throws {
        let (server, rec) = try await startServer()
        defer { server.stop() }

        let task = connect(rec.port)
        defer { task.cancel(with: .goingAway, reason: nil) }
        try await send(task, .string(#"{"type":"pet_tap"}"#))          // before hello: dropped
        try await send(task, .string(hello))
        try await send(task, .string("not json"))
        try await send(task, .data(Data([1, 2, 3])))                    // binary: ignored
        try await send(task, .string(#"{"type":"select_pet","id":"owl"}"#))
        try await send(task, .string(#"{"type":"set_setting","key":"showChat","value":false}"#))

        await waitUntil { rec.messages.count >= 3 }
        XCTAssertEqual(rec.messages, [
            .hello(proto: 1, deviceID: "test"),
            .selectPet(id: "owl"),
            .setSetting(key: "showChat", value: .bool(false)),
        ])
    }

    func testDeviceWithoutHelloIsDisconnected() async throws {
        let (server, rec) = try await startServer(helloTimeout: 0.3)
        defer { server.stop() }
        publishSample(server)

        let task = connect(rec.port)
        defer { task.cancel(with: .goingAway, reason: nil) }
        let started = Date()
        do {
            _ = try await receiveFrame(task)
            XCTFail("a silent client must get nothing and be closed")
        } catch {
            XCTAssertLessThan(Date().timeIntervalSince(started), 2, "closed by the server, not the client timeout")
        }
        XCTAssertEqual(rec.devices, 0)
        XCTAssertEqual(rec.messages, [])
    }

    func testRawTCPWithoutUpgradeIsClosedAfterTheTimeout() async throws {
        let (server, rec) = try await startServer(helloTimeout: 0.3)
        defer { server.stop() }

        let fd = try rawConnect(rec.port)
        defer { close(fd) }
        let seconds = try XCTUnwrap(secondsUntilClosed(fd), "a peer that never upgrades must be closed")
        XCTAssertLessThan(seconds, 2)
    }

    func testConnectionsBeyondThePerHostCapAreRefused() async throws {
        let (server, rec) = try await startServer()
        defer { server.stop() }

        let held = try (0..<DeviceBridgeServer.maxClientsPerHost).map { _ in try rawConnect(rec.port) }
        defer { held.forEach { close($0) } }
        try? await Task.sleep(nanoseconds: 200_000_000)   // let the server accept them

        let extra = try rawConnect(rec.port)
        defer { close(extra) }
        let seconds = try XCTUnwrap(secondsUntilClosed(extra), "a connection over the per-host cap must be closed")
        XCTAssertLessThan(seconds, 1, "refused at once, not after the hello timeout")
    }

    func testBrowserUpgradeWithOriginIsRejected() async throws {
        let (server, rec) = try await startServer()
        defer { server.stop() }
        publishSample(server)

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 3
        let session = URLSession(configuration: config)
        sessions.append(session)
        var request = URLRequest(url: URL(string: "ws://127.0.0.1:\(rec.port)\(DeviceProtocol.path)")!)
        request.setValue("https://evil.example", forHTTPHeaderField: "Origin")
        let task = session.webSocketTask(with: request)
        task.resume()
        defer { task.cancel(with: .goingAway, reason: nil) }

        try? await send(task, .string(hello))
        do {
            _ = try await receiveObject(task)
            XCTFail("a connection with an Origin header must get no state")
        } catch {}
        XCTAssertEqual(rec.devices, 0)
        XCTAssertEqual(rec.messages, [])
    }

    func testFloodingDeviceIsDisconnected() async throws {
        let (server, rec) = try await startServer()
        defer { server.stop() }
        publishSample(server)

        let task = connect(rec.port)
        defer { task.cancel(with: .goingAway, reason: nil) }
        try await send(task, .string(hello))
        for _ in 0..<4 { _ = try await receiveObject(task) }
        await waitUntil { rec.devices == 1 }

        // Queue the whole burst at once instead of awaiting each send: the sends
        // after the server closes the connection may never complete, and the
        // burst must land within one rate window, not one send round trip apart.
        for _ in 0..<(DeviceBridgeServer.maxMessagesPerSecond + 10) {
            task.send(.string(#"{"type":"pet_tap"}"#)) { _ in }
        }
        await waitUntil { rec.devices == 0 }
        XCTAssertEqual(rec.devices, 0)
        XCTAssertLessThanOrEqual(rec.messages.filter { $0 == .petTap }.count, DeviceBridgeServer.maxMessagesPerSecond)
    }

    func testOversizedMessageClosesTheConnection() async throws {
        let (server, rec) = try await startServer()
        defer { server.stop() }
        publishSample(server)

        let task = connect(rec.port)
        defer { task.cancel(with: .goingAway, reason: nil) }
        try await send(task, .string(hello))
        for _ in 0..<4 { _ = try await receiveObject(task) }
        await waitUntil { rec.devices == 1 }

        let big = #"{"type":"pet_tap","pad":""# + String(repeating: "x", count: 8 * 1024) + #""}"#
        try? await send(task, .string(big))
        await waitUntil { rec.devices == 0 }
        XCTAssertEqual(rec.devices, 0)
        XCTAssertFalse(rec.messages.contains(.petTap))
    }

    func testRestartOnTheSamePortAtOnce() async throws {
        let (first, rec) = try await startServer()
        let port = rec.port
        publishSample(first)
        let task = connect(port)
        try await send(task, .string(hello))
        for _ in 0..<4 { _ = try await receiveObject(task) }
        first.stop()
        task.cancel(with: .goingAway, reason: nil)

        // `stop()` returns before the old listener's socket is closed (NWListener
        // cancels asynchronously), so binding again at once can fail with
        // EADDRINUSE now and then (about 1 in 150 in a stress loop; never after a
        // 100 ms pause, so it is not TIME_WAIT). The controller then retries after
        // `retryDelays[0]` (2 s). The contract: listening on the same port at
        // once, or failing and listening on the first retry.
        let second = DeviceBridgeServer(port: port, advertise: false)
        let rec2 = Recorder()
        let settled = expectation(description: "listening or failed")
        settled.assertForOverFulfill = false
        try second.start(onStatus: { s in
            rec2.status(s)
            switch s.phase {
            case .listening, .failed: settled.fulfill()
            default: break
            }
        }, onMessage: { _, _ in })
        await fulfillment(of: [settled], timeout: 3)
        if rec2.port == port {
            second.stop()
            return
        }
        guard case .failed? = rec2.phases.last else {
            return XCTFail("neither listening nor failed: \(rec2.phases)")
        }
        second.stop()
        try await Task.sleep(nanoseconds: 200_000_000)   // a shorter stand-in for the 2 s retry
        let (retry, rec3) = try await startServer(port: port)
        defer { retry.stop() }
        XCTAssertEqual(rec3.port, port, "phases: \(rec3.phases)")
    }

    func testSecondStartIsIgnored() async throws {
        let (server, rec) = try await startServer()
        defer { server.stop() }
        try server.start(onStatus: { _ in XCTFail("second start must not replace the callbacks") },
                         onMessage: { _, _ in })
        let task = connect(rec.port)
        defer { task.cancel(with: .goingAway, reason: nil) }
        try await send(task, .string(hello))
        await waitUntil { rec.devices == 1 }
        XCTAssertEqual(rec.devices, 1)
    }

    func testSeveralDevicesEachGetTheFullSet() async throws {
        let (server, rec) = try await startServer()
        defer { server.stop() }
        publishSample(server)

        let a = connect(rec.port), b = connect(rec.port)
        defer { a.cancel(with: .goingAway, reason: nil); b.cancel(with: .goingAway, reason: nil) }
        for task in [a, b] {
            try await send(task, .string(hello))
            for _ in 0..<4 { _ = try await receiveObject(task) }
        }
        await waitUntil { rec.devices == 2 }
        XCTAssertEqual(rec.devices, 2)

        a.cancel(with: .goingAway, reason: nil)
        await waitUntil { rec.devices == 1 }
        XCTAssertEqual(rec.devices, 1)
    }

    // MARK: - Assets

    private let petID = "p0123456789abcdef"

    /// A server that answers `request_asset` like the controller: only for
    /// `petID` and a known blob's hash (`pack`, or any of `otherPacks`).
    private func startAssetServer(pack: Data, thumb: Data, otherPacks: [Data] = []) async throws
        -> (DeviceBridgeServer, Recorder) {
        let server = DeviceBridgeServer(port: 0, advertise: false)
        let rec = Recorder()
        let listening = expectation(description: "listening")
        listening.assertForOverFulfill = false
        let petID = self.petID
        try server.start(onStatus: { s in
            rec.status(s)
            if case .listening = s.phase { listening.fulfill() }
        }, onMessage: { [weak server] m, peer in
            rec.message(m)
            guard case .requestAsset(let kind?, let id?, let hash?) = m, id == petID else { return }
            let candidates = kind == .pack ? [pack] + otherPacks : [thumb]
            guard let blob = candidates.first(where: { DeviceAssets.hash($0) == hash }) else { return }
            server?.sendAsset(kind, id: id, hash: hash, blob: blob, to: peer)
        })
        await fulfillment(of: [listening], timeout: 3)
        return (server, rec)
    }

    private func request(_ kind: String, id: String, hash: String) -> URLSessionWebSocketTask.Message {
        .string(#"{"type":"request_asset","kind":"\#(kind)","id":"\#(id)","hash":"\#(hash)"}"#)
    }

    /// The next frame; fails instead of hanging after 3 s.
    private func receiveFrame(_ task: URLSessionWebSocketTask) async throws -> URLSessionWebSocketTask.Message {
        try await bounded(task) { try await task.receive() }
    }

    private struct Chunk {
        var kind: UInt8, total: Int, offset: Int, hash: String, id: String, payload: Data

        init(_ data: Data) throws {
            let b = [UInt8](data)
            XCTAssertGreaterThanOrEqual(b.count, 29)
            XCTAssertLessThanOrEqual(b.count, DeviceAssets.maxChunkBytes)
            XCTAssertEqual(Array(b[0..<3]), [0x41, 0x50, 1])
            func u32(_ o: Int) -> Int { Int(b[o]) | Int(b[o + 1]) << 8 | Int(b[o + 2]) << 16 | Int(b[o + 3]) << 24 }
            kind = b[3]
            total = u32(4)
            offset = u32(8)
            hash = String(decoding: b[12..<28], as: UTF8.self)
            let idLen = Int(b[28])
            id = String(decoding: b[29..<29 + idLen], as: UTF8.self)
            payload = Data(b[(29 + idLen)...])
        }
    }

    private func greet(_ port: UInt16) async throws -> URLSessionWebSocketTask {
        let task = connect(port)
        try await send(task, .string(hello))
        return task
    }

    func testRequestedPackArrivesInChunksThatReassemble() async throws {
        let pack = Data((0..<100_000).map { UInt8(truncatingIfNeeded: $0 &* 2_654_435_761 >> 13) })
        let (server, rec) = try await startAssetServer(pack: pack, thumb: Data([1]))
        defer { server.stop() }
        let task = try await greet(rec.port)
        defer { task.cancel(with: .goingAway, reason: nil) }
        try await send(task, request("pack", id: petID, hash: DeviceAssets.hash(pack)))

        var blob = Data()
        while true {
            guard case .data(let data) = try await receiveFrame(task) else { return XCTFail("expected binary") }
            let c = try Chunk(data)
            XCTAssertEqual(c.kind, 1)
            XCTAssertEqual(c.id, petID)
            XCTAssertEqual(c.hash, DeviceAssets.hash(pack))
            XCTAssertEqual(c.total, pack.count)
            XCTAssertEqual(c.offset, blob.count)
            blob.append(c.payload)
            if c.offset + c.payload.count == c.total { break }
        }
        XCTAssertEqual(blob, pack)
    }

    func testStatePublishedMidTransferArrivesBeforeItEnds() async throws {
        let pack = Data((0..<DeviceAssets.maxPackBytes).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let (server, rec) = try await startAssetServer(pack: pack, thumb: Data([1]))
        defer { server.stop() }
        let task = try await greet(rec.port)
        defer { task.cancel(with: .goingAway, reason: nil) }
        try await send(task, request("pack", id: petID, hash: DeviceAssets.hash(pack)))

        var blob = Data()
        var stateAtChunk: Int?
        var chunks = 0
        while true {
            switch try await receiveFrame(task) {
            case .data(let data):
                let c = try Chunk(data)
                XCTAssertEqual(c.offset, blob.count)
                blob.append(c.payload)
                chunks += 1
                if chunks == 1 { publishSample(server) }
                if c.offset + c.payload.count == c.total {
                    XCTAssertNotNil(stateAtChunk, "the state came before the transfer ended")
                    XCTAssertEqual(blob, pack)
                    return
                }
            case .string(let text):
                stateAtChunk = stateAtChunk ?? chunks
                XCTAssertNotNil(text.range(of: "\"type\""))
            @unknown default:
                return XCTFail("unexpected frame")
            }
        }
    }

    func testUnknownStaleAndDuplicateRequestsAreIgnored() async throws {
        let thumb = Data(repeating: 7, count: 20_000)
        let (server, rec) = try await startAssetServer(pack: Data([1, 2, 3]), thumb: thumb)
        defer { server.stop() }
        let task = try await greet(rec.port)
        defer { task.cancel(with: .goingAway, reason: nil) }
        let hash = DeviceAssets.hash(thumb)
        try await send(task, request("thumb", id: "p0000000000000000", hash: hash))   // unknown pet
        try await send(task, request("thumb", id: petID, hash: "0000000000000000"))   // stale hash
        try await send(task, request("sheet", id: petID, hash: hash))                 // unknown kind
        try await send(task, request("thumb", id: petID, hash: hash))
        try await send(task, request("thumb", id: petID, hash: hash))                 // duplicate
        await waitUntil { rec.messages.count >= 6 }

        var blob = Data()
        while blob.count < thumb.count {
            guard case .data(let data) = try await receiveFrame(task) else { return XCTFail("expected binary") }
            let c = try Chunk(data)
            XCTAssertEqual(c.kind, 2)
            XCTAssertEqual(c.offset, blob.count)
            blob.append(c.payload)
        }
        XCTAssertEqual(blob, thumb)
        // Nothing else was queued: the next frame is a state change.
        publishSample(server)
        guard case .string = try await receiveFrame(task) else { return XCTFail("a second transfer was sent") }
    }

    func testAssetsBeforeHelloAreNotServed() async throws {
        let thumb = Data(repeating: 7, count: 100)
        let (server, rec) = try await startAssetServer(pack: Data([1]), thumb: thumb)
        defer { server.stop() }
        let task = connect(rec.port)
        defer { task.cancel(with: .goingAway, reason: nil) }
        try await send(task, request("thumb", id: petID, hash: DeviceAssets.hash(thumb)))
        try await send(task, .string(hello))
        publishSample(server)
        guard case .string = try await receiveFrame(task) else { return XCTFail("served before hello") }
        XCTAssertEqual(rec.messages, [.hello(proto: 1, deviceID: "test")])
    }

    func testNewPackRequestReplacesTheRunningPackTransfer() async throws {
        let old = Data((0..<DeviceAssets.maxPackBytes).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let new = Data((0..<50_000).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        let (server, rec) = try await startAssetServer(pack: old, thumb: Data([1]), otherPacks: [new])
        defer { server.stop() }
        let task = try await greet(rec.port)
        defer { task.cancel(with: .goingAway, reason: nil) }
        try await send(task, request("pack", id: petID, hash: DeviceAssets.hash(old)))
        guard case .data(let first) = try await receiveFrame(task) else { return XCTFail("expected binary") }
        XCTAssertEqual(try Chunk(first).hash, DeviceAssets.hash(old))

        // The user picked another pet: the device asks for its pack.
        try await send(task, request("pack", id: petID, hash: DeviceAssets.hash(new)))
        var blob = Data()
        var oldChunks = 0
        while true {
            guard case .data(let data) = try await receiveFrame(task) else { return XCTFail("expected binary") }
            let c = try Chunk(data)
            if c.hash == DeviceAssets.hash(old) {
                oldChunks += 1
                XCTAssertEqual(blob.count, 0, "no old chunk after the new pack started")
                XCTAssertLessThan(c.offset + c.payload.count, old.count, "the old pack never finishes")
                continue
            }
            XCTAssertEqual(c.offset, blob.count, "the new pack starts at offset 0 and runs in order")
            blob.append(c.payload)
            if c.offset + c.payload.count == c.total { break }
        }
        XCTAssertEqual(blob, new)
        XCTAssertLessThan(oldChunks, old.count / DeviceAssets.maxChunkBytes, "the old transfer stopped early")
        // Nothing of the old pack is left queued.
        publishSample(server)
        guard case .string = try await receiveFrame(task) else { return XCTFail("the old pack resumed") }
    }
}
