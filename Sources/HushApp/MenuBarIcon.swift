import AppKit

/// Flat geometric monochrome robot-with-X-mouth menu bar template icon.
/// Two states: crisp outline (idle) and solid filled with cutout eyes + X mouth (hushing).
enum MenuBarIcon {
    static let idle: NSImage = render(filled: false)
    static let hushing: NSImage = render(filled: true)

    static func image(hushing isHushing: Bool) -> NSImage {
        isHushing ? hushing : idle
    }

    private static func render(filled: Bool) -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let img = NSImage(size: size, flipped: false) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.setAllowsAntialiasing(true)
            ctx.setShouldAntialias(true)

            let black = NSColor.black.cgColor
            ctx.setFillColor(black)
            ctx.setStrokeColor(black)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)

            // Coordinates in 18x18 flipped=false (origin bottom-left)
            let headRect = CGRect(x: 2.75, y: 2.0, width: 12.5, height: 10.5)
            let headPath = CGPath(roundedRect: headRect, cornerWidth: 2.8, cornerHeight: 2.8, transform: nil)

            // Small antenna stem + dot
            ctx.setLineWidth(1.35)
            ctx.move(to: CGPoint(x: 9.0, y: 12.5))
            ctx.addLine(to: CGPoint(x: 9.0, y: 14.8))
            ctx.strokePath()
            ctx.fillEllipse(in: CGRect(x: 7.75, y: 14.4, width: 2.5, height: 2.5))

            // Subtle side ears (snug against head)
            let leftEar = CGPath(roundedRect: CGRect(x: 1.2, y: 5.7, width: 1.5, height: 3.2), cornerWidth: 0.75, cornerHeight: 0.75, transform: nil)
            let rightEar = CGPath(roundedRect: CGRect(x: 15.3, y: 5.7, width: 1.5, height: 3.2), cornerWidth: 0.75, cornerHeight: 0.75, transform: nil)
            ctx.addPath(leftEar)
            ctx.addPath(rightEar)
            ctx.fillPath()

            if filled {
                // Solid filled head
                ctx.addPath(headPath)
                ctx.fillPath()

                // Cut out eyes + bold X mouth cleanly
                ctx.saveGState()
                ctx.setBlendMode(.clear)

                ctx.fillEllipse(in: CGRect(x: 5.35, y: 8.15, width: 2.1, height: 2.1))
                ctx.fillEllipse(in: CGRect(x: 10.55, y: 8.15, width: 2.1, height: 2.1))

                ctx.setLineWidth(1.45)
                ctx.move(to: CGPoint(x: 7.25, y: 4.15))
                ctx.addLine(to: CGPoint(x: 10.75, y: 6.55))
                ctx.move(to: CGPoint(x: 7.25, y: 6.55))
                ctx.addLine(to: CGPoint(x: 10.75, y: 4.15))
                ctx.strokePath()

                ctx.restoreGState()
            } else {
                // Crisp outline head
                ctx.setLineWidth(1.4)
                ctx.addPath(headPath)
                ctx.strokePath()

                // Solid dot eyes
                ctx.fillEllipse(in: CGRect(x: 5.55, y: 8.2, width: 1.9, height: 1.9))
                ctx.fillEllipse(in: CGRect(x: 10.55, y: 8.2, width: 1.9, height: 1.9))

                // Clean X mouth
                ctx.setLineWidth(1.3)
                ctx.move(to: CGPoint(x: 7.4, y: 4.25))
                ctx.addLine(to: CGPoint(x: 10.6, y: 6.45))
                ctx.move(to: CGPoint(x: 7.4, y: 6.45))
                ctx.addLine(to: CGPoint(x: 10.6, y: 4.25))
                ctx.strokePath()
            }

            return true
        }
        img.isTemplate = true
        return img
    }
}
