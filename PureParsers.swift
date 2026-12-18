import Foundation

// MARK: - 审计 detail 纯函数解析（P0-4/P0-5 抽出，便于独立测试）
// 无 AX/网络依赖，可在 macOS/Linux 独立编译运行测试（tests/test_pure_fns.swift）。

/// P0-A2 委托表终态判定结果：none=非终态；failed=确认字面零成交，可安全重试；
/// needsReview=部分成交/无法确认零成交，必须人工核对（禁止提示可重试）。
enum TradeTerminalClass: String {
    case none, failed, needsReview
}

/// A5（复审 P3）：成交读取诊断三态——区分「无数据行（empty）」「表头/行格式不符（malformed）」
/// 「等表超时（timeout）」，避免真实零成交、解析失败、未加载三种情况混为一谈。
/// 放在 PureParsers（无 AX 依赖），供 FillReader 与独立测试共用同一分类逻辑。
enum FillDiagState: String {
    case none, empty, malformed, timeout
}

/// A5：三态诊断分类纯函数（build_app.sh 全量编译与 run_tests.sh 单独编译都能用）。
enum FillDiagResolver {
    /// 探测阶段：无有效成交表时，按「空表/表头不符/有表但无行」分类为 empty/malformed。
    static func classifyProbe(sawEmptyTable: Bool, sawHeaderMismatch: Bool, sawTable: Bool) -> FillDiagState {
        if sawEmptyTable { return .empty }
        if sawHeaderMismatch { return .malformed }
        if sawTable { return .malformed }
        return .none
    }
    /// 等待阶段超时：最后一次诊断非 none 就保留，完全无表才标 timeout。
    static func classifyWait(lastDiag: FillDiagState) -> FillDiagState {
        lastDiag == .none ? .timeout : lastDiag
    }
    /// A5（p4fix）解析阶段：按「数据行数/关键列/可解析行」分类，杜绝“fills 为空”统一 malformed。
    /// - rowCount < 2（仅表头/无行）→ empty（真实空表，不是结构错）
    /// - 缺关键列，或有数据行但一行都解析不出 → malformed
    /// - 有可解析成交行 → none
    static func classifyParse(rowCount: Int, hasKeyColumns: Bool, hasParseableRows: Bool) -> FillDiagState {
        if rowCount < 2 { return .empty }
        if !hasKeyColumns { return .malformed }
        if !hasParseableRows { return .malformed }
        return .none
    }
    /// diag 兜底文案（note 为空时用），保证三态都有可读诊断。
    static func noteText(_ d: FillDiagState) -> String {
        switch d {
        case .none: return ""
        case .empty: return "成交表为空（无数据行）"
        case .malformed: return "成交表结构与预期不符，无法解析"
        case .timeout: return "等待成交表超时（表未就绪）"
        }
    }
}

/// Pure policy helpers shared by production call sites and tests.
enum TradeQuoteFreshness {
    static func isFresh(_ fetchedAt: Date, now: Date = Date(), maxAge: TimeInterval = 20) -> Bool {
        let age = now.timeIntervalSince(fetchedAt)
        return age >= 0 && age <= maxAge
    }

    static func canUseForLiveOrder(quoteCode: String, expectedCode: String, vwap: Double,
                                   fetchedAt: Date, now: Date = Date(),
                                   maxAge: TimeInterval = 20) -> Bool {
        quoteCode == expectedCode && TradeVwapPolicy.isUsable(vwap) &&
            isFresh(fetchedAt, now: now, maxAge: maxAge)
    }
}

enum TradeVwapPolicy {
    static func isUsable(_ vwap: Double) -> Bool { vwap.isFinite && vwap > 0 }
}

enum FillQuantityParser {
    static func parse(_ raw: String) -> Int? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.allSatisfy({ $0.isNumber }), let quantity = Int(value), quantity >= 0 else {
            return nil
        }
        return quantity
    }
}

enum TradeDetailParser {

    /// 只接受 detail 中显式标注的纯合同编号；AX 表格编号必须按已识别表头列提取。
    /// 不从整行文本或其他未标注界面文本猜编号。
    static func parseContractNo(fromDetail detail: String) -> String? {
        guard let r = detail.range(of: "新增委托:", options: .backwards) else { return nil }
        let tail = String(detail[r.upperBound...])
        let firstSeg = tail.components(separatedBy: " | ").first ?? tail
        let seg = firstSeg.trimmingCharacters(in: .whitespacesAndNewlines)
        if (5...32).contains(seg.count), seg.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }),
           !containsCJK(seg), !seg.contains(":"),
           !isDateLikeToken(seg), !isSecurityCode(seg) {
            return seg
        }
        return nil
    }

    /// 旧格式行内提取：按 | 分段，跳过时间段（含 :）、含汉字段、含拉丁小写字母 token（如 123ms）；
    /// 再排除 ≥12 位纯数字（yyyyMMddHHmm 类时间戳），取剩余候选的最后一个（合同编号列在行尾附近）。
    /// best-effort 兼容：新格式（当前生产）不走此路径。
    static func extractContractNo(fromRowText row: String) -> String? {
        var candidates: [String] = []
        for segRaw in row.components(separatedBy: "|") {
            let seg = segRaw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !seg.isEmpty, !seg.contains(":") else { continue }
            if containsCJK(seg) { continue }                                    // 名称/状态（已成交）
            if seg.contains(where: { $0.isASCII && $0.isLetter && $0.isLowercase }) { continue }  // 耗时123ms
            let digits = seg.filter { $0.isNumber }.count
            guard seg.count >= 6, digits >= 5 else { continue }
            if seg.allSatisfy({ $0.isNumber }), seg.count >= 12 { continue }     // 时间戳
            if isSecurityCode(seg) { continue }                                  // A4（复审）：6 位证券代码不是合同号
            if isDateLikeToken(seg) { continue }                                // A4：yyyyMMdd / yyyy-MM-dd 日期 token
            candidates.append(seg)
        }
        return candidates.last
    }

    /// A4（复审）：证券代码本身不是合同号——6 位纯数字（A 股 000000~999999）。
    /// 用于「新增委托:直达分支」排除「新增委托:600000」这类伪合同号。
    static func isSecurityCode(_ s: String) -> Bool {
        s.count == 6 && s.allSatisfy({ $0.isNumber })
    }

    /// 判断 token 是否为日期/时间戳形态（A4：8 位 yyyyMMdd 及完整日期时间形态都要排除，
    /// 否则日期在合同号之后时 candidates.last 会错取日期）。字符串形态判断，无 Foundation 依赖。
    static func isDateLikeToken(_ s: String) -> Bool {
        let d = s.filter { $0.isNumber }
        guard d.count >= 8 else { return false }
        // 纯 8 位 yyyyMMdd：年月日在合理范围
        if d.count == 8, s.allSatisfy({ $0.isNumber }),
           let y = Int(String(d.prefix(4))), let m = Int(String(d.dropFirst(4).prefix(2))),
           let day = Int(String(d.suffix(2))), (1990...2100).contains(y), (1...12).contains(m), (1...31).contains(day) {
            return true
        }
        // ≥12 位纯数字：yyyyMMddHHmm / yyyyMMddHHmmss 时间戳
        if d.count >= 12, s.allSatisfy({ $0.isNumber }) { return true }
        // 含日期分隔符的形态：2026-12-13 / 2026/12/13 10:15 / 20261213 10:15 等
        if s.contains("-") || s.contains("/") || s.contains(":") {
            let digits = d.count
            if digits >= 8 { return true }
        }
        return false
    }

    /// P0-A2（复审 P3）：成交数量单元格显式解析为 Int?——只有字面值确为整数（含 0）才返回
    /// `.some(n)`；空、`--`、`—`、非数字、带杂字符一律 nil（无法确认 → 人工核对）。
    /// 关键：保留 `.some(0)` 与 `nil` 的区别，绝不用 `n > 0` 把两者混为一谈。
    static func parseFilledQty(_ raw: String?) -> Int? {
        guard let raw = raw else { return nil }
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, s.allSatisfy({ $0.isNumber }), let n = Int(s), n >= 0 else { return nil }
        return n
    }

    /// P0-A2（复审 P3）：按表头行定位「成交数量」列索引，供生产 AX 行按列取单元格；
    /// 找不到返回 nil（调用方回退到行内标签定位，或直接人工核对）。
    static func filledQtyColumnIndex(headerRow: String?) -> Int? {
        guard let h = headerRow else { return nil }
        let segs = h.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        return segs.firstIndex { $0.contains("成交数量") || $0.contains("成交量") }
    }

    /// 行内标签兜底定位（旧格式 "成交数量|0" / "成交数量:0"），仅在无生产表头列索引时用。
    /// A2（p4fix）：不再从标签串里 filter $0.isNumber 抠数字——`成交数量:--0`/`成交数量:abc0`
    /// 会被抠成 0 误判 failed。同单元格只取明确分隔符后的【完整值】交 parseFilledQty（严格），
    /// 任何杂字符一律 nil → needsReview；只有严格字面 0 才 failed。
    private static func filledQtyFromInlineLabel(_ segs: [String]) -> Int? {
        for (i, seg) in segs.enumerated() {
            guard seg.contains("成交数量") || seg.contains("成交量") || seg.contains("已成") else { continue }
            // 同单元格 "成交数量:0" → 取冒号后完整值，parseFilledQty 严格校验（非纯整数 → nil）
            if let colon = seg.firstIndex(of: ":") {
                let value = String(seg[seg.index(after: colon)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                return parseFilledQty(value)
            }
            // 标签单独成段 → 值在下一个单元格（"成交数量" | "0"）
            if i + 1 < segs.count, let n = parseFilledQty(segs[i + 1]) { return n }
            return nil
        }
        return nil
    }

    /// P0-A2（复审 P3）：委托表终态行 × 成交数量联合判定。
    /// - `filledQtyIndex`：由生产 AX 表头定位的成交数量列索引；提供时按列索引取单元格，
    ///   不依赖行内自带「成交数量」标签（真实 AX 行通常只有单元格值）。
    /// - 精确终态词，排除「撤单已报/已报待撤/待撤」等在途状态（泛化「撤单」已去掉）。
    /// - 只有 `parseFilledQty` 确认字面 0（`.some(0)`）且终态为废单/无效/已拒绝/已撤销 → `.failed`；
    ///   `.some(>0)` / `nil`（空/--/非数字/缺列）→ `.needsReview`（禁止提示可安全重试）。
    static func terminalClassify(row: String, orderedQty: Int, filledQtyIndex: Int? = nil) -> TradeTerminalClass {
        let segs = row.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        // 在途状态优先排除：含这些词一律非终态（即使同时含「撤销」等字样）
        let inFlight = ["撤单已报", "已报待撤", "待撤", "撤单中"]
        if inFlight.contains(where: { row.contains($0) }) { return .none }
        // 任何部分成交迹象（含部撤）→ 人工核对，绝不 retryable
        if row.contains("部成") || row.contains("部分成交") || row.contains("部撤") { return .needsReview }
        // 精确终态（零成交才可能 failed）；泛化「撤单」已去掉
        let terminals = ["废单", "已拒绝", "无效", "已撤销"]
        guard terminals.contains(where: { row.contains($0) }) else { return .none }
        // 终态 × 成交数量：按生产表头列索引取单元格，无索引回退行内标签
        let parsed: Int?
        if let idx = filledQtyIndex, segs.indices.contains(idx) {
            parsed = Self.parseFilledQty(segs[idx])
        } else {
            parsed = Self.filledQtyFromInlineLabel(segs)
        }
        guard let q = parsed else { return .needsReview }   // 空/--/非数字/缺列 → 无法确认
        return q == 0 ? .failed : .needsReview
    }

    static func containsCJK(_ s: String) -> Bool {
        s.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) || (0x3400...0x4DBF).contains($0.value) }
    }

    /// 只从已识别委托表「合同编号」列取值；缺列/错位时保留未知，不猜其他文本。
    static func contractNo(fromEntrustRow row: String, header: String, exclude code: String) -> String? {
        let headers = header.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard let index = headers.firstIndex(where: { $0 == "合同编号" }) else { return nil }
        let cells = row.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard cells.indices.contains(index) else { return nil }
        let value = cells[index]
        guard !value.isEmpty, value != code,
              (5...32).contains(value.count),
              value.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }),
              !isDateLikeToken(value), !isSecurityCode(value) else { return nil }
        return value
    }
}

// MARK: - 成交配对纯函数（P0-5）

enum FillPairing {

    /// 把一笔当日 order_success 与当日成交记录配对，一对一消费。
    /// 规则：
    /// - 只对当日（rec.date == today）的 order_success 配对；跨日不配
    /// - 配对键 = 证券代码 + 方向 + 数量 + 30 秒内时间邻近；名称仅作校验
    /// - 合同号精确命中优先；候选不唯一时拒绝配对
    /// - 一对一消费：已认领的成交行不能再被第二笔委托认领
    /// 返回命中的成交（未命中返回 nil，由调用方留空不回填）。
    struct Match { let index: Int?; let reason: String? }
    static func match(recDate: String, today: String, event: String, code: String,
                      name: String, direction: String, qty: Int, orderTime: String, contract: String,
                      fills: [(index: Int, code: String, name: String, side: String, qty: Int, time: String, contract: String)],
                      consumed: inout Set<Int>, windowSeconds: Int = 30) -> Match {
        // 只对当日 order_success 配对：跨日不配、unknown/fail 不配（调用方已过滤 event，这里再兜底）
        guard event == "order_success", recDate == today else { return Match(index: nil, reason: "非当日成功委托") }
        guard let orderSec = secondsOfDay(orderTime), !code.isEmpty else {
            return Match(index: nil, reason: "未匹配：委托代码/时间缺失")
        }
        let candidates = fills.filter { cand in
            !consumed.contains(cand.index)
                && cand.code == code
                && cand.side == direction
                && cand.qty == qty
                && (name.isEmpty || cand.name.isEmpty || cand.name == name)
                && secondsOfDay(cand.time).map { abs($0 - orderSec) <= windowSeconds } == true
        }
        guard !candidates.isEmpty else { return Match(index: nil, reason: "未匹配：代码/方向/数量/名称/时间窗口无候选") }
        let exact = contract.isEmpty ? [] : candidates.filter { $0.contract == contract }
        if exact.count == 1 {
            let hit = exact[0]
            consumed.insert(hit.index)
            return Match(index: hit.index, reason: nil)
        }
        if exact.count > 1 { return Match(index: nil, reason: "未匹配：合同号对应多笔候选") }
        guard candidates.count == 1 else { return Match(index: nil, reason: "未匹配：时间窗口内多笔同条件成交，避免误配") }
        consumed.insert(candidates[0].index)
        return Match(index: candidates[0].index, reason: nil)
    }

    private static func secondsOfDay(_ value: String) -> Int? {
        let parts = value.split(separator: ":")
        guard parts.count >= 2, let h = Int(parts[0]), let m = Int(parts[1]), (0...23).contains(h), (0...59).contains(m) else { return nil }
        let secondPart = parts.count > 2 ? String(parts[2].prefix(2)) : "0"
        guard let s = Int(secondPart), (0...59).contains(s) else { return nil }
        return h * 3600 + m * 60 + s
    }
}

// MARK: - 同花顺交易页导航与提交前失败分类（2026-12-14 盘中实测：不在交易页 → 未提交却判 unknown 锁死）
// 纯逻辑，无 AX 依赖：AX 层只负责收集「观察到什么」，这里决定「该不该点、点了算不算成功、失败算 failed 还是 unknown」。

/// 提交前失败的判定结果：一律 failed（能证明还没按下「确定买入/卖出」），绝不上 unknown 锁。
enum OrderVerdict: String {
    case failed, unknown
}

/// 提交前失败的类别。文案与审计 event 集中在这里，避免各处写法不一致导致再次误判 unknown。
enum PreSubmitFailure: String {
    case navNoEntry          // 窗口内找不到顶层「交易」入口
    case navAmbiguous        // 同名候选多个，无法区分，不许乱点
    case navClickFailed      // AX 点击「交易」失败
    case navTimeout          // 点了但交易面板没出来
    case loginRequired       // 出现登录/密码/验证码界面
    case panelFields         // 读不到代码/价格/数量输入框
    case entrustTable        // 定位不到当日委托表
    case nameMismatch        // 代码框回读的股票名称不一致
    case fillMismatch        // 价格/数量写入后回读不一致
    case directionPage       // 买入/卖出方向页切不过去

    /// 提交前失败：永远是 failed，调用方不得据此上锁。
    var verdict: OrderVerdict { .failed }

    /// 审计 event：提交前失败用 order_reject，和按下后的 order_unknown 明确区分。
    var auditEvent: String { "order_reject" }

    var message: String {
        switch self {
        case .navNoEntry:
            return "同花顺窗口里找不到「交易」入口，已停止（未提交）；请手动切到交易页后重试"
        case .navAmbiguous:
            return "同花顺里「交易」候选不止一个，无法确认该点哪个，已停止（未提交）；请手动切到交易页后重试"
        case .navClickFailed:
            return "点击同花顺「交易」入口失败，已停止（未提交）；请手动切到交易页后重试"
        case .navTimeout:
            return "已点同花顺「交易」但交易面板没出来，已停止（未提交）；请手动切到交易页后重试"
        case .loginRequired:
            return "同花顺停在登录/密码/验证码界面，已停止（未提交）；请先手动登录同花顺后重试"
        case .panelFields:
            return "读不到交易面板的代码/价格/数量输入框，已停止（未提交）；请把同花顺切回标准交易布局后重试"
        case .entrustTable:
            return "找不到当日委托表（已尝试点交易页「委托」页签），已停止（未提交）"
        case .nameMismatch:
            return "股票名称与信号不一致，已停止（未提交）"
        case .fillMismatch:
            return "价格/数量写入后回读不一致，已清空并停止（未提交）"
        case .directionPage:
            return "买入/卖出方向页切换失败，已停止（未提交）"
        }
    }
}

/// 交易面板判定与导航决策。
enum ThsTradeNav {
    /// 顶层导航入口的标题（精确匹配，不含「交易查询」「交易设置」之类）。
    static let entryTitle = "交易"
    /// 交易页下方「当日委托」所在页签的标题。
    static let entrustTabTitle = "委托"

    /// 允许被点击的角色：只有这些角色的同名元素才算导航候选。
    static let pressableRoles: Set<String> = ["AXButton", "AXRadioButton", "AXTab", "AXMenuItem", "AXLink"]

    /// 登录/验证界面特征词。出现任一即视为「需要用户先登录」，绝不去点、绝不填。
    static let loginMarkers = ["登录", "密码", "验证码", "请输入账号", "输入密码", "账户登录"]

    /// 交易面板特征：≥2 项命中才算「在交易页」（单项可能被其他页面偶发命中）。
    static func isTradingPanel(hasSubmitOrDirectionButton: Bool, hasOppositeButton: Bool,
                               fieldCount: Int, entrustTableFound: Bool) -> Bool {
        var hits = 0
        if hasSubmitOrDirectionButton || hasOppositeButton { hits += 1 }
        if fieldCount >= 3 { hits += 1 }
        if entrustTableFound { hits += 1 }
        return hits >= 2
    }

    /// 是否出现登录界面特征。
    static func looksLikeLogin(staticTexts: [String]) -> Bool {
        staticTexts.contains { text in
            loginMarkers.contains { text.contains($0) }
        }
    }

    /// 标题精确等于「交易」且角色可点击的元素才算候选。
    static func isPressableEntry(role: String, title: String) -> Bool {
        pressableRoles.contains(role) && title.trimmingCharacters(in: .whitespacesAndNewlines) == entryTitle
    }

    /// 导航决策：已在面板 → 什么都不做；否则按候选数量决定点哪一个。
    /// 候选多义时**不点**（点错会进别的页面，比停下来更糟）。
    /// 标题候选为空时才用左侧边栏判据（`sidebarTradeIndex` 来自 `sidebarTradeIndex(items:windowOriginX:)`）。
    static func decideNavigation(onPanel: Bool, loginVisible: Bool,
                                 candidates: [(role: String, title: String)],
                                 sidebarTradeIndex: Int? = nil) -> ThsNavDecision {
        if onPanel { return .alreadyOnPanel }
        if loginVisible { return .loginRequired }
        let usable = candidates.filter { isPressableEntry(role: $0.role, title: $0.title) }
        if usable.count > 1 { return .ambiguousCandidates(usable.map { $0.role }) }
        if usable.count == 1 { return .clickEntry }
        if let i = sidebarTradeIndex { return .clickSidebarEntry(index: i) }
        return .noEntryFound
    }

    // MARK: - 左侧边栏「交易」入口（2026-12-14 盘中实测：边栏图标 AX 属性全无文字）
    //
    // 同花顺 Mac 左侧边栏 9 个图标全是 AXButton、AXTitle 一律「按钮」、AXDescription/AXHelp 为 nil、
    // 没有 AXIdentifier，位置 x≈-1（相对窗口左缘）56x56、y 从 125 起每 54 一点：
    // 自选/个股/行情/全球/期货/**交易**/选股/发现/决策 → 「交易」是自上而下第 6 个。
    // 因此只能「位置判据」定位；若同花顺哪天补上可访问性文字，自动优先走标题匹配。

    /// 「交易」在左侧边栏里自上而下的序号（1-based）。
    static let sidebarTradeOrdinal = 6
    /// 至少要看到这么多个边栏按钮才敢按序号取，防止布局大改后点错。
    static let sidebarMinCount = 6
    /// 相对窗口左缘的最大 x 偏移（边栏宽 54pt，留一点容差）。
    static let sidebarMaxOffsetX = 70.0
    /// 边栏图标的边长范围（实测 56x56）。
    static let sidebarMinSide = 30.0
    static let sidebarMaxSide = 90.0

    /// 一个候选元素的位置与文字信息（AX 采样结果，纯数据，便于测试）。
    struct SidebarItem {
        var role: String
        var title: String
        var description: String
        var help: String
        var x: Double
        var y: Double
        var width: Double
        var height: Double
    }

    /// 从窗口内全部元素里挑出左侧边栏「交易」按钮的下标。
    /// 规则：先看边栏区域里有没有文字含「交易」的（有且唯一才用，多个即多义停手）；
    /// 完全没有文字信息时退回位置判据——按 y 自上而下第 `sidebarTradeOrdinal` 个。
    static func sidebarTradeIndex(items: [SidebarItem], windowOriginX: Double) -> ThsSidebarPick {
        var inBand: [Int] = []
        for (i, it) in items.enumerated() {
            guard pressableRoles.contains(it.role) else { continue }
            let dx = it.x - windowOriginX
            guard dx >= -12, dx <= sidebarMaxOffsetX else { continue }
            guard it.width >= sidebarMinSide, it.width <= sidebarMaxSide,
                  it.height >= sidebarMinSide, it.height <= sidebarMaxSide else { continue }
            inBand.append(i)
        }
        guard !inBand.isEmpty else { return .none }
        let named = inBand.filter { i in
            let it = items[i]
            return (it.title + it.description + it.help).contains(entryTitle)
        }
        if named.count > 1 { return .ambiguous(count: named.count) }
        if named.count == 1 { return .unique(index: named[0], reason: "边栏文字含「交易」") }
        let ordered = inBand.sorted { items[$0].y < items[$1].y }
        guard ordered.count >= sidebarMinCount else { return .none }
        return .unique(index: ordered[sidebarTradeOrdinal - 1],
                       reason: "边栏第\(sidebarTradeOrdinal)项（自选/个股/行情/全球/期货/交易…）")
    }

    // MARK: - 交易页内的「委托」页签（2026-12-14 14:49：点进交易页后卡在「定位不到当日委托表」）

    /// 交易页下方页签区（持仓/委托/成交/资金明细）相对窗口的位置带。
    /// 实测（窗口 origin (0,34)、1512x949）：四个页签 y=374（相对 340），x=268/334/400/466。
    static let entrustTabMinOffsetX = 150.0
    static let entrustTabMaxOffsetX = 900.0
    static let entrustTabMinOffsetY = 280.0
    static let entrustTabMaxOffsetY = 430.0

    /// 从窗口内全部元素里挑出「委托」页签按钮的下标。
    /// 页签是带文字的 AXButton，但必须同时满足位置带，否则窗口别处同名的「委托」会被误点；
    /// 命中多个（无法区分）就停手，不猜。
    static func entrustTabPick(items: [SidebarItem], windowOriginX: Double, windowOriginY: Double) -> ThsEntrustTabPick {
        var hits: [Int] = []
        for (i, it) in items.enumerated() {
            guard pressableRoles.contains(it.role) else { continue }
            let dx = it.x - windowOriginX
            let dy = it.y - windowOriginY
            guard dx >= entrustTabMinOffsetX, dx <= entrustTabMaxOffsetX,
                  dy >= entrustTabMinOffsetY, dy <= entrustTabMaxOffsetY else { continue }
            let texts = [it.title, it.description, it.help].map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard texts.contains(entrustTabTitle) else { continue }
            hits.append(i)
        }
        if hits.isEmpty { return .none }
        if hits.count > 1 { return .ambiguous(count: hits.count) }
        return .unique(index: hits[0], reason: "交易页「委托」页签")
    }

    /// 同花顺可能同时挂着提示/气泡等小窗口，`AXWindows.first` 未必是主窗口。
    /// 取面积最大的那个；为空返回 nil。
    static func largestWindowIndex(areas: [Double]) -> Int? {
        guard !areas.isEmpty else { return nil }
        var best = 0
        for (i, a) in areas.enumerated() where a > areas[best] { best = i }
        return best
    }

    // MARK: - 当日委托表的表头（不是 AXRow 文本，而是表内一排 AXSortButton）

    /// 实测列名（2026-12-14，交易页「委托」页签）：
    /// 委托日期|委托时间|证券代码|证券名称|操作|备注|委托数量|撤销数量|委托价格|成交价格|合同编号|申报编号|委托属性
    static let entrustHeaderTitles = ["委托日期", "委托时间", "证券代码", "证券名称", "操作", "备注",
                                      "委托数量", "撤销数量", "委托价格", "成交价格", "合同编号",
                                      "申报编号", "委托属性"]

    /// 只凭表头列名认「当日委托」表：合同编号 + 委托数量 + 操作 必须同时在，且至少 6 列对得上。
    /// 持仓表/五档表没有这三个列名，不会被误认。
    static func isEntrustTableHeaders(_ titles: [String]) -> Bool {
        let set = Set(titles)
        guard set.contains("合同编号"), set.contains("委托数量"), set.contains("操作") else { return false }
        return entrustHeaderTitles.filter { set.contains($0) }.count >= 6
    }

}

/// 「委托」页签的定位结果。
enum ThsEntrustTabPick: Equatable {
    case none
    case unique(index: Int, reason: String)
    case ambiguous(count: Int)

    var index: Int? {
        if case .unique(let i, _) = self { return i }
        return nil
    }

    var reason: String {
        if case .unique(_, let r) = self { return r }
        return ""
    }
}

/// 左侧边栏「交易」入口的定位结果。
enum ThsSidebarPick: Equatable {
    case none
    case unique(index: Int, reason: String)
    case ambiguous(count: Int)

    var index: Int? {
        if case .unique(let i, _) = self { return i }
        return nil
    }

    var reason: String {
        if case .unique(_, let r) = self { return r }
        return ""
    }
}

/// 导航决策结果。
enum ThsNavDecision: Equatable {
    case alreadyOnPanel
    case clickEntry
    /// 点左侧边栏第 index 个按钮（边栏无文字，只能按位置）。
    case clickSidebarEntry(index: Int)
    case loginRequired
    case noEntryFound
    case ambiguousCandidates([String])

    /// 是否需要在点之前停手（不用点、也不能继续下单）。
    var isBlocking: Bool {
        switch self {
        case .alreadyOnPanel, .clickEntry, .clickSidebarEntry: return false
        case .loginRequired, .noEntryFound, .ambiguousCandidates: return true
        }
    }
}

/// 按下提交之后的分类：只允许「确认零成交的废单」落到 failed，其余一律 unknown 锁定。
/// 单独抽出来是为了让测试能锁住这条不变式（本单只改按下之前，按下之后语义不许动）。
enum PostSubmitVerdict {
    /// 按下之后：只有「AX 点击成功 + 无警告弹窗 + 委托表确认零成交废单」才允许 failed（可重试）；
    /// 其余（含定位不到委托表、部成部撤、弹窗异常）一律 unknown 锁定。
    static func decide(axPressSucceeded: Bool, warningSheetAppeared: Bool,
                       confirmedZeroFillReject: Bool) -> OrderVerdict {
        guard axPressSucceeded, !warningSheetAppeared, confirmedZeroFillReject else { return .unknown }
        return .failed
    }
}


/// 2026-12-14 14:29 用户亲定：**完全取消 unknown 保护锁与同参数幂等拦截，买卖永远可点**。
/// 集中新口径给测试锁死：unknown 只写日志 + 状态文案；无持久化锁、无启动恢复、无 30 秒幂等窗；
/// 唯一保留的是「执行中」那几秒的防并发，执行结束立即放行。
enum TradeLockPolicy {
    /// 旧版遗留的锁定 UserDefaults 键（新口径下没有任何锁定，启动一律清掉，防旧锁复活）
    static let legacyLockKeys = ["tradeNeedsReview", "tradeNeedsReviewAt"]

    /// 启动是否恢复锁定：永远 false —— 重启不得恢复任何锁定
    static func shouldRestoreLockOnLaunch(legacyKeyPresent: Bool) -> Bool { false }

    /// 启动要清理的旧键：只清白名单里的遗留键，别动别的偏好设置
    static func legacyKeysToPurge(presentKeys: [String]) -> [String] {
        presentKeys.filter { legacyLockKeys.contains($0) }
    }

    /// unknown 是否上锁/灰按钮：永远 false —— 只记审计日志 + 一行提示
    static func unknownLocksTrading(previousResultUnknown: Bool) -> Bool { false }

    /// 买卖按钮是否可点：只受总开关/执行中/成交读取/配置损坏影响，与上一笔结果（含 unknown）无关
    static func buttonsEnabled(tradingEnabled: Bool, executing: Bool, fillReading: Bool,
                               configBroken: Bool, previousResultUnknown: Bool) -> Bool {
        tradingEnabled && !executing && !fillReading && !configBroken
    }

    /// 同代码/方向/数量能否立即重下：永远 true —— 30 秒幂等窗已取消
    static func allowsImmediateRepeat(lastResultUnknown: Bool) -> Bool { true }

    /// 执行中第二击是否忽略：唯一保留的防并发，结束立即放行（不许延长到执行结束之后）
    static func blocksOtherActions(executing: Bool) -> Bool { executing }

    /// 一笔结束后 UI 的「执行中」标志：无论成功/失败/unknown 都必须清掉
    static func executingAfterFinish(resultUnknown: Bool) -> Bool { false }
}

/// 语义锚点：下单面板标签（代码/价格/数量）与同行右侧紧邻输入框的配对（纯逻辑，可单测）。
/// 不再依赖绝对坐标：同花顺切布局 / 折叠账户区 / 拖动缩放窗口后，只要标签与输入框仍在同一行，
/// 就能配对；配不齐 3 个标签一律返回空（fail-closed，不猜输入框）。
enum PanelFieldAnchor {
    static let labels = ["代码", "价格", "数量"]
    /// 输入框相对标签的 x 容差：标签右侧 0~200px（允许极小负偏差，防字体对齐误差）
    static let minDx = -2.0
    static let maxDx = 200.0
    /// 必须同行：|dy| < 12px（实测 1~4px）
    static let maxDy = 12.0

    /// 标签文字精确匹配（去首尾空白）；静态文本与按钮文案都走这里。
    static func labelKey(_ text: String) -> String? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return labels.contains(t) ? t : nil
    }

    /// 为每个标签挑选同行右侧最近的输入框（按 |dy|、dx 从小到大贪心一对一分配）。
    /// 同名标签配到多个不同输入框 = 多义停手；三个标签缺任一 = 返回空（fail-closed）。
    static func match(labels: [(text: String, x: Double, y: Double)],
                      fields: [(x: Double, y: Double)]) -> [String: Int] {
        struct Pair { let li: Int; let fi: Int; let dy: Double; let dx: Double }
        var pairs: [Pair] = []
        for (li, l) in labels.enumerated() {
            guard self.labels.contains(l.text) else { continue }
            for (fi, f) in fields.enumerated() {
                let dy = abs(f.y - l.y)
                let dx = f.x - l.x
                guard dy < maxDy, dx >= minDx, dx <= maxDx else { continue }
                pairs.append(Pair(li: li, fi: fi, dy: dy, dx: dx))
            }
        }
        pairs.sort { ($0.dy, $0.dx) < ($1.dy, $1.dx) }
        var usedLabel = Set<Int>(), usedField = Set<Int>()
        var out: [String: Int] = [:]
        var counts: [String: Int] = [:]
        for p in pairs {
            if usedLabel.contains(p.li) || usedField.contains(p.fi) { continue }
            usedLabel.insert(p.li)
            usedField.insert(p.fi)
            let key = labels[p.li].text
            out[key] = p.fi
            counts[key, default: 0] += 1
        }
        if counts.values.contains(where: { $0 > 1 }) { return [:] }
        guard self.labels.allSatisfy({ out[$0] != nil }) else { return [:] }
        return out
    }
}

/// 五档盘口行内方向标签：「卖」/「买」精确匹配（不再靠 scrollAreas 序号认盘口）。
enum BookSideAnchor {
    static let sides = ["卖", "买"]

    static func sideLabel(_ text: String) -> String? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return sides.contains(t) ? t : nil
    }
}

/// 五档盘口档位选择（纯函数）：按价格定档，不依赖同花顺盘口行的 y 顺序。
/// 同花顺盘口布局：卖盘 5 行从上到下 = 卖5→卖1，买盘 5 行从上到下 = 买1→买5。
/// - 卖盘（side="卖"）：价格升序（卖1 最低）取第 level 个
/// - 买盘（side="买"）：价格降序（买1 最高）取第 level 个
/// - 价格解析不出（休市 "- -"）时退化为原 y 顺序，卖盘反向（count - level）
/// - 重复价（涨跌停/一字板）按原 y 顺序稳定排序
enum BookLevelPicker {
    /// 输入是「按 y 从上到下」的按钮价格（nil = title 解析不出）；
    /// 返回应点按钮在该数组中的下标；level 越界返回 nil。
    static func pickIndex(prices: [Double?], side: String, level: Int) -> Int? {
        let count = prices.count
        guard level >= 1, level <= count else { return nil }
        let valid = prices.compactMap { $0 }
        guard valid.count == count, valid.allSatisfy({ $0 > 0 }) else {
            // 退化：原 y 顺序，卖盘反向
            return side == "卖" ? count - level : level - 1
        }
        var idx = Array(0..<count)
        if side == "卖" {
            idx.sort { a, b in
                let pa = prices[a]!, pb = prices[b]!
                return pa != pb ? pa < pb : a < b
            }
        } else {
            idx.sort { a, b in
                let pa = prices[a]!, pb = prices[b]!
                return pa != pb ? pa > pb : a < b
            }
        }
        return idx[level - 1]
    }

    /// 按档位顺序返回有效价格：卖盘 卖1→卖5（升序），买盘 买1→买5（降序）。
    /// 与腾讯五档顺序一致；解析不出的按钮直接剔除。
    static func ordered(prices: [Double?], side: String) -> [Double] {
        let valid: [(idx: Int, price: Double)] = prices.enumerated().compactMap { i, p in
            guard let v = p, v > 0 else { return nil }
            return (i, v)
        }
        let sorted: [(idx: Int, price: Double)]
        if side == "卖" {
            sorted = valid.sorted { $0.price != $1.price ? $0.price < $1.price : $0.idx < $1.idx }
        } else {
            sorted = valid.sorted { $0.price != $1.price ? $0.price > $1.price : $0.idx < $1.idx }
        }
        return sorted.map { $0.price }
    }
}

/// 分时图下方买卖条的档位取价（纯函数，便于测试）。
/// 收盘后/冷门股腾讯五档常常只剩买一卖一，其余为 0；按固定档位直接取会得到 0，
/// 买卖按钮就永远灰着。规则：所选档位有价就用它，没有就向两侧找最近的可用档。
enum TradeBarPrice {
    /// 返回（价格, 实际使用的档位 1...5）；全部为 0 时返回 (0, 所选档位)
    static func pick(levels: [Double], level: Int) -> (price: Double, usedLevel: Int) {
        guard !levels.isEmpty else { return (0, max(1, min(5, level))) }
        let l = max(1, min(levels.count, level))
        if levels[l - 1] > 0 { return (levels[l - 1], l) }
        var d = 1
        while d < levels.count {
            let lo = l - d, hi = l + d
            if hi <= levels.count, levels[hi - 1] > 0 { return (levels[hi - 1], hi) }
            if lo >= 1, levels[lo - 1] > 0 { return (levels[lo - 1], lo) }
            d += 1
        }
        return (0, l)
    }
}
