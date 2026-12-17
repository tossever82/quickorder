import Foundation
import AppKit
import ApplicationServices

// MARK: - 同花顺「当日成交」读取（自动回填成交价/量）
// 只读、不改账户、不下单。非交易时段成交表为空，返回 [] 属正常。
// 保守原则：解析不出价格/数量就留空，绝不把委托价当成交价、绝不猜数据。
// P0-3：记录原页签并恢复；切「成交」后轮询确认成交表表头特征（成交编号/成交价格/成交数量）
// 出现再读，超时返回空且不切回错页；切回后验证，失败重试一次。
// P0-5：按表头列名映射价格/数量/名称/代码/时间，表头对不上返回空。
// P1-5 A5：已打开成交页的判定与解析同源（needHeaders:true）；零股卖出合法；时间列取不到时整行兜底。
// P1-6 A3：originalTab 记录 AX 实际选中页签；读取改真异步（TradeLogStore 后台队列→主线程回调）。

struct FillRecord: Equatable {
    let time: String
    let code: String
    let name: String
    let side: String        // 买入 / 卖出
    let price: Double
    let qty: Int
    let amount: Double      // 成交金额（取「成交金额」列；缺列时按成交价×数量）
    let contract: String    // 合同编号（表头「合同编号」列；缺列回退「成交编号」；取不到留空）
    let raw: String
}

/// 读取结果：fills=解析出的成交；restored=切回原页签是否验证成功；note=给 UI 的提示
struct FillReadResult {
    var fills: [FillRecord] = []
    var restored = true
    var actualTab: String? = nil   // A3: 实际原页签（AX 选中态），nil=未识别，调用方据此记录
    var note = ""
    var diag: FillDiagState = .none   // A5: 结构化诊断，配合 note 写入 lastError
}

/// A5：单次表格探测结果（table 与诊断一起返回，调用方不再丢弃 note）
private struct FillProbe {
    var table: AXUIElement?
    var note: String = ""
    var diag: FillDiagState = .none
}

enum THSFillReader {
    private static let bundle = "cn.com.10jqka.macstockPro"

    /// 成交表表头特征：命中这些列名才认定是「当日成交」表（委托表没有「成交编号」）
    private static let requiredHeaders = ["成交编号"]
    private static let knownHeaders = ["成交时间", "成交日期", "证券代码", "证券名称", "操作",
                                       "成交价格", "成交数量", "成交编号", "成交金额", "合同编号"]

    static func readToday(settleTimeout: Double = 0) -> FillReadResult {
        var result = FillReadResult()
        guard AXIsProcessTrusted(),
              let app = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == bundle }) else {
            result.note = "同花顺未运行或无辅助功能权限"
            return result
        }
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        var wv: CFTypeRef?
        guard AXUIElementCopyAttributeValue(ax, kAXWindowsAttribute as CFString, &wv) == .success,
              let ws = wv as? [AXUIElement], let w = ws.first else {
            result.note = "读不到同花顺窗口"
            return result
        }

        // A5: 判定与解析同源——needHeaders:true（表头特征）。旧版 needHeaders:false 粗探会把委托表
        // 误判为成交表，配合下面 alreadyOnFill 分支直接读错表 → 成交回填恒空。
        // A3: originalTab 记录 AX 实际选中页签，未识别才回退到推断值（不能假设总是「委托」）。
        let actualTab = selectedTabName(w)
        result.actualTab = actualTab   // P0-A3：真正赋值，供 TradeLogStore 记录/恢复实际页签
        let firstProbe = findFillTable(w, needHeaders: true)
        let alreadyOnFill = firstProbe.table != nil
        let originalTab = actualTab ?? (alreadyOnFill ? "成交" : "委托")

        var table: AXUIElement? = nil
        var lastDiag = firstProbe.diag   // A5: 保留探测到的诊断（空表/表头不符），端到端传递
        if alreadyOnFill {
            // 复用第一次探测结果（已是 needHeaders:true 的严格判定），避免重复 AX 遍历
            table = firstProbe.table
            result.note = firstProbe.note
            lastDiag = firstProbe.diag
            // A5: 表头未取到（仅按行特征解析）时留日志，便于事后定位空回填
            if !firstProbe.note.isEmpty { NSLog("[FillReader] 表头未取到，成交按行特征解析：%@", firstProbe.note) }
        } else if actualTab == "成交" {
            // A3: 已在成交页但表未就绪——等表加载，不切页也不切回
            let waited = waitFillTable(w, timeout: 2.0)
            table = waited.table
            result.note = waited.note
            lastDiag = waited.diag
        } else {
            // 切到「当日成交」页签（AX 在后台窗口也生效，不强制抢前台）
            var hits: [AXUIElement] = []
            findButton(w, "成交", 0, &hits)
            guard let tab = hits.first else {
                result.note = "找不到「成交」页签按钮"
                result.diag = .timeout
                result.restored = false
                return result
            }
            AXUIElementPerformAction(tab, kAXPressAction as CFString)
            // 切页后轮询确认成交表（含表头特征）出现再读，最多 ~2s
            let waited = waitFillTable(w, timeout: 2.0)
            table = waited.table
            result.note = waited.note
            lastDiag = waited.diag
            if table == nil {
                result.diag = waited.diag
                result.restored = false   // 不切回错页：停在成交页，由用户确认
                return result
            }
        }

        if let t = table {
            var parsed = parseTable(t)
            // 提交后核对：成交可能晚几秒落表，在成交页停留轮询到超时或出现可解析行再返回。
            // 不切页、不卡主线程（本方法由调用方放到后台队列执行）。
            if settleTimeout > 0, parsed.fills.isEmpty {
                let deadline = Date().addingTimeInterval(settleTimeout)
                while Date() < deadline {
                    usleep(200_000)
                    parsed = parseTable(t)
                    if !parsed.fills.isEmpty { break }
                }
            }
            result.fills = parsed.fills
            // A5（p4fix）：用 parseTable 直接返回的 diag——空表→empty、关键列缺失/有行不可解析→malformed，
            // 不再对「fills 为空」一律 .malformed（真实空表会被误分类）。note 取解析 note 或探测 note。
            if !parsed.note.isEmpty { result.note = parsed.note }
            if parsed.diag != .none { lastDiag = parsed.diag }
        }
        result.diag = result.fills.isEmpty ? lastDiag : .none

        // 切回原页签 + 验证 + 失败重试一次
        if !alreadyOnFill && actualTab != "成交" {
            var restored = switchBack(w, to: originalTab)
            if !restored { restored = switchBack(w, to: originalTab) }   // 失败重试一次
            result.restored = restored
            if !restored {
                result.note += "；切回「\(originalTab)」页签失败（重试一次仍失败），请手动检查同花顺页签"
            } else if actualTab == nil {
                // 同花顺页签按钮不暴露选中态（AXSelected/AXValue 都读不到），无法识别原页签时
                // 按默认「委托」切回已成功；只记日志，不当成回填诊断展示给用户。
                NSLog("[FillReader] 未识别原页签，已按默认「委托」切回")
            }
        }
        return result
    }

    /// 切回目标页签并验证（切回后成交表表头特征应消失）
    private static func switchBack(_ w: AXUIElement, to tabName: String) -> Bool {
        var hits: [AXUIElement] = []
        findButton(w, tabName, 0, &hits)
        guard let tab = hits.first else { return false }
        guard AXUIElementPerformAction(tab, kAXPressAction as CFString) == .success else { return false }
        usleep(400_000)
        // A5: 切回后成交表（含成交编号表头）应消失
        return findFillTable(w, needHeaders: true).table == nil
    }

    /// A5（复审）：切到成交页后轮询等成交表出现；保留最后一次非空诊断，
    /// 超时且完全无表才标 timeout，避免真实空表/表头不符被误报为超时。
    private static func waitFillTable(_ w: AXUIElement, timeout: Double) -> FillProbe {
        let deadline = Date().addingTimeInterval(timeout)
        var last = FillProbe()
        while Date() < deadline {
            let probe = findFillTable(w, needHeaders: true)
            if probe.table != nil { return probe }
            if !probe.note.isEmpty { last = probe }   // 保留最后一条非空诊断
            usleep(150_000)
        }
        if last.diag == .none {
            last = FillProbe(note: "等成交表超时（未见表或表未就绪）", diag: .timeout)
        }
        return last
    }

    // MARK: AX 基础
    /// A3: 读 AX 布尔属性（页签选中态可能以 Bool / NSNumber / "1" 三种形态暴露）
    private static func axBool(_ e: AXUIElement, _ attr: String) -> Bool? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, attr as CFString, &v) == .success else { return nil }
        if let b = v as? Bool { return b }
        if let n = v as? NSNumber { return n.boolValue }
        if let s = v as? String { return s == "1" || s.lowercased() == "true" }
        return nil
    }
    /// A3（reviewer 复审）：当前 AX 选中的页签名字；未识别/不在白名单返回 nil。
    /// 白名单只接受同花顺查询类页签，防止把窗口里任意 selected 的 AXButton/RadioButton 当原页签
    /// 导致切回时点错按钮。
    private static let tabWhitelist = ["委托", "成交", "持仓", "自选", "行情", "资金", "当日委托", "当日成交", "历史成交", "历史委托"]
    private static func selectedTabName(_ w: AXUIElement) -> String? {
        var found: String? = nil
        func walk(_ e: AXUIElement, _ d: Int) {
            guard found == nil, d < 30 else { return }
            let r = role(e)
            if r == "AXButton" || r == "AXRadioButton" || r == "AXTabGroup" {
                let t = str(e, kAXTitleAttribute as String)
                if !t.isEmpty, tabWhitelist.contains(t),
                   axBool(e, "AXSelected") == true || axBool(e, kAXValueAttribute as String) == true {
                    found = t; return
                }
            }
            for c in kids(e) { walk(c, d + 1) }
        }
        walk(w, 0)
        return found
    }
    private static func str(_ e: AXUIElement, _ a: String) -> String {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, a as CFString, &v) == .success else { return "" }
        if let s = v as? String { return s }
        if let n = v as? NSNumber { return n.stringValue }
        return ""
    }
    private static func kids(_ e: AXUIElement) -> [AXUIElement] {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &v) == .success else { return [] }
        return (v as? [AXUIElement]) ?? []
    }
    private static func role(_ e: AXUIElement) -> String { str(e, kAXRoleAttribute as String) }

    private static func findButton(_ e: AXUIElement, _ title: String, _ d: Int, _ out: inout [AXUIElement]) {
        if str(e, kAXTitleAttribute as String) == title { out.append(e); return }
        if d < 30 { for c in kids(e) { findButton(c, title, d + 1, &out) } }
    }

    private static func cells(_ row: AXUIElement) -> [String] {
        var out: [String] = []
        func walk(_ e: AXUIElement, _ d: Int) {
            if role(e) == "AXStaticText" {
                let v = str(e, kAXValueAttribute as String)
                if !v.isEmpty { out.append(v) }
            }
            if d < 10 { for c in kids(e) { walk(c, d + 1) } }
        }
        walk(row, 0)
        return out
    }

    /// 同花顺成交表的列标题不是 AXRow，而是表头上方 AXGroup 里一排 AXButton
    /// （成交日期/成交时间/…/合同编号/成交编号）。按 x 坐标排序还原列顺序。
    private static func headerButtons(_ table: AXUIElement) -> [String] {
        var items: [(String, CGFloat)] = []
        func posX(_ e: AXUIElement) -> CGFloat {
            var v: CFTypeRef?
            guard AXUIElementCopyAttributeValue(e, "AXPosition" as CFString, &v) == .success,
                  let val = v else { return -1 }
            var p = CGPoint.zero
            if AXValueGetValue(val as! AXValue, .cgPoint, &p) { return p.x }
            return -1
        }
        func walk(_ e: AXUIElement, _ d: Int) {
            if d > 6 { return }
            let r = role(e)
            if r == "AXButton" || r == "AXStaticText" {
                var t = str(e, kAXTitleAttribute as String)
                if t.isEmpty { t = str(e, kAXValueAttribute as String) }
                let trimmed = t.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { items.append((trimmed, posX(e))) }
                return
            }
            for c in kids(e) { walk(c, d + 1) }
        }
        for c in kids(table) where role(c) != "AXRow" && role(c) != "AXColumn" { walk(c, 0) }
        var seen = Set<String>()
        var out: [String] = []
        for it in items.sorted(by: { $0.1 < $1.1 }) where !seen.contains(it.0) {
            seen.insert(it.0); out.append(it.0)
        }
        return out
    }

    /// 拆出表头与数据行：优先表头按钮组（真实同花顺结构），回退到 rows[0] 为表头的旧结构。
    private static func splitTable(_ table: AXUIElement) -> (header: [String], data: [[String]]) {
        var rows: [[String]] = []
        for r in kids(table) where role(r) == "AXRow" {
            let c = cells(r)
            if !c.isEmpty { rows.append(c) }
        }
        let hb = headerButtons(table)
        let looksLikeHeader = hb.count >= 3 &&
            hb.contains(where: { $0.contains("成交编号") || $0.contains("成交数量") || $0.contains("成交日期") })
        if looksLikeHeader { return (hb, rows) }
        if rows.count >= 2 { return (rows[0], Array(rows.dropFirst())) }
        return (rows.first ?? [], [])
    }

    /// 找「当日成交」表。needHeaders=true 时要求表头含「成交编号」等特征列；
    /// false 时只按行特征粗探（用于判断当前是否已在成交页）。
    private static func findFillTable(_ w: AXUIElement, needHeaders: Bool) -> FillProbe {
        var best: AXUIElement? = nil
        var bestScore = 0
        var bestHeader: [String] = []
        // A5 诊断：区分「未找到表 / 空表 / 表头不符」，避免解析失败与真实零成交不可区分
        var sawTable = false, sawEmptyTable = false, sawHeaderMismatch = false
        func tables(_ e: AXUIElement, _ d: Int) {
            if role(e) == "AXTable" {
                sawTable = true
                let split = splitTable(e)
                let header = split.header
                let body = split.data
                guard !header.isEmpty || !body.isEmpty else { sawEmptyTable = true; return }
                let headerHits = knownHeaders.filter { h in header.contains { $0.contains(h) } }
                let bodyScore = body.filter { row in
                    let joined = row.joined(separator: "|")
                    let hasSide = joined.contains("买入") || joined.contains("卖出")
                    let hasCode = row.contains { $0.count == 6 && $0.allSatisfy { $0.isNumber } }
                    let hasTime = row.contains { $0.contains(":") && $0.count >= 5 }
                    return hasSide && hasCode && hasTime
                }.count
                var score = bodyScore + headerHits.count * 5
                if needHeaders {
                    // 必须命中成交表表头特征（委托表没有「成交编号」）
                    let ok = requiredHeaders.allSatisfy { h in header.contains { $0.contains(h) } }
                    if !ok { sawHeaderMismatch = true; score = 0 }
                }
                if score > bestScore { bestScore = score; best = e; bestHeader = header }
                return
            }
            if d < 30 { for c in kids(e) { tables(c, d + 1) } }
        }
        tables(w, 0)
        if bestScore > 0, let t = best {
            let note = needHeaders && bestHeader.isEmpty ? "表头未取到（按行特征解析）" : ""
            return FillProbe(table: t, note: note, diag: .none)
        }
        // A5：无有效成交表时给明确诊断，区分 empty / malformed / 未找到
        let note: String
        let diag: FillDiagState
        if sawEmptyTable { note = "找到表但无数据行（空表）"; diag = .empty }
        else if sawHeaderMismatch { note = "找到表但表头无「成交编号」等成交表特征（非成交表或表头未就绪）"; diag = .malformed }
        else if sawTable { note = "找到表但无可解析成交行（行缺方向/代码/时间）"; diag = .malformed }
        else { note = ""; diag = .none }   // 窗口里完全没有表，交给调用方 waitFillTable 超时路径写 timeout
        return FillProbe(table: nil, note: note, diag: diag)
    }

    /// 按表头列名解析整表（P0-5）：关键列找不到就放弃（fail-closed），绝不按位置猜。
    /// A5（复审）：返回 note + diag——空表(empty) / 关键列缺失或有行不可解析(malformed) / 正常(none)，
    /// 不让「表结构异常」与「真实零成交」混淆；diag 由 FillDiagResolver 统一分类，供生产与测试共用。
    private static func parseTable(_ table: AXUIElement) -> (fills: [FillRecord], note: String, diag: FillDiagState) {
        let split = splitTable(table)
        let header = split.header
        let rows = split.data
        // A5（p4fix）：表头-only / 无数据行是真实空表（empty），不是结构错（malformed）
        guard !rows.isEmpty else {
            return ([], "成交表无数据行（空表）", FillDiagResolver.classifyParse(rowCount: 1, hasKeyColumns: true, hasParseableRows: false))
        }
        func col(_ names: [String]) -> Int? {
            for n in names {
                if let i = header.firstIndex(where: { $0.contains(n) }) { return i }
            }
            return nil
        }
        guard let iPrice = col(["成交价格", "成交均价"]), let iQty = col(["成交数量"]),
              let iSide = col(["操作"]), let iCode = col(["证券代码"]) else {
            return ([], "成交表关键列缺失（价格/数量/方向/代码），无法解析",
                    FillDiagResolver.classifyParse(rowCount: rows.count + 1, hasKeyColumns: false, hasParseableRows: false))
        }
        // A5: iTime 允许缺失——表头「成交日期」在前时取到的是日期（无冒号），下方从整行兜底找真正时间
        let iTime = col(["成交时间"])
        let iName = col(["证券名称"])
        let iContract = col(["合同编号", "成交编号"])
        let iAmount = col(["成交金额"])

        var out: [FillRecord] = []
        for row in rows {
            guard iSide < row.count, iCode < row.count, iPrice < row.count, iQty < row.count else { continue }
            let sideRaw = row[iSide]
            let side = sideRaw.contains("买入") ? "买入" : (sideRaw.contains("卖出") ? "卖出" : "")
            guard !side.isEmpty else { continue }
            let code = row[iCode].trimmingCharacters(in: .whitespaces)
            guard code.count == 6, code.allSatisfy({ $0.isNumber }) else { continue }
            guard let price = Double(row[iPrice]), price > 0.01, price < 100000 else { continue }
            guard let qty = FillQuantityParser.parse(row[iQty]), qty >= 1 else { continue }  // malformed quantity is skipped; never strip digits
            // A5: 成交日期列在前时真正时间不在 iTime；从整行兜底找带冒号的时间单元格
            var time = ""
            if let it = iTime, it < row.count {
                let t = row[it].filter { $0.isNumber || $0 == ":" }
                if t.contains(":") { time = t }
            }
            if time.isEmpty {
                for cell in row {
                    let t = cell.filter { $0.isNumber || $0 == ":" }
                    if t.contains(":"), t.count >= 5 { time = t; break }
                }
            }
            guard !time.isEmpty, time.contains(":"), time.count >= 5 else { continue }
            let name = iName.map { $0 < row.count ? row[$0] : "" } ?? ""
            let contract = iContract.map { $0 < row.count ? row[$0].trimmingCharacters(in: .whitespaces) : "" } ?? ""
            // 成交金额以表头「成交金额」列为准；缺列/异常时按成交价×数量兜底，不猜别的。
            var amount = price * Double(qty)
            if let ia = iAmount, ia < row.count, let explicit = Double(row[ia].trimmingCharacters(in: .whitespaces)),
               explicit > 0 { amount = explicit }
            out.append(FillRecord(time: time, code: code, name: name, side: side,
                                  price: price, qty: qty, amount: amount, contract: contract,
                                  raw: row.joined(separator: "|")))
        }
        let note = out.isEmpty ? "成交表有数据行但无可解析成交记录（行格式/时间列异常）" : ""
        let diag = FillDiagResolver.classifyParse(rowCount: rows.count + 1, hasKeyColumns: true, hasParseableRows: !out.isEmpty)
        return (out, note, diag)
    }
}
