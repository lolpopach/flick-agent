import Foundation

// AI 에이전트 알림의 순수 로직 (Foundation 만). Flick 과 flick-agent 가 같이 쓴다
// (Sources/FlickAgent/AgentModel.swift 는 이 파일을 가리키는 심볼릭 링크).

enum AgentTool: String, Codable {
    case claude, codex, cursor, antigravity

    var title: String {
        switch self {
        case .claude: return "Claude Code"
        case .codex: return "Codex"
        case .cursor: return "Cursor"
        case .antigravity: return "Antigravity"
        }
    }
}

enum AgentState: String, Codable {
    case working, waiting, done
}

/// flick-agent 가 이벤트 폴더에 쓰는 파일 하나. 필요한 값만 담는다 (대화 내용·기록 경로는 버린다)
struct AgentEvent: Codable, Equatable {
    var tool: AgentTool
    var session: String
    /// Claude Code 훅 이름 (Cursor·Antigravity 는 같은 뜻의 Claude 이름으로 바꿔 둠), Codex notify 의 type
    var kind: String
    /// Notification 의 notification_type
    var notification: String?
    var cwd: String
    /// 그 세션을 돌리는 앱 (터미널, Claude 앱 등). 누르면 앞으로 가져온다
    var app: String?
    /// 그 세션이 도는 터미널 탭 ("ttys003"). 정확한 탭으로 갈 때 쓴다
    var tty: String?
    var time: Date
    /// 내가 시킨 말. 미니 대화창을 켰을 때만 담고, Flick 이 바로 가져가지 않으면 flick-agent 가 지운다
    var prompt: String?
}

struct AgentSession: Codable, Identifiable, Equatable {
    /// "claude:<session_id>"
    var id: String
    var tool: AgentTool
    /// 프로젝트 폴더 이름 (cwd 의 마지막)
    var folder: String
    var cwd: String
    var app: String?
    var state: AgentState
    /// 지금 상태가 된 시각
    var since: Date
    /// 끝남·기다림을 사용자가 봤는지 (배지에서 빠짐)
    var seen: Bool
    /// 이번 일을 시킨 시각 (모르면 nil)
    var startedAt: Date?
    var tty: String?
}

enum AgentRules {
    /// 사용자에게 무언가를 묻는 알림 (기다림으로 본다). idle_prompt 는 이미 알린 걸 다시 알리는 것이라 넣지 않는다
    static let waitingNotifications: Set<String> = ["permission_prompt", "elicitation_dialog", "agent_needs_input"]

    /// Cursor·Antigravity 훅 이름 → 같은 뜻의 Claude Code 이름 (모르는 이름은 그대로, apply 가 무시)
    static let canonicalKinds: [String: String] = [
        "sessionStart": "SessionStart", "beforeSubmitPrompt": "UserPromptSubmit", "stop": "Stop", "sessionEnd": "SessionEnd",
        "PreInvocation": "UserPromptSubmit",
    ]

    /// JSON 값이 비어 있지 않은 문자열일 때만 돌려준다 (NSNull·빈 문자열·다른 형은 nil 로 폴백)
    static func nonEmpty(_ value: Any?) -> String? {
        guard let s = value as? String, !s.isEmpty else { return nil }
        return s
    }

    /// JSON 값이 진짜 불리언(CFBoolean)일 때만 돌려준다 (NSNumber 1/0 은 as? Bool 을 통과하므로 걸러낸다)
    static func jsonBool(_ value: Any?) -> Bool? {
        guard let n = value as? NSNumber,
              CFGetTypeID(n as CFTypeRef) == CFBooleanGetTypeID() else { return nil }
        return n.boolValue
    }

    private static func firstNonEmpty(_ value: Any?) -> String? {
        (value as? [Any])?.compactMap(nonEmpty).first
    }

    /// 훅 입력(JSON)에서 이벤트를 만든다. 필요한 값이 없거나 무시할 입력이면 nil
    static func event(fromHook json: [String: Any], tool: AgentTool, app: String?, tty: String? = nil, now: Date) -> AgentEvent? {
        func make(_ session: Any?, _ kind: Any?, cwd: Any?) -> AgentEvent? {
            guard let session = nonEmpty(session), let kind = nonEmpty(kind) else { return nil }
            return AgentEvent(tool: tool, session: session, kind: canonicalKinds[kind] ?? kind,
                              notification: nonEmpty(json["notification_type"]),
                              cwd: nonEmpty(cwd) ?? "", app: app, tty: tty, time: now)
        }
        switch tool {
        case .claude:
            // Cursor 는 ~/.claude 훅도 가져와 부른다 → cursor 모드에서 따로 받으니 여기선 버린다 (중복·정체 모를 세션 방지)
            if nonEmpty(json["cursor_version"]) != nil { return nil }
            return make(json["session_id"], json["hook_event_name"], cwd: json["cwd"])
        case .codex:
            if let kind = nonEmpty(json["hook_event_name"]) {
                return make(json["session_id"], kind, cwd: json["cwd"])
            }
            // 예전 notify: {"type": "agent-turn-complete", "thread-id": …, "cwd": …, …}
            let session = nonEmpty(json["thread-id"]) ?? nonEmpty(json["session-id"]) ?? "codex"
            return make(session, json["type"], cwd: json["cwd"])
        case .cursor:
            return make(json["conversation_id"], json["hook_event_name"],
                        cwd: firstNonEmpty(json["workspace_roots"]) ?? nonEmpty(json["cwd"]))
        case .antigravity:
            // 하위 작업이 남아 있으면 아직 끝난 게 아니다 (protojson 은 false 를 생략할 수 있으므로 진짜 Bool true 일 때만 끝남)
            if nonEmpty(json["hookEventName"]) == "Stop", jsonBool(json["fullyIdle"]) != true { return nil }
            return make(json["conversationId"], json["hookEventName"],
                        cwd: firstNonEmpty(json["workspacePaths"]) ?? nonEmpty(json["cwd"]))
        }
    }

    /// 이벤트를 세션 목록에 반영한다. 신호를 낼 새 상태(기다림·끝남으로 바뀐 경우, 또는 기다림 재요청)를 돌려준다
    static func apply(_ e: AgentEvent, to sessions: inout [String: AgentSession]) -> AgentState? {
        let key = "\(e.tool.rawValue):\(e.session)"
        func set(_ state: AgentState, realert: Bool = false) -> AgentState? {
            let existing = sessions[key]
            var s = existing ?? AgentSession(id: key, tool: e.tool, folder: "", cwd: e.cwd, app: e.app,
                                             state: state, since: e.time, seen: true)
            if !e.cwd.isEmpty { s.cwd = e.cwd }
            s.folder = folderName(s.cwd)
            if let app = e.app { s.app = app }
            if let tty = e.tty { s.tty = tty }
            // 새로 시킨 때만 (일하는 중에 또 온 것·기다림에서 돌아온 것은 같은 일)
            if state == .working, existing == nil || existing?.state == .done || (e.kind == "UserPromptSubmit" && existing?.state != .working) {
                s.startedAt = e.time
            }
            let changed = existing == nil || existing?.state != state || realert
            if changed {
                s.state = state
                s.since = e.time
                s.seen = state == .working
            }
            sessions[key] = s
            return changed && state != .working ? state : nil
        }
        switch e.kind {
        case "UserPromptSubmit", "PreToolUse", "PostToolUse":
            return set(.working)
        case "SessionStart":
            // 세션을 열기만 한 상태는 작업 중으로 세지 않는다 (프롬프트·도구 이벤트가 와야 작업 중)
            return nil
        case "PermissionRequest":
            return set(.waiting, realert: true)
        case "Notification":
            if waitingNotifications.contains(e.notification ?? "") {
                return set(.waiting, realert: true)
            }
            // Esc 등으로 중단돼 Stop 없이 idle_prompt 가 오면 작업 중·기다림을 조용히 끝남(이미 봄)으로 내린다
            if e.notification == "idle_prompt", var s = sessions[key], s.state == .working || s.state == .waiting {
                s.state = .done
                s.since = e.time
                s.seen = true
                sessions[key] = s
            }
            return nil
        case "Stop", "agent-turn-complete":
            return set(.done)
        case "SessionEnd":
            sessions[key] = nil
            return nil
        default:
            return nil
        }
    }

    /// 끝난 지 1시간 넘은 세션, 12시간 넘게 소식 없는 세션을 뺀다
    static func prune(_ sessions: inout [String: AgentSession], now: Date) {
        sessions = sessions.filter { _, s in
            let age = now.timeIntervalSince(s.since)
            return s.state == .done ? age <= 3600 : age <= 12 * 3600
        }
    }

    /// flick-agent 가 다 쓴 이벤트 파일 (쓰는 중인 ".이름.tmp" 와 숨은 파일은 아님)
    static func isEventFile(_ name: String) -> Bool {
        !name.hasPrefix(".") && name.hasSuffix(".json")
    }

    /// 부르르 횟수: 끝남 1번, 기다림 2번
    static func buzzTimes(_ state: AgentState) -> Int {
        switch state {
        case .done: return 1
        case .waiting: return 2
        case .working: return 0
        }
    }

    /// 한 배치에서 여러 세션이 동시에 알림을 낼 때 부르르 횟수 (가장 큰 것 한 번만)
    static func batchBuzzTimes(_ states: [AgentState]) -> Int {
        states.map(buzzTimes).max() ?? 0
    }

    /// 이만큼(초) 걸린 일은 그 앱을 보고 있어도 끝날 때 울린다
    static let longTask: TimeInterval = 60

    /// 이번 일에 걸린 시간 (언제 시켰는지 모르면 nil)
    static func duration(_ s: AgentSession) -> TimeInterval? {
        s.startedAt.map { s.since.timeIntervalSince($0) }
    }

    /// 울릴지: 기다림은 언제나. 끝남은 그 앱을 보고 있던 짧은 일만 조용히 (looking = 그 앱이 지금 앞에 있음)
    static func shouldAlert(_ s: AgentSession, looking: Bool, quietShort: Bool) -> Bool {
        guard quietShort, looking, s.state == .done, let d = duration(s) else { return true }
        return d >= longTask
    }

    /// 허락 창(ApprovalPanel)이 떠 있으면 같은 요청을 다시 알리는 Notification 은 넘긴다
    static func shouldSignal(_ state: AgentState, kind: String, pendingApproval: Bool) -> Bool {
        !(pendingApproval && state == .waiting && kind == "Notification")
    }

    /// "다음 에이전트로 가기": 안 본 기다림 → 안 본 끝남 → 본 기다림 → 본 끝남 → 작업 중, 같은 줄에선 최근 것
    static func next(_ sessions: [AgentSession]) -> AgentSession? {
        func rank(_ s: AgentSession) -> Int {
            switch s.state {
            case .waiting: return s.seen ? 2 : 0
            case .done: return s.seen ? 3 : 1
            case .working: return 4
            }
        }
        return sessions.min { rank($0) != rank($1) ? rank($0) < rank($1) : $0.since != $1.since ? $0.since > $1.since : $0.id < $1.id }
    }

    /// 신호를 낼 만큼 새 이벤트인지 (Flick 이 꺼져 있던 동안 쌓인 것은 상태만 반영하고 조용히)
    static func isFresh(_ e: AgentEvent, now: Date) -> Bool {
        now.timeIntervalSince(e.time) <= 120
    }

    /// 그 앱이 앞으로 왔을 때: 그 앱에서 도는 기다림·끝남 세션을 봤다고 표시. 바뀐 게 있으면 true
    static func markSeen(app: String, in sessions: inout [String: AgentSession]) -> Bool {
        var changed = false
        for (key, s) in sessions where s.app == app && !s.seen {
            sessions[key]?.seen = true
            changed = true
        }
        return changed
    }

    /// 아직 안 본 기다림·끝남 세션 개수 (작업 중은 제외)
    static func unseenCount(in sessions: [String: AgentSession]) -> Int {
        sessions.values.filter { $0.state != .working && !$0.seen }.count
    }

    /// 아직 안 본 기다림·끝남 세션을 모두 봤다고 표시. 바뀐 게 있으면 true
    static func markAllSeen(in sessions: inout [String: AgentSession]) -> Bool {
        var changed = false
        for (key, s) in sessions where s.state != .working && !s.seen {
            sessions[key]?.seen = true
            changed = true
        }
        return changed
    }

    /// 보여 줄 순서: 기다림 → 작업 중 → 끝남, 같은 상태는 최근 것 먼저
    static func ordered(_ sessions: [String: AgentSession]) -> [AgentSession] {
        func rank(_ s: AgentState) -> Int { s == .waiting ? 0 : s == .working ? 1 : 2 }
        return sessions.values.sorted {
            rank($0.state) != rank($1.state) ? rank($0.state) < rank($1.state)
                : $0.since != $1.since ? $0.since > $1.since : $0.id < $1.id
        }
    }

    /// 로그에 남기는 짧은 세션 번호 (앞 6자)
    static func shortID(_ s: AgentSession) -> String {
        let raw = s.id.split(separator: ":", maxSplits: 1).last.map(String.init) ?? s.id
        return String(raw.prefix(6))
    }

    /// 이벤트 반영 후 로그에 남길 상태 글자. 없던 세션이 그대로 없으면 "무시", 있던 세션이 사라지면 "목록에서 뺌"
    static func eventOutcome(before: AgentState?, after: AgentState?) -> String {
        if let after { return after.rawValue }
        return before == nil ? "무시" : "목록에서 뺌"
    }

    static func folderName(_ cwd: String) -> String {
        let name = URL(fileURLWithPath: cwd).lastPathComponent
        return cwd.isEmpty || name.isEmpty ? "?" : name
    }
}

/// Claude Code 가 허락을 물을 때 flick-agent 가 Flick 에 건네는 요청 (이벤트 폴더의 <id>.ask, 나만 읽기).
/// Flick 이 <id>.ack 로 받았다고 알리고, 사용자가 누르면 <id>.answer 를 쓴다. 파일은 flick-agent 가 지운다.
struct AgentApproval: Codable, Equatable {
    var id: String
    var session: String
    var toolName: String
    /// 실행할 내용 전부 (줄이지 않는다. 너무 길면 요청 자체를 안 만든다)
    var detail: String
    /// detail 이 "경로, - 뺀 줄, + 넣은 줄" 모양인지
    var isDiff = false
    /// 명령에 Claude 가 붙인 한 줄 설명
    var note: String?
    var cwd: String
    var app: String?
    var tty: String?
    /// 기다리는 flick-agent
    var pid: Int32
    var time: Date

    enum Answer: String {
        case allow, deny
        /// 터미널에서 직접 고른다 (아무것도 출력하지 않는다)
        case pass
    }

    static let maxDetail = 4000

    /// 무엇을 하려는지 (창의 첫 줄)
    enum Kind { case command, file, web, other }

    static func kind(_ tool: String) -> Kind {
        switch tool {
        case "Bash": return .command
        case "Edit", "Write", "MultiEdit", "NotebookEdit": return .file
        case "WebFetch", "WebSearch": return .web
        default: return .other
        }
    }

    /// 이벤트 폴더의 파일 이름에 쓴다
    static func isSafeID(_ id: String) -> Bool { UUID(uuidString: id) != nil }

    static func make(fromHook json: [String: Any], app: String?, tty: String?, pid: Int32, now: Date) -> AgentApproval? {
        guard AgentRules.nonEmpty(json["cursor_version"]) == nil,
              json["hook_event_name"] as? String == "PermissionRequest",
              let session = AgentRules.nonEmpty(json["session_id"]),
              let tool = AgentRules.nonEmpty(json["tool_name"]),
              // 허락/거절만으로 답할 수 없는 질문
              tool != "AskUserQuestion", tool != "ExitPlanMode",
              let input = json["tool_input"] as? [String: Any], !input.isEmpty else { return nil }
        let diff = diff(tool, input)
        let detail = diff ?? visible(describe(input))
        guard !detail.isEmpty, detail.count <= maxDetail else { return nil }
        return AgentApproval(id: UUID().uuidString, session: session, toolName: String(visible(tool).prefix(80)), detail: detail,
                             isDiff: diff != nil, note: note(tool, input), cwd: AgentRules.nonEmpty(json["cwd"]) ?? "", app: app, tty: tty, pid: pid, time: now)
    }

    /// 파일 고치기·쓰기를 전후 비교로. 모르는 값이 섞여 있으면 nil (빠뜨리지 않고 그대로 보여 주게)
    private static func diff(_ tool: String, _ input: [String: Any]) -> String? {
        func lines(_ text: String, _ mark: String) -> [String] {
            text.isEmpty ? [] : text.components(separatedBy: "\n").map { "\(mark) \(visible($0))" }
        }
        guard let path = AgentRules.nonEmpty(input["file_path"]) else { return nil }
        let head = visible(path).replacingOccurrences(of: "\n", with: "⟨U+000A⟩")
        switch tool {
        case "Edit":
            guard Set(input.keys).isSubset(of: ["file_path", "old_string", "new_string", "replace_all"]),
                  let old = input["old_string"] as? String, let new = input["new_string"] as? String else { return nil }
            let all = input["replace_all"] as? Bool == true ? ["replace_all: true"] : []
            return ([head] + all + lines(old, "-") + lines(new, "+")).joined(separator: "\n")
        case "Write":
            guard Set(input.keys) == ["file_path", "content"], let content = input["content"] as? String else { return nil }
            return ([head] + lines(content, "+")).joined(separator: "\n")
        default:
            return nil
        }
    }

    private static func note(_ tool: String, _ input: [String: Any]) -> String? {
        guard tool == "Bash", let text = AgentRules.nonEmpty(input["description"]) else { return nil }
        return String(visible(text).replacingOccurrences(of: "\n", with: " ").prefix(160))
    }

    /// 명령 하나면 명령만, 아니면 모든 값을 이름과 함께 (값은 들여써서 다른 이름처럼 꾸밀 수 없게)
    private static func describe(_ input: [String: Any]) -> String {
        if let command = input["command"] as? String, Set(input.keys).isSubset(of: ["command", "description"]) { return command }
        return input.keys.sorted().map { key in
            let value: String
            if let s = input[key] as? String {
                value = s
            } else if let data = try? JSONSerialization.data(withJSONObject: input[key]!, options: [.fragmentsAllowed, .sortedKeys, .withoutEscapingSlashes]) {
                value = String(decoding: data, as: UTF8.self)
            } else {
                value = "?"
            }
            return "\(key):\n  " + value.replacingOccurrences(of: "\n", with: "\n  ")
        }.joined(separator: "\n")
    }

    /// 눈에 안 보이는 글자(방향 바꾸기, 폭 0, 제어 문자)를 드러낸다: 보이는 것과 실행되는 것이 다르지 않게
    private static func visible(_ text: String) -> String {
        var out = ""
        for u in text.unicodeScalars {
            switch u.properties.generalCategory {
            case .control where u == "\n" || u == "\t": out.unicodeScalars.append(u)
            case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .unassigned:
                out += "⟨U+" + String(format: "%04X", u.value) + "⟩"
            default: out.unicodeScalars.append(u)
            }
        }
        return out
    }

    /// PermissionRequest 훅의 표준 출력. pass 는 아무것도 내지 않는다 (평소처럼 터미널에서 묻는다)
    static func output(_ answer: Answer) -> String? {
        guard answer != .pass else { return nil }
        var decision: [String: Any] = ["behavior": answer.rawValue]
        if answer == .deny { decision["message"] = "The user denied this request from Flick." }
        let root: [String: Any] = ["hookSpecificOutput": ["hookEventName": "PermissionRequest", "decision": decision] as [String: Any]]
        return (try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])).map { String(decoding: $0, as: UTF8.self) }
    }
}

/// Claude Code 가 답을 마쳤을 때 flick-agent 가 Flick 의 미니 대화창에 건네는 것 (이벤트 폴더의 <id>.chat, 나만 읽기).
/// Flick 은 읽자마자 지우고 <id>.ack 로 받았다고 알린다. 사용자가 보낸 말은 <id>.answer 로 온다 (빈 파일 = 창을 닫음).
struct AgentChat: Codable, Equatable {
    var id: String
    var session: String
    /// Claude 의 마지막 답
    var reply: String
    var cwd: String
    var app: String?
    var tty: String?
    /// 기다리는 flick-agent
    var pid: Int32
    var time: Date

    static let maxReply = 20_000
    static let maxPrompt = 2_000

    static func make(fromHook json: [String: Any], app: String?, tty: String?, pid: Int32, now: Date) -> AgentChat? {
        guard AgentRules.nonEmpty(json["cursor_version"]) == nil,
              json["hook_event_name"] as? String == "Stop",
              let session = AgentRules.nonEmpty(json["session_id"]),
              let reply = AgentRules.nonEmpty(json["last_assistant_message"]) else { return nil }
        return AgentChat(id: UUID().uuidString, session: session, reply: cut(reply, maxReply),
                         cwd: AgentRules.nonEmpty(json["cwd"]) ?? "", app: app, tty: tty, pid: pid, time: now)
    }

    /// UserPromptSubmit 의 시킨 말. 창에서 보낸 말로 깨어난 것은 <task-notification> 으로 오므로 nil
    static func prompt(_ json: [String: Any]) -> String? {
        guard let text = AgentRules.nonEmpty((json["prompt"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)),
              !text.hasPrefix("<task-notification>") else { return nil }
        return cut(text, maxPrompt)
    }

    private static func cut(_ text: String, _ max: Int) -> String { text.count > max ? text.prefix(max) + "…" : text }

    /// 종료 코드 2 와 함께 내보내면 Claude Code 가 쉬던 세션을 깨워 이 글을 읽는다 (asyncRewake 훅)
    static func output(_ text: String) -> String {
        "The user replied from Flick's mini chat window on this Mac. This is their next message, handle it like any message they type:\n\n" + text
    }

    /// `claude -p "…"` 처럼 한 번 답하고 끝나는 실행. 훅이 끝나길 기다리느라 늦어지므로 대화창을 띄우지 않는다
    static func isOneShot(_ argv: [String]) -> Bool {
        (argv.contains("-p") || argv.contains("--print"))
            && !argv.contains("--input-format=stream-json")
            && !zip(argv, argv.dropFirst()).contains { $0 == "--input-format" && $1 == "stream-json" }
    }
}
