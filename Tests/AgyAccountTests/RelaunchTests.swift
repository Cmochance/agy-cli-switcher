import Darwin
import Foundation
import SQLite3
import XCTest
@testable import AgyAccount
@testable import AgyMenuBar

final class ScriptedRelauncher: SessionRelaunching {
    // 依次返回；用完之后一直返回 survey。
    var surveys: [RelaunchSurvey] = []
    var survey = RelaunchSurvey()
    var asked: [Bool] = []
    var terminated: [[RelaunchCandidate]] = []
    var resumed: [[RelaunchCandidate]] = []
    var stuck: Set<Int32> = []
    var outcomes: [Int32: RelaunchResumeOutcome] = [:]
    var permission: AutomationPermission?
    var permissionRequests = 0
    var events: [String] = []
    var onTerminate: (() -> Void)?
    var onSurvey: ((Bool) -> Void)?

    func survey(askPermission: Bool) -> RelaunchSurvey {
        asked.append(askPermission)
        events.append("survey")
        onSurvey?(askPermission)
        return surveys.isEmpty ? survey : surveys.removeFirst()
    }

    func terminate(_ candidates: [RelaunchCandidate]) -> (exited: [RelaunchCandidate], stuck: [RelaunchCandidate]) {
        events.append("terminate")
        terminated.append(candidates)
        onTerminate?()
        return (
            candidates.filter { !stuck.contains($0.process.pid) },
            candidates.filter { stuck.contains($0.process.pid) }
        )
    }

    func resume(_ candidates: [RelaunchCandidate]) -> [RelaunchResult] {
        events.append("resume")
        resumed.append(candidates)
        return candidates.map { RelaunchResult(candidate: $0, outcome: outcomes[$0.process.pid] ?? .resumed) }
    }

    func requestPermission() -> AutomationPermission? {
        permissionRequests += 1
        return permission
    }
}

private let conversationA = "f8588e83-9372-4137-afb8-2d5618b846f9"
private let conversationB = "0b06d3e5-1111-4222-8333-944455556666"

func relaunchCandidate(
    _ pid: Int32,
    _ state: RelaunchSessionState,
    conversation: String? = conversationA,
    label: String = "修复登录"
) -> RelaunchCandidate {
    RelaunchCandidate(
        process: TrackedProcess(pid: pid, startSec: 1_764_590_000, startUsec: 12),
        state: state,
        conversationID: state == .blank ? nil : conversation,
        label: label,
        directory: "~/proj",
        command: state == .blank ? "agy" : "agy --conversation=\(conversation ?? "")",
        shell: TrackedProcess(pid: pid - 1, startSec: 1_764_580_000, startUsec: 0),
        shellGroup: pid - 1,
        tty: "/dev/ttys00\(pid % 10)",
        ghostty: 100,
        terminal: "T\(pid)"
    )
}

final class RelaunchTests: XCTestCase {
    // MARK: 解析

    func testSwitchParsesTheHiddenRelaunchFlags() throws {
        func change(_ arguments: [String]) throws -> (String, RelaunchRequest)? {
            if case .change(let name, let request, _) = try parse(arguments) {
                return (name, request)
            }
            return nil
        }
        if case .change(_, .chosen([]), let expecting) = try parse(["switch", "--", "bob", "--relaunch", "chosen", "--expect", "bob@example.com"]) {
            XCTAssertEqual(expecting, "bob@example.com")
        } else {
            XCTFail("--expect")
        }
        XCTAssertThrowsError(try parse(["switch", "bob", "--expect"]))
        XCTAssertEqual(try change(["switch", "bob"])?.1, .decideHere)
        XCTAssertEqual(try change(["switch", "--", "add"])?.0, "add")
        XCTAssertEqual(try change(["switch", "--", "bob", "--relaunch", "ask"])?.1, .ask)
        XCTAssertEqual(try change(["switch", "--", "bob", "--relaunch", "chosen"])?.1, .chosen([]))
        XCTAssertEqual(
            try change(["switch", "--", "bob", "--relaunch", "chosen", "--restart", "12.3.4.i", "--restart", "13.3.4.r"])?.1,
            .chosen(["12.3.4.i", "13.3.4.r"])
        )
        if case .add(let handoff) = try parse(["switch", "add"]) {
            XCTAssertFalse(handoff)
        } else {
            XCTFail("switch add")
        }
        for bad in [
            ["switch", "bob", "extra"],
            ["switch", "add", "--relaunch", "ask"],
            ["switch", "bob", "--relaunch"],
            ["switch", "bob", "--relaunch", "maybe"],
            ["switch", "bob", "--relaunch", "ask", "--restart", "1.2.3.i"],
            ["switch", "bob", "--restart", "1.2.3.i"],
            ["switch", "bob", "--relaunch", "chosen", "--restart", "nonsense"],
            ["relaunch", "maybe"],
        ] {
            XCTAssertThrowsError(try parse(bad), bad.joined(separator: " "))
        }
        if case .relaunchStatus = try parse(["relaunch"]) {} else { XCTFail("relaunch") }
        if case .relaunchSet(true) = try parse(["relaunch", "on"]) {} else { XCTFail("relaunch on") }
        if case .relaunchSet(false) = try parse(["relaunch", "off"]) {} else { XCTFail("relaunch off") }
    }

    func testTokensAndPanelDetailsRoundTrip() throws {
        let running = relaunchCandidate(203, .running)
        let blank = relaunchCandidate(303, .blank, label: "notes")
        XCTAssertEqual(running.token, "203.1764590000.12.r")
        XCTAssertEqual(RelaunchToken(running.token), RelaunchToken(process: running.process, state: .running))
        for bad in ["", "1.2.3", "1.2.3.x", "0.1.2.i", "a.b.c.i", "1.2.3.i.5"] {
            XCTAssertNil(RelaunchToken(bad), bad)
        }
        let details = RelaunchPromptDetails.encode(name: "bob", email: "bob@example.com", candidates: [running, blank])
        let decoded = try XCTUnwrap(RelaunchPromptDetails.decode(details))
        XCTAssertEqual(decoded.name, "bob")
        XCTAssertEqual(decoded.email, "bob@example.com")
        XCTAssertEqual(decoded.items, [
            RelaunchPromptItem(token: running.token, label: "修复登录", state: .running, directory: "~/proj"),
            RelaunchPromptItem(token: blank.token, label: "notes", state: .blank, directory: "~/proj"),
        ])
        XCTAssertNil(RelaunchPromptDetails.decode(["bob", "bob@example.com"]))
        XCTAssertNil(RelaunchPromptDetails.decode(["bob", "bob@example.com", "t", "l", "x", "d"]))
    }

    // MARK: 启动参数

    func testLaunchArgumentsAreRestoredOrRefused() {
        func parsed(_ arguments: [String]) -> AgyRelaunchArguments.Parsed {
            AgyRelaunchArguments.parse(arguments)
        }
        XCTAssertEqual(parsed(["agy"]), .init(kept: [], hadResume: false))
        XCTAssertEqual(
            parsed(["agy", "--conversation=\(conversationA)", "--model", "gemini 4", "--sandbox"]),
            .init(kept: ["--model", "gemini 4", "--sandbox"], hadResume: true)
        )
        XCTAssertEqual(parsed(["agy", "-c", "--mode=plan"]), .init(kept: ["--mode=plan"], hadResume: true))
        XCTAssertEqual(parsed(["agy", "-r", conversationA, "--effort", "high"]), .init(kept: ["--effort", "high"], hadResume: true))
        XCTAssertEqual(parsed(["agy", "--new-project", "-add-dir", "/tmp/x"]), .init(kept: ["-add-dir", "/tmp/x"], hadResume: false))
        XCTAssertEqual(parsed(["agy", "-i", "hello"]).hadResume, true)
        for unsafe in [["agy", "-p", "hi"], ["agy", "--unknown"], ["agy", "acp"], ["agy", "--model"], ["agy", "--", "x"]] {
            XCTAssertNil(parsed(unsafe).kept, unsafe.joined(separator: " "))
        }

        XCTAssertEqual(
            AgyRelaunchArguments.commandLine(program: "agy", kept: ["--model", "gemini 4"], conversation: conversationA),
            "agy --model 'gemini 4' --conversation=\(conversationA)"
        )
        XCTAssertEqual(AgyRelaunchArguments.commandLine(program: "/Users/me/.local/bin/agy", kept: [], conversation: nil), "/Users/me/.local/bin/agy")
        XCTAssertNil(AgyRelaunchArguments.commandLine(program: "agy", kept: [], conversation: "bad;rm"))
        for word in ["it's", "a\\b", "a\nb", "a\u{7f}", ""] {
            XCTAssertNil(AgyRelaunchArguments.shellWord(word), word)
        }
        XCTAssertEqual(AgyRelaunchArguments.shellWord("$HOME/x"), "'$HOME/x'")
        // zsh 会把开头的 =foo 展开成命令路径，fish 对开头的 % 也有特殊处理。
        XCTAssertEqual(AgyRelaunchArguments.shellWord("=foo"), "'=foo'")
        XCTAssertEqual(AgyRelaunchArguments.shellWord("%self"), "'%self'")
        XCTAssertEqual(AgyRelaunchArguments.shellWord("a=b%c"), "a=b%c")
        XCTAssertEqual(AgyRelaunchArguments.shellWord("--mode=plan"), "--mode=plan")
    }

    func testProcessArgumentsAreReadFromTheKernelLayout() {
        var bytes = withUnsafeBytes(of: Int32(2).littleEndian) { Array($0) }
        bytes += Array("/Users/me/.local/bin/agy".utf8) + [0, 0, 0]
        bytes += Array("agy".utf8) + [0] + Array("--model".utf8) + [0]
        bytes += Array("TERM_PROGRAM=ghostty".utf8) + [0]
        XCTAssertEqual(ProcessInspector.parseProcessArguments(bytes), ["agy", "--model"])
        XCTAssertNil(ProcessInspector.parseProcessArguments([1, 0]))
    }

    // MARK: 判断规则

    private let home = URL(fileURLWithPath: "/home/me", isDirectory: true)
    private let lock = "/home/me/.gemini/antigravity-cli/presence/\(conversationA).lock"

    private func process(
        _ pid: Int32,
        _ path: String?,
        _ arguments: [String],
        parent: Int32,
        group: Int32? = nil,
        terminalGroup: Int32 = 0
    ) -> ScannedProcess {
        ScannedProcess(
            identity: TrackedProcess(pid: pid, startSec: 10, startUsec: UInt64(pid)),
            parent: parent,
            group: group ?? pid,
            terminalDevice: 3,
            terminalGroup: terminalGroup,
            path: path,
            arguments: arguments
        )
    }

    private var ghostty: ScannedProcess {
        process(100, "/Applications/Ghostty.app/Contents/MacOS/ghostty", ["ghostty"], parent: 1)
    }

    private var login: ScannedProcess {
        process(101, "/usr/bin/login", ["/usr/bin/login", "-flp", "me", "/bin/bash", "--noprofile", "--norc", "-c", "exec -l /bin/zsh"], parent: 100)
    }

    private var shell: ScannedProcess {
        process(102, "/bin/zsh", ["-/bin/zsh"], parent: 101)
    }

    private func session(
        _ arguments: [String] = ["agy"],
        locks: [String]? = nil,
        tty: String? = "/dev/ttys003",
        terminalGroup: Int32 = 103,
        ancestors: [ScannedProcess]? = nil
    ) -> AgySessionSnapshot {
        AgySessionSnapshot(
            agy: process(103, "/home/me/.local/bin/agy", arguments, parent: 102, terminalGroup: terminalGroup),
            tty: tty,
            presenceLocks: locks ?? [lock],
            workingDirectory: "/home/me/proj",
            ancestors: ancestors ?? [shell, login, ghostty]
        )
    }

    private func context(
        running: Bool = false,
        panes: GhosttyPanes = .panes([GhosttyPane(id: "T1", tty: "/dev/ttys003"), GhosttyPane(id: "T2", tty: "/dev/ttys004")]),
        selfAncestors: Set<Int32> = [],
        selfPID: Int32 = 999
    ) -> RelaunchContext {
        RelaunchContext(
            selfPID: selfPID,
            selfAncestors: selfAncestors,
            home: home,
            isGhostty: { $0.pid == 100 },
            panes: { _ in panes },
            running: { conversation, root in
                XCTAssertEqual(conversation, conversationA)
                XCTAssertEqual(root.path, "/home/me/.gemini/antigravity-cli")
                return running
            },
            title: { _, _ in "修复登录" }
        )
    }

    private func verdict(_ snapshot: AgySessionSnapshot, _ context: RelaunchContext) -> RelaunchVerdict? {
        RelaunchPlanner.classify(snapshot, context: context)
    }

    private func skipped(_ snapshot: AgySessionSnapshot, _ context: RelaunchContext) -> RelaunchSkipReason? {
        if case .skip(let skip) = verdict(snapshot, context) {
            return skip.reason
        }
        return nil
    }

    func testGhosttySessionsBecomeCandidatesWithTheirState() throws {
        guard case .candidate(let idle) = verdict(session(["agy", "--model", "gemini-4"]), context()) else {
            return XCTFail("idle")
        }
        XCTAssertEqual(idle.state, .idle)
        XCTAssertEqual(idle.conversationID, conversationA)
        XCTAssertEqual(idle.label, "修复登录")
        XCTAssertEqual(idle.directory, "~/proj")
        XCTAssertEqual(idle.command, "agy --model gemini-4 --conversation=\(conversationA)")
        XCTAssertEqual(idle.terminal, "T1")
        XCTAssertEqual(idle.ghostty, 100)
        XCTAssertEqual(idle.shell.pid, 102)
        XCTAssertEqual(idle.shellGroup, 102)

        guard case .candidate(let running) = verdict(session(), context(running: true)) else {
            return XCTFail("running")
        }
        XCTAssertEqual(running.state, .running)

        // 还没发过消息：没有 presence 锁，也没有恢复参数。按原来的参数重新打开，显示名用目录名。
        guard case .candidate(let blank) = verdict(session(["agy", "--mode", "plan"], locks: []), context()) else {
            return XCTFail("blank")
        }
        XCTAssertEqual(blank.state, .blank)
        XCTAssertNil(blank.conversationID)
        XCTAssertEqual(blank.command, "agy --mode plan")
        XCTAssertEqual(blank.label, "proj")

        // shell 里又开了一层 shell 也可以。
        let inner = process(110, "/bin/bash", ["bash"], parent: 102)
        var nested = session(ancestors: [inner, shell, login, ghostty])
        nested.agy.parent = 110
        guard case .candidate(let deeper) = verdict(nested, context()) else {
            return XCTFail("nested")
        }
        XCTAssertEqual(deeper.shell.pid, 110)
    }

    // 会话是带着 ANTIGRAVITY_CLI_DATA_DIR 启动的：重新打开时把这个目录带上，不然找不到原来的对话。
    func testACustomDataDirectoryTravelsWithTheCommand() {
        let custom = "/home/me/work data/presence/\(conversationA).lock"
        var context = context()
        context.running = { _, root in
            XCTAssertEqual(root.path, "/home/me/work data")
            return false
        }
        guard case .candidate(let moved) = verdict(session(locks: [custom]), context) else {
            return XCTFail("custom root")
        }
        XCTAssertEqual(moved.command, "ANTIGRAVITY_CLI_DATA_DIR='/home/me/work data' agy --conversation=\(conversationA)")
        guard case .candidate(let usual) = verdict(session(), self.context()) else {
            return XCTFail("default root")
        }
        XCTAssertFalse(usual.command.contains("ANTIGRAVITY_CLI_DATA_DIR"))
    }

    func testSessionsThatCannotBeRestartedAreSkippedWithAReason() {
        XCTAssertEqual(skipped(session(tty: nil), context()), .notInteractive)
        XCTAssertEqual(skipped(session(["agy", "acp"], locks: []), context()), .notInteractive)
        XCTAssertEqual(skipped(session(["agy", "-p", "hi"]), context()), .notInteractive)
        XCTAssertEqual(skipped(session(), context(selfAncestors: [103])), .launchedFromSession)
        XCTAssertEqual(skipped(session(terminalGroup: 555), context()), .background)
        XCTAssertEqual(skipped(session(["agy", "-c"], locks: []), context()), .noConversation)
        XCTAssertEqual(
            skipped(session(locks: [lock, "/home/me/.gemini/antigravity-cli/presence/\(conversationB).lock"]), context()),
            .noConversation
        )
        let oneShot = process(102, "/bin/zsh", ["zsh", "-ic", "agy"], parent: 101)
        XCTAssertEqual(skipped(session(ancestors: [oneShot, login, ghostty]), context()), .notInShell)
        XCTAssertEqual(skipped(session(ancestors: [login, ghostty]), context()), .notInShell)
        let tmux = process(120, "/opt/homebrew/bin/tmux", ["tmux"], parent: 1)
        XCTAssertEqual(skipped(session(ancestors: [shell, tmux]), context()), .notInGhostty)
        let terminal = process(130, "/System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal", ["Terminal"], parent: 1)
        XCTAssertEqual(skipped(session(ancestors: [shell, login, terminal]), context()), .notInGhostty)
        XCTAssertEqual(skipped(session(), context(panes: .unavailable(.ghosttyTooOld))), .ghosttyTooOld)
        XCTAssertEqual(skipped(session(), context(panes: .unavailable(.ghosttyNotPermitted))), .ghosttyNotPermitted)
        XCTAssertEqual(skipped(session(), context(panes: .panes([GhosttyPane(id: "T2", tty: "/dev/ttys004")]))), .ghosttyPaneMissing)
        XCTAssertEqual(
            skipped(session(), context(panes: .panes([
                GhosttyPane(id: "T1", tty: "/dev/ttys003"), GhosttyPane(id: "T9", tty: "/dev/ttys003"),
            ]))),
            .ghosttyPaneMissing
        )
        XCTAssertEqual(skipped(session(["agy", "--model", "it's"]), context()), .unsafeArguments)
        XCTAssertEqual(skipped(session(["agy", "--brand-new-flag"]), context()), .unsafeArguments)

        // 本进程自己拉起的 agy（新增账号时登录用的那一个）不提。
        XCTAssertNil(verdict(session(), context(selfPID: 102)))

        if case .skip(let skip) = verdict(session(["agy", "acp"], locks: [], tty: nil), context()) {
            XCTAssertEqual(skip.label, "agy acp (pid 103)")
        } else {
            XCTFail("acp label")
        }
    }

    func testLabelsAndDirectoriesNeverCarryTerminalControlCharacters() {
        var context = context()
        context.title = { _, _ in "\u{1B}]52;c;ZXZpbA==\u{07}修复\u{9B}登录" }
        guard case .candidate(let titled) = verdict(session(), context) else {
            return XCTFail("titled")
        }
        XCTAssertEqual(titled.label, " ]52;c;ZXZpbA== 修复 登录")
        XCTAssertEqual(RelaunchPlanner.displayDirectory("/home/me/a\u{1B}[8mb", home: home), "~/a [8mb")
        XCTAssertFalse(titled.label.unicodeScalars.contains { $0.value < 0x20 || (0x7f ... 0x9f).contains($0.value) })
    }

    func testTheShellMustStillBeTheSameShellInTheForeground() {
        let ready = relaunchCandidate(203, .idle)
        func shell(path: String = "/bin/zsh", start: UInt64 = 1_764_580_000, group: Int32 = 202) -> ScannedProcess {
            ScannedProcess(
                identity: TrackedProcess(pid: 202, startSec: start, startUsec: 0),
                parent: 1,
                group: 202,
                terminalDevice: 3,
                terminalGroup: group,
                path: path,
                arguments: ["-zsh"]
            )
        }
        XCTAssertTrue(RelaunchPlanner.shellIsReady(shell(), for: ready))
        XCTAssertFalse(RelaunchPlanner.shellIsReady(nil, for: ready))
        // agy 还在前台，或者 shell 又起了一个前台任务。
        XCTAssertFalse(RelaunchPlanner.shellIsReady(shell(group: 203), for: ready))
        // 同一个 pid 换成了别的进程。
        XCTAssertFalse(RelaunchPlanner.shellIsReady(shell(start: 9), for: ready))
        // shell 被 exec 成了别的程序（比如 exec vim）。
        XCTAssertFalse(RelaunchPlanner.shellIsReady(shell(path: "/usr/bin/vim"), for: ready))
    }

    // 发 SIGTERM 之前就已经没了的会话不能算“已结束”，否则会替用户把他刚关掉的会话又打开。
    func testSessionsThatAreAlreadyGoneAreNotReopened() {
        var gone = relaunchCandidate(203, .idle)
        gone.process = TrackedProcess(pid: Int32.max - 7, startSec: 1, startUsec: 1)
        let result = SystemSessionRelauncher(home: home, exitWait: 0.1).terminate([gone])
        XCTAssertEqual(result.exited, [])
        XCTAssertEqual(result.stuck, [])
    }

    // MARK: 运行状态

    func testRunningStateComesFromTheConversationDatabase() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let conversations = root.appendingPathComponent("conversations", isDirectory: true)
        try FileManager.default.createDirectory(at: conversations, withIntermediateDirectories: true)
        let reader = AntigravityDatabaseReader()
        let later = Date().addingTimeInterval(60)

        XCTAssertTrue(ConversationActivity.isRunning(conversation: conversationA, root: root, reader: reader, now: later))

        try writeSteps(conversations.appendingPathComponent("\(conversationA).db"), statuses: [3, 3, 3])
        XCTAssertFalse(ConversationActivity.isRunning(conversation: conversationA, root: root, reader: reader, now: later))

        for active in [1, 2, 8, 9, 11] {
            try writeSteps(conversations.appendingPathComponent("\(conversationA).db"), statuses: [3, 3, active])
            XCTAssertTrue(
                ConversationActivity.isRunning(conversation: conversationA, root: root, reader: reader, now: later),
                String(active)
            )
        }

        try writeSteps(conversations.appendingPathComponent("\(conversationA).db"), statuses: [3])
        try writeSteps(conversations.appendingPathComponent("\(conversationB).db"), statuses: [3, 2])
        try writeSummaries(root.appendingPathComponent("conversation_summaries.db"), notFullyIdle: false, child: conversationB)
        XCTAssertTrue(ConversationActivity.isRunning(conversation: conversationA, root: root, reader: reader, now: later))

        try writeSteps(conversations.appendingPathComponent("\(conversationB).db"), statuses: [3])
        XCTAssertFalse(ConversationActivity.isRunning(conversation: conversationA, root: root, reader: reader, now: later))

        // 子代理的会话库还在却读不出来：按正在运行处理。已经删掉了：不看它。
        try Data("not a database".utf8).write(to: conversations.appendingPathComponent("\(conversationB).db"))
        XCTAssertTrue(ConversationActivity.isRunning(conversation: conversationA, root: root, reader: reader, now: later))
        try FileManager.default.removeItem(at: conversations.appendingPathComponent("\(conversationB).db"))
        XCTAssertFalse(ConversationActivity.isRunning(conversation: conversationA, root: root, reader: reader, now: later))

        try writeSummaries(root.appendingPathComponent("conversation_summaries.db"), notFullyIdle: true, child: nil)
        XCTAssertTrue(ConversationActivity.isRunning(conversation: conversationA, root: root, reader: reader, now: later))

        try writeSummaries(root.appendingPathComponent("conversation_summaries.db"), notFullyIdle: false, child: nil)
        let wal = conversations.appendingPathComponent("\(conversationA).db-wal")
        try Data().write(to: wal)
        XCTAssertTrue(ConversationActivity.isRunning(conversation: conversationA, root: root, reader: reader, now: Date()))
        XCTAssertFalse(ConversationActivity.isRunning(conversation: conversationA, root: root, reader: reader, now: later))

        let broken = conversations.appendingPathComponent("\(conversationA).db")
        try FileManager.default.removeItem(at: broken)
        try Data("not a database".utf8).write(to: broken)
        XCTAssertTrue(ConversationActivity.isRunning(conversation: conversationA, root: root, reader: reader, now: later))
    }

    // MARK: 指令流程

    private func twoAccounts() throws -> Fixture {
        let fixture = try Fixture(blob: makeBlob(email: "alice@example.com", refresh: "a"))
        XCTAssertEqual(fixture.run(["save", "alice"]).code, 0)
        fixture.keychain.blob = makeBlob(email: "bob@example.com", refresh: "b")
        XCTAssertEqual(fixture.run(["save", "bob"]).code, 0)
        fixture.keychain.blob = makeBlob(email: "alice@example.com", refresh: "a")
        fixture.keychain.writes = []
        fixture.keychain.onWrite = { [relauncher = fixture.relauncher] _ in relauncher.events.append("keychain") }
        return fixture
    }

    func testTurnedOffOrSameEmailLeavesSessionsAlone() throws {
        let fixture = try twoAccounts()
        defer { fixture.cleanup() }
        fixture.relauncher.survey = RelaunchSurvey(candidates: [relaunchCandidate(203, .idle)])

        let off = fixture.run(["switch", "bob"])
        XCTAssertEqual(off.code, 0)
        XCTAssertTrue(fixture.relauncher.asked.isEmpty)
        XCTAssertTrue(off.output.contains("退出已打开的 agy，再开一个新会话才会用这个账号。"))

        XCTAssertEqual(fixture.run(["relaunch", "on"]).code, 0)
        let same = fixture.run(["switch", "--", "bob", "--relaunch", "ask"])
        XCTAssertEqual(same.code, 0)
        XCTAssertTrue(fixture.relauncher.asked.isEmpty)
        XCTAssertTrue(fixture.relauncher.terminated.isEmpty)
    }

    func testPanelAskChangesNothingAndHandsBackTheSessions() throws {
        let fixture = try twoAccounts()
        defer { fixture.cleanup() }
        XCTAssertEqual(fixture.run(["relaunch", "on"]).code, 0)
        let idle = relaunchCandidate(203, .idle)
        let blank = relaunchCandidate(303, .blank, label: "notes")
        fixture.relauncher.survey = RelaunchSurvey(candidates: [idle, blank])

        let outcome = fixture.board.perform(["switch", "--", "bob", "--relaunch", "ask"])
        XCTAssertEqual(outcome.code, 1)
        XCTAssertEqual(outcome.failure, .relaunchNeedsChoice)
        let asked = try XCTUnwrap(RelaunchPromptDetails.decode(outcome.details))
        XCTAssertEqual(asked.name, "bob")
        XCTAssertEqual(asked.email, "bob@example.com")
        XCTAssertEqual(asked.items.map(\.token), [idle.token, blank.token])
        XCTAssertEqual(fixture.relauncher.asked, [true])
        XCTAssertTrue(fixture.keychain.writes.isEmpty)
        XCTAssertTrue(fixture.relauncher.terminated.isEmpty)
        XCTAssertEqual(fixture.run(["current"]).output, ["alice@example.com"])
    }

    func testChosenSessionsEndBeforeTheKeychainAndReopenAfterIt() throws {
        let fixture = try twoAccounts()
        defer { fixture.cleanup() }
        XCTAssertEqual(fixture.run(["relaunch", "on"]).code, 0)
        let idle = relaunchCandidate(203, .idle)
        let running = relaunchCandidate(403, .running, conversation: conversationB, label: "跑测试")
        let blank = relaunchCandidate(303, .blank, label: "notes")
        fixture.relauncher.survey = RelaunchSurvey(
            candidates: [idle, running, blank],
            skipped: [RelaunchSkip(label: "Terminal 里的", reason: .notInGhostty)]
        )

        let switched = fixture.run(["switch", "--", "bob", "--relaunch", "chosen", "--restart", idle.token, "--restart", blank.token])
        XCTAssertEqual(switched.code, 0, switched.errors.joined(separator: "\n"))
        XCTAssertEqual(fixture.relauncher.events, ["survey", "survey", "terminate", "keychain", "resume"])
        XCTAssertEqual(fixture.relauncher.asked, [true, false])
        XCTAssertEqual(fixture.relauncher.terminated, [[idle, blank]])
        XCTAssertEqual(fixture.relauncher.resumed, [[idle, blank]])
        XCTAssertEqual(fixture.run(["current"]).output, ["bob@example.com"])
        XCTAssertTrue(switched.output.contains("已切换到 bob  bob@example.com"))
        XCTAssertTrue(switched.output.contains("「修复登录」会话已在 Ghostty 里切换到新账号，继续对话 f8588e83"))
        XCTAssertTrue(switched.output.contains("「notes」会话已在 Ghostty 里用新账号重新打开"))
        XCTAssertTrue(switched.output.contains("「跑测试」会话未切换，仍在用旧账号"))
        XCTAssertTrue(switched.output.contains("「Terminal 里的」会话已跳过：不在 Ghostty 里"))
        // 已经没有还开着的 agy，不再提示退出旧会话。
        XCTAssertFalse(switched.output.contains("退出已打开的 agy，再开一个新会话才会用这个账号。"))
    }

    func testWithoutAnAnswerEverySessionKeepsTheOldAccount() throws {
        let fixture = try twoAccounts()
        defer { fixture.cleanup() }
        XCTAssertEqual(fixture.run(["relaunch", "on"]).code, 0)
        fixture.relauncher.survey = RelaunchSurvey(candidates: [relaunchCandidate(203, .idle), relaunchCandidate(303, .blank, label: "notes")])
        fixture.processes.pids = [203, 303]

        let switched = fixture.run(["switch", "bob"])
        XCTAssertEqual(switched.code, 0)
        XCTAssertEqual(fixture.relauncher.terminated.flatMap { $0 }, [])
        XCTAssertTrue(switched.output.contains("「修复登录」会话未切换，仍在用旧账号"))
        XCTAssertTrue(switched.output.contains("「notes」会话未切换，仍在用旧账号"))
        XCTAssertTrue(switched.output.contains("退出已打开的 agy，再开一个新会话才会用这个账号。"))
        XCTAssertEqual(fixture.run(["current"]).output, ["bob@example.com"])

        // 面板上什么都不选直接确认：只切换账号。
        let back = fixture.run(["switch", "--", "alice", "--relaunch", "chosen"])
        XCTAssertEqual(back.code, 0)
        XCTAssertEqual(fixture.relauncher.terminated.flatMap { $0 }, [])
        XCTAssertEqual(fixture.run(["current"]).output, ["alice@example.com"])
    }

    func testTheTerminalAsksEachSessionAndDefaultsToNo() throws {
        let fixture = try twoAccounts()
        defer { fixture.cleanup() }
        XCTAssertEqual(fixture.run(["relaunch", "on"]).code, 0)
        let idle = relaunchCandidate(203, .idle)
        let running = relaunchCandidate(403, .running, conversation: conversationB, label: "跑测试")
        fixture.relauncher.survey = RelaunchSurvey(candidates: [idle, running])
        fixture.terminal.isInteractive = true
        fixture.terminal.lines = ["", "Y"]

        let switched = fixture.run(["next"])
        XCTAssertEqual(switched.code, 0, switched.errors.joined(separator: "\n"))
        XCTAssertTrue(switched.output.contains("以下 agy 会话还在用旧账号，可以一起切换到 bob@example.com："))
        XCTAssertTrue(switched.output.contains("  2. 「跑测试」  运行中 · 重启会中断正在执行的任务  ~/proj"))
        XCTAssertTrue(switched.output.contains("1. 「修复登录」切换到新账号？[y/N]"))
        XCTAssertEqual(fixture.relauncher.terminated, [[running]])
        XCTAssertTrue(switched.output.contains("「修复登录」会话未切换，仍在用旧账号"))
        XCTAssertTrue(switched.output.contains("「跑测试」会话已在 Ghostty 里切换到新账号，继续对话 0b06d3e5"))
    }

    func testASessionThatStartedWorkingAfterTheQuestionIsNotInterrupted() throws {
        let fixture = try twoAccounts()
        defer { fixture.cleanup() }
        XCTAssertEqual(fixture.run(["relaunch", "on"]).code, 0)
        let shownIdle = relaunchCandidate(203, .idle)
        let nowRunning = relaunchCandidate(203, .running)
        let shownRunning = relaunchCandidate(403, .running, conversation: conversationB, label: "跑测试")
        let newcomer = relaunchCandidate(503, .idle, label: "新开的")
        fixture.relauncher.surveys = [
            RelaunchSurvey(candidates: [shownIdle, shownRunning]),
            RelaunchSurvey(candidates: [nowRunning, shownRunning, newcomer]),
        ]

        let switched = fixture.run([
            "switch", "--", "bob", "--relaunch", "chosen", "--restart", shownIdle.token, "--restart", shownRunning.token,
        ])
        XCTAssertEqual(switched.code, 0)
        XCTAssertEqual(fixture.relauncher.terminated, [[shownRunning]])
        XCTAssertTrue(switched.output.contains("「修复登录」会话刚开始执行任务，未切换"))
        XCTAssertTrue(switched.output.contains("「新开的」会话未切换，仍在用旧账号"))
    }

    func testFailuresAreReportedWithTheCommandToRunByHand() throws {
        let fixture = try twoAccounts()
        defer { fixture.cleanup() }
        XCTAssertEqual(fixture.run(["relaunch", "on"]).code, 0)
        let stuck = relaunchCandidate(203, .idle)
        let notReady = relaunchCandidate(303, .blank, label: "notes")
        let typing = relaunchCandidate(403, .idle, conversation: conversationB, label: "跑测试")
        fixture.relauncher.survey = RelaunchSurvey(candidates: [stuck, notReady, typing])
        fixture.relauncher.stuck = [203]
        fixture.relauncher.outcomes = [303: .shellNotReady, 403: .typingFailed("-1743")]

        let switched = fixture.run([
            "switch", "--", "bob", "--relaunch", "chosen",
            "--restart", stuck.token, "--restart", notReady.token, "--restart", typing.token,
        ])
        XCTAssertEqual(switched.code, 0)
        XCTAssertEqual(fixture.relauncher.resumed, [[notReady, typing]])
        XCTAssertTrue(switched.errors.contains("「修复登录」会话没有在 5 秒内退出，已跳过。它退出后可手动执行：\(stuck.command)"))
        XCTAssertTrue(switched.errors.contains("「notes」会话没有回到 shell 提示符，可手动执行：agy"))
        XCTAssertTrue(switched.errors.contains("「跑测试」会话没能在 Ghostty 里输入命令（-1743），可手动执行：\(typing.command)"))
    }

    func testEndedSessionsAreReopenedEvenWhenTheSwitchFails() throws {
        let fixture = try twoAccounts()
        defer { fixture.cleanup() }
        XCTAssertEqual(fixture.run(["relaunch", "on"]).code, 0)
        let idle = relaunchCandidate(203, .idle)
        fixture.relauncher.survey = RelaunchSurvey(candidates: [idle])
        fixture.keychain.failOnAttempt = fixture.keychain.writeAttempts + 1

        let failed = fixture.run(["switch", "--", "bob", "--relaunch", "chosen", "--restart", idle.token])
        XCTAssertEqual(failed.code, 1)
        XCTAssertEqual(fixture.relauncher.terminated, [[idle]])
        XCTAssertEqual(fixture.relauncher.resumed, [[idle]])
        XCTAssertTrue(failed.errors.contains("切换没有成功，已结束的会话用原来的登录重新打开。"))
        XCTAssertEqual(fixture.run(["current"]).output, ["alice@example.com"])
    }

    func testAddingAnAccountAsksAndUndoesAWritebackFromTheEndedSession() throws {
        let alice = makeBlob(email: "alice@example.com", refresh: "a")
        let carol = makeBlob(email: "carol@example.com", refresh: "c")
        let fixture = try Fixture(blob: alice)
        defer { fixture.cleanup() }
        XCTAssertEqual(fixture.run(["save", "alice"]).code, 0)
        XCTAssertEqual(fixture.run(["relaunch", "on"]).code, 0)
        let idle = relaunchCandidate(203, .idle)
        fixture.relauncher.survey = RelaunchSurvey(candidates: [idle])
        fixture.terminal.isInteractive = true
        fixture.terminal.lines = ["y"]
        fixture.launcher.supply = {
            fixture.keychain.blob = carol
            fixture.keychain.missing = false
        }
        // 旧会话退出时把它的登录写回钥匙串。
        fixture.relauncher.onTerminate = { fixture.keychain.blob = alice }

        let added = fixture.run(["switch", "add"])
        XCTAssertEqual(added.code, 0, added.errors.joined(separator: "\n"))
        XCTAssertTrue(added.output.contains("已保存 carol  carol@example.com"))
        XCTAssertTrue(added.output.contains("以下 agy 会话还在用旧账号，可以一起切换到 carol@example.com："))
        XCTAssertTrue(added.output.contains("旧会话退出时把登录写回了 alice@example.com，已改回 carol@example.com。"))
        XCTAssertEqual(fixture.relauncher.terminated, [[idle]])
        XCTAssertEqual(fixture.relauncher.resumed, [[idle]])
        XCTAssertEqual(fixture.keychain.blob, carol)
        XCTAssertEqual(fixture.launcher.started, 1)
    }

    // 提问期间别的终端切到了第三个账号：那是正常的切换，不改回去。
    func testAddingAnAccountLeavesALoginFromAnotherSwitchAlone() throws {
        let alice = makeBlob(email: "alice@example.com", refresh: "a")
        let carol = makeBlob(email: "carol@example.com", refresh: "c")
        let dave = makeBlob(email: "dave@example.com", refresh: "d")
        let fixture = try Fixture(blob: alice)
        defer { fixture.cleanup() }
        XCTAssertEqual(fixture.run(["save", "alice"]).code, 0)
        XCTAssertEqual(fixture.run(["relaunch", "on"]).code, 0)
        fixture.relauncher.survey = RelaunchSurvey(candidates: [relaunchCandidate(203, .idle)])
        fixture.terminal.isInteractive = true
        fixture.terminal.lines = ["y"]
        fixture.launcher.supply = {
            fixture.keychain.blob = carol
            fixture.keychain.missing = false
        }
        fixture.relauncher.onTerminate = { fixture.keychain.blob = dave }

        let added = fixture.run(["switch", "add"])
        XCTAssertEqual(added.code, 0, added.errors.joined(separator: "\n"))
        XCTAssertEqual(fixture.keychain.blob, dave)
        XCTAssertFalse(added.output.contains { $0.hasPrefix("旧会话退出时把登录写回了") })
    }

    // 提问之后别的进程已经切到了目标邮箱：不结束会话；next 也不在拿锁之后改去切别的账号。
    func testNextKeepsTheAskedTargetAndSkipsSessionsWhenAlreadySwitched() throws {
        let fixture = try twoAccounts()
        defer { fixture.cleanup() }
        fixture.keychain.blob = makeBlob(email: "carol@example.com", refresh: "c")
        XCTAssertEqual(fixture.run(["save", "carol"]).code, 0)
        fixture.keychain.blob = makeBlob(email: "alice@example.com", refresh: "a")
        XCTAssertEqual(fixture.run(["relaunch", "on"]).code, 0)
        fixture.relauncher.survey = RelaunchSurvey(candidates: [relaunchCandidate(203, .idle)])
        fixture.terminal.isInteractive = true
        fixture.terminal.lines = ["y"]
        let bob = makeBlob(email: "bob@example.com", refresh: "b")
        fixture.relauncher.onSurvey = { asking in
            if asking {
                fixture.keychain.blob = bob
            }
        }

        let next = fixture.run(["next"])
        XCTAssertEqual(next.code, 0, next.errors.joined(separator: "\n"))
        XCTAssertTrue(next.output.contains("以下 agy 会话还在用旧账号，可以一起切换到 bob@example.com："))
        XCTAssertEqual(fixture.relauncher.terminated, [])
        XCTAssertEqual(fixture.relauncher.resumed, [])
        XCTAssertEqual(fixture.run(["current"]).output, ["bob@example.com"])
    }

    func testRelaunchSettingCommands() throws {
        let fixture = try Fixture(blob: makeBlob(email: "alice@example.com", refresh: "a"))
        defer { fixture.cleanup() }
        XCTAssertEqual(fixture.run(["save", "alice"]).code, 0)
        let reads = fixture.keychain.reads

        let status = fixture.run(["relaunch"])
        XCTAssertEqual(status.code, 0)
        XCTAssertEqual(status.output.first, "切换账号时一并切换 Ghostty 里的 agy 会话: 已关闭")

        fixture.relauncher.permission = .denied
        let on = fixture.run(["relaunch", "on"])
        XCTAssertEqual(on.code, 0)
        XCTAssertEqual(on.output, [
            "已开启切换账号时一并切换 Ghostty 里的 agy 会话。切换时会逐个询问，默认不切换。",
            "没有获得控制 Ghostty 的权限。到“系统设置 → 隐私与安全性 → 自动化”里允许之后，才能切换 Ghostty 里的会话。",
        ])
        XCTAssertTrue(ToolProfile(home: fixture.home, now: { "" }, preferredLanguages: []).relaunchSessionsEnabled())
        XCTAssertEqual(try mode(fixture.tool.relaunchSessionsFile), 0o600)
        XCTAssertEqual(fixture.run(["relaunch"]).output.first, "切换账号时一并切换 Ghostty 里的 agy 会话: 已开启")

        fixture.relauncher.permission = nil
        XCTAssertEqual(fixture.run(["relaunch", "on"]).output, ["已开启切换账号时一并切换 Ghostty 里的 agy 会话。切换时会逐个询问，默认不切换。"])
        XCTAssertEqual(fixture.run(["relaunch", "off"]).output, ["已关闭切换账号时一并切换 Ghostty 里的 agy 会话。"])
        XCTAssertFalse(ToolProfile(home: fixture.home, now: { "" }, preferredLanguages: []).relaunchSessionsEnabled())
        XCTAssertEqual(fixture.relauncher.permissionRequests, 2)
        XCTAssertEqual(fixture.keychain.reads, reads)
        XCTAssertEqual(fixture.run(["relaunch", "maybe"]).code, 2)
        XCTAssertEqual(fixture.run(["colab", "relaunch"]).code, 2)
    }

    // 面板提问之后、确认之前，这个名字被改存成了别的登录：不切换，也不结束任何会话。
    func testConfirmingAReplacedNameSwitchesNothing() throws {
        let fixture = try twoAccounts()
        defer { fixture.cleanup() }
        XCTAssertEqual(fixture.run(["relaunch", "on"]).code, 0)
        let idle = relaunchCandidate(203, .idle)
        fixture.relauncher.survey = RelaunchSurvey(candidates: [idle])

        let refused = fixture.run([
            "switch", "--", "bob", "--relaunch", "chosen", "--expect", "carol@example.com", "--restart", idle.token,
        ])
        XCTAssertEqual(refused.code, 1)
        XCTAssertTrue(refused.errors.contains("bob 现在保存的是 bob@example.com，和刚才看到的不一样，所以没有切换。"))
        XCTAssertEqual(fixture.relauncher.terminated, [])
        XCTAssertTrue(fixture.keychain.writes.isEmpty)

        let confirmed = fixture.run([
            "switch", "--", "bob", "--relaunch", "chosen", "--expect", "bob@example.com", "--restart", idle.token,
        ])
        XCTAssertEqual(confirmed.code, 0)
        XCTAssertEqual(fixture.relauncher.terminated, [[idle]])
    }

    // 终端里提问期间，这个名字被改存成了别的登录：拿锁之后核对，不切换，也不结束会话。
    func testTheTerminalPathAlsoRefusesANameReplacedDuringTheQuestion() throws {
        let fixture = try twoAccounts()
        defer { fixture.cleanup() }
        XCTAssertEqual(fixture.run(["relaunch", "on"]).code, 0)
        fixture.relauncher.survey = RelaunchSurvey(candidates: [relaunchCandidate(203, .idle)])
        fixture.terminal.isInteractive = true
        fixture.terminal.lines = ["y"]
        let carol = makeBlob(email: "carol@example.com", refresh: "c")
        fixture.relauncher.onSurvey = { asking in
            if asking {
                try? fixture.writeLegacyRecord(name: "bob", blob: carol)
            }
        }

        let refused = fixture.run(["switch", "bob"])
        XCTAssertEqual(refused.code, 1)
        XCTAssertTrue(refused.errors.contains("bob 现在保存的是 carol@example.com，和刚才看到的不一样，所以没有切换。"))
        XCTAssertEqual(fixture.relauncher.terminated, [])
        XCTAssertTrue(fixture.keychain.writes.isEmpty)
    }

    // 上一次新增账号做到一半进程没了：钥匙串是空的，开着设置时 next 也要先把原来的登录写回去再算目标。
    func testNextRecoversAnInterruptedAddBeforeResolvingTheTarget() throws {
        let fixture = try twoAccounts()
        defer { fixture.cleanup() }
        XCTAssertEqual(fixture.run(["relaunch", "on"]).code, 0)
        let alice = fixture.keychain.blob
        try FileManager.default.createDirectory(
            at: fixture.locations.rollbackURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data((alice + "\n").utf8).write(to: fixture.locations.rollbackURL)
        fixture.keychain.missing = true

        let next = fixture.run(["next"])
        XCTAssertEqual(next.code, 0, next.errors.joined(separator: "\n"))
        XCTAssertEqual(fixture.run(["current"]).output, ["bob@example.com"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.locations.rollbackURL.path))
    }

    // 改回钥匙串失败时不能装作成功：会话照样重新打开，但指令报错退出。
    func testAFailedRevertIsReported() throws {
        let alice = makeBlob(email: "alice@example.com", refresh: "a")
        let carol = makeBlob(email: "carol@example.com", refresh: "c")
        let fixture = try Fixture(blob: alice)
        defer { fixture.cleanup() }
        XCTAssertEqual(fixture.run(["save", "alice"]).code, 0)
        XCTAssertEqual(fixture.run(["relaunch", "on"]).code, 0)
        let idle = relaunchCandidate(203, .idle)
        fixture.relauncher.survey = RelaunchSurvey(candidates: [idle])
        fixture.terminal.isInteractive = true
        fixture.terminal.lines = ["y"]
        fixture.launcher.supply = {
            fixture.keychain.blob = carol
            fixture.keychain.missing = false
        }
        fixture.relauncher.onTerminate = {
            fixture.keychain.blob = alice
            fixture.keychain.failOnAttempt = fixture.keychain.writeAttempts + 1
        }

        let added = fixture.run(["switch", "add"])
        XCTAssertEqual(added.code, 1)
        XCTAssertTrue(added.errors.contains("旧会话退出时把登录写回了 alice@example.com，没能改回 carol@example.com。请再切换一次。"))
        XCTAssertEqual(fixture.relauncher.resumed, [[idle]])
        XCTAssertEqual(fixture.keychain.blob, alice)
    }

    // /logout 之后没有当前登录，切换本身会失败：不能先把会话结束掉。
    func testWithoutACurrentLoginNoSessionIsEnded() throws {
        let fixture = try twoAccounts()
        defer { fixture.cleanup() }
        XCTAssertEqual(fixture.run(["relaunch", "on"]).code, 0)
        let idle = relaunchCandidate(203, .idle)
        fixture.relauncher.survey = RelaunchSurvey(candidates: [idle])
        fixture.keychain.missing = true

        let failed = fixture.run(["switch", "--", "bob", "--relaunch", "chosen", "--restart", idle.token])
        XCTAssertNotEqual(failed.code, 0)
        XCTAssertTrue(fixture.relauncher.asked.isEmpty)
        XCTAssertEqual(fixture.relauncher.terminated, [])
        XCTAssertEqual(fixture.relauncher.resumed, [])
    }

    // 新增账号提问期间，别处又切到了另一个账号：不结束会话，也不改回钥匙串。
    func testAddingAnAccountBacksOffWhenTheAccountChangesDuringTheQuestion() throws {
        let alice = makeBlob(email: "alice@example.com", refresh: "a")
        let carol = makeBlob(email: "carol@example.com", refresh: "c")
        let fixture = try Fixture(blob: alice)
        defer { fixture.cleanup() }
        XCTAssertEqual(fixture.run(["save", "alice"]).code, 0)
        XCTAssertEqual(fixture.run(["relaunch", "on"]).code, 0)
        fixture.relauncher.survey = RelaunchSurvey(candidates: [relaunchCandidate(203, .idle)])
        fixture.terminal.isInteractive = true
        fixture.terminal.lines = ["y"]
        fixture.launcher.supply = {
            fixture.keychain.blob = carol
            fixture.keychain.missing = false
        }
        // 提问的那一刻，另一个终端把账号切回了 alice。
        fixture.relauncher.onSurvey = { asking in
            if asking {
                fixture.keychain.blob = alice
            }
        }

        let added = fixture.run(["switch", "add"])
        XCTAssertEqual(added.code, 0, added.errors.joined(separator: "\n"))
        XCTAssertTrue(added.output.contains("提问期间账号又被切换了，这些会话都没有动。"))
        XCTAssertEqual(fixture.relauncher.terminated, [])
        XCTAssertEqual(fixture.keychain.blob, alice)
    }

    // 面板开着时用命令行改了设置，重读之后齿轮里的开关要跟着变，不然点一下发出去的是同一个值。
    @MainActor
    func testPanelPicksUpARelaunchSettingChangedFromTheCommandLine() async throws {
        let fixture = try twoAccounts()
        defer { fixture.cleanup() }
        let model = PanelModel(board: fixture.board, executable: "/somewhere/agy-cs", open: { _ in true })
        XCTAssertFalse(model.state.relaunchSessions)
        XCTAssertEqual(fixture.run(["relaunch", "on"]).code, 0)
        model.panelOpened()
        for _ in 0 ..< 300 where !model.state.relaunchSessions {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(model.state.relaunchSessions)
        model.panelClosed()
    }

    // MARK: 面板

    @MainActor
    func testPanelAsksPerSessionAndConfirmsInOneGo() async throws {
        let fixture = try twoAccounts()
        defer { fixture.cleanup() }
        XCTAssertEqual(fixture.run(["relaunch", "on"]).code, 0)
        let idle = relaunchCandidate(203, .idle)
        let running = relaunchCandidate(403, .running, conversation: conversationB, label: "跑测试")
        fixture.relauncher.survey = RelaunchSurvey(candidates: [idle, running])

        let model = PanelModel(board: fixture.board, executable: "/somewhere/agy-cs", open: { _ in true })
        XCTAssertTrue(model.state.relaunchSessions)
        let bob = try XCTUnwrap(model.state.rows.first { $0.name == "bob" })
        model.switchTo(bob)
        await settleRelaunch(model)
        guard case .relaunch(let row, let email, let sessions) = model.prompt else {
            return XCTFail("expected the relaunch prompt, got \(String(describing: model.prompt))")
        }
        XCTAssertEqual(row.name, "bob")
        XCTAssertEqual(email, "bob@example.com")
        XCTAssertEqual(sessions.map(\.token), [idle.token, running.token])
        XCTAssertEqual(model.relaunchChoices, [])
        XCTAssertFalse(model.showsFailure)
        XCTAssertTrue(fixture.keychain.writes.isEmpty)

        model.setRelaunchChoice(running.token, switching: true)
        model.setRelaunchChoice(idle.token, switching: true)
        model.setRelaunchChoice(idle.token, switching: false)
        model.confirm()
        await settleRelaunch(model)
        XCTAssertNil(model.prompt)
        XCTAssertEqual(fixture.relauncher.terminated, [[running]])
        XCTAssertTrue(model.messages.contains("「跑测试」会话已在 Ghostty 里切换到新账号，继续对话 0b06d3e5"))
        XCTAssertTrue(model.messages.contains("「修复登录」会话未切换，仍在用旧账号"))
        XCTAssertEqual(fixture.run(["current"]).output, ["bob@example.com"])

        // 关掉面板等于不切换。
        let alice = try XCTUnwrap(model.state.rows.first { $0.name == "alice" })
        model.switchTo(alice)
        await settleRelaunch(model)
        XCTAssertNotNil(model.prompt)
        model.panelClosed()
        XCTAssertNil(model.prompt)
        XCTAssertEqual(fixture.run(["current"]).output, ["bob@example.com"])

        model.toggleRelaunchSessions()
        await settleRelaunch(model)
        XCTAssertFalse(model.state.relaunchSessions)
    }

    // 默认跳过。只读扫描本机还开着的 agy，打印判断用到的事实，不发 Apple Event，不改任何东西：
    //   AGY_RELAUNCH_SCAN=1 make test FILTER=testScanLiveSessionsWhenEnabled
    func testScanLiveSessionsWhenEnabled() throws {
        guard ProcessInfo.processInfo.environment["AGY_RELAUNCH_SCAN"] == "1" else {
            return
        }
        let snapshots = SystemSessionScanner().snapshots()
        for snapshot in snapshots {
            let chain = snapshot.ancestors.map { "\($0.executableName)(\($0.pid))" }.joined(separator: " → ")
            print("agy pid=\(snapshot.agy.pid) group=\(snapshot.agy.group) tpgid=\(snapshot.agy.terminalGroup) tty=\(snapshot.tty ?? "-")")
            print("  args=\(snapshot.agy.arguments)")
            print("  locks=\(snapshot.presenceLocks.map { URL(fileURLWithPath: $0).lastPathComponent })")
            print("  cwd=\(snapshot.workingDirectory ?? "-")")
            print("  chain=\(chain)")
            print("  ghostty=\(snapshot.ancestors.contains { GhosttyApp.isGhostty(path: $0.path) })")
        }
        let me = getpid()
        let context = RelaunchContext(
            selfPID: me,
            selfAncestors: ProcessInspector.ancestorPIDs(of: me),
            home: FileManager.default.homeDirectoryForCurrentUser,
            isGhostty: { GhosttyApp.isGhostty(path: $0.path) },
            panes: { _ in .unavailable(.ghosttyNotPermitted) },
            running: { ConversationActivity.isRunning(conversation: $0, root: $1) },
            title: { conversation, root in
                AntigravityDatabaseReader.shared
                    .readConversationSummaries(at: root.appendingPathComponent("conversation_summaries.db"))[conversation]?.title
            }
        )
        for snapshot in snapshots {
            print("verdict pid=\(snapshot.agy.pid): \(String(describing: RelaunchPlanner.classify(snapshot, context: context)))")
        }
    }
}

@MainActor
private func settleRelaunch(_ model: PanelModel) async {
    for _ in 0 ..< 500 where model.busy != nil {
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
}

private func writeSteps(_ url: URL, statuses: [Int]) throws {
    try? FileManager.default.removeItem(at: url)
    var db: OpaquePointer?
    guard sqlite3_open(url.path, &db) == SQLITE_OK, let db else {
        throw NSError(domain: "sqlite", code: 1)
    }
    defer { sqlite3_close(db) }
    var sql = "CREATE TABLE steps(idx INTEGER PRIMARY KEY, step_type INTEGER NOT NULL DEFAULT 0, status INTEGER NOT NULL DEFAULT 0, metadata BLOB);"
    for (index, status) in statuses.enumerated() {
        sql += "INSERT INTO steps(idx, status) VALUES(\(index), \(status));"
    }
    guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
        throw NSError(domain: "sqlite", code: 2)
    }
}

private func writeSummaries(_ url: URL, notFullyIdle: Bool, child: String?) throws {
    try? FileManager.default.removeItem(at: url)
    var db: OpaquePointer?
    guard sqlite3_open(url.path, &db) == SQLITE_OK, let db else {
        throw NSError(domain: "sqlite", code: 1)
    }
    defer { sqlite3_close(db) }
    var sql = """
    CREATE TABLE conversation_summaries(
        conversation_id TEXT PRIMARY KEY, title TEXT, workspace_uris TEXT, source TEXT, agent_name TEXT,
        parent_conversation_id TEXT, nesting_depth INTEGER, not_fully_idle INTEGER, killed INTEGER,
        step_count INTEGER, last_modified_time TEXT);
    CREATE TABLE conversation_parents(conversation_id TEXT, parent_id TEXT);
    INSERT INTO conversation_summaries VALUES('\(conversationA)', '修复登录', '', 'cli', '', '', 0, \(notFullyIdle ? 1 : 0), 0, 3, '');
    """
    if let child {
        sql += "INSERT INTO conversation_parents VALUES('\(child)', '\(conversationA)');"
    }
    guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
        throw NSError(domain: "sqlite", code: 2)
    }
}
