// BVDeviceIdentity.swift — идентичность устройства для подключения к шлюзу.
// Зачем: connect без устройства шлюз чистит по политике до пустых scopes
// (evaluateMissingDeviceIdentity / shouldClearUnboundScopesForMissingDeviceIdentity,
// docs 16-gateway-ops.md «Choose scopes and pair the device») — отсюда был
// FORBIDDEN missing scope: operator.talk у talk.client.create (id=bv-2, 12.12).
// Штатный путь (без обхода защиты): постоянная пара ключей Ed25519, подпись
// challenge (payload v3), одобрение устройства на шлюзе, дальше — deviceToken.
//
// Формат payload v3 и кодировки сняты с исходников openclaw, не выдуманы:
//   dist/device-auth-BT2rF0Jc.mjs — buildDeviceAuthPayloadV3:
//     ["v3", deviceId, clientId, clientMode, role, scopes.join(","),
//      String(signedAtMs), token ?? "", nonce, platform, deviceFamily].join("|")
//     platform/deviceFamily — normalizeDeviceMetadataForAuth (trim + lowercase).
//   dist/device-identity-store-CkC2JNeC.mjs — deviceId = sha256(raw pubkey) hex.
//   dist/ed25519-signature-DxLj6ug0.mjs — сигнатура Ed25519 над UTF-8 payload →
//     base64url; publicKey — raw 32 байта → base64url.
// Доказано живым прогоном 13.12 (device-auth-test.mjs на шлюзе): connect с этим
// блоком + паролем → hello-ok, grantedScopes=["operator.talk"], deviceToken выдан;
// реконнект по токену — тоже hello-ok.
// Ключ живёт в Keychain (переживает переустановку приложения); пароль НИКОГДА
// не подписывает и в файлы не пишется.

import Foundation
import CryptoKit
import Security

public enum BVDeviceIdentityError: Error, LocalizedError {
  case keychainFailure(OSStatus)
  case signingUnavailable

  public var errorDescription: String? {
    switch self {
    case .keychainFailure(let st): return "Keychain вернул \(st) — ключ устройства недоступен"
    case .signingUnavailable: return "подпись устройства недоступна"
    }
  }
}

public struct BVDeviceAuthMaterial: Sendable, Equatable {
  public let deviceId: String
  public let publicKeyBase64URL: String
  public let deviceToken: String?

  public init(deviceId: String, publicKeyBase64URL: String, deviceToken: String?) {
    self.deviceId = deviceId
    self.publicKeyBase64URL = publicKeyBase64URL
    self.deviceToken = deviceToken
  }
}

/// Сборка payload и кодировок — чистые функции, тестируются в CI без сети и без ключей.
public enum BVDeviceAuthPayload {

  /// trim + A–Z → a–z (normalizeDeviceMetadataForAuth, device-auth-*.mjs).
  public static func normalizeMetadata(_ value: String) -> String {
    String(value.trimmingCharacters(in: .whitespacesAndNewlines).map {
      $0.isUppercase && $0.isASCII ? Character(UnicodeScalar($0.asciiValue! + 32)) : $0
    })
  }

  /// Payload v3 — точный формат buildDeviceAuthPayloadV3. Тест сверяет построчно.
  public static func v3(
    deviceId: String,
    clientId: String,
    clientMode: String,
    role: String,
    scopes: [String],
    signedAtMs: Int,
    token: String?,
    nonce: String,
    platform: String,
    deviceFamily: String
  ) -> String {
    [
      "v3",
      deviceId,
      clientId,
      clientMode,
      role,
      scopes.joined(separator: ","),
      String(signedAtMs),
      token ?? "",
      nonce,
      normalizeMetadata(platform),
      normalizeMetadata(deviceFamily),
    ].joined(separator: "|")
  }

  /// base64url без паддинга — как Buffer.toString("base64url") в Node.
  public static func base64URL(_ data: Data) -> String {
    var s = data.base64EncodedString()
    while s.hasSuffix("=") { s.removeLast() }
    return s
      .replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_")
  }

  /// deviceId = sha256(raw 32-байтного Ed25519-ключа), hex lowercase (64 знака).
  public static func deviceId(fromRawPublicKey raw: Data) -> String {
    SHA256.hash(data: raw).map { String(format: "%02x", $0) }.joined()
  }
}

/// Пара ключей устройства + токен. Создаётся один раз, хранится в Keychain.
public final class BVDeviceIdentityStore: @unchecked Sendable {

  public struct Stored: Sendable {
    public var privateKeyRaw: Data   // Curve25519 raw 32 байта
    public var deviceToken: String?
  }

  private let service: String
  private let account: String
  private let q = DispatchQueue(label: "brovision.identity")

  public init(service: String = "dev.brovision.ochki-proba", account: String = "device-identity") {
    self.service = service
    self.account = account
  }

  // MARK: - Keychain

  private func keychainRead() -> Data? {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
      kSecReturnData as String: true,
      kSecMatchLimit as String: kSecMatchLimitOne,
    ]
    var out: CFTypeRef?
    let st = SecItemCopyMatching(query as CFDictionary, &out)
    guard st == errSecSuccess else { return nil }
    return out as? Data
  }

  private func keychainWrite(_ data: Data) throws {
    let base: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
      kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
    ]
    SecItemDelete(base as CFDictionary)
    var add = base
    add[kSecValueData as String] = data
    add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    let st = SecItemAdd(add as CFDictionary, nil)
    guard st == errSecSuccess else { throw BVDeviceIdentityError.keychainFailure(st) }
  }

  // MARK: - Публичное API

  /// Загружает или создаёт пару ключей; deviceToken — если уже выдан шлюзом.
  public func loadOrCreate() throws -> (privateKey: Curve25519.Signing.PrivateKey, stored: Stored) {
    try q.sync {
      if let data = keychainRead(),
        let obj = try? JSONSerialization.jsonObject(with: data),
        let dict = obj as? [String: Any],
        let keyB64 = dict["privateKey"] as? String,
        let keyData = Data(base64Encoded: keyB64),
        keyData.count == 32,
        let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: keyData)
      {
        return (key, Stored(privateKeyRaw: keyData, deviceToken: dict["deviceToken"] as? String))
      }
      let key = Curve25519.Signing.PrivateKey()
      let stored = Stored(privateKeyRaw: key.rawRepresentation, deviceToken: nil)
      try save(stored)
      return (key, stored)
    }
  }

  public func save(_ stored: Stored) throws {
    try q.sync {
      let dict: [String: Any] = [
        "privateKey": stored.privateKeyRaw.base64EncodedString(),
        "deviceToken": stored.deviceToken ?? NSNull(),
      ]
      let data = try JSONSerialization.data(withJSONObject: dict)
      try keychainWrite(data)
    }
  }

  /// Материал для connect-кадра: id, publicKey (base64url), токен если есть.
  public static func material(of key: Curve25519.Signing.PrivateKey, token: String?) -> BVDeviceAuthMaterial {
    let raw = key.publicKey.rawRepresentation
    return BVDeviceAuthMaterial(
      deviceId: BVDeviceAuthPayload.deviceId(fromRawPublicKey: raw),
      publicKeyBase64URL: BVDeviceAuthPayload.base64URL(raw),
      deviceToken: token
    )
  }

  /// Подпись payload (строка UTF-8) закрытым ключом → base64url.
  public static func sign(payload: String, with key: Curve25519.Signing.PrivateKey) -> String {
    let sig = try? key.signature(for: Data(payload.utf8))
    guard let sig else { return "" }
    return BVDeviceAuthPayload.base64URL(sig)
  }
}
