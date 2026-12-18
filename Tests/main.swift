import Foundation

// 纯逻辑单测：数量解析 + 同花顺右上角（名称+代码）配对 + 五档取价 + 风控
// 样本取自 2026-12-15 只读 AX 实测（见任务单结果区）
var fails = 0
func check(_ cond: Bool, _ name: String) {
    if cond { print("PASS \(name)") } else { print("FAIL \(name)"); fails += 1 }
}

// --- QtyParser（v2：预设是唯一数量来源，无手动框）---
check(QtyParser.effective(selectedPreset: nil) == nil, "未选预设 → nil（拒绝）")
check(QtyParser.effective(selectedPreset: 2000) == 2000, "选中 2000 → 2000")
check(QtyParser.effective(selectedPreset: 0) == nil, "非法预设 0 → nil")
check(QtyParser.effective(selectedPreset: 150) == nil, "非 100 整数倍 → nil")
check(QtyParser.validPreset(100) && QtyParser.validPreset(2000), "合法预设")
check(!QtyParser.validPreset(150) && !QtyParser.validPreset(0) && !QtyParser.validPreset(-100), "非法预设")

// --- CurrentStockParser.corner（右上角，窗口相对坐标）---
typealias T = CurrentStockParser.Text
let W = 1512.0, H = 949.0

// 个股分时页实测（origin=(0,33)）：右上角 歌尔股份 (1178,40) + 002241 (1267,43)
let stockPage: [T] = [
    T(text: "分时", x: 345, y: 37), T(text: "日K", x: 405, y: 37), T(text: "同花顺F10", x: 851, y: 37),
    T(text: "歌尔股份", x: 1178, y: 40), T(text: "002241", x: 1267, y: 43),
    T(text: "21.75↑ +0.42 +1.97%", x: 1178, y: 70),
    // 左侧自选列表（高亮行）在区域外，不得被选中
    T(text: "贵州茅台", x: 60, y: 333), T(text: "600519", x: 60, y: 355),
    T(text: "上证指数", x: 60, y: 649), T(text: "399001", x: 60, y: 671),
]
let c1 = CurrentStockParser.corner(from: stockPage, width: W, height: H)
check(c1?.name == "歌尔股份" && c1?.code == "002241", "右上角配对 = 歌尔股份 002241（got \(String(describing: c1))）")
check(CurrentStockParser.isAShareCode(c1?.code ?? ""), "6 位 A 股代码")

// 区域外（窗口中部）的名称+代码不认
let mid: [T] = [T(text: "贵州茅台", x: 300, y: 40), T(text: "600519", x: 389, y: 43)]
check(CurrentStockParser.corner(from: mid, width: W, height: H) == nil, "区域外（x<55%）不配对")

// 区域下沿之外（y>30%）不认
let lower: [T] = [T(text: "贵州茅台", x: 1178, y: 400), T(text: "600519", x: 1267, y: 403)]
check(CurrentStockParser.corner(from: lower, width: W, height: H) == nil, "区域外（y>30%）不配对")

// 首页指数（页眉不可靠；右上角是 SPX 非 6 位数字 + 名称含指数）
let homePage: [T] = [
    T(text: "标准普尔500指数", x: 921, y: 40), T(text: "SPX", x: 1089, y: 43),
    T(text: "上证指数", x: 1178, y: 40), T(text: "000001", x: 1267, y: 43),
]
check(CurrentStockParser.corner(from: homePage, width: W, height: H) == nil, "指数页 → nil（非 6 位 / 名称含指数）")

// 交易页：没有任何 6 位代码 → nil（绝不猜股）
let tradePage: [T] = [
    T(text: "买入", x: 300, y: 180), T(text: "价格", x: 300, y: 210), T(text: "数量", x: 300, y: 240),
    T(text: "尚未开立股票账户", x: 600, y: 400),
]
check(CurrentStockParser.corner(from: tradePage, width: W, height: H) == nil, "交易页 → nil")
check(CurrentStockParser.corner(from: [], width: W, height: H) == nil, "空 → nil")

// 代码在左、名称在右 → 不配对
let codeLeft: [T] = [T(text: "600519", x: 1178, y: 40), T(text: "贵州茅台", x: 1267, y: 40)]
check(CurrentStockParser.corner(from: codeLeft, width: W, height: H) == nil, "代码在左名称在右不配对")

// Δy >= 10 → 不配对
let dyFar: [T] = [T(text: "贵州茅台", x: 1178, y: 40), T(text: "600519", x: 1267, y: 51)]
check(CurrentStockParser.corner(from: dyFar, width: W, height: H) == nil, "Δy>=10 不配对")

// 水平间距 > 200 → 不配对
let far: [T] = [T(text: "贵州茅台", x: 1000, y: 40), T(text: "600519", x: 1267, y: 43)]
check(CurrentStockParser.corner(from: far, width: W, height: H) == nil, "水平间距过大不配对")

// 名称超过 16 字 / 无中文 / 含空格标点 → 不认（v3 放宽：允许中文+数字+字母，覆盖 ETF/LOF）
let tooLong: [T] = [T(text: "超长期特别国债地方政府债券证券投资基金", x: 1178, y: 40), T(text: "600519", x: 1420, y: 43)]
check(CurrentStockParser.corner(from: tooLong, width: W, height: H) == nil, "名称 >16 字不认")
let pureAlnum: [T] = [T(text: "ETF50", x: 1178, y: 40), T(text: "600519", x: 1267, y: 43)]
check(CurrentStockParser.corner(from: pureAlnum, width: W, height: H) == nil, "无中文（纯字母数字）不认")
let pureDigits: [T] = [T(text: "513050", x: 1178, y: 40), T(text: "600519", x: 1267, y: 43)]
check(CurrentStockParser.corner(from: pureDigits, width: W, height: H) == nil, "纯数字不认作名称")
let newsTitle: [T] = [T(text: "央行宣布降息，市场反应积极", x: 1178, y: 40), T(text: "600519", x: 1350, y: 43)]
check(CurrentStockParser.corner(from: newsTitle, width: W, height: H) == nil, "含标点的资讯标题不认")
check(CurrentStockParser.corner(from: [
    T(text: "标准普尔500指数 SPX", x: 1178, y: 40), T(text: "600519", x: 1400, y: 43),
], width: W, height: H) == nil, "「标准普尔500指数 SPX」仍判 nil")
check(CurrentStockParser.corner(from: [
    T(text: "标准普尔500指数", x: 1178, y: 40), T(text: "600519", x: 1350, y: 43),
], width: W, height: H) == nil, "含「指数」的名称仍判 nil")
check(CurrentStockParser.isStockName("ST摘帽"), "ST 前缀 A 股名称允许")

// --- v3：ETF / LOF 名称配对（实测同花顺自选右上角 d6 AXStaticText，代码仍为 6 位数字）---
let etfCases: [(String, String)] = [
    ("科创50ETF华夏", "588000"),
    ("创业板50ETF景顺", "159682"),
    ("科创50ETF广发", "588060"),
    ("中概互联网ETF易方达", "513050"),
    ("港股通汽车ETF广发", "159326"),
    ("恒生科技ETF华夏", "513180"),
    ("中韩半导体ETF华泰柏瑞", "513310"),
    ("港股通互联网ETF富国", "159792"),
]
for (name, code) in etfCases {
    let ts: [T] = [T(text: name, x: 1178, y: 40), T(text: code, x: 1310, y: 43)]
    let got = CurrentStockParser.corner(from: ts, width: W, height: H)
    check(got?.name == name && got?.code == code, "ETF 配对 \(name) \(code)（got \(String(describing: got))）")
}
// ETF 名称过长（代码距名称 >200pt）仍不配对
let etfFar: [T] = [T(text: "中概互联网ETF易方达", x: 1100, y: 40), T(text: "513050", x: 1320, y: 43)]
check(CurrentStockParser.corner(from: etfFar, width: W, height: H) == nil, "ETF 名称与代码距离 >200pt 不配对")

// 右上角出现两组不同候选 → nil（不猜）
let two: [T] = [
    T(text: "歌尔股份", x: 1178, y: 40), T(text: "002241", x: 1267, y: 43),
    T(text: "贵州茅台", x: 1178, y: 80), T(text: "600519", x: 1267, y: 83),
]
check(CurrentStockParser.corner(from: two, width: W, height: H) == nil, "多候选 → nil（不猜）")

// --- TradeBarPrice.pick（UI 不显示价格，但下单链路仍用取价回退校验）---
let lv = [10.0, 10.1, 0.0, 0.0, 0.0]
check(TradeBarPrice.pick(levels: lv, level: 1).price == 10.0, "第1档有价")
check(TradeBarPrice.pick(levels: lv, level: 3).price == 10.1 && TradeBarPrice.pick(levels: lv, level: 3).usedLevel == 2, "第3档为0回退第2档")
check(TradeBarPrice.pick(levels: [0, 0, 0, 0, 0], level: 2).price == 0, "五档全 0 → 0")
check(TradeBarPrice.pick(levels: [], level: 2).price == 0, "空档位 → 0")

// --- TradeRiskGate（QuickOrder 精简口径：无金额上限）---
check(TradeRiskGate.check(price: 10, qty: 100_000).ok, "大额无上限（100万股 @10 通过）")
check(!TradeRiskGate.check(price: 10, qty: 150).ok, "非 100 整数倍拒绝")
check(!TradeRiskGate.check(price: 0, qty: 100).ok, "价格 0 拒绝")
check(!TradeRiskGate.check(price: 10, qty: 0).ok, "数量 0 拒绝")

// --- HotkeyHint（v5：只剩 ⌘⇧ 一组，窗口不显示，仅用于注册失败判定）---
check(HotkeyHint.build(buyCmd: true, sellCmd: true) == "⌘⇧B 买 · ⌘⇧S 卖", "两个都注册成功 → 非空")
check(HotkeyHint.build(buyCmd: true, sellCmd: false) == "⌘⇧B 买", "部分成功 → 只列成功的")
check(HotkeyHint.build(buyCmd: false, sellCmd: false) == "", "全失败 → 空串（AppDelegate 据此提示失败）")

// --- AuditRedact（v5：审计 detail 不许含股东账号/姓名）---
let sheetSample = "卖出委托 股东账号:A000000000 证券代码:601689 姓名:测试用户 资金账号：0000000000 身份证号:000000000000000000"
let redacted = AuditRedact.redact(sheetSample)
check(!redacted.contains("A000000000"), "脱敏：股东账号被替换")
check(!redacted.contains("0000000000"), "脱敏：资金账号被替换")
check(!redacted.contains("测试用户"), "脱敏：姓名被替换")
check(!redacted.contains("000000000000000000"), "脱敏：身份证号被替换")
check(redacted.contains("证券代码:601689") && redacted.contains("卖出委托"), "脱敏：非敏感内容保留")
check(AuditRedact.redact("普通日志 无敏感字段") == "普通日志 无敏感字段", "脱敏：无敏感字段原样返回")
check(AuditRedact.redact("") == "", "脱敏：空串原样返回")
check(!AuditRedact.redact("股东帐号：ABC123").contains("ABC123"), "脱敏：全角冒号+帐号写法也覆盖")

// --- PanelFieldAnchor（v6：语义锚点替代绝对坐标框）---
// 标准布局实测：标签 (65,145)/(65,191)/(65,251)，输入框 (97,146)/(116,192)/(116,252)
let stdLabels: [(text: String, x: Double, y: Double)] = [
    ("代码", 65, 145), ("价格", 65, 191), ("数量", 65, 251),
]
let stdFields: [(x: Double, y: Double)] = [(116, 192), (97, 146), (116, 252)]
let stdM = PanelFieldAnchor.match(labels: stdLabels, fields: stdFields)
check(stdM["代码"] == 1 && stdM["价格"] == 0 && stdM["数量"] == 2, "语义锚点：标准布局三框配对（\(stdM)）")
// 窗口拖动/折叠/切换布局：整体平移 + 账户区折叠把标签顶到别处，仍按相对位置配对
let movedLabels: [(text: String, x: Double, y: Double)] = [
    ("代码", 420, 88), ("价格", 420, 134), ("数量", 420, 194),
]
let movedFields: [(x: Double, y: Double)] = [(452, 89), (471, 135), (471, 195)]
let movedM = PanelFieldAnchor.match(labels: movedLabels, fields: movedFields)
check(movedM["代码"] == 0 && movedM["价格"] == 1 && movedM["数量"] == 2, "语义锚点：平移/折叠布局仍配对")
// 缺一个标签 → 空（fail-closed）
let missM = PanelFieldAnchor.match(labels: [("代码", 65, 145), ("价格", 65, 191)], fields: stdFields)
check(missM.isEmpty, "语义锚点：缺「数量」标签 → 空（fail-closed）")
// 只有标签没有同行输入框 → 空
check(PanelFieldAnchor.match(labels: stdLabels, fields: [(600, 900), (610, 920)]).isEmpty, "语义锚点：无同行输入框 → 空")
// 干扰框：不同行（dy=15）或右侧太远（dx=235）的输入框不会被选中；正确的三框仍配准
let noisyFields: [(x: Double, y: Double)] = [(97, 160), (300, 146), (116, 192), (97, 146), (116, 252)]
let noisyM = PanelFieldAnchor.match(labels: stdLabels, fields: noisyFields)
check(noisyM["代码"] == 3 && noisyM["价格"] == 2 && noisyM["数量"] == 4, "语义锚点：忽略异行/超距干扰框")
// 同行但只有一个越界候选（dy=12 正好在边界外）→ 空
check(PanelFieldAnchor.match(labels: [("代码", 65, 145), ("价格", 65, 191), ("数量", 65, 251)],
                             fields: [(97, 157), (116, 192), (116, 252)]).isEmpty, "语义锚点：|dy|=12 不配对")
// 同名标签各配到不同输入框 = 多义 → 空
let ambLabels: [(text: String, x: Double, y: Double)] = [
    ("代码", 65, 145), ("价格", 65, 191), ("数量", 65, 251), ("价格", 65, 300),
]
let ambFields: [(x: Double, y: Double)] = [(97, 146), (116, 192), (116, 252), (116, 301)]
check(PanelFieldAnchor.match(labels: ambLabels, fields: ambFields).isEmpty, "语义锚点：同名标签多义 → 空")
check(PanelFieldAnchor.labelKey(" 代码 ") == "代码" && PanelFieldAnchor.labelKey("证券代码") == nil, "语义锚点：标签精确匹配，不做模糊")
// --- BookSideAnchor（v6：五档表按行内「卖/买」认表）---
check(BookSideAnchor.sideLabel(" 卖 ") == "卖" && BookSideAnchor.sideLabel("买") == "买", "盘口标签精确匹配")
check(BookSideAnchor.sideLabel("卖出") == nil && BookSideAnchor.sideLabel("买入") == nil, "盘口标签不做模糊匹配")

// --- BookLevelPicker（按价格定档：卖盘 y 上→下=卖5..卖1，买盘 y 上→下=买1..买5）---
// 卖盘按钮按 y 顺序（上→下）的 title 价格：卖5 10.50 / 卖4 10.48 / 卖3 10.46 / 卖2 10.44 / 卖1 10.42
let sellPricesY: [Double?] = [10.50, 10.48, 10.46, 10.44, 10.42]
// 卖盘按价格升序：level 1..5 应选到 y 下标 4,3,2,1,0（价格 10.42..10.50）
check(BookLevelPicker.pickIndex(prices: sellPricesY, side: "卖", level: 1) == 4, "卖盘 1 档 → 卖1（最低价）")
check(BookLevelPicker.pickIndex(prices: sellPricesY, side: "卖", level: 2) == 3, "卖盘 2 档 → 卖2")
check(BookLevelPicker.pickIndex(prices: sellPricesY, side: "卖", level: 3) == 2, "卖盘 3 档 → 卖3")
check(BookLevelPicker.pickIndex(prices: sellPricesY, side: "卖", level: 4) == 1, "卖盘 4 档 → 卖4")
check(BookLevelPicker.pickIndex(prices: sellPricesY, side: "卖", level: 5) == 0, "卖盘 5 档 → 卖5（最高价）")
// 买盘按钮按 y 顺序（上→下）的 title 价格：买1 10.40 / 买2 10.38 / 买3 10.36 / 买4 10.34 / 买5 10.32
let buyPricesY: [Double?] = [10.40, 10.38, 10.36, 10.34, 10.32]
check(BookLevelPicker.pickIndex(prices: buyPricesY, side: "买", level: 1) == 0, "买盘 1 档 → 买1（最高价）")
check(BookLevelPicker.pickIndex(prices: buyPricesY, side: "买", level: 3) == 2, "买盘 3 档 → 买3")
check(BookLevelPicker.pickIndex(prices: buyPricesY, side: "买", level: 5) == 4, "买盘 5 档 → 买5（最低价）")
// 价格解析不出（休市 "- -" → nil）：退化 y 顺序，卖盘反向、买盘正向
let nilPrices: [Double?] = [nil, nil, nil, nil, nil]
check(BookLevelPicker.pickIndex(prices: nilPrices, side: "卖", level: 1) == 4, "休市退化：卖盘 1 档 → 最下一行（buttons[count-1]）")
check(BookLevelPicker.pickIndex(prices: nilPrices, side: "卖", level: 5) == 0, "休市退化：卖盘 5 档 → 最上一行")
check(BookLevelPicker.pickIndex(prices: nilPrices, side: "买", level: 1) == 0, "休市退化：买盘 1 档 → 最上一行")
check(BookLevelPicker.pickIndex(prices: [10.5, nil, nil, nil, nil], side: "卖", level: 1) == 4, "部分解析不出也退化 y 顺序（卖盘反向）")
// 重复价（涨跌停/一字板）：按 y 顺序稳定，保持可预测
let dupSell: [Double?] = [11.0, 11.0, 11.0, 11.0, 11.0]
check(BookLevelPicker.pickIndex(prices: dupSell, side: "卖", level: 1) == 0 && BookLevelPicker.pickIndex(prices: dupSell, side: "卖", level: 5) == 4, "一字板卖盘重复价按 y 顺序稳定")
let dupBuy: [Double?] = [9.0, 9.0, 9.0, 9.0, 9.0]
check(BookLevelPicker.pickIndex(prices: dupBuy, side: "买", level: 1) == 0 && BookLevelPicker.pickIndex(prices: dupBuy, side: "买", level: 5) == 4, "一字板买盘重复价按 y 顺序稳定")
// 越界 → nil
check(BookLevelPicker.pickIndex(prices: sellPricesY, side: "卖", level: 0) == nil && BookLevelPicker.pickIndex(prices: sellPricesY, side: "卖", level: 6) == nil, "档位越界 → nil")
// ordered：asks 卖1→卖5（升序），bids 买1→买5（降序），与腾讯五档同口径
check(BookLevelPicker.ordered(prices: sellPricesY, side: "卖") == [10.42, 10.44, 10.46, 10.48, 10.50], "asks 输出 卖1→卖5 升序")
check(BookLevelPicker.ordered(prices: buyPricesY, side: "买") == [10.40, 10.38, 10.36, 10.34, 10.32], "bids 输出 买1→买5 降序")
check(BookLevelPicker.ordered(prices: [nil, 10.42, nil, 10.46, nil], side: "卖") == [10.42, 10.46], "ordered 剔除解析不出的行")
check(BookLevelPicker.ordered(prices: [nil, nil, nil, nil, nil], side: "买").isEmpty, "ordered 全解析不出 → 空")

print(fails == 0 ? "ALL PASS" : "FAILED \(fails)")
exit(fails == 0 ? 0 : 1)
