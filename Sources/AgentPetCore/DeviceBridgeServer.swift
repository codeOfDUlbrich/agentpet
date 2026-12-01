import Foundation
import Network

/// WebSocket server for external desk devices (see `DeviceProtocol`).
///
/// Listens on all interfaces, advertises `_agentpet._tcp` over Bonjour, and
/// accepts up to `maxClients` devices. A connection must finish the WebSocket
/// upgrade and say `hello` within `helloTimeout` (5 s) of being accepted, or it
/// is closed; it then gets the latest full set and every later change. The
/// host side only `publish`es messages; the server keeps the latest of each
/// kind and passes it on only when its bytes changed. Per device, at most one
/// send is in flight and only the newest message of each kind waits behind it,
/// so a slow device never builds a backlog; one whose sends stall for
/// `sendStallTimeout` is closed. A device that sends more than
/// `maxMessagesPerSecond` messages is closed too.
///
/// Sprite assets (`sendAsset`) go out as binary chunks through the same
/// single-send pipe: one transfer per device at a time, and pending JSON
/// messages are sent before the next chunk, so state is never held up by more
/// than one chunk. Per device at most one pack and `maxQueuedThumbs` thumbnails
/// wait; duplicates are dropped, and a device that goes away drops its transfers.
///
/// The request path is not checked: Network.framework's WebSocket server
/// protocol does not expose the HTTP request line (its client-request handler
/// sees only subprotocols and headers), so a device may connect on any path.
/// The device firmware always uses `DeviceProtocol.path`.
///
/// All state lives on one serial queue; the callbacks run on that queue.
public final class DeviceBridgeServer: @unchecked Sendable {
    public enum Phase: Equatable, Sendable {
        case stopped
        case starting
        case listening(port: UInt16)
        /// Not listening yet, e.g. no network; the listener keeps trying.
        case waiting(String)
        /// The listener gave up (e.g. port in use); start a new server to retry.
        case failed(String)
    }

    public struct Status: Equatable, Sendable {
        public var phase: Phase
        /// Devices that said `hello` and receive updates.
        public var devices: Int

        public init(phase: Phase, devices: Int) {
            self.phase = phase
            self.devices = devices
        }
    }

    /// Device messages are tiny commands; anything larger is refused by the framer.
    static let maxMessageSize = 4 * 1024
    static let maxClients = 8
    /// One LAN host cannot take every slot (a device needs one; two allows a reconnect overlap).
    static let maxClientsPerHost = 2
    static let maxMessagesPerSecond = 20
    static let maxQueuedThumbs = 12

    /// One blob on its way to a device, sent chunk by chunk.
    private struct AssetTransfer {
        let kind: DeviceAssets.Kind
        let idBytes: [UInt8]
        let hashBytes: [UInt8]
        let blob: Data
        var offset = 0

        func same(as other: AssetTransfer) -> Bool {
            kind == other.kind && idBytes == other.idBytes && hashBytes == other.hashBytes
        }
    }

    /// Only touched on `queue`, like the server itself.
    private final class Client: @unchecked Sendable {
        let connection: NWConnection
        var greeted = false
        var helloTimer: DispatchWorkItem?
        /// The newest unsent message of each kind.
        var pending: [DeviceProtocol.HostKind: Data] = [:]
        var sending = false
        var transfer: AssetTransfer?
        var queuedPack: AssetTransfer?
        var queuedThumbs: [AssetTransfer] = []
        var stallTimer: DispatchWorkItem?
        var rateWindowStart: TimeInterval = 0
        var rateWindowCount = 0

        init(connection: NWConnection) { self.connection = connection }

        var peer: String { "\(connection.endpoint)" }
        var host: String? { Self.host(of: connection.endpoint) }

        static func host(of endpoint: NWEndpoint) -> String? {
            if case .hostPort(let host, _) = endpoint { return "\(host)" }
            return nil
        }
    }

    private let port: UInt16
    private let advertise: Bool
    private let helloTimeout: TimeInterval
    private let sendStallTimeout: TimeInterval
    private let queue = DispatchQueue(label: "agentpet.device.bridge")
    private var listener: NWListener?
    private var clients: [ObjectIdentifier: Client] = [:]
    private var latest: [DeviceProtocol.HostKind: Data] = [:]
    private var onStatus: (@Sendable (Status) -> Void)?
    private var onMessage: (@Sendable (DeviceMessage, String) -> Void)?
    private var phase: Phase = .stopped

    /// `port` 0 picks a free port (tests); `advertise` controls Bonjour.
    public init(
        port: UInt16 = DeviceProtocol.defaultPort, advertise: Bool = true,
        helloTimeout: TimeInterval = 5, sendStallTimeout: TimeInterval = 10
    ) {
        self.port = port
        self.advertise = advertise
        self.helloTimeout = helloTimeout
        self.sendStallTimeout = sendStallTimeout
    }

    deinit {
        listener?.cancel()
        for client in clients.values { client.connection.cancel() }
    }

    /// Starts listening; a second call while running does nothing. `onStatus`
    /// reports the listener phase and the device count; `onMessage` gets every
    /// decoded device message with its peer.
    public func start(
        onStatus: @escaping @Sendable (Status) -> Void,
        onMessage: @escaping @Sendable (DeviceMessage, String) -> Void
    ) throws {
        guard queue.sync(execute: { self.listener == nil }) else { return }

        let tcp = NWProtocolTCP.Options()
        // Notice a device that lost power instead of keeping it forever.
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 30
        let params = NWParameters(tls: nil, tcp: tcp)
        // Rebind the port at once after a stop, even with old connections in TIME_WAIT.
        params.allowLocalEndpointReuse = true
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        ws.maximumMessageSize = Self.maxMessageSize
        // Browsers always send Origin on a WebSocket upgrade; devices (ESP-IDF
        // transport_ws) never do. Refusing it stops any web page the user visits
        // from opening ws://<this Mac>:47629 and reading the pet state.
        ws.setClientRequestHandler(queue) { _, headers in
            let fromBrowser = headers.contains { $0.name.caseInsensitiveCompare("Origin") == .orderedSame }
            if fromBrowser { NSLog("[AgentPet] device bridge: refused a browser connection (Origin header)") }
            return NWProtocolWebSocket.Response(status: fromBrowser ? .reject : .accept, subprotocol: nil)
        }
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)

        let endpointPort = port == 0 ? NWEndpoint.Port.any : NWEndpoint.Port(rawValue: port) ?? .any
        let listener = try NWListener(using: params, on: endpointPort)
        if advertise {
            listener.service = NWListener.Service(
                name: nil, type: DeviceProtocol.serviceType, domain: nil,
                txtRecord: NWTXTRecord(["proto": "\(DeviceProtocol.version)", "path": DeviceProtocol.path]))
        }
        // Events from a listener that was stopped or replaced are ignored.
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener, listener === self.listener else { return }
            self.listenerChanged(state)
        }
        listener.newConnectionHandler = { [weak self, weak listener] connection in
            guard let self, let listener, listener === self.listener else {
                connection.cancel()
                return
            }
            self.accept(connection)
        }

        queue.sync {
            self.onStatus = onStatus
            self.onMessage = onMessage
            self.listener = listener
            self.phase = .starting
            self.reportStatus()
        }
        listener.start(queue: queue)
    }

    public func stop() {
        queue.sync {
            listener?.cancel()
            listener = nil
            for client in Array(clients.values) { drop(client) }
            phase = .stopped
            reportStatus()
            onStatus = nil
            onMessage = nil
        }
    }

    /// Sets the latest message of a kind and sends it to every greeted device,
    /// unless it is byte-for-byte what they already have.
    public func publish(_ kind: DeviceProtocol.HostKind, _ data: Data) {
        queue.async {
            guard self.latest[kind] != data else { return }
            self.latest[kind] = data
            for client in self.clients.values where client.greeted { self.enqueue(kind, data, to: client) }
        }
    }

    /// Queues a blob for the greeted device at `peer` (as passed to `onMessage`).
    /// Ignored when that device is gone, the same blob is already sent or
    /// queued, the id is empty or over `DeviceAssets.maxIDBytes`, or the hash is
    /// not 16 ASCII characters. A new pack replaces a queued one, and a running
    /// pack transfer too: that one stops and the new pack starts at offset 0
    /// (the device drops the old one when it sees the new offset-0 chunk).
    /// Thumbnails past `maxQueuedThumbs` are dropped (the device asks again).
    public func sendAsset(_ kind: DeviceAssets.Kind, id: String, hash: String, blob: Data, to peer: String) {
        let idBytes = Array(id.utf8), hashBytes = Array(hash.utf8)
        guard !blob.isEmpty, !idBytes.isEmpty, idBytes.count <= DeviceAssets.maxIDBytes, hashBytes.count == 16
        else { return }
        let job = AssetTransfer(kind: kind, idBytes: idBytes, hashBytes: hashBytes, blob: blob)
        queue.async {
            guard let client = self.clients.values.first(where: { $0.greeted && $0.peer == peer }) else { return }
            let busy = [client.transfer, client.queuedPack].compactMap { $0 } + client.queuedThumbs
            guard !busy.contains(where: { $0.same(as: job) }) else { return }
            switch kind {
            case .pack:
                if client.transfer?.kind == .pack {
                    client.transfer = job   // the next chunk is the new pack's offset 0
                    client.queuedPack = nil
                } else {
                    client.queuedPack = job
                }
            case .thumb:
                guard client.queuedThumbs.count < Self.maxQueuedThumbs else { return }
                client.queuedThumbs.append(job)
            }
            self.pump(client)
        }
    }

    // MARK: - Queue-confined

    private func listenerChanged(_ state: NWListener.State) {
        switch state {
        case .ready:
            phase = .listening(port: listener?.port?.rawValue ?? port)
        case .waiting(let error):
            phase = .waiting(error.localizedDescription)
        case .failed(let error):
            phase = .failed(error.localizedDescription)
            listener?.cancel()
        default:
            return
        }
        reportStatus()
    }

    private func accept(_ connection: NWConnection) {
        guard clients.count < Self.maxClients else {
            NSLog("[AgentPet] device bridge: %d devices connected already, refusing %@",
                  Self.maxClients, "\(connection.endpoint)")
            connection.cancel()
            return
        }
        if let host = Client.host(of: connection.endpoint),
           clients.values.filter({ $0.host == host }).count >= Self.maxClientsPerHost {
            NSLog("[AgentPet] device bridge: %@ already has %d connections, refusing",
                  host, Self.maxClientsPerHost)
            connection.cancel()
            return
        }
        let client = Client(connection: connection)
        clients[ObjectIdentifier(client)] = client
        // Armed before the connection starts, so it covers the TCP setup, the
        // WebSocket upgrade and the hello: a peer that never upgrades is closed too.
        armHelloTimer(client)
        connection.stateUpdateHandler = { [weak self, weak client] state in
            guard let self, let client else { return }
            switch state {
            case .ready:
                self.receive(client)
            case .failed, .cancelled, .waiting:
                self.drop(client)
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func armHelloTimer(_ client: Client) {
        let timer = DispatchWorkItem { [weak self, weak client] in
            guard let self, let client, !client.greeted else { return }
            NSLog("[AgentPet] device bridge: %@ sent no hello within %.0f s, closing", client.peer, self.helloTimeout)
            self.drop(client)
        }
        client.helloTimer = timer
        queue.asyncAfter(deadline: .now() + helloTimeout, execute: timer)
    }

    private func receive(_ client: Client) {
        client.connection.receiveMessage { [weak self, weak client] content, context, _, error in
            guard let self, let client, self.clients[ObjectIdentifier(client)] != nil else { return }
            let meta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition)
                as? NWProtocolWebSocket.Metadata
            guard error == nil, let meta, meta.opcode != .close else {
                self.drop(client)
                return
            }
            if meta.opcode == .text || meta.opcode == .binary {
                guard self.withinRate(client) else {
                    NSLog("[AgentPet] device bridge: %@ sent more than %d messages per second, closing",
                          client.peer, Self.maxMessagesPerSecond)
                    self.drop(client)
                    return
                }
                if meta.opcode == .text, let content { self.handle(content, from: client) }
            }
            self.receive(client)
        }
    }

    private func withinRate(_ client: Client) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        if now - client.rateWindowStart >= 1 {
            client.rateWindowStart = now
            client.rateWindowCount = 0
        }
        client.rateWindowCount += 1
        return client.rateWindowCount <= Self.maxMessagesPerSecond
    }

    private func handle(_ data: Data, from client: Client) {
        guard let message = DeviceMessage.decode(data) else {
            NSLog("[AgentPet] device bridge: %@ sent a message that is not a protocol object; ignored", client.peer)
            return
        }
        if case .hello = message {
            if !client.greeted {
                client.greeted = true
                client.helloTimer?.cancel()
                client.helloTimer = nil
                client.pending = latest   // the full set; `pump` sends it in protocol order
                pump(client)
                reportStatus()
            }
        } else if !client.greeted {
            return   // commands before hello are not from a device that follows the protocol
        }
        onMessage?(message, client.peer)
    }

    private func enqueue(_ kind: DeviceProtocol.HostKind, _ data: Data, to client: Client) {
        client.pending[kind] = data
        pump(client)
    }

    /// Sends the next pending message (in full-set order) once the previous one
    /// is done; with none pending, the next asset chunk.
    private func pump(_ client: Client) {
        guard !client.sending else { return }
        if let kind = DeviceProtocol.HostKind.allCases.first(where: { client.pending[$0] != nil }),
           let data = client.pending.removeValue(forKey: kind) {
            send(data, opcode: .text, to: client)
        } else if let chunk = nextChunk(client) {
            send(chunk, opcode: .binary, to: client)
        }
    }

    /// The next chunk of the current transfer, starting the next queued one
    /// (the pack first) when none is running.
    private func nextChunk(_ client: Client) -> Data? {
        if client.transfer == nil {
            if let pack = client.queuedPack {
                client.transfer = pack
                client.queuedPack = nil
            } else if !client.queuedThumbs.isEmpty {
                client.transfer = client.queuedThumbs.removeFirst()
            }
        }
        guard var t = client.transfer else { return nil }
        let payload = DeviceAssets.chunkPayloadSize(idLength: t.idBytes.count)
        let chunk = DeviceAssets.chunk(kind: t.kind, idBytes: t.idBytes, hashBytes: t.hashBytes,
                                       blob: t.blob, offset: t.offset, payload: payload)
        t.offset += payload
        client.transfer = t.offset < t.blob.count ? t : nil
        return chunk
    }

    private func send(_ data: Data, opcode: NWProtocolWebSocket.Opcode, to client: Client) {
        client.sending = true
        let stall = DispatchWorkItem { [weak self, weak client] in
            guard let self, let client, client.sending else { return }
            NSLog("[AgentPet] device bridge: sends to %@ stalled for %.0f s, closing", client.peer, self.sendStallTimeout)
            self.drop(client)
        }
        client.stallTimer = stall
        queue.asyncAfter(deadline: .now() + sendStallTimeout, execute: stall)

        let meta = NWProtocolWebSocket.Metadata(opcode: opcode)
        let context = NWConnection.ContentContext(identifier: "device", metadata: [meta])
        client.connection.send(content: data, contentContext: context, isComplete: true,
                               completion: .contentProcessed { [weak self, weak client] error in
            guard let self, let client else { return }
            client.stallTimer?.cancel()
            client.stallTimer = nil
            client.sending = false
            if error != nil {
                self.drop(client)
            } else {
                self.pump(client)
            }
        })
    }

    private func drop(_ client: Client) {
        client.helloTimer?.cancel()
        client.stallTimer?.cancel()
        client.connection.cancel()
        guard clients.removeValue(forKey: ObjectIdentifier(client)) != nil else { return }
        if client.greeted { reportStatus() }
    }

    private func reportStatus() {
        onStatus?(Status(phase: phase, devices: clients.values.filter(\.greeted).count))
    }
}
