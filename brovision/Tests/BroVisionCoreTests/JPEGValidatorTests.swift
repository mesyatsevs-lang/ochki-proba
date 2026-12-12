// JPEGValidatorTests.swift — стенд №6 задания v2: битое изображение ≠ успех.
// Мусор, обрезанный JPEG и «почти JPEG» не проходят валидацию и не становятся «кадром».

import Foundation
import XCTest
@testable import BroVisionCore

final class JPEGValidatorTests: XCTestCase {

  func test6aValidJPEGPassesWithDimensions() {
    let jpeg = bvMakeJPEG(width: 64, height: 48, r: 0, g: 1, b: 0)
    let info = BVJPEGValidator.validate(jpeg)
    XCTAssertNotNil(info)
    XCTAssertEqual(info?.width, 64)
    XCTAssertEqual(info?.height, 48)
    XCTAssertEqual(info?.byteCount, jpeg.count)
    XCTAssertTrue(BVJPEGValidator.hasJPEGMagic(jpeg))
  }

  func test6bGarbageIsNotSuccess() {
    let garbage = Data("это точно не картинка, даже с длинным хвостом данных".utf8)
    XCTAssertNil(BVJPEGValidator.validate(garbage))
    XCTAssertFalse(BVJPEGValidator.hasJPEGMagic(garbage))
    XCTAssertNil(BVJPEGValidator.validate(Data()))
  }

  func test6cTruncatedJPEGRejected() {
    var jpeg = bvMakeJPEG(width: 64, height: 48, r: 1, g: 0, b: 1)
    // магические байты остаются, хвост отрезан
    jpeg = jpeg.prefix(40)
    XCTAssertTrue(BVJPEGValidator.hasJPEGMagic(jpeg))
    XCTAssertNil(BVJPEGValidator.validate(jpeg))
  }

  func test6dFakeHeaderRejected() {
    // SOI + маркер есть, дальше мусор
    var fake = Data([0xFF, 0xD8, 0xFF])
    fake.append(Data(repeating: 0x41, count: 64))
    XCTAssertTrue(BVJPEGValidator.hasJPEGMagic(fake))
    XCTAssertNil(BVJPEGValidator.validate(fake))
  }

  func test6eCorruptFrameNeverBecomesFreshInPipeline() {
    let p = bvPipeline()
    let gen = p.start(nowMs: 1_000)
    var fake = Data([0xFF, 0xD8, 0xFF])
    fake.append(Data(repeating: 0x00, count: 128))
    XCTAssertEqual(p.ingest(jpeg: fake, source: .glasses, sessionId: "s1", frameId: "bad1", tCaptureMs: 950, nowMs: 1_000, generation: gen), .droppedInvalidImage)
    XCTAssertEqual(p.stats.dropped, 1)
    XCTAssertEqual(p.queuedCount, 0)
    // кадров не было: через noFramesAfterMs состояние честно «камера подключена, кадров нет»,
    // а не «свежие кадры»
    XCTAssertEqual(p.state(nowMs: 1_000 + 5_100), .cameraNoFrames)
    XCTAssertNil(p.stats.lastFrameId)
  }
}
