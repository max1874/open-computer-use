// The accessibility tree of the app in front on a simulator, read through the
// translator macOS uses for Device Hub. The recipe comes from AXe 2.0.4 and the
// IDB code inside it (MIT, see LICENSE); the field names are theirs.

import AppKit
import Core
import Foundation

@objc private protocol Translator {
    @objc(sharedInstance) static func shared() -> AnyObject
    @objc(setBridgeTokenDelegate:) func setDelegate(_ delegate: AnyObject)
    @objc(frontmostApplicationWithDisplayId:bridgeDelegateToken:)
    func frontmost(_ display: UInt32, token: String) -> AnyObject?
    @objc(objectAtPoint:displayId:bridgeDelegateToken:)
    func object(at point: CGPoint, display: UInt32, token: String) -> AnyObject?
    @objc(macPlatformElementFromTranslation:) func element(_ translation: AnyObject) -> AnyObject?
}
@objc private protocol Translation {
    var pid: Int32 { get }
    @objc(setBridgeDelegateToken:) func setToken(_ token: String)
}
@objc private protocol PlatformElement {
    var translation: AnyObject? { get }
    @objc(accessibilityMultipleAttributes:) func attributes(_ names: [String]) -> [String: Any]?
}
@objc private protocol TranslatorRequest {
    var requestType: UInt64 { get }
    @objc(setClientType:) func setClientType(_ type: UInt64)
}
@objc private protocol TranslatorResponse { @objc(emptyResponse) static func empty() -> AnyObject }

final class Reader: NSObject {
    private let device: Device
    private let translator: Translator
    private let empty: () -> AnyObject
    private let token = UUID().uuidString
    private let queue = DispatchQueue(label: "open-computer-use.accessibility")
    /// Past this every further question is answered empty, so a hung app cannot hold the command.
    private var deadline = 0.0

    init(_ device: Device) throws {
        guard dlopen("/System/Library/PrivateFrameworks/AccessibilityPlatformTranslation.framework/AccessibilityPlatformTranslation", RTLD_NOW) != nil,
              let type: AnyClass = NSClassFromString("AXPTranslator"),
              let response: AnyClass = NSClassFromString("AXPTranslatorResponse") else {
            throw BridgeError(message: "this macOS has no accessibility translator for simulators")
        }
        self.device = device
        translator = unsafeBitCast(unsafeBitCast(type, to: Translator.Type.self).shared(), to: Translator.self)
        empty = { unsafeBitCast(response, to: TranslatorResponse.Type.self).empty() }
        super.init()
        translator.setDelegate(self)
    }

    /// The whole tree of the app in front. A simulator that has just started, or an app that is
    /// just opening, answers with nothing or an empty application for a moment.
    func tree(_ fields: Set<Field> = Set(Field.allCases)) throws -> [String: Any] {
        let display = try device.screen().active
        let limit = uptime() + 10
        var last: [String: Any]?
        repeat {
            deadline = uptime() + 45
            if let root = translator.frontmost(display.id, token: token).flatMap(element) {
                let tree = describe(root, fields)
                guard uptime() < deadline else { throw BridgeError(message: "the app did not finish answering within 45 s") }
                if !((tree["children"] as? [Any]) ?? []).isEmpty { return tree }
                last = tree
            }
            usleep(250_000)
        } while uptime() < limit
        guard let last else { throw BridgeError(message: "the app in front has not published an accessibility tree") }
        return last
    }

    /// What is at a point of the screen as held, whichever process it belongs to. The first
    /// answers after an app opens can be a blank element.
    func hit(_ point: CGPoint, _ fields: Set<Field> = Set(Field.allCases), tries: Int = 5) throws -> [String: Any]? {
        let display = try device.screen().active
        let panel = try display.panel(point)
        let native = CGPoint(x: panel.x * display.pixels.width / display.scale, y: panel.y * display.pixels.height / display.scale)
        var found: [String: Any]?
        for attempt in 0..<tries {
            deadline = uptime() + 10
            found = translator.object(at: native, display: display.id, token: token).flatMap(element).map { describe($0, fields) }
            let blank = found.map { found in
                (found["children"] as? [Any] ?? []).isEmpty
                    && !["AXLabel", "AXUniqueId", "AXValue", "title", "help"].contains { (found[$0] as? String)?.isEmpty == false }
            } ?? true
            if !blank { return found }
            if attempt < tries - 1 { usleep(50_000 << attempt) }
        }
        return found
    }

    func toggles(at point: CGPoint) throws -> Bool {
        try hit(point, [.subrole], tries: 1)?["subrole"] as? String == "AXSwitch"
    }

    private func element(_ translation: AnyObject) -> AnyObject? {
        unsafeBitCast(translation, to: Translation.self).setToken(token)
        return translator.element(translation)
    }

    private func describe(_ object: AnyObject, _ fields: Set<Field>) -> [String: Any] {
        let element = unsafeBitCast(object, to: PlatformElement.self)
        let translation = element.translation.map { unsafeBitCast($0, to: Translation.self) }
        translation?.setToken(token)
        // One round trip to the simulator for everything but the custom actions.
        let read = element.attributes(["AXFrame", "AXRole", "AXChildren"] + fields.compactMap(\.attribute)) ?? [:]
        let role = read["AXRole"] as? String
        let frame = (read["AXFrame"] as? NSValue)?.rectValue ?? .zero
        var out: [String: Any] = [
            "role": role ?? NSNull(), "type": role.map { $0.hasPrefix("AX") ? String($0.dropFirst(2)) : $0 } ?? NSNull(),
            "frame": ["x": frame.minX, "y": frame.minY, "width": frame.width, "height": frame.height],
        ]
        for field in fields {
            switch field {
            case .rect: out[field.rawValue] = NSStringFromRect(frame)
            case .pid: out[field.rawValue] = Int(translation?.pid ?? 0)
            case .enabled, .required: out[field.rawValue] = read[field.attribute!] as? Bool ?? false
            case .traits: out[field.rawValue] = (read[field.attribute!] as? NSNumber).map { traits($0.uint64Value) } ?? NSNull()
            case .actions: out[field.rawValue] = ((object as? NSAccessibilityElement)?.accessibilityCustomActions() ?? []).map(\.name)
            case .label, .identifier, .value, .title, .help, .roleDescription, .subrole:
                out[field.rawValue] = plain(read[field.attribute!])
            }
        }
        out["children"] = (read["AXChildren"] as? [AnyObject] ?? []).map { describe($0, fields) }
        return out
    }

    private func plain(_ value: Any?) -> Any {
        guard let value else { return NSNull() }
        return JSONSerialization.isValidJSONObject([value]) ? value : String(describing: value)
    }

    // MARK: The translator's questions, passed to the simulator

    /// The translator waits for its answer while the simulator gives it later.
    @objc(accessibilityTranslationDelegateBridgeCallbackWithToken:)
    func callback(_ token: String) -> @convention(block) (AnyObject) -> AnyObject? {
        { [self] request in
            guard uptime() < deadline else { return empty() }
            let question = unsafeBitCast(request, to: TranslatorRequest.self)
            if question.requestType != 6 { question.setClientType(2) }  // all but a hit test
            let answer = Answer<AnyObject?>()
            device.accessibility(request, queue: queue) { answer.give($0) }
            return answer.wait(5) ?? empty()
        }
    }

    @objc(accessibilityTranslationConvertPlatformFrameToSystem:withToken:)
    func convert(_ frame: CGRect, token: String) -> CGRect { frame }

    @objc(accessibilityTranslationRootParentWithToken:)
    func parent(_ token: String) -> AnyObject? { nil }
}

/// What `describe-ui` reports beside each element's role, type, frame and children.
enum Field: String, CaseIterable {
    case label = "AXLabel", identifier = "AXUniqueId", value = "AXValue", rect = "AXFrame", title, help, enabled,
         actions = "custom_actions", roleDescription = "role_description", subrole, required = "content_required", pid, traits

    static let minimal: Set<Field> = [.label, .identifier, .value, .enabled, .roleDescription, .traits]
    /// What the shared table needs.
    static let table: Set<Field> = [.label, .identifier, .value, .title, .enabled, .subrole, .pid]

    var attribute: String? {
        switch self {
        case .label: return "AXDescription"
        case .identifier: return "AXIdentifier"
        case .value: return "AXValue"
        case .title: return "AXTitle"
        case .help: return "AXHelp"
        case .enabled: return "AXEnabled"
        case .roleDescription: return "AXRoleDescription"
        case .subrole: return "AXSubrole"
        case .required: return "AXRequired"
        case .traits: return "AXTraits"
        case .rect, .actions, .pid: return nil
        }
    }
}

/// UIKit's trait bits, lowest first.
private let traitNames = [
    "Button", "Link", "Image", "Selected", "PlaysSound", "KeyboardKey", "StaticText", "SummaryElement", "NotEnabled",
    "UpdatesFrequently", "SearchField", "StartsMediaSession", "Adjustable", "AllowsDirectInteraction", "CausesPageTurn",
    "TabBar", "Header", "WebContent", "TextEntry", "PickerElement", "RadioButton", "IsEditing", "LaunchIcon",
    "StatusBarElement", "SecureTextField", "Inactive", "Footer", "BackButton", "TabButton", "AutoCorrectCandidate",
    "DeleteKey", "SelectionDismissesItem", "Visited", "Scrollable", "Spacer", "TableIndex", "Map",
    "TextOperationsAvailable", "Draggable", "GesturePracticeRegion", "PopupButton", "AllowsNativeSliding", "MathEquation",
    "ContainedByTable", "ContainedByList", "TouchContainer", "SupportsZoom", "TextArea", "BookContent",
    "ContainedByLandmark", "FolderIcon", "ReadOnly", "MenuItem", "Toggle", "IgnoreItemChooser", "SupportsTrackingDetail",
    "Alert", "ContainedByFieldset", "AllowsLayoutChangeInStatusBar",
]

private func traits(_ bits: UInt64) -> [String] {
    traitNames.indices.filter { bits & (1 << UInt64($0)) != 0 }.map { traitNames[$0] }
        + (bits >> UInt64(traitNames.count) != 0 ? ["Unknown"] : [])
}
