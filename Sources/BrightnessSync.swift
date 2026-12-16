import AppKit

/// Optional link between the two Macs' brightness. Off: nothing is read, sent or applied.
/// On: the host adopts this Mac's level, then a change on either side is copied to the other.
final class BrightnessSync {
  private let q = DispatchQueue(label: "brightness"), screens: Screens
  private var on = false, last: Double?, quietUntil = 0.0, timer: DispatchSourceTimer?
  var send: (Data) -> Void = { _ in }
  var display: () -> CGDirectDisplayID = { CGMainDisplayID() }
  init(_ screens: Screens) { self.screens = screens }
  // kind: 0 sync off, 1 sync on, 2 level, 3 host asks the viewer to flip the setting. ScreenLink adds 4 to 6.
  static func message(_ kind: UInt32, _ level: Double = 0) -> Data { var p = Packer(); p.u(kind); p.f(level); return p.d }

  /// Call on connect and whenever the setting changes.
  func update(enabled: Bool) {
    let id = display()
    q.async { [self] in
      timer?.cancel(); timer = nil; on = enabled; last = nil; send(Self.message(enabled ? 1 : 0))
      guard enabled else { return }
      guard let v = read(id) else { log("brightness sync: can't read this display"); return }
      last = v; send(Self.message(2, v)); log(String(format: "brightness sync on at %.2f", v))
      let t = DispatchSource.makeTimerSource(queue: q); t.schedule(deadline: .now() + 0.5, repeating: 0.5)
      t.setEventHandler { [weak self] in self?.poll() }; t.resume(); timer = t
    }
  }
  func stop() { q.async { [self] in timer?.cancel(); timer = nil; on = false } }
  func apply(_ d: Data) {
    var u = Unpacker(d); guard u.u() == 2 else { return }; let v = u.f(); guard (0...1).contains(v) else { return }
    let id = display()
    q.async { [self] in guard on else { return }; screens.set(id, v, announce: false); settle(v) }
  }
  /// The slider of the screen kept in sync was moved on this Mac, or from the other one.
  func moved(_ v: Double) { q.async { [self] in guard on else { return }; settle(v); send(Self.message(2, v)) } }
  private func settle(_ v: Double) { last = v; quietUntil = nowMs() + 2000 }  // monitors take a moment to report a change
  private func poll() {
    let id = DispatchQueue.main.sync { display() }
    guard let v = read(id) else { return }
    defer { last = v }
    // Ignore our own change settling, and the slow drift of automatic brightness.
    guard let l = last, nowMs() > quietUntil, abs(v - l) >= 0.02 else { return }
    send(Self.message(2, v)); log(String(format: "brightness sync: sent %.2f", v))
  }
  private func read(_ id: CGDirectDisplayID) -> Double? { ScreenHardware.real.read(id) ?? ScreenHardware.real.slowRead(id).0 }
}
