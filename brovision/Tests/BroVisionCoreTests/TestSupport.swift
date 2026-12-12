// TestSupport.swift — генерация настоящего JPEG и пакетов для стендов.
// Без сети и ассетов: кадры рисуются CoreGraphics и кодируются ImageIO,
// поэтому валидатор видит точно такие же данные, как от камеры очков.

import Foundation
import ImageIO
import CoreGraphics
import XCTest
@testable import BroVisionCore

func bvMakeJPEG(width: Int, height: Int, r: CGFloat, g: CGFloat, b: CGFloat, quality: Double = 0.8) -> Data {
  let cs = CGColorSpaceCreateDeviceRGB()
  let ctx = CGContext(
    data: nil,
    width: width,
    height: height,
    bitsPerComponent: 8,
    bytesPerRow: 0,
    space: cs,
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
  )!
  ctx.setFillColor(CGColor(red: r, green: g, blue: b, alpha: 1))
  ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
  let img = ctx.makeImage()!
  let out = NSMutableData()
  let dest = CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil)!
  CGImageDestinationAddImage(dest, img, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
  XCTAssertTrue(CGImageDestinationFinalize(dest))
  return out as Data
}

func bvPacket(
  session: String,
  frameId: String,
  generation: Int,
  tCapture: UInt64,
  tReceive: UInt64,
  source: BVSource = .glasses
) -> BVFramePacket {
  BVFramePacket(
    source: source,
    sessionId: session,
    frameId: frameId,
    generation: generation,
    tCaptureMs: tCapture,
    tReceiveMs: tReceive,
    width: 32,
    height: 32,
    jpegByteCount: 1024
  )
}

func bvPipeline(
  session: String = "s1",
  configure: (inout BVFramePipeline.Config) -> Void = { _ in }
) -> BVFramePipeline {
  var c = BVFramePipeline.Config()
  c.sessionId = session
  configure(&c)
  return BVFramePipeline(config: c)
}
