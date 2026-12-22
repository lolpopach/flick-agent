import Foundation
import Darwin

// flick-agent: 코딩 에이전트 훅(Claude Code·Codex·Cursor·Antigravity, 또는 Codex notify)이 부르는 아주 작은 명령.
// 이벤트 하나를 ~/Library/Application Support/Flick/agent-events/ 에 파일로 쓰고 바로 끝난다.
// 규칙: 언제나 종료 코드 0, 표준 출력에는 아무것도 쓰지 않는다 (Stop 훅이 무언가 출력하면 Claude 가 멈추지 않는다).
// 딱 하나 예외: 허락 창(설정에서 켰을 때만)에서 사용자가 [허락]·[거절]을 직접 누른 Claude Code PermissionRequest.
//   flick-agent claude|codex|cursor|antigravity   (표준 입력 = 훅 JSON)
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

func pref(_ key: String) -> Bool {
    // Flick.app 안에서 돌면 Bundle.main 이 Flick 이라 UserDefaults(suiteName:) 는 거부된다 → CFPreferences 로 직접
    (CFPreferencesCopyAppValue(key as CFString, "dev.personal.flick" as CFString) as? Bool) == true
}

func run() {
    guard let tool else { return }
    // Flick 에서 기능을 꺼 두었으면 아무것도 남기지 않는다
    guard pref("agentAlerts") else { return }
    let input: Data
    if tool == .codex, let last = args.dropFirst(2).last {
        // notify: 표준 입력은 건드리지 않는다 (터미널에 물려 있으면 끝나지 않는다)
        input = Data(last.utf8)
    } else if let data = (try? FileHandle.standardInput.readToEnd()) ?? nil {
        input = data
    } else {
        return
    }
    guard input.count < 1_000_000,
          let json = (try? JSONSerialization.jsonObject(with: input)) as? [String: Any] else { return }
    let from = owner()
    if tool == .claude, json["hook_event_name"] as? String == "PermissionRequest" {
        guard pref("agentApprove"),
              let request = AgentApproval.make(fromHook: json, app: from.app, tty: from.tty, pid: getpid(), now: Date()),
              let output = AgentApproval.output(ask(request)) else { return }
        print(output)
        return
    }
    guard let event = AgentRules.event(fromHook: json, tool: tool, app: from.app, tty: from.tty, now: Date()),
          let data = try? JSONEncoder().encode(event) else { return }
    _ = put(data, as: "\(Int(Date().timeIntervalSince1970 * 1000))-\(getpid()).json")
}

run()
exit(0)
