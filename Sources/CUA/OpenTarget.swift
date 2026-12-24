import Foundation

public enum OpenTarget {
    /// What quick_open should load: a web address, a search, or nothing (just launch the app).
    /// Only http/https leave Updraft, so the model can't open file://, custom schemes or system settings URLs.
    public static func url(_ a: [String: Any]) -> (url: URL?, error: String?) {
        if let q = (a["search"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !q.isEmpty {
            var c: URLComponents
            switch a["engine"] as? String {
            case "bing": c = URLComponents(string: "https://www.bing.com/search")!; c.queryItems = [.init(name: "q", value: q)]
            case "baidu": c = URLComponents(string: "https://www.baidu.com/s")!; c.queryItems = [.init(name: "wd", value: q)]
            default: c = URLComponents(string: "https://www.google.com/search")!; c.queryItems = [.init(name: "q", value: q)]
            }
            return c.url.map { ($0, nil) } ?? (nil, "搜索内容无效")
        }
        guard var raw = (a["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return (nil, nil) }
        if !raw.contains("://") { raw = "https://" + raw }
        guard let url = URL(string: raw), let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              url.host?.isEmpty == false else { return (nil, "只能打开 http/https 网址") }
        return (url, nil)
    }
}
