// BVAudio.swift — микрофон и воспроизведение для голосовой сессии.
// Протокол Google Live (по образцу bro-live.ts из плагина bro-talk):
//   вход:  {realtimeInput:{audio:{data:<base64>, mimeType:"audio/pcm;rate=16000"}}}
//          — PCM16 little-endian, 16 кГц, моно; чанк ~1600 сэмплов = 100 мс;
//   выход: serverContent.modelTurn.parts[].inlineData — PCM 24 кГц моно,
//          воспроизводим назад кусками, scheduled подряд.
// AVAudioSession существует только на iOS — на macOS (swift test в CI) секции
// с сессией гасятся #if os(iOS), движок и конвертер кроссплатформенные.

import Foundation
import AVFoundation

#if os(iOS)
import UIKit
#endif

public final class BVAudioEngine: @unchecked Sendable {

  // MARK: - Публичные колбэки (вызываются на audioQueue)

  /// Базовая64 порция PCM16 16 кГц моно (~1600 сэмплов, 100 мс).
  public var onMicChunk: ((String) -> Void)?
  /// Уровень микрофона 0…1 (RMS последней порции) — для индикатора в панели.
  public var onLevel: ((Float) -> Void)?

  private let audioQueue = DispatchQueue(label: "brovision.audio")
  private let engine = AVAudioEngine()
  private let player = AVAudioPlayerNode()

  /// Формат входа модели: 16 кГц, моно, Float32 (в Int16 превращаем в чанке).
  private let captureFormat = AVAudioFormat(
    commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
  /// Формат выхода модели: 24 кГц, моно, Float32.
  private let playbackFormat = AVAudioFormat(
    commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false)!

  private var converter: AVAudioConverter?
  /// Накопитель сэмплов до полных 1600 (100 мс) — чанки ровные, как в bro-live.ts.
  private var pending = [Float]()
  private var running = false
  private var playbackStarted = false

  // MARK: - Разрешение микрофона

  /// Запрос разрешения (iOS): вызывает completion с true/false. На macOS — сразу true.
  /// completion обязан быть @Sendable: iOS API отдают ответ в своих очередях,
  /// и шлюзовой прыжок DispatchQueue.main.async (Swift 6 app-таргет) захватывает
  /// его в @Sendable-замыкание — обычное замыкание там = «sending risks data races»
  /// (CI 13, CameraViewModel.swift:2257/2261). Класс панели — @unchecked Sendable,
  /// вызывающее замыкание с [weak self] остаётся совместимым.
  public static func requestMicPermission(_ completion: @escaping @Sendable (Bool) -> Void) {
    #if os(iOS)
    if #available(iOS 17.0, *) {
      AVAudioApplication.requestRecordPermission { ok in
        DispatchQueue.main.async { completion(ok) }
      }
    } else {
      AVAudioSession.sharedInstance().requestRecordPermission { ok in
        DispatchQueue.main.async { completion(ok) }
      }
    }
    #else
    completion(true)
    #endif
  }

  // MARK: - Жизненный цикл

  /// Настраивает сессию (iOS: playAndRecord + voiceChat + динамик), движок,
  /// конвертер и входной тап. Бросает ошибку, если микрофон недоступен.
  public func start() throws {
    try audioQueue.sync {
      guard !running else { return }
      #if os(iOS)
      let session = AVAudioSession.sharedInstance()
      try session.setCategory(.playAndRecord, mode: .voiceChat,
                              options: [.defaultToSpeaker, .allowBluetooth])
      try session.setActive(true)
      #endif

      let input = engine.inputNode
      let inFormat = input.outputFormat(forBus: 0)
      guard inFormat.sampleRate > 0, inFormat.channelCount > 0 else {
        throw NSError(domain: "brovision.audio", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "формат входа микрофона пуст"])
      }
      converter = AVAudioConverter(from: inFormat, to: captureFormat)

      if engine.attachedNodes.contains(where: { $0 === player }) == false {
        engine.attach(player)
      }
      engine.connect(player, to: engine.mainMixerNode, format: playbackFormat)

      input.installTap(onBus: 0, bufferSize: 4096, format: inFormat) { [weak self] buffer, _ in
        self?.handleTap(buffer)
      }

      engine.prepare()
      try engine.start()
      player.play()
      running = true
      playbackStarted = false
    }
  }

  public func stop() {
    audioQueue.sync {
      guard running else { return }
      running = false
      player.stop()
      engine.inputNode.removeTap(onBus: 0)
      engine.stop()
      #if os(iOS)
      try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
      #endif
      pending.removeAll()
    }
  }

  // MARK: - Захват

  private func handleTap(_ buffer: AVAudioPCMBuffer) {
    // Тап приходит на аудиопотоке движка; работаем без блокировок — только
    // локальное состояние и копирование сэмплов.
    guard running, let converter else { return }
    let ratio = captureFormat.sampleRate / buffer.format.sampleRate
    let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
    guard let out = AVAudioPCMBuffer(pcmFormat: captureFormat, frameCapacity: capacity) else { return }

    var fed = false
    var error: NSError?
    let status = converter.convert(to: out, error: &error) { _, inStatus in
      if fed {
        inStatus.pointee = .noDataNow
        return nil
      }
      fed = true
      inStatus.pointee = .haveData
      return buffer
    }
    guard error == nil, status != .error, out.frameLength > 0 else { return }

    guard let channel = out.floatChannelData?[0] else { return }
    let samples = Array(UnsafeBufferPointer(start: channel, count: Int(out.frameLength)))

    // Уровень (RMS) — по каждой порции от конвертера.
    let sq = samples.reduce(0) { $0 + $1 * $1 }
    let rms = sqrtf(Float(sq) / Float(samples.count))
    onLevel?(min(1, rms * 4))   // ×4 — чтобы речь занимала видимую часть шкалы

    pending.append(contentsOf: samples)
    // Отдаём чанки ровно по 1600 сэмплов; хвост (до 100 мс) ждёт следующую порцию.
    while pending.count >= 1600 {
      let slice = pending.prefix(1600)
      pending.removeFirst(1600)
      let pcm16 = slice.map { Int16(max(-32768, min(32767, $0 * 32767))) }
      let data = Data(pcm16.withUnsafeBufferPointer { Data(bytes: $0.baseAddress!, count: $0.count * 2) })
      onMicChunk?(data.base64EncodedString())
    }
  }

  // MARK: - Воспроизведение

  /// Базовая64 порция PCM16 24 кГц моно от модели → в очередь плеера.
  public func playChunk(base64: String) {
    audioQueue.sync {
      guard running else { return }
      guard let data = Data(base64Encoded: base64), data.count % 2 == 0 else { return }
      let count = data.count / 2
      guard count > 0,
            let buffer = AVAudioPCMBuffer(pcmFormat: playbackFormat, frameCapacity: AVAudioFrameCount(count))
      else { return }
      data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
        let src = raw.bindMemory(to: Int16.self)
        guard let dst = buffer.floatChannelData?[0] else { return }
        for i in 0..<count {
          dst[i] = Float(Int16(littleEndian: src[i])) / 32768.0
        }
      }
      buffer.frameLength = AVAudioFrameCount(count)
      if !playbackStarted {
        player.play()          // после stop() от прерывания — запуск заново
        playbackStarted = true
      }
      player.scheduleBuffer(buffer)
    }
  }

  /// Прерывание (interrupted от модели / пользователь перебил): снять всё
  /// запланированное и заглушить хвост.
  public func stopPlayback() {
    audioQueue.sync {
      guard running else { return }
      player.stop()
      playbackStarted = false
    }
  }

  /// Есть ли недоигранный звук (для панели: «Бро говорит»).
  public var isPlaying: Bool {
    audioQueue.sync { running && playbackStarted && player.isPlaying }
  }
}
