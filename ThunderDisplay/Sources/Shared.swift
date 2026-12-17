import Foundation
import CryptoKit
import Darwin

let tcpPort: UInt16 = 47777, udpPort: UInt16 = 47778
let iface = ProcessInfo.processInfo.environment["TD_IFACE"] ?? "bridge0"
func nowMs() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e6 }

private let logLock = NSLock()
func log(_ s: String) {
  logLock.lock(); defer { logLock.unlock() }
  let line = "\(ISO8601DateFormatter().string(from: Date())) \(s)\n"
  FileHandle.standardError.write(line.data(using: .utf8)!)
  #if !TESTS
  let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/ThunderDisplay.log")
  if let h = try? FileHandle(forWritingTo: url) { _ = try? h.seekToEnd(); try? h.write(contentsOf: line.data(using: .utf8)!); try? h.close() }
  else { try? line.write(to: url, atomically: true, encoding: .utf8) }
  #endif
}

enum Msg: UInt8 { case video = 1, cursor, pong, openSettings, brightness, hello = 10, ping, input, visible }

/// Both Macs hold the same random key; each side proves it before any video or input flows.
func loadKey() -> SymmetricKey? {
  let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/ThunderDisplay/pairing.key")
  guard let d = try? Data(contentsOf: url), d.count == 32 else { return nil }
  return SymmetricKey(data: d)
}
func proof(_ key: SymmetricKey, _ role: String, _ a: Data, _ b: Data) -> Data {
  Data(HMAC<SHA256>.authenticationCode(for: Data(role.utf8) + a + b, using: key))
}
func randomBytes(_ n: Int) -> Data { var d = Data(count: n); d.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, n) }; return d }

struct Packer {
  var d = Data()
  mutating func f(_ v: Double) { withUnsafeBytes(of: v) { d.append(contentsOf: $0) } }
  mutating func u(_ v: UInt32) { withUnsafeBytes(of: v) { d.append(contentsOf: $0) } }
  mutating func s(_ v: String) { let b = Data(v.prefix(60).utf8.prefix(200)); u(UInt32(b.count)); d.append(b) }
}
struct Unpacker {
  let d: Data; var o = 0
  /// Set once anything was missing; the values read are then placeholders.
  private(set) var short = false
  init(_ d: Data) { self.d = d }
  mutating func take<T>(_ z: T) -> T {
    let n = MemoryLayout<T>.size; guard o + n <= d.count else { short = true; return z }
    var v = z; withUnsafeMutableBytes(of: &v) { p in _ = d.copyBytes(to: p, from: d.startIndex + o ..< d.startIndex + o + n) }; o += n; return v
  }
  mutating func f() -> Double { take(0.0) }
  mutating func u() -> UInt32 { take(UInt32(0)) }
  /// Short text from the other Mac, made safe to show in a menu.
  mutating func s() -> String? {
    let n = Int(u()); guard !short, n <= 200, o + n <= d.count else { short = true; return nil }
    let t = String(decoding: rest.prefix(n), as: UTF8.self); o += n
    return String(String.UnicodeScalarView(t.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0) }))
  }
  var rest: Data { d.dropFirst(o) }
}

/// Length-prefixed messages over a blocking TCP socket: [u32 length][u8 type][payload].
final class Conn {
  private var fd: Int32
  private let wlock = NSLock()
  private let flock = NSLock()
  init(fd: Int32) {
    self.fd = fd
    var one: Int32 = 1, buf: Int32 = 4 << 20
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, 4); setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, 4)
    setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &buf, 4); setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &buf, 4)
    setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &one, 4)
    var idle: Int32 = 3; setsockopt(fd, IPPROTO_TCP, TCP_KEEPALIVE, &idle, 4)
    setsockopt(fd, IPPROTO_TCP, TCP_KEEPINTVL, &one, 4); setsockopt(fd, IPPROTO_TCP, TCP_KEEPCNT, &idle, 4)
  }
  deinit { Darwin.close(fd) }
  func shut() { flock.lock(); shutdown(fd, SHUT_RDWR); flock.unlock() }
  func timeout(_ sec: Int) { var t = timeval(tv_sec: sec, tv_usec: 0); setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &t, socklen_t(MemoryLayout<timeval>.size)) }

  func readExact(_ p: UnsafeMutableRawPointer, _ n: Int) -> Bool {
    var got = 0
    while got < n { let r = recv(fd, p + got, n - got, 0); if r > 0 { got += r } else if r < 0 && errno == EINTR { continue } else { return false } }
    return true
  }
  private func writeAll(_ p: UnsafeRawPointer, _ n: Int) -> Bool {
    var s = 0
    while s < n { let r = Darwin.send(fd, p + s, n - s, 0); if r > 0 { s += r } else if r < 0 && errno == EINTR { continue } else { return false } }
    return true
  }
  @discardableResult func send(_ type: Msg, _ head: Data, _ body: UnsafeRawBufferPointer? = nil) -> Bool {
    var pre = Data(); let len = UInt32(head.count + (body?.count ?? 0))
    withUnsafeBytes(of: len) { pre.append(contentsOf: $0) }; pre.append(type.rawValue); pre.append(head)
    wlock.lock(); defer { wlock.unlock() }
    guard pre.withUnsafeBytes({ writeAll($0.baseAddress!, $0.count) }) else { return false }
    if let b = body, let p = b.baseAddress { return writeAll(p, b.count) }
    return true
  }
  func header() -> (Msg, Int)? {
    var h = [UInt8](repeating: 0, count: 5)
    while readExact(&h, 5) {
      let n = Int(h[0]) | Int(h[1]) << 8 | Int(h[2]) << 16 | Int(h[3]) << 24
      if let m = Msg(rawValue: h[4]) { return (m, n) }
      guard body(n) != nil else { return nil }  // a newer app's message: skip it
    }
    return nil
  }
  func body(_ n: Int) -> Data? {
    guard n <= 8 << 20 else { return nil }; if n == 0 { return Data() }
    var d = Data(count: n); return d.withUnsafeMutableBytes { readExact($0.baseAddress!, n) } ? d : nil
  }
  /// Mutual challenge-response. `server` speaks first.
  func authenticate(_ key: SymmetricKey, server: Bool) -> Bool {
    timeout(5); defer { timeout(0) }
    let mine = randomBytes(32); var theirs = Data(count: 32), mac = Data(count: 32)
    guard mine.withUnsafeBytes({ writeAll($0.baseAddress!, 32) }), theirs.withUnsafeMutableBytes({ readExact($0.baseAddress!, 32) }) else { return false }
    let (s, c) = server ? (mine, theirs) : (theirs, mine)
    let clientProof = proof(key, "client", s, c), serverProof = proof(key, "server", s, c)
    if server {
      guard mac.withUnsafeMutableBytes({ readExact($0.baseAddress!, 32) }), HMAC<SHA256>.isValidAuthenticationCode(mac, authenticating: Data("client".utf8) + s + c, using: key) else { return false }
      return serverProof.withUnsafeBytes { writeAll($0.baseAddress!, 32) }
    }
    guard clientProof.withUnsafeBytes({ writeAll($0.baseAddress!, 32) }), mac.withUnsafeMutableBytes({ readExact($0.baseAddress!, 32) }) else { return false }
    return HMAC<SHA256>.isValidAuthenticationCode(mac, authenticating: Data("server".utf8) + s + c, using: key)
  }
}

func addr6(_ a: in6_addr, _ port: UInt16, _ scope: UInt32) -> sockaddr_in6 {
  var s = sockaddr_in6(); s.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size); s.sin6_family = sa_family_t(AF_INET6)
  s.sin6_port = port.bigEndian; s.sin6_addr = a; s.sin6_scope_id = scope; return s
}
func withSA<R>(_ s: inout sockaddr_in6, _ f: (UnsafeMutablePointer<sockaddr>, socklen_t) -> R) -> R {
  withUnsafeMutablePointer(to: &s) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { f($0, socklen_t(MemoryLayout<sockaddr_in6>.size)) } }
}
func boundSocket(_ type: Int32, port: UInt16) -> Int32? {
  let fd = socket(AF_INET6, type, 0); guard fd >= 0 else { return nil }
  var one: Int32 = 1, idx = Int32(if_nametoindex(iface))
  setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, 4); setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &one, 4)
  // Only ever talk over the Thunderbolt bridge, never Wi-Fi.
  guard idx > 0, setsockopt(fd, IPPROTO_IPV6, IPV6_BOUND_IF, &idx, 4) == 0 else { close(fd); return nil }
  var a = addr6(in6addr_any, port, 0)
  guard withSA(&a, { bind(fd, $0, $1) }) == 0 else { log("bind \(port): \(String(cString: strerror(errno)))"); close(fd); return nil }
  return fd
}
func isLinkLocal(_ a: sockaddr_in6) -> Bool { withUnsafeBytes(of: a.sin6_addr) { $0[0] == 0xfe && $0[1] & 0xc0 == 0x80 } }

/// Finds the other Mac on the cable, so changing link-local addresses never matter.
/// macOS didn't deliver our multicast UDP to the host, so list neighbours with ping6 and ask each one directly.
func discover() -> sockaddr_in6? {
  let last = UserDefaults.standard.string(forKey: "peer")
  if let last, let a = probe(last) { return a }
  let p = Process(), out = Pipe()
  p.executableURL = URL(fileURLWithPath: "/sbin/ping6"); p.arguments = ["-c", "2", "-i", "0.3", "ff02::1%\(iface)"]
  p.standardOutput = out; p.standardError = FileHandle.nullDevice
  guard (try? p.run()) != nil else { return nil }
  let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self); p.waitUntilExit()
  var seen = Set<String>()
  for l in text.split(separator: "\n") where l.contains(" bytes from ") {
    guard let host = l.components(separatedBy: " from ").last?.split(separator: "%").first.map(String.init), seen.insert(host).inserted, host != last else { continue }
    if let a = probe(host) { UserDefaults.standard.set(host, forKey: "peer"); return a }
  }
  return nil
}
private func probe(_ host: String) -> sockaddr_in6? {
  guard let fd = boundSocket(SOCK_DGRAM, port: 0) else { return nil }; defer { close(fd) }
  var t = timeval(tv_sec: 0, tv_usec: 300_000); setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &t, socklen_t(MemoryLayout<timeval>.size))
  var a = in6_addr(); guard inet_pton(AF_INET6, host, &a) == 1 else { return nil }
  var to = addr6(a, udpPort, if_nametoindex(iface)); let q = Array("TDISC1".utf8)
  guard withSA(&to, { sendto(fd, q, q.count, 0, $0, $1) }) == q.count else { log("probe: \(String(cString: strerror(errno)))"); return nil }
  var from = sockaddr_in6(), buf = [UInt8](repeating: 0, count: 16), l = socklen_t(MemoryLayout<sockaddr_in6>.size)
  let n = withSA(&from) { p, _ in recvfrom(fd, &buf, 16, 0, p, &l) }
  return n == 6 && buf[0..<6].elementsEqual("THERE1".utf8) && isLinkLocal(from) ? from : nil
}

func percentile(_ a: [Double], _ p: Double) -> Double { if a.isEmpty { return 0 }; let s = a.sorted(); return s[min(s.count - 1, Int(Double(s.count) * p))] }

#if !TESTS
@main enum Main {
  static func main() {
    signal(SIGPIPE, SIG_IGN)
    let a = CommandLine.arguments; if a.count == 3, a[1] == "--lid-watch" { LidGuard.runWatcher(a[2]); return }
    let role = CommandLine.arguments.contains("--host") ? "host" : CommandLine.arguments.contains("--client") ? "client" : Bundle.main.infoDictionary?["TDRole"] as? String
    if role == "host" { runHost() } else { runClient() }
  }
}
#endif
