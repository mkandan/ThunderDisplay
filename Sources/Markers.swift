import AppKit
import SwiftUI

enum Pref {
  static let tab = "markTab", card = "markCard", corner = "markCorner", name = "markName", roomy = "roomy", full = "fullSharpness", sync = "syncBrightness", overview = "markOverview"
  static func register() { UserDefaults.standard.register(defaults: [tab: true, card: false, corner: false, name: "MacBook Pro", roomy: true, full: true, sync: false, overview: true]) }
  static func on(_ k: String) -> Bool { UserDefaults.standard.bool(forKey: k) }
  static var label: String { let s = (UserDefaults.standard.string(forKey: name) ?? "").trimmingCharacters(in: .whitespaces); return s.isEmpty ? "Other Mac" : s }
}

/// Labels drawn by the viewer over the streamed desktop, so this Mac's own desktops never show them.
/// Clicks pass straight through to the other Mac.
final class MarkerView: NSView {
  private let tab = Pill(size: 12, dot: true), corner = Pill(size: 12, dot: true), card = Pill(size: 22, dot: false)
  private let big = BigName(); private var overview = false
  private var live = false, fade: DispatchWorkItem?
  var fps = 0 { didSet { if fps != oldValue { needsLayout = true } } }
  override init(frame: NSRect) {
    super.init(frame: frame); wantsLayer = true
    tab.corners = [.layerMinXMaxYCorner, .layerMaxXMaxYCorner]; corner.radius = 8; card.radius = 20; card.symbol = "laptopcomputer"
    for v in [tab, corner, card] { addSubview(v) }
    big.alphaValue = 0; addSubview(big)
  }
  required init?(coder: NSCoder) { fatalError() }
  override var isFlipped: Bool { true }
  override func hitTest(_ p: NSPoint) -> NSView? { nil }
  func update(live l: Bool) { if l && !live { live = l; arrive() } else { live = l }; needsLayout = true }
  override func layout() {
    super.layout()
    let n = Pref.label
    tab.isHidden = !Pref.on(Pref.tab); corner.isHidden = !Pref.on(Pref.corner) || !live; card.isHidden = !Pref.on(Pref.card) || !live
    big.frame = bounds; big.text = n
    tab.text = n; corner.text = "\(n) · \(fps) fps"; card.text = n
    let t = tab.fit(), c = corner.fit(), k = card.fit()
    tab.frame = NSRect(x: ((bounds.width - t.width) / 2).rounded(), y: 0, width: t.width, height: t.height)
    corner.frame = NSRect(x: 14, y: bounds.height - c.height - 14, width: c.width, height: c.height)
    card.frame = NSRect(x: ((bounds.width - k.width) / 2).rounded(), y: ((bounds.height - k.height) / 2).rounded(), width: k.width, height: k.height)
  }
  /// Mission Control shrinks this desktop to a thumbnail where the tab is unreadable, so fill it with the name.
  func setOverview(_ on: Bool) {
    let want = on && Pref.on(Pref.overview); guard want != overview else { return }; overview = want
    NSAnimationContext.runAnimationGroup { c in c.duration = 0.15; c.timingFunction = CAMediaTimingFunction(controlPoints: 0.23, 1, 0.32, 1); big.animator().alphaValue = want ? 1 : 0 }
  }
  /// The card is already visible while the desktop slides in; leave() resets it out of sight.
  func leave() { fade?.cancel(); card.layer?.removeAllAnimations(); card.alphaValue = 1 }
  func arrive() {
    fade?.cancel(); card.alphaValue = 1
    let w = DispatchWorkItem { [weak self] in NSAnimationContext.runAnimationGroup { c in c.duration = 0.25; c.timingFunction = CAMediaTimingFunction(controlPoints: 0.23, 1, 0.32, 1); self?.card.animator().alphaValue = 0 } }
    fade = w; DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: w)
  }
}

/// True while Mission Control is open: WindowManager covers the screen with a shield window at level 19.
/// Uses only the owner and level, which need no Screen Recording permission.
func missionControlOpen() -> Bool {
  guard let l = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return false }
  return l.contains { ($0["kCGWindowLayer"] as? Int) == 19 && ($0["kCGWindowOwnerName"] as? String) == "WindowManager" }
}

private final class BigName: NSView {
  private let label = NSTextField(labelWithString: "")
  var text = "" { didSet { if text != oldValue { needsLayout = true } } }
  init() { super.init(frame: .zero); wantsLayer = true; layer?.backgroundColor = NSColor.black.withAlphaComponent(0.55).cgColor; label.textColor = .white; label.alignment = .center; addSubview(label) }
  required init?(coder: NSCoder) { fatalError() }
  override func layout() {
    super.layout(); guard bounds.width > 0, !text.isEmpty else { return }
    // As large as fits in 80% of the width, so long names still show whole.
    let unit = (text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 100, weight: .bold)])
    label.font = .systemFont(ofSize: min(bounds.width * 0.8 / unit.width, bounds.height * 0.45 / unit.height) * 100, weight: .bold)
    label.stringValue = text; label.sizeToFit()
    label.setFrameOrigin(NSPoint(x: (bounds.width - label.frame.width) / 2, y: (bounds.height - label.frame.height) / 2))
  }
}

private final class Pill: NSView {
  private let label = NSTextField(labelWithString: ""), icon = NSImageView(), dotLayer = CALayer(), hasDot: Bool, size: CGFloat
  var text = "" { didSet { if text != oldValue { label.stringValue = text } } }
  var radius: CGFloat = 9 { didSet { layer?.cornerRadius = radius } }
  var corners: CACornerMask = [] { didSet { layer?.maskedCorners = corners } }
  var symbol: String? { didSet { icon.image = symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 44, weight: .regular)) } } }
  init(size: CGFloat, dot: Bool) {
    self.size = size; hasDot = dot; super.init(frame: .zero); wantsLayer = true
    layer?.backgroundColor = NSColor.black.withAlphaComponent(dot ? 1 : 0.85).cgColor; layer?.cornerRadius = radius
    label.font = NSFont.monospacedDigitSystemFont(ofSize: size, weight: .semibold); label.textColor = .white; icon.contentTintColor = .white
    dotLayer.backgroundColor = NSColor(srgbRed: 1, green: 0.62, blue: 0.26, alpha: 1).cgColor; dotLayer.cornerRadius = 4
    addSubview(label); addSubview(icon); if dot { layer?.addSublayer(dotLayer) }
  }
  required init?(coder: NSCoder) { fatalError() }
  override var isFlipped: Bool { true }
  func fit() -> NSSize {
    label.sizeToFit(); let l = label.frame.size
    CATransaction.begin(); CATransaction.setDisableActions(true); defer { CATransaction.commit() }
    if hasDot {
      label.setFrameOrigin(NSPoint(x: 28, y: 4)); dotLayer.frame = CGRect(x: 14, y: 4 + (l.height - 8) / 2, width: 8, height: 8)
      return NSSize(width: ceil(l.width) + 42, height: ceil(l.height) + 8)
    }
    let i = icon.image?.size ?? .zero, w = max(l.width, i.width) + 72
    icon.frame = NSRect(x: (w - i.width) / 2, y: 26, width: i.width, height: i.height); label.setFrameOrigin(NSPoint(x: (w - l.width) / 2, y: 26 + i.height + 12))
    return NSSize(width: ceil(w), height: ceil(26 + i.height + 12 + l.height + 24))
  }
}

struct SettingsView: View {
  @AppStorage(Pref.tab) var tab = true
  @AppStorage(Pref.card) var card = false
  @AppStorage(Pref.corner) var corner = false
  @AppStorage(Pref.overview) var overview = true
  @AppStorage(Pref.name) var name = "MacBook Pro"
  @AppStorage(Pref.roomy) var roomy = true
  @AppStorage(Pref.full) var full = true
  @AppStorage(Pref.sync) var sync = false
  let sizeChanged: () -> Void, syncChanged: () -> Void, shortcuts: () -> Void
  var body: some View {
    Form {
      Section("Markers on the streamed desktop") {
        TextField("Name", text: $name)
        Toggle(isOn: $tab) { Text("Tab"); Text("Name at the top center, always visible") }
        Toggle(isOn: $card) { Text("Arrival card"); Text("Large name that fades a second after you swipe in") }
        Toggle(isOn: $overview) { Text("Large name in Mission Control"); Text("Fills this desktop's preview with its name") }
        Toggle(isOn: $corner) { Text("Corner tag"); Text("Name and frame rate, bottom left. The rate drops when nothing is moving.") }
      }
      Section("Desktop size") {
        Picker("Size", selection: $roomy) { Text("Match this Mac").tag(true); Text("Larger text, faster").tag(false) }.onChange(of: roomy) { sizeChanged() }
        Toggle(isOn: $full) { Text("Full sharpness"); Text("Turn off for smoother motion with softer text") }.disabled(!roomy).onChange(of: full) { sizeChanged() }
      }
      Section("Brightness") {
        Toggle(isOn: $sync) { Text("Keep both Macs in sync"); Text("When off, each Mac's brightness keys change only its own screen") }.onChange(of: sync) { syncChanged() }
      }
      Section("Keyboard") {
        LabeledContent { Button("Allow…", action: shortcuts) } label: { Text("Send ⌘Tab and ⌘Space to the other Mac"); Text("Needs Accessibility permission on this Mac") }
        LabeledContent("Settings", value: "⌃⌥⌘ ,"); LabeledContent("Full screen", value: "⌃⌥⌘ F"); LabeledContent("Quit", value: "⌃⌥⌘ Q")
      }
    }.formStyle(.grouped).frame(width: 460).fixedSize(horizontal: false, vertical: true)
  }
}
