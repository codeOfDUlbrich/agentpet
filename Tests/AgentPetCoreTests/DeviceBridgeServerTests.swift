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

        var port: UInt16 { lock.withLock { _port } }
        var devices: Int { lock.withLock { _devices } }
        var messages: [DeviceMessage] { lock.withLock { _messages } }

        func status(_ s: DeviceBridgeServer.Status) {
            lock.withLock {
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
        XCTAssertNotEqual(rec.port, 0)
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

    /// The next text frame as a JSON object; fails instead of hanging after 3 s.
    private func receiveObject(_ task: URLSessionWebSocketTask) async throws -> [String: Any] {
        let frame = try await withThrowingTaskGroup(of: URLSessionWebSocketTask.Message.self) { group in
            group.addTask { try await task.receive() }
            group.addTask {
                try await Task.sleep(nanoseconds: 3_000_000_000)
                task.cancel(with: .goingAway, reason: nil)   // ends the pending receive
                throw ReceiveTimeout()
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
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
        try await task.send(.string(hello))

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
        try await task.send(.string(#"{"type":"pet_tap"}"#))          // before hello: dropped
        try await task.send(.string(hello))
        try await task.send(.string("not json"))
        try await task.send(.data(Data([1, 2, 3])))                    // binary: ignored
        try await task.send(.string(#"{"type":"select_pet","id":"owl"}"#))
        try await task.send(.string(#"{"type":"set_setting","key":"showChat","value":false}"#))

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
            _ = try await task.receive()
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

        try? await task.send(.string(hello))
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
        try await task.send(.string(hello))
        for _ in 0..<4 { _ = try await receiveObject(task) }
        await waitUntil { rec.devices == 1 }

        for _ in 0..<(DeviceBridgeServer.maxMessagesPerSecond + 10) {
            try? await task.send(.string(#"{"type":"pet_tap"}"#))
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
        try await task.send(.string(hello))
        for _ in 0..<4 { _ = try await receiveObject(task) }
        await waitUntil { rec.devices == 1 }

        let big = #"{"type":"pet_tap","pad":""# + String(repeating: "x", count: 8 * 1024) + #""}"#
        try? await task.send(.string(big))
        await waitUntil { rec.devices == 0 }
        XCTAssertEqual(rec.devices, 0)
        XCTAssertFalse(rec.messages.contains(.petTap))
    }

    func testRestartOnTheSamePortAtOnce() async throws {
        let (first, rec) = try await startServer()
        let port = rec.port
        publishSample(first)
        let task = connect(port)
        try await task.send(.string(hello))
        for _ in 0..<4 { _ = try await receiveObject(task) }
        first.stop()
        task.cancel(with: .goingAway, reason: nil)

        let (second, rec2) = try await startServer(port: port)
        defer { second.stop() }
        XCTAssertEqual(rec2.port, port)
    }

    func testSecondStartIsIgnored() async throws {
        let (server, rec) = try await startServer()
        defer { server.stop() }
        try server.start(onStatus: { _ in XCTFail("second start must not replace the callbacks") },
                         onMessage: { _, _ in })
        let task = connect(rec.port)
        defer { task.cancel(with: .goingAway, reason: nil) }
        try await task.send(.string(hello))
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
            try await task.send(.string(hello))
            for _ in 0..<4 { _ = try await receiveObject(task) }
        }
        await waitUntil { rec.devices == 2 }
        XCTAssertEqual(rec.devices, 2)

        a.cancel(with: .goingAway, reason: nil)
        await waitUntil { rec.devices == 1 }
        XCTAssertEqual(rec.devices, 1)
    }
}
