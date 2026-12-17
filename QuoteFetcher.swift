import Foundation

// MARK: - 腾讯实时五档行情
// 坑：Swift 的 GB18030 严格解码在某些批次（如 6 只含 sz159682）会整体失败，
// 改用 UTF-8 宽容解码，字段分隔符按原文 ~；中文名乱码但我们只用数字字段和代码，不受影响。
struct LiveQuote: Equatable {
    let code: String       // sh601689
    let price: Double      // 现价
    let prev: Double       // 昨收（腾讯字段 4）
    let bid1: Double
    let bid2: Double
    let bid3: Double       // 买三价
    let bid4: Double
    let bid5: Double
    let ask1: Double
    let ask2: Double
    let ask3: Double       // 卖三价
    let ask4: Double
    let ask5: Double
    let vwap: Double
    let fetchedAt: Date   // 本条报价的抓取时间：vwap/价格用于实盘决策前先查新鲜度（#3）

    var bidLevels: [Double] { [bid1, bid2, bid3, bid4, bid5] }
    var askLevels: [Double] { [ask1, ask2, ask3, ask4, ask5] }

    /// 当日涨跌幅（%）= (现价-昨收)/昨收；昨收无效时返回 0
    var changePct: Double {
        guard prev > 0 else { return 0 }
        return (price - prev) / prev * 100
    }
}

// MARK: - 代码规范化 + 名称查询
enum StockCode {
    /// 接受 sh/sz/bj 前缀或裸 6 位代码，统一成带市场前缀的代码
    /// name 用于消歧：裸 000xxx 既有沪市指数（上证指数000001/沪深300 000300）又有深市个股（平安银行000001），
    /// 名字含「指数」时归 sh，其余按首位规则。带前缀的代码不受影响。
    static func normalize(_ raw: String, hint name: String = "") -> String? {
        let c = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if c.count == 8, ["sh", "sz", "bj"].contains(String(c.prefix(2))) {
            let d = String(c.dropFirst(2))
            return d.count == 6 && d.allSatisfy({ $0.isNumber }) ? c : nil
        }
        guard c.count == 6, c.allSatisfy({ $0.isNumber }) else { return nil }
        if c.hasPrefix("000"), name.contains("指数") { return "sh" + c }
        let first = String(c.prefix(1))
        let prefix: String
        switch first {
        case "5", "6", "9": prefix = "sh"      // 沪市 A股/ETF/科创/B股
        case "1": prefix = c.hasPrefix("11") ? "sh" : "sz" // 沪可转债 vs 深基金
        case "0", "2", "3": prefix = "sz"      // 深市 A股/创业板/ETF
        case "4", "8": prefix = "bj"           // 北交所
        default: return nil
        }
        return prefix + c
    }

    /// 显示用：去掉 sh/sz/bj 市场前缀，只留 6 位数字（代码本身全局唯一）。
    /// 注意：请求和存储必须用 normalize() 后的完整代码，只有展示层调用本函数。
    static func display(_ code: String) -> String {
        let c = code.lowercased()
        if c.count == 8, ["sh", "sz", "bj"].contains(String(c.prefix(2))) {
            return String(c.dropFirst(2))
        }
        return code
    }

    /// 腾讯 fqkline 的 qt 节点是 UTF-8 中文名；qt.gtimg.cn 是 GBK，Swift 那边解码会乱码
    static func name(for code: String) -> String? {
        guard let url = URL(string: "https://web.ifzq.gtimg.cn/appstock/app/fqkline/get?param=\(code),day,,,1,") else { return nil }
        var raw = Data()
        let sem = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: url) { d, _, _ in
            if let d = d { raw = d }
            sem.signal()
        }.resume()
        guard sem.wait(timeout: .now() + 5) == .success else { return nil }
        guard let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
              let node = (obj["data"] as? [String: Any])?[code] as? [String: Any],
              let qt = node["qt"] as? [String: Any],
              let arr = qt[code] as? [Any], arr.count > 1 else { return nil }
        return arr[1] as? String
    }
}

final class QuoteFetcher {
    static let shared = QuoteFetcher()

    /// 异步抓行情：UI 定时刷新走这里，绝不在 @MainActor 同步等网络
    func fetch(_ codes: [String], timeout: Double = 8) async -> [String: LiveQuote] {
        guard !codes.isEmpty,
              let url = URL(string: "https://qt.gtimg.cn/q=" + codes.joined(separator: ",")) else { return [:] }
        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        guard let (data, _) = try? await URLSession.shared.data(for: req) else { return [:] }
        return parse(data)
    }

    /// 同步版本只给用户点击下单时取 VWAP（调用方短超时 1.5s），禁止用于定时刷新
    func fetchSync(_ codes: [String], timeout: Double) -> [String: LiveQuote] {
        guard !codes.isEmpty,
              let url = URL(string: "https://qt.gtimg.cn/q=" + codes.joined(separator: ",")) else { return [:] }
        var raw = Data()
        let sem = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: url) { d, _, _ in
            if let d = d { raw = d }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + timeout)
        return parse(raw)
    }

    private func parse(_ raw: Data) -> [String: LiveQuote] {
        guard !raw.isEmpty else { return [:] }
        // 腾讯返回 GBK 字节。Swift 的 GB18030 严格解码遇到个别字节会整体失败
        // （实测 5 只票正常，加到 6 只含 sz159682 后 decode 直接返回 nil，整批行情丢失）。
        // 我们只取数字字段和代码、不需要中文名，改用永不失败的 UTF-8 宽容解码，
        // 无效中文字节变 U+FFFD，不影响 ASCII 分隔符和数字；分隔符按原文就是 ~。
        let text = String(decoding: raw, as: UTF8.self)

        var out: [String: LiveQuote] = [:]
        for seg in text.split(separator: ";") {
            // 批量返回时每条前带 \n，必须用 whitespacesAndNewlines 才能解析到第一只之后的股票
            let s = String(seg).trimmingCharacters(in: .whitespacesAndNewlines)
            guard s.hasPrefix("v_"), let eq = s.firstIndex(of: "="),
                  let q1 = s.firstIndex(of: "\""), let q2 = s.lastIndex(of: "\"") else { continue }
            let code = String(s[s.index(s.startIndex, offsetBy: 2)..<eq])
            let inner = String(s[s.index(after: q1)..<q2])
            let f = inner.split(separator: "~", omittingEmptySubsequences: false).map(String.init)
            guard f.count > 45 else { continue }
            func dbl(_ x: String) -> Double { Double(x) ?? 0 }
            // 字段索引对齐 Python IDX：昨收4, 现价3, 买一/二/三=9/11/13, 卖一/二/三=19/21/23, vwap=51
            out[code] = LiveQuote(code: code, price: dbl(f[3]), prev: f.count > 4 ? dbl(f[4]) : 0,
                                  bid1: dbl(f[9]), bid2: dbl(f[11]), bid3: dbl(f[13]),
                                  bid4: f.count > 15 ? dbl(f[15]) : 0,
                                  bid5: f.count > 17 ? dbl(f[17]) : 0,
                                  ask1: dbl(f[19]), ask2: dbl(f[21]), ask3: dbl(f[23]),
                                  ask4: f.count > 25 ? dbl(f[25]) : 0,
                                  ask5: f.count > 27 ? dbl(f[27]) : 0,
                                  vwap: f.count > 51 ? dbl(f[51]) : 0,
                                  fetchedAt: Date())
        }
        return out
    }
}
