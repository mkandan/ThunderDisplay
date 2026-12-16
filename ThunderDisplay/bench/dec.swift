import Foundation
import VideoToolbox
import CoreVideo
setbuf(stdout, nil)
// ProRes round trip on this Mac: measures paced 120 fps decode latency and unpaced decode throughput.
func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e6 }
func run(_ w: Int, _ h: Int, _ codec: CMVideoCodecType, _ name: String) {
  let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary, kCVPixelBufferMetalCompatibilityKey: true]
  var enc: VTCompressionSession?
  var st = VTCompressionSessionCreate(allocator: nil, width: Int32(w), height: Int32(h), codecType: codec, encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &enc)
  guard st == 0, let enc else { print(name, "encoder create", st); return }
  VTSessionSetProperty(enc, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
  var samples: [CMSampleBuffer] = []; let lock = NSLock()
  for i in 0..<16 {
    var pb: CVPixelBuffer?
    CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_422YpCbCr8, attrs as CFDictionary, &pb)
    CVPixelBufferLockBaseAddress(pb!, [])
    let p = CVPixelBufferGetBaseAddress(pb!)!.assumingMemoryBound(to: UInt8.self), bpr = CVPixelBufferGetBytesPerRow(pb!)
    for y in 0..<h { for x in 0..<w {
      let gx = (x + i * 7) / 3, gy = y / 3
      let glyph = (gy % 8 < 6) && (((gx &* 73856093) ^ (gy &* 19349663)) >> 3) & 3 == 0
      p[y * bpr + x * 2] = 128; p[y * bpr + x * 2 + 1] = glyph ? 30 : 225
    } }
    CVPixelBufferUnlockBaseAddress(pb!, [])
    VTCompressionSessionEncodeFrame(enc, imageBuffer: pb!, presentationTimeStamp: CMTime(value: CMTimeValue(i), timescale: 120), duration: .invalid, frameProperties: nil, infoFlagsOut: nil) { s, _, sb in
      if let sb { lock.lock(); samples.append(sb); lock.unlock() } else { print("enc", s) }
    }
  }
  VTCompressionSessionCompleteFrames(enc, untilPresentationTimeStamp: .invalid)
  guard let first = samples.first else { return }
  let bytes = samples.map { CMSampleBufferGetTotalSampleSize($0) }.reduce(0, +) / samples.count
  for fmt in [kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_32BGRA] {
    var dec: VTDecompressionSession?
    let out: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: fmt, kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary, kCVPixelBufferMetalCompatibilityKey: true]
    st = VTDecompressionSessionCreate(allocator: nil, formatDescription: CMSampleBufferGetFormatDescription(first)!, decoderSpecification: nil, imageBufferAttributes: out as CFDictionary, outputCallback: nil, decompressionSessionOut: &dec)
    guard st == 0, let dec else { print(name, "decoder create", st); continue }
    VTSessionSetProperty(dec, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
    var hw: CFTypeRef?; VTSessionCopyProperty(dec, key: kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder, allocator: nil, valueOut: &hw)
    for paced in [true, false] {
      let n = 720; var lat = [Double](); var errs = 0
      let sem = DispatchSemaphore(value: paced ? 64 : 4), g = DispatchGroup(); let t0 = now()
      for i in 0..<n {
        if paced { let d = t0 + Double(i) * 1000 / 120 - now(); if d > 0 { usleep(UInt32(d * 1000)) } }
        sem.wait(); g.enter(); let t = now()
        let r = VTDecompressionSessionDecodeFrame(dec, sampleBuffer: samples[i % samples.count], flags: [._EnableAsynchronousDecompression], infoFlagsOut: nil) { s, _, ib, _, _ in
          lock.lock(); if s == 0 && ib != nil { lat.append(now() - t) } else { errs += 1 }; lock.unlock(); sem.signal(); g.leave() }
        if r != 0 { print("decode", r); sem.signal(); g.leave() }
      }
      g.wait(); let el = now() - t0; lat.sort()
      let f = fmt == kCVPixelFormatType_32BGRA ? "BGRA" : "422v"
      if lat.isEmpty { print(name, f, "no frames", errs); continue }
      print(String(format: "%@ %dx%d %@ %@ hw=%@ fps=%.1f p50=%.2f p95=%.2f p99=%.2f err=%d frame=%dKB", name, w, h, f, paced ? "paced" : "unpaced", "\(hw ?? "nil" as CFString)", Double(n) / el * 1000, lat[lat.count/2], lat[lat.count*95/100], lat[lat.count*99/100], errs, bytes/1024))
    }
  }
}
let size = CommandLine.arguments.dropFirst().compactMap { Int($0) }, w = size.count == 2 ? size[0] : 5120, h = size.count == 2 ? size[1] : 2160  // optional: WIDTH HEIGHT
run(w, h, kCMVideoCodecType_AppleProRes422Proxy, "proxy")
run(w, h, kCMVideoCodecType_AppleProRes422LT, "lt")
run(w, h, kCMVideoCodecType_AppleProRes422, "422")
