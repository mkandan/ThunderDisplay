import AppKit

/// Menu bar glyph: a desktop display with a lightning bolt on its screen.
/// A template image, so macOS tints it for light, dark and highlighted menu bars.
func menuIcon() -> NSImage {
  let i = NSImage(size: NSSize(width: 20, height: 16), flipped: false) { _ in
    NSColor.black.set()
    let screen = NSBezierPath(roundedRect: NSRect(x: 1.25, y: 3.75, width: 17.5, height: 11.5), xRadius: 2.5, yRadius: 2.5); screen.lineWidth = 1.5; screen.stroke()
    let foot = NSBezierPath(); foot.move(to: NSPoint(x: 6.5, y: 1)); foot.line(to: NSPoint(x: 13.5, y: 1)); foot.lineWidth = 1.5; foot.lineCapStyle = .round; foot.stroke()
    let b = NSBezierPath(); b.move(to: NSPoint(x: 11.2, y: 13.6))
    for p in [(6.9, 8.9), (9.5, 8.9), (8.8, 5.4), (13.1, 10.1), (10.5, 10.1)] { b.line(to: NSPoint(x: p.0, y: p.1)) }
    b.close(); b.lineJoinStyle = .round; b.lineWidth = 0.4; b.fill(); b.stroke()
    return true
  }
  i.isTemplate = true; i.accessibilityDescription = "ThunderDesk"; return i
}
