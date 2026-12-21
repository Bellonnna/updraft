import Foundation

enum TextSelection {
    static func equals(_ actual: String?, _ expected: String) -> Bool {
        actual?.caseInsensitiveCompare(expected) == .orderedSame
    }

    /// NSString and AXSelectedTextRange both count UTF-16 units. Advance past
    /// each literal match so successive occurrences never overlap.
    static func range(in value: String, text: String, occurrence: Int, before: Bool, after: Bool) throws -> NSRange {
        guard occurrence > 0, !text.isEmpty, !(before && after) else {
            throw CUAError.failure("select_text 参数无效")
        }
        let source = value as NSString
        // Search the original NSString on both passes. Lowercasing a copy can
        // change UTF-16 offsets, and earlier folded hits must not displace exact ones.
        for options: NSString.CompareOptions in [.literal, [.literal, .caseInsensitive]] {
            var start = 0
            for n in 1...occurrence {
                try Task.checkCancellation()
                let match = source.range(of: text, options: options,
                                         range: NSRange(location: start, length: source.length - start))
                guard match.location != NSNotFound, match.length > 0 else { break }
                start = NSMaxRange(match)
                if n == occurrence {
                    if before || after { return NSRange(location: before ? match.location : start, length: 0) }
                    return match
                }
            }
        }
        throw CUAError.failure("未找到文本，AXValue 开头为 \(String(value.prefix(80)).debugDescription)")
    }
}
