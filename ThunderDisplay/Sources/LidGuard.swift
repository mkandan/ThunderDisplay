import Foundation
import CoreGraphics
import IOKit
import IOKit.ps

/// Keeps a Mac running with its lid closed, as a real external monitor does.
///
/// The kernel sleeps on lid close unless (external display && on AC) || a "clamshell sleep disabled" bit is set.
/// Power assertions and caffeinate don't reliably count. This sets that bit, the one powerd uses, and needs no admin rights.
/// The kernel never clears it when a process dies, so a small watcher process does; otherwise a crash could leave a Mac
/// awake in a bag. Clearing it with the lid closed makes the kernel reconsider at once.
final class LidGuard {
  /// How long to stay awake after the reason ends, so a pulled cable or an app update doesn't cause sleep.
  static let grace = 60.0
  /// The Mac being shown: always while a viewer is connected, even on battery. While only waiting for one to return, like a
  /// real monitor: on AC only, so an unplugged Mac in a bag still sleeps.
  static func hostNeeds(connected: Bool, hasScreen: Bool, onAC: Bool) -> Bool { connected || (hasScreen && onAC) }
  /// The Mac showing it: only while it has a monitor of its own to show the stream on.
  static func viewerNeeds(live: Bool, monitor: Bool) -> Bool { live && monitor }

  private let needed: () -> Bool, apply: (Bool) -> Bool, clock: () -> Double, path: String, watch: Bool
  private var held: Bool, last: Double, fd: Int32 = -1, watcher: Process?, timer: Timer?, failed = false
  init(path: String, watch: Bool = true, clock: @escaping () -> Double = nowMs, apply: @escaping (Bool) -> Bool = LidGuard.setKernel, needed: @escaping () -> Bool) {
    self.path = path; self.watch = watch; self.clock = clock; self.apply = apply; self.needed = needed
    // A non-empty file means an earlier run never let go: carry on from it, then let go after the grace period.
    held = ((try? Data(contentsOf: URL(fileURLWithPath: path))) ?? Data()).isEmpty == false; last = clock()
  }
  static func file(_ role: String) -> String { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/ThunderDisplay/awake-\(role)").path }

  func start() {
    update()
    let t = Timer(timeInterval: 5, repeats: true) { [weak self] _ in self?.update() }
    RunLoop.main.add(t, forMode: .common); timer = t
  }
  func update() {
    let want = needed(); if want { last = clock() }
    if want || (held && clock() - last < Self.grace * 1000) { hold() } else if held { release() }
  }
  private func hold() {
    if fd < 0 {
      fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
      if fd >= 0, flock(fd, LOCK_EX | LOCK_NB) != 0 { close(fd); fd = -1 }  // a watcher has it for a moment: try again next time
      guard fd >= 0 else { return }
      _ = pwrite(fd, "1", 1, 0)
    }
    if watch, watcher?.isRunning != true {
      let p = Process(); p.executableURL = Bundle.main.executableURL; p.arguments = ["--lid-watch", path]
      do { try p.run(); watcher = p } catch { log("lid: no watcher, so leaving sleep alone: \(error.localizedDescription)"); return }
    }
    // Repeated on every tick: powerd shares this bit and can clear it.
    let ok = apply(true)
    if ok, !held || failed { log("lid: closing it won't put this Mac to sleep") } else if !ok, !failed { log("lid: macOS refused to keep this Mac awake") }
    failed = !ok; held = true
  }
  private func release() {
    if fd < 0 {  // left over from an earlier run; if another copy of the app holds it now, it's theirs
      fd = open(path, O_RDWR | O_CLOEXEC)
      if fd >= 0, flock(fd, LOCK_EX | LOCK_NB) != 0 { close(fd); fd = -1; held = false; return }
    }
    guard apply(false) else { return }  // try again next time
    held = false; failed = false; watcher?.terminate(); watcher = nil
    if fd >= 0 { ftruncate(fd, 0); close(fd); fd = -1 }
    log("lid: closing it puts this Mac to sleep again")
  }

  /// Runs as its own process. The app's lock ends with the app, however it ends; then let go unless a new one took over.
  static func runWatcher(_ path: String, grace: Double = LidGuard.grace, apply: (Bool) -> Bool = LidGuard.setKernel) {
    setsid(); signal(SIGHUP, SIG_IGN)
    let fd = open(path, O_RDWR | O_CLOEXEC); guard fd >= 0 else { return }; defer { close(fd) }
    while flock(fd, LOCK_EX) != 0 { if errno != EINTR { return } }
    flock(fd, LOCK_UN); usleep(UInt32(grace * 1e6))
    guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return }
    var b: UInt8 = 0; guard pread(fd, &b, 1, 0) == 1 else { return }  // already let go
    if apply(false) { ftruncate(fd, 0); log("lid: the app is gone; closing it puts this Mac to sleep again") }
  }

  static func setKernel(_ on: Bool) -> Bool {
    let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain")); defer { IOObjectRelease(root) }
    var c: io_connect_t = 0; guard IOServiceOpen(root, mach_task_self_, 0, &c) == KERN_SUCCESS else { return false }; defer { IOServiceClose(c) }
    var v: UInt64 = on ? 1 : 0, n: UInt32 = 0
    return IOConnectCallScalarMethod(c, 12 /* kPMSetClamshellSleepState, IOPMLibDefs.h */, &v, 1, nil, &n) == KERN_SUCCESS
  }
  static var onAC: Bool {
    let i = IOPSCopyPowerSourcesInfo().takeRetainedValue()
    return IOPSGetProvidingPowerSourceType(i).takeUnretainedValue() as String == kIOPMACPowerKey
  }
  static var hasMonitor: Bool { ScreenHardware.online().contains { CGDisplayIsBuiltin($0) == 0 && CGDisplayVendorNumber($0) != 0x5444 } }
}
