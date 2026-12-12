// BVJPEG.swift — валидация кадра платформенным декодером ImageIO.
// Задание v2: «битое изображение не равно успех» — валидатор обязан вернуть nil
// на мусор и не пропустить его как «кадр получен».

import Foundation
import ImageIO
import CoreGraphics
#if canImport(UniformTypeIdentifiers)
import UniformTypeIdentifiers
#endif

public struct BVImageInfo: Sendable, Equatable {
  public let width: Int
  public let height: Int
  public let byteCount: Int
  public init(width: Int, height: Int, byteCount: Int) {
    self.width = width
    self.height = height
    self.byteCount = byteCount
  }
}

public enum BVJPEGValidator {

  /// Минимальная проверка магических байт JPEG: SOI (FF D8) и старт маркера (FF).
  /// Полный разбор делает ImageIO; это быстрый фильтр явного мусора.
  public static func hasJPEGMagic(_ data: Data) -> Bool {
    guard data.count >= 4 else { return false }
    return data[data.startIndex] == 0xFF && data[data.startIndex + 1] == 0xD8
      && data[data.startIndex + 2] == 0xFF
  }

  /// Валидация декодером платформы: nil → кадр битый, в конвейер не идёт.
  public static func validate(_ data: Data) -> BVImageInfo? {
    guard !data.isEmpty, hasJPEGMagic(data) else { return nil }
    guard let src = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else {
      return nil
    }
    guard CGImageSourceGetCount(src) == 1 else { return nil }
    // обрезанный JPEG может отдать размеры (SOF-маркер лежит в первых байтах) —
    // без проверки полноты «битое изображение ≠ успех» не держится (стенд №6)
    guard CGImageSourceGetStatus(src) == kCGImageStatusComplete else { return nil }
    guard let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else {
      return nil
    }
    guard let width = props[kCGImagePropertyPixelWidth] as? Int,
      let height = props[kCGImagePropertyPixelHeight] as? Int,
      width > 0, height > 0
    else { return nil }
    return BVImageInfo(width: width, height: height, byteCount: data.count)
  }
}
