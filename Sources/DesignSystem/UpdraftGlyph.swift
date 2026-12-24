import AppKit

/// The app icon (tools/icon/AppIcon.swift: paper tile, ink streamlines lifted around a signal-orange cursor) drawn as
/// vector at any size. Same geometry as the .icns, so the HUD and the menu bar show the real icon, not a redraw.
/// - `appIcon`: full colour, cropped to the tile (for the HUD).
/// - `image`: the same drawing in one colour as a template (menu bar); strokes are only thickened to stay visible.
public enum UpdraftGlyph {
    public enum Style: Sendable { case active, standby, paused }

    /// The tile inside the 1024 icon canvas.
    static let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
    static let corner: CGFloat = 185

    public static func appIcon(size: CGFloat = 18) -> NSImage {
        let image = NSImage(size: CGSize(width: size, height: size), flipped: true) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            draw(in: ctx, rect: rect, colour: true, dim: false)
            return true
        }
        image.accessibilityDescription = "Updraft"
        return image
    }

    public static func image(size: CGFloat = 18, style: Style = .standby) -> NSImage {
        let image = NSImage(size: CGSize(width: size, height: size), flipped: true) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            draw(in: ctx, rect: rect, colour: false, dim: style == .paused)
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Updraft"
        return image
    }

    // MARK: Geometry (icon units, y down) — identical to tools/icon/AppIcon.swift

    static func cursor() -> CGPath {
        let k: CGFloat = 21, o = CGPoint(x: 430, y: 300)
        let pts: [(CGFloat, CGFloat)] = [(0, 0), (0, 16.2), (4.3, 12.3), (7.1, 18.7), (9.9, 17.5), (7.2, 11.3), (12.7, 11.3)]
        let path = CGMutablePath()
        path.move(to: CGPoint(x: o.x + pts[0].0 * k, y: o.y + pts[0].1 * k))
        for p in pts.dropFirst() { path.addLine(to: CGPoint(x: o.x + p.0 * k, y: o.y + p.1 * k)) }
        path.closeSubpath()
        return path
    }

    static func streamlines(count: Int = 10) -> CGPath {
        let k: CGFloat = 21, o = CGPoint(x: 430, y: 300)
        let cx = o.x + 5.5 * k, cy = o.y + 10 * k
        let top: CGFloat = 190, bottom: CGFloat = 880
        let path = CGMutablePath()
        for i in 0..<count {
            let y0 = top + (bottom - top) * CGFloat(i) / CGFloat(count - 1)
            let d = (y0 - (cy + 90)) / 320
            let lift = 190 * exp(-d * d)
            var x: CGFloat = 80
            var first = true
            while x <= 944 {
                let u = (x - cx) / 230
                let shape = 0.5 * (1 + tanh(u * 1.6)) * 0.62 + 0.38 * exp(-u * u * 1.4)
                let p = CGPoint(x: x, y: y0 - lift * shape)
                if first { path.move(to: p); first = false } else { path.addLine(to: p) }
                x += 4
            }
        }
        return path
    }

    static func tilePath() -> CGPath {
        CGPath(roundedRect: tile, cornerWidth: corner, cornerHeight: corner, transform: nil)
    }

    // MARK: Drawing

    static func draw(in ctx: CGContext, rect: CGRect, colour: Bool, dim: Bool) {
        let unit = rect.width / tile.width               // points per icon unit
        func atLeast(_ units: CGFloat, _ points: CGFloat) -> CGFloat { max(units, points / unit) }
        let ink = colour ? NSColor(srgbRed: 0x16 / 255.0, green: 0x16 / 255.0, blue: 0x16 / 255.0, alpha: 1) : NSColor.black
        let paper = NSColor(srgbRed: 0xF4 / 255.0, green: 0xF2 / 255.0, blue: 0xEC / 255.0, alpha: 1)
        let orange = NSColor(srgbRed: 1, green: 0x5B / 255.0, blue: 0x1F / 255.0, alpha: 1)
        ctx.saveGState()
        ctx.translateBy(x: rect.minX, y: rect.minY)
        ctx.scaleBy(x: unit, y: unit)
        ctx.translateBy(x: -tile.minX, y: -tile.minY)
        if dim { ctx.setAlpha(0.45) }
        ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        let body = tilePath(), arrow = cursor()
        if colour {
            ctx.addPath(body); ctx.setFillColor(paper.cgColor); ctx.fillPath()
        }
        // Lines inside the tile, knocked out around the cursor (the icon paints the paper over them; a clip also
        // holds in PDF and keeps the template transparent there).
        ctx.saveGState()
        ctx.addPath(body)
        ctx.clip()
        let halo = arrow.union(arrow.copy(strokingWithWidth: 46, lineCap: .round, lineJoin: .round, miterLimit: 10))
        ctx.addRect(tile.insetBy(dx: -tile.width, dy: -tile.height))
        ctx.addPath(halo)
        ctx.clip(using: .evenOdd)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.setLineWidth(atLeast(11, colour ? 0.35 : 0.5))
        ctx.setStrokeColor(ink.cgColor)
        ctx.addPath(streamlines())
        ctx.strokePath()
        ctx.restoreGState()
        ctx.addPath(arrow)
        ctx.setFillColor((colour ? orange : NSColor.black).cgColor)
        ctx.fillPath()
        // The tile's edge: a hairline in colour; in the template it is the outline that gives the mark its shape.
        let outline = atLeast(2, colour ? 0.5 : 1.1)
        ctx.addPath(body.copy(strokingWithWidth: outline, lineCap: .round, lineJoin: .round, miterLimit: 10))
        ctx.setFillColor(colour ? NSColor.black.withAlphaComponent(0.08).cgColor : NSColor.black.cgColor)
        ctx.fillPath()
        ctx.endTransparencyLayer()
        ctx.restoreGState()
    }
}
