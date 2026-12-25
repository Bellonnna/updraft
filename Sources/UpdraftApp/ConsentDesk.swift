import AppKit
import Interaction
import Overlay
import UpdraftCore

/// One parked sensitive step at a time, answered by the user either way: a physical click on the card, or their
/// own words ("可以 / 删吧 / 不要", from the mic transcript or the typing box). Whichever comes first wins and
/// the other is withdrawn. The model can neither click the card nor speak for the user.
@MainActor
final class ConsentDesk {
    private struct Pending { let parked: ParkedSteps; let card: Task<Bool, Never> }
    private var pending: Pending?
    private let confirmUI: OverlayConfirmationUI
    private let overlay: OverlayController
    private let quick: CUAQuickActions
    private let ledger: ContextLedger
    private let tell: @Sendable (String) async -> Void
    private let log: (String) -> Void

    init(confirmUI: OverlayConfirmationUI, overlay: OverlayController, quick: CUAQuickActions, ledger: ContextLedger,
         log: @escaping (String) -> Void, tell: @escaping @Sendable (String) async -> Void) {
        self.confirmUI = confirmUI; self.overlay = overlay; self.quick = quick; self.ledger = ledger
        self.log = log; self.tell = tell
    }

    func park(_ p: ParkedSteps) {
        if let old = pending { pending = nil; old.card.cancel() }   // a newer request replaces (and refuses) the older
        let hint = p.voiceAllowed ? "也可以直接说「可以」或「不要」" : "涉及付款，只能点「允许」"
        let card = Task { [confirmUI] in await confirmUI.confirmStep(p.descriptor, reason: "\(p.reason)。\(hint)") }
        pending = Pending(parked: p, card: card)
        log("等待确认：\(p.what)（语音\(p.voiceAllowed ? "可" : "不可")确认）")
        Task { [weak self] in
            let clicked = await card.value
            self?.resolve(p.id, approved: clicked, how: clicked ? "点了「允许」" : "没有允许（点了拒绝或超时）")
        }
    }

    /// The user's own words while a card is up. Unclear words are ignored; the card keeps waiting.
    func hear(_ text: String) {
        guard let p = pending, let answer = SpokenConsent.parse(text) else { return }
        if answer == .yes, !p.parked.voiceAllowed {
            overlay.toast("付款要点卡片上的「允许」")
            return
        }
        resolve(p.parked.id, approved: answer == .yes, how: answer == .yes ? "说了「\(text)」同意" : "说了「\(text)」不同意")
    }

    private func resolve(_ id: UUID, approved: Bool, how: String) {
        guard let p = pending, p.parked.id == id else { return }   // already answered the other way
        pending = nil
        p.card.cancel()   // withdraws the card if the answer was spoken
        log("确认结果：\(p.parked.what) → 用户\(how)")
        let parked = p.parked
        Task { [quick, ledger, tell] in
            guard approved else {
                await ledger.recordAction("没有执行：\(parked.what)（用户\(how)）", ok: false)
                await tell("用户\(how)，「\(parked.what)」没有执行。简短回应一句，不要再尝试。")
                return
            }
            let r = await quick.runApproved(parked)
            await ledger.recordAction("确认后\(parked.what)" + (r.ok ? "" : "（\(r.text.split(separator: "\n").first ?? "")）"), ok: r.ok)
            await tell("用户\(how)，已执行「\(parked.what)」及之后的步骤：\n\(r.text)\n用一句话告诉用户结果。")
        }
    }

    /// Standby or emergency stop: nothing stays waiting.
    func cancelAll() {
        guard let p = pending else { return }
        pending = nil
        p.card.cancel()
    }
}
