// BVPipeline.swift — конвейер кадров «Бро видит через очки» (задание v2, 12.12.2026).
// Ограниченная очередь (новый кадр вытесняет старый, копим не больше maxQueuedFrames),
// свежесть с защитой от перекоса часов, дедупликация frame_id, поколения на рестартах,
// жизненный цикл Start/Pause/Stop/отмена, отказ чужой сессии/синтетики/битых данных.
// Правило правдивости: без кадра нет «вижу» — state() считает по фактам приёма.

import Foundation

public final class BVFramePipeline: @unchecked Sendable {

  public struct Config: Sendable, Equatable {
    /// СХЕМА.md §4: в голосовую сессию не более 1 ожидающего кадра.
    public var maxQueuedFrames: Int = 1
    /// Кадр старше порога — устаревший, в модель не идёт (первый пилот: 10 с).
    public var stalenessThresholdMs: Int64 = 10_000
    /// t_capture в будущем дальше этого — считаем перекосом часов, возраст считаем от t_receive.
    public var skewToleranceMs: Int64 = 2_000
    /// Адаптивная передача: не чаще одного кадра в интервал (как bro-live: 1/с).
    public var minSendIntervalMs: UInt64 = 1_000
    /// Боевой режим: синтетика запрещена как источник «очки» (задание v2, стенд №10).
    public var allowSyntheticSource: Bool = false
    /// Кадры только этой сессии; чужой session_id отбрасывается (СХЕМА.md §3).
    public var sessionId: String = ""
    /// «Камера подключена, кадров нет» после этого простоя от старта.
    public var noFramesAfterMs: UInt64 = 5_000
    /// «Передача задержана», если голова очереди висит дольше этого.
    public var transferDelayAfterMs: UInt64 = 3_000

    public init() {}
  }

  public enum Outcome: String, Sendable, Equatable {
    case queued
    case displacedOld           // вытеснил застрявший в очереди предыдущий кадр
    case droppedDuplicate       // тот же frame_id уже был
    case droppedStaleGeneration // кадр из прошлого поколения (рестарт/повторный Start)
    case droppedStale           // устарел уже на приёме
    case droppedWhilePaused
    case droppedForeignSession
    case droppedSyntheticSource
    case droppedInvalidImage
    case rejectedNotRunning
  }

  public struct Stats: Sendable, Equatable {
    public var ingested = 0
    public var queued = 0
    public var sent = 0
    public var displaced = 0
    public var dropped = 0
    public var staleDroppedAtSend = 0
    public var lastFrameId: String?
    public var tLastFrameMs: UInt64 = 0
    public var tLastSendMs: UInt64 = 0
    public var lastIngestSkew = false
    public var errorText: String?
    /// Причина последней очистки очереди (потеря сети) — отдельно от ошибки:
    /// возврат сети не требует нового Start, старые кадры не пересылаются.
    public var lastQueueClearReason: String?
    public init() {}
  }

  private let q = DispatchQueue(label: "brovision.pipeline")
  private var config: Config
  private var generation = 0
  private var running = false
  private var paused = false
  private var queue: [BVFramePacket] = []
  private var seenFrameIds = Set<String>()
  private var lastAccepted: BVFramePacket?
  private var tStartMs: UInt64 = 0
  public private(set) var stats = Stats()

  public init(config: Config = Config()) {
    self.config = config
  }

  public func updateConfig(_ newConfig: Config) {
    q.sync { config = newConfig }
  }

  public var currentGeneration: Int { q.sync { generation } }
  public var isRunning: Bool { q.sync { running } }
  public var isPaused: Bool { q.sync { paused } }
  public var queuedCount: Int { q.sync { queue.count } }

  // MARK: - Жизненный цикл

  /// Start (и повторный Start): новое поколение, очередь сброшена — параллельных
  /// потоков кадров не появляется, кадры прошлого поколения отбрасываются.
  @discardableResult
  public func start(nowMs: UInt64) -> Int {
    q.sync {
      generation += 1
      running = true
      paused = false
      queue.removeAll()
      seenFrameIds.removeAll()
      // прошлый кадр не переживает границу сессии: иначе state() нового старта
      // говорит freshFrame по метаданным кадра прошлого поколения (стенд №9)
      lastAccepted = nil
      tStartMs = nowMs
      stats = Stats()
      return generation
    }
  }

  /// Pause: захват и передача остановлены, кадры в паузу не копятся.
  public func pause() {
    q.sync { paused = true }
  }

  public func resume() {
    q.sync { paused = false }
  }

  /// Stop: всё сброшено, состояние «выключено». Повторный Start начнёт с чистого листа.
  public func stop() {
    q.sync {
      running = false
      paused = false
      queue.removeAll()
      seenFrameIds.removeAll()
      stats.errorText = nil
    }
  }

  /// Ошибка транспорта/сервера/модели: явное состояние ошибки, никакой подмены кадром.
  public func setError(_ text: String) {
    q.sync { stats.errorText = text }
  }

  /// Разрыв сети: очередь очищается — после возврата сети старые кадры не пересылаются.
  /// Это не ошибка сессии: новый Start не нужен, ошибка сети записывается причиной очистки.
  public func clearQueue(reason: String) {
    q.sync {
      queue.removeAll()
      stats.lastQueueClearReason = reason.isEmpty ? nil : reason
    }
  }

  /// Отмена конкретного зависшего кадра (Stop/отмена во время передачи).
  public func cancelTransfer(frameId: String) {
    q.sync { queue.removeAll { $0.frameId == frameId } }
  }

  // MARK: - Свежесть

  /// Эффективный возраст кадра с защитой от перекоса часов: если t_capture в будущем
  /// дальше допуска, возраст считается от t_receive (та же шкала, всегда в прошлом),
  /// перекос помечается. Устаревание при перекошенных часах НЕ маскируется:
  /// резервный возраст растёт со временем и кадр честно становится устаревшим.
  public static func effectiveAgeMs(_ frame: BVFramePacket, nowMs: UInt64, skewToleranceMs: Int64) -> Int64 {
    let rawAge = frame.ageMs(atNow: nowMs)
    if rawAge < -skewToleranceMs {
      return Int64(nowMs) - Int64(min(frame.tCaptureMs, frame.tReceiveMs))
    }
    return rawAge
  }

  // MARK: - Приём

  /// Полный путь приёма: валидация JPEG платформенным декодером → правила → очередь.
  @discardableResult
  public func ingest(
    jpeg: Data,
    source: BVSource,
    sessionId: String,
    frameId: String,
    tCaptureMs: UInt64,
    nowMs: UInt64,
    generation frameGeneration: Int? = nil
  ) -> Outcome {
    // Валидация изображения: битое — не успех, в очередь не попадает.
    guard let info = BVJPEGValidator.validate(jpeg) else {
      return q.sync {
        stats.dropped += 1
        return .droppedInvalidImage
      }
    }
    let packet = BVFramePacket(
      source: source,
      sessionId: sessionId,
      frameId: frameId,
      generation: frameGeneration ?? currentGeneration,
      tCaptureMs: tCaptureMs,
      tReceiveMs: nowMs,
      width: info.width,
      height: info.height,
      jpegByteCount: info.byteCount
    )
    return ingest(packet: packet, nowMs: nowMs)
  }

  @discardableResult
  public func ingest(packet: BVFramePacket, nowMs: UInt64) -> Outcome {
    q.sync {
      stats.ingested += 1
      guard running, stats.errorText == nil else {
        // не запущен или после ошибки: кадры принимаются только новым Start
        stats.dropped += 1
        return .rejectedNotRunning
      }
      guard packet.sessionId == config.sessionId, !config.sessionId.isEmpty else {
        stats.dropped += 1
        return .droppedForeignSession
      }
      if packet.source == .synthetic && !config.allowSyntheticSource {
        stats.dropped += 1
        return .droppedSyntheticSource
      }
      if packet.generation != generation {
        stats.dropped += 1
        return .droppedStaleGeneration
      }
      if seenFrameIds.contains(packet.frameId) {
        stats.dropped += 1
        return .droppedDuplicate
      }
      if paused {
        stats.dropped += 1
        return .droppedWhilePaused
      }
      if Self.effectiveAgeMs(packet, nowMs: nowMs, skewToleranceMs: config.skewToleranceMs)
        > config.stalenessThresholdMs
      {
        stats.dropped += 1
        return .droppedStale
      }
      seenFrameIds.insert(packet.frameId)
      lastAccepted = packet
      stats.lastFrameId = packet.frameId
      stats.tLastFrameMs = nowMs
      stats.lastIngestSkew = Int64(nowMs) - Int64(packet.tCaptureMs) < -config.skewToleranceMs
      var outcome: Outcome = .queued
      while queue.count >= max(1, config.maxQueuedFrames) {
        queue.removeFirst()
        stats.displaced += 1
        outcome = .displacedOld
      }
      queue.append(packet)
      stats.queued += 1
      return outcome
    }
  }

  // MARK: - Передача

  /// Готовый к отправке кадр: свежий и не чаще minSendInterval, иначе nil.
  /// Застрявшая (устаревшая) голова очереди выбрасывается — устаревшее не отправляется.
  public func nextSendable(nowMs: UInt64) -> BVFramePacket? {
    q.sync {
      guard running, !paused, stats.errorText == nil else { return nil }
      while let head = queue.first {
        let age = Self.effectiveAgeMs(head, nowMs: nowMs, skewToleranceMs: config.skewToleranceMs)
        if age > config.stalenessThresholdMs {
          queue.removeFirst()
          stats.staleDroppedAtSend += 1
          continue
        }
        if stats.tLastSendMs != 0 && nowMs - stats.tLastSendMs < config.minSendIntervalMs {
          return nil
        }
        queue.removeFirst()
        stats.tLastSendMs = nowMs
        stats.sent += 1
        return head
      }
      return nil
    }
  }

  // MARK: - Состояние

  public func state(nowMs: UInt64) -> BVCameraLinkState {
    q.sync {
      if !running { return .off }
      if let err = stats.errorText, !err.isEmpty { return .error }
      if paused { return .paused }
      if let last = lastAccepted {
        let age = Self.effectiveAgeMs(last, nowMs: nowMs, skewToleranceMs: config.skewToleranceMs)
        if age > config.stalenessThresholdMs { return .stale }
        if let head = queue.first,
          nowMs > head.tReceiveMs,
          nowMs - head.tReceiveMs > config.transferDelayAfterMs
        {
          return .transferDelayed
        }
        return .freshFrame
      }
      if tStartMs != 0 && nowMs > tStartMs && nowMs - tStartMs > config.noFramesAfterMs {
        return .cameraNoFrames
      }
      return .connecting
    }
  }
}
