import AppKit

/// Menu bar glyph, matching the app icon: an outlined screen top left, cabled down and across to a
/// filled screen bottom right (the Mac being shown). A template image, so macOS tints it for light,
/// dark and highlighted menu bars.
func menuIcon() -> NSImage {
  let i = NSImage(size: NSSize(width: 18, height: 16), flipped: true) { _ in
    NSColor.black.set()
    let other = NSBezierPath(roundedRect: NSRect(x: 0.75, y: 0.75, width: 8.5, height: 6), xRadius: 1.5, yRadius: 1.5)
    other.lineWidth = 1.5; other.stroke()
    NSBezierPath(roundedRect: NSRect(x: 7, y: 8.25, width: 11, height: 7.75), xRadius: 2.25, yRadius: 2.25).fill()
    let c = NSBezierPath(); c.lineWidth = 1.5
    c.move(to: NSPoint(x: 2.75, y: 7.25))
    c.appendArc(from: NSPoint(x: 2.75, y: 12.25), to: NSPoint(x: 7.5, y: 12.25), radius: 2.75)
    c.line(to: NSPoint(x: 7.5, y: 12.25)); c.stroke()
    return true
  }
  i.isTemplate = true; i.accessibilityDescription = "ThunderDisplay"; return i
}
