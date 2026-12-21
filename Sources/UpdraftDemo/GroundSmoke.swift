import Foundation
import UpdraftCore
import Realtime

/// `updraft-demo ground <image.jpg> <W> <H> "<target>" [model]` — one real visual-grounding call, with timing.
enum GroundSmoke {
    static func run(_ args: [String]) async {
        guard args.count >= 4, let w = Int(args[1]), let h = Int(args[2]),
              let jpeg = FileManager.default.contents(atPath: args[0]) else {
            print("usage: updraft-demo ground <image.jpg> <W> <H> \"<target>\" [model]"); return
        }
        let model = args.count > 4 ? args[4] : "gpt-6-luna"
        let grounder = BrainGrounder(makeBrain: { CodexSubscriptionBrain(config: .init(model: model)) })
        for target in args[3].split(separator: "|").map(String.init) {
            let t0 = Date()
            do {
                let r = try await grounder.locate(imageJPEG: jpeg, pixelWidth: w, pixelHeight: h, target: target)
                print(String(format: "%.2fs  %@ → %@", Date().timeIntervalSince(t0), target, String(describing: r)))
            } catch {
                print(String(format: "%.2fs  %@ → error %@", Date().timeIntervalSince(t0), target, "\(error)"))
            }
        }
        await grounder.close()
    }
}
