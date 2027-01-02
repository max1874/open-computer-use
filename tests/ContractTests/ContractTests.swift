// Regression contracts. Run in CI, never on the owner's workstation.

import AppKit
import XCTest
@testable import Bridge
@testable import Core
@testable import Device
@testable import Simulator

func field(_ index: String, _ name: String, operations: [String] = ["SELECT_TEXT", "KEY_CHORD", "DRAG"]) -> Element {
    Element(index: index, path: "0.\(index)", role: "AXTextArea", label: name, value: "Hello",
            frame: CGRect(x: 0, y: 0, width: 100, height: 100), operations: operations)
}

final class ChoiceContracts: XCTestCase {
    var elements = [field("1", "Source"), field("2", "Destination")]
    var backgroundClicks: Set<String> = []

    func decide(_ operation: String, _ target: String? = nil, key: String? = nil) throws -> Action {
        try resolve(actionSpace(elements, backgroundClicks: backgroundClicks),
                    Choice(operation: operation, target: target, key: key))
    }

    func testNumericLabelsAreDistinctFromReferencesAndKeepTheNativePath() throws {
        elements = [("2", "0.7", "Delete"), ("15", "0.3", "2")].map {
            Element(index: $0.0, path: $0.1, role: "AXButton", label: $0.2,
                    frame: CGRect(x: 0, y: 0, width: 30, height: 30), operations: ["PRESS"])
        }
        let rows = actionSpace(elements).rows
        XCTAssertEqual(rows.map { [$0["index"] as? String, $0["label"] as? String] }, [["e2", "Delete"], ["e15", "2"]])
        XCTAssertEqual(try decide("PRESS", "e15").path, "0.3")
        XCTAssertThrowsError(try decide("PRESS", "2"))
    }

    func testOptionReferencesArePrefixedWithoutChangingTheNativeChoice() throws {
        elements[0].role = "AXPopUpButton"
        elements[0].label = "Color"
        elements[0].operations = ["SELECT"]
        elements[0].options = [Option(index: "1:0", label: "Green", child: 0)]
        let action = try decide("SELECT", "e1:0")
        XCTAssertEqual(action.path, "0.1")
        XCTAssertEqual(action.option?.child, 0)
        XCTAssertEqual(action.label, "Color → Green")
    }

    func testRetiredOperationsCannotBeSelected() {
        for operation in ["DRAG", "DRAG_POINT", "CLICK_POINT", "TYPE_KEYS", "INCREMENT", "DECREMENT"] {
            XCTAssertThrowsError(try decide(operation, "e1"), operation)
        }
    }

    func testClickRequiresAnObservedNativeSelectionCapability() {
        elements[0].operations = ["CLICK"]
        XCTAssertNil(actionSpace(elements).targets["CLICK"])
        backgroundClicks = ["1"]
        XCTAssertEqual(actionSpace(elements, backgroundClicks: backgroundClicks).targets["CLICK"]?["e1"]?.op, "CLICK")
    }

    func testScrollChoicesKeepContainersAndBindTheSelectedArea() throws {
        elements = [
            Element(index: "1", path: "0.sidebar", role: "AXScrollArea", label: "Sidebar",
                    frame: CGRect(x: 0, y: 0, width: 200, height: 500), operations: ["SCROLL_DOWN"]),
            Element(index: "2", path: "0.detail", role: "AXScrollArea", label: "Document",
                    frame: CGRect(x: 200, y: 0, width: 600, height: 500), operations: ["SCROLL_UP", "SCROLL_DOWN"]),
            Element(index: "3", path: "0.sidebar.0", role: "AXStaticText", label: "Sidebar",
                    frame: CGRect(x: 0, y: 0, width: 200, height: 30), operations: ["CLICK"]),
        ]
        backgroundClicks = ["3"]
        let table = actionSpace(elements, backgroundClicks: backgroundClicks)
        XCTAssertEqual(table.targets["SCROLL_DOWN"]?.keys.sorted(), ["e1", "e2"])
        XCTAssertNil(table.controls["SCROLL_DOWN"])
        let action = try decide("SCROLL_DOWN", "e1")
        XCTAssertEqual(action.path, "0.sidebar")
        XCTAssertThrowsError(try decide("SCROLL_DOWN", "e3"))
        XCTAssertThrowsError(try decide("SCROLL_UP", "e1"))
    }

    func testScrollIsAbsentWithoutAnObservedScrollCapability() {
        XCTAssertNil(actionSpace(elements).targets["SCROLL_DOWN"])
        XCTAssertThrowsError(try decide("SCROLL_DOWN"))
    }

    func testUnofferedShortcutIsRefused() throws {
        XCTAssertThrowsError(try decide("KEY_CHORD", "e1", key: "cmd+q"))
        XCTAssertEqual(try decide("KEY_CHORD", "e1", key: "cmd+a").key, "cmd+a")
    }

    func testWindowContextIsOnlyAddedWhenItDistinguishesTargets() {
        elements[0].window = "Document"
        XCTAssertNil(actionSpace(elements, windows: 1).rows[0]["window"])
        XCTAssertEqual(actionSpace(elements, windows: 2).rows[0]["window"] as? String, "Document")
    }

    func testAnUnprovenElementIsListedButOffersNothing() {
        elements[0].identityProven = false
        let table = actionSpace(elements)
        XCTAssertEqual(table.rows[0]["identity_proven"] as? Bool, false)
        XCTAssertEqual(table.rows[0]["operations"] as? [String], [])
        XCTAssertNil(table.targets["KEY_CHORD"]?["e1"])
    }
}

final class OutcomeContracts: XCTestCase {
    func testFocusViolationIsTerminalButDoesNotEraseDelivery() {
        let delivered = outcome(.success(["disposition": Delivery.deliveredUnverified.disposition, "took_focus": true]))
        XCTAssertEqual(delivered.code, 3)
        XCTAssertEqual(delivered.line["outcome"] as? String, "focus_violation")
        XCTAssertEqual(delivered.line["delivery"] as? String, "delivered_unverified")
        let lost = outcome(.failure(BridgeError(message: "reply unavailable", delivery: .uncertain,
                                                focus: FocusFacts(taken: true, restored: true))))
        XCTAssertEqual(lost.code, 3)
        XCTAssertEqual(lost.line["delivery"] as? String, "delivery_uncertain")
        XCTAssertEqual((lost.line["restored"] as? [String: Bool])?["frontmost"], true)
    }

    func testOnlyAProvenRefusalIsSafeToRetry() {
        XCTAssertEqual(outcome(.failure(BridgeError(message: "no such element"))).code, 1)
        XCTAssertEqual(outcome(.failure(BridgeError(message: "stale: the observed process restarted"))).line["outcome"]
                       as? String, "stale")
        for delivery in [Delivery.uncertain, .deliveredUnverified] {
            let result = outcome(.failure(BridgeError(message: "timed out", delivery: delivery)))
            XCTAssertEqual(result.code, 2)
            XCTAssertTrue((result.line["detail"] as? String)?.hasSuffix("Read the window before sending anything else.") == true)
        }
        XCTAssertEqual(outcome(.success([:])).line["delivery"] as? String, "delivered_unverified")
        XCTAssertEqual(outcome(.success(["verified": true])).line["delivery"] as? String, "delivered_verified")
    }

    func testSettingsChangeIsRefusedUnlessTheCallerAllowsIt() {
        let refused = machineWideRefusal(bundle: "com.apple.systempreferences", app: "System Settings",
                                         operation: "PRESS", allowed: false)
        XCTAssertEqual(refused?.delivery, .notDelivered)
        XCTAssertNil(machineWideRefusal(bundle: "com.apple.systempreferences", app: "System Settings",
                                        operation: "CLICK", allowed: false))
        XCTAssertNil(machineWideRefusal(bundle: "com.apple.systempreferences", app: "System Settings",
                                        operation: "PRESS", allowed: true))
        XCTAssertNil(machineWideRefusal(bundle: "com.apple.TextEdit", app: "TextEdit", operation: "PRESS", allowed: false))
    }

    func testPrintedLinesKeepTheirKeyOrderAndText() {
        let line: JSON = ["index": "e1", "role": "Button", "label": "发送 \"now\"", "checked": false, "selection": [0, 2]]
        XCTAssertEqual(line.text, #"{"index": "e1", "role": "Button", "label": "发送 \"now\"", "checked": false, "selection": [0, 2]}"#)
    }
}

final class SimulatorContracts: XCTestCase {
    func box(_ x: Double, _ y: Double, _ width: Double = 40, _ height: Double = 40) -> [String: Any] {
        ["x": x, "y": y, "width": width, "height": height]
    }

    func screen(_ children: [[String: Any]]) -> [Element] {
        var nodes = flatten([["role": "AXApplication", "AXLabel": "Ferry", "frame": box(0, 0, 400, 800),
                              "pid": 7, "children": children]])
        nameUnnamed(&nodes)
        return elements(nodes)
    }

    func testAnUnnamedControlIsNamedByWhatItContains() {
        let found = screen([["role": "AXButton", "AXLabel": " ", "frame": box(10, 10),
                             "children": [["role": "AXImage", "AXLabel": "Attach file", "frame": box(10, 10)]]]])
        XCTAssertEqual(found.map(\.label), ["Attach file"])
        XCTAssertEqual(found.first?.operations, ["PRESS"])
    }

    func testOnlyEnabledVisibleControlsOfferAnything() {
        let found = screen([
            ["role": "AXButton", "AXLabel": "Send", "enabled": false, "frame": box(10, 10)],
            ["role": "AXButton", "AXLabel": "Below", "frame": box(10, 900)],
            ["role": "AXTextArea", "AXLabel": "Message", "frame": box(10, 100, 200, 40)],
        ])
        XCTAssertEqual(found.map(\.label), ["Message"])
        XCTAssertEqual(found.first?.operations, ["PASTE_TEXT"])
    }

    func testTwoControlsWithOneIdentityAreNotActionable() {
        let found = screen([["role": "AXButton", "AXLabel": "Dictate", "frame": box(10, 10)],
                            ["role": "AXButton", "AXLabel": "Dictate", "frame": box(60, 10)],
                            ["role": "AXButton", "AXLabel": "Dictate", "AXUniqueId": "mic", "frame": box(110, 10)]])
        XCTAssertEqual(found.map(\.identityProven), [false, false, true])
        let table = actionSpace(found, controls: ["WAIT"])
        XCTAssertEqual(table.targets["PRESS"]?.keys.sorted(), ["e3"])
        XCTAssertEqual(table.controls.keys.sorted(), ["WAIT"])
    }

    func testATouchLandsOnlyOnTheElementOrWhatItContains() {
        var nodes = flatten([["role": "AXApplication", "AXLabel": "Ferry", "frame": box(0, 0, 400, 800), "pid": 7,
                              "children": [
                                  ["role": "AXCell", "AXLabel": "Row", "frame": box(0, 400, 400, 200), "pid": 7,
                                   "children": [["role": "AXStaticText", "AXLabel": "Hi", "frame": box(10, 410), "pid": 7],
                                                ["role": "AXButton", "AXLabel": "Delete", "frame": box(300, 410), "pid": 7]]],
                                  ["role": "AXButton", "AXLabel": "Photos", "frame": box(20, 450, 200, 40), "pid": 7],
                              ]]])
        nameUnnamed(&nodes)
        let published = elements(nodes)
        let screen = Screen(header: [:], pid: 7, nodes: nodes, elements: published, table: actionSpace(published),
                            text: "", fingerprint: "")
        let row = published.first { $0.label == "Row" }!
        let landing = { (path: String) in nodes.first { $0.path == path }! }
        XCTAssertTrue(lands(landing("0.0"), on: row, in: screen))
        XCTAssertTrue(lands(landing("0.0.0"), on: row, in: screen))
        // A listed control inside the row is that control, not the row.
        XCTAssertFalse(lands(landing("0.0.1"), on: row, in: screen))
        // The menu item lies inside the row's frame, but it is not the row.
        XCTAssertFalse(lands(landing("0.1"), on: row, in: screen))
        // A container larger than the row is not the row either.
        XCTAssertFalse(lands(landing("0"), on: row, in: screen))
    }

    func testAPasswordFieldIsSecureWhateverItsRole() {
        let found = screen([["role": "AXTextField", "subrole": "AXSecureTextField", "AXValue": "Password (if enabled)",
                             "AXUniqueId": "access-password", "frame": box(10, 10, 300, 20)]])
        XCTAssertEqual(found.first?.secure, true)
        XCTAssertEqual(found.first?.value, "")
    }

    func testOneCommandAtATimeLooksAtASimulatorAndOneTouchesIt() throws {
        let udid = UUID().uuidString
        let reading = try lease(udid, "read"), touching = try lease(udid, "input")
        XCTAssertThrowsError(try lease(udid, "read"))
        XCTAssertThrowsError(try lease(udid, "input"))
        close(try lease(UUID().uuidString, "read"))
        close(reading)
        close(try lease(udid, "read"))
        close(touching)
    }

    func testOnlyListedSimulatorCommandsRun() {
        for outside in ["agent", "remote", "init", "serve", "boot", "shutdown", "erase", "list-devices", "device-port"] {
            XCTAssertFalse(commands.contains(outside), outside)
        }
    }

    func testALabelBesideASwitchMeansTheSwitchAtItsEnd() throws {
        let nodes = flatten([["role": "AXGroup", "frame": box(0, 0, 400, 50), "children": [
            ["role": "AXStaticText", "AXLabel": "Airplane", "frame": box(10, 10, 100, 20)],
            ["role": "AXCheckBox", "subrole": "AXSwitch", "frame": box(10, 5, 380, 40)],
        ]]])
        let found = try XCTUnwrap(choose(nodes, by: "--label", "Airplane", type: nil))
        XCTAssertTrue(found.toggles)
        XCTAssertEqual(found.centre, CGPoint(x: 359, y: 25))
        XCTAssertNil(try choose(nodes, by: "--label", "Bluetooth", type: nil))
    }

    func testTextThatCannotBeTypedWholeIsNotTypedAtAll() throws {
        XCTAssertEqual(try typing("aB").count, 6)
        XCTAssertThrowsError(try typing("caf\u{e9}"))
    }
}

final class DeviceContracts: XCTestCase {
    func testOnlyListedDeviceCommandsRun() {
        for outside in ["agent", "remote", "init", "serve", "boot", "shutdown", "erase"] {
            XCTAssertFalse(deviceCommands.contains(outside), outside)
        }
    }

    func testDeviceResolutionMatchesExactAndRefusesAmbiguous() throws {
        let ipad = PhysicalDevice(udid: "00008132-AAA", name: "iPad Pro", connectionType: "usb",
                                  productType: "iPad16,3", marketingName: "iPad Pro 11-inch", osVersion: "27.2.1",
                                  pairingState: "paired", ddiAvailable: true)
        let phone1 = PhysicalDevice(udid: "00008140-111", name: "iPhone", connectionType: "usb",
                                    productType: nil, marketingName: nil, osVersion: nil, pairingState: nil, ddiAvailable: nil)
        let phone2 = PhysicalDevice(udid: "00008140-222", name: "iPhone", connectionType: "usb",
                                    productType: nil, marketingName: nil, osVersion: nil, pairingState: nil, ddiAvailable: nil)
        let all = [ipad, phone1, phone2]
        XCTAssertEqual(try resolvePhysicalDevice("iPad Pro", in: all), ipad)
        XCTAssertEqual(try resolvePhysicalDevice("ipad pro", in: all), ipad)
        XCTAssertEqual(try resolvePhysicalDevice("00008140-222", in: all), phone2)
        XCTAssertThrowsError(try resolvePhysicalDevice("iPhone", in: all))
        XCTAssertThrowsError(try resolvePhysicalDevice("Missing", in: all))
    }

    func testKeyUsageAndChordParsing() throws {
        XCTAssertEqual(try parseKeyUsage("return"), 0x28)
        XCTAssertEqual(try parseKeyUsage("a"), 0x04)
        XCTAssertEqual(try parseKeyUsage("0x29"), 0x29)
        XCTAssertEqual(try parseKeyUsage("41"), 41)
        // Single-digit numeric key parses as HID keycode (matching `sim key`), not digit '4'.
        XCTAssertEqual(try parseKeyUsage("4"), 4)
        XCTAssertEqual(try parseKeyUsage("digit-4"), 0x21)
        XCTAssertThrowsError(try parseKeyUsage("0xFF"))
        let (mods, key) = try parseKeyChord("cmd+shift+a")
        XCTAssertEqual(mods, [0xE3, 0xE1])
        XCTAssertEqual(key, 0x04)
        let (numMods, numKey) = try parseKeyChord("cmd+1")
        XCTAssertEqual(numMods, [0xE3])
        XCTAssertEqual(numKey, 0x1E)
        // Non-modifier keys must be refused in modifier positions.
        XCTAssertThrowsError(try parseModifierUsage("return"))
        XCTAssertThrowsError(try parseKeyChord("return+a"))
        XCTAssertThrowsError(try parseKeyChord("a"))
    }

    func testTextValidationRejectsEmptyAndNonUSCharacters() throws {
        XCTAssertNoThrow(try validateUSText("Hello, Ferry 123!\n"))
        XCTAssertThrowsError(try validateUSText(""))
        XCTAssertThrowsError(try validateUSText("caf\u{e9}"))
        XCTAssertThrowsError(try validateUSText("中文"))
    }

    func testBatchBuildsStepsAndRejectsUnknownOrNestedBatch() throws {
        let (steps, cont) = try buildSteps("batch", [
            "--step", "tap -x 100 -y 200",
            "--step", "sleep 0.25",
            "--step", "type 'hello world'",
            "--step", "button home",
        ])
        XCTAssertFalse(cont)
        XCTAssertEqual(steps.map { $0["op"] as? String }, ["tap", "sleep", "type", "button"])
        XCTAssertThrowsError(try buildSteps("batch", ["--step", "batch --step 'button home'"]))
        XCTAssertThrowsError(try buildSteps("batch", ["--step", "erase"]))
        // Reading stdin a second time (e.g. type --stdin inside batch --stdin) must be refused.
        var consumed = true
        XCTAssertThrowsError(try buildSingleStep("type", ["--stdin"], stdinConsumed: &consumed))
    }

    func testHelperTimeoutAndExitCodesMatchDeliveryContract() throws {
        XCTAssertEqual(exitCode(for: .notDelivered), 1)
        XCTAssertEqual(exitCode(for: .uncertain), 2)
        let longTouch = try buildSteps("touch", ["-x", "100", "-y", "100", "--down", "--up", "--delay", "60"]).steps
        XCTAssertGreaterThan(helperTimeout(for: longTouch), 100)
        let longText = try buildSteps("type", [String(repeating: "a", count: 1200)]).steps
        XCTAssertGreaterThan(helperTimeout(for: longText), 140)
    }

    func testDefaultScreenshotPathsDoNotCollideWithinSameSecond() throws {
        let (steps, _) = try buildSteps("batch", ["--step", "screenshot", "--step", "screenshot"])
        let paths = steps.compactMap { $0["output"] as? String }
        XCTAssertEqual(paths.count, 2)
        XCTAssertNotEqual(paths[0], paths[1])
    }

    func testDeviceLeaseBlocksConcurrentAccess() throws {
        let id = "test-\(UUID().uuidString)"
        let fd = try deviceLease(id)
        XCTAssertThrowsError(try deviceLease(id))
        close(fd)
        let fd2 = try deviceLease(id)
        close(fd2)
    }
}

final class FocusContracts: XCTestCase {
    func open(_ app: String, _ options: String...) throws -> NSRunningApplication {
        let open = try Process.run(URL(fileURLWithPath: "/usr/bin/open"), arguments: options + ["-a", app])
        open.waitUntilExit()
        for _ in 0..<100 {
            if let running = NSWorkspace.shared.runningApplications.first(where: { $0.localizedName == app }) { return running }
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))  // the list of apps follows the main run loop
        }
        return try XCTUnwrap(nil, "\(app) did not start")
    }

    func wait(for app: NSRunningApplication) -> Bool {
        for _ in 0..<100 where frontmostPID() != app.processIdentifier { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
        return frontmostPID() == app.processIdentifier
    }

    func testAnAppThatComesForwardIsReportedAndSentBack() throws {
        let target = try open("Calculator", "-g")
        let user = try open("TextEdit", "-n")
        defer { [target, user].forEach { $0.forceTerminate() } }
        XCTAssertTrue(wait(for: user))
        XCTAssertFalse(watchingFocus(of: target.processIdentifier) { usleep(100_000) }.focus.taken)

        let facts = watchingFocus(of: target.processIdentifier) {
            _ = try self.open("Calculator")
            usleep(300_000)
        }.focus
        XCTAssertTrue(facts.taken)
        XCTAssertTrue(facts.restored)
        XCTAssertTrue(wait(for: user))
    }
}
