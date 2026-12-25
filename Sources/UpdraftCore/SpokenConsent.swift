import Foundation

/// The user's spoken (or typed) answer to a pending confirmation: "可以" / "删吧" / "不要".
///
/// Only the user's own words reach this: the provider's transcript of the microphone or the text they typed.
/// The model's output and tool arguments never do, so the model still cannot approve anything itself.
public enum SpokenConsent: Equatable, Sendable {
    case yes, no

    /// Refusal wins over agreement ("不可以" is no). Agreement must be the whole short utterance, made only of
    /// consent words and fillers ("嗯可以删吧" yes; "好像是这个" nothing), so a sentence that merely contains
    /// "可以" never approves. Anything unclear returns nil and the card keeps waiting.
    public static func parse(_ text: String) -> SpokenConsent? {
        let t = normalize(text)
        guard !t.isEmpty else { return nil }
        // A refusal leads the answer ("不要" "嗯，别发" "先不删"); "别人" in the middle of a sentence is not one.
        var head = Substring(t)
        while let f = leadingFillers.first(where: { head.hasPrefix($0) }) { head = head.dropFirst(f.count) }
        if t.count <= 20, noWords.contains(where: { head.hasPrefix($0) }) { return .no }
        guard t.count <= 12 else { return nil }
        var rest = t
        // Longest first, so "可以" is consumed before "可".
        while !rest.isEmpty {
            guard let w = yesTokens.first(where: { rest.hasPrefix($0) }) else { return nil }
            rest.removeFirst(w.count)
        }
        return .yes
    }

    /// Money moves only on a click: a bystander's "可以" must not pay or transfer.
    public static func voiceAllowed(label: String?, reason: String) -> Bool {
        let text = ((label ?? "") + " " + reason).lowercased()
        return !moneyWords.contains(where: text.contains)
    }

    static func normalize(_ text: String) -> String {
        let drop = CharacterSet.punctuationCharacters.union(.symbols).union(.whitespacesAndNewlines)
        return String(String.UnicodeScalarView(text.lowercased().unicodeScalars.filter { !drop.contains($0) }))
    }

    static let noWords = ["不", "别", "取消", "算了", "等等", "等一下", "停", "拒绝", "先不", "no", "dont", "don't",
                          "stop", "wait", "cancel", "nope"]
    static let leadingFillers = ["嗯", "呃", "啊", "那", "哦", "额", "um", "uh"]
    static let yesTokens: [String] = {
        let words = ["可以", "确认", "确定", "好的", "好", "行", "同意", "允许", "没问题", "是的", "是", "对", "嗯", "当然",
                     "删吧", "删除", "删掉", "删", "发送", "发出去", "发吧", "发", "继续", "执行", "去吧", "点吧", "点",
                     "ok", "okay", "yes", "yep", "yeah", "sure", "go", "ahead", "do", "it", "please",
                     "吧", "啊", "呀", "的", "了", "就", "那", "你", "帮我", "直接", "嗯嗯"]
        return words.sorted { $0.count > $1.count }
    }()
    static let moneyWords = ["付款", "支付", "转账", "购买", "下单", "买", "pay", "purchase", "buy", "checkout", "transfer"]
}
