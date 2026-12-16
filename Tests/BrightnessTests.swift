// Runs without the other Mac and without changing any real screen: ./test.sh [folder for menu images] [--popup]
import AppKit

final class Fake {
  let lock = NSLock()
  var screens: [ScreenHardware.Found], level: [UInt32: Double], slow: Set<UInt32> = [], better = true, accepts = true, laptop = true, lid = false, writes: [(UInt32, Double)] = [], slowDelay: UInt32 = 50_000, reads = 0
  init(_ s: [ScreenHardware.Found], _ l: [UInt32: Double], slow: Set<UInt32> = []) { screens = s; level = l; self.slow = slow }
  func locked<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }
  var hw: ScreenHardware {
    ScreenHardware(find: { self.locked { (self.screens, self.laptop, self.lid) } },
      read: { id in self.locked { self.reads += 1; return self.slow.contains(id) ? nil : self.level[id] } }, write: { id, v in self.locked { self.put(id, v) } },
      slowRead: { id in precondition(!Thread.isMainThread); usleep(self.slowDelay); return self.locked { self.better ? (self.level[id], .none) : (nil, .needsBetterDisplay) } },
      slowWrite: { id, v in precondition(!Thread.isMainThread); usleep(self.slowDelay); return self.locked { self.put(id, v) } })
  }
  private func put(_ id: UInt32, _ v: Double) -> Bool { writes.append((id, v)); if accepts { level[id] = v }; return accepts }
}
var failures = 0
func check(_ ok: Bool, _ what: String, line: Int = #line) { print(ok ? "ok    " : "FAIL  ", what, ok ? "" : "(line \(line))"); if !ok { failures += 1 } }
func spin(_ s: Double) { RunLoop.main.run(until: Date(timeIntervalSinceNow: s)) }
func until(_ s: Double = 4, _ f: () -> Bool) -> Bool { let end = nowMs() + s * 1000; while nowMs() < end { if f() { return true }; spin(0.01) }; return f() }
extension Array where Element == Screen { subscript(id id: UInt32) -> Screen? { first { $0.id == id } } }

@main enum Tests {
  static func main() {
    setvbuf(stdout, nil, _IONBF, 0); NSApplication.shared.setActivationPolicy(.accessory)
    if CommandLine.arguments.contains("--real") { realScreens(); exit(failures == 0 ? 0 : 1) }
    UserDefaults.standard.removeObject(forKey: "peerName")
    lid(); wire(); connection(); latest(); hardware(); pair(); sync(); stream(); shader()
    if let dir = CommandLine.arguments.dropFirst().first { render(dir, popup: CommandLine.arguments.contains("--popup")) }
    UserDefaults.standard.removeObject(forKey: "peerName")
    print(failures == 0 ? "all passed" : "\(failures) FAILED"); exit(failures == 0 ? 0 : 1)
  }
  static let builtin = ScreenHardware.Found(id: 1, name: "Built-in Display", builtin: true), dell = ScreenHardware.Found(id: 2, name: "DELL U4025QW", builtin: false)

  /// Lists this Mac's real screens, nudges each one for a moment and puts it back.
  static func realScreens() {
    let s = Screens(); var list: [Screen] = []; s.onChange = { l in DispatchQueue.main.async { list = l } }; s.watch("menu", true)
    _ = until { !list.isEmpty && !list.contains { $0.reason == .reading } }; let before = list
    for r in before { print("      \(r.name) id=\(r.id) level=\(r.level.map { "\($0)" } ?? r.reason.text)") }
    func now(_ r: Screen) -> Double? { ScreenHardware.real.read(r.id) ?? { let g = DispatchSemaphore(value: 0); var v: Double?; DispatchQueue.global().async { v = ScreenHardware.real.slowRead(r.id).0; g.signal() }; g.wait(); return v }() }
    for r in before { guard let v = r.level else { continue }
      let t = v > 0.5 ? v - 0.05 : v + 0.05
      s.set(r.id, t, announce: false); spin(1.2); check(abs((now(r) ?? -1) - t) < 0.02, "\(r.name) moved to \(t)"); for o in before where o.id != r.id && o.level != nil { check(abs((now(o) ?? -1) - o.level!) < 0.01, "  \(o.name) didn't") }
      s.set(r.id, v, announce: false); spin(1.2); check(abs((now(r) ?? -1) - v) < 0.01, "\(r.name) is back at \(v)") }
  }

  static func wire() {
    let l = [Screen(id: 1, name: "Built-in Display", builtin: true, level: 0, linked: true), Screen(id: 7, name: "Ünï ’\u{1F5A5}", builtin: false, level: nil, reason: .needsBetterDisplay)]
    let d = ScreenLink.listMessage("Mani’s Mac", l), back = ScreenLink.parseList(d)
    check(back?.0 == "Mani’s Mac" && back?.1 == l, "screen list survives the trip")
    check((0..<d.count).allSatisfy { ScreenLink.parseList(d.prefix($0)) == nil }, "every truncated list is refused")
    var p = Packer(); p.u(4); p.s("M"); p.u(.max); check(ScreenLink.parseList(p.d) == nil, "absurd screen count is refused")
    p = Packer(); p.u(4); p.u(.max); check(ScreenLink.parseList(p.d) == nil, "absurd text length is refused")
    check(ScreenLink.parseList(ScreenLink.listMessage("M", [l[0], l[0]])) == nil, "duplicate screens are refused")
    for v in [Double.nan, .infinity, -0.1, 1.1] { check(ScreenLink.parseList(ScreenLink.listMessage("M", [Screen(id: 1, name: "a", builtin: true, level: v)]))?.1[0].level == nil, "level \(v) isn't shown") }
    p = Packer(); p.u(4); p.s("a\nb\u{0}c"); p.u(1); p.u(3); p.u(0); p.u(999); p.f(-1); p.s("x")
    let odd = ScreenLink.parseList(p.d); check(odd?.0 == "abc" && odd?.1[0].reason == Screen.Reason.none, "control characters go, unknown reasons are tolerated")
    var seed = SystemRandomNumberGenerator(); for _ in 0..<20_000 { var r = randomBytes(Int.random(in: 0...120, using: &seed)); if r.count > 4 { r.replaceSubrange(0..<4, with: [4, 0, 0, 0]) }; _ = ScreenLink.parseList(r) }
    check(true, "20,000 random lists don't crash it")
    for i in 0...9 { check(!Screen.Reason(rawValue: UInt32(i))!.text.isEmpty, "reason \(i) has text") }
  }
  static func connection() {
    var f: [Int32] = [0, 0]; socketpair(AF_UNIX, SOCK_STREAM, 0, &f); let a = Conn(fd: f[0]), b = Conn(fd: f[1])
    let raw: [UInt8] = [3, 0, 0, 0, 200, 9, 9, 9]; _ = raw.withUnsafeBytes { Darwin.send(f[0], $0.baseAddress!, 8, 0) }
    a.send(.brightness, ScreenLink.setMessage(1, 0.5)); let h = b.header()
    check(h?.0 == .brightness && b.body(h!.1) == ScreenLink.setMessage(1, 0.5), "an unknown message type is skipped, not fatal")
    let huge: [UInt8] = [0, 0, 0, 0xff, 200]; _ = huge.withUnsafeBytes { Darwin.send(f[0], $0.baseAddress!, 5, 0) }
    check(b.header() == nil, "a huge unknown message ends the connection")
  }
  static func latest() {
    var got: [Double] = [], n = 0; let lock = NSLock(), q = DispatchQueue(label: "t")
    let l = Latest<Int>(q, gap: 0.05) { _, v in lock.lock(); got.append(v); lock.unlock() }
    let t0 = nowMs(); while nowMs() - t0 < 500 { n += 1; l.put(1, Double(n)); usleep(2000) }
    spin(0.2); lock.lock(); check(got.last == Double(n) && got.count <= 12 && got == got.sorted(), "\(n) moves in 0.5 s became \(got.count) writes, newest last"); lock.unlock()
  }
  static func hardware() {
    let f = Fake([builtin, dell], [1: 0.4, 2: 0.7], slow: [2]), s = Screens(f.hw); var list: [Screen] = []; s.onChange = { l in DispatchQueue.main.async { list = l } }
    s.watch("menu", true)
    check(until { list.count == 2 } && list[0].level == 0.4 && list[1].reason == .reading, "built-in level shows at once, slow monitor says Reading…")
    check(until { list[id: 2]?.level == 0.7 }, "monitor level follows")
    f.locked { f.level[1] = 0.9 }; check(until { list[id: 1]?.level == 0.9 }, "a change made elsewhere is followed")
    s.set(1, 0.2, announce: true); check(until { f.locked { f.level[1] } == 0.2 } && f.locked { f.level[2] } == 0.7, "a slider changes only its own screen")
    f.locked { f.writes = [] }; for i in 1...100 { s.set(2, Double(i) / 100, announce: true); usleep(3000) }
    check(until { f.locked { f.level[2] } == 1 } && f.locked { f.writes.count } < 10, "dragging a slow monitor made \(f.locked { f.writes.count }) writes, ending at 100%")
    check(list[id: 2]?.level ?? 0 > 0.9, "shown level keeps up"); spin(3); check(list[id: 2]?.level == 1, "and doesn't jump back")
    f.locked { f.writes = [] }; for v in [Double.nan, -1, 2] { s.set(1, v, announce: true) }; s.set(99, 0.5, announce: true); s.set(0, 0.5, announce: true); spin(0.3)
    check(f.locked { f.writes.isEmpty }, "bad levels and unknown screens write nothing")
    f.locked { f.better = false }; check(until(5) { list[id: 2]?.reason == .needsBetterDisplay }, "monitor without BetterDisplay says so")
    f.locked { f.screens = [dell]; f.lid = true }; check(until { list[id: 0]?.reason == .lidClosed }, "closed lid is a disabled row")
    f.locked { f.screens = [builtin]; f.lid = false }; check(until { list.count == 1 && list[id: 1]?.level == 0.2 }, "unplugged monitor goes, opened lid returns")
    f.locked { f.accepts = false }; s.set(1, 0.6, announce: true); check(until { list[id: 1]?.reason == .refused }, "a refused change is shown")
    f.locked { f.accepts = true }; check(until(6) { list[id: 1]?.level == 0.2 }, "and the slider can be tried again a few seconds later")
    s.watch("menu", false); spin(0.3); let n = f.locked { f.reads }; spin(1.2); check(f.locked { f.reads } == n, "nothing is polled while menus are closed")
  }
  /// Two links joined in memory, as if by the cable.
  final class Pair {
    let air = Fake([builtin, dell], [1: 0.5, 2: 0.8], slow: [2]), pro = Fake([builtin], [1: 0])
    let viewer: ScreenLink, host: ScreenLink; var toHost: [Data] = [], toViewer: [Data] = [], hostExtra: (Data) -> Void = { _ in }, viewerExtra: (Data) -> Void = { _ in }, oldHost = false, oldViewer = false
    init() {
      viewer = ScreenLink(Screens(air.hw), host: false); host = ScreenLink(Screens(pro.hw), host: true); viewer.macName = "MacBook Air"; host.macName = "MacBook Pro"
      viewer.send = { [weak self] d in DispatchQueue.main.async { guard let self else { return }; self.toHost.append(d); if !self.oldHost, !self.host.receive(d) { self.hostExtra(d) } } }
      host.send = { [weak self] d in DispatchQueue.main.async { guard let self else { return }; self.toViewer.append(d); if !self.oldViewer, !self.viewer.receive(d) { self.viewerExtra(d) } } }
    }
    func plug() { viewer.connect(); if !oldHost { host.connect() } }
    func unplug() { viewer.disconnect(); host.disconnect() }
  }
  static func kinds(_ d: [Data]) -> Set<UInt32> { Set(d.map { var u = Unpacker($0); return u.u() }) }
  static func pair() {
    let p = Pair(); check(p.viewer.theirRows.map(\.reason) == [.notConnected], "before connecting the other Mac says Not connected")
    p.viewer.menu(open: true); p.plug(); check(until { p.viewer.peer == .ready && p.host.peer == .ready && p.host.theirs.count == 2 && p.viewer.theirs.count == 1 }, "both Macs list each other's screens")
    check(p.viewer.theirRows[0].level == 0, "the Pro's panel at minimum reads 0%")
    p.viewer.move(mine: false, 1, 0.3); check(until { p.pro.locked { p.pro.level[1] } == 0.3 } && p.air.locked { p.air.writes.isEmpty }, "viewer's slider moves only the host's panel")
    check(until { p.viewer.theirRows[0].level == 0.3 }, "and the new level comes back")
    p.pro.locked { p.pro.level[1] = 0.6 }; check(until { p.viewer.theirRows[0].level == 0.6 }, "a key press on the host is followed while the menu is open")
    p.host.menu(open: true); p.host.move(mine: false, 2, 0.25); check(until { p.air.locked { p.air.level[2] } == 0.25 } && p.air.locked { p.air.level[1] } == 0.5, "host's slider moves only the viewer's monitor")
    p.pro.locked { p.pro.screens.append(.init(id: 5, name: "LG", builtin: false)); p.pro.level[5] = 0.1 }; check(until { p.viewer.theirs.count == 2 }, "a monitor plugged into the host appears")
    p.unplug(); check(p.viewer.theirRows.allSatisfy { $0.level == nil && $0.reason == .notConnected } && p.viewer.theirRows.count == 2, "unplugged cable greys the rows out")
    p.viewer.move(mine: false, 1, 0.9); spin(0.3); check(p.pro.locked { p.pro.level[1] } == 0.6, "and they do nothing")
    p.plug(); check(until { p.viewer.theirRows[0].level == 0.6 }, "reconnecting brings them back")
    let w = p.pro.locked { p.pro.writes.count }; for d in [Data([5, 0, 0, 0]), ScreenLink.setMessage(1, .nan), ScreenLink.setMessage(1, 7), ScreenLink.setMessage(77, 0.5), ScreenLink.setMessage(1, 0.5) + [0], Data([6, 0, 0, 0, 9, 0, 0, 0]), Data([250, 0, 0, 0])] { check(p.host.receive(d), "bad message is swallowed") }
    spin(0.3); check(p.pro.locked { p.pro.writes.count } == w, "and changes nothing"); check(!p.host.receive(Data([2, 0])) && !p.host.receive(BrightnessSync.message(2, 0.5)), "sync's own messages pass through")

    let o = Pair(); o.oldHost = true; o.viewer.menu(open: true); o.plug(); spin(4.3); o.viewer.move(mine: false, 1, 0.5); spin(0.2)
    check(o.toHost.isEmpty && o.viewer.theirRows[0].reason == .oldApp, "an older host is sent nothing new and the row says to update it")
    let v = Pair(); v.oldViewer = true; v.plug(); spin(4.3); check(kinds(v.toViewer) == [4] && v.host.theirRows[0].reason == .oldApp, "an older viewer only gets lists, which it ignores")
  }
  static func stream() {
    UserDefaults.standard.removeObject(forKey: "streamLevel")
    let p = Pair(); var drawn: [Double] = []; p.viewer.startStream(name: { "MacBook Pro" }) { drawn.append($0) }
    check(drawn == [1] && p.viewer.myRows.last?.reason == .notStreaming && p.host.myRows.isEmpty, "stream row starts at 100%, greyed out, and only on the viewer")
    p.viewer.move(mine: true, Screen.streamID, 0.2); check(drawn == [1], "and can't be moved yet")
    p.plug(); p.viewer.streaming = true; p.viewer.menu(open: true); p.host.menu(open: true); _ = until { p.host.theirs.last?.stream == true }
    p.viewer.move(mine: true, Screen.streamID, 0.5); check(drawn.last == 0.5 && until { p.host.theirs.last?.level == 0.5 }, "stream slider darkens the picture and the host's menu follows")
    p.host.move(mine: false, Screen.streamID, 0.7); check(until { drawn.last == 0.7 }, "the host's menu can move it too")
    let n = drawn.count; p.viewer.move(mine: false, Screen.streamID, 0.1); _ = p.viewer.receive(ScreenLink.setMessage(Screen.streamID, .nan)); spin(0.3)
    check(drawn.count == n && p.air.locked { p.air.writes.isEmpty } && p.pro.locked { p.pro.writes.isEmpty }, "no physical screen changes, and bad levels are ignored")
    p.viewer.streaming = false; check(p.viewer.myRows.last?.level == nil, "stream row greys out when the stream stops")
    let again = ScreenLink(Screens(p.air.hw), host: false); again.startStream(name: { "" }) { _ in }; check(again.streamLevel == 0.7, "level is remembered"); UserDefaults.standard.removeObject(forKey: "streamLevel")
  }
  /// Draws one mid-grey frame through the viewer's real shader.
  static func shader() {
    let dev = MTLCreateSystemDefaultDevice()!, lib = try! dev.makeLibrary(source: shaderSrc, options: nil), d = MTLRenderPipelineDescriptor()
    d.vertexFunction = lib.makeFunction(name: "vs"); d.fragmentFunction = lib.makeFunction(name: "fs"); d.colorAttachments[0].pixelFormat = .bgra8Unorm
    let pso = try! dev.makeRenderPipelineState(descriptor: d)
    func tex(_ f: MTLPixelFormat, _ b: [UInt8]) -> MTLTexture { let t = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: f, width: 1, height: 1, mipmapped: false); t.usage = [.shaderRead, .renderTarget]; let x = dev.makeTexture(descriptor: t)!; x.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: b, bytesPerRow: 4); return x }
    func draw(_ v: Double) -> Int {
      let out = tex(.bgra8Unorm, [0, 0, 0, 0]), p = MTLRenderPassDescriptor(), cb = dev.makeCommandQueue()!.makeCommandBuffer()!; p.colorAttachments[0].texture = out; p.colorAttachments[0].loadAction = .clear; p.colorAttachments[0].storeAction = .store
      let e = cb.makeRenderCommandEncoder(descriptor: p)!; var s = SIMD2<Float>(1, 1), g = Renderer.gain(v)
      e.setRenderPipelineState(pso); e.setVertexBytes(&s, length: 8, index: 0); e.setFragmentBytes(&g, length: 4, index: 0); e.setFragmentTexture(tex(.r8Unorm, [235]), index: 0); e.setFragmentTexture(tex(.rg8Unorm, [128, 128]), index: 1)
      e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3); e.endEncoding(); cb.commit(); cb.waitUntilCompleted()
      var px = [UInt8](repeating: 0, count: 4); out.getBytes(&px, bytesPerRow: 4, from: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0); return Int(px[0])
    }
    let (a, b, c) = (draw(1), draw(0.5), draw(0)); check(a == 255 && abs(b - 147) <= 1 && abs(c - 38) <= 1, "white draws as \(a) at 100%, \(b) at 50%, \(c) at 0%")
  }
  /// The Dell on the viewer and the host's panel are the synced pair, wired as in Client and Host.
  static func sync() {
    let p = Pair(); var syncOn = false; p.plug()
    p.host.screens.onLinkedMove = { v in DispatchQueue.main.async { if syncOn { p.host.post(BrightnessSync.message(2, v)) } } }
    p.viewer.screens.onLinkedMove = { v in DispatchQueue.main.async { p.viewer.post(BrightnessSync.message(2, v)) } }
    p.hostExtra = { d in var u = Unpacker(d); if u.u() == 2, syncOn { p.host.screens.set(1, u.f(), announce: false) } }
    p.viewerExtra = { d in var u = Unpacker(d); if u.u() == 2 { p.viewer.screens.set(2, u.f(), announce: false) } }
    _ = until { p.viewer.peer == .ready && p.host.peer == .ready }; p.viewer.menu(open: true); _ = until { p.viewer.mine[id: 2]?.level != nil }
    p.viewer.move(mine: true, 2, 0.4); spin(0.6); check(p.pro.locked { p.pro.level[1] } == 0, "sync off: the Dell's slider leaves the host alone")
    syncOn = true; p.host.screens.link { $0.builtin }; p.viewer.screens.link { $0.id == 2 }
    p.viewer.move(mine: true, 2, 0.6); check(until { p.pro.locked { p.pro.level[1] } == 0.6 }, "sync on: the Dell's slider moves the host's panel too")
    p.viewer.move(mine: false, 1, 0.3); check(until { p.air.locked { p.air.level[2] } == 0.3 }, "sync on: the host panel's slider moves the Dell too")
    check(p.air.locked { p.air.level[1] } == 0.5, "sync on: the Air's own panel stays independent")
    check(until { p.viewer.mine[id: 2]?.linked == true && p.viewer.theirRows[0].linked }, "both are marked as linked")
    let n = (p.toHost + p.toViewer).filter { var u = Unpacker($0); return u.u() == 2 }.count; spin(1.5)
    check((p.toHost + p.toViewer).filter { var u = Unpacker($0); return u.u() == 2 }.count == n, "levels don't echo back and forth")
  }

  static func menu(_ p: Pair) -> (NSMenu, SliderMenu) {
    let m = NSMenu(); let s = SliderMenu(p.viewer, in: m); m.addItem(withTitle: "Keep Brightness in Sync", action: #selector(NSApplication.hide(_:)), keyEquivalent: ""); m.addItem(withTitle: "Settings…", action: #selector(NSApplication.hide(_:)), keyEquivalent: ""); m.addItem(.separator()); m.addItem(withTitle: "Quit ThunderDisplay", action: #selector(NSApplication.hide(_:)), keyEquivalent: "")
    return (m, s)
  }
  /// Draws the real rows off screen on menu-coloured backgrounds; --popup also opens the real menu for a moment and captures it.
  static func render(_ dir: String, popup: Bool) {
    let p = Pair(); p.viewer.startStream(name: { "MacBook Pro" }) { _ in }; let (m, s) = menu(p); p.plug(); p.viewer.streaming = true; p.viewer.move(mine: true, Screen.streamID, 0.9); s.menuWillOpen(m); _ = until { p.viewer.mine[id: 2]?.level != nil && p.viewer.peer == .ready }
    let views = { m.items.compactMap { $0.view as? SliderRow } }
    check(views().count == 4 && m.items.last?.title == "Quit ThunderDisplay", "menu has four sliders above the usual items")
    let keep = views()[1]; p.air.locked { p.air.screens = [dell]; p.air.lid = true }; _ = until { p.viewer.mine[id: 0] != nil }
    check(views().contains { $0 === keep } && views().count == 4, "a row survives another screen changing")
    p.air.locked { p.air.screens = [builtin, dell]; p.air.lid = false }; _ = until { p.viewer.mine[id: 1]?.level != nil }
    if popup { for dark in [false, true] { real(m, dark, "\(dir)/popup-\(dark ? "dark" : "light").png") }; s.menuWillOpen(m) }
    let live = NSImage.stack(m)
    p.unplug(); p.viewer.streaming = false; p.air.locked { p.air.screens = [dell]; p.air.lid = true; p.air.better = false }; _ = until(5) { p.viewer.mine[id: 2]?.reason == .needsBetterDisplay }
    let off = NSImage.stack(m)
    let w = live[0].size.width, h = max(live[0].size.height, off[0].size.height), out = NSImage(size: NSSize(width: w * 4 + 100, height: h + 40))
    out.lockFocus(); NSColor(white: 0.55, alpha: 1).setFill(); NSRect(origin: .zero, size: out.size).fill()
    for (i, im) in (live + off).enumerated() { im.draw(at: NSPoint(x: 20 + CGFloat(i) * (w + 20), y: 20 + h - im.size.height), from: .zero, operation: .sourceOver, fraction: 1) }
    out.unlockFocus(); try! NSBitmapImageRep(data: out.tiffRepresentation!)!.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "\(dir)/rows.png"))
  }
  static func real(_ m: NSMenu, _ dark: Bool, _ path: String) {
    NSApp.appearance = NSAppearance(named: dark ? .darkAqua : .aqua); m.appearance = NSApp.appearance
    let t = Timer(timeInterval: 0.6, repeats: false) { _ in
      let me = ProcessInfo.processInfo.processIdentifier, all = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[CFString: Any]] ?? []
      if let n = all.first(where: { $0[kCGWindowOwnerPID] as? Int32 == me })?[kCGWindowNumber] as? Int { let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture"); p.arguments = ["-x", "-o", "-l\(n)", path]; try? p.run(); p.waitUntilExit() }
      m.cancelTracking()
    }
    RunLoop.main.add(t, forMode: .common); m.popUp(positioning: nil, at: NSPoint(x: 300, y: 900), in: nil)
  }
}
extension NSImage {
  static func stack(_ m: NSMenu) -> [NSImage] {
    [NSAppearance.Name.aqua, .darkAqua].map { name in
      let box = NSView(), width: CGFloat = 290; var y: CGFloat = 6; box.wantsLayer = true
      let w = NSWindow(contentRect: NSRect(x: -9000, y: -9000, width: width, height: 600), styleMask: .borderless, backing: .buffered, defer: false); w.appearance = NSAppearance(named: name)
      final class Flip: NSView { override var isFlipped: Bool { true } }
      let f = Flip(); f.frame = NSRect(x: 0, y: 0, width: width, height: 600)
      var homes: [(NSMenuItem, NSView)] = []
      for i in m.items where !i.isHidden {
        if let v = i.view { homes.append((i, v)); i.view = nil; v.frame.origin = NSPoint(x: 0, y: y); f.addSubview(v); y += v.frame.height; continue }
        if i.isSeparatorItem { let b = NSBox(frame: NSRect(x: 14, y: y + 5, width: width - 28, height: 1)); b.boxType = .separator; f.addSubview(b); y += 11; continue }
        let t = NSTextField(labelWithString: i.title); if i.isSectionHeader { t.font = .systemFont(ofSize: 11, weight: .semibold); t.textColor = .secondaryLabelColor } else { t.font = .menuFont(ofSize: 13) }
        t.sizeToFit(); t.frame.origin = NSPoint(x: i.isSectionHeader ? 14 : 22, y: y + 4); f.addSubview(t); y += 24
      }
      f.frame.size.height = y + 6; w.setContentSize(f.frame.size); w.contentView = f; f.layoutSubtreeIfNeeded()
      let r = f.bitmapImageRepForCachingDisplay(in: f.bounds)!; f.cacheDisplay(in: f.bounds, to: r)
      let im = NSImage(size: f.bounds.size); im.lockFocus(); (name == .aqua ? NSColor(white: 0.96, alpha: 1) : NSColor(white: 0.17, alpha: 1)).setFill(); NSBezierPath(roundedRect: f.bounds, xRadius: 8, yRadius: 8).fill(); r.draw(in: f.bounds, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: false, hints: nil); im.unlockFocus()
      for (i, v) in homes { v.removeFromSuperview(); i.view = v }
      return im
    }
  }
}
