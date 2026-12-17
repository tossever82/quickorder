// CurrentStock.swift — 从同花顺 AX 树读「当前股票」（只读）
//
// 2026-12-15 实测（Toss 只读 AX 探针，同花顺窗口 origin=(0,33) size=(1512,949)）：
//   个股分时页右上角有一对静态文本：
//     d3 AXStaticText p=(1178,73) t=歌尔股份
//     d3 AXStaticText p=(1267,76) t=002241
//   规则：右上角区域抓「中文名称(2-6字)」+「紧邻右侧的严格 6 位数字代码」，|Δy|<10、x 相邻。
//   左侧自选列表也有名称+代码，但只作备用，不当首选；页眉中部曾误读到「标准普尔500指数 SPX」，
//   不可靠，已弃用。抓不到返回 nil，绝不猜股（由手动锁定兜底）。
import Foundation
import AppKit
import ApplicationServices

/// 右上角配对（纯函数，可单测；坐标为窗口相对坐标）
enum CurrentStockParser {
    struct Text: Equatable { let text: String; let x: Double; let y: Double }

    /// 6 位纯数字 A 股代码
    static func isAShareCode(_ s: String) -> Bool {
        guard s.count == 6 else { return false }
        return s.allSatisfy { $0.isASCII && $0.isNumber }
    }

    /// 股票/基金名称：2-16 字符，只允许中文 + ASCII 字母数字（覆盖 ETF/LOF 如「中韩半导体ETF华泰柏瑞」），
    /// 至少 2 个中文字符（排除纯数字/纯英文），且不含「指数」（排除指数页眉）。空格/标点自动排除（资讯标题等）。
    static func isStockName(_ s: String) -> Bool {
        guard s.count >= 2, s.count <= 16 else { return false }
        var cjk = 0
        for u in s.unicodeScalars {
            if (0x4E00...0x9FFF).contains(u.value) {
                cjk += 1
            } else if !(u.isASCII && (u.properties.isAlphabetic || (0x30...0x39).contains(u.value))) {
                return false
            }
        }
        guard cjk >= 2 else { return false }
        if s.contains("指数") { return false }
        return true
    }

    /// 右上角区域：相对窗口坐标 relX >= 0.55*宽，relY <= 0.30*高
    static func inCorner(_ t: Text, width: Double, height: Double) -> Bool {
        width > 0 && height > 0 && t.x >= width * 0.55 && t.y <= height * 0.30
    }

    /// 右上角「名称 + 紧邻 6 位代码」配对（texts 为窗口相对坐标）。
    /// 名称在左、代码在右，|Δy| < 10，0 < dx <= 200。唯一命中才返回；多个不同候选 → nil（不猜）。
    static func corner(from texts: [Text], width: Double, height: Double) -> (name: String, code: String)? {
        let cornerTexts = texts.filter { inCorner($0, width: width, height: height) }
        var hits: [(name: String, code: String)] = []
        for c in cornerTexts where isAShareCode(c.text) {
            for n in cornerTexts where isStockName(n.text) {
                let dx = c.x - n.x
                guard dx > 0, dx <= 200, abs(c.y - n.y) < 10 else { continue }
                if !hits.contains(where: { $0.name == n.text && $0.code == c.text }) {
                    hits.append((n.text, c.text))
                }
            }
        }
        return hits.count == 1 ? hits[0] : nil
    }
}

/// AX 读当前股（主线程外调用，同步）
final class CurrentStockReader {
    private let bundleId: String

    init(bundleId: String = "cn.com.10jqka.macstockPro") {
        self.bundleId = bundleId
    }

    func thsPID() -> pid_t? {
        NSWorkspace.shared.runningApplications
            .first { $0.bundleIdentifier == bundleId && !$0.isTerminated }?
            .processIdentifier
    }

    /// 只读当前股票（仅右上角名称+6 位代码；读不到一律 nil）
    func current() -> (name: String, code: String)? {
        guard let pid = thsPID() else { return nil }
        let ax = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(ax, 1.0)
        var winsRef: AnyObject?
        guard AXUIElementCopyAttributeValue(ax, kAXWindowsAttribute as CFString, &winsRef) == .success,
              let wins = winsRef as? [AnyObject], !wins.isEmpty else { return nil }
        // 取面积最大的窗口（主窗）
        var bestWin: AXUIElement? = nil
        var bestArea = 0.0
        for w in wins {
            let e = w as! AXUIElement
            let s = sizeOf(e)
            let a = Double(s.width * s.height)
            if a > bestArea { bestArea = a; bestWin = e }
        }
        guard let win = bestWin else { return nil }
        let origin = positionOf(win)
        let winSize = sizeOf(win)
        guard winSize.width > 0, winSize.height > 0 else { return nil }
        var texts: [CurrentStockParser.Text] = []
        collect(win, depth: 0, origin: origin, into: &texts)
        guard let c = CurrentStockParser.corner(from: texts, width: Double(winSize.width),
                                                height: Double(winSize.height)) else { return nil }
        return c
    }

    private func positionOf(_ el: AXUIElement) -> CGPoint {
        var ref: AnyObject?
        var p = CGPoint.zero
        if AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &ref) == .success,
           let v = ref, CFGetTypeID(v) == AXValueGetTypeID() {
            AXValueGetValue(v as! AXValue, .cgPoint, &p)
        }
        return p
    }

    private func sizeOf(_ el: AXUIElement) -> CGSize {
        var ref: AnyObject?
        var s = CGSize.zero
        if AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &ref) == .success,
           let v = ref, CFGetTypeID(v) == AXValueGetTypeID() {
            AXValueGetValue(v as! AXValue, .cgSize, &s)
        }
        return s
    }

    private func collect(_ el: AXUIElement, depth: Int, origin: CGPoint,
                         into texts: inout [CurrentStockParser.Text]) {
        if depth > 14 { return }
        var roleRef: AnyObject?
        guard AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &roleRef) == .success,
              let role = roleRef as? String else { return }
        if role == "AXStaticText" {
            var vRef: AnyObject?
            if AXUIElementCopyAttributeValue(el, kAXValueAttribute as CFString, &vRef) == .success,
               let v = vRef as? String, !v.isEmpty {
                let p = positionOf(el)
                texts.append(.init(text: v, x: Double(p.x - origin.x), y: Double(p.y - origin.y)))
            }
            return
        }
        var kidsRef: AnyObject?
        guard AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &kidsRef) == .success,
              let kids = kidsRef as? [AnyObject] else { return }
        for k in kids { collect(k as! AXUIElement, depth: depth + 1, origin: origin, into: &texts) }
    }
}
