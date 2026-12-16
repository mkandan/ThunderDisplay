import AppKit

/// One labelled slider in the menu bar dropdown.
final class SliderRow: NSView {
  private let name = NSTextField(labelWithString: ""), value = NSTextField(labelWithString: ""), slider = NSSlider(value: 0, minValue: 0, maxValue: 1, target: nil, action: nil), badge = NSTextField(labelWithString: "STREAM"), link = NSImageView(), icon = NSImageView()
  private var movedAt = -1e9
  var onMove: (Double) -> Void = { _ in }
  init(stream: Bool = false) {
    super.init(frame: NSRect(x: 0, y: 0, width: 290, height: 46))
    name.font = .menuFont(ofSize: 13); name.lineBreakMode = .byTruncatingTail; name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal); name.setContentHuggingPriority(.defaultHigh, for: .horizontal)
    value.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular); value.textColor = .secondaryLabelColor
    link.image = NSImage(systemSymbolName: "link", accessibilityDescription: "Kept in sync"); link.symbolConfiguration = .init(pointSize: 10, weight: .medium); link.contentTintColor = .secondaryLabelColor
    icon.image = NSImage(systemSymbolName: stream ? "play.display" : "sun.max", accessibilityDescription: nil); icon.symbolConfiguration = .init(pointSize: 12, weight: .regular)
    badge.font = .systemFont(ofSize: 9, weight: .bold); badge.setContentCompressionResistancePriority(.required, for: .horizontal)
    slider.controlSize = .small; slider.isContinuous = true; slider.target = self; slider.action = #selector(moved)
    defer { if stream { value.leadingAnchor.constraint(greaterThanOrEqualTo: badge.trailingAnchor, constant: 6).isActive = true } }
    for v in [name, badge, link, value, icon, slider] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
    NSLayoutConstraint.activate([
      name.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 22), name.topAnchor.constraint(equalTo: topAnchor, constant: 4),
      link.leadingAnchor.constraint(equalTo: name.trailingAnchor, constant: 4), link.centerYAnchor.constraint(equalTo: name.centerYAnchor), link.widthAnchor.constraint(equalToConstant: 14),
      badge.leadingAnchor.constraint(equalTo: name.trailingAnchor, constant: 6), badge.firstBaselineAnchor.constraint(equalTo: name.firstBaselineAnchor),
      value.leadingAnchor.constraint(greaterThanOrEqualTo: link.trailingAnchor, constant: 6), value.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16), value.firstBaselineAnchor.constraint(equalTo: name.firstBaselineAnchor),
      icon.leadingAnchor.constraint(equalTo: name.leadingAnchor), icon.widthAnchor.constraint(equalToConstant: 16), icon.centerYAnchor.constraint(equalTo: slider.centerYAnchor),
      slider.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6), slider.trailingAnchor.constraint(equalTo: value.trailingAnchor), slider.topAnchor.constraint(equalTo: name.bottomAnchor, constant: 3)])
  }
  required init?(coder: NSCoder) { fatalError() }
  func show(_ s: Screen, on mac: String) {
    let on = s.level != nil
    name.stringValue = s.name; name.textColor = on ? .labelColor : .secondaryLabelColor; link.isHidden = !s.linked; slider.isEnabled = on; slider.alphaValue = on ? 1 : 0.4
    // The streamed desktop isn't a physical screen, so it gets its own icon, a badge and the accent colour.
    badge.isHidden = !s.stream; badge.textColor = on ? .controlAccentColor : .tertiaryLabelColor; slider.trackFillColor = s.stream ? .controlAccentColor : nil
    icon.contentTintColor = !on ? .tertiaryLabelColor : s.stream ? .controlAccentColor : .secondaryLabelColor
    slider.setAccessibilityLabel(s.stream ? "\(s.name) stream brightness, \(mac)" : "\(s.name) brightness, \(mac)"); slider.setAccessibilityHelp(on ? nil : s.reason.text)
    toolTip = s.stream ? "Darkens the streamed picture only. No screen's backlight changes." : s.linked ? "Kept in sync with the other Mac" : nil
    guard let v = s.level else { slider.doubleValue = 0; value.stringValue = s.reason.text; return }
    // While the knob is moving, reports of where it was a moment ago would pull it back.
    if nowMs() - movedAt > 1500 { slider.doubleValue = v }
    percent()
  }
  private func percent() { value.stringValue = "\(Int((slider.doubleValue * 100).rounded()))%" }
  @objc private func moved() { movedAt = nowMs(); percent(); onMove(slider.doubleValue) }
}

/// Keeps a block of sliders for both Macs at the top of a menu. Rows come and go while the menu is open.
final class SliderMenu: NSObject, NSMenuDelegate {
  private let link: ScreenLink, menu: NSMenu, base: Int
  private var items: [(key: String, item: NSMenuItem)] = []
  init(_ link: ScreenLink, in menu: NSMenu, at base: Int = 0) {
    self.link = link; self.menu = menu; self.base = base; super.init()
    menu.delegate = self; link.changed = { [weak self] in self?.update() }; update()
  }
  func menuWillOpen(_ m: NSMenu) { link.menu(open: true) }
  func menuDidClose(_ m: NSMenu) { link.menu(open: false) }
  private func update() {
    var want: [(key: String, item: NSMenuItem)] = []
    let old = Dictionary(uniqueKeysWithValues: items.map { ($0.key, $0.item) })
    func item(_ key: String, _ make: () -> NSMenuItem) -> NSMenuItem { let i = old[key] ?? make(); want.append((key, i)); return i }
    for (mine, mac, rows) in [(true, link.macName, link.myRows), (false, link.theirName, link.theirRows)] where !rows.isEmpty {
      item("\(mine)") { .sectionHeader(title: "") }.title = mac
      for s in rows {
        // Keyed by screen, so a row being dragged survives another one appearing.
        let i = item("\(mine) \(s.id) \(s.stream ? "" : s.name)") { let i = NSMenuItem(), r = SliderRow(stream: s.stream), id = s.id; r.onMove = { [weak link] in link?.move(mine: mine, id, $0) }; i.view = r; return i }
        (i.view as! SliderRow).show(s, on: mac)
      }
    }
    _ = item("end") { .separator() }
    for (k, i) in items where !want.contains(where: { $0.key == k }) { menu.removeItem(i) }
    for (n, w) in want.enumerated() {
      let at = menu.index(of: w.item); if at == base + n { continue }
      if at >= 0 { menu.removeItem(w.item) }; menu.insertItem(w.item, at: base + n)
    }
    items = want
  }
}
