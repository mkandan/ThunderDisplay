import AppKit

/// Menu bar glyph: two screens joined by a cable. The filled one is the Mac being shown.
/// A template image, so macOS tints it for light, dark and highlighted menu bars.
func menuIcon() -> NSImage {
  let i = NSImage(size: NSSize(width: 24, height: 16), flipped: false) { _ in
    NSColor.black.set()
    let left = NSBezierPath(roundedRect: NSRect(x: 1.25, y: 7.25, width: 8.5, height: 7), xRadius: 1.5, yRadius: 1.5); left.lineWidth = 1.5; left.stroke()
    NSBezierPath(roundedRect: NSRect(x: 13.5, y: 6.5, width: 10, height: 8.5), xRadius: 2.25, yRadius: 2.25).fill()
    let c = NSBezierPath(); c.lineWidth = 1.5; c.lineJoinStyle = .round
    c.move(to: NSPoint(x: 5.5, y: 7)); c.line(to: NSPoint(x: 5.5, y: 4.25))
    c.appendArc(withCenter: NSPoint(x: 8, y: 4.25), radius: 2.5, startAngle: 180, endAngle: 270)
    c.line(to: NSPoint(x: 16, y: 1.75)); c.appendArc(withCenter: NSPoint(x: 16, y: 4.25), radius: 2.5, startAngle: 270, endAngle: 360)
    c.line(to: NSPoint(x: 18.5, y: 7)); c.stroke()
    return true
  }
  i.isTemplate = true; i.accessibilityDescription = "ThunderDesk"; return i
}
