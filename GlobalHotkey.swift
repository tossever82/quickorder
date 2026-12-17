// GlobalHotkey.swift — 系统级全局热键（Carbon RegisterEventHotKey）
// 用户明确要求用 Carbon RegisterEventHotKey，不用 NSEvent.addLocalMonitorForEvents
// （local monitor 只能收到本 App 自己窗口的按键，同花顺在前台时收不到）。
import Foundation
import Carbon

final class GlobalHotkey {
    private struct Entry {
        let id: UInt32
        let ref: EventHotKeyRef
        let handler: () -> Void
    }
    private var entries: [Entry] = []
    private var eventHandler: EventHandlerRef?
    private static let signature: OSType = 0x514F5244   // 'QORD'

    init() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                 eventKind: UInt32(kEventHotKeyPressed))
        // 用 GetEventDispatcherTarget()：热键事件直接经 Carbon 分发器送达，不依赖 AppKit 应用事件队列
        // （.accessory 后台 App 也能稳定收到；GetApplicationEventTarget 在部分场景会丢）
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(GetEventDispatcherTarget(), { _, event, userData -> OSStatus in
            guard let userData = userData, let event = event else { return OSStatus(eventNotHandledErr) }
            let me = Unmanaged<GlobalHotkey>.fromOpaque(userData).takeUnretainedValue()
            var hkID = EventHotKeyID()
            let st = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                       EventParamType(typeEventHotKeyID), nil,
                                       MemoryLayout<EventHotKeyID>.size, nil, &hkID)
            guard st == noErr else { return OSStatus(eventNotHandledErr) }
            guard let hit = me.entries.first(where: { $0.id == hkID.id }) else { return OSStatus(eventNotHandledErr) }
            DispatchQueue.main.async { hit.handler() }
            return noErr
        }, 1, &spec, selfPtr, &eventHandler)
    }

    deinit {
        for e in entries { UnregisterEventHotKey(e.ref) }
        if let h = eventHandler { RemoveEventHandler(h) }
    }

    /// modifiers 用 Carbon 常量：controlKey / optionKey / shiftKey / cmdKey
    @discardableResult
    func register(id: UInt32, keyCode: UInt32, modifiers: UInt32, handler: @escaping () -> Void) -> Bool {
        var ref: EventHotKeyRef?
        let hkID = EventHotKeyID(signature: Self.signature, id: id)
        let status = RegisterEventHotKey(keyCode, modifiers, hkID, GetEventDispatcherTarget(), 0, &ref)
        guard status == noErr, let r = ref else { return false }
        entries.append(Entry(id: id, ref: r, handler: handler))
        return true
    }

    /// 人类可读描述（仅用于 UI 提示）
    static func describe(keyCode: UInt32, modifiers: UInt32) -> String {
        var s = ""
        if modifiers & UInt32(cmdKey) != 0 { s += "⌘" }
        if modifiers & UInt32(optionKey) != 0 { s += "⌥" }
        if modifiers & UInt32(controlKey) != 0 { s += "⌃" }
        if modifiers & UInt32(shiftKey) != 0 { s += "⇧" }
        let key: String
        switch Int(keyCode) {
        case kVK_ANSI_B: key = "B"
        case kVK_ANSI_S: key = "S"
        default: key = "?\(keyCode)"
        }
        return s + key
    }
}
