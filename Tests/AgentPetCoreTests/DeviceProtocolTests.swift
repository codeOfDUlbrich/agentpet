import XCTest
@testable import AgentPetCore

final class DeviceProtocolTests: XCTestCase {

    private let calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()

    private func date(_ s: String) -> Date {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        f.timeZone = TimeZone(identifier: "UTC")
        return f.date(from: s)!
    }

    private func session(_ id: String, _ kind: AgentKind, _ state: AgentState, project: String? = nil,
                         message: String? = nil, title: String? = nil, agentName: String? = nil,
                         updated: TimeInterval = 0) -> AgentSession {
        AgentSession(id: id, agentKind: kind, project: project, title: title, state: state, message: message,
                     source: .hook, updatedAt: Date(timeIntervalSince1970: updated), agentName: agentName)
    }

    private func state(
        petID: String? = "fox", mood: PetMood = .working, line: String = "On it!",
        sessions: [AgentSession] = [], multiAgent: Bool = false, shareProjects: Bool = false,
        projectNames: [String: String] = [:]
    ) -> DeviceStateMessage {
        DeviceProtocol.state(petID: petID, mood: mood, displayedLine: line, sessions: sessions,
                             multiAgentBubble: multiAgent, shareProjects: shareProjects, projectNames: projectNames)
    }

    /// The encoded message as a JSON object, to check the exact wire keys.
    private func json<T: Encodable>(_ message: T) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: DeviceProtocol.encode(message)) as? [String: Any])
    }

    // MARK: - state

    func testStateMapsMoodAgentsAndActiveCount() throws {
        let sessions = [
            session("a", .claude, .working, project: "/Users/me/code/agentpet"),
            session("b", .codex, .waiting, project: "/tmp/web"),
            session("c", .gemini, .done),
        ]
        let msg = state(sessions: sessions, shareProjects: true,
                        projectNames: [ProjectNames.id(for: "/tmp/web"): "Website"])
        XCTAssertEqual(msg.petId, DeviceProtocol.devicePetID("fox"))
        XCTAssertEqual(msg.mood, "working")
        XCTAssertEqual(msg.chatLine, "On it!")
        XCTAssertEqual(msg.activeCount, 2, "done sessions are listed but not active")
        XCTAssertEqual(msg.agents, [
            .init(kind: "codex", state: "waiting", project: "Website"),
            .init(kind: "claude", state: "working", project: "agentpet"),
            .init(kind: "gemini", state: "idle", project: ""),
        ], "waiting first, then working")

        let o = try json(msg)
        XCTAssertEqual(Set(o.keys), ["type", "petId", "mood", "chatLine", "activeCount", "agents"])
        XCTAssertEqual(o["type"] as? String, "state")
        let agent = try XCTUnwrap((o["agents"] as? [[String: Any]])?.first)
        XCTAssertEqual(Set(agent.keys), ["kind", "state", "project"])
    }

    func testStateEveryMoodUsesTheDeviceName() {
        XCTAssertEqual(PetMood.allCases.map { state(mood: $0).mood },
                       ["idle", "working", "waiting", "done", "celebrate", "sleepy", "levelup"])
    }

    func testStateCapsAgentsAfterSortingWaitingFirst() {
        var sessions = (0..<10).map { session("w\($0)", .claude, .working) }
        sessions.append(session("late", .codex, .waiting))
        let msg = state(sessions: sessions)
        XCTAssertEqual(msg.agents.count, DeviceProtocol.maxAgents)
        XCTAssertEqual(msg.agents.first, .init(kind: "codex", state: "waiting", project: ""),
                       "a waiting agent past the cut still shows")
        XCTAssertEqual(msg.activeCount, 11)
    }

    func testProjectsAreOptIn() {
        let sessions = [session("a", .claude, .working, project: "/Users/me/secret-client")]
        XCTAssertEqual(state(sessions: sessions).agents.map(\.project), [""])
        XCTAssertEqual(state(sessions: sessions, shareProjects: true).agents.map(\.project), ["secret-client"])
    }

    func testCustomAgentNameIsNeverSent() {
        let msg = state(sessions: [session("x", .unknown, .working, agentName: "Acme Internal Bot")])
        XCTAssertEqual(msg.agents.first?.kind, "unknown")
    }

    func testStateMissingPetIDIsEmpty() throws {
        let o = try json(state(petID: nil))
        XCTAssertEqual(o["petId"] as? String, "")
    }

    func testStateClipsTextToDeviceBuffersOnCharacterBoundaries() {
        let long = String(repeating: "ä", count: 60)   // 120 bytes of UTF-8
        let msg = state(line: long, sessions: [session("a", .claude, .working, project: "/x/" + long)],
                        shareProjects: true)
        XCTAssertEqual(msg.chatLine.utf8.count, 94, "47 whole characters, no split sequence")
        XCTAssertTrue(msg.chatLine.allSatisfy { $0 == "ä" })
        XCTAssertLessThanOrEqual(msg.agents[0].project.utf8.count, 31)
        XCTAssertEqual(DeviceProtocol.clip("short", maxBytes: 95), "short")
        XCTAssertEqual(DeviceProtocol.clip("ab🙂", maxBytes: 5), "ab")
    }

    // MARK: - device chat line

    private let secret = "Refactoring the payroll export for ACME"

    /// What PetController shows in multi-agent mode: one ticker row per session.
    private func tickerLines(_ sessions: [AgentSession]) -> String {
        sessions.map { "• " + TickerFormatter.line(for: $0) }.joined(separator: "\n")
    }

    func testMultiAgentListBecomesCounts() {
        let sessions = [
            session("a", .claude, .working, project: "/p/one", message: secret),
            session("b", .codex, .working, project: "/p/two"),
            session("c", .gemini, .waiting, project: "/p/three", message: "Allow rm -rf build?"),
        ]
        let msg = state(line: tickerLines(sessions), sessions: sessions, multiAgent: true)
        XCTAssertEqual(msg.chatLine, "2 agents working, 1 waiting")
        XCTAssertEqual(DeviceProtocol.chatLine(mood: .waiting, displayedLine: "x",
                                               sessions: [sessions[2]], multiAgentBubble: true),
                       "1 agent waiting")
    }

    func testPoolLineIsKeptOutsideMultiAgentMode() {
        let sessions = [session("a", .claude, .working, project: "/p/one", message: secret)]
        XCTAssertEqual(state(line: "Crunching code…", sessions: sessions).chatLine, "Crunching code…")
        XCTAssertEqual(state(mood: .idle, line: "Zzz…", sessions: [], multiAgent: true).chatLine, "Zzz…")
    }

    func testLineQuotingASessionIsNeverSent() {
        let sessions = [session("a", .claude, .working, project: "/p/one", message: secret, title: "Payroll v2")]
        // Whatever the mode or mood, a line carrying session text is replaced.
        for line in [secret, "Re: \(secret)", tickerLines(sessions), "About Payroll v2", "Claude [one] → Working"] {
            for multiAgent in [false, true] {
                for mood in [PetMood.working, .done, .celebrate, .idle] {
                    let out = state(mood: mood, line: line, sessions: sessions, multiAgent: multiAgent).chatLine
                    XCTAssertFalse(out.contains(secret), "\(line) / \(mood) / \(multiAgent)")
                    XCTAssertFalse(out.contains("Payroll"), "\(line) / \(mood) / \(multiAgent)")
                    XCTAssertFalse(out.contains("[one]"), "\(line) / \(mood) / \(multiAgent)")
                    XCTAssertEqual(out, "1 agent working")
                }
            }
        }
    }

    func testCountsLine() {
        XCTAssertEqual(DeviceProtocol.countsLine([]), "")
        XCTAssertEqual(DeviceProtocol.countsLine([session("a", .claude, .working)]), "1 agent working")
        XCTAssertEqual(DeviceProtocol.countsLine([session("a", .claude, .waiting), session("b", .claude, .waiting)]),
                       "2 agents waiting")
        XCTAssertEqual(DeviceProtocol.countsLine([session("a", .claude, .done)]), "")
    }

    // MARK: - care

    func testCareMapsLevelXPStageHungerAndStreak() throws {
        var s = PetCareState()
        s.xp = PetCare.xpToReach(level: 6) + 100    // internal level 6 → shown as Lv 5
        s.streakDays = 9
        s.lastFedAt = date("2026-06-12 08:00")
        s.dayKey = "2026-06-12"
        s.tokensToday = 52_000
        s.unlockedAchievements = [.streak7, .firstMeal, .level5]

        let msg = DeviceProtocol.care(s, now: date("2026-06-12 10:00"), calendar: calendar)
        XCTAssertEqual(msg.level, 5)
        XCTAssertEqual(msg.xp, 100)
        XCTAssertEqual(msg.xpNext, 120 * 6)
        XCTAssertEqual(msg.stage, "Companion")
        XCTAssertEqual(msg.hunger, 0, "fed two hours ago: full")
        XCTAssertEqual(msg.streak, 9)
        XCTAssertEqual(msg.tokensToday, 52_000)
        XCTAssertEqual(msg.achievements, ["firstMeal", "level5", "streak7"], "declaration order")

        let o = try json(msg)
        XCTAssertEqual(Set(o.keys), ["type", "level", "xp", "xpNext", "stage", "hunger", "streak",
                                     "tokensToday", "days", "achievements"])
        XCTAssertEqual(o["type"] as? String, "care")
    }

    func testCareHungerScale() {
        XCTAssertEqual(PetHunger.allCases.map(DeviceProtocol.hungerPercent), [0, 25, 50, 75, 100])
        let never = DeviceProtocol.care(PetCareState(), now: date("2026-06-12 10:00"), calendar: calendar)
        XCTAssertEqual(never.hunger, 50, "a pet never fed is peckish")
        XCTAssertEqual(never.level, 0)
        XCTAssertEqual(never.stage, "Hatchling")
        XCTAssertEqual(never.achievements, [])
    }

    func testCareDaysAreFourteenOldestFirst() {
        var s = PetCareState()
        s.days = ["2026-06-12": 500, "2026-06-11": 400, "2026-05-30": 100, "2026-05-01": 999]
        let msg = DeviceProtocol.care(s, now: date("2026-06-12 10:00"), calendar: calendar)
        XCTAssertEqual(msg.days.count, 14)
        XCTAssertEqual(msg.days.last, 500, "today last")
        XCTAssertEqual(msg.days[12], 400)
        XCTAssertEqual(msg.days[0], 100, "2026-05-30 is 13 days before today")
        XCTAssertFalse(msg.days.contains(999), "older days are left out")
    }

    func testCareStaleDayReadsZeroTokensToday() {
        var s = PetCareState()
        s.dayKey = "2026-06-11"
        s.tokensToday = 8_000
        XCTAssertEqual(DeviceProtocol.care(s, now: date("2026-06-12 10:00"), calendar: calendar).tokensToday, 0)
    }

    // MARK: - pet ids

    func testDevicePetIDIsStableAndShort() {
        XCTAssertEqual(DeviceProtocol.devicePetID("fox"), DeviceProtocol.devicePetID("fox"))
        for raw in ["", "a", "fox", String(repeating: "very-long-pet-pack-identifier-", count: 10), "ünïcødé🙂"] {
            let d = DeviceProtocol.devicePetID(raw)
            XCTAssertEqual(d.count, 17)
            XCTAssertLessThanOrEqual(d.utf8.count, 23, "fits the device id buffer")
            XCTAssertTrue(d.hasPrefix("p"))
            XCTAssertTrue(d.dropFirst().allSatisfy(\.isHexDigit))
        }
    }

    func testDevicePetIDKnownValue() {
        // FNV-1a 64 of "a" is 0xaf63dc4c8601ec8c.
        XCTAssertEqual(DeviceProtocol.devicePetID("a"), "paf63dc4c8601ec8c")
    }

    func testDevicePetIDsDifferForLongIDsWithACommonPrefix() {
        let prefix = String(repeating: "community-pack-collection-", count: 4)
        let ids = (0..<200).map { DeviceProtocol.devicePetID(prefix + "\($0)") }
        XCTAssertEqual(Set(ids).count, 200)
        XCTAssertNotEqual(DeviceProtocol.devicePetID(prefix + "fox"), DeviceProtocol.devicePetID(prefix + "fax"))
    }

    // MARK: - pets

    func testPetsSendsDeviceIDsAndSelection() throws {
        let msg = DeviceProtocol.pets([.init(id: "blob", name: "Blob"), .init(id: "fox", name: "Fox")],
                                      selectedID: "fox")
        XCTAssertEqual(msg.items.map(\.id), ["blob", "fox"].map(DeviceProtocol.devicePetID))
        XCTAssertEqual(msg.items.map(\.name), ["Blob", "Fox"])
        XCTAssertEqual(msg.selectedId, DeviceProtocol.devicePetID("fox"))

        let o = try json(msg)
        XCTAssertEqual(Set(o.keys), ["type", "items", "selectedId"])
        let item = try XCTUnwrap((o["items"] as? [[String: Any]])?.first)
        // Hashes are left out until the assets are converted.
        XCTAssertEqual(Set(item.keys), ["id", "name"])
    }

    func testPetsCarryAssetHashesOnceKnown() throws {
        let o = try json(DeviceProtocol.pets(
            [.init(id: "fox", name: "Fox", assetHash: "0123456789abcdef", thumbHash: "fedcba9876543210")],
            selectedID: "fox"))
        let item = try XCTUnwrap((o["items"] as? [[String: Any]])?.first)
        XCTAssertEqual(item["assetHash"] as? String, "0123456789abcdef")
        XCTAssertEqual(item["thumbHash"] as? String, "fedcba9876543210")
    }

    func testPetsWithoutSelectionSendEmptyID() throws {
        let o = try json(DeviceProtocol.pets([.init(id: "fox", name: "Fox")], selectedID: nil))
        XCTAssertEqual(o["selectedId"] as? String, "")
    }

    func testPetsCapKeepsSelectedPetVisible() {
        let items = (0..<20).map { DevicePetsMessage.Item(id: "p\($0)", name: "Pet \($0)") }
        let msg = DeviceProtocol.pets(items, selectedID: "p17")
        XCTAssertEqual(msg.items.count, DeviceProtocol.maxPets)
        XCTAssertEqual(msg.items.last?.id, DeviceProtocol.devicePetID("p17"))
        XCTAssertEqual(msg.items.first?.id, DeviceProtocol.devicePetID("p0"))

        let early = DeviceProtocol.pets(items, selectedID: "p3")
        XCTAssertEqual(early.items.map(\.id), (0..<12).map { DeviceProtocol.devicePetID("p\($0)") })
    }

    func testPetsClipsLongNames() {
        let msg = DeviceProtocol.pets([.init(id: "x", name: String(repeating: "N", count: 40))], selectedID: nil)
        XCTAssertEqual(msg.items[0].name.utf8.count, 23)
    }

    // MARK: - settings

    func testSettingsRoundsAndClampsFPS() throws {
        let msg = DeviceProtocol.settings(animationsEnabled: true, animationFPS: 7.6, showChat: false, soundMuted: true)
        XCTAssertEqual(msg.animationFPS, 8)
        XCTAssertEqual(DeviceProtocol.settings(animationsEnabled: true, animationFPS: 0, showChat: true,
                                               soundMuted: false).animationFPS, 1)
        let o = try json(msg)
        XCTAssertEqual(Set(o.keys), ["type", "animationsEnabled", "animationFPS", "showChat", "soundMuted"])
        XCTAssertEqual(o["type"] as? String, "settings")
        XCTAssertEqual(o["showChat"] as? Bool, false)
    }

    func testEncodingIsStable() {
        let msg = DeviceProtocol.settings(animationsEnabled: true, animationFPS: 8, showChat: true, soundMuted: false)
        XCTAssertEqual(DeviceProtocol.encode(msg), DeviceProtocol.encode(msg))
        XCTAssertEqual(String(decoding: DeviceProtocol.encode(msg), as: UTF8.self),
                       #"{"animationFPS":8,"animationsEnabled":true,"showChat":true,"soundMuted":false,"type":"settings"}"#)
    }

    // MARK: - device messages

    private func decode(_ text: String) -> DeviceMessage? {
        DeviceMessage.decode(Data(text.utf8))
    }

    func testDecodesHelloAsTheFirmwareSendsIt() {
        let hello = #"{"type":"hello","proto":1,"deviceId":"knob-a1b2","caps":{"w":360,"h":360,"fmt":"rgb565be","shape":"round"}}"#
        XCTAssertEqual(decode(hello), .hello(proto: 1, deviceID: "knob-a1b2"))
        XCTAssertEqual(decode(#"{"type":"hello"}"#), .hello(proto: nil, deviceID: nil))
    }

    func testDecodesCommands() {
        XCTAssertEqual(decode(#"{"type":"select_pet","id":"fox"}"#), .selectPet(id: "fox"))
        XCTAssertEqual(decode(#"{"type":"set_setting","key":"showChat","value":false}"#),
                       .setSetting(key: "showChat", value: .bool(false)))
        XCTAssertEqual(decode(#"{"type":"set_setting","key":"animationFPS","value":12}"#),
                       .setSetting(key: "animationFPS", value: .int(12)))
        XCTAssertEqual(decode(#"{"type":"pet_tap"}"#), .petTap)
        XCTAssertEqual(decode(#"{"type":"request_asset","kind":"pack","id":"p0123456789abcdef","hash":"00ff"}"#),
                       .requestAsset(kind: .pack, id: "p0123456789abcdef", hash: "00ff"))
        XCTAssertEqual(decode(#"{"type":"request_asset","kind":"thumb","id":"p1","hash":"h"}"#),
                       .requestAsset(kind: .thumb, id: "p1", hash: "h"))
        XCTAssertEqual(decode(#"{"type":"request_asset","kind":"sheet","id":7}"#),
                       .requestAsset(kind: nil, id: nil, hash: nil))
        XCTAssertEqual(decode(#"{"type":"request_asset"}"#)?.typeName, "request_asset")
    }

    func testDecodesUnknownTypesAndBadFieldsTolerantly() {
        XCTAssertEqual(decode(#"{"type":"request_assets","petId":"fox"}"#), .unknown(type: "request_assets"))
        XCTAssertEqual(decode(#"{"type":"select_pet","id":7}"#), .selectPet(id: nil))
        XCTAssertEqual(decode(#"{"type":"set_setting","key":"x","value":"loud"}"#),
                       .setSetting(key: "x", value: nil))
        XCTAssertEqual(decode(#"{"type":"set_setting","key":"x","value":1.5}"#), .setSetting(key: "x", value: nil))
        XCTAssertEqual(decode(#"{"type":"set_setting","key":"x","value":1e300}"#), .setSetting(key: "x", value: nil))
        XCTAssertEqual(decode(#"{"type":"hello","proto":true}"#), .hello(proto: nil, deviceID: nil))
    }

    func testTypeNameIsBoundedForLogging() {
        let long = String(repeating: "x", count: 500)
        let msg = decode(#"{"type":"\#(long)"}"#)
        XCTAssertEqual(msg?.typeName.utf8.count, 32)
        XCTAssertEqual(decode(#"{"type":"select_pet","id":"a secret id"}"#)?.typeName, "select_pet")
    }

    func testRejectsGarbage() {
        for text in ["", "not json", "[]", "42", "\"hello\"", "null", #"{"proto":1}"#, #"{"type":1}"#,
                     #"{"type":null}"#, #"{"type":"hello""#, String(repeating: "[", count: 10_000)] {
            XCTAssertNil(decode(text), text.prefix(40) + "")
        }
        XCTAssertNil(DeviceMessage.decode(Data([0xFF, 0xFE, 0x00])))
    }
}
