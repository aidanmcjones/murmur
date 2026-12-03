import AppKit
import ApplicationServices

struct AppContext {
    var bundleId: String
    var appName: String
    /// Text before the caret (suffix 400) / after the selection end (prefix 200); nil = unreadable, "" = empty.
    var before: String?
    var after: String?
}

enum ContextProbe {
    static func current() -> AppContext {
        let app = NSWorkspace.shared.frontmostApplication
        let bid = app?.bundleIdentifier ?? ""
        let (b, a) = textAroundCursor(bundleId: bid)
        return AppContext(bundleId: bid, appName: app?.localizedName ?? "", before: b, after: a)
    }

    /// Text around the caret in the focused field. Terminals expose the space-padded screen buffer, not the
    /// input line, so they are always unknown (nil, nil).
    static func textAroundCursor(bundleId: String) -> (before: String?, after: String?) {
        if Inserter.terminals.contains(bundleId) { return (nil, nil) }
        guard AXIsProcessTrusted() else { return (nil, nil) }
        let sys = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sys, 0.4)
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(sys, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let f = focused, CFGetTypeID(f) == AXUIElementGetTypeID() else { return (nil, nil) }
        let el = f as! AXUIElement
        AXUIElementSetMessagingTimeout(el, 0.25)
        for attr in [kAXRoleAttribute, kAXSubroleAttribute] {
            var r: CFTypeRef?
            if AXUIElementCopyAttributeValue(el, attr as CFString, &r) == .success,
               (r as? String) == "AXSecureTextField" { return (nil, nil) }
        }
        var val: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXValueAttribute as CFString, &val) == .success,
              let str = val as? String else { return (nil, nil) }
        let ns = str as NSString
        var rangeRef: CFTypeRef?
        var sel: CFRange?
        if AXUIElementCopyAttributeValue(el, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
           let r = rangeRef, CFGetTypeID(r) == AXValueGetTypeID() {
            var range = CFRange()
            if AXValueGetValue(r as! AXValue, .cfRange, &range) { sel = range }
        }
        // Without a selection range the caret is assumed at the end (previous behavior); what follows is unknown.
        let loc = max(0, min(sel?.location ?? ns.length, ns.length))
        let before = String(ns.substring(to: loc).suffix(400))
        guard let s = sel else { return (before, nil) }
        let end = max(loc, min(s.location + s.length, ns.length))
        return (before, String(ns.substring(from: end).prefix(200)))
    }

    static func name(forBundleId id: String) -> String {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
            let b = Bundle(url: url)
            if let n = (b?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                ?? (b?.object(forInfoDictionaryKey: "CFBundleName") as? String) { return n }
            return url.deletingPathExtension().lastPathComponent
        }
        return id.split(separator: ".").last.map(String.init) ?? id
    }
}
