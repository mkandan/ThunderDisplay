import AppKit
import IOKit
import SystemConfiguration

/// One physical screen on either Mac. `level` is nil when it can't be controlled, and `reason` says why.
struct Screen: Equatable {
  enum Reason: UInt32 { case none, reading, lidClosed, off, noControl, needsBetterDisplay, refused, notConnected, oldApp, notStreaming
    var text: String { ["Can't be controlled", "Reading…", "Lid closed", "Off", "No brightness control", "Needs BetterDisplay", "Didn't respond", "Not connected", "Update ThunderDisplay there", "Not streaming"][Int(rawValue)] }
  }
  var id: UInt32, name: String, builtin: Bool, level: Double?, reason = Reason.none
  /// Follows the other Mac while "Keep Brightness in Sync" is on.
  var linked = false
  /// Not hardware: the remote desktop as the viewer draws it. Its slider darkens the picture and no backlight.
  var stream = false
  static let streamID = UInt32.max
}

/// The brightness calls that reach real hardware. A struct of closures, so tests can swap in fakes.
/// DisplayServices is private and refuses most third-party monitors and every virtual display, so return codes matter.
struct ScreenHardware {
  struct Found: Equatable { var id: UInt32, name: String, builtin: Bool }
  var find: () -> (screens: [Found], laptop: Bool, lidClosed: Bool)
  var read: (UInt32) -> Double?, write: (UInt32, Double) -> Bool
  /// The same through BetterDisplay: about 0.3 s each, so never on the main thread.
  var slowRead: (UInt32) -> (Double?, Screen.Reason), slowWrite: (UInt32, Double) -> Bool

  private typealias Get = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
  private typealias Set = @convention(c) (CGDirectDisplayID, Float) -> Int32
  private typealias Info = @convention(c) (CGDirectDisplayID) -> Unmanaged<CFDictionary>?
  private static func symbol<T>(_ lib: String, _ name: String, _: T.Type) -> T? { dlopen(lib, RTLD_LAZY).flatMap { dlsym($0, name) }.map { unsafeBitCast($0, to: T.self) } }
  private static let ds = "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices"
  private static let get = symbol(ds, "DisplayServicesGetBrightness", Get.self), set = symbol(ds, "DisplayServicesSetBrightness", Set.self)
  private static let info = symbol("/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay", "CoreDisplay_DisplayCreateInfoDictionary", Info.self)

  static func panelRead(_ id: UInt32) -> Double? { var f: Float = 0; guard let get, get(id, &f) == 0, (0...1).contains(f) else { return nil }; return Double(f) }
  static func panelWrite(_ id: UInt32, _ v: Double) -> Bool { (0...1).contains(v) && set?(id, Float(v)) == 0 }
  static func online() -> [CGDirectDisplayID] { var ids = [CGDirectDisplayID](repeating: 0, count: 16), n: UInt32 = 0; CGGetOnlineDisplayList(16, &ids, &n); return Array(ids[0..<Int(n)]) }

  static let real = ScreenHardware(find: {
    let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain")); defer { IOObjectRelease(root) }
    let lid = IORegistryEntryCreateCFProperty(root, "AppleClamshellState" as CFString, nil, 0)?.takeRetainedValue() as? Bool  // nil on a desktop Mac
    let found: [Found] = online().compactMap { id in
      if CGDisplayIsBuiltin(id) != 0 { return Found(id: id, name: "Built-in Display", builtin: true) }
      let d = info?(id)?.takeRetainedValue() as? [String: Any] ?? [:]
      // ThunderDisplay's own display, other apps' virtual ones and AirPlay aren't physical screens.
      if CGDisplayVendorNumber(id) == 0x5444 || d["kCGDisplayIsVirtualDevice"] as? Bool == true || d["kCGDisplayIsAirPlay"] as? Bool == true { return nil }
      let names = d["DisplayProductName"] as? [String: String]
      return Found(id: id, name: names?["en_US"] ?? names?.values.first ?? "External Display", builtin: false)
    }
    return (found, lid != nil, lid == true)
  }, read: panelRead, write: panelWrite, slowRead: { id in
    guard betterRunning else { return (nil, .needsBetterDisplay) }
    let v = better(["get", "-displayID=\(id)", "-hardwareBrightness"]).flatMap { Double($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    return v.map { (0...1).contains($0) } == true ? (v, .none) : (nil, .noControl)
  }, slowWrite: { id, v in
    // The backlight only, and clear any software dimming so the slider's full range is really visible.
    // BetterDisplay was once seen to fail a change that worked a moment later, so try twice.
    let a = ["set", "-displayID=\(id)", "-softwareBrightness=1", String(format: "-hardwareBrightness=%.3f", v)]
    if better(a) != nil { return true }; usleep(300_000); return better(a) != nil
  })

  private static let one = NSLock()
  private static var betterApp: NSRunningApplication? { NSRunningApplication.runningApplications(withBundleIdentifier: "pro.betterdisplay.BetterDisplay").first }
  private static var betterRunning: Bool { betterApp != nil }
  /// macOS can't control most third-party monitors, so go through BetterDisplay when it is running.
  private static func better(_ a: [String]) -> String? {
    one.lock(); defer { one.unlock() }  // one request at a time
    guard let exe = betterApp?.executableURL else { return nil }
    let p = Process(), o = Pipe(); p.executableURL = exe; p.arguments = a; p.standardOutput = o; p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return nil }
    let kill = DispatchWorkItem { p.terminate() }; DispatchQueue.global().asyncAfter(deadline: .now() + 3, execute: kill)
    let d = o.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit(); kill.cancel()
    let s = String(decoding: d, as: UTF8.self); if p.terminationStatus == 0 { return s }
    if a[0] == "set" { log("BetterDisplay: \(a.joined(separator: " ")) failed (\(p.terminationStatus)) \(s.prefix(80).trimmingCharacters(in: .whitespacesAndNewlines))") }
    return nil
  }
}

/// Keeps only the newest value per key and leaves a gap between rounds, so a dragged slider can't build up a backlog.
/// The last value is always delivered.
final class Latest<Key: Hashable> {
  private let q: DispatchQueue, gap: Double, work: (Key, Double) -> Void, lock = NSLock()
  private var pending: [Key: Double] = [:], busy = false
  init(_ q: DispatchQueue, gap: Double, _ work: @escaping (Key, Double) -> Void) { self.q = q; self.gap = gap; self.work = work }
  func put(_ k: Key, _ v: Double) {
    lock.lock(); pending[k] = v; let go = !busy; busy = true; lock.unlock()
    if go { q.async { self.run() } }
  }
  private func run() {
    lock.lock(); let now = pending; pending = [:]; if now.isEmpty { busy = false }; lock.unlock()
    if now.isEmpty { return }
    for (k, v) in now { work(k, v) }
    q.asyncAfter(deadline: .now() + gap) { self.run() }
  }
}

/// This Mac's physical screens. Everything runs on its own queues; it polls only while a menu on either Mac is open.
final class Screens {
  private let q = DispatchQueue(label: "screens", qos: .userInitiated), slow = DispatchQueue(label: "screens.slow", qos: .utility)
  private let hw: ScreenHardware
  private var found: [ScreenHardware.Found] = [], foundAt = -1e9, list: [Screen] = [], watchers = Set<String>(), timer: DispatchSourceTimer?
  private struct Slow { var level: Double?, reason = Screen.Reason.reading, readAt = -1e9, busy = false }
  private var slowOnes: [UInt32: Slow] = [:], written: [UInt32: (Double, Double)] = [:], refused: [UInt32: Double] = [:]
  private var isLinked: (ScreenHardware.Found) -> Bool = { _ in false }
  private lazy var fastOut = Latest<UInt32>(q, gap: 0.03) { [weak self] id, v in guard let self else { return }; self.wrote(id, v, self.hw.write(id, v)) }
  private lazy var slowOut = Latest<UInt32>(slow, gap: 0.1) { [weak self] id, v in guard let self else { return }; let ok = self.hw.slowWrite(id, v); self.q.async { self.wrote(id, v, ok) } }
  /// Both are called on the private queue.
  var onChange: ([Screen]) -> Void = { _ in }, onLinkedMove: (Double) -> Void = { _ in }
  init(_ hw: ScreenHardware = .real) { self.hw = hw }

  func refresh() { q.async { self.update(force: true) } }
  func link(_ f: @escaping (ScreenHardware.Found) -> Bool) { q.async { self.isLinked = f; if !self.list.isEmpty { self.update() } } }
  func watch(_ who: String, _ on: Bool) {
    q.async { [self] in
      if on { watchers.insert(who) } else { watchers.remove(who) }
      if on { refused = [:]; for k in slowOnes.keys { slowOnes[k]!.readAt = -1e9 }; update(force: true) }
      if watchers.isEmpty { timer?.cancel(); timer = nil } else if timer == nil {
        let t = DispatchSource.makeTimerSource(queue: q); t.schedule(deadline: .now() + 0.5, repeating: 0.5); t.setEventHandler { [weak self] in self?.update() }; t.resume(); timer = t
      }
    }
  }
  /// Changes one physical screen. Anything else, including a virtual display or a screen that has gone, is ignored.
  /// `announce` passes the change on when the screen is kept in sync; false when the change came from the other Mac's sync.
  func set(_ id: UInt32, _ v: Double, announce: Bool) {
    guard (0...1).contains(v) else { return }
    q.async { [self] in
      if nowMs() - foundAt > 1000 || !found.contains(where: { $0.id == id }) { update() }
      guard let f = found.first(where: { $0.id == id }) else { log("brightness: ignored a change for an unknown screen"); return }
      written[id] = (v, nowMs())
      if slowOnes[id] != nil { slowOut.put(id, v) } else { fastOut.put(id, v) }
      if announce, isLinked(f) { onLinkedMove(v) }
    }
  }
  private func wrote(_ id: UInt32, _ v: Double, _ ok: Bool) {
    if ok { refused[id] = nil; slowOnes[id]?.level = v; if written[id]?.0 == v { written[id] = (v, nowMs()) } }
    else { refused[id] = nowMs(); written[id] = nil; log("brightness: screen \(id) refused \(String(format: "%.2f", v))") }
    update()
  }
  private func update(force: Bool = false) {
    let f = hw.find(), now = nowMs(); foundAt = now
    // macOS reuses display IDs, so drop what we know when a different screen takes one.
    for old in found where !f.screens.contains(old) { slowOnes[old.id] = nil; written[old.id] = nil; refused[old.id] = nil }
    found = f.screens
    var out: [Screen] = found.map { s in
      var r = Screen(id: s.id, name: s.name, builtin: s.builtin, level: nil, linked: isLinked(s))
      let fast = hw.read(s.id)
      if let fast { r.level = fast; slowOnes[s.id] = nil }
      else if s.builtin { r.reason = .noControl }
      else { let c = slowOnes[s.id] ?? Slow(); slowOnes[s.id] = c; r.level = c.level; r.reason = c.reason; readSlowly(s, now) }
      // A monitor takes a moment to report what it was just told.
      if r.level != nil, let w = written[s.id], now - w.1 < 1500 { r.level = w.0 }
      if let t = refused[s.id], now - t < 4000 { r.level = nil; r.reason = .refused }
      return r
    }
    if f.laptop, !out.contains(where: \.builtin) { out.append(Screen(id: 0, name: "Built-in Display", builtin: true, level: nil, reason: f.lidClosed ? .lidClosed : .off)) }
    out.sort { ($0.builtin ? 0 : 1, $0.id) < ($1.builtin ? 0 : 1, $1.id) }
    if force || out != list { list = out; onChange(out) }
  }
  private func readSlowly(_ s: ScreenHardware.Found, _ now: Double) {
    guard let c = slowOnes[s.id], !c.busy, now - c.readAt > 2000 else { return }
    slowOnes[s.id]!.busy = true
    slow.async { [self] in
      let (v, why) = hw.slowRead(s.id)
      q.async { [self] in
        guard found.contains(s), slowOnes[s.id] != nil else { return }
        slowOnes[s.id] = Slow(level: v, reason: why, readAt: nowMs(), busy: false); update()
      }
    }
  }
}

/// Shares both Macs' screens over the `.brightness` message. Use on the main thread.
/// Kinds 0–3 are BrightnessSync's. Added here: 4 screen list, 5 set one screen, 6 start or stop watching.
/// An older viewer ignores these, but an older host reads any unknown kind as "sync off" —
/// so the host speaks first, and the viewer only answers a host that has sent a list.
final class ScreenLink {
  enum Peer { case away, waiting, ready, old }
  let screens: Screens, host: Bool
  /// Called on a private serial queue, so order is kept and the main thread never waits for the cable.
  var send: (Data) -> Void = { _ in }
  var changed: () -> Void = {}
  /// Viewer only: the streamed picture's own level. `setStream` is called on the main thread.
  var streamName: () -> String = { "" }, setStream: ((Double) -> Void)?
  private(set) var streamLevel = 1.0
  var streaming = false { didSet { if streaming != oldValue { streamChanged() } } }
  private lazy var streamOut = Latest<Int>(out, gap: 0.05) { [weak self] _, v in DispatchQueue.main.async { UserDefaults.standard.set(v, forKey: "streamLevel"); self?.sendList() } }
  private(set) var peer = Peer.away, mine: [Screen] = [], theirs: [Screen] = [], theirName: String
  private let out = DispatchQueue(label: "screens.out", qos: .userInitiated)
  private var opened = false, session = 0
  // Separate queues, so a stalled cable never holds up this Mac's own sliders.
  private lazy var here = Latest<UInt32>(DispatchQueue(label: "screens.here", qos: .userInitiated), gap: 0.05) { [weak self] id, v in self?.screens.set(id, v, announce: true) }
  private lazy var there = Latest<UInt32>(out, gap: 0.05) { [weak self] id, v in self?.send(Self.setMessage(id, v)) }
  var macName = SCDynamicStoreCopyComputerName(nil, nil) as String? ?? "This Mac"

  init(_ screens: Screens, host: Bool) {
    self.screens = screens; self.host = host; theirName = UserDefaults.standard.string(forKey: "peerName") ?? "Other Mac"
    screens.onChange = { [weak self] l in DispatchQueue.main.async { guard let self else { return }; self.mine = l; self.sendList(); self.changed() } }
  }
  /// Puts back the level from last time.
  func startStream(name: @escaping () -> String, _ f: @escaping (Double) -> Void) {
    streamName = name; setStream = f
    if let v = UserDefaults.standard.object(forKey: "streamLevel") as? Double, (0...1).contains(v) { streamLevel = v }
    f(streamLevel); changed()
  }
  func streamChanged() { sendList(); changed() }
  private func moveStream(_ v: Double) {
    guard let setStream, streaming, (0...1).contains(v) else { return }
    streamLevel = v; setStream(v); streamOut.put(0, v); changed()
  }
  /// This Mac's rows: its physical screens, then the desktop it is streaming.
  var myRows: [Screen] {
    guard setStream != nil else { return mine }
    return mine + [Screen(id: Screen.streamID, name: streamName(), builtin: false, level: streaming ? streamLevel : nil, reason: streaming ? .none : .notStreaming, stream: true)]
  }
  func post(_ d: Data) { out.async { self.send(d) } }
  private func sendList() { if peer == .ready || (host && peer != .away) { post(Self.listMessage(macName, myRows)) } }
  func connect() {
    guard peer == .away else { return }
    peer = .waiting; session += 1; let s = session; if host { screens.refresh() }; changed()
    DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in guard let self, self.session == s, self.peer == .waiting else { return }; self.peer = .old; self.changed() }
  }
  func disconnect() { guard peer != .away else { return }; peer = .away; session += 1; screens.watch("peer", false); changed() }
  func menu(open: Bool) { opened = open; screens.watch("menu", open); if peer == .ready { post(Self.watchMessage(open)) } }
  func move(mine: Bool, _ id: UInt32, _ v: Double) { if mine, id == Screen.streamID { moveStream(v) } else if mine { here.put(id, v) } else if peer == .ready { there.put(id, v) } }

  /// The other Mac's rows, including why they can't be used.
  var theirRows: [Screen] {
    let known = theirs.isEmpty ? [Screen(id: 0, name: "Built-in Display", builtin: true, level: nil)] : theirs
    let why: Screen.Reason
    switch peer { case .ready: return theirs; case .away: why = .notConnected; case .waiting: why = .reading; case .old: why = .oldApp }
    return known.map { var s = $0; s.level = nil; s.reason = why; s.linked = false; return s }
  }
  /// Returns false for messages that belong to BrightnessSync. Bad ones are dropped.
  func receive(_ d: Data) -> Bool {
    var u = Unpacker(d); let kind = u.u(); guard !u.short, kind > 3 else { return false }
    guard peer != .away else { return true }
    switch kind {
    case 4:
      guard let (name, list) = Self.parseList(d) else { log("brightness: bad screen list"); return true }
      let first = peer != .ready; peer = .ready; theirs = list
      if name != theirName { theirName = name; UserDefaults.standard.set(name, forKey: "peerName") }
      if first { if !host { screens.refresh() }; if opened { post(Self.watchMessage(true)) } }
      changed()
    case 5:
      let id = u.u(), v = u.f(); guard !u.short, u.rest.isEmpty, id != 0, (0...1).contains(v) else { log("brightness: bad level"); return true }
      if id == Screen.streamID { moveStream(v) } else { screens.set(id, v, announce: true) }
    case 6:
      let on = u.u(); guard !u.short, on <= 1 else { return true }; screens.watch("peer", on == 1)
    default: break
    }
    return true
  }

  static func setMessage(_ id: UInt32, _ v: Double) -> Data { var p = Packer(); p.u(5); p.u(id); p.f(v); return p.d }
  static func watchMessage(_ on: Bool) -> Data { var p = Packer(); p.u(6); p.u(on ? 1 : 0); return p.d }
  static func listMessage(_ mac: String, _ l: [Screen]) -> Data {
    var p = Packer(); p.u(4); p.s(mac); p.u(UInt32(min(l.count, 16)))
    for s in l.prefix(16) { p.u(s.id); p.u((s.builtin ? 1 : 0) | (s.linked ? 2 : 0) | (s.stream ? 4 : 0)); p.u(s.reason.rawValue); p.f(s.level ?? -1); p.s(s.name) }
    return p.d
  }
  static func parseList(_ d: Data) -> (String, [Screen])? {
    var u = Unpacker(d); guard u.u() == 4, let mac = u.s() else { return nil }
    let n = u.u(); guard !u.short, n <= 16 else { return nil }
    var l: [Screen] = []
    for _ in 0..<n {
      let id = u.u(), flags = u.u(), why = u.u(), v = u.f(); guard let name = u.s(), !u.short else { return nil }
      guard !l.contains(where: { $0.id == id }) else { return nil }
      let ok = (0...1).contains(v) && id != 0
      l.append(Screen(id: id, name: name, builtin: flags & 1 != 0, level: ok ? v : nil, reason: ok ? .none : Screen.Reason(rawValue: why) ?? .none, linked: flags & 2 != 0, stream: flags & 4 != 0))
    }
    return (mac, l)
  }
}
