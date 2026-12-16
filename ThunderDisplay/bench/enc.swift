import Foundation
import VideoToolbox
// Hardware ProRes encode speed, for choosing the streamed size. Up to three frames in flight, like the host.
// Build: swiftc -O bench/enc.swift -o /tmp/enc   Run: enc WIDTH HEIGHT proxy|lt|422 420v|BGRA [709|p3]
// The last word is how frames are tagged. The encoder is set to P3, as in the host, so 709 makes macOS convert every frame.
setbuf(stdout, nil)
func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e6 }
let a = CommandLine.arguments, w = Int(a[1])!, h = Int(a[2])!
let codec = ["proxy": kCMVideoCodecType_AppleProRes422Proxy, "lt": kCMVideoCodecType_AppleProRes422LT, "422": kCMVideoCodecType_AppleProRes422][a[3]]!
let bgra = a[4] == "BGRA", fmt = bgra ? kCVPixelFormatType_32BGRA : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
let spec = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary
var enc: VTCompressionSession?
let st = VTCompressionSessionCreate(allocator: nil, width: Int32(w), height: Int32(h), codecType: codec, encoderSpecification: spec, imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &enc)
guard st == 0, let enc else { print("create", st); exit(1) }
VTSessionSetProperty(enc, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
VTSessionSetProperty(enc, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: 120 as CFNumber)
let tag = a.count > 5 ? a[5] : "p3"
for (k, v) in [(kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_P3_D65), (kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2), (kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2)] { VTSessionSetProperty(enc, key: k, value: v) }
VTCompressionSessionPrepareToEncodeFrames(enc)
let at = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
let frames: [CVPixelBuffer] = (0..<6).map { i in
  var pb: CVPixelBuffer?; CVPixelBufferCreate(nil, w, h, fmt, at, &pb); CVPixelBufferLockBaseAddress(pb!, [])
  func v(_ x: Int, _ y: Int) -> UInt8 { let gx = (x + i * 24) / 3, gy = y / 3; return (gy % 8 < 6) && (((gx &* 73856093) ^ (gy &* 19349663)) >> 3) & 3 == 0 ? 40 : 220 }
  if bgra {
    let p = CVPixelBufferGetBaseAddress(pb!)!.assumingMemoryBound(to: UInt32.self), n = CVPixelBufferGetBytesPerRow(pb!) / 4
    for y in 0..<h { for x in 0..<w { p[y * n + x] = 0xff000000 | UInt32(v(x, y)) &* 0x10101 } }
  } else {
    let p = CVPixelBufferGetBaseAddressOfPlane(pb!, 0)!.assumingMemoryBound(to: UInt8.self), n = CVPixelBufferGetBytesPerRowOfPlane(pb!, 0)
    memset(CVPixelBufferGetBaseAddressOfPlane(pb!, 1)!, 128, CVPixelBufferGetBytesPerRowOfPlane(pb!, 1) * (h / 2))
    for y in 0..<h { for x in 0..<w { p[y * n + x] = v(x, y) } }
  }
  CVPixelBufferUnlockBaseAddress(pb!, [])
  for (k, v) in [(kCVImageBufferColorPrimariesKey, tag == "709" ? kCVImageBufferColorPrimaries_ITU_R_709_2 : kCVImageBufferColorPrimaries_P3_D65), (kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2), (kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2)] { CVBufferSetAttachment(pb!, k, v, .shouldPropagate) }
  return pb!
}
for paced in [true, false] {
  let n = 600, sem = DispatchSemaphore(value: 3), lock = NSLock(); var ms: [Double] = [], bytes = 0, errs = 0; let t0 = now()
  for i in 0..<n {
    if paced { let d = t0 + Double(i) * 1000 / 120 - now(); if d > 0 { usleep(UInt32(d * 1000)) } }
    sem.wait(); let t = now()
    let r = VTCompressionSessionEncodeFrame(enc, imageBuffer: frames[i % 6], presentationTimeStamp: CMTime(value: Int64(i + (paced ? 0 : n)), timescale: 120), duration: .invalid, frameProperties: nil, infoFlagsOut: nil) { s, _, sb in
      lock.lock(); if s == 0, let sb { ms.append(now() - t); bytes += CMSampleBufferGetTotalSampleSize(sb) } else { errs += 1 }; lock.unlock(); sem.signal() }
    if r != 0 { print("encode", r); exit(1) }
  }
  VTCompressionSessionCompleteFrames(enc, untilPresentationTimeStamp: .invalid); let el = now() - t0; ms.sort()
  guard !ms.isEmpty else { print("no frames, errors", errs); exit(1) }
  print(String(format: "%dx%d %@ %@ tag=%@ %@ fps=%.1f p50=%.1f p99=%.1f err=%d frame=%dKB", w, h, a[3], a[4], tag, paced ? "paced120" : "unpaced", Double(ms.count) / el * 1000, ms[ms.count / 2], ms[ms.count * 99 / 100], errs, bytes / ms.count / 1024))
}
