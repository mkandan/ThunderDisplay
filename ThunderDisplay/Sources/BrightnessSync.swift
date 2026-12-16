import AppKit

/// Optional link between the two Macs' brightness. Off: nothing is read, sent or applied.
/// On: the host adopts this Mac's level, then a change on either side is copied to the other.
final class BrightnessSync {
  private typealias Get = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
  private typealias Set = @convention(c) (CGDirectDisplayID, Float) -> Int32
  private let q = DispatchQueue(label: "brightness"), get: Get?, set: Set?
  private var on = false, last: Double?, quietUntil = 0.0, timer: DispatchSourceTimer?
  var send: (Data) -> Void = { _ in }
  var display: () -> CGDirectDisplayID = { CGMainDisplayID() }
  init() {
    let h = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY)
    get = h.flatMap { dlsym($0, "DisplayServicesGetBrightness") }.map { unsafeBitCast($0, to: Get.self) }
    set = h.flatMap { dlsym($0, "DisplayServicesSetBrightness") }.map { unsafeBitCast($0, to: Set.self) }
  }
  // kind: 0 sync off, 1 sync on, 2 level, 3 host asks the viewer to flip the setting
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
    q.async { [self] in guard on else { return }; write(id, v); last = v; quietUntil = nowMs() + 1200 }
  }
  private func poll() {
    let id = DispatchQueue.main.sync { display() }
    guard let v = read(id) else { return }
    defer { last = v }
    // Ignore our own change settling, and the slow drift of automatic brightness.
    guard let l = last, nowMs() > quietUntil, abs(v - l) >= 0.02 else { return }
    send(Self.message(2, v)); log(String(format: "brightness sync: sent %.2f", v))
  }
  private func read(_ id: CGDirectDisplayID) -> Double? {
    var f: Float = 0; if let get, get(id, &f) == 0 { return Double(f) }
    return better(["get", "-displayID=\(id)", "-brightness"]).flatMap { Double($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
  }
  private func write(_ id: CGDirectDisplayID, _ v: Double) {
    if let set, set(id, Float(v)) == 0 { return }
    if better(["set", "-displayID=\(id)", String(format: "-brightness=%.3f", v)]) == nil { log("brightness sync: can't set this display") }
  }
  /// macOS can't control most third-party monitors, so go through BetterDisplay when it is running.
  private func better(_ a: [String]) -> String? {
    guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: "pro.betterdisplay.BetterDisplay").first, let exe = app.executableURL else { return nil }
    let p = Process(), o = Pipe(); p.executableURL = exe; p.arguments = a; p.standardOutput = o; p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return nil }
    let kill = DispatchWorkItem { p.terminate() }; DispatchQueue.global().asyncAfter(deadline: .now() + 3, execute: kill)
    let d = o.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit(); kill.cancel()
    return p.terminationStatus == 0 ? String(decoding: d, as: UTF8.self) : nil
  }
}
