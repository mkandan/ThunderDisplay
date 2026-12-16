import AppKit

/// While the virtual desktop is the main display, macOS sends the brightness keys to it.
/// Catch them and adjust the host's own built-in panel instead.
final class BrightnessKeys {
  private var tap: CFMachPort?
  /// Only take the keys over while the virtual display exists.
  var active: () -> Bool = { false }
  /// Reports the new level after a key press on this Mac.
  var onStep: (Double) -> Void = { _ in }
  var panel: CGDirectDisplayID? { ScreenHardware.online().first { CGDisplayIsBuiltin($0) != 0 } }
  func start() {
    guard tap == nil else { return }
    let mask = CGEventMask(1 << 14 | 1 << CGEventType.keyDown.rawValue | 1 << CGEventType.keyUp.rawValue)  // 14 = system-defined media keys
    // At the HID level, so apps such as MonitorControl, which listen per session, can't take the keys first.
    tap = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask, callback: { _, type, e, ref in
      let me = Unmanaged<BrightnessKeys>.fromOpaque(ref!).takeUnretainedValue()
      if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput { if let t = me.tap { CGEvent.tapEnable(tap: t, enable: true) }; return Unmanaged.passUnretained(e) }
      return me.handle(type, e) ? nil : Unmanaged.passUnretained(e)
    }, userInfo: Unmanaged.passUnretained(self).toOpaque())
    guard let tap else { log("brightness keys: could not listen"); return }
    CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes); log("brightness keys: ready")
  }
  private func handle(_ type: CGEventType, _ e: CGEvent) -> Bool {
    var up = false, down = false
    if type == .keyDown || type == .keyUp {
      let c = e.getIntegerValueField(.keyboardEventKeycode); guard c == 144 || c == 145 else { return false }
      up = c == 144; down = type == .keyDown
    } else {
      guard let n = NSEvent(cgEvent: e), n.subtype.rawValue == 8 else { return false }
      let code = (n.data1 & 0xFFFF0000) >> 16; guard code == 2 || code == 3 else { return false }  // NX_KEYTYPE_BRIGHTNESS_UP / _DOWN
      up = code == 2; down = (n.data1 & 0xFF00) >> 8 == 0xA
    }
    guard active(), let p = panel else { return false }
    if down { step(p, up, fine: e.flags.contains(.maskShift) && e.flags.contains(.maskAlternate)) }
    return true
  }
  @discardableResult private func step(_ p: CGDirectDisplayID, _ up: Bool, fine: Bool) -> Bool {
    guard let v = ScreenHardware.panelRead(p) else { log("brightness: can't read panel"); return false }
    let n = min(max(v + (up ? 1 : -1) * (fine ? 1.0 / 64 : 1.0 / 16), 0), 1), ok = ScreenHardware.panelWrite(p, n)
    log(String(format: "brightness: built-in %.2f -> %.2f %@", v, n, ok ? "ok" : "refused"))
    if ok { onStep(n) }
    return ok
  }
  func resetVirtual(_ id: CGDirectDisplayID) { log("virtual display brightness reset \(ScreenHardware.panelWrite(id, 1) ? "ok" : "refused")") }
}
