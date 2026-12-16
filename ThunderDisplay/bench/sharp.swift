import AppKit
import CoreImage
import Metal
import ScreenCaptureKit
import VideoToolbox
// Measures how sharp the picture is after each stage: capture scaling, ProRes, and the viewer's own shader.
// Shows a small pattern window briefly, captures only that window the way the host does, and scores it against a lossless capture.
// Build: swiftc -O -parse-as-library bench/sharp.swift -o /tmp/sharp   Run from the repo: sharp OUTPUT_DIR
struct Err: Error { let s: String; init(_ s: String) { self.s = s } }
final class Pattern: NSView {
  override var isFlipped: Bool { true }
  override func draw(_ r: NSRect) {
    let text = "Sharp text 0123456789 The quick brown fox jumps over the lazy dog, il1| {[()]}"
    for half in 0..<2 {
      let dark = half == 1, x0 = CGFloat(half) * 450
      (dark ? NSColor(white: 0.1, alpha: 1) : .white).setFill(); NSRect(x: x0, y: 0, width: 450, height: 400).fill()
      let inks: [NSColor] = dark ? [.white, .systemRed, .systemGreen, .systemBlue, .systemYellow, .systemPink] : [.black, .systemRed, .systemGreen, .systemBlue, .systemPurple, .systemOrange]
      var y: CGFloat = 8
      for (i, c) in inks.enumerated() { for f in [NSFont.systemFont(ofSize: 11), .monospacedSystemFont(ofSize: 12, weight: .regular)] {
        (text as NSString).draw(at: NSPoint(x: x0 + 8, y: y), withAttributes: [.font: f, .foregroundColor: c]); y += 18 }; if i == 0 { y += 4 } }
      (dark ? NSColor.white : .black).setFill()
      for i in 0..<60 { NSRect(x: x0 + 10 + CGFloat(i) * 2, y: 250, width: 0.5, height: 60).fill(); NSRect(x: x0 + 150, y: 250 + CGFloat(i), width: 100, height: 0.5).fill() }
      for i in 0..<30 { NSRect(x: x0 + 270 + CGFloat(i) * 4, y: 250, width: 1, height: 60).fill() }
      for (i, c) in inks.enumerated() { c.setFill(); NSRect(x: x0 + 10 + CGFloat(i) * 60, y: 330, width: 50, height: 50).fill() }
    }
  }
}
@MainActor final class Bench {
  let dev = MTLCreateSystemDefaultDevice()!, dir: URL; lazy var q = dev.makeCommandQueue()!
  var cache: CVMetalTextureCache!, ci: CIContext!, shader = ""
  init(_ d: String) { dir = URL(fileURLWithPath: d); CVMetalTextureCacheCreate(nil, nil, dev, nil, &cache); ci = CIContext(mtlDevice: dev, options: [.workingColorSpace: NSNull()]) }
  func grab(_ f: SCContentFilter, _ w: Int, _ h: Int, _ fmt: OSType) async throws -> CVPixelBuffer {
    let k = SCStreamConfiguration(); k.width = w; k.height = h; k.pixelFormat = fmt; k.showsCursor = false; k.scalesToFit = true
    k.colorSpaceName = CGColorSpace.displayP3; if fmt != kCVPixelFormatType_32BGRA { k.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2 }
    let s = try await SCScreenshotManager.captureSampleBuffer(contentFilter: f, configuration: k)
    guard let b = s.imageBuffer else { throw Err("no image") }; return b
  }
  func prores(_ pb: CVPixelBuffer, _ codec: CMVideoCodecType, tag: Bool = true) throws -> CVPixelBuffer {
    // As the host does; without it the encoder converts colours that are already P3.
    CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, tag ? kCVImageBufferColorPrimaries_P3_D65 : kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
    var enc: VTCompressionSession?, got: CMSampleBuffer?
    VTCompressionSessionCreate(allocator: nil, width: Int32(CVPixelBufferGetWidth(pb)), height: Int32(CVPixelBufferGetHeight(pb)), codecType: codec, encoderSpecification: [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary, imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &enc)
    guard let enc else { throw Err("encoder") }
    for (k, v) in [(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue as CFTypeRef), (kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_P3_D65), (kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2), (kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2)] { VTSessionSetProperty(enc, key: k, value: v) }
    VTCompressionSessionEncodeFrame(enc, imageBuffer: pb, presentationTimeStamp: .zero, duration: .invalid, frameProperties: nil, infoFlagsOut: nil) { _, _, s in got = s }
    VTCompressionSessionCompleteFrames(enc, untilPresentationTimeStamp: .invalid)
    guard let got else { throw Err("encode") }
    // Like the viewer: the format description carries only codec and size.
    var fd: CMVideoFormatDescription?, bare: CMSampleBuffer?, size = CMSampleBufferGetTotalSampleSize(got)
    CMVideoFormatDescriptionCreate(allocator: nil, codecType: codec, width: Int32(CVPixelBufferGetWidth(pb)), height: Int32(CVPixelBufferGetHeight(pb)), extensions: nil, formatDescriptionOut: &fd)
    CMSampleBufferCreateReady(allocator: nil, dataBuffer: CMSampleBufferGetDataBuffer(got), formatDescription: fd, sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &bare)
    var dec: VTDecompressionSession?, img: CVPixelBuffer?
    VTDecompressionSessionCreate(allocator: nil, formatDescription: fd!, decoderSpecification: nil, imageBufferAttributes: [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange, kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary, kCVPixelBufferMetalCompatibilityKey: true] as [CFString: Any] as CFDictionary, outputCallback: nil, decompressionSessionOut: &dec)
    guard let dec, let bare else { throw Err("decoder") }
    VTDecompressionSessionDecodeFrame(dec, sampleBuffer: bare, flags: [], infoFlagsOut: nil) { _, _, b, _, _ in img = b }
    VTDecompressionSessionWaitForAsynchronousFrames(dec); guard let img else { throw Err("decode") }; return img
  }
  /// The viewer's shader, into a drawable-sized texture.
  func draw(_ pb: CVPixelBuffer, _ w: Int, _ h: Int, _ src: String) throws -> CIImage {
    let lib = try dev.makeLibrary(source: src, options: nil), d = MTLRenderPipelineDescriptor()
    d.vertexFunction = lib.makeFunction(name: "vs"); d.fragmentFunction = lib.makeFunction(name: "fs"); d.colorAttachments[0].pixelFormat = .bgra8Unorm
    let pso = try dev.makeRenderPipelineState(descriptor: d)
    func tex(_ i: Int, _ f: MTLPixelFormat) -> CVMetalTexture { var t: CVMetalTexture?; CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, f, CVPixelBufferGetWidthOfPlane(pb, i), CVPixelBufferGetHeightOfPlane(pb, i), i, &t); return t! }
    let y = tex(0, .r8Unorm), c = tex(1, .rg8Unorm)
    let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false); td.usage = [.renderTarget, .shaderRead]
    let out = dev.makeTexture(descriptor: td)!, p = MTLRenderPassDescriptor(); p.colorAttachments[0].texture = out; p.colorAttachments[0].loadAction = .clear; p.colorAttachments[0].storeAction = .store
    let cb = q.makeCommandBuffer()!, e = cb.makeRenderCommandEncoder(descriptor: p)!; var s = SIMD2<Float>(1, 1), dim: Float = 1
    e.setRenderPipelineState(pso); e.setVertexBytes(&s, length: 8, index: 0); e.setFragmentBytes(&dim, length: 4, index: 0); e.setFragmentTexture(CVMetalTextureGetTexture(y), index: 0); e.setFragmentTexture(CVMetalTextureGetTexture(c), index: 1)
    e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3); e.endEncoding(); cb.commit(); cb.waitUntilCompleted()
    return CIImage(mtlTexture: out, options: [.colorSpace: NSNull()])!.transformed(by: CGAffineTransform(scaleX: 1, y: -1).translatedBy(x: 0, y: -CGFloat(h)))
  }
  func pixels(_ i: CIImage, _ r: CGRect) -> [UInt8] {
    var b = [UInt8](repeating: 0, count: Int(r.width * r.height) * 4)
    ci.render(i, toBitmap: &b, rowBytes: Int(r.width) * 4, bounds: r, format: .BGRA8, colorSpace: nil); return b
  }
  func save(_ i: CIImage, _ r: CGRect, _ name: String) {
    let cs = CGColorSpace(name: CGColorSpace.displayP3)!; var b = pixels(i, r)
    let g = CGContext(data: &b, width: Int(r.width), height: Int(r.height), bitsPerComponent: 8, bytesPerRow: Int(r.width) * 4, space: cs, bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue)
    if let im = g?.makeImage() { try? NSBitmapImageRep(cgImage: im).representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent(name)) }
  }
  /// luma error, chroma error (dB, higher is closer) and the share of fine luma detail that survives (100% = native).
  func score(_ a: [UInt8], _ b: [UInt8], _ w: Int) -> String {
    let n = a.count / 4; var dl = 0.0, dc = 0.0, ga = 0.0, gb = 0.0, la = [Double](repeating: 0, count: n), lb = la
    for i in 0..<n {
      let B = Double(a[i*4]), G = Double(a[i*4+1]), R = Double(a[i*4+2]), b1 = Double(b[i*4]), g1 = Double(b[i*4+1]), r1 = Double(b[i*4+2])
      la[i] = 0.2126 * R + 0.7152 * G + 0.0722 * B; lb[i] = 0.2126 * r1 + 0.7152 * g1 + 0.0722 * b1
      dl += pow(la[i] - lb[i], 2); dc += (pow((B - la[i] - b1 + lb[i]) / 1.8556, 2) + pow((R - la[i] - r1 + lb[i]) / 1.5748, 2)) / 2
    }
    for i in 0..<(n - w) where i % w != w - 1 { ga += pow(la[i+1] - la[i], 2) + pow(la[i+w] - la[i], 2); gb += pow(lb[i+1] - lb[i], 2) + pow(lb[i+w] - lb[i], 2) }
    func db(_ s: Double) -> Double { s == 0 ? 99 : 10 * log10(65025 * Double(n) / s) }
    return String(format: "luma %5.1f dB  colour %5.1f dB  edge strength %5.1f%%", db(dl), db(dc), (gb / ga).squareRoot() * 100)
  }
  func run() async throws {
    let cl = try String(contentsOfFile: "Sources/Client.swift", encoding: .utf8); shader = cl.components(separatedBy: "let shaderSrc = \"\"\"\n")[1].components(separatedBy: "\n\"\"\"")[0]
    let scr = NSScreen.main!, W = Int(scr.frame.width * 2), H = Int(scr.frame.height * 2), PW = 5120, PH = 2160
    let win = NSWindow(contentRect: NSRect(x: scr.frame.minX + 40, y: scr.frame.minY + 100, width: 900, height: 400), styleMask: [.borderless], backing: .buffered, defer: false)
    win.contentView = Pattern(); win.isReleasedWhenClosed = false; win.hasShadow = false; win.orderBack(nil); win.displayIfNeeded(); defer { win.close() }
    try await Task.sleep(nanoseconds: 700_000_000)
    let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
    let id = scr.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as! CGDirectDisplayID
    guard let d = content.displays.first(where: { $0.displayID == id }), let sw = content.windows.first(where: { $0.windowID == CGWindowID(win.windowNumber) }) else { throw Err("window not listed") }
    let f = SCContentFilter(display: d, including: [sw])
    print("desktop \(W)x\(H)  panel \(PW)x\(PH)")
    let ref = CIImage(cvPixelBuffer: try await grab(f, W, H, kCVPixelFormatType_32BGRA), options: [.colorSpace: NSNull()])
    let fr = CGRect(x: win.frame.minX * 2 - scr.frame.minX * 2, y: win.frame.minY * 2 - scr.frame.minY * 2, width: 1800, height: 800)
    let pr = CGRect(x: (fr.minX * 0.8).rounded(.up), y: (fr.minY * 0.8).rounded(.up), width: 1440, height: 640)
    // Last step, the same for both Macs' desktops: the display scaler. Its filter isn't readable, so try two.
    func panel(_ i: CIImage, _ lanczos: Bool) -> CIImage {
      let s = CGFloat(PW) / CGFloat(W); return lanczos ? i.clampedToExtent().applyingFilter("CILanczosScaleTransform", parameters: ["inputScale": s, "inputAspectRatio": 1]) : i.clampedToExtent().samplingLinear().transformed(by: CGAffineTransform(scaleX: s, y: s)) }
    let r0 = pixels(ref, fr), p0 = pixels(panel(ref, false), pr), p1 = pixels(panel(ref, true), pr)
    let crop = CGRect(x: 8, y: 470, width: 300, height: 150), lo = CGRect(x: pr.minX + crop.minX, y: pr.minY + crop.minY, width: crop.width, height: crop.height)
    save(panel(ref, false), lo, "native.png"); save(panel(ref, false), CGRect(x: lo.minX + 720, y: lo.minY, width: 300, height: 150), "native-dark.png")
    func report(_ name: String, _ i: CIImage, _ file: String? = nil) {
      print(name.padding(toLength: 34, withPad: " ", startingAt: 0), "| in desktop pixels:", score(r0, pixels(i, fr), 1800)); print(String(repeating: " ", count: 34), "| on panel, linear: ", score(p0, pixels(panel(i, false), pr), 1440)); print(String(repeating: " ", count: 34), "| on panel, lanczos:", score(p1, pixels(panel(i, true), pr), 1440))
      if let file { save(panel(i, false), lo, file + ".png"); save(panel(i, false), CGRect(x: lo.minX + 720, y: lo.minY, width: 300, height: 150), file + "-dark.png") }
    }
    let lt = kCMVideoCodecType_AppleProRes422LT, sq = kCMVideoCodecType_AppleProRes422
    let up = { (b: CVPixelBuffer) in CIImage(cvPixelBuffer: b, options: [.colorSpace: NSNull()]).clampedToExtent().samplingLinear().transformed(by: CGAffineTransform(scaleX: CGFloat(W) / CGFloat(CVPixelBufferGetWidth(b)), y: CGFloat(H) / CGFloat(CVPixelBufferGetHeight(b)))) }
    report("scaling only (RGB \(PW), no codec)", up(try await grab(f, PW, PH, kCVPixelFormatType_32BGRA)))
    let y = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, small = try await grab(f, PW, PH, y), full = try await grab(f, W, H, y), rgb = try await grab(f, W, H, kCVPixelFormatType_32BGRA)
    print("capture chroma siting:", CVBufferCopyAttachment(full, kCVImageBufferChromaLocationTopFieldKey, nil) ?? "untagged" as CFString)
    report("before: \(PW), 709 tag, old shader", try draw(prores(small, lt, tag: false), W, H, shader.replacingOccurrences(of: " + float2(0.25 / c.get_width(), 0)", with: "")), "before")
    report("\(PW) 4:2:0 LT (Full sharpness off)", try draw(prores(small, lt), W, H, shader))
    report("\(W) 4:2:0 LT", try draw(prores(full, lt), W, H, shader), "after")
    // Flat swatches show colour range or matrix mistakes without any edges involved.
    let out = pixels(try draw(prores(full, lt), W, H, shader), fr), at = (0..<12).map { i in (725 * 1800 + (i < 6 ? 0 : 900) + 70 + (i % 6) * 120) * 4 }
    print("largest flat colour error: \(at.flatMap { o in (0..<3).map { abs(Int(out[o + $0]) - Int(r0[o + $0])) } }.max()!) of 255")
    report("\(W) 4:2:0 ProRes 422", try draw(prores(full, sq), W, H, shader))
    report("\(W) RGB capture LT", try draw(prores(rgb, lt), W, H, shader), "after-rgb")
  }
}
@main enum Main { static func main() {
  let app = NSApplication.shared; app.setActivationPolicy(.accessory)
  Task { @MainActor in do { try await Bench(CommandLine.arguments[1]).run() } catch { print("failed:", error) }; exit(0) }
  DispatchQueue.global().asyncAfter(deadline: .now() + 60) { print("timed out"); exit(1) }; app.run() } }
