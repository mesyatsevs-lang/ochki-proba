// BVModels.swift — модели кадра, источника и состояний «Бро видит через очки».
// Задание v2 (12.12.2026): имена полей — из СХЕМА.md §3 и wire-формата Gateway/Google,
// ничего не выдумано. Файл компилируется и в SwiftPM (тесты CI), и внутри приложения
// (apply.py дописывает его в CameraViewModel.swift).

import Foundation

/// Источник кадра. Смешивать нельзя: очки есть очки, телефон есть телефон.
/// `synthetic` существует ТОЛЬКО для стендовых тестов и помечен явно;
/// при `allowSyntheticSource == false` (боевой режим) такие кадры отбрасываются,
/// поэтому запуск приложения пробы физически не может выдать синтетику за «очки».
public enum BVSource: String, Codable, Sendable, Equatable {
  case glasses = "ray-ban-meta-gen2-headliner-02rh"
  case iphone = "iphone13"
  case synthetic = "sintetika-test"
}

/// Один кадр с обязательными метаданными (СХЕМА.md §3).
/// `tCaptureMs`/`tReceiveMs` — эпоха в миллисекундах по часам ТЕЛЕФОНА:
/// возраст считается на одном устройстве, рассинхрон с сервером не влияет.
public struct BVFramePacket: Sendable, Equatable {
  public let source: BVSource
  public let sessionId: String
  public let frameId: String
  public let generation: Int
  public let tCaptureMs: UInt64
  public let tReceiveMs: UInt64
  public let width: Int
  public let height: Int
  public let jpegByteCount: Int

  public init(
    source: BVSource,
    sessionId: String,
    frameId: String,
    generation: Int,
    tCaptureMs: UInt64,
    tReceiveMs: UInt64,
    width: Int,
    height: Int,
    jpegByteCount: Int
  ) {
    self.source = source
    self.sessionId = sessionId
    self.frameId = frameId
    self.generation = generation
    self.tCaptureMs = tCaptureMs
    self.tReceiveMs = tReceiveMs
    self.width = width
    self.height = height
    self.jpegByteCount = jpegByteCount
  }

  /// Возраст кадра в момент `nowMs`. Отрицательный возраст (часы ушли вперёд)
  /// не прячется: он возвращается как есть, интерпретация — в конвейере.
  public func ageMs(atNow nowMs: UInt64) -> Int64 {
    return Int64(nowMs) - Int64(tCaptureMs)
  }

  public var resolutionLabel: String { "\(width)×\(height)" }
}

/// Состояния камеры для модели и владельца (задание v2, состояние считает
/// middleware по фактам приёма кадров, не по обещаниям промпта).
public enum BVCameraLinkState: String, Sendable, Equatable {
  case off = "выключено"
  case connecting = "подключение"
  case cameraNoFrames = "камера подключена, кадров нет"
  case freshFrame = "свежие кадры"
  case transferDelayed = "передача задержана"
  case stale = "устарело"
  case paused = "пауза"
  case error = "ошибка"

  /// Служебная строка-маркер, уходит в голосовую сессию рядом с кадром или сама.
  public var markerLine: String {
    switch self {
    case .off: return "[камера очков: выключено]"
    case .connecting: return "[камера очков: подключение]"
    case .cameraNoFrames: return "[камера очков: кадров нет]"
    case .freshFrame: return "[камера очков: свежий кадр]"  // сама по себе не даёт «вижу»
    case .transferDelayed: return "[камера очков: передача задержана]"
    case .stale: return "[камера очков: последний кадр устарел, сейчас не вижу]"
    case .paused: return "[камера очков: пауза]"
    case .error: return "[камера очков: ошибка]"
    }
  }
}

/// Маркер конкретного кадра: только по нему модель вправе сказать «вижу» —
/// и только о содержимом именно этого кадра.
public enum BVMarker {
  public static func frameLine(_ frame: BVFramePacket, nowMs: UInt64) -> String {
    let ageMs = frame.ageMs(atNow: nowMs)
    let age = ageMs < 0 ? "\(ageMs) мс (часы разошлись)" : String(format: "%.1f с", Double(ageMs) / 1000.0)
    return "[кадр: \(frame.source == .glasses ? "очки" : String(frame.source.rawValue)), id \(frame.frameId), возраст \(age), \(frame.resolutionLabel), сессия \(frame.sessionId)]"
  }
}
