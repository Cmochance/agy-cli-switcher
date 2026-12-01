import CoreServices
import Foundation

// 直接用 Apple Event 和 Ghostty 说话：不写 AppleScript 源码，不调 osascript。
// 四字码都取自 Ghostty.app 里的 Ghostty.sdef（1.4.0 起 terminal 有 tty 和 pid）。
// 目标按 pid 指定，Ghostty 没在运行时不会被拉起来。
enum GhosttyScriptError: Error, Equatable {
    case notPermitted
    case needsConsent
    case notRunning
    case unsupported
    case failed(Int)

    init(status: Int) {
        switch status {
        case -1743:
            self = .notPermitted
        case -1744:
            self = .needsConsent
        case -600, -609, -903:
            self = .notRunning
        case -1728, -1708, -1700, -10000:
            self = .unsupported
        default:
            self = .failed(status)
        }
    }

    var detail: String {
        switch self {
        case .notPermitted:
            return "-1743"
        case .needsConsent:
            return "-1744"
        case .notRunning:
            return "-600"
        case .unsupported:
            return "unsupported"
        case .failed(let status):
            return String(status)
        }
    }
}

struct GhosttyPane: Equatable {
    var id: String
    var tty: String
}

enum GhosttyPanes: Equatable {
    case panes([GhosttyPane])
    case unavailable(RelaunchSkipReason)
}

enum AutomationPermission: Equatable {
    case granted
    case denied
    case targetMissing
}

struct GhosttyAutomation {
    var timeout: TimeInterval = 3

    // ask 为 true 时，还没决定过的会弹出系统的“自动化”授权窗口，并等用户回答。
    func permission(pid: Int32, ask: Bool) -> AutomationPermission {
        let target = NSAppleEventDescriptor(processIdentifier: pid)
        guard let desc = target.aeDesc else {
            return .targetMissing
        }
        let status = AEDeterminePermissionToAutomateTarget(desc, fourCC("****"), fourCC("****"), ask)
        switch Int(status) {
        case 0:
            return .granted
        case -600:
            return .targetMissing
        default:
            return .denied
        }
    }

    func panes(pid: Int32, ask: Bool) -> GhosttyPanes {
        switch permission(pid: pid, ask: ask) {
        case .granted:
            break
        case .denied:
            return .unavailable(.ghosttyNotPermitted)
        case .targetMissing:
            return .unavailable(.notInGhostty)
        }
        do {
            let ids = try get(property("ID  ", of: everyTerminal()), pid: pid).listItems.map { $0.stringValue ?? "" }
            // macos-applescript = false 时列表是空的，不报错。
            guard !ids.isEmpty else {
                return .unavailable(.ghosttyScriptingOff)
            }
            // terminals 的顺序不固定，所以按 id 逐个取，不把几次取到的列表按位置对。
            var panes: [GhosttyPane] = []
            for id in ids where !id.isEmpty {
                let tty = try get(property("Gtty", of: terminal(id)), pid: pid).stringValue ?? ""
                panes.append(GhosttyPane(id: id, tty: tty))
            }
            return .panes(panes)
        } catch let error as GhosttyScriptError {
            switch error {
            case .notPermitted, .needsConsent:
                return .unavailable(.ghosttyNotPermitted)
            case .notRunning:
                return .unavailable(.notInGhostty)
            case .unsupported, .failed:
                return .unavailable(.ghosttyTooOld)
            }
        } catch {
            return .unavailable(.ghosttyTooOld)
        }
    }

    // 面板的 pid 是 pty master 上 tcgetpgrp 的结果，也就是终端的前台进程组。
    func foregroundGroup(pid: Int32, terminal id: String) throws -> Int32 {
        try get(property("Gpid", of: terminal(id)), pid: pid).int32Value
    }

    // 先 Ctrl+E 到行尾、再 Ctrl+U 清掉这一行（bash 的 Ctrl+U 只删光标前面的），再按粘贴的方式输入
    // （zsh 开着 bracketed paste，只进行编辑器），最后回车执行。
    func type(_ line: String, pid: Int32, terminal id: String) throws {
        try sendKey("e", modifiers: "control", pid: pid, terminal: id)
        try sendKey("u", modifiers: "control", pid: pid, terminal: id)
        let input = event("Ghst", "InTx", pid: pid)
        input.setParam(NSAppleEventDescriptor(string: line), forKeyword: fourCC("----"))
        input.setParam(terminal(id), forKeyword: fourCC("GItT"))
        _ = try send(input)
        try sendKey("enter", modifiers: nil, pid: pid, terminal: id)
    }

    private func sendKey(_ key: String, modifiers: String?, pid: Int32, terminal id: String) throws {
        let press = event("Ghst", "SKey", pid: pid)
        press.setParam(NSAppleEventDescriptor(string: key), forKeyword: fourCC("----"))
        if let modifiers {
            press.setParam(NSAppleEventDescriptor(string: modifiers), forKeyword: fourCC("GKeM"))
        }
        press.setParam(terminal(id), forKeyword: fourCC("GKeT"))
        _ = try send(press)
    }

    private func get(_ specifier: NSAppleEventDescriptor, pid: Int32) throws -> NSAppleEventDescriptor {
        let request = event("core", "getd", pid: pid)
        request.setParam(specifier, forKeyword: fourCC("----"))
        let reply = try send(request)
        return reply.paramDescriptor(forKeyword: fourCC("----")) ?? NSAppleEventDescriptor.null()
    }

    private func event(_ eventClass: String, _ eventID: String, pid: Int32) -> NSAppleEventDescriptor {
        NSAppleEventDescriptor(
            eventClass: fourCC(eventClass),
            eventID: fourCC(eventID),
            targetDescriptor: NSAppleEventDescriptor(processIdentifier: pid),
            returnID: AEReturnID(-1),
            transactionID: AETransactionID(0)
        )
    }

    private func send(_ event: NSAppleEventDescriptor) throws -> NSAppleEventDescriptor {
        let reply: NSAppleEventDescriptor
        do {
            reply = try event.sendEvent(options: [.waitForReply, .neverInteract], timeout: timeout)
        } catch let error as NSError {
            throw GhosttyScriptError(status: error.code)
        }
        if let number = reply.paramDescriptor(forKeyword: fourCC("errn")), number.int32Value != 0 {
            throw GhosttyScriptError(status: Int(number.int32Value))
        }
        return reply
    }

    private func everyTerminal() -> NSAppleEventDescriptor {
        var all = fourCC("all ")
        let ordinal = NSAppleEventDescriptor(descriptorType: fourCC("abso"), bytes: &all, length: 4)
            ?? NSAppleEventDescriptor.null()
        return specifier(want: "Gtrm", form: "indx", data: ordinal, from: .null())
    }

    private func terminal(_ id: String) -> NSAppleEventDescriptor {
        specifier(want: "Gtrm", form: "ID  ", data: NSAppleEventDescriptor(string: id), from: .null())
    }

    private func property(_ code: String, of container: NSAppleEventDescriptor) -> NSAppleEventDescriptor {
        specifier(want: "prop", form: "prop", data: NSAppleEventDescriptor(typeCode: fourCC(code)), from: container)
    }

    private func specifier(
        want: String,
        form: String,
        data: NSAppleEventDescriptor,
        from container: NSAppleEventDescriptor
    ) -> NSAppleEventDescriptor {
        let record = NSAppleEventDescriptor.record()
        record.setDescriptor(NSAppleEventDescriptor(typeCode: fourCC(want)), forKeyword: fourCC("want"))
        record.setDescriptor(NSAppleEventDescriptor(enumCode: fourCC(form)), forKeyword: fourCC("form"))
        record.setDescriptor(data, forKeyword: fourCC("seld"))
        record.setDescriptor(container, forKeyword: fourCC("from"))
        return record.coerce(toDescriptorType: fourCC("obj ")) ?? record
    }
}

private extension NSAppleEventDescriptor {
    var listItems: [NSAppleEventDescriptor] {
        guard descriptorType == fourCC("list") else {
            return descriptorType == fourCC("null") ? [] : [self]
        }
        guard numberOfItems > 0 else {
            return []
        }
        return (1 ... numberOfItems).compactMap { atIndex($0) }
    }
}

func fourCC(_ text: String) -> FourCharCode {
    text.utf8.prefix(4).reduce(0) { ($0 << 8) | FourCharCode($1) }
}
