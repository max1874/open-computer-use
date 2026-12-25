// One booted simulator, spoken to directly: its displays, its hinge, and touches,
// keys and buttons, over the XPC services Xcode's own Device Hub uses. Nothing here
// opens a window or touches the Mac's pointer or focus.
//
// The services, message fields and private XPC functions come from AXe 2.0.4 and
// the IDB code inside it (MIT, see LICENSE). They are Xcode's internals and can
// change with any Xcode; every wait is bounded, so a change fails and says so.

import Core
import Darwin
import Foundation
import ImageIO
import XPC

@objc private protocol SimDevice {
    @objc(UDID) var udid: UUID { get }
    var name: String { get }
    var state: UInt64 { get }
    @objc(lookup:error:) func lookup(_ service: String, error: NSErrorPointer) -> mach_port_t
    @objc(sendAccessibilityRequestAsync:completionQueue:completionHandler:)
    func send(_ request: AnyObject, queue: DispatchQueue, handler: @escaping (AnyObject?) -> Void)
}
@objc private protocol SimContext {
    @objc(sharedServiceContextForDeveloperDir:error:)
    static func shared(_ developer: String, error: NSErrorPointer) -> AnyObject?
    @objc(defaultDeviceSetWithError:) func devices(_ error: NSErrorPointer) -> AnyObject?
}
@objc private protocol SimSet { var devices: [AnyObject] { get } }

@objc private protocol AutomationProvider {
    @objc(connectionProviderForSimDevice:) static func provider(for device: AnyObject) -> AnyObject?
}
@objc private protocol AutomationSession {
    @objc(requestSessionWithDaemonConnectionProvider:completion:)
    static func request(_ provider: AnyObject, completion: @escaping (AnyObject?, NSError?) -> Void)
    @objc(enableAutomationModeWithError:) func enable() throws
    @objc(loadAccessibilityWithTimeout:reply:) func load(_ timeout: Double, reply: @escaping (Bool, NSError?) -> Void)
    func invalidate()
}

final class Device {
    private let device: SimDevice
    let udid: String
    let name: String
    private var opened: Hand?

    private init(_ device: SimDevice) {
        self.device = device
        (udid, name) = (device.udid.uuidString, device.name)
    }

    /// The selected Xcode's developer directory.
    private static let xcode = ProcessInfo.processInfo.environment["DEVELOPER_DIR"]
        ?? (try? FileManager.default.destinationOfSymbolicLink(atPath: "/var/db/xcode_select_link"))
        ?? "/Applications/Xcode.app/Contents/Developer"

    /// Every booted simulator of the selected Xcode.
    static func booted() throws -> [Device] {
        guard dlopen("/Library/Developer/PrivateFrameworks/CoreSimulator.framework/CoreSimulator", RTLD_NOW) != nil,
              let type: AnyClass = NSClassFromString("SimServiceContext") else {
            throw BridgeError(message: "CoreSimulator is not on this Mac; install Xcode")
        }
        var error: NSError?
        guard let context = unsafeBitCast(type, to: SimContext.Type.self).shared(xcode, error: &error),
              let set = unsafeBitCast(context, to: SimContext.self).devices(&error) else {
            throw BridgeError(message: "could not list simulators: \(error?.localizedDescription ?? "no answer")")
        }
        return unsafeBitCast(set, to: SimSet.self).devices.map { unsafeBitCast($0, to: SimDevice.self) }
            .filter { $0.state == 3 }.map(Device.init)
    }

    /// Opened by the first touch or key and kept while the command goes on touching.
    func hand() throws -> Hand {
        if let opened { return opened }
        let hand = try Hand(self)
        opened = hand
        return hand
    }

    func accessibility(_ request: AnyObject, queue: DispatchQueue, reply: @escaping (AnyObject?) -> Void) {
        device.send(request, queue: queue, handler: reply)
    }

    /// From iOS 27 an app can keep its accessibility to itself until a UI test asks for it. Ask as
    /// Xcode does: open an automation session, load accessibility, and close the session again.
    func loadAccessibility() throws {
        for name in ["XCTDaemonControl", "XCUIAutomation"] {
            guard dlopen("\(Self.xcode)/../SharedFrameworks/\(name).framework/\(name)", RTLD_NOW) != nil else {
                throw BridgeError(message: "Xcode's \(name) could not be loaded: \(String(cString: dlerror()))")
            }
        }
        guard let providers: AnyClass = NSClassFromString("XCUIDeviceRemoteDaemonConnectionProvider"),
              let sessions: AnyClass = NSClassFromString("XCUIDeviceRemoteAutomationSession"),
              let provider = unsafeBitCast(providers, to: AutomationProvider.Type.self).provider(for: device) else {
            throw BridgeError(message: "this Xcode offers no automation session for simulators")
        }
        let opened = Answer<(AnyObject?, NSError?)>(), loaded = Answer<(Bool, NSError?)>()
        unsafeBitCast(sessions, to: AutomationSession.Type.self).request(provider) { opened.give(($0, $1)) }
        let answer = opened.wait(5)
        guard let object = answer?.0 else {
            throw BridgeError(message: "the simulator opened no automation session: \(answer?.1?.localizedDescription ?? "no answer")")
        }
        let session = unsafeBitCast(object, to: AutomationSession.self)
        defer { session.invalidate() }
        try session.enable()
        session.load(5) { loaded.give(($0, $1)) }
        guard loaded.wait(5)?.0 == true else {
            throw BridgeError(message: "the simulator did not load accessibility")
        }
    }

    func service(_ name: String, event: @escaping (xpc_object_t) -> Void = { _ in }) throws -> Service {
        var error: NSError?
        let port = device.lookup(name, error: &error)
        guard port != 0, let service = Service(port: port, event: event) else {
            throw BridgeError(message: "the simulator does not offer \(name): \(error?.localizedDescription ?? "no connection")")
        }
        return service
    }

    // MARK: Displays

    /// The built-in displays as iOS reports them now.
    private func displays() throws -> [Display] {
        let reply = try service("com.apple.coredevice.feature.getdisplayinfo")
            .ask(try coreDevice("com.apple.coredevice.action.displayinfo", [:]), within: 3)
        guard let output = reply["CoreDevice.output"] as? [String: Any],
              let rows = output["displays"] as? [[String: Any]] else {
            throw BridgeError(message: "the simulator's display report could not be read")
        }
        return rows.filter { ($0["type"] as? [String: Any])?["integrated"] != nil }
            .compactMap { Display($0, backlight: output["backlightState"] as? String) }
    }

    /// The display that is in use, once a fold has settled: while one is under way, and for 3 s
    /// after closing, the display being left stays lit. A report that has not changed for 5 s
    /// has settled whatever it says. `whileLit` does not wait for the other display. A simulator
    /// that is still starting is waited for.
    func screen(within limit: TimeInterval = 30, whileLit: Bool = false) throws -> (active: Display, others: [Display]) {
        let deadline = uptime() + limit
        var last: [Display] = [], since = uptime(), failure = "no built-in display has started yet"
        repeat {
            do {
                let now = try displays()
                if now != last { (last, since) = (now, uptime()) }
                let active = now.filter { now.count == 1 || $0.active == true }
                if active.count == 1, active[0].backlight != "unknown" {
                    let others = now.filter { $0.id != active[0].id }
                    if whileLit || !others.contains(where: \.lit) || uptime() - since > 5 { return (active[0], others) }
                    failure = "the displays are still changing"
                }
            } catch let error as BridgeError { failure = error.message }
            usleep(100_000)
        } while uptime() < deadline
        throw BridgeError(message: failure)
    }

    // MARK: Hinge

    /// One fresh reading of the hinge, in degrees: 0 closed, 180 open.
    func hinge() throws -> Double {
        let channel = UUID(), started = uptime(), answer = Answer<Double>()
        let degrees: [String: Any] = ["symbol": "°", "converter": ["coefficient": 1.0, "constant": 0.0]]
        let motion = try service("com.apple.coredevice.feature.monitormotion") { event in
            guard let message = plain(event) as? [String: Any],
                  let status = message["CoreDevice.XPCMessageKey.sideChannelStatus"] as? [String: Any],
                  let samples = (status["pushing"] as? [String: Any])?["elements"] as? [[String: Any]] else { return }
            // At rest the velocity is reported invalid (Xcode 27.3); only the angle has to hold.
            for sample in samples where sample["isAngleValid"] as? Bool == true {
                if let time = sample["timestamp"] as? Double, time >= started,
                   let angle = (sample["mechanicalAngle"] as? [String: Any])?["value"] as? Double { answer.give(angle) }
            }
        }
        motion.tell(try coreDevice("com.apple.coredevice.action.streamhingeangle", [
            "actualInput": ["changeThreshold": ["value": 0.1, "unit": degrees],
                            "updateInterval": [Int64(0), UInt64(100_000_000_000_000_000)] as [Any]] as [String: Any],
            "streamProxy": ["sideChannel": channel],
        ]))
        guard let angle = answer.wait(3) else { throw BridgeError(message: "the simulator did not report a hinge angle") }
        return angle
    }

    /// Send one of Device Hub's own controls: the hinge slider or the orientation picker.
    func control(_ source: String, type: String, value: Any) throws {
        guard let data = IOCFSerialize(["provider": "com.apple.Virtualization.VirtualMachines", "source": source,
                                        "type": type, "value": value] as CFDictionary, 1)?.takeRetainedValue() else {
            throw BridgeError(message: "could not encode the \(source) event")
        }
        let name = "com.apple.coredevice.feature.remote.hid.vendordefined"
        // The simulator makes a set of input devices for each connection and removes them when it
        // closes. That takes 0.2 s, and over 1 s right after a touch connection has closed, so an
        // event is sent only once the barrier has been answered: closing earlier would lose it.
        opened = nil
        let vendor = try service(name)
        _ = try vendor.ask(["isBarrier": true], within: 10)
        vendor.tell(["messageType": "IndigoVendorDefinedEvent", "isBarrier": false, "featureIdentifier": name,
                     "payload": ["usagePage": UInt64(0xFF61), "usage": UInt64(0x5B), "version": UInt64(0),
                                 "data": data as Data] as [String: Any]])
        vendor.drain()
    }

    private func coreDevice(_ action: String, _ input: [String: Any]) throws -> [String: Any] {
        guard let version = Bundle(path: "/Library/Developer/PrivateFrameworks/CoreDevice.framework")?
            .object(forInfoDictionaryKey: "CFBundleVersion") as? String else {
            throw BridgeError(message: "CoreDevice is not on this Mac; open Xcode once")
        }
        let parts = version.split(separator: ".").compactMap { UInt64($0) }
        return ["CoreDevice.actionIdentifier": action, "CoreDevice.deviceIdentifier": udid,
                "CoreDevice.invocationIdentifier": UUID().uuidString, "CoreDevice.CoreDeviceDDIProtocolVersion": Int64(1),
                "CoreDevice.coreDeviceVersion": ["components": parts, "originalComponentsCount": Int64(parts.count),
                                                 "stringValue": version] as [String: Any],
                "CoreDevice.input": input]
    }

    // MARK: Screenshot

    /// The active display as a PNG, the way it is being held.
    func screenshot(to path: String) throws -> (width: Int, height: Int) {
        let shot = try process("/usr/bin/xcrun", ["simctl", "io", udid, "screenshot", "--type=png",
                                                  "--display=\(screen().active.id)", path])
        guard shot.status == 0, let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let picture = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = picture[kCGImagePropertyPixelWidth] as? Int, let height = picture[kCGImagePropertyPixelHeight] as? Int else {
            throw BridgeError(message: "the screenshot failed: \(shot.error)")
        }
        return (width, height)
    }
}

func uptime() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

@_silgen_name("IOCFSerialize")
private func IOCFSerialize(_ object: CFTypeRef, _ options: CFOptionFlags) -> Unmanaged<CFData>?

struct Display: Equatable {
    let id: UInt32
    let uuid: String
    /// Only a device with several built-in displays says which is active.
    let active: Bool?
    let primary: Bool
    let backlight: String
    let rotation: Int
    let pixels: CGSize
    let scale: Double

    init?(_ row: [String: Any], backlight shared: String?) {
        guard let id = row["displayId"] as? UInt64, let pixels = row["nativeSize"] as? [Double], pixels.count == 2,
              let scale = row["pointScale"] as? Int64, scale > 0, pixels.allSatisfy({ $0 > 0 }),
              let rotation = (row["currentOrientation"] as? String).flatMap({ Int($0.dropFirst(3)) }),
              [0, 90, 180, 270].contains(rotation) else { return nil }
        self.id = UInt32(truncatingIfNeeded: id)
        uuid = row["uniqueId"] as? String ?? ""
        active = row["active"] as? Bool
        primary = row["primary"] as? Bool ?? false
        backlight = row["backlightState"] as? String ?? shared ?? "unknown"
        self.rotation = rotation
        self.pixels = CGSize(width: pixels[0], height: pixels[1])
        self.scale = Double(scale)
    }

    var lit: Bool { backlight == "activeOn" || backlight == "activeDimmed" }

    /// In points, the way it is being held.
    var size: CGSize {
        let native = CGSize(width: pixels.width / scale, height: pixels.height / scale)
        return rotation % 180 == 0 ? native : CGSize(width: native.height, height: native.width)
    }

    /// A point on the screen as held, as a fraction of the panel itself.
    func panel(_ point: CGPoint) throws -> CGPoint {
        guard CGRect(origin: .zero, size: size).insetBy(dx: -0.01, dy: -0.01).contains(point) else {
            throw BridgeError(message: "(\(point.x), \(point.y)) is outside the \(Int(size.width))x\(Int(size.height)) screen")
        }
        let (x, y) = (min(max(point.x / size.width, 0), 1), min(max(point.y / size.height, 0), 1))
        switch rotation {
        case 90: return CGPoint(x: y, y: 1 - x)
        case 180: return CGPoint(x: 1 - x, y: 1 - y)
        case 270: return CGPoint(x: 1 - y, y: x)
        default: return CGPoint(x: x, y: y)
        }
    }
}

// MARK: - Touches, keys and buttons

enum Step {
    /// One or two fingers down at, moved to, or lifted from these points.
    case touch([CGPoint], down: Bool)
    case key(Int, down: Bool)
    /// A usage on the HID consumer page.
    case button(Int, down: Bool)
    case wait(TimeInterval)
}

final class Hand {
    private static let digitizer = "com.apple.coredevice.feature.remote.hid.digitizer"
    private let device: Device
    private let service: Service
    private var touching: [CGPoint]?
    private var keys: [Int] = [], buttons: [Int] = []

    fileprivate init(_ device: Device) throws {
        self.device = device
        service = try device.service(Self.digitizer)
        _ = try service.ask(["isBarrier": true], within: 10)
        // iOS cancels a touch that is down within the first 0.1 s of a new connection (27.0): the
        // app sees nothing, and the command would report success.
        usleep(300_000)
    }

    /// Check every point first, then send the steps in time. Points chosen on a display that has
    /// since folded or turned are refused. A step that fails is never sent again; what is held at
    /// that moment is let go.
    func play(_ steps: [Step], on display: Display) throws {
        for case .touch(let points, _) in steps { for point in points { _ = try display.panel(point) } }
        let first = steps.firstIndex { if case .wait = $0 { return false } else { return true } } ?? steps.count
        for case .wait(let seconds) in steps[..<first] { usleep(UInt32(seconds * 1_000_000)) }
        let now = try device.screen().active
        guard now.id == display.id, now.rotation == display.rotation else {
            throw BridgeError(message: "the phone was folded or turned meanwhile; nothing was sent")
        }
        var due = uptime()
        do {
            for step in steps[first...] {
                if case .wait(let seconds) = step { due += seconds; continue }
                let early = due - uptime()
                if early > 0 { usleep(UInt32(early * 1_000_000)) }
                try send(step, on: display)
            }
            let rest = due - uptime()
            if rest > 0 { usleep(UInt32(rest * 1_000_000)) }
        } catch {
            for step in held { try? send(step, on: display) }
            service.drain()
            throw BridgeError(message: "the simulator stopped answering during the input; it may have arrived in part: "
                              + "\((error as? BridgeError)?.message ?? "\(error)")", delivery: .uncertain)
        }
        service.drain()
    }

    private var held: [Step] {
        (touching.map { [.touch($0, down: false)] } ?? []) + keys.reversed().map { .key($0, down: false) }
            + buttons.map { .button($0, down: false) }
    }

    private func send(_ step: Step, on display: Display) throws {
        let type: String, payload: [String: Any]
        switch step {
        case .touch(let points, let down):
            let at = try points.map { point -> [String: Any] in
                let panel = try display.panel(point)
                return ["x": Double(panel.x), "y": Double(panel.y)]
            }
            type = "IndigoDigitizerEvent"
            var event: [String: Any] = ["pointOne": at[0], "eventType": UInt64(!down ? 2 : touching == nil ? 0 : 1),
                                        "edge": UInt64(0), "target": UInt64(display.id)]
            if at.count > 1 { event["pointTwo"] = at[1] }
            payload = event
            touching = down ? points : nil
        case .key(let code, let down):
            (type, payload) = ("IndigoKeyboardButtonEvent", ["usageCode": UInt64(code), "state": UInt64(down ? 1 : 2)])
            if down { keys.append(code) } else { keys.removeAll { $0 == code } }
        case .button(let code, let down):
            (type, payload) = ("IndigoButtonEvent", ["usagePage": UInt64(0x0C), "usageCode": UInt64(code),
                                                     "state": UInt64(down ? 1 : 2)])
            if down { buttons.append(code) } else { buttons.removeAll { $0 == code } }
        case .wait: return
        }
        service.tell(["messageType": type, "isBarrier": false, "featureIdentifier": Self.digitizer, "payload": payload])
        _ = try service.ask(["isBarrier": true], within: 2)  // answered once the event has been taken
    }
}

// MARK: - XPC

final class Service {
    private static let functions = (0..<3).map {
        dlsym(dlopen(nil, RTLD_NOW), ["xpc_endpoint_create_mach_port_4sim", "xpc_connection_create_from_endpoint",
                                      "xpc_connection_enable_sim2host_4sim"][$0])
    }
    private let connection: xpc_connection_t
    private let queue = DispatchQueue(label: "open-computer-use.simulator")
    private var told = 0.0

    fileprivate init?(port: mach_port_t, event: @escaping (xpc_object_t) -> Void) {
        guard let endpoint = Self.functions[0], let connect = Self.functions[1], let enable = Self.functions[2],
              let target = unsafeBitCast(endpoint, to: (@convention(c) (mach_port_t, UInt64, UInt64) -> xpc_object_t?).self)(port, 0, 0),
              let connection = unsafeBitCast(connect, to: (@convention(c) (xpc_object_t) -> xpc_connection_t?).self)(target) else { return nil }
        // Without this the service sees the connection and never its messages.
        unsafeBitCast(enable, to: (@convention(c) (xpc_connection_t) -> Void).self)(connection)
        self.connection = connection
        xpc_connection_set_target_queue(connection, queue)
        xpc_connection_set_event_handler(connection, event)
        xpc_connection_resume(connection)
    }

    deinit { xpc_connection_cancel(connection) }

    func tell(_ message: [String: Any]) {
        xpc_connection_send_message(connection, wire(message))
        told = uptime()
    }

    func ask(_ message: [String: Any], within seconds: TimeInterval) throws -> [String: Any] {
        let answer = Answer<Any>()
        xpc_connection_send_message_with_reply(connection, wire(message), queue) { answer.give(plain($0) ?? "refused") }
        guard let reply = answer.wait(seconds) else { throw BridgeError(message: "no answer within \(Int(seconds)) s") }
        guard let fields = reply as? [String: Any], fields["CoreDevice.error"] == nil else {
            throw BridgeError(message: "the simulator refused the request")
        }
        return fields
    }

    /// An event sent just before the connection closes is lost, so it stays open 380 ms longer.
    func drain() {
        let left = told + 0.38 - uptime()
        if left > 0 { usleep(UInt32(left * 1_000_000)) }
    }
}

/// The first value given, waited for with a limit; a late one is dropped.
final class Answer<Value>: @unchecked Sendable {
    private let lock = NSLock(), arrived = DispatchSemaphore(value: 0)
    private var value: Value?

    func give(_ value: Value) {
        lock.lock()
        defer { lock.unlock() }
        guard self.value == nil else { return }
        self.value = value
        arrived.signal()
    }

    func wait(_ seconds: TimeInterval) -> Value? {
        guard arrived.wait(timeout: .now() + seconds) == .success else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

/// The Swift type decides the XPC type: the services tell UInt64, Int64 and Double apart.
private func wire(_ value: Any) -> xpc_object_t {
    switch value {
    case let fields as [String: Any]:
        let object = xpc_dictionary_create(nil, nil, 0)
        for (key, value) in fields { xpc_dictionary_set_value(object, key, wire(value)) }
        return object
    case let items as [Any]:
        let object = xpc_array_create(nil, 0)
        for item in items { xpc_array_append_value(object, wire(item)) }
        return object
    case let flag as Bool: return xpc_bool_create(flag)
    case let number as UInt64: return xpc_uint64_create(number)
    case let number as Int64: return xpc_int64_create(number)
    case let number as Double: return xpc_double_create(number)
    case let text as String: return xpc_string_create(text)
    case let data as Data: return data.withUnsafeBytes { xpc_data_create($0.baseAddress, $0.count) }
    case let id as UUID: return withUnsafeBytes(of: id.uuid) { xpc_uuid_create($0.bindMemory(to: UInt8.self).baseAddress!) }
    default: preconditionFailure("\(Swift.type(of: value)) has no XPC form here")
    }
}

private func plain(_ object: xpc_object_t) -> Any? {
    switch xpc_get_type(object) {
    case XPC_TYPE_DICTIONARY:
        var fields: [String: Any] = [:]
        xpc_dictionary_apply(object) { fields[String(cString: $0)] = plain($1); return true }
        return fields
    case XPC_TYPE_ARRAY: return (0..<xpc_array_get_count(object)).compactMap { plain(xpc_array_get_value(object, $0)) }
    case XPC_TYPE_BOOL: return xpc_bool_get_value(object)
    case XPC_TYPE_UINT64: return xpc_uint64_get_value(object)
    case XPC_TYPE_INT64: return xpc_int64_get_value(object)
    case XPC_TYPE_DOUBLE: return xpc_double_get_value(object)
    case XPC_TYPE_STRING: return xpc_string_get_string_ptr(object).map { String(cString: $0) }
    default: return nil
    }
}
