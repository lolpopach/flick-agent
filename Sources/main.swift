import Foundation
import Darwin

// flick-agent: 코딩 에이전트 훅(Claude Code·Codex·Cursor·Antigravity, 또는 Codex notify)이 부르는 아주 작은 명령.
// 이벤트 하나를 ~/Library/Application Support/Flick/agent-events/ 에 파일로 쓰고 바로 끝난다.
// 규칙: 언제나 종료 코드 0, 표준 출력에는 아무것도 쓰지 않는다 (Stop 훅이 무언가 출력하면 Claude 가 멈추지 않는다).
// 예외는 둘, 모두 Claude Code 이고 설정에서 켰을 때 사용자가 직접 답한 경우만:
//   허락 창에서 [허락]·[거절]을 누른 PermissionRequest → 그 답을 출력
//   미니 대화창에서 보낸 말 → 그 말을 출력하고 종료 코드 2 (쉬던 세션이 깨어나 읽는다)
//   flick-agent claude|codex|cursor|antigravity   (표준 입력 = 훅 JSON)
//   flick-agent claude chat                       (Stop 의 백그라운드 훅: 미니 대화창의 답을 기다린다)
//   flick-agent codex '<JSON>'                    (예전 Codex notify 는 마지막 인자로 준다)

let args = CommandLine.arguments
let tool = args.count > 1 ? AgentTool(rawValue: args[1]) : nil

/// 이 세션을 돌리는 앱 (터미널, Claude 앱, VS Code …)과 터미널 탭: 부모 프로세스를 끝까지 거슬러 올라가며 만난 .app 중
/// 가장 위의 것 (처음 만나는 것은 Claude Code 자체의 내부 claude.app 일 수 있어서 쓰지 않는다), 처음 만난 tty
func owner() -> (app: String?, tty: String?) {
    var pid = getppid()
    var found: String?
    var tty: String?
    for _ in 0..<40 {
        guard pid > 1 else { break }
        var buffer = [CChar](repeating: 0, count: 4096)
        if proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 {
            let path = String(cString: buffer)
            if let r = path.range(of: ".app/") { found = String(path[..<r.lowerBound]) + ".app" }
        }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { break }
        if tty == nil, info.e_tdev != 0, info.e_tdev != UInt32.max,
           let name = devname(dev_t(bitPattern: info.e_tdev), S_IFCHR) {
            let s = String(cString: name)
            if s.hasPrefix("ttys") { tty = s }
        }
        pid = pid_t(info.pbi_ppid)
    }
    return (found, tty)
}

let folder = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/Flick/agent-events", isDirectory: true)

/// 임시 이름으로 다 쓴 뒤 바꿔 넣는다 (나만 읽기)
func put(_ data: Data, as name: String) -> Bool {
    let fm = FileManager.default
    try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
    // Flick 이 오래 꺼져 있어도 쌓이지 않게
    if let count = try? fm.contentsOfDirectory(atPath: folder.path).count, count > 200 { return false }
    let temp = folder.appendingPathComponent(".\(name).tmp")
    guard fm.createFile(atPath: temp.path, contents: data, attributes: [.posixPermissions: 0o600]) else { return false }
    if rename(temp.path, folder.appendingPathComponent(name).path) == 0 { return true }
    try? fm.removeItem(at: temp)
    return false
}

/// Flick 의 허락 창에 물어보고 답을 기다린다. Flick 이 1.5초 안에 받지 않거나 꺼지면 바로 그만둔다 (평소처럼 터미널에서 묻는다)
func ask(_ request: AgentApproval) -> AgentApproval.Answer {
    let file = { (ext: String) in folder.appendingPathComponent("\(request.id).\(ext)") }
    defer { for ext in ["ask", "ack", "answer"] { try? FileManager.default.removeItem(at: file(ext)) } }
    guard let data = try? JSONEncoder().encode(request), put(data, as: "\(request.id).ask") else { return .pass }
    let start = Date()
    var flick: pid_t?
    // 훅 제한 시간(AgentHooks.approvalTimeout 600초)보다 먼저 끝낸다
    while Date().timeIntervalSince(start) < 590, getppid() > 1 {
        if let raw = try? String(contentsOf: file("answer"), encoding: .utf8) { return AgentApproval.Answer(rawValue: raw) ?? .pass }
        if flick == nil { flick = (try? String(contentsOf: file("ack"), encoding: .utf8)).flatMap { pid_t($0) } }
        if let flick {
            if kill(flick, 0) != 0 { return .pass }
        } else if Date().timeIntervalSince(start) > 1.5 {
            return .pass
        }
        usleep(flick == nil ? 50_000 : 150_000)
    }
    return .pass
}

/// 프로세스의 실행 인자 (KERN_PROCARGS2: 개수, 실행 파일 경로, 0 채움, 인자들)
func arguments(of pid: pid_t) -> [String] {
    var mib = [CTL_KERN, KERN_PROCARGS2, pid], size = 0
    guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return [] }
    var bytes = [UInt8](repeating: 0, count: size)
    guard sysctl(&mib, 3, &bytes, &size, nil, 0) == 0, size > 4 else { return [] }
    let count = Int(bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
    let rest = bytes[4..<size].drop { $0 != 0 }.drop { $0 == 0 }
    return rest.split(separator: 0, maxSplits: count, omittingEmptySubsequences: false).prefix(count).map { String(decoding: $0, as: UTF8.self) }
}

func parent(of pid: pid_t) -> pid_t {
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.size)
    return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size ? pid_t(info.pbi_ppid) : 0
}

/// 그 프로세스의 표준 입력이 끊겼는지. SDK 로 띄운 Claude Code 는 입력이 끊긴 뒤에도 백그라운드 훅이 끝나야 닫힌다
func inputClosed(_ pid: pid_t) -> Bool {
    var s = socket_fdinfo()
    let socketSize = Int32(MemoryLayout<socket_fdinfo>.size)
    if proc_pidfdinfo(pid, 0, PROC_PIDFDSOCKETINFO, &s, socketSize) == socketSize { return s.psi.soi_state & 0x20 != 0 } // SS_CANTRCVMORE
    var p = pipe_fdinfo()
    let pipeSize = Int32(MemoryLayout<pipe_fdinfo>.size)
    return proc_pidfdinfo(pid, 0, PROC_PIDFDPIPEINFO, &p, pipeSize) == pipeSize && p.pipeinfo.pipe_peerhandle == 0
}

/// 마지막 답을 미니 대화창에 건네고, 사용자가 보낸 말을 기다린다. Flick 이 1.5초 안에 받지 않거나 꺼지면 바로 그만둔다
func chat(_ json: [String: Any]) -> String? {
    let claude = parent(of: getppid()) // 부모는 훅을 돌리는 sh
    guard claude > 1, !AgentChat.isOneShot(arguments(of: claude)) else { return nil }
    let from = owner()
    guard let turn = AgentChat.make(fromHook: json, app: from.app, tty: from.tty, pid: getpid(), now: Date()),
          let data = try? JSONEncoder().encode(turn) else { return nil }
    let file = { (ext: String) in folder.appendingPathComponent("\(turn.id).\(ext)") }
    defer { for ext in ["chat", "ack", "answer"] { try? FileManager.default.removeItem(at: file(ext)) } }
    guard put(data, as: "\(turn.id).chat") else { return nil }
    let start = Date()
    var flick: pid_t?
    // 훅 제한 시간(AgentHooks.chatTimeout 3600초)보다 먼저 끝낸다
    while Date().timeIntervalSince(start) < 3590, kill(claude, 0) == 0, !inputClosed(claude) {
        if let text = try? String(contentsOf: file("answer"), encoding: .utf8) { return text.isEmpty ? nil : text }
        if flick == nil { flick = (try? String(contentsOf: file("ack"), encoding: .utf8)).flatMap { pid_t($0) } }
        if let flick {
            if kill(flick, 0) != 0 { return nil }
        } else if Date().timeIntervalSince(start) > 1.5 {
            return nil
        }
        usleep(flick == nil ? 50_000 : 300_000)
    }
    return nil
}

func pref(_ key: String) -> Bool {
    // Flick.app 안에서 돌면 Bundle.main 이 Flick 이라 UserDefaults(suiteName:) 는 거부된다 → CFPreferences 로 직접
    (CFPreferencesCopyAppValue(key as CFString, "dev.personal.flick" as CFString) as? Bool) == true
}

/// 종료 코드
func run() -> Int32 {
    guard let tool else { return 0 }
    // Flick 에서 기능을 꺼 두었으면 아무것도 남기지 않는다
    guard pref("agentAlerts") else { return 0 }
    let input: Data
    if tool == .codex, let last = args.dropFirst(2).last {
        // notify: 표준 입력은 건드리지 않는다 (터미널에 물려 있으면 끝나지 않는다)
        input = Data(last.utf8)
    } else if let data = (try? FileHandle.standardInput.readToEnd()) ?? nil {
        input = data
    } else {
        return 0
    }
    guard input.count < 1_000_000,
          let json = (try? JSONSerialization.jsonObject(with: input)) as? [String: Any] else { return 0 }
    if tool == .claude, args.dropFirst(2).first == "chat" {
        guard pref("agentChat"), let text = chat(json) else { return 0 }
        print(AgentChat.output(text))
        return 2
    }
    let from = owner()
    if tool == .claude, json["hook_event_name"] as? String == "PermissionRequest" {
        guard pref("agentApprove"),
              let request = AgentApproval.make(fromHook: json, app: from.app, tty: from.tty, pid: getpid(), now: Date()),
              let output = AgentApproval.output(ask(request)) else { return 0 }
        print(output)
        return 0
    }
    guard var event = AgentRules.event(fromHook: json, tool: tool, app: from.app, tty: from.tty, now: Date()) else { return 0 }
    let name = "\(Int(Date().timeIntervalSince1970 * 1000))-\(getpid()).json"
    if tool == .claude, event.kind == "UserPromptSubmit", pref("agentChat") { event.prompt = AgentChat.prompt(json) }
    guard let data = try? JSONEncoder().encode(event), put(data, as: name) else { return 0 }
    if event.prompt != nil {
        // Flick 이 꺼져 있으면 시킨 말을 파일로 남겨 두지 않는다
        let file = folder.appendingPathComponent(name)
        for _ in 0..<30 where FileManager.default.fileExists(atPath: file.path) { usleep(50_000) }
        event.prompt = nil
        if unlink(file.path) == 0, let data = try? JSONEncoder().encode(event) { _ = put(data, as: name) }
    }
    return 0
}

exit(run())
