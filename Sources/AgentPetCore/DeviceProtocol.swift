import Foundation

/// Wire format (protocol v1) between AgentPet and an external desk device
/// (e.g. a round ESP32 knob display). JSON text frames over a WebSocket; the
/// device connects to `ws://<host>:<port>/device`, says `hello`, and the host
/// answers with the full set (`pets`, `settings`, `care`, `state`), then pushes
/// whichever of them changes. Field names match what the device firmware
/// parses; unknown fields and types are ignored on both sides.
///
/// Privacy: until devices are paired, any peer on the local network can read
/// these messages. They never carry agent message text, session ids or titles;
/// project names only when the user opts in.
public enum DeviceProtocol {
    public static let version = 1
    public static let defaultPort: UInt16 = 47629
    public static let serviceType = "_agentpet._tcp"
    public static let path = "/device"

    // Device buffer sizes (C strings incl. the terminator) and list limits.
    // Text is clipped on a character boundary here so the device never cuts
    // a UTF-8 sequence in half.
    public static let maxAgents = 8
    public static let maxPets = 12
    public static let historyDays = 14
    static let chatLineBytes = 95
    static let kindBytes = 15
    static let projectBytes = 31
    static let nameBytes = 23
    static let typeNameBytes = 32

    /// The host→device message kinds, in the order of the full set sent after `hello`.
    public enum HostKind: String, CaseIterable, Sendable {
        case pets, settings, care, state
    }

    // MARK: - Encoding

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        // Stable bytes, so the server can skip sending a message that did not change.
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return e
    }()

    public static func encode<T: Encodable>(_ message: T) -> Data {
        // The DTOs hold only strings, numbers and bools: encoding cannot fail.
        (try? encoder.encode(message)) ?? Data("{}".utf8)
    }

    // MARK: - Pet ids

    /// The id a pet has on the device: `"p"` + 16 hex digits of the FNV-1a 64
    /// hash of the real id. Always 17 characters, so it fits the device's id
    /// buffer however long the real id is; the host maps it back.
    public static func devicePetID(_ id: String) -> String {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in id.utf8 { h ^= UInt64(b); h = h &* 0x0000_0100_0000_01b3 }
        return "p" + String(format: "%016llx", h)
    }

    // MARK: - Mapping

    /// The pet's displayed state. `petID` is the real pet id (sent as its
    /// device id). `agents` lists at most `maxAgents`, those waiting first;
    /// `activeCount` counts all working and waiting sessions. Projects are
    /// sent only when `shareProjects` is on; the agent kind is the built-in
    /// kind, never a user-defined agent name.
    public static func state(
        petID: String?, mood: PetMood, displayedLine: String, sessions: [AgentSession],
        multiAgentBubble: Bool, shareProjects: Bool, projectNames: [String: String] = [:]
    ) -> DeviceStateMessage {
        let active = sessions.filter { $0.state == .working || $0.state == .waiting }
        let agents = TickerFormatter.sorted(sessions).prefix(maxAgents).map { s in
            DeviceStateMessage.Agent(
                kind: clip(s.agentKind.rawValue, maxBytes: kindBytes),
                state: agentState(s.state),
                project: shareProjects
                    ? clip(s.project.map { ProjectNames.label(for: $0, names: projectNames) } ?? "",
                           maxBytes: projectBytes)
                    : "")
        }
        let line = chatLine(mood: mood, displayedLine: displayedLine, sessions: sessions,
                            multiAgentBubble: multiAgentBubble, projectNames: projectNames)
        return DeviceStateMessage(
            petId: petID.map(devicePetID) ?? "", mood: mood.rawValue,
            chatLine: clip(line, maxBytes: chatLineBytes),
            activeCount: active.count, agents: Array(agents))
    }

    /// The chat line for the device. The pet's own line comes from the mood
    /// pools (or a care/break/celebrate line), except in multi-agent bubble
    /// mode, where working/waiting show the agent list with each agent's
    /// message; the device then gets a line built from counts only. Any line
    /// that still quotes a session (a ticker row, its message or title) is
    /// replaced too.
    public static func chatLine(
        mood: PetMood, displayedLine: String, sessions: [AgentSession],
        multiAgentBubble: Bool, projectNames: [String: String] = [:]
    ) -> String {
        let listMode = multiAgentBubble && (mood == .working || mood == .waiting) && !sessions.isEmpty
        if listMode || mentionsSession(displayedLine, sessions, projectNames: projectNames) {
            return countsLine(sessions)
        }
        return displayedLine
    }

    /// e.g. "2 agents working, 1 waiting". English: the device font is ASCII.
    static func countsLine(_ sessions: [AgentSession]) -> String {
        let working = sessions.filter { $0.state == .working }.count
        let waiting = sessions.filter { $0.state == .waiting }.count
        func agents(_ n: Int) -> String { n == 1 ? "1 agent" : "\(n) agents" }
        if working > 0 {
            return waiting > 0 ? "\(agents(working)) working, \(waiting) waiting" : "\(agents(working)) working"
        }
        return waiting > 0 ? "\(agents(waiting)) waiting" : ""
    }

    private static func mentionsSession(
        _ line: String, _ sessions: [AgentSession], projectNames: [String: String]
    ) -> Bool {
        guard !line.isEmpty else { return false }
        return sessions.contains { s in
            // A ticker row reads "<Agent> [<project or session id>] → <message>".
            let project = s.project.map { ProjectNames.label(for: $0, names: projectNames) } ?? s.id
            if line.contains("[\(project)]") { return true }
            // Very short texts would match ordinary pool lines and carry nothing private.
            return [s.message, s.title].contains { text in
                guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), text.count >= 3 else {
                    return false
                }
                return line.contains(text)
            }
        }
    }

    /// One pet's care stats as the device shows them. `hunger` is 0 (just fed)
    /// … 100 (starving); `days` is tokens per day, oldest first, today last.
    public static func care(_ state: PetCareState, now: Date, calendar: Calendar = .current) -> DeviceCareMessage {
        let within = PetCare.xpWithinLevel(forXP: state.xp)
        let today = PetCare.dayKey(for: now, calendar: calendar)
        let order = Dictionary(uniqueKeysWithValues: Achievement.allCases.enumerated().map { ($1, $0) })
        return DeviceCareMessage(
            level: PetCare.displayLevel(forXP: state.xp),
            xp: within.inLevel,
            xpNext: within.span,
            stage: PetCare.stageName(forLevel: PetCare.level(forXP: state.xp)),
            hunger: hungerPercent(PetCare.hunger(state: state, now: now)),
            streak: state.streakDays,
            // The counter is only reset on the next feeding; a stale day reads as 0.
            tokensToday: state.dayKey == today ? state.tokensToday : 0,
            days: PetCare.recentDays(state: state, now: now, count: historyDays, calendar: calendar).map(\.tokens),
            achievements: (state.unlockedAchievements ?? [])
                .sorted { order[$0, default: 0] < order[$1, default: 0] }
                .map(\.rawValue))
    }

    /// The pet list, from real ids (sent as device ids). The device shows the
    /// first `maxPets`; the selected pet is kept even when it would fall past that cut.
    public static func pets(_ items: [DevicePetsMessage.Item], selectedID: String?) -> DevicePetsMessage {
        var list = items
        if list.count > maxPets {
            let selected = list.firstIndex { $0.id == selectedID }.flatMap { $0 >= maxPets ? list[$0] : nil }
            list = Array(list.prefix(maxPets))
            if let selected { list[maxPets - 1] = selected }
        }
        return DevicePetsMessage(
            items: list.map {
                DevicePetsMessage.Item(id: devicePetID($0.id), name: clip($0.name, maxBytes: nameBytes),
                                       assetHash: $0.assetHash, thumbHash: $0.thumbHash)
            },
            selectedId: selectedID.map(devicePetID) ?? "")
    }

    public static func settings(
        animationsEnabled: Bool, animationFPS: Double, showChat: Bool, soundMuted: Bool
    ) -> DeviceSettingsMessage {
        DeviceSettingsMessage(
            animationsEnabled: animationsEnabled,
            animationFPS: min(max(Int(animationFPS.rounded()), 1), 30),
            showChat: showChat,
            soundMuted: soundMuted)
    }

    static func hungerPercent(_ hunger: PetHunger) -> Int {
        switch hunger {
        case .full: return 0
        case .satisfied: return 25
        case .peckish: return 50
        case .hungry: return 75
        case .starving: return 100
        }
    }

    /// The device knows three agent states; everything that needs no attention is idle.
    static func agentState(_ state: AgentState) -> String {
        switch state {
        case .working: return "working"
        case .waiting: return "waiting"
        case .registered, .done, .idle: return "idle"
        }
    }

    /// The longest prefix of whole characters that fits in `maxBytes` of UTF-8.
    static func clip(_ text: String, maxBytes: Int) -> String {
        guard text.utf8.count > maxBytes else { return text }
        var out = ""
        var used = 0
        for ch in text {
            let n = ch.utf8.count
            if used + n > maxBytes { break }
            out.append(ch)
            used += n
        }
        return out
    }
}

// MARK: - Host → device

public struct DeviceStateMessage: Codable, Equatable, Sendable {
    public struct Agent: Codable, Equatable, Sendable {
        public var kind: String
        /// "working", "waiting" or "idle".
        public var state: String
        public var project: String
    }

    public private(set) var type = "state"
    /// Device pet id; "" when no pet is selected.
    public var petId: String
    /// A `PetMood` raw value.
    public var mood: String
    public var chatLine: String
    public var activeCount: Int
    public var agents: [Agent]
}

public struct DeviceCareMessage: Codable, Equatable, Sendable {
    public private(set) var type = "care"
    public var level: Int
    /// XP within the current level, and the span to the next one.
    public var xp: Int
    public var xpNext: Int
    /// Evolution stage name (English; the localization key).
    public var stage: String
    public var hunger: Int
    public var streak: Int
    public var tokensToday: Int
    public var days: [Int]
    /// `Achievement` raw values, in declaration order.
    public var achievements: [String]
}

public struct DevicePetsMessage: Codable, Equatable, Sendable {
    public struct Item: Codable, Equatable, Sendable {
        public var id: String
        public var name: String
        /// Hashes of the pet's pack and thumbnail blobs (`DeviceAssets.hash`), for
        /// the device's asset cache. Left out of the JSON until they are computed.
        public var assetHash: String?
        public var thumbHash: String?

        public init(id: String, name: String, assetHash: String? = nil, thumbHash: String? = nil) {
            self.id = id
            self.name = name
            self.assetHash = assetHash
            self.thumbHash = thumbHash
        }
    }

    public private(set) var type = "pets"
    public var items: [Item]
    /// Device pet id; "" when no pet is selected.
    public var selectedId: String
}

public struct DeviceSettingsMessage: Codable, Equatable, Sendable {
    public private(set) var type = "settings"
    public var animationsEnabled: Bool
    public var animationFPS: Int
    public var showChat: Bool
    public var soundMuted: Bool
}

// MARK: - Device → host

/// A message from the device. Decoding is tolerant: unknown types decode to
/// `.unknown`, missing or mistyped fields to `nil`; only text that is not a
/// JSON object with a string `type` is rejected.
public enum DeviceMessage: Equatable, Sendable {
    public enum SettingValue: Equatable, Sendable {
        case bool(Bool)
        case int(Int)
    }

    case hello(proto: Int?, deviceID: String?)
    /// `id` is a device pet id (see `DeviceProtocol.devicePetID`).
    case selectPet(id: String?)
    case setSetting(key: String?, value: SettingValue?)
    case petTap
    /// A read: the device asks for a pet's pack or thumbnail blob. `kind` is nil
    /// unless it is "pack" or "thumb"; `id` is a device pet id.
    case requestAsset(kind: DeviceAssets.Kind?, id: String?, hash: String?)
    /// The type, clipped to 32 bytes.
    case unknown(type: String)

    /// The wire type, safe to log (bounded, no payload).
    public var typeName: String {
        switch self {
        case .hello: return "hello"
        case .selectPet: return "select_pet"
        case .setSetting: return "set_setting"
        case .petTap: return "pet_tap"
        case .requestAsset: return "request_asset"
        case .unknown(let type): return type
        }
    }

    public static func decode(_ data: Data) -> DeviceMessage? {
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let o = object as? [String: Any],
              let type = o["type"] as? String else { return nil }
        switch type {
        case "hello":
            return .hello(proto: int(o["proto"]), deviceID: o["deviceId"] as? String)
        case "select_pet":
            return .selectPet(id: o["id"] as? String)
        case "set_setting":
            return .setSetting(key: o["key"] as? String, value: settingValue(o["value"]))
        case "pet_tap":
            return .petTap
        case "request_asset":
            return .requestAsset(kind: (o["kind"] as? String).flatMap(DeviceAssets.Kind.init(wireName:)),
                                 id: o["id"] as? String, hash: o["hash"] as? String)
        default:
            return .unknown(type: DeviceProtocol.clip(type, maxBytes: DeviceProtocol.typeNameBytes))
        }
    }

    /// JSON numbers and bools both bridge to NSNumber; tell them apart by type.
    private static func isBool(_ n: NSNumber) -> Bool {
        CFGetTypeID(n) == CFBooleanGetTypeID()
    }

    private static func int(_ value: Any?) -> Int? {
        guard let n = value as? NSNumber, !isBool(n) else { return nil }
        let d = n.doubleValue
        guard d.isFinite, d == d.rounded(), abs(d) <= Double(Int32.max) else { return nil }
        return Int(d)
    }

    private static func settingValue(_ value: Any?) -> SettingValue? {
        guard let n = value as? NSNumber else { return nil }
        if isBool(n) { return .bool(n.boolValue) }
        return int(n).map(SettingValue.int)
    }
}
