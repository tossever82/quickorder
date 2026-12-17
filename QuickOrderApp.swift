// QuickOrderApp.swift — 悬浮下单 QuickOrder 主程序
// 独立新 App：右上角只读同花顺当前股 + 悬浮窗选数量/档位 + 全局热键（Carbon）驱动同花顺下单。
// 不改动盯盘项目任何文件；下单链路复用 TradeExecutor / PureParsers / QuoteFetcher。
import SwiftUI
import AppKit
import Carbon

// MARK: - 预设数量持久化

enum PresetStore {
    static let key = "presetQuantitiesV2"
    static let legacyKey = "presetQuantities"
    static let defaultPresets = [1000, 2000, 3000, 5000]

    static func load() -> [Int] {
        // v1 遗留键（含测试残留 200/500）清掉；v2 用新键，默认 1000/2000/3000/5000
        UserDefaults.standard.removeObject(forKey: legacyKey)
        guard let arr = UserDefaults.standard.array(forKey: key) as? [Int] else { return defaultPresets }
        let clean = arr.filter { QtyParser.validPreset($0) }
        return clean.isEmpty ? defaultPresets : clean
    }

    static func save(_ arr: [Int]) {
        UserDefaults.standard.set(arr, forKey: key)
    }
}

// MARK: - 状态模型

@MainActor
final class QuickOrderModel: ObservableObject {
    @Published var stockName: String = ""
    @Published var stockCode: String = ""          // 6 位纯数字
    @Published var manualLocked: Bool = false
    @Published var autoReadHint: String = "读取中…"

    @Published var presets: [Int] = PresetStore.load()
    @Published var selectedPreset: Int? = nil      // 不持久化：重启后必须重新选

    @Published var level: Int = 1                  // 买卖共用：买入点卖N档、卖出点买N档（1..5）

    @Published var status: String = ""
    @Published var statusIsError: Bool = false
    @Published var busy: Bool = false

    let quoteStore = LiveQuoteStore()
    let executor: TradeExecutor
    private let reader: CurrentStockReader
    private var pollTimer: Timer?
    private var lastAutoName: String = ""
    private var lastAutoCode: String = ""

    init(config: TradeConfig) {
        self.executor = TradeExecutor(config: config)
        self.reader = CurrentStockReader(bundleId: config.thsBundleId)
    }

    static let permissionStatus = "未获辅助功能权限：请在系统设置-隐私与安全性-辅助功能中勾选 QuickOrder"
    static let hotkeyFailStatus = "热键注册失败（可能被其他 App 占用）"

    var effectiveQty: Int? { QtyParser.effective(selectedPreset: selectedPreset) }

    // MARK: 自动读当前股（只读右上角，1 秒一次，后台线程）

    func startPolling() {
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.pollOnce() }
        }
        pollOnce()
    }

    func stopPolling() { pollTimer?.invalidate(); pollTimer = nil }

    private func pollOnce() {
        let reader = self.reader
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let cur = reader.current()
            Task { @MainActor in
                guard let self = self, !self.manualLocked else { return }   // 手动锁定优先，自动读取不覆盖
                if let c = cur {
                    self.autoReadHint = "右上角自动识别"
                    // 授权成功后读到股票：清掉启动时的权限提示（只清这一条，不误清其它状态）
                    if self.status == Self.permissionStatus { self.setStatus("") }
                    if c.name != self.lastAutoName || c.code != self.lastAutoCode {
                        self.lastAutoName = c.name
                        self.lastAutoCode = c.code
                        self.applyStock(name: c.name, code: c.code)
                    }
                } else {
                    self.autoReadHint = "未读到当前股（需个股分时页）"
                }
            }
        }
    }

    private func applyStock(name: String, code: String) {
        stockName = name
        stockCode = code
        guard let norm = StockCode.normalize(code, hint: name) else {
            quoteStore.stop()
            return
        }
        quoteStore.start(code: norm)
    }

    // MARK: 手动锁定 / 解除（右上角读不到时的兜底）

    func manualLock(code rawCode: String, name rawName: String) {
        let code = rawCode.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard CurrentStockParser.isAShareCode(code) else {
            setStatus("手动锁定失败：代码必须是 6 位数字", error: true); return
        }
        guard !name.isEmpty else { setStatus("手动锁定失败：名称不能为空", error: true); return }
        manualLocked = true
        applyStock(name: name, code: code)
        setStatus("已手动锁定 \(name) \(code)")
    }

    func manualUnlock() {
        manualLocked = false
        lastAutoName = ""
        lastAutoCode = ""
        setStatus("已解除手动锁定")
        pollOnce()
    }

    // MARK: 预设数量增删（预设是唯一数量来源）

    func addPreset(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let v = Int(t), QtyParser.validPreset(v) else {
            setStatus("预设必须是 100 股整数倍且大于 0", error: true); return
        }
        if !presets.contains(v) {
            presets.append(v)
            presets.sort()
            PresetStore.save(presets)
        }
        selectedPreset = v
        setStatus("")
    }

    func removeSelectedPreset() {
        guard let v = selectedPreset else {
            setStatus("先点选一个预设数量再按 −", error: true); return
        }
        presets.removeAll { $0 == v }
        PresetStore.save(presets)
        selectedPreset = nil
        setStatus("")
    }

    func selectPreset(_ v: Int) {
        selectedPreset = (selectedPreset == v) ? nil : v
    }

    // MARK: 下单入口（按钮 / 热键共用）

    /// 下单入口：校验数量/风控/五档新鲜度后在后台线程提交。
    /// 不做右上角二次核对（v7 用户明确去掉）；下错股票由 OrderEngine 第二层面板回显名称核对兜底。
    func order(direction: String) {
        guard !busy else { setStatus("上一笔委托仍在执行", error: true); return }
        guard !stockCode.isEmpty, !stockName.isEmpty else {
            setStatus("未锁定股票", error: true); return
        }
        guard let qty = effectiveQty else {
            setStatus("未选数量", error: true); return
        }
        let gate = TradeRiskGate.check(price: 1, qty: qty)
        guard gate.ok else { setStatus(gate.reason, error: true); return }

        // 五档只做「行情可用」校验（UI 不显示价格）；实际下单价由点击同花顺盘口该档按钮填入
        guard let norm = StockCode.normalize(stockCode, hint: stockName),
              let q = quoteStore.quote, q.code == norm, quoteStore.isFresh(norm) else {
            setStatus("五档行情缺失或过期，已拒绝下单", error: true); return
        }
        let levels = direction == "买入" ? q.askLevels : q.bidLevels
        let picked = TradeBarPrice.pick(levels: levels, level: level)
        let refPrice = picked.price
        guard refPrice > 0 else {
            setStatus("第\(level)档无报价，已拒绝下单", error: true); return
        }

        let lockedName = stockName, lockedCode = stockCode
        let chosenLevel = level
        busy = true
        setStatus("\(direction) \(qty) 股，盘口第\(chosenLevel)档…")
        let executor = self.executor
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let signal = OrderSignal(sym: lockedCode, name: lockedName, price: refPrice, vwap: 0,
                                     dir: direction, code: norm, time: Self.timeString(), source: "quickorder")
            let res = executor.submit(signal: signal, direction: direction, price: refPrice,
                                      qty: qty, simMode: false, clickBookPrice: true, bookLevel: chosenLevel)
            Task { @MainActor in
                guard let self = self else { return }
                self.busy = false
                self.setStatus((res.state == .success ? "成交已报：" : (res.state == .unknown ? "结果未知：" : "未提交：")) + res.message,
                               error: res.state != .success)
                self.quoteStore.refresh()
            }
        }
    }

    func setStatus(_ s: String, error: Bool = false) {
        status = s
        statusIsError = error
    }

    nonisolated static func timeString() -> String {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f.string(from: Date())
    }
}

// MARK: - 流式布局（预设数量自动换行）

struct FlowLayout: Layout {
    var spacing: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxW = proposal.width ?? 320
        var x: CGFloat = 0, y: CGFloat = 0, rowH: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x > 0 && x + s.width > maxW { x = 0; y += rowH + spacing; rowH = 0 }
            x += s.width + spacing
            rowH = max(rowH, s.height)
        }
        return CGSize(width: maxW, height: y + rowH)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let maxW = bounds.width
        var x: CGFloat = 0, y: CGFloat = 0, rowH: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x > 0 && x + s.width > maxW { x = 0; y += rowH + spacing; rowH = 0 }
            v.place(at: CGPoint(x: bounds.minX + x, y: bounds.minY + y), proposal: ProposedViewSize(s))
            x += s.width + spacing
            rowH = max(rowH, s.height)
        }
    }
}

// MARK: - 窗口底板（borderless）：画底色圆角 + 空白处按住即拖动窗口

/// borderless 窗口没有标题栏，`isMovableByWindowBackground` 在 borderless 上不生效。
/// 这里用一块真实 NSView 当 SwiftUI 内容的最底层底板：
/// - 画窗口底色（圆角，保留四周边距的观感）；
/// - 只有按在空白处（SwiftUI 控件之外的区域）的事件才落到这里 → `performDrag(with:)` 拖窗口；
///   档位/预设/买卖 等 SwiftUI 控件在上层，命中优先，点击行为不变。
private final class DragBackgroundView: NSView {
    private let cornerRadius: CGFloat = 10

    override var mouseDownCanMoveWindow: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        window?.performDrag(with: event)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: cornerRadius, yRadius: cornerRadius).fill()
    }
}

struct DragBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { DragBackgroundView() }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

// MARK: - 界面（极简：标题 / 档位行 / 预设行 / 买卖按钮 / 一行状态）

let buyHotkeyCode = UInt32(kVK_ANSI_B)
let sellHotkeyCode = UInt32(kVK_ANSI_S)
let hotkeyModifiersCmd = UInt32(cmdKey | shiftKey)        // ⌘⇧B / ⌘⇧S

struct QuickOrderView: View {
    @ObservedObject var model: QuickOrderModel
    // 直接观察 quoteStore：SwiftUI 只订阅本视图 @ObservedObject 的 @Published，
    // 不会自动追踪 model.quoteStore.quote 这层嵌套，必须单独持有才能随 5s 刷新实时重绘。
    @ObservedObject var quoteStore: LiveQuoteStore

    init(model: QuickOrderModel, quoteStore: LiveQuoteStore) {
        self._model = ObservedObject(wrappedValue: model)
        self._quoteStore = ObservedObject(wrappedValue: quoteStore)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            header
            levelRow
            presetRow
            actionRow
            if !model.status.isEmpty { statusLine }
        }
        .padding(10)
        .frame(width: 248)
        .background(DragBackground())   // borderless 底板：四周边距一致 + 空白处可拖动
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Text(model.stockName.isEmpty ? "未锁定" : model.stockName)
                .font(.system(size: 16, weight: .bold))
                .foregroundColor(model.stockName.isEmpty ? .secondary : .primary)
                .lineLimit(1)
            // 实时涨跌幅：紧跟名称；无报价（未锁定/行情未到）时不显示，避免误导性的 +0.00%
            if let q = quoteStore.quote { changePctText(q) }
            Text(model.stockCode).font(.system(size: 11, design: .monospaced)).foregroundColor(.secondary)
            Spacer(minLength: 2)
            if model.manualLocked {
                Button("解除") { model.manualUnlock() }.controlSize(.mini)
            }
            Button("✎") { promptManualLock() }
                .controlSize(.mini)
                .help(model.manualLocked ? "手动锁定中（点✎重设）" : model.autoReadHint + "；读不到时可手动锁定兜底")
        }
    }

    /// A股口径红涨绿跌；涨跌幅过小（<0.005%）按平盘显示灰色，避免 +0.00% 还着色。
    private func changePctText(_ q: LiveQuote) -> some View {
        let pct = q.changePct
        let flat = abs(pct) < 0.005
        return Text(String(format: "%+.2f%%", pct))
            .font(.system(size: 12, weight: .semibold))
            .foregroundColor(flat ? .secondary : (pct > 0 ? .red : .green))
            .lineLimit(1)
            .help("现价 \(String(format: "%.2f", q.price))　涨跌幅按昨收计算")
    }

    private func promptManualLock() {
        let alert = NSAlert()
        alert.messageText = "手动锁定当前股"
        alert.informativeText = "仅在右上角读不到当前股时兜底：输入 6 位代码 + 名称"
        alert.addButton(withTitle: "锁定")
        alert.addButton(withTitle: "取消")
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 54))
        let codeTf = NSTextField(frame: NSRect(x: 0, y: 30, width: 200, height: 24))
        codeTf.placeholderString = "6位代码"
        let nameTf = NSTextField(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
        nameTf.placeholderString = "名称"
        box.addSubview(codeTf); box.addSubview(nameTf)
        alert.accessoryView = box
        alert.window.initialFirstResponder = codeTf
        if alert.runModal() == .alertFirstButtonReturn {
            model.manualLock(code: codeTf.stringValue, name: nameTf.stringValue)
        }
    }

    private var levelRow: some View {
        HStack(spacing: 4) {
            ForEach(1...5, id: \.self) { n in
                Button(action: { model.level = n }) {
                    Text("\(n)")
                        .font(.system(size: 12, weight: model.level == n ? .bold : .regular))
                        .frame(maxWidth: .infinity)
                        .frame(height: 24)
                        .background(model.level == n ? Color.accentColor.opacity(0.85) : Color.gray.opacity(0.16))
                        .foregroundColor(model.level == n ? .white : .primary)
                        .cornerRadius(4)
                }
                .buttonStyle(.plain)
            }
        }
        .help("档位：买入点卖\(model.level)档 · 卖出点买\(model.level)档（下单价以同花顺盘口点击为准）")
    }

    private var presetRow: some View {
        FlowLayout(spacing: 4) {
            ForEach(model.presets, id: \.self) { v in
                Text("\(v)")
                    .font(.system(size: 12, weight: .medium))
                    .padding(.horizontal, 7).padding(.vertical, 4)
                    .background(model.selectedPreset == v ? Color.accentColor.opacity(0.85) : Color.gray.opacity(0.18))
                    .foregroundColor(model.selectedPreset == v ? .white : .primary)
                    .cornerRadius(5)
                    .contentShape(Rectangle())
                    .onTapGesture { model.selectPreset(v) }
            }
            Button(action: { model.removeSelectedPreset() }) {
                Text("−").font(.system(size: 13, weight: .bold)).frame(width: 22, height: 24)
            }.buttonStyle(.plain)
                .background(Color.gray.opacity(0.18)).cornerRadius(5)
                .help("删除当前选中的预设")
            Button(action: { promptAddPreset() }) {
                Text("＋").font(.system(size: 12, weight: .bold)).frame(width: 22, height: 24)
            }.buttonStyle(.plain)
                .background(Color.gray.opacity(0.18)).cornerRadius(5)
                .help("新增预设数量")
        }
    }

    private func promptAddPreset() {
        let alert = NSAlert()
        alert.messageText = "添加预设数量"
        alert.informativeText = "必须是 100 股整数倍"
        alert.addButton(withTitle: "添加")
        alert.addButton(withTitle: "取消")
        let tf = NSTextField(frame: NSRect(x: 0, y: 0, width: 160, height: 24))
        tf.placeholderString = "如 4000"
        alert.accessoryView = tf
        alert.window.initialFirstResponder = tf
        if alert.runModal() == .alertFirstButtonReturn {
            model.addPreset(tf.stringValue)
        }
    }

    private var actionRow: some View {
        HStack(spacing: 6) {
            Button(action: { model.order(direction: "买入") }) {
                Text("买入 \(model.effectiveQty.map(String.init) ?? "--")")
                    .font(.system(size: 14, weight: .bold)).frame(maxWidth: .infinity).padding(.vertical, 5)
            }.buttonStyle(.borderedProminent).tint(.red).disabled(model.busy)
            Button(action: { model.order(direction: "卖出") }) {
                Text("卖出 \(model.effectiveQty.map(String.init) ?? "--")")
                    .font(.system(size: 14, weight: .bold)).frame(maxWidth: .infinity).padding(.vertical, 5)
            }.buttonStyle(.borderedProminent).tint(.green).disabled(model.busy)
        }
    }

    private var statusLine: some View {
        Text(model.status)
            .font(.system(size: 10))
            .foregroundColor(model.statusIsError ? .orange : .secondary)
            .lineLimit(2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .help(model.status)
    }
}

// MARK: - AppDelegate

/// borderless 面板默认 canBecomeKey=false：手动锁定的 NSAlert 与键盘事件需要它，故固定返回 true。
final class FloatingPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var model: QuickOrderModel!
    private var panel: NSPanel!
    private var hotkeys: GlobalHotkey!
    private var statusItem: NSStatusItem?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let config = TradeConfig()
        // 审计目录显式初始化（v1 遗漏，日志静默丢失）
        TradeAuditLogger.shared.configure(dir: config.logDir)
        model = QuickOrderModel(config: config)

        let content = NSHostingView(rootView: QuickOrderView(model: model, quoteStore: model.quoteStore))
        // v8：borderless（去掉顶部标题栏区域）；拖动由内容底板 DragBackgroundView 的 performDrag 负责
        let panel = FloatingPanel(contentRect: NSRect(x: 0, y: 0, width: 248, height: 180),
                                  styleMask: [.borderless],
                                  backing: .buffered, defer: false)
        panel.title = "悬浮下单 QuickOrder"
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        panel.contentView = content
        let fit = content.fittingSize
        panel.setContentSize(NSSize(width: 248, height: fit.height > 0 ? fit.height : 180))
        panel.setFrameAutosaveName("QuickOrderPanelV2")
        panel.center()
        panel.orderFrontRegardless()
        self.panel = panel

        // 全局热键（Carbon RegisterEventHotKey）：只注册 ⌘⇧B/S 一组（用户 2026-12-15 22:56 定）
        // id 3 = ⌘⇧B 买，id 4 = ⌘⇧S 卖
        hotkeys = GlobalHotkey()
        let okBuyCmd = hotkeys.register(id: 3, keyCode: buyHotkeyCode, modifiers: hotkeyModifiersCmd) { [weak self] in
            self?.hotkeyFired(direction: "买入")
        }
        let okSellCmd = hotkeys.register(id: 4, keyCode: sellHotkeyCode, modifiers: hotkeyModifiersCmd) { [weak self] in
            self?.hotkeyFired(direction: "卖出")
        }
        // 窗口不显示热键提示行；注册失败仍要提示用户（与 v4 同口径：全失败才设失败态）
        if HotkeyHint.build(buyCmd: okBuyCmd, sellCmd: okSellCmd).isEmpty {
            model.setStatus(QuickOrderModel.hotkeyFailStatus, error: true)
        }

        // 菜单栏图标（v8：上涨趋势线 SF Symbol，isTemplate 让明暗模式自动反色）
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let symbol = NSImage(systemSymbolName: "chart.line.uptrend.xyaxis", accessibilityDescription: "悬浮下单")
            ?? NSImage(systemSymbolName: "arrow.up.right", accessibilityDescription: "悬浮下单")
        if let symbol = symbol {
            symbol.isTemplate = true
            item.button?.image = symbol
        } else {
            item.button?.title = "悬单"   // 两个符号都取不到时的最后兜底，保证菜单还能点开
        }
        item.button?.toolTip = "悬浮下单 QuickOrder"
        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "显示 / 隐藏悬浮窗", action: #selector(togglePanel), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "退出 QuickOrder", action: #selector(quit), keyEquivalent: "q"))
        for it in menu.items { it.target = self }
        item.menu = menu
        statusItem = item

        if !AXIsProcessTrusted() {
            model.setStatus(QuickOrderModel.permissionStatus, error: true)
            model.executor.requestAccess()
        }

        model.startPolling()
    }

    private func hotkeyFired(direction: String) {
        if !panel.isVisible { panel.orderFrontRegardless() }
        model.order(direction: direction)
    }

    @objc private func togglePanel() {
        if panel.isVisible { panel.orderOut(nil) } else { panel.orderFrontRegardless() }
    }

    @objc private func quit() {
        model.stopPolling()
        NSApp.terminate(nil)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

// MARK: - 入口

@main
struct QuickOrderMain {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}
