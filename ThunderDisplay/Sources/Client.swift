import AppKit
import Metal
import QuartzCore
import SwiftUI
import VideoToolbox

let shaderSrc = """
#include <metal_stdlib>
using namespace metal;
struct V { float4 p [[position]]; float2 t; };
vertex V vs(uint i [[vertex_id]], constant float2 &s [[buffer(0)]]) {
  float2 c = float2((i << 1) & 2, i & 2); V o; o.p = float4((c * 2 - 1) * s * float2(1, -1), 0, 1); o.t = c; return o; }
fragment float4 fs(V v [[stage_in]], texture2d<float> y [[texture(0)]], texture2d<float> c [[texture(1)]], constant float &dim [[buffer(0)]]) {
  if (any(v.t > 1)) return float4(0, 0, 0, 1);
  // Each colour sample sits on the left pixel of its pair, a quarter of a texel off centre.
  constexpr sampler s(filter::linear, address::clamp_to_edge);
  float l = (y.sample(s, v.t).r * 255 - 16) / 219; float2 u = (c.sample(s, v.t + float2(0.25 / c.get_width(), 0)).rg * 255 - 128) / 224;
  return float4(saturate(float3(l + 1.5748 * u.y, l - 0.1873 * u.x - 0.4681 * u.y, l + 1.8556 * u.x)) * dim, 1); }
"""

final class Renderer: NSObject, CAMetalDisplayLinkDelegate {
  let layer = CAMetalLayer(), dev = MTLCreateSystemDefaultDevice()!
  private let q: MTLCommandQueue, pso: MTLRenderPipelineState
  private var cache: CVMetalTextureCache?, link: CAMetalDisplayLink?
  private let lock = NSLock()
  private let wake = DispatchSemaphore(value: 0), mode = ProcessInfo.processInfo.environment["TD_DRAW"] ?? "arrival"
  private var arrive: [Double] = [], commitMs: [Double] = [], hidden = 0
  private var latest: (CVPixelBuffer, Double)?, redraw: CVPixelBuffer?, dirty = false
  private var dim: Float = 1
  /// Darkens the picture only. The lowest setting stays readable, so the desktop can't be lost in the dark.
  func setLevel(_ v: Double) { lock.lock(); dim = Self.gain(v); lock.unlock(); invalidate() }
  static func gain(_ v: Double) -> Float { Float(0.15 + 0.85 * min(max(v, 0), 1)) }
  var clockOffset = 0.0  // host clock minus this Mac's clock, ms
  private var lat: [Double] = [], gaps: [Double] = [], lastPresent = 0.0, shown = 0, replaced = 0, lastLog = nowMs()
  override init() {
    q = dev.makeCommandQueue()!
    let lib = try! dev.makeLibrary(source: shaderSrc, options: nil), d = MTLRenderPipelineDescriptor()
    d.vertexFunction = lib.makeFunction(name: "vs"); d.fragmentFunction = lib.makeFunction(name: "fs"); d.colorAttachments[0].pixelFormat = .bgra8Unorm
    pso = try! dev.makeRenderPipelineState(descriptor: d)
    super.init()
    CVMetalTextureCacheCreate(nil, nil, dev, nil, &cache)
    layer.device = dev; layer.pixelFormat = .bgra8Unorm; layer.framebufferOnly = true; layer.isOpaque = true
    layer.colorspace = CGColorSpace(name: CGColorSpace.displayP3); layer.backgroundColor = .black
    Thread.detachNewThread { [self] in
      Thread.current.qualityOfService = .userInteractive
      if mode != "link" {
        // Draw as soon as a frame is decoded; a busy drawable queue makes newer frames replace older ones.
        layer.maximumDrawableCount = mode == "arrival2" ? 2 : 3
        while true { wake.wait(); autoreleasepool { lock.lock(); let go = latest != nil || dirty; lock.unlock(); if go, let d = layer.nextDrawable() { draw(d) } } }
      }
      let l = CAMetalDisplayLink(metalLayer: layer); l.delegate = self; l.preferredFrameLatency = 1
      l.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
      l.add(to: .current, forMode: .default); link = l
      while true { RunLoop.current.run(mode: .default, before: .distantFuture) }
    }
  }
  func show(_ pb: CVPixelBuffer, _ t: Double) { lock.lock(); if latest != nil { replaced += 1 }; latest = (pb, t); arrive.append(nowMs() + clockOffset - t); lock.unlock(); wake.signal() }
  func invalidate() { lock.lock(); dirty = true; lock.unlock(); wake.signal() }
  func metalDisplayLink(_ l: CAMetalDisplayLink, needsUpdate u: CAMetalDisplayLink.Update) { draw(u.drawable) }
  private func draw(_ dr: CAMetalDrawable) {
    lock.lock(); let f = latest; latest = nil; let again = dirty; dirty = false; if let f { redraw = f.0 }; let pb = redraw; var dim = self.dim; lock.unlock()
    guard f != nil || again, let pb, let cache, let cb = q.makeCommandBuffer() else { return }
    func tex(_ i: Int, _ fmt: MTLPixelFormat) -> CVMetalTexture? {
      var t: CVMetalTexture?
      CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, fmt, CVPixelBufferGetWidthOfPlane(pb, i), CVPixelBufferGetHeightOfPlane(pb, i), i, &t); return t
    }
    guard let y = tex(0, .r8Unorm), let c = tex(1, .rg8Unorm) else { return }
    let pass = MTLRenderPassDescriptor()
    pass.colorAttachments[0].texture = dr.texture; pass.colorAttachments[0].loadAction = .clear; pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
    let va = Double(CVPixelBufferGetWidth(pb)) / Double(CVPixelBufferGetHeight(pb)), da = Double(dr.texture.width) / Double(dr.texture.height)
    var s = va > da ? SIMD2<Float>(1, Float(da / va)) : SIMD2<Float>(Float(va / da), 1)
    let e = cb.makeRenderCommandEncoder(descriptor: pass)!
    // Quad drawn as a strip of 4 so letterboxed edges stay black.
    e.setRenderPipelineState(pso); e.setVertexBytes(&s, length: 8, index: 0); e.setFragmentBytes(&dim, length: 4, index: 0); e.setFragmentTexture(CVMetalTextureGetTexture(y), index: 0); e.setFragmentTexture(CVMetalTextureGetTexture(c), index: 1)
    e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3); e.endEncoding()
    if let t = f?.1 { dr.addPresentedHandler { [weak self] d in self?.note(d.presentedTime * 1000, t) } }
    cb.addCompletedHandler { _ in withExtendedLifetime((y, c, pb)) {} }
    cb.present(dr); cb.commit()
    if let t = f?.1 { lock.lock(); commitMs.append(nowMs() + clockOffset - t); lock.unlock() }
  }
  private var ticks = 0
  func takeTicks() -> Int { lock.lock(); defer { ticks = 0; lock.unlock() }; return ticks }
  private func note(_ p: Double, _ t: Double) {
    lock.lock(); defer { lock.unlock() }
    if p <= 0 { hidden += 1 } else {
    shown += 1; ticks += 1; lat.append(p + clockOffset - t); if lastPresent > 0 { gaps.append(p - lastPresent) }; lastPresent = p }
    let el = nowMs() - lastLog
    if el > 2000 {
      log(String(format: "viewer fps=%.1f capture-to-screen p50=%.1fms p99=%.1fms frame gap p50=%.2f p99=%.2f replaced=%d notshown=%d | decoded p50=%.1f drawn p50=%.1f", Double(shown) / el * 1000, percentile(lat, 0.5), percentile(lat, 0.99), percentile(gaps, 0.5), percentile(gaps, 0.99), replaced, hidden, percentile(arrive, 0.5), percentile(commitMs, 0.5)))
      shown = 0; replaced = 0; hidden = 0; arrive = []; commitMs = []; lat = []; gaps = []; lastLog = nowMs()
    }
  }
}

final class Receiver {
  let r: Renderer; private(set) var conn: Conn?; var hello = Data()
  var onState: (Bool, String) -> Void = { _, _ in }, onCursor: (NSCursor) -> Void = { _ in }, onSettings: () -> Void = {}, onBrightness: (Data) -> Void = { _ in }
  private var dec: VTDecompressionSession?, fmt: CMVideoFormatDescription?, shape: [UInt32] = [], rtt: [(Double, Double)] = []
  init(_ r: Renderer) { self.r = r }
  func start() { Thread.detachNewThread { while true { self.session(); usleep(700_000) } } }
  private(set) var inputs = 0
  func send(_ m: Msg, _ d: Data) { if m == .input { inputs += 1; if inputs == 1 || inputs == 20 || inputs % 500 == 0 { log("input events sent: \(inputs)") } }; conn?.send(m, d) }
  private func state(_ up: Bool, _ s: String) { DispatchQueue.main.async { self.onState(up, s) } }
  private func session() {
    guard let key = loadKey() else { state(false, "Pairing key missing"); return }
    guard var a = discover() else { state(false, "Looking for the other Mac on the Thunderbolt cable…"); return }
    let fd = socket(AF_INET6, SOCK_STREAM, 0); a.sin6_port = tcpPort.bigEndian
    guard withSA(&a, { connect(fd, $0, $1) }) == 0 else { close(fd); state(false, "The other Mac isn't accepting connections"); return }
    let c = Conn(fd: fd)
    guard c.authenticate(key, server: false) else { state(false, "Pairing keys don't match"); return }
    conn = c; rtt = []; shape = []  // forces the decoder and the "live" state to restart on every connection
    log("connected"); state(true, "Starting the remote desktop…")
    c.send(.hello, hello)
    let timer = DispatchSource.makeTimerSource(queue: .global(qos: .userInteractive)); timer.schedule(deadline: .now(), repeating: 0.5)
    timer.setEventHandler { var p = Packer(); p.f(nowMs()); c.send(.ping, p.d) }; timer.resume()
    while let (m, n) = c.header() {
      if m == .video { guard video(c, n) else { break }; continue }
      guard let d = c.body(n) else { break }
      var u = Unpacker(d)
      if m == .pong {
        let t0 = u.f(), h = u.f(), t1 = nowMs(); rtt.append((t1 - t0, h - (t0 + t1) / 2)); if rtt.count > 20 { rtt.removeFirst() }
        r.clockOffset = rtt.min { $0.0 < $1.0 }!.1
      } else if m == .brightness { DispatchQueue.main.async { self.onBrightness(d) }
      } else if m == .openSettings { DispatchQueue.main.async { self.onSettings() }
      } else if m == .cursor {
        let hx = u.f(), hy = u.f(), w = u.f(), h = u.f(); guard let i = NSImage(data: u.rest) else { continue }
        i.size = NSSize(width: w, height: h); let cur = NSCursor(image: i, hotSpot: NSPoint(x: hx, y: hy)); DispatchQueue.main.async { self.onCursor(cur) }
      }
    }
    timer.cancel(); conn = nil; c.shut(); log("disconnected"); state(false, "Disconnected. Reconnecting…")
  }
  private func video(_ c: Conn, _ n: Int) -> Bool {
    let hl = 20; guard n > hl, n < 64 << 20, let hd = c.body(hl) else { return false }
    var u = Unpacker(hd); let s = [u.u(), u.u(), u.u()], t = u.f(), len = n - hl
    let mem = malloc(len)!; guard c.readExact(mem, len) else { free(mem); return false }
    var bb: CMBlockBuffer?
    guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: mem, blockLength: len, blockAllocator: kCFAllocatorMalloc, customBlockSource: nil, offsetToData: 0, dataLength: len, flags: 0, blockBufferOut: &bb) == 0 else { free(mem); return false }
    if s != shape || dec == nil {
      if let dec { VTDecompressionSessionInvalidate(dec) }; dec = nil
      CMVideoFormatDescriptionCreate(allocator: nil, codecType: s[0], width: Int32(s[1]), height: Int32(s[2]), extensions: nil, formatDescriptionOut: &fmt)
      let out: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange, kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary, kCVPixelBufferMetalCompatibilityKey: true]
      guard let fmt else { return false }
      let st = VTDecompressionSessionCreate(allocator: nil, formatDescription: fmt, decoderSpecification: nil, imageBufferAttributes: out as CFDictionary, outputCallback: nil, decompressionSessionOut: &dec)
      guard st == 0, let dec else { log("decoder create \(st)"); return false }
      VTSessionSetProperty(dec, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue); shape = s; log("receiving \(s[1])x\(s[2])"); state(true, "")
    }
    var sb: CMSampleBuffer?, size = len
    CMSampleBufferCreateReady(allocator: nil, dataBuffer: bb, formatDescription: fmt, sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sb)
    guard let sb, let dec else { return false }
    let r = self.r
    let st = VTDecompressionSessionDecodeFrame(dec, sampleBuffer: sb, flags: [._EnableAsynchronousDecompression], infoFlagsOut: nil) { st, _, ib, _, _ in if let ib { r.show(ib, t) } else { log("decode \(st)") } }
    if st != 0 { log("decode submit \(st)"); self.dec = nil }
    return true
  }
}

final class RemoteView: NSView {
  let r: Renderer, rx: Receiver; var cursor = NSCursor.arrow, live = false
  private let label = NSTextField(labelWithString: "")
  let markers = MarkerView(frame: .zero)
  init(_ r: Renderer, _ rx: Receiver) {
    self.r = r; self.rx = rx; super.init(frame: .zero); wantsLayer = true; layerContentsRedrawPolicy = .never
    label.textColor = .secondaryLabelColor; label.font = .systemFont(ofSize: 15); label.translatesAutoresizingMaskIntoConstraints = false; addSubview(label)
    markers.autoresizingMask = [.width, .height]; addSubview(markers)
    NSLayoutConstraint.activate([label.centerXAnchor.constraint(equalTo: centerXAnchor), label.centerYAnchor.constraint(equalTo: centerYAnchor)])
  }
  required init?(coder: NSCoder) { fatalError() }
  override func makeBackingLayer() -> CALayer { r.layer }
  override var isFlipped: Bool { true }
  override var acceptsFirstResponder: Bool { true }
  override func acceptsFirstMouse(for e: NSEvent?) -> Bool { true }
  override func performKeyEquivalent(with e: NSEvent) -> Bool { false }
  func status(_ s: String) { label.stringValue = s; label.isHidden = s.isEmpty }
  override func setFrameSize(_ s: NSSize) { super.setFrameSize(s); fit() }
  override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); fit() }
  private func fit() { let k = window?.backingScaleFactor ?? 2; r.layer.contentsScale = k; r.layer.drawableSize = CGSize(width: max(bounds.width * k, 1), height: max(bounds.height * k, 1)); r.invalidate() }
  var video = CGSize(width: 16, height: 9)
  private var content: CGRect {
    let a = video.width / video.height, b = bounds; let w = min(b.width, b.height * a), h = w / a
    return CGRect(x: (b.width - w) / 2, y: (b.height - h) / 2, width: w, height: h)
  }
  private func head(_ kind: UInt32, _ f: NSEvent.ModifierFlags) -> Packer { var p = Packer(); p.u(kind); p.u(UInt32(truncatingIfNeeded: f.rawValue)); return p }
  private func pos(_ p: inout Packer, _ e: NSEvent) { let l = convert(e.locationInWindow, from: nil), c = content; p.f((l.x - c.minX) / c.width); p.f((l.y - c.minY) / c.height) }
  private func mouse(_ kind: UInt32, _ e: NSEvent) {
    guard live, window?.isKeyWindow == true else { return }
    var p = head(kind, e.modifierFlags); pos(&p, e); p.u(UInt32(e.type == .mouseMoved ? 0 : e.buttonNumber)); p.u(UInt32(kind == 0 && e.type == .mouseMoved ? 0 : max(e.clickCount, 0))); p.f(e.deltaX); p.f(e.deltaY)
    rx.send(.input, p.d)
  }
  override func updateTrackingAreas() { super.updateTrackingAreas(); trackingAreas.forEach(removeTrackingArea); addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .cursorUpdate, .activeInKeyWindow, .inVisibleRect], owner: self)) }
  override func cursorUpdate(with e: NSEvent) { cursor.set() }
  override func resetCursorRects() { addCursorRect(bounds, cursor: cursor) }
  func setCursor(_ c: NSCursor) { cursor = c; window?.invalidateCursorRects(for: self); if window?.isKeyWindow == true { c.set() } }
  override func mouseMoved(with e: NSEvent) { mouse(0, e) }
  override func mouseDragged(with e: NSEvent) { mouse(0, e) }
  override func rightMouseDragged(with e: NSEvent) { mouse(0, e) }
  override func otherMouseDragged(with e: NSEvent) { mouse(0, e) }
  override func mouseDown(with e: NSEvent) { mouse(1, e) }
  override func rightMouseDown(with e: NSEvent) { mouse(1, e) }
  override func otherMouseDown(with e: NSEvent) { mouse(1, e) }
  override func mouseUp(with e: NSEvent) { mouse(2, e) }
  override func rightMouseUp(with e: NSEvent) { mouse(2, e) }
  override func otherMouseUp(with e: NSEvent) { mouse(2, e) }
  // NSEvent and CGEvent number their scroll phases differently.
  private func cgPhase(_ p: NSEvent.Phase) -> UInt32 { p.contains(.began) ? 1 : p.contains(.changed) ? 2 : p.contains(.ended) ? 4 : p.contains(.cancelled) ? 8 : p.contains(.mayBegin) ? 128 : 0 }
  private func cgMomentum(_ p: NSEvent.Phase) -> UInt32 { p.contains(.began) ? 1 : p.contains(.changed) ? 2 : p.contains(.ended) || p.contains(.cancelled) ? 3 : 0 }
  override func scrollWheel(with e: NSEvent) {
    guard live else { return }
    var p = head(3, e.modifierFlags); pos(&p, e); p.f(e.scrollingDeltaX); p.f(e.scrollingDeltaY); p.u(e.hasPreciseScrollingDeltas ? 1 : 0); p.u(cgPhase(e.phase)); p.u(cgMomentum(e.momentumPhase)); rx.send(.input, p.d)
  }
  func key(_ type: NSEvent.EventType, _ code: UInt16, _ f: NSEvent.ModifierFlags, _ rep: Bool) {
    guard live else { return }
    if type == .flagsChanged {
      // Device-specific bits tell left and right modifiers apart.
      let bits: [UInt16: UInt] = [56: 0x2, 60: 0x4, 59: 0x1, 62: 0x2000, 58: 0x20, 61: 0x40, 55: 0x8, 54: 0x10, 63: NSEvent.ModifierFlags.function.rawValue, 57: NSEvent.ModifierFlags.capsLock.rawValue]
      guard let b = bits[code] else { return }
      var p = head(5, f); p.u(UInt32(code)); p.u(f.rawValue & b != 0 ? 1 : 0); rx.send(.input, p.d)
    } else { var p = head(4, f); p.u(UInt32(code)); p.u(type == .keyDown ? 1 : 0); p.u(rep ? 1 : 0); rx.send(.input, p.d) }
  }
  func releaseAll() { rx.send(.input, head(6, []).d) }
}

final class Client: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuItemValidation {
  private let r = Renderer(); private let screens = Screens(); private lazy var sync = BrightnessSync(screens); private lazy var link = ScreenLink(screens, host: false); private var sliders: SliderMenu?, rx: Receiver!, view: RemoteView!, win: NSWindow!, tap: CFMachPort?, axTimer: Timer?, settings: NSPanel?, item: NSStatusItem?
  private let windowed = CommandLine.arguments.contains("--windowed")
  private lazy var lid = LidGuard(path: LidGuard.file("viewer")) { [weak self] in LidGuard.viewerNeeds(live: self?.view.live == true, monitor: LidGuard.hasMonitor) }
  func applicationDidFinishLaunching(_ n: Notification) {
    Pref.register()
    let scr = NSScreen.main ?? NSScreen.screens[0]
    rx = Receiver(r); view = RemoteView(r, rx); setHello(scr)
    win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 1280 * view.video.height / view.video.width), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
    win.title = Pref.label; win.contentView = view; win.delegate = self; win.collectionBehavior = [.fullScreenPrimary]; win.isReleasedWhenClosed = false; win.backgroundColor = .black; win.center()
    rx.onState = { [weak self] up, s in guard let self else { return }; if up { self.link.connect() } else { self.link.disconnect() }; self.view.live = up && s.isEmpty; self.link.streaming = self.view.live; self.view.markers.update(live: self.view.live); if self.view.live { self.sync.update(enabled: Pref.on(Pref.sync)) } else { self.sync.stop() }; self.view.status(s) }
    sync.send = { [weak self] in self?.rx.send(.brightness, $0) }
    sync.display = { [weak self] in (self?.win.screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) ?? CGMainDisplayID() }
    screens.onLinkedMove = { [weak self] in self?.sync.moved($0) }; link.send = { [weak self] in self?.rx.send(.brightness, $0) }
    link.startStream(name: { Pref.label }) { [weak self] in self?.r.setLevel($0) }; markLinked()
    rx.onBrightness = { [weak self] d in guard let self, !self.link.receive(d) else { return }; var u = Unpacker(d); if u.u() == 3 { self.toggleSync() } else { self.sync.apply(d) } }
    rx.onSettings = { [weak self] in self?.openSettings() }
    rx.onCursor = { [weak self] in self?.view.setCursor($0) }
    menu(); win.makeFirstResponder(view)
    NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] e in
      guard let self, self.win.isKeyWindow, self.view.live else { return e }
      if self.isLocal(e.keyCode, e.modifierFlags) { return e }
      self.view.key(e.type, e.keyCode, e.modifierFlags, e.type == .keyDown && e.isARepeat); return e.type == .flagsChanged ? e : nil
    }
    if windowed { win.setContentSize(NSSize(width: 960, height: 960 * view.video.height / view.video.width)); win.level = .floating; win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]; win.orderFrontRegardless() } else { win.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.win.toggleFullScreen(nil) } }
    NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in self?.view.markers.needsLayout = true; if self?.win.title != Pref.label { self?.win.title = Pref.label; self?.link.streamChanged() } }
    NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self?.followScreen() } }
    NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
      guard let self else { return }; if self.win.isOnActiveSpace { self.view.markers.arrive() } else { self.view.markers.leave() }
    }
    Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in guard let self else { return }; self.view.markers.fps = self.r.takeTicks() }
    let mc = Timer(timeInterval: 0.12, repeats: true) { [weak self] _ in self?.view.markers.setOverview(missionControlOpen()) }; mc.tolerance = 0.03; RunLoop.main.add(mc, forMode: .common)
    if CommandLine.arguments.contains("--settings") { openSettings() }
    if !windowed { askTap(); lid.start() }; rx.start()
  }
  /// Brightness keys (144, 145) only ever change the Mac they are pressed on.
  /// Mission Control (160), ⌃arrows, which switch Spaces, and ⌃⌥⌘ combinations control this app, so they always stay on this Mac.
  private func isLocal(_ c: UInt16, _ f: NSEvent.ModifierFlags) -> Bool {
    c == 144 || c == 145 || c == 160 || (f.contains(.control) && (123...126).contains(c)) || f.isSuperset(of: [.control, .option, .command])
  }
  private func setHello(_ s: NSScreen) {
    let id = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as! CGDirectDisplayID
    var px = CGSize(width: s.frame.width * s.backingScaleFactor, height: s.frame.height * s.backingScaleFactor)
    // A scaled Retina desktop is drawn larger than the panel, and macOS shrinks it once on the way out. Stream it at
    // full size so that stays the only scaling; stopping at the panel's pixels here blurs it twice more.
    let ms = CGDisplayCopyAllDisplayModes(id, [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary) as? [CGDisplayMode] ?? []
    if !(roomy && full), let n = ms.filter({ $0.ioFlags & 0x0200_0000 != 0 }).max(by: { $0.pixelWidth < $1.pixelWidth }), n.pixelWidth < Int(px.width) { px = CGSize(width: n.pixelWidth, height: n.pixelHeight) }
    // Default: the same workspace size as this Mac, drawn at 2x.
    // Otherwise: drawn at exactly the streamed pixels, a lighter load for the host's GPU.
    let big = roomy, w = big ? s.frame.width : px.width / 2, h = big ? s.frame.height : px.height / 2
    var p = Packer(); p.u(UInt32(px.width)); p.u(UInt32(px.height)); p.u(UInt32(w)); p.u(UInt32(h)); p.f(Double(max(s.maximumFramesPerSecond, 60))); p.u(CommandLine.arguments.contains("--test-pattern") ? 1 : 0)
    rx.hello = p.d; view.video = px; log("asking for \(Int(px.width))x\(Int(px.height)), desktop \(Int(w))x\(Int(h)), \(s.maximumFramesPerSecond) Hz")
  }
  private var roomy: Bool { CommandLine.arguments.contains("--roomy") || (!CommandLine.arguments.contains("--fast") && Pref.on(Pref.roomy)) }
  private var full: Bool { !CommandLine.arguments.contains("--soft") && Pref.on(Pref.full) }
  /// Keeps following this Mac's display when its resolution changes or the window moves to another screen.
  private func followScreen() {
    guard let s = win.screen else { return }; markLinked()
    let old = rx.hello; setHello(s); if rx.hello != old { view.releaseAll(); rx.conn?.shut() }
  }
  func windowDidChangeScreen(_ n: Notification) { DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.followScreen() } }
  private func resize() { view.releaseAll(); setHello(win.screen ?? NSScreen.main!); rx.conn?.shut() }
  @objc private func toggleSync() { UserDefaults.standard.set(!Pref.on(Pref.sync), forKey: Pref.sync); syncChanged() }
  private func syncChanged() { markLinked(); if view.live { sync.update(enabled: Pref.on(Pref.sync)) } }
  /// Sync pairs the screen showing the remote desktop with the host's built-in panel.
  private func markLinked() { let id = sync.display(), on = Pref.on(Pref.sync); screens.link { on && $0.id == id } }
  func validateMenuItem(_ i: NSMenuItem) -> Bool { if i.action == #selector(toggleSync) { i.state = Pref.on(Pref.sync) ? .on : .off }; return true }
  @objc private func openSettings() {
    if settings == nil {
      let h = NSHostingController(rootView: SettingsView(sizeChanged: { [weak self] in self?.resize() }, syncChanged: { [weak self] in self?.syncChanged() }, shortcuts: { [weak self] in self?.askTap() }))
      let w = NSPanel(contentViewController: h); w.title = "ThunderDisplay Settings"; w.styleMask = [.titled, .closable, .nonactivatingPanel]
      // Opens over the full-screen desktop instead of jumping to another Space.
      w.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]; w.level = .floating; w.isReleasedWhenClosed = false; w.hidesOnDeactivate = false; settings = w
    }
    settings!.center(); settings!.makeKeyAndOrderFront(nil)
  }
  private func menu() {
    let bar = NSMenu(), a = NSMenuItem(); bar.addItem(a); let m = NSMenu(); a.submenu = m
    m.addItem(withTitle: "Keep Brightness in Sync", action: #selector(toggleSync), keyEquivalent: "").target = self
    let g = m.addItem(withTitle: "Settings…", action: #selector(openSettings), keyEquivalent: ","); g.target = self; g.keyEquivalentModifierMask = [.control, .option, .command]
    let f = m.addItem(withTitle: "Toggle Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f"); f.keyEquivalentModifierMask = [.control, .option, .command]
    m.addItem(.separator())
    let q = m.addItem(withTitle: "Quit ThunderDisplay", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"); q.keyEquivalentModifierMask = [.control, .option, .command]
    NSApp.mainMenu = bar
    if !windowed {
      item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
      item?.button?.image = menuIcon()
      let d = NSMenu(); d.addItem(withTitle: "Keep Brightness in Sync", action: #selector(toggleSync), keyEquivalent: "").target = self; d.addItem(withTitle: "Settings…", action: #selector(openSettings), keyEquivalent: "").target = self; d.addItem(.separator())
      d.addItem(withTitle: "Quit ThunderDisplay", action: #selector(NSApplication.terminate(_:)), keyEquivalent: ""); item?.menu = d; sliders = SliderMenu(link, in: d)
    }
  }
  /// System-wide shortcuts such as ⌘Space and the Spotlight key only reach the other Mac with Accessibility permission.
  @objc private func askTap() {
    startTap(); guard tap == nil else { return }; log("shortcut capture: waiting for Accessibility permission")
    AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
    axTimer?.invalidate(); axTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] t in self?.startTap(); if self?.tap != nil { t.invalidate() } }
  }
  private func startTap() {
    guard tap == nil, AXIsProcessTrusted() else { return }
    let mask = CGEventMask(1 << CGEventType.keyDown.rawValue | 1 << CGEventType.keyUp.rawValue)
    // At the HID level, ahead of Spotlight and launchers such as Raycast.
    tap = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask, callback: { _, type, e, ref in
      let me = Unmanaged<Client>.fromOpaque(ref!).takeUnretainedValue()
      if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput { if let t = me.tap { CGEvent.tapEnable(tap: t, enable: true) }; return Unmanaged.passUnretained(e) }
      let c = UInt16(e.getIntegerValueField(.keyboardEventKeycode)); var f = NSEvent.ModifierFlags(rawValue: UInt(e.flags.rawValue))
      if c == 177 { f.insert(.function) }  // the Spotlight key does nothing on the other Mac without fn
      guard NSApp.isActive, me.win.isKeyWindow, me.win.styleMask.contains(.fullScreen), me.view.live, !me.isLocal(c, f) else { return Unmanaged.passUnretained(e) }
      me.view.key(type == .keyDown ? .keyDown : .keyUp, c, f, e.getIntegerValueField(.keyboardEventAutorepeat) != 0); return nil
    }, userInfo: Unmanaged.passUnretained(self).toOpaque())
    if let tap { CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes); log("shortcut capture on") }
  }
  func window(_ w: NSWindow, willUseFullScreenPresentationOptions o: NSApplication.PresentationOptions) -> NSApplication.PresentationOptions { [.fullScreen, .hideDock, .hideMenuBar] }
  func windowDidResignKey(_ n: Notification) { view.releaseAll() }
  func windowDidBecomeKey(_ n: Notification) { view.cursor.set() }
  func applicationShouldTerminateAfterLastWindowClosed(_ a: NSApplication) -> Bool { true }
}
func runClient() {
  let app = NSApplication.shared, c = Client(); app.setActivationPolicy(.regular); app.delegate = c
  let act = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical], reason: "Screen streaming")
  withExtendedLifetime((c, act)) { app.run() }
}
