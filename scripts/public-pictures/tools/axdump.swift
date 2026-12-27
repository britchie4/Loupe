import ApplicationServices
import Foundation
// axdump <pid>: what macOS says is in the app's windows, which is what Loupe reads
let app = AXUIElementCreateApplication(pid_t(CommandLine.arguments[1])!)
func get(_ e: AXUIElement, _ k: String) -> Any? { var v: CFTypeRef?; return AXUIElementCopyAttributeValue(e, k as CFString, &v) == .success ? v : nil }
func dump(_ e: AXUIElement, _ depth: Int) {
    let role = get(e, kAXRoleAttribute) as? String ?? "?"
    var p = CGPoint.zero, s = CGSize.zero
    if let v = get(e, kAXPositionAttribute) { AXValueGetValue(v as! AXValue, .cgPoint, &p) }
    if let v = get(e, kAXSizeAttribute) { AXValueGetValue(v as! AXValue, .cgSize, &s) }
    let words = [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute].compactMap { k in (get(e, k) as? String).flatMap { $0.isEmpty ? nil : "\(k.dropFirst(2))=\($0)" } }
    print(String(repeating: "  ", count: depth) + role, "[\(Int(p.x)),\(Int(p.y)) \(Int(s.width))x\(Int(s.height))]", words.joined(separator: " "))
    guard depth < 14 else { return }
    for c in (get(e, kAXChildrenAttribute) as? [AXUIElement]) ?? [] { dump(c, depth + 1) }
}
for w in (get(app, kAXWindowsAttribute) as? [AXUIElement]) ?? [] { dump(w, 0) }
