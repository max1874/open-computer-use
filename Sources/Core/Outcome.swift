// What happened to one operation, and how it is printed. Retryability follows
// delivery, never an API's success flag: only a proven pre-dispatch refusal is safe
// to send again.

import CoreFoundation
import Foundation

package enum Delivery: String {
    case notDelivered = "not_delivered"
    case uncertain = "delivery_uncertain"
    case deliveredUnverified = "delivered_unverified"
    case deliveredVerified = "delivered_verified"

    package var disposition: [String: String] {
        ["delivery": rawValue, "retry": self == .notDelivered ? "safe" : "unsafe"]
    }
}

/// Whether the target came forward during an operation, and whether the front was handed back.
package struct FocusFacts {
    package let taken: Bool
    package let restored: Bool

    package init(taken: Bool = false, restored: Bool = false) {
        self.taken = taken
        self.restored = restored
    }

    package var fields: [String: Any] {
        taken ? ["took_focus": true, "restored": ["frontmost": restored]] : ["took_focus": false]
    }
}

package struct BridgeError: Error {
    package let message: String
    package var delivery: Delivery = .notDelivered
    package var focus = FocusFacts()

    package init(message: String, delivery: Delivery = .notDelivered, focus: FocusFacts = FocusFacts()) {
        self.message = message
        self.delivery = delivery
        self.focus = focus
    }
}

/// The printed outcome line of one operation, and the exit code it carries:
/// 0 delivered, 1 refused or stale (nothing sent), 2 uncertain (read before
/// sending anything else), 3 the app came forward.
package func outcome(_ result: Result<[String: Any], BridgeError>) -> (line: JSON, code: Int32) {
    var line = JSON()
    var code: Int32 = 0
    switch result {
    case .success(let result):
        let verified = result["verified"] as? Bool == true
        let delivery = (result["disposition"] as? [String: String])?["delivery"]
            ?? (verified ? Delivery.deliveredVerified : .deliveredUnverified).rawValue
        line = ["outcome": "delivered", "delivery": delivery]
        for key in ["verified", "took_focus", "restored", "detail", "mechanism"] { if let value = result[key] { line[key] = value } }
    case .failure(let error) where error.delivery == .notDelivered && !error.focus.taken && stale(error.message):
        return (["outcome": "stale", "delivery": "not_delivered", "detail": error.message], 1)
    case .failure(let error):
        let refused = error.delivery == .notDelivered
        line = ["outcome": refused ? "refused" : error.delivery == .uncertain ? "unknown" : "executed, unconfirmed",
                "delivery": error.delivery.rawValue, "took_focus": error.focus.taken,
                "detail": refused ? error.message : error.message + " Read the window before sending anything else."]
        if let restored = error.focus.fields["restored"] { line["restored"] = restored }
        code = refused ? 1 : 2
    }
    if line["took_focus"] as? Bool == true {
        line["outcome"] = "focus_violation"
        code = 3
    }
    return (line, code)
}

func stale(_ message: String) -> Bool { message.hasPrefix("stale:") || message.contains("is stale") }

/// Apps whose controls change the whole Mac rather than one app's window.
/// Navigating them changes nothing; anything else needs the user's yes, which the
/// caller states with `--machine-wide`. On 2026-11-08 an agent switched its
/// user's appearance to Light here for a README demo, unasked.
package let machineWideApps: Set<String> = ["com.apple.systempreferences"]
package let navigation: Set<String> = ["CLICK", "SCROLL_UP", "SCROLL_DOWN", "PRESS_ESCAPE", "WAIT"]

package func machineWideRefusal(bundle: String, app: String, operation: String, allowed: Bool) -> BridgeError? {
    guard machineWideApps.contains(bundle), !navigation.contains(operation), !allowed else { return nil }
    return BridgeError(message: "\(operation) in \(app) changes the whole Mac, not one app. Nothing was sent. "
                       + "Ask the user first, then allow machine-wide changes.")
}

/// How long to let the interface settle before the next observation. A menu or a
/// sheet animates in; TYPE_TEXT needs almost nothing, because setting the value
/// is synchronous and has already been read back.
package func settleMilliseconds(_ operation: String) -> Int {
    ["MENU": 220, "SELECT": 220, "PRESS": 60, "TYPE_TEXT": 25, "PASTE_TEXT": 40, "KEY_CHORD": 80,
     "SELECT_TEXT": 25, "WAIT": 150][operation] ?? 60
}

// MARK: - Printing

/// A JSON object that keeps its keys in the order they were set, so a table line
/// reads index, role, label first.
package struct JSON: ExpressibleByDictionaryLiteral {
    fileprivate var pairs: [(String, Any)] = []

    package init() {}
    /// An unordered object, keys sorted.
    package init(sorted object: [String: Any]) {
        for key in object.keys.sorted() { self[key] = object[key] }
    }
    package init(dictionaryLiteral elements: (String, Any)...) {
        for (key, value) in elements { self[key] = value }
    }

    package subscript(key: String) -> Any? {
        get { pairs.first { $0.0 == key }?.1 }
        set {
            let index = pairs.firstIndex { $0.0 == key }
            switch (index, newValue) {
            case (let i?, let value?): pairs[i].1 = value
            case (let i?, nil): pairs.remove(at: i)
            case (nil, let value?): pairs.append((key, value))
            case (nil, nil): break
            }
        }
    }

    package var text: String { encode(self) }

    /// This object followed by the other's keys, which win on a clash.
    package func merging(_ other: JSON) -> JSON {
        var out = self
        for (key, value) in other.pairs { out[key] = value }
        return out
    }
}

package func emit(_ line: JSON) { print(line.text) }

func encode(_ value: Any) -> String {
    switch value {
    case let object as JSON:
        return "{" + object.pairs.map { quote($0.0) + ": " + encode($0.1) }.joined(separator: ", ") + "}"
    case let object as [String: Any]:
        return "{" + object.keys.sorted().map { quote($0) + ": " + encode(object[$0]!) }.joined(separator: ", ") + "}"
    case let string as String:
        return quote(string)
    case let flag as Bool where type(of: value) == Bool.self:
        return flag ? "true" : "false"
    case let number as Int where type(of: value) == Int.self:
        return String(number)
    case let number as Double where type(of: value) == Double.self:
        return number == number.rounded() && abs(number) < 1e15 ? String(Int(number)) : String(number)
    case let number as NSNumber:
        return CFGetTypeID(number) == CFBooleanGetTypeID() ? (number.boolValue ? "true" : "false") : number.stringValue
    case let array as [Any]:
        return "[" + array.map(encode).joined(separator: ", ") + "]"
    default:
        return "null"
    }
}

package func quote(_ text: String) -> String {
    var out = "\""
    for scalar in text.unicodeScalars {
        switch scalar {
        case "\"": out += "\\\""
        case "\\": out += "\\\\"
        case "\n": out += "\\n"
        case "\r": out += "\\r"
        case "\t": out += "\\t"
        case _ where scalar.value < 0x20: out += String(format: "\\u%04x", scalar.value)
        default: out.unicodeScalars.append(scalar)
        }
    }
    return out + "\""
}
