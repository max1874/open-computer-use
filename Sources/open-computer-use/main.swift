// The command line: a coding agent is the decision model.
//
//     open-computer-use observe TextEdit
//     open-computer-use act TextEdit 3f9a1c2e7b10 TYPE_TEXT e4 --text 'Hello'
//
// `observe` prints an app's element table. `act` observes afresh, refuses unless
// the window's fingerprint is still the one the caller chose from, executes one
// operation through the background bridge, then prints the next observation:
// the decision and the execution stay on one observed state. `screenshot`,
// `click`, `scroll`, `drag` and `type` are the visual fallback for windows that
// table cannot read. `sim` gives an iOS Simulator the same observe/act.

import Bridge
import Core
import Device
import Foundation
import Pointer
import Simulator

let version = "0.2.0"

let usage = """
    usage: open-computer-use <command> ...

      status                                  permissions, screen lock and the frontmost app
      apps                                    running apps
      observe <app> [--text]                  print one app's element table
      act <app> <fingerprint> <operation> [target] [--text T] [--key K] [--start N --length N] [--machine-wide]
                                              execute one operation, then observe again
      screenshot <app> [--window ID] [--front] [-o PATH]
                                              visual fallback: capture one window observe cannot read
      click <app> <shot> <x> <y> [--right] [--double]
      scroll <app> <shot> <x> <y> <lines>
      drag <app> <shot> <x1> <y1> <x2> <y2>
      type <app> <shot> --text T | --key K    visual fallback input: takes the pointer and the front
                                              window for a moment, then puts both back
      sim <device> observe [--text]
      sim <device> act <fingerprint> <operation> [target] [--text T]
      sim <device> <command> ...              iOS Simulator, in the background; commands:
                                              \(commands.joined(separator: ", "))
      device list
      device <device> <command> ...           physical iOS/iPadOS device over USB CoreDevice HID,
                                              in the background; commands:
                                              \(deviceCommands.joined(separator: ", "))

    `--machine-wide` allows a change to the whole Mac (System Settings), only after the user said yes.
    """

/// Positional arguments, flags and `--name value` options, in any order.
struct Arguments {
    var positional: [String] = []
    var values: [String: String] = [:]
    var flags: Set<String> = []

    init(_ arguments: ArraySlice<String>, values valued: Set<String> = [], flags allowed: Set<String> = []) throws {
        var rest = arguments
        while let argument = rest.popFirst() {
            if valued.contains(argument) {
                guard let value = rest.popFirst() else { throw Usage("\(argument) needs a value") }
                values[argument] = value
            } else if allowed.contains(argument) {
                flags.insert(argument)
            } else if argument.hasPrefix("-"), Double(argument) == nil {
                throw Usage("unrecognized argument \(argument)")
            } else {
                positional.append(argument)
            }
        }
    }

    func integer(_ name: String) throws -> Int? {
        guard let text = values[name] else { return nil }
        guard let value = Int(text) else { throw Usage("\(name) must be an integer") }
        return value
    }
}

struct Usage: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

/// The checks every observation needs before it can mean anything.
func ready() throws {
    let state = status()
    if state["sandboxed"] as? Bool == true {
        throw BridgeError(message: "This shell runs inside a sandbox, which hides the accessibility tree whatever "
                          + "System Settings says. Run open-computer-use outside it (in Codex, request escalation).")
    }
    if state["accessibility"] as? Bool != true {
        throw BridgeError(message: "Accessibility permission is missing. System Settings > Privacy & Security > "
                          + "Accessibility: enable the app running this shell, then restart it.")
    }
    if state["locked"] as? Bool == true {
        throw BridgeError(message: "The screen is locked; the accessibility tree is empty until it is unlocked.")
    }
}

func table(_ page: Page) -> Table {
    actionSpace(page.elements, menus: page.menus, backgroundClicks: page.backgroundClicks, windows: page.windows)
}

func show(_ page: Page, text: Bool = false) {
    var header: JSON = ["app": page.app, "window": page.window, "active": page.active,
                        "fingerprint": String(page.fingerprint.prefix(12))]
    if !page.complete {
        header["complete"] = false
        header["truncations"] = page.truncations
    }
    if page.truncated { header["truncated"] = "more elements than listed; scrolling brings others into view" }
    show(header, table(page), menus: page.menus, text: text ? page.text : nil)
}

func act(_ arguments: Arguments) throws -> Int32 {
    guard (3...4).contains(arguments.positional.count) else { throw Usage("act needs <app> <fingerprint> <operation> [target]") }
    let (app, fingerprint, operation) = (arguments.positional[0], arguments.positional[1], arguments.positional[2])
    try ready()
    if operation != "WAIT" {
        do { try holdInput() } catch let error as BridgeError {
            emit(["operation": operation, "outcome": "refused", "delivery": "not_delivered", "detail": error.message])
            return 1
        }
    }
    let page = try observe(app)
    guard fingerprint.count >= 8, page.fingerprint.hasPrefix(fingerprint) else {
        emit(["outcome": "stale", "delivery": "not_delivered",
              "detail": "The window changed since that observation; nothing was sent. Choose again from this one."])
        show(page)
        return 1
    }
    let text = arguments.values["--text"]
    let action: Action
    do {
        action = try resolve(table(page), Choice(
            operation: operation, target: arguments.positional.count == 4 ? arguments.positional[3] : nil, text: text,
            key: arguments.values["--key"], start: try arguments.integer("--start"), length: try arguments.integer("--length")))
    } catch let error as BridgeError {
        emit(["outcome": "refused", "delivery": "not_delivered", "detail": error.message])
        return 1
    }
    var line: JSON = ["outcome": "waited", "delivery": "not_delivered"]
    var code: Int32 = 0
    if operation == "WAIT" {
        let focus = settle(on: page)
        if focus.taken { (line, code) = outcome(.failure(BridgeError(message: "the app came forward during the wait", focus: focus))) }
    } else {
        let refusal = machineWideRefusal(bundle: page.bundle, app: page.app, operation: operation,
                                         allowed: arguments.flags.contains("--machine-wide"))
        let result: Result<[String: Any], BridgeError> = refusal.map { .failure($0) }
            ?? Bridge.act(action, on: page, text: textOperations.contains(operation) ? text : nil)
        (line, code) = outcome(result)
    }
    emit(JSON(dictionaryLiteral: ("operation", operation), ("label", action.label)).merging(line))
    do {
        show(try observe(app, instance: page.instance))
    } catch let error as BridgeError {
        emit(["unobserved": error.message])
    }
    return code
}

func main(_ arguments: [String]) -> Int32 {
    guard let command = arguments.first, !["-h", "--help", "help"].contains(command) else {
        print(usage)
        return arguments.isEmpty ? 2 : 0
    }
    let rest = arguments.dropFirst()
    do {
        switch command {
        case "--version":
            print("open-computer-use \(version)")
        case "status":
            emit(JSON(sorted: status()))
        case "apps":
            emit(["apps": runningApps()])
        case "observe":
            let options = try Arguments(rest, flags: ["--text"])
            guard options.positional.count == 1 else { throw Usage("observe needs one app: name, bundle id or pid") }
            try ready()
            show(try observe(options.positional[0]), text: options.flags.contains("--text"))
        case "act":
            return try act(Arguments(rest, values: ["--text", "--key", "--start", "--length"], flags: ["--machine-wide"]))
        case "screenshot":
            let options = try Arguments(rest, values: ["--window", "-o", "--output"], flags: ["--front"])
            guard options.positional.count == 1 else { throw Usage("screenshot needs one app") }
            let path = options.values["-o"] ?? options.values["--output"]
                ?? NSTemporaryDirectory() + "open-computer-use-\(DispatchTime.now().uptimeNanoseconds).png"
            return pointer(["shot", options.positional[0], path] + (options.values["--window"].map { [$0] } ?? [])
                           + (options.flags.contains("--front") ? ["--front"] : []))
        case "click", "scroll", "drag", "type":
            let allowed: [String: Set<String>] = ["click": ["--right", "--double"]]
            _ = try Arguments(rest, values: command == "type" ? ["--text", "--key"] : [], flags: allowed[command] ?? [])
            return pointer(arguments)
        case "sim":
            return simulator(Array(rest))
        case "device":
            return physicalDevice(Array(rest))
        default:
            throw Usage("unknown command \(command)")
        }
        return 0
    } catch let error as Usage {
        FileHandle.standardError.write(Data("open-computer-use: error: \(error.message)\n\n\(usage)\n".utf8))
        return 2
    } catch let error as BridgeError {
        FileHandle.standardError.write(Data("open-computer-use: \(error.message)\n".utf8))
        return 1
    } catch {
        FileHandle.standardError.write(Data("open-computer-use: \(error)\n".utf8))
        return 1
    }
}

// Each line reaches the caller as it is printed, so an outcome survives a later crash,
// and a reader that goes away is an error, not a signal that kills the command mid-way.
setvbuf(stdout, nil, _IOLBF, 0)
signal(SIGPIPE, SIG_IGN)
exit(main(Array(CommandLine.arguments.dropFirst())))
