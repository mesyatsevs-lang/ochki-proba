// MarkerAndStateTests.swift — правдивость маркеров задания v2:
// без кадра нет «вижу»; маркер кадра несёт источник, id, возраст и сессию;
// отрицательный возраст (перекос часов) называется своими словами.

import Foundation
import XCTest
@testable import BroVisionCore

final class MarkerAndStateTests: XCTestCase {

  func testNoImageNoVisionClaim() {
    // состояния без кадра не содержат слова «вижу» и ссылок на кадр
    for state in [BVCameraLinkState.off, .connecting, .cameraNoFrames, .paused, .error] {
      let line = state.markerLine
      XCTAssertFalse(line.contains("вижу"), "состояние \(state) заявляет зрение: \(line)")
      XCTAssertFalse(line.contains("[кадр:"), "состояние \(state) притворяется кадром: \(line)")
    }
    // «свежий кадр» камеры — тоже не «вижу»: видеть можно только конкретный кадр по id
    XCTAssertFalse(BVCameraLinkState.freshFrame.markerLine.contains("вижу"))
    // единственное состояние со словом «вижу» — устаревшее, и оно отрицательное
    XCTAssertTrue(BVCameraLinkState.stale.markerLine.contains("не вижу"))
  }

  func testFrameMarkerCarriesIdSourceSessionAge() {
    let frame = bvPacket(session: "s1", frameId: "f-42", generation: 1, tCapture: 4_000, tReceive: 5_000)
    let line = BVMarker.frameLine(frame, nowMs: 5_400)
    XCTAssertTrue(line.contains("очки"), "источник: \(line)")
    XCTAssertTrue(line.contains("f-42"), "id кадра: \(line)")
    XCTAssertTrue(line.contains("s1"), "сессия: \(line)")
    // возраст кадра — от съёмки (now − t_capture): 5 400 − 4 000 = 1 400 мс = «1.4 с»
    XCTAssertTrue(line.contains("1.4 с") || line.contains("1,4 с"), "возраст: \(line)")

    // телефон честно называется телефоном
    let phone = bvPacket(session: "s1", frameId: "f-43", generation: 1, tCapture: 4_000, tReceive: 5_000, source: .iphone)
    XCTAssertTrue(BVMarker.frameLine(phone, nowMs: 5_400).contains("iphone13"))
  }

  func testSkewedAgeNamedHonestly() {
    // t_capture в будущем: возраст отрицательный, маркер говорит «часы разошлись»
    let skewed = bvPacket(session: "s1", frameId: "f-sk", generation: 1, tCapture: 7_000, tReceive: 5_000)
    let line = BVMarker.frameLine(skewed, nowMs: 5_000)
    XCTAssertTrue(line.contains("часы разошлись"), "перекос должен быть назван: \(line)")
  }

  func testSourceNamesFixed() {
    // имена источников зашиты и различны: очки ≠ телефон ≠ синтетика
    XCTAssertEqual(BVSource.glasses.rawValue, "ray-ban-meta-gen2-headliner-02rh")
    XCTAssertEqual(BVSource.iphone.rawValue, "iphone13")
    XCTAssertEqual(BVSource.synthetic.rawValue, "sintetika-test")
    XCTAssertEqual(Set([BVSource.glasses.rawValue, BVSource.iphone.rawValue, BVSource.synthetic.rawValue]).count, 3)
  }

  func testStatePathFreshToStaleToNoFrames() {
    let p = bvPipeline()
    _ = p.start(nowMs: 1_000)
    XCTAssertEqual(p.state(nowMs: 1_100), .connecting)  // старт, кадров ещё нет
    XCTAssertEqual(
      p.ingest(packet: bvPacket(session: "s1", frameId: "f1", generation: 1, tCapture: 1_050, tReceive: 1_100), nowMs: 1_100),
      .queued)
    XCTAssertEqual(p.state(nowMs: 1_200), .freshFrame)
    // очередь висит дольше transferDelayAfterMs → «передача задержана»
    XCTAssertEqual(p.state(nowMs: 1_100 + 3_500), .transferDelayed)
    // кадр ушёл, новых нет: после порога устаревания — «устарело», потом кадров нет
    _ = p.nextSendable(nowMs: 1_100 + 3_600)
    XCTAssertEqual(p.state(nowMs: 1_100 + 11_000), .stale)
  }
}
