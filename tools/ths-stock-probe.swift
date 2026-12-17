// ths-stock-probe.swift — 只读 AX 探针：枚举同花顺主窗口静态文本，跑 CurrentStockParser 判据
// 用法：swiftc -O -o /tmp/probe tools/ths-stock-probe.swift CurrentStock.swift && /tmp/probe
// 只读，不点任何按钮、不下单。
import Foundation
import AppKit
import ApplicationServices

let bundleId = "cn.com.10jqka.macstockPro"
guard let app = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == bundleId && !$0.isTerminated }) else {
    print("同花顺未运行")
    exit(1)
}
let pid = app.processIdentifier
let ax = AXUIElementCreateApplication(pid)
AXUIElementSetMessagingTimeout(ax, 1.0)
var winsRef: AnyObject?
guard AXUIElementCopyAttributeValue(ax, kAXWindowsAttribute as CFString, &winsRef) == .success,
      let wins = winsRef as? [AnyObject], !wins.isEmpty else { print("无窗口"); exit(1) }

var best: AXUIElement? = nil
var bestArea = 0.0
for w in wins {
    let e = w as! AXUIElement
    var sRef: AnyObject?; var s = CGSize.zero
    if AXUIElementCopyAttributeValue(e, kAXSizeAttribute as CFString, &sRef) == .success,
       let v = sRef, CFGetTypeID(v) == AXValueGetTypeID() { AXValueGetValue(v as! AXValue, .cgSize, &s) }
    let a = Double(s.width * s.height)
    print("窗口面积 \(Int(s.width))x\(Int(s.height)) = \(Int(a))")
    if a > bestArea { bestArea = a; best = e }
}
guard let win = best else { exit(1) }
var oRef: AnyObject?; var origin = CGPoint.zero
if AXUIElementCopyAttributeValue(win, kAXPositionAttribute as CFString, &oRef) == .success,
   let ov = oRef, CFGetTypeID(ov) == AXValueGetTypeID() { AXValueGetValue(ov as! AXValue, .cgPoint, &origin) }
var sRef2: AnyObject?; var winSize = CGSize.zero
if AXUIElementCopyAttributeValue(win, kAXSizeAttribute as CFString, &sRef2) == .success,
   let sv = sRef2, CFGetTypeID(sv) == AXValueGetTypeID() { AXValueGetValue(sv as! AXValue, .cgSize, &winSize) }
print("主窗 origin=(\(Int(origin.x)),\(Int(origin.y))) size=\(Int(winSize.width))x\(Int(winSize.height))")

var texts: [CurrentStockParser.Text] = []
var total = 0
func collect(_ el: AXUIElement, _ depth: Int) {
    if depth > 14 { return }
    total += 1
    var roleRef: AnyObject?
    guard AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &roleRef) == .success,
          let role = roleRef as? String else { return }
    if role == "AXStaticText" {
        var vRef: AnyObject?
        if AXUIElementCopyAttributeValue(el, kAXValueAttribute as CFString, &vRef) == .success,
           let v = vRef as? String, !v.isEmpty {
            var pRef: AnyObject?; var p = CGPoint.zero
            if AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &pRef) == .success,
               let pv = pRef, CFGetTypeID(pv) == AXValueGetTypeID() {
                AXValueGetValue(pv as! AXValue, .cgPoint, &p)
            }
            texts.append(.init(text: v, x: Double(p.x - origin.x), y: Double(p.y - origin.y)))
        }
        return
    }
    var kidsRef: AnyObject?
    guard AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &kidsRef) == .success,
          let kids = kidsRef as? [AnyObject] else { return }
    for k in kids { collect(k as! AXUIElement, depth + 1) }
}
collect(win, 0)
print("枚举元素 \(total) 个，非空静态文本 \(texts.count) 条")
let W = Double(winSize.width), H = Double(winSize.height)
print("--- 右上角区（窗口相对坐标）静态文本 ---")
for t in texts.filter({ CurrentStockParser.inCorner($0, width: W, height: H) }).sorted(by: { $0.x < $1.x }) {
    print("  [\(Int(t.x)),\(Int(t.y))] \(t.text)  isStockName=\(CurrentStockParser.isStockName(t.text)) isCode=\(CurrentStockParser.isAShareCode(t.text))")
}
let c = CurrentStockParser.corner(from: texts, width: W, height: H)
print("--- CurrentStockParser.corner => \(c.map { "\($0.name) \($0.code)" } ?? "nil") ---")
