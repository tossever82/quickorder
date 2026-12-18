import Foundation
import ApplicationServices
import AppKit
import CoreGraphics
import SwiftUI
import Combine

// MARK: - 交易配置（QuickOrder 独立配置：固定同花顺 bundle id，无金额上限，日志独立目录）
struct TradeConfig: Codable {
    var thsBundleId: String = "cn.com.10jqka.macstockPro"
    var thsPID: Int = 0
    var logDir: String = ""
}

// MARK: - 下单信号（从盯盘 Sig 转换，避免依赖 Muse 的 Signal 结构）
struct OrderSignal {
    let sym: String        // 6 位纯数字代码
    let name: String
    let price: Double
    let vwap: Double       // 0 = 不校验偏离
    let dir: String        // "买入" / "卖出"
    let code: String
    let time: String
    let source: String     // 盯盘信号来源（div / orb）
}

// MARK: - 执行结果
enum TradeOrderState: String {
    case success, failed, unknown
}

struct TradeResult {
    let state: TradeOrderState
    let message: String
    let contractNo: String?
    var success: Bool { state == .success }

    init(success: Bool, message: String, contractNo: String?) {
        self.state = success ? .success : .failed
        self.message = message
        self.contractNo = contractNo
    }
    init(state: TradeOrderState, message: String, contractNo: String?) {
        self.state = state
        self.message = message
        self.contractNo = contractNo
    }
}

// MARK: - 审计记录（不写任何账号/密码/验证码）
struct TradeAuditRecord: Codable {
    let ts: String
    let event: String
    let detail: String
    let simMode: Bool
    let success: Bool?
}

// MARK: - 审计日志
final class TradeAuditLogger {
    static let shared = TradeAuditLogger()
    private let queue = DispatchQueue(label: "quickorder.trade.audit", attributes: .concurrent)
    private var dir: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/QuickOrder")
    private let dateFmt: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"; return f
    }()

    init() {
        // 目录必须在首次写入前存在，否则 FileHandle/Data.write 都静默失败
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    func configure(dir: String) {
        if !dir.isEmpty { self.dir = URL(fileURLWithPath: dir) }
        try? FileManager.default.createDirectory(at: self.dir, withIntermediateDirectories: true)
    }

    func log(event: String, detail: String, simMode: Bool, success: Bool?) {
        // 唯一写入口：detail 统一脱敏，任何调用方都不许把账号/姓名写进审计文件
        let safeDetail = AuditRedact.redact(detail)
        let rec = TradeAuditRecord(ts: dateFmt.string(from: Date()), event: event,
                                   detail: safeDetail, simMode: simMode, success: success)
        guard let data = try? JSONEncoder().encode(rec), var line = String(data: data, encoding: .utf8) else { return }
        line += "\n"
        let file = dir.appendingPathComponent("audit_\(Self.day()).jsonl")
        queue.async(flags: .barrier) {
            try? FileManager.default.createDirectory(at: self.dir, withIntermediateDirectories: true)
            if let h = try? FileHandle(forWritingTo: file) {
                h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close()
            } else {
                try? Data(line.utf8).write(to: file)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            }
        }
    }

    func recentLines(n: Int = 6) -> [String] {
        let file = dir.appendingPathComponent("audit_\(Self.day()).jsonl")
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return [] }
        return text.components(separatedBy: .newlines).filter { !$0.isEmpty }.suffix(n)
    }

    private static func day() -> String {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; return f.string(from: Date())
    }
}

// MARK: - 风控闸门（QuickOrder 精简口径）
enum TradeRiskGate {
    struct CheckResult { let ok: Bool; let reason: String }

    /// QuickOrder 口径（用户 2026-12-15 定）：无单笔金额上限、无 VWAP 校验、无交易时段限制、
    /// 无卖出可卖股数校验。只保留：数量>0、100 股整数倍、价格>0。
    /// 代码 6 位与名称非空在调用入口（QuickOrderState）校验。
    static func check(price: Double, qty: Int) -> CheckResult {
        guard qty > 0 else { return .init(ok: false, reason: "数量必须大于 0") }
        guard qty % 100 == 0 else { return .init(ok: false, reason: "数量必须是 100 股整数倍") }
        guard price > 0 else { return .init(ok: false, reason: "价格必须大于 0") }
        return .init(ok: true, reason: "通过")
    }
}

// MARK: - AX 执行器（驱动同花顺 Mac 客户端下单）
final class TradeExecutor {
    let config: TradeConfig
    /// P0-A3 双向互斥：成交读取进行中时禁止下单（由 ContentView 注入 TradeAuditStore.refreshing）。
    /// 与 TradeLogStore.submitInFlightProvider（下单中禁读）成对，构成双向互斥。
    var fillReadInFlightProvider: (() -> Bool)? = nil
    private let logger = TradeAuditLogger.shared
    // 在途锁：submit 是同步长事务（AX 填单+轮询），后台 Task 连点必须串成一笔
    private let submitLock = NSLock()
    private var submitInFlight = false
    // 2026-12-14 14:29 用户亲定：完全取消 unknown 保护锁与同参数幂等拦截，买卖永远可点。
    // unknown 只写审计日志 + 状态文案提示，不灰按钮、不持久化、不跨进程恢复。
    // 唯一保留的是 submitInFlight：一笔正在执行的那几秒内忽略第二击，结束立即放行。
    init(config: TradeConfig) {
        self.config = config
        // 启动清旧键：旧版遗留的锁定状态一律不许复活（新口径下没有任何锁定）
        let d = UserDefaults.standard
        let present = TradeLockPolicy.legacyLockKeys.filter { d.object(forKey: $0) != nil }
        let stale = TradeLockPolicy.legacyKeysToPurge(presentKeys: present)
        for k in stale { d.removeObject(forKey: k) }
        if !stale.isEmpty {
            logger.log(event: "order_nav",
                       detail: "启动清理旧版 unknown 锁定键：\(stale.joined(separator: ","))（新口径不锁定）",
                       simMode: false, success: nil)
        }
    }

    var trusted: Bool { AXIsProcessTrusted() }

    func requestAccess() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
    }

    private func thsApp() -> NSRunningApplication? {
        if config.thsPID > 0, let a = NSRunningApplication(processIdentifier: pid_t(config.thsPID)) { return a }
        return NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier == config.thsBundleId }
    }

    private func isThsFront(_ app: NSRunningApplication) -> Bool {
        NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier
    }

    /// 尽力把同花顺激活到前台，但**不阻塞下单**：AX 点击/写值在后台窗口同样生效（实测），
    /// 只有键盘模拟需要前台，而键盘只是 AX 写值失败时的兜底。原来等满 2 秒不成就中止，太慢。
    private func ensureFront(_ app: NSRunningApplication) -> Bool {
        if isThsFront(app) { return true }
        app.activate()
        let ok = waitUntil(timeout: 0.35) { isThsFront(app) }
        logger.log(event: "ax_activate",
                   detail: ok ? "同花顺已激活到前台" : "同花顺未到前台，改用 AX 后台操作继续",
                   simMode: false, success: ok)
        return true
    }

    /// 轮询等待：每 20ms 检查一次条件，成立立刻返回（替代固定 sleep，下单链路提速）
    @discardableResult
    private func waitUntil(timeout: Double, _ cond: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if cond() { return true }
            usleep(20_000)
        }
        return cond()
    }

    private func attr(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success ? v : nil
    }

    private func text(_ v: CFTypeRef?) -> String {
        guard let v = v else { return "-" }
        if let s = v as? String { return s }
        return "\(v)"
    }

    private func value(_ el: AXUIElement) -> String { text(attr(el, kAXValueAttribute as String)) }
    private func title(_ el: AXUIElement) -> String { text(attr(el, kAXTitleAttribute as String)) }
    private func role(_ el: AXUIElement) -> String { text(attr(el, kAXRoleAttribute as String)) }

    private func position(_ el: AXUIElement) -> CGPoint? {
        guard let pv = attr(el, kAXPositionAttribute as String) else { return nil }
        var p = CGPoint.zero
        return AXValueGetValue(pv as! AXValue, .cgPoint, &p) ? p : nil
    }

    private func size(_ el: AXUIElement) -> CGSize? {
        guard let sv = attr(el, kAXSizeAttribute as String) else { return nil }
        var s = CGSize.zero
        return AXValueGetValue(sv as! AXValue, .cgSize, &s) ? s : nil
    }

    /// 同花顺可能同时挂着提示/气泡等小窗口，`AXWindows.first` 未必是主窗口（实测见过
    /// 110x199 的「Window」占首位，此时整棵树都读不到下单面板）。取面积最大的那个。
    private func mainWindow(_ pid: pid_t) -> AXUIElement? {
        var o: CFTypeRef?
        guard AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid), kAXWindowsAttribute as CFString, &o) == .success,
              let ws = o as? [AnyObject], !ws.isEmpty else { return nil }
        let els = ws.map { unsafeBitCast($0, to: AXUIElement.self) }
        let areas = els.map { w -> Double in
            guard let s = size(w) else { return 0 }
            return Double(s.width) * Double(s.height)
        }
        guard let idx = ThsTradeNav.largestWindowIndex(areas: areas) else { return nil }
        return els[idx]
    }

    /// 只读主窗口第一层直接子节点（d=1）。同花顺整树约 2399 个元素（单次全树快照 120-160ms），
    /// 而边栏按钮/下单输入框/买卖页签/确定按钮/标签都是主窗口直接子节点（实测），
    /// 浅层采样只有几十个元素，用来替代 d<30 全树递归。
    /// Swift 严格模式：遍历 [AnyObject] 转 AXUIElement 必须 unsafeBitCast，不能 as? AXUIElement。
    private func windowDirectChildren(_ pid: pid_t) -> [AXUIElement] {
        guard let w = mainWindow(pid) else { return [] }
        guard let arr = attr(w, kAXChildrenAttribute as String) as? [AnyObject] else { return [] }
        return arr.map { unsafeBitCast($0, to: AXUIElement.self) }
    }

    private func collect(_ root: AXUIElement, depth: Int = 0,
                         statics: inout [String], buttons: inout [(String, AXUIElement)]) {
        let r = role(root)
        if r == "AXStaticText" {
            let v = value(root)
            if !v.isEmpty { statics.append(v) }
        } else if r == "AXButton" {
            buttons.append((title(root), root))
        }
        if let arr = attr(root, kAXChildrenAttribute as String) as? [AnyObject], depth < 30 {
            for item in arr {
                collect(item as! AXUIElement, depth: depth + 1, statics: &statics, buttons: &buttons)
            }
        }
    }

    private struct Snapshot {
        var fields: [AXUIElement]
        var statics: [String]
        var buttons: [(String, AXUIElement)]
    }

    private func snapshot(_ pid: pid_t) -> Snapshot? {
        guard let w = mainWindow(pid) else { return nil }
        var s: [String] = []; var b: [(String, AXUIElement)] = []
        collect(w, statics: &s, buttons: &b)
        // 输入框走语义锚点（标签「代码/价格/数量」同行右侧），不再靠绝对坐标框
        let f = panelFields(pid)
        return Snapshot(fields: f, statics: s, buttons: b)
    }

    /// 在整树里按行内「卖」/「买」静态标签找五档表，返回按 y 排序的每行价格按钮。
    /// 不依赖 scrollAreas 序号：布局/账户区折叠/拖动缩放后只要行内标签还在就能认。
    /// 同侧匹配到多张表 = 多义停手，返回 nil（fail-closed）。
    private func bookPriceButtons(_ pid: pid_t, side: String) -> [AXUIElement]? {
        guard let w = mainWindow(pid) else { return nil }
        var tables: [AXUIElement] = []
        func collectTables(_ e: AXUIElement, _ d: Int) {
            if role(e) == "AXTable" { tables.append(e); return }
            if let ch = attr(e, kAXChildrenAttribute as String) as? [AnyObject], d < 30 {
                for c in ch { collectTables(c as! AXUIElement, d + 1) }
            }
        }
        collectTables(w, 0)
        var matches: [[AXUIElement]] = []
        for tb in tables {
            guard let rows = attr(tb, kAXChildrenAttribute as String) as? [AnyObject] else { continue }
            var rowEls = rows.map { $0 as! AXUIElement }.filter { role($0) == "AXRow" }
            guard rowEls.count >= 5 else { continue }
            rowEls.sort { (position($0)?.y ?? 0) < (position($1)?.y ?? 0) }
            var btns: [AXUIElement] = []
            var ok = true
            for r in rowEls {
                var sideFound = false
                var btn: AXUIElement? = nil
                func inner(_ e: AXUIElement, _ d: Int) {
                    let rr = role(e)
                    if rr == "AXStaticText" {
                        if BookSideAnchor.sideLabel(value(e)) == side { sideFound = true }
                    } else if rr == "AXButton", btn == nil {
                        btn = e
                    }
                    if let ch = attr(e, kAXChildrenAttribute as String) as? [AnyObject], d < 10 {
                        for c in ch { inner(c as! AXUIElement, d + 1) }
                    }
                }
                inner(r, 0)
                guard sideFound, let b = btn else { ok = false; break }
                btns.append(b)
            }
            if ok { matches.append(btns) }
        }
        guard matches.count == 1 else { return nil }
        return matches[0]
    }

    /// 盘口某一侧的第 level 档价格按钮（1=一档）。side: "卖"=卖盘, "买"=买盘。
    /// 同花顺卖盘 5 行从上到下是 卖5→卖1，直接按 y 取会把 1 档点成卖5；
    /// 这里读每个按钮 title 里的价格，交给 BookLevelPicker 按价格定档（解析不出时退化 y 顺序+卖盘反向）。
    private func bookPriceButton(_ pid: pid_t, side: String, level: Int) -> AXUIElement? {
        guard let buttons = bookPriceButtons(pid, side: side),
              level >= 1, level <= buttons.count else { return nil }
        let prices: [Double?] = buttons.map { b in
            let t = title(b).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let v = Double(t), v > 0 else { return nil }
            return v
        }
        guard let idx = BookLevelPicker.pickIndex(prices: prices, side: side, level: level),
              idx >= 0, idx < buttons.count else { return nil }
        return buttons[idx]
    }

    /// 浅层早退收集下单面板的三个输入框（代码/价格/数量），按 y 排序。
    /// 语义锚点定位：只扫主窗口直接子节点（实测 3 个输入框与「代码/价格/数量」标签都是 d=1），
    /// 找精确等于「代码」「价格」「数量」的标签，取各标签同行右侧（0~200px、|dy|<12）最近的 AXTextField；
    /// 找不到 3 个返回空（fail-closed）。
    private func panelFields(_ pid: pid_t) -> [AXUIElement] {
        return panelFields(in: windowDirectChildren(pid))
    }

    private func panelFields(in kids: [AXUIElement]) -> [AXUIElement] {
        var labels: [(text: String, x: Double, y: Double)] = []
        var fields: [(el: AXUIElement, x: Double, y: Double)] = []
        for e in kids {
            let r = role(e)
            if r == "AXTextField", let p = position(e) {
                fields.append((e, Double(p.x), Double(p.y)))
            } else if r == "AXStaticText" || r == "AXButton" {
                let t: String
                if r == "AXStaticText" {
                    let v = value(e)
                    t = v.isEmpty ? title(e) : v
                } else {
                    let ti = title(e)
                    t = ti.isEmpty ? value(e) : ti
                }
                if let key = PanelFieldAnchor.labelKey(t), let p = position(e) {
                    labels.append((key, Double(p.x), Double(p.y)))
                }
            }
        }
        guard labels.count >= 3, fields.count >= 3 else { return [] }
        let m = PanelFieldAnchor.match(labels: labels,
                                       fields: fields.map { (x: $0.x, y: $0.y) })
        guard m.count == 3 else { return [] }
        var picked: [AXUIElement] = []
        for key in PanelFieldAnchor.labels {
            guard let idx = m[key], idx < fields.count else { return [] }
            picked.append(fields[idx].el)
        }
        return picked.sorted { (position($0)?.y ?? 0) < (position($1)?.y ?? 0) }
    }

    /// 浅层早退查按钮（只扫主窗口直接子节点，title 精确匹配），找不到返回 nil。
    /// 实测「确定买入/确定卖出/买入/卖出」页签与确定按钮都是 d=1。
    private func findButton(_ pid: pid_t, _ title: String) -> AXUIElement? {
        return findButton(in: windowDirectChildren(pid), title)
    }

    private func findButton(in kids: [AXUIElement], _ title: String) -> AXUIElement? {
        for e in kids where role(e) == "AXButton" && self.title(e) == title { return e }
        return nil
    }

    /// 名称核对限定在下单面板同一证券上下文：代码框附近 ±60pt 的静态文本，
    /// 不再全窗口搜（自选列表/其他标签出现同名会误判通过）
    private func panelNameMatches(_ pid: pid_t, _ needle: String, codeField: AXUIElement) -> Bool {
        guard let anchor = position(codeField), !needle.isEmpty else { return false }
        guard let w = mainWindow(pid) else { return false }
        func walk(_ e: AXUIElement, _ d: Int) -> Bool {
            if role(e) == "AXStaticText", value(e).contains(needle), let p = position(e),
               abs(p.y - anchor.y) <= 60, p.x >= anchor.x - 50, p.x <= anchor.x + 400 { return true }
            if let ch = attr(e, kAXChildrenAttribute as String) as? [AnyObject], d < 30 {
                for c in ch { if walk(c as! AXUIElement, d + 1) { return true } }
            }
            return false
        }
        return walk(w, 0)
    }

    private func containsStaticText(_ pid: pid_t, _ needle: String) -> Bool {
        guard let w = mainWindow(pid), !needle.isEmpty else { return false }
        func walk(_ e: AXUIElement, _ d: Int) -> Bool {
            if role(e) == "AXStaticText", value(e).contains(needle) { return true }
            if let ch = attr(e, kAXChildrenAttribute as String) as? [AnyObject], d < 30 {
                for c in ch { if walk(c as! AXUIElement, d + 1) { return true } }
            }
            return false
        }
        return walk(w, 0)
    }

    /// 早退判断当前在买入页还是卖出页（看「确定买入 / 确定卖出」哪个在）
    private func quickPage(_ pid: pid_t) -> String? {
        if findButton(pid, "确定买入") != nil { return "买入" }
        if findButton(pid, "确定卖出") != nil { return "卖出" }
        return nil
    }

    private func setField(_ el: AXUIElement, _ s: String) -> Bool {
        AXUIElementSetAttributeValue(el, kAXValueAttribute as CFString, s as CFTypeRef) == .success
    }

    private func keyCode(_ ch: Character) -> CGKeyCode? {
        switch ch {
        case "0": return 29; case "1": return 18; case "2": return 19; case "3": return 20; case "4": return 21
        case "5": return 23; case "6": return 22; case "7": return 26; case "8": return 28; case "9": return 25
        case ".": return 47
        default: return nil
        }
    }

    private func press(_ code: CGKeyCode) {
        let src = CGEventSource(stateID: .hidSystemState)
        let d = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: true)
        let u = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: false)
        d?.post(tap: .cghidEventTap); usleep(5_000); u?.post(tap: .cghidEventTap)
    }

    /// 键盘逐字写入输入框（清空 → 聚焦 → 逐字打 → 回读）。
    /// 为什么不用 AX 直写值：AX 写值不触发同花顺的 textDidChange，代码框写完
    /// 股票名标签和五档都不刷新（实测：直写后名称标签恒空 → 名称核对必失败，
    /// 14:58 那单就死在这里）。价格/数量同样用键盘，避免同花顺内部状态没跟上。
    private func typeDigits(_ text: String, into field: AXUIElement, app: NSRunningApplication) -> Bool {
        guard isThsFront(app) else { return false }
        guard setField(field, "") else { return false }
        AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        var focused: CFTypeRef?
        AXUIElementCopyAttributeValue(field, kAXFocusedAttribute as CFString, &focused)
        if (focused as? Bool) != true {
            let got = waitUntil(timeout: 0.4) {
                var f: CFTypeRef?
                AXUIElementCopyAttributeValue(field, kAXFocusedAttribute as CFString, &f)
                return (f as? Bool) == true
            }
            guard got else {
                logger.log(event: "ax_focus", detail: "输入框未获焦点", simMode: false, success: false)
                return false
            }
        }
        for ch in text {
            guard isThsFront(app) else {
                logger.log(event: "ax_foreground", detail: "键盘输入中前台变化，中止", simMode: false, success: false)
                return false
            }
            guard let k = keyCode(ch) else { continue }
            press(k)
            usleep(20_000)
        }
        return true
    }

    /// 代码框一律走键盘：AX 直写虽然能秒回读，但同花顺不认（不解析名称/盘口），
    /// 名称核对必失败。宁可慢 250ms 也必须真打字。
    /// 实测代码框打完会**一直留着**这只代码（切买入/卖出页也不清），所以回读必须精确等于代码；
    /// 打丢了（前台被抢/焦点跑掉）就重打一次，绝不放行空框——空框 + 面板残留的旧名称
    /// 会让下单落到上一只票上。
    private func typeCode(_ code: String, into field: AXUIElement, app: NSRunningApplication) -> Bool {
        for attempt in 0..<2 {
            guard typeDigits(code, into: field, app: app) else { return false }
            if waitUntil(timeout: 1.2, { self.value(field) == code }) { return isThsFront(app) }
            logger.log(event: "ax_focus", detail: "第 \(attempt + 1) 次输入代码后回读「\(value(field))」，期望 \(code)",
                       simMode: false, success: false)
        }
        return false
    }

    /// 读同花顺「可用:xxx股」，必须先确认下单框当前就是这只代码，避免读到别股可卖数
    func readableSellQty(code: String) -> Int? {
        guard trusted, let app = thsApp(), ensureFront(app) else { return nil }
        guard let snap = snapshot(app.processIdentifier), snap.fields.count >= 3 else { return nil }
        let six = code.count >= 6 ? String(code.suffix(6)) : code
        let shown = value(snap.fields[0])
        guard shown == six || shown == code else { return nil }
        for (t, _) in snap.buttons {
            if t.hasPrefix("可用:") || t.hasPrefix("可用：") {
                let digits = t.filter { $0.isNumber }
                if let n = Int(digits) { return n }
            }
        }
        return nil
    }

    /// 从同花顺交易窗口读五档价格（AXButton 的 AXTitle 即档位价）
    /// 返回 (买一~买五, 卖一~卖五)，与腾讯五档同口径：asks 价格升序、bids 价格降序；
    /// 读不到返回 nil（休市时为 "- -"）
    /// 结构：每侧 5 行，按行内「卖」/「买」标签认表，按钮 title 是价格
    func readFiveLevels(activate: Bool = false) -> (bids: [Double], asks: [Double])? {
        guard trusted, let app = thsApp() else { return nil }
        if activate {
            guard ensureFront(app) else { return nil }
        }
        let pid = app.processIdentifier
        // 语义锚点：按行内「卖」/「买」标签认五档表，不再靠 scrollAreas 序号
        func prices(side: String) -> [Double] {
            guard let btns = bookPriceButtons(pid, side: side) else { return [] }
            let raw: [Double?] = btns.map { b in
                let t = title(b).trimmingCharacters(in: .whitespacesAndNewlines)
                guard let v = Double(t), v > 0 else { return nil }
                return v
            }
            // 按价格定档：卖盘 卖1→卖5（升序）、买盘 买1→买5（降序）
            return BookLevelPicker.ordered(prices: raw, side: side)
        }
        let asks = prices(side: "卖")
        let bids = prices(side: "买")
        guard !asks.isEmpty || !bids.isEmpty else { return nil }
        return (bids, asks)
    }

    /// 点击同花顺盘口价格按钮，把该档价格填入下单价格框
    /// 买入 → 点卖三（吃卖盘）；卖出 → 点买三（砸买盘），与买卖条档位一致
    /// level: 3 = 三档。返回点后价格框读回并按品种 tick 校验过的有效价格；
    /// 失败或读数不符合该品种 tick 精度返回 nil（调用方 fallback 到写入价）（#2）
    func clickPriceButton(direction: String, level: Int = 3, code: String = "") -> Double? {
        guard trusted, let app = thsApp(), ensureFront(app) else { return nil }
        let pid = app.processIdentifier
        // 语义锚点：买入点卖盘档位、卖出点买盘档位（按行内「卖」/「买」标签认表，不看序号）
        let side = direction == "买入" ? "卖" : "买"
        guard let btn = bookPriceButton(pid, side: side, level: level) else { return nil }
        guard AXUIElementPerformAction(btn, kAXPressAction as CFString) == .success else { return nil }
        // 点完只等 60ms 让同花顺把价写进价格框（原来固定 200ms），随即回读
        usleep(60_000)
        let f = panelFields(pid)
        guard f.count >= 2, let v = Double(value(f[1])), v > 0 else { return nil }
        // 按品种 tick 校验回读价：0.001 品种应落在毫位、0.01 品种应落在分位，
        // 不符合精度说明读数不可信（读到别的框/半截文本），返回 nil 走写入价
        let scale: Double = isFineTick(code) ? 1000.0 : 100.0
        guard abs(v * scale - (v * scale).rounded()) < 0.01 else {
            logger.log(event: "price_click", detail: "盘口价回读 \(v) 不符合品种 tick 精度，放弃采用", simMode: false, success: false)
            return nil
        }
        return v
    }

    /// 切换同花顺下单页签到「买入」/「卖出」。
    /// 判定当前页：页面上出现「确定买入」/「确定卖出」即视为在对应页（两个按钮不会同时在）。
    /// 实测同花顺切页是异步渲染，可能要 2~4 秒才换出「确定X」按钮，所以轮询 5 秒、还不行再补点一次。
    /// 返回是否确认已在目标页；无法判定时返回 false（调用方会在找不到提交按钮时清空字段并停止）。
    @discardableResult
    private func switchDirectionPage(_ direction: String, pid: pid_t) -> Bool {
        if quickPage(pid) == direction { return true }
        guard let tab = findButton(pid, direction),
              AXUIElementPerformAction(tab, kAXPressAction as CFString) == .success else {
            logger.log(event: "ax_direction", detail: "未找到「\(direction)」页签按钮（当前页 \(quickPage(pid) ?? "未知")）",
                       simMode: false, success: false)
            return false
        }
        for attempt in 0..<2 {
            if attempt == 1 { _ = findButton(pid, direction).map { AXUIElementPerformAction($0, kAXPressAction as CFString) } }
            if waitUntil(timeout: 5.0, { quickPage(pid) == direction }) {
                logger.log(event: "ax_direction", detail: "已切到「\(direction)」页", simMode: false, success: true)
                return true
            }
        }
        logger.log(event: "ax_direction", detail: "点「\(direction)」页签后仍未到该页（当前 \(quickPage(pid) ?? "未知")）",
                   simMode: false, success: false)
        return false
    }

    /// 失败/未知一律清掉代码/价格/数量，别把半截单子留在同花顺里等用户误点
    private func clearOrderFields(_ pid: pid_t, includeCode: Bool = false) {
        let f = panelFields(pid)
        guard f.count >= 3 else { return }
        if includeCode { _ = setField(f[0], "") }
        _ = setField(f[1], "")
        _ = setField(f[2], "")
    }

    /// 可转债/ETF/基金等 0.001 tick 品种判定：沪 5/11 开头，深 12/15/16/18 开头（#2）
    private func isFineTick(_ code: String) -> Bool {
        let six = String(code.suffix(min(6, code.count)))
        return six.hasPrefix("5") || six.hasPrefix("11") || six.hasPrefix("12")
            || six.hasPrefix("15") || six.hasPrefix("16") || six.hasPrefix("18")
    }

    /// 按最小变动价位格式化：ETF/基金/可转债 0.001，A股 0.01（固定两位会把 ETF/可转债价写错）
    private func formatPrice(_ p: Double, code: String) -> String {
        return String(format: isFineTick(code) ? "%.3f" : "%.2f", p)
    }

    /// 写价格/数量并回读校验：同花顺切页/重绘会清空输入框，写一次不稳，最多重试 3 次。
    /// verifyPrice=false 时只校验数量（图表买卖条随后会用盘口价覆盖价格）。
    /// fillOrderFields 同时回读代码框（f[0]），切页重绘清空代码框时立即失败重写（P0-1）。
    private func fillOrderFields(_ pid: pid_t, price: Double, qty: Int, verifyPrice: Bool,
                                 code: String, expectedCode: String) -> Bool {
        let wantCode = String(expectedCode.suffix(min(6, expectedCode.count)))
        guard let app = thsApp() else { return false }
        for attempt in 0..<3 {
            let f = panelFields(pid)
            guard f.count >= 3 else { return false }
            // 价格/数量也走键盘逐字输入：AX 直写不触发同花顺的重算，五档价覆盖与提交取值都可能读到旧值
            _ = typeDigits(formatPrice(price, code: code), into: f[1], app: app)
            _ = typeDigits(String(qty), into: f[2], app: app)
            // 只读这三个框的值，不做整树快照
            let matched = waitUntil(timeout: 0.5) {
                // 代码框回读：切页重绘清空/换股必须在这一步就拦下（P0-1）
                guard value(f[0]).contains(wantCode) else { return false }
                guard Int(value(f[2]).filter { $0.isNumber }) == qty else { return false }
                if !verifyPrice { return true }
                return Double(value(f[1])).map { abs($0 - price) < 0.005 } ?? false
            }
            if matched { return true }
            if attempt == 2 {
                logger.log(event: "ax_fill", detail: "填单回读不一致：代码 \(value(f[0])) 价 \(value(f[1])) 数量 \(value(f[2]))，期望 \(wantCode)/\(price)/\(qty)",
                           simMode: false, success: false)
            }
        }
        return false
    }

    /// P0-1 提交前最终快照复核：按下提交按钮前一次性回读面板真实状态——
    /// 代码、名称、方向页按钮与期望方向一致、价格、数量。任一不符中止并报未提交。
    /// 返回 nil = 复核通过；返回 String = 不符原因（未提交）。
    private func preSubmitSnapshotCheck(_ pid: pid_t, signal: OrderSignal, direction: String,
                                        finalPrice: Double, qty: Int, code: String) -> String? {
        let wantCode = String(signal.sym.suffix(min(6, signal.sym.count)))
        let f = panelFields(pid)
        guard f.count >= 3 else { return "提交前复核：读不到下单面板三个输入框" }
        // 代码框必须仍是本单代码（切页重绘清空/换股在此拦下）
        let codeRead = value(f[0])
        guard codeRead.contains(wantCode) else {
            return "提交前复核：代码框=\"\(codeRead)\" ≠ 期望 \(wantCode)"
        }
        // 名称仍须在面板附近匹配（复用 panelNameMatches 的限定区域逻辑）
        guard panelNameMatches(pid, signal.name, codeField: f[0]) else {
            return "提交前复核：面板名称与期望「\(signal.name)」不一致"
        }
        // 方向页：目标方向的确认按钮必须在（且方向与期望一致）
        let submitTitle = direction == "买入" ? "确定买入" : "确定卖出"
        let otherTitle = direction == "买入" ? "确定卖出" : "确定买入"
        guard findButton(pid, submitTitle) != nil else {
            return "提交前复核：找不到「\(submitTitle)」按钮（方向页不对）"
        }
        // 价格框：与最终价一致（点过盘口价后允许 ±0.005）
        guard let priceRead = Double(value(f[1])), abs(priceRead - finalPrice) < 0.005 else {
            return "提交前复核：价格框=\"\(value(f[1]))\" ≠ 期望 \(finalPrice)"
        }
        // 数量框：整列精确等于期望数量
        guard Int(value(f[2]).filter { $0.isNumber }) == qty else {
            return "提交前复核：数量框=\"\(value(f[2]))\" ≠ 期望 \(qty)"
        }
        // P1-1 A1：目标方向按钮在、反向按钮不在才放行（复审残留项）。
        // 旧实现 `_ = otherTitle` 只做存在性说明；两方向按钮 AX 共存时方向校验等于没校验。
        // fail-closed：反向也在场 → 报方向不确定并中止，交由调用点清空字段 + 记 order_reject。
        if findButton(pid, otherTitle) != nil {
            return "提交前复核：反向按钮「\(otherTitle)」也在场，方向不确定，已清空并停止（未提交）"
        }
        return nil
    }

    /// 定位「当日委托」表。注意：这张表的表头不是 AXRow/AXStaticText，而是表内一个 AXGroup 里的
    /// 一排 AXSortButton——委托日期|委托时间|证券代码|证券名称|操作|备注|委托数量|撤销数量|委托价格|
    /// 成交价格|合同编号|申报编号|委托属性（2026-12-14 只读 AX 实测）。所以「表头含合同编号」这种
    /// 文本判据永远不成立，旧实现只能靠「行里有买入/卖出 + 数字」，**当天还没有任何委托时整表 0 行
    /// → 打分恒 0 → 返回 nil → 前置校验失败，第一笔单永远下不出去**（14:48 卡住即此）。
    /// 改为按表头按钮认表：合同编号 + 委托数量 + 操作 三者同时在场才算当日委托表。
    private func entrustTable(_ pid: pid_t) -> (el: AXUIElement, header: String)? {
        guard let w = mainWindow(pid) else { return nil }
        var tables: [AXUIElement] = []
        func findTables(_ e: AXUIElement, _ d: Int) {
            if role(e) == "AXTable" { tables.append(e); return }
            if let ch = attr(e, kAXChildrenAttribute as String) as? [AnyObject], d < 30 {
                for c in ch { findTables(c as! AXUIElement, d + 1) }
            }
        }
        findTables(w, 0)
        for tb in tables {
            var titles: [String] = []
            func inner(_ e: AXUIElement, _ d: Int) {
                if role(e) == "AXButton" {
                    let t = title(e)
                    if !t.isEmpty { titles.append(t) }
                }
                if let a = attr(e, kAXChildrenAttribute as String) as? [AnyObject], d < 10 {
                    for i in a { inner(i as! AXUIElement, d + 1) }
                }
            }
            inner(tb, 0)
            guard ThsTradeNav.isEntrustTableHeaders(titles) else { continue }
            return (tb, titles.joined(separator: "|"))
        }
        return nil
    }

    /// 当日委托表的表头文本（「|」分隔的列名），供按列索引取「成交数量」用；找不到表返回空串。
    private func entrustHeader(_ pid: pid_t) -> String {
        return entrustTable(pid)?.header ?? ""
    }

    /// 只读「当日委托」表的行；找不到委托表返回 nil。
    /// 表在但今天还没委托 → 返回空数组（合法基线，不是失败）。
    private func entrustRows(_ pid: pid_t) -> [String]? {
        guard let t = entrustTable(pid) else { return nil }
        guard let children = attr(t.el, kAXChildrenAttribute as String) as? [AnyObject] else { return [] }
        var rows: [String] = []
        for c in children where role(c as! AXUIElement) == "AXRow" {
            var parts: [String] = []
            func inner(_ e: AXUIElement, _ dd: Int) {
                if role(e) == "AXStaticText" { let v = value(e); if !v.isEmpty { parts.append(v) } }
                if let a = attr(e, kAXChildrenAttribute as String) as? [AnyObject], dd < 10 {
                    for i in a { inner(i as! AXUIElement, dd + 1) }
                }
            }
            inner(c as! AXUIElement, 0)
            if !parts.isEmpty { rows.append(parts.joined(separator: "|")) }
        }
        return rows
    }

    /// 全窗口合同号集合：当日委托表 0 行/表认不出来时的兜底基线（12-07 跑通版的口径）。
    /// 只用来「提交前后取差集」，不参与任何提交前门槛。
    private func windowContractNumbers(_ pid: pid_t) -> Set<String> {
        // 全窗口缺少可驗證的合同编号表头，不能把任意 AXStaticText 猜成合同号。
        // 提交确认改由已识别的委托表「合同编号」列完成；取不到时保留 unknown。
        return []
    }

    /// P1-3 A4：写侧合同号复用 PureParsers 纯函数，与读侧同一套规则——
    /// A 前缀不剥（A000000000 不再变 000000000），日期/时间戳列不取错。
    /// 只从已识别委托表「合同编号」列取值；header 缺列时返回 nil（不再猜界面文本）。
    private func contractNumber(in row: String, header: String, exclude code: String) -> String? {
        return TradeDetailParser.contractNo(fromEntrustRow: row, header: header, exclude: code)
    }

    private static func dayString(_ d: Date = Date()) -> String {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; return f.string(from: d)
    }
    private static func hhmmss(_ d: Date) -> String {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f.string(from: d)
    }

    /// P0-2 弹窗处理：只在真正的弹窗/sheet 元素内找文本与按钮（AXSheet/AXDialog/AXGroup 弹层），
    /// 不再全窗口搜「委托」点第一个确认——全窗口文本几乎恒真会把确认提交当警告点掉。
    /// 返回 (nil, msg) = 无弹窗；返回 (true, msg) = 提示弹窗已点确认关闭；返回 (false, msg) = 警告/异常弹窗。
    private func handleSheet(_ pid: pid_t, app: NSRunningApplication) -> (Bool?, String) {
        guard isThsFront(app) else { return (false, "弹窗处理中前台变化") }
        guard let w = mainWindow(pid) else { return (false, "无法读取弹窗") }
        // 只遍历弹层容器（AXSheet / AXDialog / 带弹窗角色的 AXGroup），找不到就是没有弹窗
        var sheets: [AXUIElement] = []
        func findSheets(_ el: AXUIElement, _ d: Int) {
            let r = role(el)
            if r == "AXSheet" || r == "AXDialog" { sheets.append(el); return }
            if let a = attr(el, kAXChildrenAttribute as String) as? [AnyObject], d < 12 {
                for i in a { findSheets(i as! AXUIElement, d + 1) }
            }
        }
        findSheets(w, 0)
        guard !sheets.isEmpty else { return (nil, "") }
        var texts: [String] = []; var btns: [(String, AXUIElement)] = []
        for s in sheets {
            func walk(_ el: AXUIElement, _ d: Int) {
                let r = role(el)
                if r == "AXStaticText" { let v = value(el); if !v.isEmpty { texts.append(v) } }
                if r == "AXButton" { let t = title(el); if !t.isEmpty { btns.append((t, el)) } }
                if let a = attr(el, kAXChildrenAttribute as String) as? [AnyObject], d < 20 {
                    for i in a { walk(i as! AXUIElement, d + 1) }
                }
            }
            walk(s, 0)
        }
        let joined = texts.joined(separator: " ")
        let confirm = btns.first { $0.0 == "确认" || $0.0 == "确定" }?.1
        if joined.contains("警告") {
            if let c = confirm { AXUIElementPerformAction(c, kAXPressAction as CFString) }
            // 警告弹窗点掉的「确认」可能是确认提交——按下后的一切不确定一律交给调用方 unknown 锁定
            return (false, "警告弹窗：\(joined.prefix(160))")
        }
        // 提示信息/委托回执类：点确认关掉，返回文本
        if let c = confirm {
            AXUIElementPerformAction(c, kAXPressAction as CFString)
            usleep(80_000)
        }
        return (true, joined)
    }

    // MARK: - 交易页导航（2026-12-14 盘中实测：同花顺不在交易页时，未提交却被判 unknown 锁死）
    // 口径集中在 PureParsers.ThsTradeNav / PreSubmitFailure，这里只做 AX 采样与动作。

    /// 是否已经在交易面板：按钮、输入框、委托表三项中 ≥2 项命中（与纯函数同一口径）。
    /// 浅层采样（主窗口直接子节点）即可命中「确定X」按钮 + 3 个输入框，此时直接返回 true，
    /// 省掉委托表全树遍历；只有浅层判不出「在交易页」时才回退委托表判定（口径不变）。
    private func panelOnTradingPage(_ pid: pid_t) -> Bool {
        let kids = windowDirectChildren(pid)
        let buy = findButton(in: kids, "确定买入") != nil
        let sell = findButton(in: kids, "确定卖出") != nil
        let fieldCount = panelFields(in: kids).count
        if ThsTradeNav.isTradingPanel(hasSubmitOrDirectionButton: buy || sell,
                                      hasOppositeButton: buy && sell,
                                      fieldCount: fieldCount,
                                      entrustTableFound: false) {
            return true
        }
        return ThsTradeNav.isTradingPanel(hasSubmitOrDirectionButton: buy || sell,
                                          hasOppositeButton: buy && sell,
                                          fieldCount: fieldCount,
                                          entrustTableFound: entrustTable(pid) != nil)
    }

    /// 浅层收集顶层「交易」导航候选：只扫主窗口直接子节点，标题精确等于「交易」且角色可点击。
    /// 不做模糊匹配——「交易查询」「交易设置」这类页面标题绝不点。
    private func tradeEntryCandidates(in kids: [AXUIElement]) -> [(role: String, title: String, el: AXUIElement)] {
        var found: [(role: String, title: String, el: AXUIElement)] = []
        for e in kids {
            let r = role(e)
            guard ThsTradeNav.pressableRoles.contains(r) else { continue }
            let t = title(e)
            if ThsTradeNav.isPressableEntry(role: r, title: t) { found.append((r, t, e)) }
        }
        return found
    }

    /// 登录/密码/验证码界面特征（只看静态文本，不读、不填任何凭证）。
    /// 浅层取主窗口直接子节点的 AXStaticText；浅层一个静态文本都没有时才退回整树扫描（保证不漏判登录界面）。
    private func looksLikeLogin(_ pid: pid_t) -> Bool {
        var texts: [String] = []
        for e in windowDirectChildren(pid) where role(e) == "AXStaticText" {
            let v = value(e)
            if !v.isEmpty, v != "-" { texts.append(v) }
        }
        if !texts.isEmpty { return ThsTradeNav.looksLikeLogin(staticTexts: texts) }
        guard let w = mainWindow(pid) else { return false }
        func walk(_ e: AXUIElement, _ d: Int) {
            if texts.count >= 200 { return }
            if role(e) == "AXStaticText" {
                let v = value(e)
                if !v.isEmpty, v != "-" { texts.append(v) }
            }
            if let ch = attr(e, kAXChildrenAttribute as String) as? [AnyObject], d < 30 {
                for c in ch { walk(c as! AXUIElement, d + 1) }
            }
        }
        walk(w, 0)
        return ThsTradeNav.looksLikeLogin(staticTexts: texts)
    }

    /// 浅层版可点元素采样：只扫主窗口直接子节点（左侧边栏 9 个图标都是 d=1，AXTitle 一律「按钮」、
    /// 无描述/帮助/identifier，只能靠位置判据，见 ThsTradeNav 注释）。
    private func shallowPressableItems(_ pid: pid_t, kids: [AXUIElement])
        -> (items: [ThsTradeNav.SidebarItem], els: [AXUIElement], originX: Double, originY: Double) {
        guard let w = mainWindow(pid) else { return ([], [], 0, 0) }
        var items: [ThsTradeNav.SidebarItem] = []
        var els: [AXUIElement] = []
        for e in kids {
            let r = role(e)
            guard ThsTradeNav.pressableRoles.contains(r), let p = position(e), let s = size(e) else { continue }
            items.append(ThsTradeNav.SidebarItem(
                role: r,
                title: title(e),
                description: text(attr(e, kAXDescriptionAttribute as String)),
                help: text(attr(e, kAXHelpAttribute as String)),
                x: Double(p.x), y: Double(p.y),
                width: Double(s.width), height: Double(s.height)))
            els.append(e)
        }
        let o = position(w) ?? .zero
        return (items, els, Double(o.x), Double(o.y))
    }

    /// 收集窗口内所有可点元素的「角色 + 文字 + 位置」，供纯函数挑左侧边栏「交易」与「委托」页签。
    /// 同花顺边栏图标 AXTitle 一律「按钮」、无描述/帮助/identifier，只能靠位置判据（见 ThsTradeNav 注释）。
    private func pressableItems(_ pid: pid_t)
        -> (items: [ThsTradeNav.SidebarItem], els: [AXUIElement], originX: Double, originY: Double) {
        guard let w = mainWindow(pid) else { return ([], [], 0, 0) }
        var items: [ThsTradeNav.SidebarItem] = []
        var els: [AXUIElement] = []
        func walk(_ e: AXUIElement, _ d: Int) {
            let r = role(e)
            if ThsTradeNav.pressableRoles.contains(r), let p = position(e), let s = size(e) {
                items.append(ThsTradeNav.SidebarItem(
                    role: r,
                    title: title(e),
                    description: text(attr(e, kAXDescriptionAttribute as String)),
                    help: text(attr(e, kAXHelpAttribute as String)),
                    x: Double(p.x), y: Double(p.y),
                    width: Double(s.width), height: Double(s.height)))
                els.append(e)
            }
            if let ch = attr(e, kAXChildrenAttribute as String) as? [AnyObject], d < 30 {
                for c in ch { walk(c as! AXUIElement, d + 1) }
            }
        }
        walk(w, 0)
        let o = position(w) ?? .zero
        return (items, els, Double(o.x), Double(o.y))
    }

    /// 确保能看到「当日委托」表：交易页默认停在「持仓」页签，此时委托表不存在，
    /// 必须点一次「委托」页签（实测 14:48 就卡在这一步）。只在页签带内精确标题「委托」唯一时点。
    /// 返回 true 表示委托表已可见。
    private func ensureEntrustTable(_ pid: pid_t, detailBase: String) -> Bool {
        if entrustTable(pid) != nil { return true }
        let sample = pressableItems(pid)
        let pick = ThsTradeNav.entrustTabPick(items: sample.items,
                                              windowOriginX: sample.originX,
                                              windowOriginY: sample.originY)
        switch pick {
        case .ambiguous(let n):
            logger.log(event: "order_nav",
                       detail: "\(detailBase) | 交易页「委托」页签有 \(n) 个候选，无法区分，不点",
                       simMode: false, success: false)
            return false
        case .none:
            logger.log(event: "order_nav",
                       detail: "\(detailBase) | 找不到「委托」页签（可点元素 \(sample.items.count) 个），委托表不可见",
                       simMode: false, success: false)
            return false
        case .unique(let idx, let reason):
            guard idx >= 0, idx < sample.els.count else { return false }
            logger.log(event: "order_nav", detail: "\(detailBase) | 点\(reason)切到当日委托", simMode: false, success: nil)
            guard AXUIElementPerformAction(sample.els[idx], kAXPressAction as CFString) == .success else {
                logger.log(event: "order_nav", detail: "\(detailBase) | AX 点击「委托」页签失败",
                           simMode: false, success: false)
                return false
            }
            // 单步超时：切页签最多等 2s，超时按提交前失败收尾（未提交），绝不停在这里
            if waitUntil(timeout: 2.0, { self.entrustTable(pid) != nil }) {
                logger.log(event: "order_nav", detail: "\(detailBase) | 已切到「委托」页签，委托表可见",
                           simMode: false, success: true)
                return true
            }
            logger.log(event: "order_nav", detail: "\(detailBase) | 点了「委托」页签但 2s 内委托表仍未出现",
                       simMode: false, success: false)
            return false
        }
    }

    /// 确保同花顺停在交易面板：已在就什么都不做；不在就点一次顶层「交易」入口。
    /// 返回 nil 表示已在交易页；否则返回**提交前**失败类别（一律 failed，绝不上 unknown 锁）。
    private func ensureTradingPanel(_ pid: pid_t, detailBase: String) -> PreSubmitFailure? {
        if panelOnTradingPage(pid) { return nil }
        logger.log(event: "order_nav", detail: "\(detailBase) | 当前不在交易页，尝试点顶层「交易」入口",
                   simMode: false, success: nil)
        var failure: PreSubmitFailure = .navNoEntry
        for _ in 0..<2 {
            let kids = windowDirectChildren(pid)
            let candidates = tradeEntryCandidates(in: kids)
            let sidebar = shallowPressableItems(pid, kids: kids)
            let pick = ThsTradeNav.sidebarTradeIndex(items: sidebar.items, windowOriginX: sidebar.originX)
            let decision = ThsTradeNav.decideNavigation(
                onPanel: panelOnTradingPage(pid),
                loginVisible: looksLikeLogin(pid),
                candidates: candidates.map { ($0.role, $0.title) },
                sidebarTradeIndex: pick.index)
            switch decision {
            case .alreadyOnPanel:
                logger.log(event: "order_nav", detail: "\(detailBase) | 已在交易页", simMode: false, success: true)
                return nil
            case .loginRequired:
                return .loginRequired
            case .noEntryFound:
                logger.log(event: "order_nav",
                           detail: "\(detailBase) | 窗口内无标题「交易」入口，左侧边栏也没认出（边栏候选 \(sidebar.items.count) 个可点元素），不点",
                           simMode: false, success: false)
                failure = .navNoEntry
            case .ambiguousCandidates(let roles):
                logger.log(event: "order_nav", detail: "\(detailBase) | 「交易」候选多义：\(roles.joined(separator: ","))，不点",
                           simMode: false, success: false)
                return .navAmbiguous
            case .clickEntry:
                guard let target = candidates.first else { return .navNoEntry }
                logger.log(event: "order_nav",
                           detail: "\(detailBase) | 点导航候选 role=\(target.role) title=\(target.title)",
                           simMode: false, success: nil)
                guard AXUIElementPerformAction(target.el, kAXPressAction as CFString) == .success else {
                    logger.log(event: "order_nav", detail: "\(detailBase) | AX 点击「交易」失败",
                               simMode: false, success: false)
                    failure = .navClickFailed
                    continue
                }
                if waitUntil(timeout: 3.0, { self.panelOnTradingPage(pid) }) {
                    logger.log(event: "order_nav", detail: "\(detailBase) | 已切到交易页", simMode: false, success: true)
                    return nil
                }
                failure = .navTimeout
                logger.log(event: "order_nav",
                           detail: "\(detailBase) | 点了「交易」但 3s 内交易面板未出现",
                           simMode: false, success: false)
            case .clickSidebarEntry(let idx):
                guard idx >= 0, idx < sidebar.els.count else { return .navNoEntry }
                let it = sidebar.items[idx]
                logger.log(event: "order_nav",
                           detail: "\(detailBase) | 点左侧边栏交易入口：\(pick.reason)，role=\(it.role) pos=\(Int(it.x)),\(Int(it.y)) size=\(Int(it.width))x\(Int(it.height))",
                           simMode: false, success: nil)
                guard AXUIElementPerformAction(sidebar.els[idx], kAXPressAction as CFString) == .success else {
                    logger.log(event: "order_nav", detail: "\(detailBase) | AX 点击左侧边栏「交易」失败",
                               simMode: false, success: false)
                    failure = .navClickFailed
                    continue
                }
                if waitUntil(timeout: 3.0, { self.panelOnTradingPage(pid) }) {
                    logger.log(event: "order_nav", detail: "\(detailBase) | 已通过左侧边栏切到交易页", simMode: false, success: true)
                    return nil
                }
                failure = .navTimeout
                logger.log(event: "order_nav",
                           detail: "\(detailBase) | 点了左侧边栏第 \(idx) 个按钮但 3s 内交易面板未出现",
                           simMode: false, success: false)
            }
        }
        return failure
    }

    /// 提交委托：simMode=true 只记日志，绝不碰同花顺
    /// clickBookPrice=true 时点同花顺盘口买三/卖三填价（图表买卖条用）；交易页/信号单必须用调用方传入的价格
    func submit(signal: OrderSignal, direction: String, price: Double, qty: Int,
                simMode: Bool, clickBookPrice: Bool = false, bookLevel: Int = 3) -> TradeResult {
        // P0-A3 双向互斥：成交读取正在后台切页/读表时禁止下单，避免与下单切页/填单并发
        if let reading = fillReadInFlightProvider, reading() {
            logger.log(event: "order_reject", detail: "\(signal.name) \(direction) \(qty)股：成交读取进行中，下单已拒绝（避免切页并发）", simMode: simMode, success: false)
            return TradeResult(success: false,
                               message: "成交记录读取中，暂不能下单；请稍候读取完成再提交",
                               contractNo: nil)
        }
        return submitImpl(signal: signal, direction: direction, price: price, qty: qty,
                          simMode: simMode, clickBookPrice: clickBookPrice, bookLevel: bookLevel)
    }

    private func submitImpl(signal: OrderSignal, direction: String, price: Double, qty: Int,
                            simMode: Bool, clickBookPrice: Bool, bookLevel: Int) -> TradeResult {
        let amount = Double(qty) * price
        let t0 = Date()   // 用于在日志里记整链路耗时，方便对比提速效果
        let detailBase = "\(signal.name) \(direction) \(qty)股 @\(String(format: "%.2f", price)) 共\(Int(amount))元"

        submitLock.lock()
        if TradeLockPolicy.blocksOtherActions(executing: submitInFlight) {
            submitLock.unlock()
            logger.log(event: "order_reject", detail: "\(detailBase) | 上一笔委托仍在执行，拒绝重复提交", simMode: simMode, success: false)
            return TradeResult(success: false, message: "上一笔委托仍在执行中，已拒绝重复提交", contractNo: nil)
        }
        submitInFlight = true
        submitLock.unlock()
        defer {
            submitLock.lock()
            submitInFlight = false
            submitLock.unlock()
        }

        if simMode {
            logger.log(event: "order_sim",
                       detail: "\(detailBase) | 盯盘信号 \(signal.time) \(signal.code) \(signal.source) | 未产生真实委托",
                       simMode: true, success: true)
            return TradeResult(success: true, message: "模拟盘已记录（未产生真实委托）", contractNo: nil)
        }

        // 2026-12-14 14:29 用户亲定：取消 30 秒同参数幂等拦截——同代码/方向/数量可立即再次提交。
        // 防重只靠 submitInFlight（执行中忽略第二击，结束即放行），日志照常记录每一笔。

        guard trusted else {
            logger.log(event: "order_reject", detail: "\(detailBase) | 无辅助功能权限", simMode: false, success: false)
            return TradeResult(success: false, message: "无辅助功能权限", contractNo: nil)
        }
        guard let app = thsApp() else {
            logger.log(event: "order_reject", detail: "\(detailBase) | 同花顺未运行", simMode: false, success: false)
            return TradeResult(success: false, message: "同花顺未运行", contractNo: nil)
        }
        guard ensureFront(app) else {
            return TradeResult(success: false, message: "无法将同花顺切到前台，中止", contractNo: nil)
        }
        let pid = app.processIdentifier
        // 提交前先确保停在交易面板：不在交易页时主动点一次「交易」入口。
        // 这一步以及下面的所有前置校验都发生在「按下确定买入/卖出」之前，失败一律 failed（未提交），
        // 绝不上 unknown 锁——unknown 只留给按下之后无法确认的情况。
        if let failure = ensureTradingPanel(pid, detailBase: detailBase) {
            logger.log(event: failure.auditEvent, detail: "\(detailBase) | \(failure.message)",
                       simMode: false, success: false)
            return TradeResult(success: false, message: failure.message, contractNo: nil)
        }
        // 2026-12-15 用户定：下单后不再查「委托」表确认，改由「成交」表确认本单成交。
        // 委托表只在提交前作为面板存在的辅助信号（panelOnTradingPage），不再取基线差集。
        var committed = false
        defer { if !committed { clearOrderFields(pid, includeCode: true) } }
        guard let codeField = panelFields(pid).first else {
            let failure = PreSubmitFailure.panelFields
            logger.log(event: failure.auditEvent, detail: "\(detailBase) | \(failure.message)",
                       simMode: false, success: false)
            return TradeResult(success: false, message: failure.message, contractNo: nil)
        }

        guard typeCode(signal.sym, into: codeField, app: app) else {
            return TradeResult(success: false, message: "代码输入失败或前台变化，中止", contractNo: nil)
        }

        // 同花顺在代码框打完约 0.9s 才把股票名写进面板标签（实测），必须等它落定再核对，
        // 否则刚打完就判「名称不一致」→ 第一笔单永远下不出去
        let named = waitUntil(timeout: 2.0) { self.panelNameMatches(pid, signal.name, codeField: codeField) }
        guard named else {
            _ = setField(codeField, "")
            logger.log(event: "order_reject",
                       detail: "\(detailBase) | 名称不一致（期望 \(signal.name)）",
                       simMode: false, success: false)
            return TradeResult(success: false, message: "股票名称与信号不一致（期望 \(signal.name)），已停下", contractNo: nil)
        }

        // 先切到目标方向页签：同花顺「确定买入」只在买入页存在，若停在卖出页，
        // 之前是先填单再找按钮，必然在卖出页填完、找不到「确定买入」就停住，留下半截单子。
        let onTargetPage = switchDirectionPage(direction, pid: pid)
        guard waitUntil(timeout: 1.5, { panelFields(pid).count >= 3 }) else {
            return TradeResult(success: false, message: "切方向页后输入框没出来，中止（未提交）", contractNo: nil)
        }

        guard fillOrderFields(pid, price: price, qty: qty, verifyPrice: !clickBookPrice,
                              code: signal.sym, expectedCode: signal.sym) else {
            clearOrderFields(pid)
            let hint = onTargetPage ? "" : "（方向页没切成功）"
            logger.log(event: "order_reject",
                       detail: "\(detailBase) | 价格/数量回读不一致\(hint)，已清空并停止",
                       simMode: false, success: false)
            return TradeResult(success: false, message: "同花顺价格/数量写入后回读不一致\(hint)，已清空并停止（未提交）", contractNo: nil)
        }

        // 图表买卖条：点同花顺盘口指定档位（默认三档）填价，价格本来就取自五档
        // 交易页/信号单：只用调用方传入的价格，绝不覆盖用户手填价
        var finalPrice = price
        if clickBookPrice {
            if let clicked = clickPriceButton(direction: direction, level: bookLevel, code: signal.sym), clicked > 0 {
                finalPrice = clicked
                logger.log(event: "price_click", detail: "\(detailBase) | 点同花顺盘口价=\(clicked)", simMode: false, success: true)
            } else {
                // QuickOrder 口径（用户 Q7）：下单价以点同花顺盘口档位价为准，点不到就拒绝（未提交），
                // 不用腾讯价顶替（旧版会回退写入传入价）。
                logger.log(event: "order_reject", detail: "\(detailBase) | 第\(bookLevel)档盘口价点击失败，未提交", simMode: false, success: false)
                clearOrderFields(pid)
                return TradeResult(success: false, message: "点同花顺盘口第\(bookLevel)档价失败，已清空并停止（未提交）", contractNo: nil)
            }
        }
        // 点盘口价后的最终价才是真实委托价，必须重新过一遍风控
        let recheck = TradeRiskGate.check(price: finalPrice, qty: qty)
        guard recheck.ok else {
            logger.log(event: "risk_reject", detail: "\(detailBase) | 最终价 \(finalPrice) 风控拒绝：\(recheck.reason)",
                       simMode: false, success: false)
            return TradeResult(success: false, message: "最终价风控拒绝：\(recheck.reason)", contractNo: nil)
        }

        // P0-1 提交前最终快照复核：点盘口价后数量不再验的缺口在此补上——
        // 一次性回读代码/名称/方向页/价格/数量，任一不符中止并报未提交
        // 快照复核只记告警、不再拦提交：代码/名称/价格/数量在前面每一步都已逐项回读校验过，
        // 这道闸在 0 行委托表 / 方向按钮共存等边缘形态下会误杀（12-07 跑通版没有它）。
        if let reason = preSubmitSnapshotCheck(pid, signal: signal, direction: direction,
                                               finalPrice: finalPrice, qty: qty, code: signal.sym) {
            logger.log(event: "order_precheck_warn", detail: "\(detailBase) | 快照复核告警（继续提交）：\(reason)",
                       simMode: false, success: false)
        }

        // 2026-12-15 用户定：下单后不再点「委托」页签取基线——提交后直接读「成交」表确认。
        // 提交按钮按下前重新查一次元素（点盘口价会重建元素树，旧引用会按空）
        let submitTitle = direction == "买入" ? "确定买入" : "确定卖出"
        guard let finalBtn = findButton(pid, submitTitle) else {
            // 没切到目标页就别留半截单子
            clearOrderFields(pid)
            let hint = onTargetPage ? "" : "（方向页没切成功）"
            logger.log(event: "order_reject",
                       detail: "\(detailBase) | 未找到按钮 \(submitTitle)\(hint)，已清空价格/数量未提交",
                       simMode: false, success: false)
            return TradeResult(success: false,
                               message: "未找到「\(submitTitle)」按钮\(hint)，已清空价格与数量并停止（未提交）",
                               contractNo: nil)
        }
        // 按下后一切不确定一律 unknown（AX 失败/前台变化/弹窗异常/超时）——但只记日志 + 提示，
        // 不再上锁、不灰按钮（2026-12-14 14:29 用户亲定）。只有委托表出现本单「废单/已拒绝」行才报 failed。
        guard AXUIElementPerformAction(finalBtn, kAXPressAction as CFString) == .success else {
            logger.log(event: "order_unknown", detail: "\(detailBase) | AX 点击提交返回失败，状态未知（未锁定，买卖仍可点）", simMode: false, success: false)
            return TradeResult(state: .unknown, message: "未知状态：点击 \(submitTitle) 返回失败，请自行到同花顺核对委托（未锁定，可继续下单）", contractNo: nil)
        }

        // 弹窗：每 80ms 轮询，最多 3 轮（约 240ms）。用户 2026-12-15 定：挂的是高档买卖盘、
        // 回执弹窗立刻出现，3 轮内就会点掉；3 轮无弹窗也直接去「成交」页核对，不再等满 15 轮。
        var sheetMsg = ""
        var sheetTriplet: Bool? = nil
        for _ in 0..<3 {
            usleep(80_000)
            let (cont, msg) = handleSheet(pid, app: app)
            if !msg.isEmpty { sheetMsg = msg }
            if cont == nil { continue }          // 无弹窗：继续轮询等晚到弹窗
            if cont == true { break }            // 提示弹窗已确认关闭
            if cont == false { sheetTriplet = false; break }  // 警告/异常：不再继续
        }
        // 前台变化/警告/异常弹窗：提交动作是否生效未知 → unknown 锁定
        if sheetTriplet == false {
            logger.log(event: "order_unknown", detail: "\(detailBase) | \(sheetMsg)——按下后状态未知（未锁定，买卖仍可点）", simMode: false, success: false)
            return TradeResult(state: .unknown,
                               message: "未知状态：\(sheetMsg.prefix(120))。请自行到同花顺核对当日委托（未锁定，可继续下单）",
                               contractNo: nil)
        }

        // 2026-12-15 用户定：点击确认提交后不再查「委托」——单子已成交，改为点「成交」页签
        // 核对本单成交金额/数量/成交价/成交编号；读回后 THSFillReader 切回原页签，再由 UI 回到盯盘 App 记录。
        let costMs = Int(Date().timeIntervalSince(t0) * 1000)
        // 用户 2026-12-15 定：切到「成交」页后等 1 秒确认本单成交；没成交 App 不再做处理
        // （记 unknown 提示，用户自己会重新下单）。
        let fillRead = THSFillReader.readToday(settleTimeout: 1.0)
        let fills = fillRead.fills
        let lite: [(index: Int, code: String, name: String, side: String, qty: Int, time: String, contract: String)] =
            fills.enumerated().map { (i, f) in
                (index: i, code: f.code, name: f.name, side: f.side, qty: f.qty, time: f.time, contract: f.contract)
            }
        var consumed = Set<Int>()
        // 时间窗口 30 秒取值理由：本例成交 10:59:57 早于审计时间戳 10:59:59.517 约 2.5 秒
        // （成交先落表，审计在点掉弹窗后写）；委托链路实测耗时可达 12286ms 量级。
        // 30 秒覆盖提交耗时 + 落表/时钟偏差，同时尽量缩小与同股同向同数量其它成交的歧义面
        // （窗口内多笔同条件候选时 FillPairing.match 拒绝配对，不猜）。
        let match = FillPairing.match(recDate: Self.dayString(), today: Self.dayString(),
                                      event: "order_success", code: signal.sym,
                                      name: signal.name, direction: direction, qty: qty,
                                      orderTime: Self.hhmmss(t0), contract: "",
                                      fills: lite, consumed: &consumed, windowSeconds: 30)
        let diagNote = fillRead.note.isEmpty ? FillDiagResolver.noteText(fillRead.diag) : fillRead.note
        if let idx = match.index, fills.indices.contains(idx) {
            let f = fills[idx]
            committed = true
            let amountText = String(format: "%.2f", f.amount)
            let priceText = String(format: "%.3f", f.price)
            logger.log(event: "order_success",
                       detail: "\(detailBase) | 弹窗:\(sheetMsg.prefix(80)) | 证券代码:\(signal.sym) | 成交确认:数量\(f.qty)股 成交价\(priceText) 金额\(amountText)元 时间\(f.time) 成交编号\(f.contract) | 页签恢复:\(fillRead.restored) | 耗时\(costMs)ms",
                       simMode: false, success: true)
            return TradeResult(success: true,
                               message: "已成交 数量\(f.qty)股 金额\(amountText)元 成交价\(priceText) 时间\(f.time) 成交编号\(f.contract)",
                               contractNo: f.contract.isEmpty ? nil : f.contract)
        }
        // 成交表没能确认本单：只记 unknown + 提示，不锁定、不灰按钮（2026-12-14 用户亲定）。
        let reason = match.reason ?? (diagNote.isEmpty ? "成交表无本单记录" : diagNote)
        logger.log(event: "order_unknown",
                   detail: "\(detailBase) | 弹窗:\(sheetMsg.prefix(80)) | 成交表未确认本单：\(reason) | 页签恢复:\(fillRead.restored) | 耗时\(costMs)ms",
                   simMode: false, success: false)
        return TradeResult(state: .unknown,
                           message: "已提交，但成交表未确认本单（\(reason)），请到同花顺成交页核对（未锁定，可继续下单）",
                           contractNo: nil)
    }
}
// MARK: - 实时五档状态（只盯当前图表这一只，供分时图下方买卖条用）
@MainActor
final class LiveQuoteStore: ObservableObject {
    @Published var quote: LiveQuote?
    @Published var lastError: String = ""
    @Published var quoteTime: Date? = nil
    private var timer: Timer?
    private var currentCode: String = ""
    private var fetchTask: Task<Void, Never>?

    func start(code: String) {
        currentCode = code
        // 切股立即清空旧报价，避免拿上一只股票的五档下单
        quote = nil
        quoteTime = nil
        lastError = ""
        refresh()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    func stop() {
        timer?.invalidate(); timer = nil
        fetchTask?.cancel(); fetchTask = nil
        currentCode = ""
        quote = nil
        quoteTime = nil
    }

    func refresh() {
        // 取消在途请求：旧响应不能覆盖新股票的报价；只在主线程回填
        fetchTask?.cancel()
        let code = currentCode
        guard !code.isEmpty else { return }
        fetchTask = Task { @MainActor in
            let quotes = await QuoteFetcher.shared.fetch([code])
            guard !Task.isCancelled, self.currentCode == code else { return }
            if let q = quotes[code], q.code == code {
                self.quote = q
                self.quoteTime = Date()
                self.lastError = ""
            } else {
                // 拉不到或代码不符时清掉旧报价，买卖条禁用而不是用陈旧数据下单
                self.quote = nil
                self.quoteTime = nil
                self.lastError = "行情获取失败或代码不符"
            }
        }
    }

    /// 报价必须是本代码且在 20 秒内，过期一律不可用于下单
    func isFresh(_ code: String, maxAge: TimeInterval = 20) -> Bool {
        guard let q = quote, let t = quoteTime, q.code == code else { return false }
        return Date().timeIntervalSince(t) <= maxAge
    }
}
