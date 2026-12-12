// DeviceAuthPayloadTests.swift — формат подписи устройства без сети и без Keychain.
// payload v3 и кодировки сверяются с золотыми строками: формат снят с исходников
// openclaw (dist/device-auth-BT2rF0Jc.mjs, buildDeviceAuthPayloadV3) и доказан
// живым прогоном на шлюзе 13.12 (device-auth-test.mjs → hello-ok + deviceToken).
// Смещение хоть одного поля — шлюз отвечает «device signature invalid».

import Foundation
import CryptoKit
import XCTest
@testable import BroVisionCore

final class DeviceAuthPayloadTests: XCTestCase {

  // MARK: - payload v3

  func testV3PayloadExactString() {
    let deviceId = String(repeating: "d", count: 64)
    let payload = BVDeviceAuthPayload.v3(
      deviceId: deviceId,
      clientId: "openclaw-ios",
      clientMode: "ui",
      role: "operator",
      scopes: ["operator.talk"],
      signedAtMs: 1_765_000_000_000,
      token: nil,
      nonce: "n-1",
      platform: " iOS ",       // trim + lowercase по normalizeDeviceMetadataForAuth
      deviceFamily: "IPhone"
    )
    // пустой токен — пустое поле между "|" (token ?? "" в оригинале)
    XCTAssertEqual(
      payload,
      "v3|\(deviceId)|openclaw-ios|ui|operator|operator.talk|1765000000000||n-1|ios|iphone"
    )
  }

  func testV3PayloadWithTokenAndMultipleScopes() {
    let payload = BVDeviceAuthPayload.v3(
      deviceId: "abc",
      clientId: "openclaw-ios",
      clientMode: "ui",
      role: "operator",
      scopes: ["operator.read", "operator.write"],   // join(",") без пробелов
      signedAtMs: 42,
      token: "tok-1",
      nonce: "nonce",
      platform: "ios",
      deviceFamily: "iphone"
    )
    XCTAssertEqual(payload, "v3|abc|openclaw-ios|ui|operator|operator.read,operator.write|42|tok-1|nonce|ios|iphone")
  }

  func testNormalizeMetadataTrimsAndLowercasesASCII() {
    XCTAssertEqual(BVDeviceAuthPayload.normalizeMetadata(" iOS "), "ios")
    XCTAssertEqual(BVDeviceAuthPayload.normalizeMetadata("IPados"), "ipados")
    XCTAssertEqual(BVDeviceAuthPayload.normalizeMetadata(""), "")
    XCTAssertEqual(BVDeviceAuthPayload.normalizeMetadata("  iphone  "), "iphone")
  }

  // MARK: - кодировки

  func testBase64URLNoPaddingAndURLAlphabet() {
    XCTAssertEqual(BVDeviceAuthPayload.base64URL(Data()), "")
    // 0xFF → base64 "/w=" → base64url "_w" (без «=», «/» → «_»)
    XCTAssertEqual(BVDeviceAuthPayload.base64URL(Data([0xFF])), "_w")
    // 0xFB 0xFF → 111110 111111 111100 → "+/8=" → "-_8" («+» → «-», «/» → «_»)
    XCTAssertEqual(BVDeviceAuthPayload.base64URL(Data([0xFB, 0xFF])), "-_8")
    XCTAssertEqual(BVDeviceAuthPayload.base64URL(Data([0x00])), "AA")
  }

  func testDeviceIdSha256GoldenVectors() {
    // deviceId = sha256(raw pubkey) hex lowercase. Известные векторы SHA-256:
    XCTAssertEqual(
      BVDeviceAuthPayload.deviceId(fromRawPublicKey: Data()),
      "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
    )
    XCTAssertEqual(
      BVDeviceAuthPayload.deviceId(fromRawPublicKey: Data("abc".utf8)),
      "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    )
    let raw = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
    let id = BVDeviceAuthPayload.deviceId(fromRawPublicKey: raw)
    XCTAssertEqual(id.count, 64)
    XCTAssertEqual(id, id.lowercased())   // hex lowercase, как в Node toString("hex")
  }

  // MARK: - подпись и материал (без Keychain — чистые функции)

  private func decodeBase64URL(_ s: String) -> Data? {
    var b64 = s
      .replacingOccurrences(of: "-", with: "+")
      .replacingOccurrences(of: "_", with: "/")
    while b64.count % 4 != 0 { b64 += "=" }
    return Data(base64Encoded: b64)
  }

  func testSignIsValidEd25519OverExactPayload() throws {
    let seed = Data(repeating: 0x01, count: 32)
    let key = try XCTUnwrap(try? Curve25519.Signing.PrivateKey(rawRepresentation: seed))
    let payload = BVDeviceAuthPayload.v3(
      deviceId: "d", clientId: "openclaw-ios", clientMode: "ui", role: "operator",
      scopes: ["operator.talk"], signedAtMs: 1000, token: nil, nonce: "n",
      platform: "ios", deviceFamily: "iphone"
    )
    let signature = BVDeviceIdentityStore.sign(payload: payload, with: key)
    XCTAssertFalse(signature.isEmpty)
    // подпись проверяется открытым ключом по тем же байтам payload —
    // сдвиг хотя бы одного поля роняет проверку
    let sigData = try XCTUnwrap(decodeBase64URL(signature))
    XCTAssertTrue(key.publicKey.isValidSignature(sigData, for: Data(payload.utf8)))
    XCTAssertFalse(key.publicKey.isValidSignature(sigData, for: Data((payload + "x").utf8)))
    // CryptoKit подписывает Ed25519 со случайным нонсом (hedged): две подписи одного
    // payload различаются байтами, но ОБЕ обязаны проверяться открытым ключом по
    // тем же байтам payload (доказано прогоном CI 12: подписи разные, обе валидны).
    // Детерминизм был свойством Node crypto из проверки контракта, не CryptoKit;
    // шлюзу нужна валидная подпись, не побайтовое совпадение.
    let sig2 = try XCTUnwrap(decodeBase64URL(BVDeviceIdentityStore.sign(payload: payload, with: key)))
    XCTAssertTrue(key.publicKey.isValidSignature(sig2, for: Data(payload.utf8)), "повторная подпись обязана проверяться тем же открытым ключом")
  }

  func testMaterialCarriesIdAndPublicKey() {
    let key = Curve25519.Signing.PrivateKey()
    let material = BVDeviceIdentityStore.material(of: key, token: "tok")
    XCTAssertEqual(material.deviceId, BVDeviceAuthPayload.deviceId(fromRawPublicKey: key.publicKey.rawRepresentation))
    XCTAssertEqual(material.publicKeyBase64URL, BVDeviceAuthPayload.base64URL(key.publicKey.rawRepresentation))
    XCTAssertEqual(material.deviceToken, "tok")
    XCTAssertFalse(material.publicKeyBase64URL.contains("="))
    XCTAssertFalse(material.publicKeyBase64URL.contains("+"))
    XCTAssertFalse(material.publicKeyBase64URL.contains("/"))
  }
}
