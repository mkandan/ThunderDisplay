import AppKit

/// Menu bar glyph: one Mac's screen in front of another's.
/// A template image, so macOS tints it for light, dark and highlighted menu bars.
func menuIcon() -> NSImage {
  let i = NSImage(size: NSSize(width: 20, height: 16), flipped: false) { _ in
    NSColor.black.set()
    let back = NSBezierPath(roundedRect: NSRect(x: 1.25, y: 5.75, width: 12.5, height: 9), xRadius: 2, yRadius: 2); back.lineWidth = 1.5; back.stroke()
    let front = NSRect(x: 6.5, y: 1, width: 13, height: 9.5)
    // Clear a gap around the front screen so the two stay distinct at small sizes.
    NSGraphicsContext.current?.compositingOperation = .clear
    NSBezierPath(roundedRect: front.insetBy(dx: -1.5, dy: -1.5), xRadius: 3.5, yRadius: 3.5).fill()
    NSGraphicsContext.current?.compositingOperation = .sourceOver
    NSBezierPath(roundedRect: front, xRadius: 2.25, yRadius: 2.25).fill()
    return true
  }
  i.isTemplate = true; i.accessibilityDescription = "ThunderDesk"; return i
}
