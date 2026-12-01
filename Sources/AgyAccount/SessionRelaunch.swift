import Darwin
import Foundation

// 切换账号时一起切换还开着的 agy 会话（CHX-26）。只做 Ghostty：在原面板结束旧会话，再用新账号重新打开，
// 有对话 ID 的接着原对话。每个会话由用户选，默认不切换。其他终端、拿不准的会话跳过并说明原因。

public enum RelaunchSessionState: String, Equatable, Sendable {
    case running = "r"
    case idle = "i"
    case blank = "b"
}

enum RelaunchSkipReason: Equatable {
    case notInteractive
    case launchedFromSession
    case background
    case noConversation
    case notInShell
    case notInGhostty
    case ghosttyTooOld
    case ghosttyScriptingOff
    case ghosttyNotPermitted
    case ghosttyPaneMissing
    case unsafeArguments

    var key: TextKey {
        switch self {
        case .notInteractive:
            return .relaunchSkipNotInteractive
        case .launchedFromSession:
            return .relaunchSkipLaunchedHere
        case .background:
            return .relaunchSkipBackground
        case .noConversation:
            return .relaunchSkipNoConversation
        case .notInShell:
            return .relaunchSkipNotInShell
        case .notInGhostty:
            return .relaunchSkipNotInGhostty
        case .ghosttyTooOld:
            return .relaunchSkipGhosttyTooOld
        case .ghosttyScriptingOff:
            return .relaunchSkipGhosttyScriptingOff
        case .ghosttyNotPermitted:
            return .relaunchSkipGhosttyNotPermitted
        case .ghosttyPaneMissing:
            return .relaunchSkipGhosttyPaneMissing
        case .unsafeArguments:
            return .relaunchSkipUnsafeArguments
        }
    }
}

struct RelaunchCandidate: Equatable {
    var process: TrackedProcess
    var state: RelaunchSessionState
    var conversationID: String?
    var label: String
    var directory: String
    // 在原面板里输入的那一行。
    var command: String
    var shell: TrackedProcess
    var shellGroup: Int32
    var tty: String
    var ghostty: Int32
    var terminal: String

    var token: String {
        RelaunchToken(process: process, state: state).text
    }
}

struct RelaunchSkip: Equatable {
    var label: String
    var reason: RelaunchSkipReason
}

enum RelaunchVerdict: Equatable {
    case candidate(RelaunchCandidate)
    case skip(RelaunchSkip)
}

struct RelaunchSurvey: Equatable {
    var candidates: [RelaunchCandidate] = []
    var skipped: [RelaunchSkip] = []
}

enum RelaunchResumeOutcome: Equatable {
    case resumed
    case shellNotReady
    case typingFailed(String)
}

struct RelaunchResult: Equatable {
    var candidate: RelaunchCandidate
    var outcome: RelaunchResumeOutcome
}

// 面板和终端里显示过的会话按进程认，不按对话 ID 认：选择期间会话里 /resume 换了对话，
// 或者空白会话发出了第一条消息，仍然认得出来。最后一段是显示时的状态。
struct RelaunchToken: Hashable {
    var process: TrackedProcess
    var state: RelaunchSessionState

    var text: String {
        "\(process.pid).\(process.startSec).\(process.startUsec).\(state.rawValue)"
    }

    init(process: TrackedProcess, state: RelaunchSessionState) {
        self.process = process
        self.state = state
    }

    init?(_ text: String) {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 4,
              let pid = Int32(parts[0]), pid > 0,
              let seconds = UInt64(parts[1]),
              let micros = UInt64(parts[2]),
              let state = RelaunchSessionState(rawValue: parts[3])
        else {
            return nil
        }
        process = TrackedProcess(pid: pid, startSec: seconds, startUsec: micros)
        self.state = state
    }
}

// 面板上显示的一行。指令以 relaunchNeedsChoice 退出时，details 里依次是名字、邮箱，然后每个会话四项：
// 令牌、显示名、状态、目录。面板把令牌原样带回来，不解析它。
public struct RelaunchPromptItem: Equatable, Identifiable, Sendable {
    public var token: String
    public var label: String
    public var state: RelaunchSessionState
    public var directory: String

    public var id: String { token }
}

public enum RelaunchPromptDetails {
    public static func decode(_ details: [String]) -> (name: String, email: String, items: [RelaunchPromptItem])? {
        guard details.count >= 2, (details.count - 2) % 4 == 0 else {
            return nil
        }
        var items: [RelaunchPromptItem] = []
        var index = 2
        while index < details.count {
            guard let state = RelaunchSessionState(rawValue: details[index + 2]) else {
                return nil
            }
            items.append(RelaunchPromptItem(
                token: details[index],
                label: details[index + 1],
                state: state,
                directory: details[index + 3]
            ))
            index += 4
        }
        return items.isEmpty ? nil : (details[0], details[1], items)
    }

    static func encode(name: String, email: String, candidates: [RelaunchCandidate]) -> [String] {
        [name, email] + candidates.flatMap { [$0.token, $0.label, $0.state.rawValue, $0.directory] }
    }
}

// 重新打开时沿用原来的启动参数。认识的参数才保留，恢复对话用的那几个换成 --conversation=<id>；
// 有不认识的参数、位置参数，或者参数里有单引号、反斜杠、控制字符，就不重启这个会话。
enum AgyRelaunchArguments {
    static let keptValueFlags: Set<String> = ["add-dir", "agent", "effort", "mode", "model", "project", "settings", "log-file"]
    static let keptBoolFlags: Set<String> = [
        "sandbox", "dangerously-skip-permissions", "remote-agent", "remote-control", "disable-slash-commands",
    ]
    static let droppedValueFlags: Set<String> = ["conversation", "r", "resume", "i", "prompt-interactive"]
    static let droppedBoolFlags: Set<String> = ["c", "continue", "new-project"]
    static let resumeFlags: Set<String> = ["c", "continue", "conversation", "r", "resume", "i", "prompt-interactive"]

    struct Parsed: Equatable {
        // nil 表示无法安全还原。
        var kept: [String]?
        var hadResume: Bool
    }

    static func parse(_ arguments: [String]) -> Parsed {
        var kept: [String] = []
        var hadResume = false
        var unsafe = false
        var rest = arguments.dropFirst()
        while let argument = rest.popFirst() {
            guard argument.hasPrefix("-"), argument != "-", argument != "--" else {
                unsafe = true
                continue
            }
            let body = argument.hasPrefix("--") ? argument.dropFirst(2) : argument.dropFirst()
            let name: String
            let inline: Bool
            if let equals = body.firstIndex(of: "=") {
                name = String(body[..<equals])
                inline = true
            } else {
                name = String(body)
                inline = false
            }
            if resumeFlags.contains(name) {
                hadResume = true
            }
            if keptValueFlags.contains(name) {
                if inline {
                    kept.append(argument)
                } else if let value = rest.popFirst() {
                    kept += [argument, value]
                } else {
                    unsafe = true
                }
            } else if keptBoolFlags.contains(name) {
                kept.append(argument)
            } else if droppedValueFlags.contains(name) {
                if !inline, rest.popFirst() == nil {
                    unsafe = true
                }
            } else if !droppedBoolFlags.contains(name) {
                unsafe = true
            }
        }
        return Parsed(kept: unsafe ? nil : kept, hadResume: hadResume)
    }

    // dataDirectory 不为空时，在命令前面加上 ANTIGRAVITY_CLI_DATA_DIR=<目录>：会话是带着这个环境变量启动的，
    // 原来那个 shell 里没有它，不加的话重新打开的 agy 找不到这段对话。变量名不加引号，只给值加。
    static func commandLine(program: String, kept: [String], conversation: String?, dataDirectory: String? = nil) -> String? {
        if let conversation, !isValidConversationID(conversation) {
            return nil
        }
        let words = [program] + kept + (conversation.map { ["--conversation=\($0)"] } ?? [])
        var quoted: [String] = []
        if let dataDirectory {
            guard let value = shellWord(dataDirectory) else {
                return nil
            }
            quoted.append("ANTIGRAVITY_CLI_DATA_DIR=" + value)
        }
        for word in words {
            guard let safe = shellWord(word) else {
                return nil
            }
            quoted.append(safe)
        }
        return quoted.joined(separator: " ")
    }

    // 单引号在 zsh、bash、fish 里都一样。里面本来就有单引号或反斜杠的不处理，整个会话跳过。
    static func shellWord(_ word: String) -> String? {
        guard !word.isEmpty else {
            return nil
        }
        let scalars = word.unicodeScalars
        if scalars.contains(where: { $0 == "'" || $0 == "\\" || $0.value < 0x20 || $0.value == 0x7f }) {
            return nil
        }
        // 开头的 = 会被 zsh 当成 =命令 展开，开头的 % 在 fish 里也有特殊含义，所以这两种也括起来。
        let plain = scalars.allSatisfy { scalar in
            scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || "_@%+=:,./-".unicodeScalars.contains(scalar))
        } && !["=", "%"].contains(scalars.first)
        return plain ? word : "'" + word + "'"
    }
}

// 只读会话库判断是不是正在执行任务。读不出来、表结构不认识，都按正在运行处理：拿不准就让用户选。
enum ConversationActivity {
    // CortexStepStatus：PENDING、RUNNING、GENERATING、WAITING（含等权限确认）、QUEUED。
    static let activeStatuses: Set<Int> = [1, 2, 8, 9, 11]
    static let recentSteps = 20

    static func isRunning(
        conversation: String,
        root: URL,
        reader: AntigravityDatabaseReader = .shared,
        now: Date = Date()
    ) -> Bool {
        let conversations = root.appendingPathComponent("conversations", isDirectory: true)
        let database = conversations.appendingPathComponent("\(conversation).db")
        guard let statuses = reader.recentStepStatuses(at: database, limit: recentSteps) else {
            return true
        }
        if statuses.contains(where: activeStatuses.contains) {
            return true
        }
        let summaries = root.appendingPathComponent("conversation_summaries.db")
        if reader.readConversationSummaries(at: summaries)[conversation]?.notFullyIdle == true {
            return true
        }
        // 子代理的会话库已经删掉了就不看；还在却读不出来，按正在运行处理。
        for child in reader.readConversationChildren(at: summaries)[conversation] ?? [] {
            let childDatabase = conversations.appendingPathComponent("\(child).db")
            guard FileManager.default.fileExists(atPath: childDatabase.path) else {
                continue
            }
            guard let childStatuses = reader.recentStepStatuses(at: childDatabase, limit: recentSteps) else {
                return true
            }
            if childStatuses.contains(where: activeStatuses.contains) {
                return true
            }
        }
        let wal = URL(fileURLWithPath: database.path + "-wal")
        if let modified = (try? FileManager.default.attributesOfItem(atPath: wal.path))?[.modificationDate] as? Date,
           now.timeIntervalSince(modified) < 2
        {
            return true
        }
        return false
    }
}

struct RelaunchContext {
    var selfPID: Int32
    var selfAncestors: Set<Int32>
    var home: URL
    var isGhostty: (ScannedProcess) -> Bool
    var panes: (Int32) -> GhosttyPanes
    var running: (String, URL) -> Bool
    var title: (String, URL) -> String?
}

enum RelaunchPlanner {
    static let shells: Set<String> = ["zsh", "bash", "fish"]
    // agy 和 Ghostty 之间只允许出现这些进程。tmux、ssh、screen 之类都不行。
    static let passThrough: Set<String> = ["zsh", "bash", "fish", "sh", "dash", "ksh", "login"]
    static let subcommands: Set<String> = [
        "acp", "agent", "agents", "changelog", "conversations", "help", "install", "mcp", "mic-serve", "models",
        "plugin", "plugins", "remote-control", "update",
    ]
    static let printFlags: Set<String> = ["p", "print", "prompt"]

    static func survey(_ snapshots: [AgySessionSnapshot], context: RelaunchContext) -> RelaunchSurvey {
        var survey = RelaunchSurvey()
        for snapshot in snapshots {
            switch classify(snapshot, context: context) {
            case .candidate(let candidate):
                survey.candidates.append(candidate)
            case .skip(let skip):
                survey.skipped.append(skip)
            case nil:
                break
            }
        }
        return survey
    }

    // 返回 nil 表示不用提：本进程自己拉起的 agy（新增账号时登录用的那一个）。
    static func classify(_ snapshot: AgySessionSnapshot, context: RelaunchContext) -> RelaunchVerdict? {
        let agy = snapshot.agy
        if snapshot.ancestors.contains(where: { $0.pid == context.selfPID }) {
            return nil
        }
        let validLocks = snapshot.presenceLocks.filter { isValidConversationID(conversationID(fromLock: $0)) }
        let conversation = snapshot.presenceLocks.count == 1 && validLocks.count == 1
            ? conversationID(fromLock: validLocks[0])
            : nil
        let root = validLocks.first.map(dataRoot(fromLock:))
        let label = displayName(snapshot, conversation: conversation, root: root, context: context)
        func skip(_ reason: RelaunchSkipReason) -> RelaunchVerdict {
            .skip(RelaunchSkip(label: label, reason: reason))
        }

        let arguments = agy.arguments
        if snapshot.tty == nil || arguments.dropFirst().first.map(subcommands.contains) == true
            || arguments.dropFirst().contains(where: isPrintFlag)
        {
            return skip(.notInteractive)
        }
        if context.selfAncestors.contains(agy.pid) {
            return skip(.launchedFromSession)
        }
        if agy.group != agy.terminalGroup {
            return skip(.background)
        }
        let parsed = AgyRelaunchArguments.parse(arguments)
        let blank = snapshot.presenceLocks.isEmpty && !parsed.hadResume
        guard blank || (conversation != nil && root != nil) else {
            return skip(.noConversation)
        }
        guard let shell = snapshot.ancestors.first, shells.contains(shell.executableName),
              !shell.arguments.dropFirst().contains(where: isCommandFlag)
        else {
            return skip(.notInShell)
        }
        guard let ghostty = snapshot.ancestors.dropFirst().first(where: { !passThrough.contains($0.executableName) }),
              context.isGhostty(ghostty)
        else {
            return skip(.notInGhostty)
        }
        let panes: [GhosttyPane]
        switch context.panes(ghostty.pid) {
        case .unavailable(let reason):
            return skip(reason)
        case .panes(let all):
            panes = all
        }
        let matching = panes.filter { $0.tty == snapshot.tty }
        guard matching.count == 1 else {
            return skip(.ghosttyPaneMissing)
        }
        let defaultRoot = context.home.appendingPathComponent(".gemini/antigravity-cli", isDirectory: true)
        let customRoot = root.flatMap { found in
            found.standardizedFileURL.path == defaultRoot.standardizedFileURL.path ? nil : found.standardizedFileURL.path
        }
        guard let kept = parsed.kept,
              let program = arguments.first,
              let command = AgyRelaunchArguments.commandLine(
                  program: program,
                  kept: kept,
                  conversation: conversation,
                  dataDirectory: customRoot
              )
        else {
            return skip(.unsafeArguments)
        }
        let state: RelaunchSessionState
        if let conversation, let root {
            state = context.running(conversation, root) ? .running : .idle
        } else {
            state = .blank
        }
        return .candidate(RelaunchCandidate(
            process: agy.identity,
            state: state,
            conversationID: conversation,
            label: label,
            directory: displayDirectory(snapshot.workingDirectory, home: context.home),
            command: command,
            shell: shell.identity,
            shellGroup: shell.group,
            tty: snapshot.tty ?? "",
            ghostty: ghostty.pid,
            terminal: matching[0].id
        ))
    }

    // 原来那个 shell 还是同一个进程、还是 shell 程序（没有被 exec 换成别的），并且重新拿到了终端前台，才往里输入。
    static func shellIsReady(_ shell: ScannedProcess?, for candidate: RelaunchCandidate) -> Bool {
        guard let shell else {
            return false
        }
        return shell.identity == candidate.shell
            && shells.contains(shell.executableName)
            && shell.terminalGroup == candidate.shellGroup
    }

    static func conversationID(fromLock path: String) -> String {
        URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
    }

    // <数据根>/presence/<cid>.lock。ANTIGRAVITY_CLI_DATA_DIR 改过位置时也能找到对应的会话库。
    static func dataRoot(fromLock path: String) -> URL {
        URL(fileURLWithPath: path).deletingLastPathComponent().deletingLastPathComponent()
    }

    static func displayDirectory(_ path: String?, home: URL) -> String {
        guard let path, !path.isEmpty else {
            return ""
        }
        let homePath = home.standardizedFileURL.path
        if path == homePath {
            return "~"
        }
        if path.hasPrefix(homePath + "/") {
            return printable("~" + path.dropFirst(homePath.count))
        }
        return printable(path)
    }

    // 显示名和目录会原样印到终端上。对话标题是任意文字，里面的 ESC、BEL 这类控制字符换成空格，
    // 免得被终端当成转义序列执行。
    static func printable(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.map { scalar in
            scalar.value < 0x20 || (0x7f ... 0x9f).contains(scalar.value) ? " " : scalar
        }))
    }

    private static func displayName(
        _ snapshot: AgySessionSnapshot,
        conversation: String?,
        root: URL?,
        context: RelaunchContext
    ) -> String {
        if let conversation, let root,
           let title = context.title(conversation, root)?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty
        {
            return shortened(title)
        }
        if snapshot.tty == nil || snapshot.agy.arguments.dropFirst().first.map(subcommands.contains) == true {
            let words = ["agy"] + (snapshot.agy.arguments.dropFirst().first.map { [$0] } ?? [])
            return shortened(words.joined(separator: " ")) + " (pid \(snapshot.agy.pid))"
        }
        if let directory = snapshot.workingDirectory {
            let name = URL(fileURLWithPath: directory).lastPathComponent
            if !name.isEmpty, name != "/" {
                return shortened(name)
            }
        }
        if let conversation {
            return String(conversation.prefix(8))
        }
        return "agy (pid \(snapshot.agy.pid))"
    }

    private static func shortened(_ text: String) -> String {
        let single = printable(text)
        return single.count > 40 ? String(single.prefix(39)) + "…" : single
    }

    private static func isPrintFlag(_ argument: String) -> Bool {
        guard argument.hasPrefix("-") else {
            return false
        }
        let body = argument.hasPrefix("--") ? argument.dropFirst(2) : argument.dropFirst()
        let name = body.split(separator: "=", maxSplits: 1).first.map(String.init) ?? ""
        return printFlags.contains(name)
    }

    // -c，或者 -ic 这样合在一起的短参数：这个 shell 跑完命令就退出，不会等着下一行输入。
    private static func isCommandFlag(_ argument: String) -> Bool {
        argument.hasPrefix("-") && !argument.hasPrefix("--") && argument.dropFirst().contains("c")
    }
}

protocol SessionRelaunching {
    // 扫描并判断所有还开着的 agy。askPermission 为 true 时，可能弹出系统的“自动化”授权窗口。
    func survey(askPermission: Bool) -> RelaunchSurvey
    // 给每个会话发一次 SIGTERM，合计最多等 5 秒。不发 SIGKILL。
    func terminate(_ candidates: [RelaunchCandidate]) -> (exited: [RelaunchCandidate], stuck: [RelaunchCandidate])
    // 等原来的 shell 回到前台，再在原面板里输入命令。
    func resume(_ candidates: [RelaunchCandidate]) -> [RelaunchResult]
    // relaunch on 时请求一次控制 Ghostty 的权限。Ghostty 没在运行时返回 nil。
    func requestPermission() -> AutomationPermission?
}

struct NoopSessionRelauncher: SessionRelaunching {
    func survey(askPermission: Bool) -> RelaunchSurvey {
        RelaunchSurvey()
    }

    func terminate(_ candidates: [RelaunchCandidate]) -> (exited: [RelaunchCandidate], stuck: [RelaunchCandidate]) {
        (candidates, [])
    }

    func resume(_ candidates: [RelaunchCandidate]) -> [RelaunchResult] {
        candidates.map { RelaunchResult(candidate: $0, outcome: .resumed) }
    }

    func requestPermission() -> AutomationPermission? {
        nil
    }
}

struct SystemSessionRelauncher: SessionRelaunching {
    var home: URL
    var automation = GhosttyAutomation()
    var exitWait: TimeInterval = 5
    var shellWait: TimeInterval = 3
    var promptSettle: TimeInterval = 0.3

    func survey(askPermission: Bool) -> RelaunchSurvey {
        let reader = AntigravityDatabaseReader.shared
        var panes: [Int32: GhosttyPanes] = [:]
        var titles: [String: [String: ConversationSummaryRecord]] = [:]
        let me = getpid()
        let context = RelaunchContext(
            selfPID: me,
            selfAncestors: ProcessInspector.ancestorPIDs(of: me),
            home: home,
            isGhostty: { GhosttyApp.isGhostty(path: $0.path) },
            panes: { pid in
                if let known = panes[pid] {
                    return known
                }
                let found = automation.panes(pid: pid, ask: askPermission)
                panes[pid] = found
                return found
            },
            running: { ConversationActivity.isRunning(conversation: $0, root: $1, reader: reader) },
            title: { conversation, root in
                let key = root.path
                if titles[key] == nil {
                    titles[key] = reader.readConversationSummaries(at: root.appendingPathComponent("conversation_summaries.db"))
                }
                return titles[key]?[conversation]?.title
            }
        )
        return RelaunchPlanner.survey(SystemSessionScanner().snapshots(), context: context)
    }

    // 发信号之前就已经没了的会话不算：用户刚好自己关掉了它，不应该再替他打开。
    func terminate(_ candidates: [RelaunchCandidate]) -> (exited: [RelaunchCandidate], stuck: [RelaunchCandidate]) {
        let processes = SystemProcessList()
        let signaled = candidates.filter { candidate in
            processes.isProcessAlive(candidate.process) && kill(candidate.process.pid, SIGTERM) == 0
        }
        let deadline = Date().addingTimeInterval(exitWait)
        var waiting = signaled.filter { processes.isProcessAlive($0.process) }
        while !waiting.isEmpty, Date() < deadline {
            usleep(50_000)
            waiting = waiting.filter { processes.isProcessAlive($0.process) }
        }
        return (signaled.filter { candidate in !waiting.contains(candidate) }, waiting)
    }

    func resume(_ candidates: [RelaunchCandidate]) -> [RelaunchResult] {
        var pending = candidates
        var ready: [RelaunchCandidate] = []
        var results: [RelaunchResult] = []
        let deadline = Date().addingTimeInterval(shellWait)
        while !pending.isEmpty {
            let now = pending.filter { candidate in
                RelaunchPlanner.shellIsReady(ProcessInspector.process(candidate.shell.pid), for: candidate)
            }
            ready += now
            pending.removeAll { now.contains($0) }
            guard !pending.isEmpty, Date() < deadline else {
                break
            }
            usleep(100_000)
        }
        results += pending.map { RelaunchResult(candidate: $0, outcome: .shellNotReady) }
        if !ready.isEmpty {
            usleep(UInt32(promptSettle * 1_000_000))
        }
        for candidate in ready {
            do {
                let foreground = try automation.foregroundGroup(pid: candidate.ghostty, terminal: candidate.terminal)
                guard foreground == candidate.shellGroup,
                      RelaunchPlanner.shellIsReady(ProcessInspector.process(candidate.shell.pid), for: candidate)
                else {
                    results.append(RelaunchResult(candidate: candidate, outcome: .shellNotReady))
                    continue
                }
                try automation.type(candidate.command, pid: candidate.ghostty, terminal: candidate.terminal)
                results.append(RelaunchResult(candidate: candidate, outcome: .resumed))
            } catch let error as GhosttyScriptError {
                results.append(RelaunchResult(candidate: candidate, outcome: .typingFailed(error.detail)))
            } catch {
                results.append(RelaunchResult(candidate: candidate, outcome: .typingFailed("error")))
            }
        }
        return results
    }

    func requestPermission() -> AutomationPermission? {
        guard let pid = GhosttyApp.runningPID() else {
            return nil
        }
        return automation.permission(pid: pid, ask: true)
    }
}
