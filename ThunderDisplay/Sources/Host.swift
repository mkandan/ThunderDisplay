import AppKit
import ScreenCaptureKit
import VideoToolbox

/// Encodes with the ProRes engine, which sustains 120 fps at 5120x2160 on M1 Pro (HEVC tops out near 70).
final class Pipeline {
  let conn: Conn, w: Int, h: Int
  private var enc: VTCompressionSession?
  private let lock = NSLock(), sendQ = DispatchQueue(label: "send", qos: .userInteractive)
  private var inflight = 0, pending: (CVPixelBuffer, Double)?, dead = false
  private var encoded = 0, coalesced = 0, encMs: [Double] = [], sendMs: [Double] = [], bytes = 0, lastLog = nowMs()
  private var seq: Int64 = 0
  let codec = kCMVideoCodecType_AppleProRes422LT

  init?(conn: Conn, w: Int, h: Int) {
    self.conn = conn; self.w = w; self.h = h
    let spec = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary
    let st = VTCompressionSessionCreate(allocator: nil, width: Int32(w), height: Int32(h), codecType: codec, encoderSpecification: spec, imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &enc)
    guard st == 0, let enc else { log("encoder create failed \(st)"); return nil }
    for (k, v) in [(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue as CFTypeRef), (kVTCompressionPropertyKey_ExpectedFrameRate, 120 as CFNumber), (kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_P3_D65), (kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2), (kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2)] { VTSessionSetProperty(enc, key: k, value: v) }
    VTCompressionSessionPrepareToEncodeFrames(enc)
  }
  func stop() { lock.lock(); dead = true; pending = nil; lock.unlock(); if let enc { VTCompressionSessionInvalidate(enc) } }

  /// At most three frames between capture and socket; newer frames replace a waiting one, so delay never builds up.
  func submit(_ pb: CVPixelBuffer, _ t: Double) {
    lock.lock(); if dead { lock.unlock(); return }
    if inflight >= 3 { if pending != nil { coalesced += 1 }; pending = (pb, t); lock.unlock(); return }
    inflight += 1; seq += 1; let s = seq; lock.unlock(); encode(pb, t, s)
  }
  private func done() {
    lock.lock(); inflight -= 1; let p = pending; pending = nil
    if let p, !dead { inflight += 1; seq += 1; let s = seq; lock.unlock(); encode(p.0, p.1, s) } else { lock.unlock() }
  }
  private func encode(_ pb: CVPixelBuffer, _ t: Double, _ s: Int64) {
    // Capture delivers P3 colours tagged as 709. Left alone, the encoder "converts" them, which pales colours and costs time.
    CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_P3_D65, .shouldPropagate)
    let t0 = nowMs()
    let r = VTCompressionSessionEncodeFrame(enc!, imageBuffer: pb, presentationTimeStamp: CMTime(value: s, timescale: 120), duration: .invalid, frameProperties: nil, infoFlagsOut: nil) { [weak self] st, _, sb in
      guard let self else { return }
      let t1 = nowMs()
      guard st == 0, let sb, let bb = CMSampleBufferGetDataBuffer(sb) else { self.done(); return }
      self.sendQ.async { self.ship(bb, t, t1 - t0); self.done() }
    }
    if r != 0 { log("encode \(r)"); done() }
  }
  private func ship(_ bb: CMBlockBuffer, _ t: Double, _ e: Double) {
    var block = bb
    if !CMBlockBufferIsRangeContiguous(bb, atOffset: 0, length: 0) {
      var c: CMBlockBuffer?; CMBlockBufferCreateContiguous(allocator: nil, sourceBuffer: bb, blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: 0, flags: 0, blockBufferOut: &c); if let c { block = c }
    }
    var len = 0, p: UnsafeMutablePointer<CChar>?
    guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &len, dataPointerOut: &p) == 0, let p else { return }
    var h = Packer(); h.u(codec); h.u(UInt32(w)); h.u(UInt32(self.h)); h.f(t)
    let t0 = nowMs()
    if !conn.send(.video, h.d, UnsafeRawBufferPointer(start: p, count: len)) { conn.shut() }
    encMs.append(e); sendMs.append(nowMs() - t0); encoded += 1; bytes += len
    let el = nowMs() - lastLog
    if el > 2000 {
      log(String(format: "host fps=%.1f encode p50=%.1f p99=%.1f send p50=%.1f p99=%.1f Mbps=%.0f coalesced=%d", Double(encoded) / el * 1000, percentile(encMs, 0.5), percentile(encMs, 0.99), percentile(sendMs, 0.5), percentile(sendMs, 0.99), Double(bytes) * 8 / el / 1000, coalesced))
      encoded = 0; coalesced = 0; bytes = 0; encMs = []; sendMs = []; lastLog = nowMs()
    }
  }
}

/// The monitor the other Mac sees. It goes away after a disconnect, unless it's this Mac's only screen.
final class VirtualScreen {
  let display: CGVirtualDisplay; let id: CGDirectDisplayID; let key: [Int]
  /// Alternates, so an old and a new display can briefly exist together.
  private static var serial: UInt32 = 2
  private static func nextSerial() -> UInt32 { serial = 3 - serial; return serial }
  init?(ptW: Int, ptH: Int, hz: Double) {
    key = [ptW, ptH, Int(hz)]
    let d = CGVirtualDisplayDescriptor()
    d.name = "ThunderDisplay"; d.vendorID = 0x5444; d.productID = 1; d.serialNum = Self.nextSerial(); d.queue = .main
    d.maxPixelsWide = UInt32(ptW * 2); d.maxPixelsHigh = UInt32(ptH * 2)
    d.sizeInMillimeters = CGSize(width: 930, height: 930 * Double(ptH) / Double(ptW))
    d.redPrimary = CGPoint(x: 0.680, y: 0.320); d.greenPrimary = CGPoint(x: 0.265, y: 0.690); d.bluePrimary = CGPoint(x: 0.150, y: 0.060); d.whitePoint = CGPoint(x: 0.3127, y: 0.3290)
    // macOS can refuse (seen 2026-12-16). Drop the viewer, which reconnects and tries again, rather than crash.
    guard let v = CGVirtualDisplay(descriptor: d) else { log("macOS refused to create a virtual display"); return nil }
    display = v
    let s = CGVirtualDisplaySettings(); s.hiDPI = 1
    s.modes = [(ptW * 2, ptH * 2), (ptW, ptH)].map { CGVirtualDisplayMode(width: UInt32($0.0), height: UInt32($0.1), refreshRate: hz) }
    guard display.apply(s), display.displayID != 0 else { log("virtual display rejected"); return nil }
    id = display.displayID
  }
  func modes() -> [CGDisplayMode] { CGDisplayCopyAllDisplayModes(id, [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary) as? [CGDisplayMode] ?? [] }
  /// macOS may mirror a new display onto the built-in screen, which letterboxes it and costs GPU time.
  /// Give every physical screen its own full-size desktop instead.
  func unmirror() {
    var ids = [CGDirectDisplayID](repeating: 0, count: 16), n: UInt32 = 0; CGGetOnlineDisplayList(16, &ids, &n)
    let mirrored = ids[0..<Int(n)].filter { CGDisplayMirrorsDisplay($0) != kCGNullDirectDisplay }
    guard !mirrored.isEmpty else { return }
    var c: CGDisplayConfigRef?; CGBeginDisplayConfiguration(&c)
    for d in mirrored { CGConfigureDisplayMirrorOfDisplay(c, d, kCGNullDirectDisplay) }
    log("unmirrored \(mirrored.count) display(s) result=\(CGCompleteDisplayConfiguration(c, .forAppOnly).rawValue)")
  }
  var isOnlyScreen: Bool {
    let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain")); defer { IOObjectRelease(root) }
    guard IORegistryEntryCreateCFProperty(root, "AppleClamshellState" as CFString, nil, 0)?.takeRetainedValue() as? Bool == true else { return false }
    var ids = [CGDirectDisplayID](repeating: 0, count: 16), n: UInt32 = 0; CGGetOnlineDisplayList(16, &ids, &n)
    return !ids[0..<Int(n)].contains { $0 != id && CGDisplayIsBuiltin($0) == 0 }
  }
  var isMirrored: Bool { CGDisplayIsInMirrorSet(id) != 0 }
  /// Retina mode at the requested size, made the main display for this process's lifetime only.
  func activate(ptW: Int, ptH: Int) -> Bool {
    let all = modes()
    guard let m = all.filter({ $0.width == ptW && $0.height == ptH }).max(by: { ($0.pixelWidth, $0.refreshRate) < ($1.pixelWidth, $1.refreshRate) }) else { return false }
    unmirror()
    var c: CGDisplayConfigRef?; CGBeginDisplayConfiguration(&c)
    CGConfigureDisplayWithDisplayMode(c, id, m, nil); CGConfigureDisplayOrigin(c, id, 0, 0)
    var ids = [CGDirectDisplayID](repeating: 0, count: 16), n: UInt32 = 0; CGGetActiveDisplayList(16, &ids, &n)
    var x = Int32(ptW)
    for o in ids[0..<Int(n)] where o != id { CGConfigureDisplayOrigin(c, o, x, 0); x += Int32(CGDisplayBounds(o).width) }
    let r = CGCompleteDisplayConfiguration(c, .forAppOnly)
    log("virtual display \(id): \(m.width)x\(m.height)pt \(m.pixelWidth)x\(m.pixelHeight)px @\(m.refreshRate) result=\(r.rawValue)")
    return r == .success
  }
}

final class Injector {
  private let src = CGEventSource(stateID: .hidSystemState)
  private var keys = Set<UInt16>(), mods = Set<UInt16>(), buttons = Set<Int>(), last = CGPoint.zero
  var bounds = CGRect.zero
  private var received = 0, checked = false
  func newSession() { received = 0; checked = false }
  /// Confirms once per connection that macOS really moved the pointer.
  private func verify(_ p: CGPoint) {
    guard !checked else { return }; checked = true
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.005) {
      guard let l = CGEvent(source: nil)?.location else { return }
      log(String(format: "control check: asked pointer (%.0f,%.0f), now (%.0f,%.0f), accessibility=%@", p.x, p.y, l.x, l.y, AXIsProcessTrusted() ? "true" : "false"))
    }
  }
  // kind: 0 move/drag, 1 button down, 2 button up, 3 scroll, 4 key, 5 flags, 6 release everything
  func handle(_ d: Data) {
    received += 1; if received == 1 || received == 20 || received % 500 == 0 { log("input events received: \(received)") }
    var u = Unpacker(d); let kind = u.u(), flags = CGEventFlags(rawValue: UInt64(u.u()))
    switch kind {
    case 0, 1, 2:
      let p = point(u.f(), u.f()), b = Int(u.u()), clicks = Int64(u.u()), dx = u.f(), dy = u.f()
      if kind == 1 { buttons.insert(b) } else if kind == 2 { buttons.remove(b) }
      mouse(kind, p, kind == 0 ? (buttons.min() ?? -1) : b, clicks, dx, dy, flags); last = p; verify(p)
    case 3:
      let p = point(u.f(), u.f()), dx = u.f(), dy = u.f(), precise = u.u() == 1, phase = Int64(u.u()), mom = Int64(u.u())
      guard let e = CGEvent(scrollWheelEvent2Source: src, units: precise ? .pixel : .line, wheelCount: 2, wheel1: Int32(dy.rounded()), wheel2: Int32(dx.rounded()), wheel3: 0) else { return }
      if precise {
        e.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        e.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: dy); e.setDoubleValueField(.scrollWheelEventPointDeltaAxis2, value: dx)
        e.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase); e.setIntegerValueField(.scrollWheelEventMomentumPhase, value: mom)
      }
      e.location = p; e.flags = flags; e.post(tap: .cghidEventTap)
    case 4:
      let code = UInt16(truncatingIfNeeded: u.u()), down = u.u() == 1, rep = u.u() == 1
      if down { keys.insert(code) } else { keys.remove(code) }
      key(code, down, rep, flags)
    case 5:
      let code = UInt16(truncatingIfNeeded: u.u()), down = u.u() == 1
      if down { mods.insert(code) } else { mods.remove(code) }
      flagsChanged(code, down, flags)
    default: releaseAll()
    }
  }
  func releaseAll() {
    for k in keys { key(k, false, false, []) }; for m in mods { flagsChanged(m, false, []) }
    for b in buttons { mouse(2, last, b, 1, 0, 0, []) }
    keys = []; mods = []; buttons = []
  }
  private func point(_ x: Double, _ y: Double) -> CGPoint {
    CGPoint(x: bounds.minX + min(max(x, 0), 1) * (bounds.width - 1), y: bounds.minY + min(max(y, 0), 1) * (bounds.height - 1))
  }
  private func mouse(_ kind: UInt32, _ p: CGPoint, _ b: Int, _ clicks: Int64, _ dx: Double, _ dy: Double, _ f: CGEventFlags) {
    let t: CGEventType
    switch (kind, b) {
    case (0, -1): t = .mouseMoved
    case (0, 0): t = .leftMouseDragged
    case (0, 1): t = .rightMouseDragged
    case (0, _): t = .otherMouseDragged
    case (1, 0): t = .leftMouseDown
    case (1, 1): t = .rightMouseDown
    case (1, _): t = .otherMouseDown
    case (_, 0): t = .leftMouseUp
    case (_, 1): t = .rightMouseUp
    default: t = .otherMouseUp }
    guard let e = CGEvent(mouseEventSource: src, mouseType: t, mouseCursorPosition: p, mouseButton: CGMouseButton(rawValue: UInt32(max(b, 0))) ?? .left) else { return }
    if kind != 0 || b >= 0 { e.setIntegerValueField(.mouseEventClickState, value: max(clicks, 1)) }
    e.setDoubleValueField(.mouseEventDeltaX, value: dx); e.setDoubleValueField(.mouseEventDeltaY, value: dy)
    e.flags = f; e.post(tap: .cghidEventTap)
  }
  private func key(_ c: UInt16, _ down: Bool, _ rep: Bool, _ f: CGEventFlags) {
    guard let e = CGEvent(keyboardEventSource: src, virtualKey: c, keyDown: down) else { return }
    if rep { e.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
    e.flags = f; e.post(tap: .cghidEventTap)
  }
  private func flagsChanged(_ c: UInt16, _ down: Bool, _ f: CGEventFlags) {
    guard let e = CGEvent(keyboardEventSource: src, virtualKey: c, keyDown: down) else { return }
    e.type = .flagsChanged; e.flags = f; e.post(tap: .cghidEventTap)
  }
}

final class Host: NSObject, NSApplicationDelegate, SCStreamOutput, SCStreamDelegate, NSMenuItemValidation {
  let synthetic = CommandLine.arguments.contains("--synthetic")
  private var item: NSStatusItem?, screen: VirtualScreen?, stream: SCStream?, pipe: Pipeline?, conn: Conn?
  private var settle: DispatchWorkItem?, teardown: DispatchWorkItem?, cursorTimer: Timer?, lastCursor = 0, synthOn = false
  private var syncOn = false { didSet { let on = syncOn; screens.link { on && $0.builtin } } }
  private let keys = BrightnessKeys(), screens = Screens()
  private lazy var link = ScreenLink(screens, host: true)
  private var sliders: SliderMenu?
  private var shades: Set<CGWindowID> = [], shadeTimer: Timer?
  private lazy var lid = LidGuard(path: LidGuard.file("host")) { [weak self] in
    guard let self else { return false }
    return LidGuard.hostNeeds(connected: self.conn != nil, hasScreen: self.screen != nil, onAC: LidGuard.onAC)
  }
  private let injector = Injector(), capQ = DispatchQueue(label: "capture", qos: .userInteractive)

  func applicationDidFinishLaunching(_ n: Notification) {
    guard let key = loadKey() else { log("pairing key missing"); exit(2) }
    if !synthetic {
      item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
      item?.button?.image = menuIcon()
      let m = NSMenu(); m.addItem(withTitle: "ThunderDisplay Host", action: nil, keyEquivalent: ""); m.addItem(withTitle: "Keep Brightness in Sync", action: #selector(toggleSync), keyEquivalent: "").target = self; m.addItem(withTitle: "Settings…", action: #selector(openSettings), keyEquivalent: "").target = self; m.addItem(.separator()); m.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: ""); item?.menu = m
      link.send = { [weak self] d in DispatchQueue.main.sync { self?.conn }?.send(.brightness, d) }
      // Only called while the built-in panel is kept in sync.
      screens.onLinkedMove = { [weak self] v in self?.link.post(BrightnessSync.message(2, v)) }
      sliders = SliderMenu(link, in: m, at: 1)
      let sc = CGPreflightScreenCaptureAccess(), ax = AXIsProcessTrusted()
      log("host start: screenRecording=\(sc) accessibility=\(ax)")
      if !sc { CGRequestScreenCaptureAccess() }
      if !ax { AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary) }
    }
    if !synthetic { lid.start(); keys.active = { [weak self] in self?.screen != nil }
      keys.onStep = { [weak self] v in guard let self, self.syncOn else { return }; self.link.post(BrightnessSync.message(2, v)) }
      keys.start()
      NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in self?.displaysChanged() } }
    Thread.detachNewThread { self.answerDiscovery() }
    Thread.detachNewThread { self.listenLoop(key) }
  }
  /// Settings belong to the viewer, so ask it to open them over the streamed desktop.
  @objc private func openSettings() { if let c = conn { DispatchQueue.global(qos: .userInteractive).async { c.send(.openSettings, Data()) } } }
  /// The viewer owns the setting; it answers with the new state, which updates the checkmark.
  @objc private func toggleSync() { if let c = conn { DispatchQueue.global(qos: .userInteractive).async { c.send(.brightness, BrightnessSync.message(3)) } } }
  func validateMenuItem(_ i: NSMenuItem) -> Bool {
    if i.action == #selector(toggleSync) { i.state = syncOn ? .on : .off }
    return (i.action != #selector(openSettings) && i.action != #selector(toggleSync)) || conn != nil
  }
  private func answerDiscovery() {
    while true {
      guard let fd = boundSocket(SOCK_DGRAM, port: udpPort) else { sleep(2); continue }
      var b = [UInt8](repeating: 0, count: 16); let r = Array("THERE1".utf8)
      while true {
        var from = sockaddr_in6(), l = socklen_t(MemoryLayout<sockaddr_in6>.size)
        let n = withSA(&from) { p, _ in recvfrom(fd, &b, 16, 0, p, &l) }
        if n < 0 { break }
        if n == 6, b[0..<6].elementsEqual("TDISC1".utf8), isLinkLocal(from) { _ = withSA(&from) { sendto(fd, r, r.count, 0, $0, $1) } }
      }
      close(fd); sleep(1)
    }
  }
  private func listenLoop(_ key: CryptoKeyBox) {
    while true {
      guard let fd = boundSocket(SOCK_STREAM, port: tcpPort), listen(fd, 4) == 0 else { sleep(2); continue }
      log("listening on \(iface):\(tcpPort)")
      while true {
        var from = sockaddr_in6(), l = socklen_t(MemoryLayout<sockaddr_in6>.size)
        let c = withSA(&from) { p, _ in accept(fd, p, &l) }
        if c < 0 { break }
        let conn = Conn(fd: c)
        guard isLinkLocal(from), conn.authenticate(key, server: true) else { log("rejected a connection"); continue }
        Thread.detachNewThread { self.serve(conn) }
      }
      close(fd); sleep(1)
    }
  }
  private func serve(_ c: Conn) {
    DispatchQueue.main.sync { self.conn?.shut(); self.conn = c; self.syncOn = false; if !self.synthetic { self.lid.update(); self.link.disconnect(); self.link.connect() } }
    log("viewer connected")
    while let (m, n) = c.header(), let d = c.body(n) {
      switch m {
      case .hello: DispatchQueue.main.async { self.start(c, d) }
      case .ping: var p = Packer(); p.d = d; p.f(nowMs()); c.send(.pong, p.d)
      case .input: if !synthetic { DispatchQueue.main.async { if self.conn === c { self.injector.handle(d) } } }
      case .brightness:
        if !synthetic { DispatchQueue.main.async {
          guard self.conn === c, !self.link.receive(d) else { return }
          var u = Unpacker(d); let kind = u.u(), v = u.f(); guard !u.short else { return }
          if kind == 2 { if self.syncOn, let p = self.keys.panel { self.screens.set(p, v, announce: false) } } else if kind <= 1 { self.syncOn = kind == 1; log("brightness sync \(self.syncOn ? "on" : "off")") }
        } }
      default: break
      }
    }
    log("viewer disconnected"); DispatchQueue.main.async { self.ended(c) }
  }
  private func ended(_ c: Conn) {
    guard conn === c else { return }
    injector.releaseAll(); stopStream(); conn = nil; syncOn = false; link.disconnect()
    removeScreenLater()
  }
  /// With the lid closed and no monitor attached, the virtual display is the only screen. Without it macOS locks within
  /// seconds and then sleeps, so keep it until the lid opens, a monitor appears or a viewer returns.
  private func removeScreenLater(kept: Bool = false) {
    let w = DispatchWorkItem { [weak self] in
      guard let self, let s = self.screen, self.conn == nil else { return }
      let keep = s.isOnlyScreen
      if keep { if !kept { log("lid closed: keeping the virtual display so this Mac stays awake") }; self.removeScreenLater(kept: true) }
      else { self.screen = nil; log("virtual display removed") }
    }
    teardown = w; DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: w)
  }
  private func stopStream() {
    synthOn = false; shadeTimer?.invalidate(); shadeTimer = nil; cursorTimer?.invalidate(); cursorTimer = nil; lastCursor = 0
    if let s = stream { stream = nil; s.stopCapture { _ in } }
    pipe?.stop(); pipe = nil
  }
  private func start(_ c: Conn, _ d: Data) {
    guard conn === c else { return }
    teardown?.cancel(); teardown = nil; stopStream()
    var u = Unpacker(d); let w = Int(u.u()) & ~1, h = Int(u.u()) & ~1, pw = Int(u.u()), ph = Int(u.u()), hz = u.f(), pattern = u.u() == 1
    guard (640...8192).contains(w), (360...8192).contains(h), (640...5120).contains(pw), (360...5120).contains(ph), (30...240).contains(hz) else { log("bad hello"); c.shut(); return }
    log("stream \(w)x\(h), desktop \(pw)x\(ph)pt @\(hz)")
    guard let p = Pipeline(conn: c, w: w, h: h) else { c.shut(); return }; pipe = p
    if synthetic || pattern { synth(p, w, h); return }
    if screen?.key != [pw, ph, Int(hz)] {
      // Create the new display before dropping the old one: a moment without any screen locks a Mac whose lid is closed.
      guard let s = VirtualScreen(ptW: pw, ptH: ph, hz: hz) else { c.shut(); return }
      let old = screen; screen = s
      if let old { DispatchQueue.main.asyncAfter(deadline: .now() + 1) { withExtendedLifetime(old) {} } }
    }
    activate(c, pw, ph, w, h, tries: 20)
  }
  private func activate(_ c: Conn, _ pw: Int, _ ph: Int, _ w: Int, _ h: Int, tries: Int) {
    guard conn === c, let s = screen else { return }
    if !s.activate(ptW: pw, ptH: ph) {
      if tries == 0 { log("virtual display never offered \(pw)x\(ph); modes: \(s.modes().map { "\($0.width)x\($0.height)/\($0.pixelWidth)@\($0.refreshRate)" })"); c.shut(); return }
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { self.activate(c, pw, ph, w, h, tries: tries - 1) }; return
    }
    // Mirroring can be applied a moment after the display appears, so look again before capturing.
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
      if s.isMirrored, tries > 0 { self.activate(c, pw, ph, w, h, tries: tries - 1); return }
      self.keys.resetVirtual(s.id); self.injector.newSession(); self.capture(c, s.id, w, h)
      for t in [2.0, 5.0] { DispatchQueue.main.asyncAfter(deadline: .now() + t) { self.restoreLayout(s) } }
    }
  }
  /// macOS mirrors again when the displays change, for example when the lid opens. Undo it once things settle.
  private func restoreLayout(_ s: VirtualScreen) { if screen === s, s.isMirrored { _ = s.activate(ptW: s.key[0], ptH: s.key[1]) } }
  private func displaysChanged() {
    settle?.cancel(); let w = DispatchWorkItem { [weak self] in if let self, let s = self.screen { self.restoreLayout(s) } }
    settle = w; DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: w)
  }
  private func capture(_ c: Conn, _ id: CGDirectDisplayID, _ w: Int, _ h: Int) {
    SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: false) { content, err in
      DispatchQueue.main.async {
        guard self.conn === c else { return }
        guard let d = content?.displays.first(where: { $0.displayID == id }) else { log("capture unavailable: \(err?.localizedDescription ?? "display not listed")"); c.shut(); return }
        let k = SCStreamConfiguration(); k.width = w; k.height = h; k.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        k.minimumFrameInterval = CMTime(value: 1, timescale: 240); k.queueDepth = 8; k.showsCursor = false; k.scalesToFit = true
        k.colorSpaceName = CGColorSpace.displayP3; k.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        let s = SCStream(filter: SCContentFilter(display: d, excludingWindows: []), configuration: k, delegate: self)
        do { try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: self.capQ) } catch { log("output: \(error)"); c.shut(); return }
        self.stream = s; self.shades = []; self.injector.bounds = CGDisplayBounds(id)
        s.startCapture { e in if let e { log("startCapture: \(e.localizedDescription)"); c.shut() } else { log("capture running") } }
        self.cursorTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { _ in self.injector.bounds = CGDisplayBounds(id); self.pushCursor(c) }
        self.shadeTimer?.invalidate(); self.shadeTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in self.hideShades(s, id) }
        self.hideShades(s, id)
      }
    }
  }
  /// MonitorControl dims a virtual display with a dark window above everything. Keep it out of the stream.
  /// Its menus and settings sit on normal layers and stay visible.
  private func hideShades(_ s: SCStream, _ id: CGDirectDisplayID) {
    let all = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[CFString: Any]] ?? []
    let found = Set(all.filter { $0[kCGWindowOwnerName] as? String == "MonitorControl" && ($0[kCGWindowLayer] as? Int ?? 0) > 1_000_000 }.compactMap { $0[kCGWindowNumber] as? CGWindowID })
    guard stream === s, found != shades else { return }
    SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: false) { content, _ in
      DispatchQueue.main.async {
        guard self.stream === s, let content, let d = content.displays.first(where: { $0.displayID == id }) else { return }
        let w = content.windows.filter { found.contains($0.windowID) }
        s.updateContentFilter(SCContentFilter(display: d, excludingWindows: w)) { e in
          DispatchQueue.main.async {
            guard self.stream === s else { return }
            if let e { log("dimming overlay: \(e.localizedDescription)"); return }
            self.shades = found; log("dimming overlay: left \(w.count) of \(found.count) window(s) out of the stream")
          }
        }
      }
    }
  }
  func stream(_ s: SCStream, didStopWithError e: Error) { log("capture stopped: \(e.localizedDescription)"); DispatchQueue.main.async { if self.stream === s { self.conn?.shut() } } }
  func stream(_ s: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
    guard type == .screen, let pb = sb.imageBuffer,
      let a = (CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
      let raw = a[.status] as? Int, raw == SCFrameStatus.complete.rawValue else { return }
    pipe?.submit(pb, sb.presentationTimeStamp.seconds * 1000)
  }
  private func pushCursor(_ c: Conn) {
    guard let cur = NSCursor.currentSystem, let t = cur.image.tiffRepresentation else { return }
    let hash = t.hashValue; if hash == lastCursor { return }; lastCursor = hash
    var p = Packer(); p.f(cur.hotSpot.x); p.f(cur.hotSpot.y); p.f(cur.image.size.width); p.f(cur.image.size.height); p.d.append(t)
    DispatchQueue.global(qos: .userInteractive).async { c.send(.cursor, p.d) }
  }
  /// Test pattern: exercises encoder, cable and viewer without any permissions.
  private func synth(_ p: Pipeline, _ w: Int, _ h: Int) {
    synthOn = true
    Thread.detachNewThread {
      let at = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
      let frames: [CVPixelBuffer] = (0..<16).map { i in
        var pb: CVPixelBuffer?; CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, at, &pb)
        CVPixelBufferLockBaseAddress(pb!, [])
        let y = CVPixelBufferGetBaseAddressOfPlane(pb!, 0)!.assumingMemoryBound(to: UInt8.self), yb = CVPixelBufferGetBytesPerRowOfPlane(pb!, 0)
        memset(CVPixelBufferGetBaseAddressOfPlane(pb!, 1)!, 128, CVPixelBufferGetBytesPerRowOfPlane(pb!, 1) * (h / 2))
        for r in 0..<h { for x in 0..<w { let gx = (x + i * 24) / 3, gy = r / 3; y[r * yb + x] = (gy % 8 < 6) && (((gx &* 73856093) ^ (gy &* 19349663)) >> 3) & 3 == 0 ? 40 : 220 } }
        CVPixelBufferUnlockBaseAddress(pb!, []); return pb!
      }
      var i = 0, t = nowMs()
      while self.synthOn && self.pipe === p { p.submit(frames[i % 16], nowMs()); i += 1; t += 1000 / 120; let d = t - nowMs(); if d > 0 { usleep(UInt32(d * 1000)) } else { t = nowMs() } }
    }
  }
}
import CryptoKit
typealias CryptoKeyBox = SymmetricKey
/// macOS can start the app twice when it is reopened right after quitting. The lock lasts as long as this process.
private func onlyCopy() -> Bool {
  let fd = open(LidGuard.file("host") + ".running", O_RDWR | O_CREAT | O_CLOEXEC, 0o600); guard fd >= 0 else { return true }
  for _ in 0..<15 { if flock(fd, LOCK_EX | LOCK_NB) == 0 { return true }; usleep(200_000) }  // the old copy may still be quitting
  close(fd); return false
}
func runHost() {
  if !CommandLine.arguments.contains("--synthetic"), !onlyCopy() { log("another copy of the host is already running"); return }
  let app = NSApplication.shared, h = Host(); app.setActivationPolicy(.accessory); app.delegate = h
  let act = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical], reason: "Screen streaming")
  withExtendedLifetime((h, act)) { app.run() }
}
