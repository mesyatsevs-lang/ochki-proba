// PipelineTests.swift — обязательные стенды №1–5, 7–10 задания v2 (12.12.2026).
// Каждый стенд — отдельная проверяемая ситуация конвейера, без сети и модели.

import Foundation
import XCTest
@testable import BroVisionCore

final class PipelineTests: XCTestCase {

  // Стенд №1: переполнение очереди — новый кадр вытесняет застрявший, копится один.

  func test1QueueOverflowDisplacesOldNotGrows() {
    let p = bvPipeline()
    let gen = p.start(nowMs: 1_000)
    let jpeg = bvMakeJPEG(width: 32, height: 32, r: 1, g: 0, b: 0)

    XCTAssertEqual(p.ingest(jpeg: jpeg, source: .glasses, sessionId: "s1", frameId: "f1", tCaptureMs: 1_000, nowMs: 1_000), .queued)
    XCTAssertEqual(p.ingest(jpeg: jpeg, source: .glasses, sessionId: "s1", frameId: "f2", tCaptureMs: 1_100, nowMs: 1_100), .displacedOld)
    XCTAssertEqual(p.ingest(jpeg: jpeg, source: .glasses, sessionId: "s1", frameId: "f3", tCaptureMs: 1_200, nowMs: 1_200), .displacedOld)

    XCTAssertEqual(p.queuedCount, 1)
    XCTAssertEqual(p.stats.queued, 3)
    XCTAssertEqual(p.stats.displaced, 2)
    XCTAssertEqual(p.stats.dropped, 0)

    // уходит самый свежий из накопленных
    let head = p.nextSendable(nowMs: 1_300)
    XCTAssertEqual(head?.frameId, "f3")
    // адаптивная передача: чаще раза в секунду — нет
    XCTAssertNil(p.nextSendable(nowMs: 1_350))
    XCTAssertEqual(p.queuedCount, 0)
    _ = gen
  }

  // Стенд №2а: устаревший кадр отбрасывается на приёме.

  func test2aStaleFrameRejectedAtIngest() {
    let p = bvPipeline()
    // база 30 с, чтобы «кадр 20 с назад» не уходил в минус (UInt64 не бывает отрицательным)
    let gen = p.start(nowMs: 30_000)
    let old = bvPacket(session: "s1", frameId: "old", generation: gen, tCapture: 10_000, tReceive: 30_000)
    XCTAssertEqual(p.ingest(packet: old, nowMs: 30_000), .droppedStale)
    XCTAssertEqual(p.queuedCount, 0)
    XCTAssertEqual(p.stats.dropped, 1)
  }

  // Стенд №2б: перекос часов не маскирует устаревание — возраст от t_receive,
  // кадр честно устаревает и выбрасывается при отправке.

  func test2bClockSkewDoesNotHideStaleness() {
    let p = bvPipeline()
    let gen = p.start(nowMs: 1_000)
    // часы очков «впереди» на 60 с: t_capture в далёком будущем
    let skewed = bvPacket(session: "s1", frameId: "skew", generation: gen, tCapture: 1_000 + 60_000, tReceive: 1_000)
    XCTAssertEqual(p.ingest(packet: skewed, nowMs: 1_000), .queued)
    XCTAssertTrue(p.stats.lastIngestSkew)

    // через ~11 с по часам телефона кадр устарел — состояние честно «устарело»
    XCTAssertEqual(p.state(nowMs: 11_500), .stale)
    XCTAssertNil(p.nextSendable(nowMs: 11_600))
    XCTAssertEqual(p.stats.staleDroppedAtSend, 1)
    XCTAssertEqual(p.queuedCount, 0)
  }

  // Стенд №3: дубликат frame_id не занимает очередь повторно.

  func test3DuplicateFrameIdDropped() {
    let p = bvPipeline()
    let gen = p.start(nowMs: 1_000)
    let pkt = bvPacket(session: "s1", frameId: "f1", generation: gen, tCapture: 900, tReceive: 1_000)
    XCTAssertEqual(p.ingest(packet: pkt, nowMs: 1_000), .queued)
    XCTAssertEqual(p.ingest(packet: pkt, nowMs: 1_050), .droppedDuplicate)
    XCTAssertEqual(p.queuedCount, 1)
    XCTAssertEqual(p.stats.queued, 1)
  }

  // Стенд №4: смена поколения (рестарт) + перестановка кадров внутри поколения.

  func test4GenerationChangeAndOutOfOrder() {
    let p = bvPipeline()
    let gen1 = p.start(nowMs: 1_000)
    XCTAssertEqual(p.ingest(packet: bvPacket(session: "s1", frameId: "a1", generation: gen1, tCapture: 900, tReceive: 1_000), nowMs: 1_000), .queued)

    // повторный Start: новое поколение, очередь сброшена
    let gen2 = p.start(nowMs: 2_000)
    XCTAssertNotEqual(gen1, gen2)
    XCTAssertEqual(p.queuedCount, 0)
    // кадр прошлого поколения не возвращается
    XCTAssertEqual(
      p.ingest(packet: bvPacket(session: "s1", frameId: "a1", generation: gen1, tCapture: 1_900, tReceive: 2_000), nowMs: 2_000),
      .droppedStaleGeneration)

    // перестановка: поздний кадр пришёл раньше, ранний — позже; очередь держит последний пришедший
    XCTAssertEqual(
      p.ingest(packet: bvPacket(session: "s1", frameId: "late", generation: gen2, tCapture: 2_500, tReceive: 3_000), nowMs: 3_000),
      .queued)
    XCTAssertEqual(
      p.ingest(packet: bvPacket(session: "s1", frameId: "early", generation: gen2, tCapture: 2_400, tReceive: 3_100), nowMs: 3_100),
      .displacedOld)
    XCTAssertEqual(p.queuedCount, 1)
    XCTAssertEqual(p.nextSendable(nowMs: 3_200)?.frameId, "early")
  }

  // Стенд №5: чужой session_id, пустая настройка сессии, синтетика в боевом режиме.

  func test5ForeignSessionAndSources() {
    let p = bvPipeline(session: "s1")
    let gen = p.start(nowMs: 1_000)

    XCTAssertEqual(
      p.ingest(packet: bvPacket(session: "chuzhaya", frameId: "x1", generation: gen, tCapture: 900, tReceive: 1_000), nowMs: 1_000),
      .droppedForeignSession)
    // телефон — реальный источник, помечен своим именем, не выдаётся за очки
    XCTAssertEqual(
      p.ingest(packet: bvPacket(session: "s1", frameId: "x2", generation: gen, tCapture: 950, tReceive: 1_000, source: .iphone), nowMs: 1_000),
      .queued)
    XCTAssertEqual(
      p.ingest(packet: bvPacket(session: "s1", frameId: "x3", generation: gen, tCapture: 960, tReceive: 1_050, source: .synthetic), nowMs: 1_050),
      .droppedSyntheticSource)

    // пустой session_id в настройке — все кадры чужие
    let noSession = bvPipeline(session: "")
    let genB = noSession.start(nowMs: 1_000)
    XCTAssertEqual(
      noSession.ingest(packet: bvPacket(session: "s1", frameId: "y1", generation: genB, tCapture: 900, tReceive: 1_000), nowMs: 1_000),
      .droppedForeignSession)
  }

  // Стенд №7: потеря сети чистит очередь; возврат — без пересылки старых кадров.

  func test7NetworkLossClearsQueueNoReplay() {
    let p = bvPipeline()
    let gen = p.start(nowMs: 1_000)
    XCTAssertEqual(p.ingest(packet: bvPacket(session: "s1", frameId: "f1", generation: gen, tCapture: 900, tReceive: 1_000), nowMs: 1_000), .queued)

    p.clearQueue(reason: "сеть пропала")
    XCTAssertEqual(p.queuedCount, 0)
    XCTAssertEqual(p.stats.lastQueueClearReason, "сеть пропала")
    // очередь пуста — пересылать нечего
    XCTAssertNil(p.nextSendable(nowMs: 1_200))

    // сеть вернулась: сессия жива, новый кадр идёт, старый f1 не вернулся
    XCTAssertFalse(p.isPaused)
    XCTAssertTrue(p.isRunning)
    XCTAssertEqual(p.ingest(packet: bvPacket(session: "s1", frameId: "f2", generation: gen, tCapture: 1_900, tReceive: 2_000), nowMs: 2_000), .queued)
    let sent = p.nextSendable(nowMs: 2_100)
    XCTAssertEqual(sent?.frameId, "f2")
    XCTAssertNil(p.nextSendable(nowMs: 2_200))
  }

  // Стенд №8: Pause и Stop во время захвата и передачи.

  func test8PauseAndStop() {
    let p = bvPipeline()
    let gen = p.start(nowMs: 1_000)
    p.pause()
    XCTAssertEqual(
      p.ingest(packet: bvPacket(session: "s1", frameId: "f1", generation: gen, tCapture: 900, tReceive: 1_000), nowMs: 1_000),
      .droppedWhilePaused)
    XCTAssertNil(p.nextSendable(nowMs: 1_100))
    XCTAssertEqual(p.state(nowMs: 1_100), .paused)

    p.resume()
    XCTAssertEqual(p.ingest(packet: bvPacket(session: "s1", frameId: "f2", generation: gen, tCapture: 1_150, tReceive: 1_200), nowMs: 1_200), .queued)
    XCTAssertEqual(p.nextSendable(nowMs: 1_300)?.frameId, "f2")

    p.stop()
    XCTAssertEqual(p.state(nowMs: 1_400), .off)
    XCTAssertEqual(
      p.ingest(packet: bvPacket(session: "s1", frameId: "f3", generation: gen, tCapture: 1_350, tReceive: 1_400), nowMs: 1_400),
      .rejectedNotRunning)
    XCTAssertNil(p.nextSendable(nowMs: 1_500))
  }

  // Стенд №9: отказ сервера/модели — явное состояние ошибки, кадры не принимаются,
  // после ошибки сессия восстанавливается только новым Start.

  func test9ErrorIsExplicitNotSubstituted() {
    let p = bvPipeline()
    let gen = p.start(nowMs: 1_000)
    XCTAssertEqual(p.ingest(packet: bvPacket(session: "s1", frameId: "f1", generation: gen, tCapture: 900, tReceive: 1_000), nowMs: 1_000), .queued)

    p.setError("шлюз недоступен")
    XCTAssertEqual(p.state(nowMs: 1_100), .error)
    XCTAssertEqual(
      p.ingest(packet: bvPacket(session: "s1", frameId: "f2", generation: gen, tCapture: 1_050, tReceive: 1_100), nowMs: 1_100),
      .rejectedNotRunning)
    XCTAssertNil(p.nextSendable(nowMs: 1_200))
    XCTAssertEqual(p.stats.errorText, "шлюз недоступен")

    // новый Start снимает ошибку и начинает чистое поколение
    let gen2 = p.start(nowMs: 2_000)
    XCTAssertEqual(p.state(nowMs: 2_100), .connecting)
    XCTAssertEqual(p.ingest(packet: bvPacket(session: "s1", frameId: "f3", generation: gen2, tCapture: 1_950, tReceive: 2_100), nowMs: 2_100), .queued)
    XCTAssertEqual(p.nextSendable(nowMs: 2_200)?.frameId, "f3")
  }

  // Стенд №10: рестарт не создаёт параллельных потоков; боевой запуск без теста
  // не может выдать синтетику за «очки»; в стендовом режиме синтетика разрешена явно.

  func test10RestartNoParallelStreamsAndSyntheticPolicy() {
    let p = bvPipeline()
    let gen1 = p.start(nowMs: 1_000)
    XCTAssertEqual(p.ingest(packet: bvPacket(session: "s1", frameId: "a", generation: gen1, tCapture: 900, tReceive: 1_000), nowMs: 1_000), .queued)

    // второй Start поверх первого: очередь сброшена, прошлого поколения кадры мертвы
    let gen2 = p.start(nowMs: 1_500)
    XCTAssertEqual(p.queuedCount, 0)
    XCTAssertEqual(
      p.ingest(packet: bvPacket(session: "s1", frameId: "a", generation: gen1, tCapture: 1_450, tReceive: 1_500), nowMs: 1_500),
      .droppedStaleGeneration)
    XCTAssertEqual(
      p.ingest(packet: bvPacket(session: "s1", frameId: "b", generation: gen2, tCapture: 1_600, tReceive: 1_700), nowMs: 1_700),
      .queued)
    // в отправке — только кадр текущего поколения
    XCTAssertEqual(p.nextSendable(nowMs: 1_800)?.frameId, "b")
    XCTAssertEqual(p.stats.sent, 1)

    // боевой режим: синтетика запрещена, даже если её прислали в конвейер
    var cfg = BVFramePipeline.Config()
    cfg.sessionId = "s1"
    cfg.allowSyntheticSource = false
    let boevoy = BVFramePipeline(config: cfg)
    let g = boevoy.start(nowMs: 1_000)
    XCTAssertEqual(
      boevoy.ingest(jpeg: bvMakeJPEG(width: 16, height: 16, r: 0, g: 0, b: 1), source: .synthetic, sessionId: "s1", frameId: "s1", tCaptureMs: 950, nowMs: 1_000, generation: g),
      .droppedSyntheticSource)

    // стендовый режим — синтетика разрешена только явной настройкой
    cfg.allowSyntheticSource = true
    let stend = BVFramePipeline(config: cfg)
    let g2 = stend.start(nowMs: 1_000)
    XCTAssertEqual(
      stend.ingest(jpeg: bvMakeJPEG(width: 16, height: 16, r: 0, g: 0, b: 1), source: .synthetic, sessionId: "s1", frameId: "s1", tCaptureMs: 950, nowMs: 1_000, generation: g2),
      .queued)
  }
}
