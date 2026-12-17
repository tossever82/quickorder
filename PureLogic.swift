import Foundation

// MARK: - 数量解析（纯函数，可单测）

enum QtyParser {
    /// 预设是唯一数量来源；未选 → nil（拒绝，不用默认值/上次值）
    static func effective(selectedPreset: Int?) -> Int? {
        guard let v = selectedPreset, validPreset(v) else { return nil }
        return v
    }

    /// 预设数量校验：> 0 且 100 股整数倍
    static func validPreset(_ v: Int) -> Bool { v > 0 && v % 100 == 0 }
}

// MARK: - 热键提示文案（纯函数，可单测；v5 起窗口不显示，仅用于注册失败判定）

enum HotkeyHint {
    /// 只列实际注册成功的 ⌘⇧ 键位；两个都失败返回空串（AppDelegate 据此提示注册失败）
    static func build(buyCmd: Bool, sellCmd: Bool) -> String {
        let cmd: [String] = [buyCmd ? "⌘⇧B 买" : nil, sellCmd ? "⌘⇧S 卖" : nil].compactMap { $0 }
        return cmd.joined(separator: " · ")
    }
}

// MARK: - 审计日志脱敏（纯函数，可单测）

enum AuditRedact {
    /// 弹窗原文可能含「股东账号:A000000000」等敏感字段；写审计前统一脱敏。
    /// 覆盖：股东账号/资金账号/资金帐号/账号/帐号/姓名/身份证号。
    static func redact(_ s: String) -> String {
        guard !s.isEmpty else { return s }
        var out = s
        let rules: [(pattern: String, template: String)] = [
            ("(股东账号|资金账号|资金帐号|账号|帐号)\\s*[:：]\\s*[A-Za-z0-9_-]+", "$1:***"),
            ("(姓名)\\s*[:：]\\s*[^\\s|,，]+", "$1:***"),
            ("(身份证号?|证件号码)\\s*[:：]\\s*[A-Za-z0-9Xx]+", "$1:***"),
        ]
        for (p, t) in rules {
            guard let re = try? NSRegularExpression(pattern: p) else { continue }
            let range = NSRange(out.startIndex..., in: out)
            out = re.stringByReplacingMatches(in: out, options: [], range: range, withTemplate: t)
        }
        return out
    }
}
