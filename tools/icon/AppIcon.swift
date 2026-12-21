import SwiftUI
import AppKit

func hex(_ h: UInt32, _ a: Double = 1) -> Color {
    Color(.sRGB, red: Double((h >> 16) & 0xFF) / 255, green: Double((h >> 8) & 0xFF) / 255, blue: Double(h & 0xFF) / 255, opacity: a)
}

func pointer(at o: CGPoint, scale k: CGFloat) -> Path {
    let pts: [(CGFloat, CGFloat)] = [(0,0),(0,16.2),(4.3,12.3),(7.1,18.7),(9.9,17.5),(7.2,11.3),(12.7,11.3)]
    var p = Path()
    p.move(to: CGPoint(x: o.x + pts[0].0*k, y: o.y + pts[0].1*k))
    for q in pts.dropFirst() { p.addLine(to: CGPoint(x: o.x + q.0*k, y: o.y + q.1*k)) }
    p.closeSubpath()
    return p
}

struct Style { let bg: Color; let line: Color; let cursor: Color; let edge: Color }

/// Wind-tunnel streamlines: parallel lines deflected upward around the cursor (an updraft), knocked out where they meet it.
struct Streamlines: View {
    let s: Style
    var count = 10
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 185, style: .continuous).fill(s.bg)
                .overlay(RoundedRectangle(cornerRadius: 185, style: .continuous).strokeBorder(s.edge, lineWidth: 2))
                .frame(width: 824, height: 824)
                .shadow(color: .black.opacity(0.25), radius: 18, y: 10)
            Canvas { ctx, size in
                let body = Path(roundedRect: CGRect(x: 100, y: 100, width: 824, height: 824), cornerRadius: 185, style: .continuous)
                ctx.clip(to: body)
                let k: CGFloat = 21, o = CGPoint(x: 430, y: 300)
                let arrow = pointer(at: o, scale: k)
                let cx = o.x + 5.5*k, cy = o.y + 10*k
                let top: CGFloat = 190, bottom: CGFloat = 880
                for i in 0..<count {
                    let y0 = top + (bottom - top) * CGFloat(i) / CGFloat(count - 1)
                    // lift is strongest for lines passing just under the cursor, fading with distance
                    // smooth in y (centered a little below the cursor) so neighbouring lines never cross
                    let d = (y0 - (cy + 90)) / 320
                    let lift = 190 * exp(-d * d)
                    var p = Path()
                    var first = true
                    var x: CGFloat = 80
                    while x <= 944 {
                        let u = (x - cx) / 230
                        // smooth S-rise: low upstream, lifted downstream (the air keeps rising past the cursor)
                        let shape = 0.5 * (1 + tanh(u * 1.6)) * 0.62 + 0.38 * exp(-u * u * 1.4)
                        let y = y0 - lift * shape
                        if first { p.move(to: CGPoint(x: x, y: y)); first = false } else { p.addLine(to: CGPoint(x: x, y: y)) }
                        x += 4
                    }
                    ctx.stroke(p, with: .color(s.line), style: StrokeStyle(lineWidth: 11, lineCap: .round, lineJoin: .round))
                }
                // knock the lines out around the cursor, then draw it
                ctx.stroke(arrow, with: .color(s.bg), style: StrokeStyle(lineWidth: 46, lineJoin: .round))
                ctx.fill(arrow, with: .color(s.bg))
                ctx.fill(arrow, with: .color(s.cursor))
            }.frame(width: 1024, height: 1024)
        }.frame(width: 1024, height: 1024)
    }
}

let paper = Style(bg: hex(0xF4F2EC), line: hex(0x161616), cursor: hex(0x161616), edge: .black.opacity(0.08))
let night = Style(bg: hex(0x121314), line: hex(0xEDEBE6), cursor: hex(0xEDEBE6), edge: .white.opacity(0.10))
let paperAccent = Style(bg: hex(0xF4F2EC), line: hex(0x161616), cursor: hex(0xFF5B1F), edge: .black.opacity(0.08))
let blue = Style(bg: hex(0x1F3FD9), line: .white, cursor: .white, edge: .white.opacity(0.15))

@MainActor func png<V: View>(_ v: V, _ path: String) {
    let r = ImageRenderer(content: v); r.scale = 1
    if let cg = r.cgImage, let d = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) { try! d.write(to: URL(fileURLWithPath: path)) }
}

/// usage: make-icon <out.iconset> [preview.png]
/// Writes every macOS iconset size of the chosen design (paper + ink streamlines + signal-orange cursor).
@main struct MakeIcon {
    @MainActor static func main() {
        let args = CommandLine.arguments
        let dir = URL(fileURLWithPath: args.count > 1 ? args[1] : "AppIcon.iconset")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let icon = Streamlines(s: paperAccent)
        for base in [16, 32, 128, 256, 512] {
            for scale in [1, 2] {
                let px = CGFloat(base * scale)
                let name = scale == 1 ? "icon_\(base)x\(base).png" : "icon_\(base)x\(base)@2x.png"
                png(icon.scaleEffect(px / 1024).frame(width: px, height: px), dir.appendingPathComponent(name).path)
            }
        }
        if args.count > 2 {
            // Comparison sheet of the explored color options, for design review.
            let options: [AnyView] = [AnyView(Streamlines(s: paperAccent)), AnyView(Streamlines(s: paper)),
                                      AnyView(Streamlines(s: night)), AnyView(Streamlines(s: blue))]
            png(HStack(spacing: 36) { ForEach(0..<4, id: \.self) { i in options[i].scaleEffect(0.3).frame(width: 307, height: 307) } }
                    .padding(40).background(Color(white: 0.9)), args[2])
        }
    }
}
