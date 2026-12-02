import AppKit

/// A solid listening cat, drawn on a 16-point grid. The open space by its ear carries the capture state.
enum GatoStatusIcon {
    enum State: CaseIterable { case idle, recording, outage }

    static func image(size: CGFloat = 18, state: State = .idle) -> NSImage {
        let color: NSColor
        switch state {
        case .idle: color = .black
        case .recording: color = .systemRed
        case .outage: color = .systemOrange
        }
        let image = NSImage(size: NSSize(width: size, height: size), flipped: true) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.saveGState()
            defer { ctx.restoreGState() }
            ctx.scaleBy(x: size / 16, y: size / 16)
            ctx.setFillColor(color.cgColor)
            ctx.setStrokeColor(color.cgColor)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            ctx.beginTransparencyLayer(auxiliaryInfo: nil)

            let cat = CGMutablePath()
            cat.move(to: CGPoint(x: 1, y: 1.8))
            cat.addQuadCurve(to: CGPoint(x: 1.8, y: 1.4), control: CGPoint(x: 1, y: 1.1))
            cat.addLine(to: CGPoint(x: 5.1, y: 4.4))
            cat.addQuadCurve(to: CGPoint(x: 7.9, y: 4.4), control: CGPoint(x: 6.4, y: 4.1))
            cat.addLine(to: CGPoint(x: 10.9, y: 1.4))
            cat.addQuadCurve(to: CGPoint(x: 11.6, y: 1.8), control: CGPoint(x: 11.6, y: 1))
            cat.addLine(to: CGPoint(x: 11.1, y: 7.2))
            cat.addQuadCurve(to: CGPoint(x: 12.7, y: 9.3), control: CGPoint(x: 12.4, y: 7.9))
            cat.addQuadCurve(to: CGPoint(x: 10.2, y: 11.5), control: CGPoint(x: 12.7, y: 10.9))
            cat.addQuadCurve(to: CGPoint(x: 6, y: 14.2), control: CGPoint(x: 9.1, y: 14.1))
            cat.addQuadCurve(to: CGPoint(x: 0.6, y: 9.3), control: CGPoint(x: 1.1, y: 14.2))
            cat.closeSubpath()
            ctx.addPath(cat); ctx.fillPath()
            ctx.setBlendMode(.clear)
            // Broad slanted eye cutouts retain the listening character on a 1× display.
            for (x, angle) in [(CGFloat(3.5), CGFloat(0.30)), (CGFloat(8.3), CGFloat(-0.30))] {
                ctx.saveGState()
                ctx.translateBy(x: x, y: 7.8)
                ctx.rotate(by: angle)
                ctx.fillEllipse(in: CGRect(x: -1.45, y: -0.8, width: 2.9, height: 1.6))
                ctx.restoreGState()
            }
            ctx.setBlendMode(.normal)
            switch state {
            case .idle:
                ctx.setLineWidth(1.4)
                ctx.move(to: CGPoint(x: 13.3, y: 3.5))
                ctx.addQuadCurve(to: CGPoint(x: 14.5, y: 6.3), control: CGPoint(x: 14.6, y: 4.4))
                ctx.strokePath()
            case .recording:
                ctx.fillEllipse(in: CGRect(x: 12.5, y: 1.6, width: 3.4, height: 3.4))
            case .outage:
                ctx.fill(CGRect(x: 13.4, y: 0.8, width: 1.9, height: 3.8))
                ctx.fillEllipse(in: CGRect(x: 13.25, y: 5.5, width: 2.2, height: 2.2))
            }
            ctx.endTransparencyLayer()
            return true
        }
        image.isTemplate = state == .idle
        image.accessibilityDescription = state == .idle ? "Gato Chismoso" : (state == .recording ? "Grabando" : "Una fuente de audio se ha interrumpido")
        return image
    }
}
