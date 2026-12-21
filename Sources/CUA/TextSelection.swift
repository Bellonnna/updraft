import Foundation

enum TextSelection {
    static func equals(_ actual: String?, _ expected: String) -> Bool {
        actual?.caseInsensitiveCompare(expected) == .orderedSame
    }

    // Quote anchors inspired by Peekaboo's TextSelectionRequest (MIT). Context
    // stays literal even on the fallback pass for autocapitalized target text.
    static func range(in value: String, text: String, occurrence: Int? = nil, before: Bool = false,
                      after: Bool = false, prefix: String? = nil, suffix: String? = nil) throws -> NSRange {
        guard (occurrence ?? 1) > 0, !text.isEmpty, !(before && after) else {
            throw CUAError.failure("select_text 参数无效")
        }
        let source = value as NSString
        let left = prefix ?? "", right = suffix ?? ""
        let leftLength = left.utf16.count, rightLength = right.utf16.count
        func anchored(_ match: NSRange) -> Bool {
            let end = NSMaxRange(match)
            guard match.location >= leftLength, source.length - end >= rightLength else { return false }
            let preceding = NSRange(location: match.location - leftLength, length: leftLength)
            let following = NSRange(location: end, length: rightLength)
            return source.compare(left, options: .literal, range: preceding) == .orderedSame &&
                source.compare(right, options: .literal, range: following) == .orderedSame
        }
        func result(_ match: NSRange) -> NSRange {
            guard before || after else { return match }
            return NSRange(location: before ? match.location : NSMaxRange(match), length: 0)
        }
        // Search the original NSString on both passes. Lowercasing a copy can
        // change UTF-16 offsets, and earlier folded hits must not displace exact ones.
        var foundPartial = false
        var foundWhole = false
        for options: NSString.CompareOptions in [.literal, [.literal, .caseInsensitive]] {
            var start = 0, count = 0
            var matches = [NSRange]()
            while start < source.length {
                try Task.checkCancellation()
                let match = source.range(of: text, options: options,
                                         range: NSRange(location: start, length: source.length - start))
                guard match.location != NSNotFound, match.length > 0 else { break }
                // Literal NSString searches can return only part of a grapheme.
                // Skip that candidate without losing an overlapping whole quote.
                let first = source.rangeOfComposedCharacterSequence(at: match.location)
                start = NSMaxRange(first)
                let end = NSMaxRange(match)
                guard first.location == match.location,
                      NSMaxRange(source.rangeOfComposedCharacterSequence(at: end - 1)) == end else {
                    if anchored(match) { foundPartial = true }
                    continue
                }
                // Bare-text ordinals count non-overlapping whole matches.
                if left.isEmpty && right.isEmpty { start = end }
                guard anchored(match) else { continue }
                foundWhole = true
                count += 1
                if occurrence == count { return result(match) }
                if occurrence == nil { matches.append(match) }
            }
            if matches.count == 1 { return result(matches[0]) }
            if matches.count > 1 {
                let excerpts = matches.enumerated().map { index, match in
                    let start = max(0, match.location - 12)
                    let end = min(source.length, NSMaxRange(match) + 12, match.location + 36)
                    let excerpt = source.rangeOfComposedCharacterSequences(for: NSRange(location: start, length: end - start))
                    let snippet = source.substring(with: excerpt)
                    return "#\(index + 1)@\(match.location) \(snippet.debugDescription)"
                }
                throw CUAError.failure("选中目标不唯一（\(matches.count) 处），请指定 prefix/suffix 或 occurrence：" +
                                       excerpts.joined(separator: "；"))
            }
        }
        if foundPartial && !foundWhole {
            throw CUAError.failure("找到的文本是某个组合字符的一部分（如带肤色的表情），请引用完整字符")
        }
        throw CUAError.failure("未找到文本，AXValue 开头为 \(String(value.prefix(80)).debugDescription)")
    }

    // Inspired by the pre-mutation comparison in Peekaboo's ActionInputDriver
    // (MIT). AX provides separate reads and writes, so retry only the computation.
    static func apply(read: () throws -> String, resolve: (String) throws -> NSRange,
                      write: (NSRange) throws -> Void) throws {
        var source = try read()
        for _ in 0...1 {
            let range = try resolve(source)
            let current = try read()
            // Swift String equality normalizes canonically equivalent sequences.
            // The AX offsets can differ even if those strings compare equal.
            if source.utf16.elementsEqual(current.utf16) {
                try Task.checkCancellation()
                try write(range)
                return
            }
            source = current
        }
        throw CUAError.failure("选取前 AXValue 再次变化，请重新读取文本后再试")
    }
}
