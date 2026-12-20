import Foundation

enum TextSelection {
    /// NSString and AXSelectedTextRange both count UTF-16 units. Advance past
    /// each literal match so successive occurrences never overlap.
    static func range(in value: String, text: String, occurrence: Int, before: Bool, after: Bool) throws -> NSRange {
        guard occurrence > 0, !text.isEmpty, !(before && after) else {
            throw CUAError.failure("select_text 参数无效")
        }
        let source = value as NSString
        var start = 0
        var match = NSRange()
        for _ in 0..<occurrence {
            try Task.checkCancellation()
            match = source.range(of: text, options: .literal,
                                 range: NSRange(location: start, length: source.length - start))
            guard match.location != NSNotFound else {
                throw CUAError.failure("未找到文本，AXValue 开头为 \(String(value.prefix(80)).debugDescription)")
            }
            start = NSMaxRange(match)
        }
        if before || after { return NSRange(location: before ? match.location : start, length: 0) }
        return match
    }
}
