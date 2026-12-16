import Foundation

extension Tests {
  /// Never touches this Mac's real sleep setting.
  static func lid() {
    check(LidGuard.hostNeeds(connected: true, hasScreen: true, onAC: false), "lid: a streaming host stays awake on battery")
    check(LidGuard.hostNeeds(connected: false, hasScreen: true, onAC: true), "lid: a waiting host stays awake on power")
    check(!LidGuard.hostNeeds(connected: false, hasScreen: true, onAC: false), "lid: a waiting host may sleep on battery")
    check(!LidGuard.hostNeeds(connected: false, hasScreen: false, onAC: true), "lid: an unused host may sleep")
    check(LidGuard.viewerNeeds(live: true, monitor: true) && !LidGuard.viewerNeeds(live: true, monitor: false), "lid: a viewer needs its own monitor")

    let path = NSTemporaryDirectory() + "lid-test-\(getpid())"; defer { unlink(path) }
    var t = 0.0, need = false, calls: [Bool] = [], ok = true
    func size() -> Int { (try? Data(contentsOf: URL(fileURLWithPath: path)).count) ?? 0 }
    func make() -> LidGuard { LidGuard(path: path, watch: false, clock: { t }, apply: { calls.append($0); return ok }, needed: { need }) }
    var g: LidGuard? = make()
    g!.update(); check(calls.isEmpty, "lid: an idle app leaves sleep alone")
    need = true; g!.update(); g!.update(); check(calls == [true, true] && size() == 1, "lid: held, and repeated on every tick")
    need = false; t += 59_000; g!.update(); check(calls.last == true, "lid: a short disconnect keeps it awake")
    ok = false; t += 2_000; g!.update(); check(size() == 1, "lid: a failed release isn't forgotten")
    ok = true; g!.update(); check(calls.last == false && size() == 0, "lid: let go after the grace period")
    let n = calls.count; g!.update(); check(calls.count == n, "lid: let go only once")

    need = true; g!.update(); var cleared = 0
    let done = DispatchSemaphore(value: 0)
    // The lock belongs to the open file, so a second open in this process waits as another process would.
    Thread.detachNewThread { LidGuard.runWatcher(path, grace: 0.1) { on in if !on { cleared += 1 }; return true }; done.signal() }
    check(done.wait(timeout: .now() + 0.5) == .timedOut && cleared == 0, "lid: the watcher waits while the app runs")
    need = false; t += 61_000; g!.update()
    check(done.wait(timeout: .now() + 2) == .success && cleared == 0, "lid: the watcher does nothing after a normal release")

    try? Data("1".utf8).write(to: URL(fileURLWithPath: path))  // as a crash leaves it
    LidGuard.runWatcher(path, grace: 0.05) { on in if !on { cleared += 1 }; return true }
    check(cleared == 1 && size() == 0, "lid: the watcher lets go after a crash")

    need = true; g!.update(); need = false; calls = []
    let spare = make(); t += 61_000; spare.update(); check(calls.isEmpty && size() == 1, "lid: a second copy leaves the first one's hold alone")
    g!.update(); check(calls == [false] && size() == 0, "lid: the first copy still lets go")

    try? Data("1".utf8).write(to: URL(fileURLWithPath: path)); calls = []; g = make()
    g!.update(); check(calls == [true], "lid: a restarted app carries on")
    t += 61_000; g!.update(); check(calls.last == false && size() == 0, "lid: a restarted app lets go if nobody connects")
  }
}
