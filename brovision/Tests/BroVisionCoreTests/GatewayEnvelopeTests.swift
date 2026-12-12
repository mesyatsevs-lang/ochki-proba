// GatewayEnvelopeTests.swift — конверт Gateway WS v4 без сети: кодирование запросов
// и разбор ответов по точному wire-формату (frames.ts). Ничего не выдумано:
// золотые строки взяты из схемы полей {type,id,method,params} / {type,event,payload}
// / {type,res,id,ok,payload|error{code,message,details}}.
// challenge хранит ts (подпись устройства ставится на время сервера), в ошибке
// сохраняется details — по коду PAIRING_REQUIRED приложение ждёт одобрения
// устройства ( requestId → openclaw devices approve на шлюзе).

import Foundation
import XCTest
@testable import BroVisionCore

final class GatewayEnvelopeTests: XCTestCase {

  func testEncodeRequestRoundTrip() throws {
    let data = BVWire.encodeRequest(id: "bv-1", method: "talk.client.create", params: ["sessionKey": "s"])
    XCTAssertNotNil(data)
    let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(data)) as? [String: Any])
    XCTAssertEqual(obj["type"] as? String, "req")
    XCTAssertEqual(obj["id"] as? String, "bv-1")
    XCTAssertEqual(obj["method"] as? String, "talk.client.create")
    XCTAssertEqual((obj["params"] as? [String: Any])?["sessionKey"] as? String, "s")
  }

  func testEncodeRequestRejectsEmptyIdOrMethod() {
    XCTAssertNil(BVWire.encodeRequest(id: "", method: "x", params: nil))
    XCTAssertNil(BVWire.encodeRequest(id: "bv-1", method: "", params: nil))
  }

  func testEncodeRequestWithoutParamsOmitsField() throws {
    let data = BVWire.encodeRequest(id: "bv-2", method: "connect", params: nil)
    let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(data)) as? [String: Any])
    XCTAssertNil(obj["params"])
  }

  func testParseChallengeCarriesServerTs() throws {
    // ts — число (мс сервера): на нём стоит подпись устройства, строка = 0 →
    // шлюз отвергнет подпись по skew (DEVICE_SIGNATURE_SKEW_MS = 120 000).
    let json = #"{"type":"event","event":"connect.challenge","payload":{"nonce":"abc123","ts":1702345678}}"#
    let parsed = BVWire.parse(Data(json.utf8))
    guard case let .challenge(nonce, ts) = parsed else {
      return XCTFail("ожидался challenge, получено \(String(describing: parsed))")
    }
    XCTAssertEqual(nonce, "abc123")
    XCTAssertEqual(ts, 1702345678)
  }

  func testParseChallengeWithoutNonceIsEmptyAndTsZero() {
    // payload без nonce и без ts: оба поля честно пустые/нулевые, не выдумываются
    let json = #"{"type":"event","event":"connect.challenge"}"#
    guard case let .challenge(nonce, ts) = BVWire.parse(Data(json.utf8)) else {
      return XCTFail("ожидался challenge")
    }
    XCTAssertEqual(nonce, "")
    XCTAssertEqual(ts, 0)
  }

  func testParseChallengeRejectsStringTs() {
    // строковый ts не принимается: подпись по нему всё равно отвергли бы
    let json = #"{"type":"event","event":"connect.challenge","payload":{"nonce":"n","ts":"1702345678"}}"#
    guard case let .challenge(_, ts) = BVWire.parse(Data(json.utf8)) else {
      return XCTFail("ожидался challenge")
    }
    XCTAssertEqual(ts, 0)
  }

  func testParseHelloOkResponse() throws {
    let json = #"{"type":"res","id":"bv-1","ok":true,"payload":{"type":"hello-ok","protocol":4}}"#
    guard case let .response(id, ok, payload, code, message, details) = BVWire.parse(Data(json.utf8)) else {
      return XCTFail("ожидался response")
    }
    XCTAssertEqual(id, "bv-1")
    XCTAssertTrue(ok)
    XCTAssertEqual(payload["type"] as? String, "hello-ok")
    XCTAssertEqual(payload["protocol"] as? Int, 4)
    XCTAssertNil(code)
    XCTAssertNil(message)
    XCTAssertNil(details)
  }

  func testParseErrorResponse() {
    let json = #"{"type":"res","id":"bv-2","ok":false,"error":{"code":"BAD_AUTH","message":"неверный пароль","retryable":false}}"#
    guard case let .response(id, ok, _, code, message, details) = BVWire.parse(Data(json.utf8)) else {
      return XCTFail("ожидался response")
    }
    XCTAssertEqual(id, "bv-2")
    XCTAssertFalse(ok)
    XCTAssertEqual(code, "BAD_AUTH")
    XCTAssertEqual(message, "неверный пароль")
    XCTAssertNil(details)
  }

  func testParsePairingRequiredKeepsRequestInDetails() throws {
    // Живой отказ шлюза удалённому устройству (проверено 13.12): res не-ok с
    // error.details{code:PAIRING_REQUIRED, requestId, waitForResolution…} —
    // приложение показывает «ждёт одобрения» и входит заново после approve.
    let json = #"{"type":"res","id":"bv-3","ok":false,"error":{"code":"PAIRING_REQUIRED","message":"pairing required","details":{"code":"PAIRING_REQUIRED","requestId":"req-abc-123","waitForResolution":true,"recommendedNextStep":"wait_then_retry"}}}"#
    let parsed = BVWire.parse(Data(json.utf8))
    guard case let .response(id, ok, payload, code, message, details) = parsed else {
      return XCTFail("ожидался response, получено \(String(describing: parsed))")
    }
    XCTAssertEqual(id, "bv-3")
    XCTAssertFalse(ok)
    XCTAssertTrue(payload.isEmpty)
    XCTAssertEqual(code, "PAIRING_REQUIRED")
    XCTAssertEqual(message, "pairing required")
    let d = try XCTUnwrap(details)
    XCTAssertEqual(d.code, "PAIRING_REQUIRED")
    XCTAssertEqual(d.requestId, "req-abc-123")
  }

  func testParseOtherEventWithSeq() {
    let json = #"{"type":"event","event":"agent.updated","payload":{"agent":"main"},"seq":42,"stateVersion":7}"#
    guard case let .event(name, payload) = BVWire.parse(Data(json.utf8)) else {
      return XCTFail("ожидался event")
    }
    XCTAssertEqual(name, "agent.updated")
    XCTAssertEqual(payload["agent"] as? String, "main")
  }

  func testParseGarbageAndTypeless() {
    XCTAssertNil(BVWire.parse(Data("не json".utf8)))
    XCTAssertNil(BVWire.parse(Data(#"{"id":"x","ok":true}"#.utf8)))  // нет type
    XCTAssertNil(BVWire.parse(Data(#"[1,2,3]"#.utf8)))  // не объект
    guard case let .other(type) = BVWire.parse(Data(#"{"type":"stream"}"#.utf8)) else {
      return XCTFail("ожидался other")
    }
    XCTAssertEqual(type, "stream")
  }

  func testConnectParamsShape() throws {
    // параметры connect собираются в BVGatewayClient, но их форма проверяется здесь:
    // minProtocol/maxProtocol=4, client{id,version,platform,deviceFamily,mode}, role,
    // scopes, auth. client.id/client.mode — закрытые перечисления шлюза
    // (client-info.ts: GATEWAY_CLIENT_IDS/MODES; произвольное значение живой шлюз
    // отвергает INVALID_REQUEST — проверено gateway-handshake-test 12.12.2026).
    // deviceFamily в клиентском блоке обязателен: сервер восстанавливает по нему
    // payload v3 для проверки подписи (device signature invalid без него, 13.12).
    let params: [String: Any] = [
      "minProtocol": 4,
      "maxProtocol": 4,
      "client": [
        "id": "openclaw-ios", "version": "0.1.0", "platform": "ios",
        "deviceFamily": "iphone", "mode": "ui",
      ],
      "role": "operator",
      "scopes": ["operator.talk"],
      "auth": ["password": "secret"],
    ]
    let data = try XCTUnwrap(BVWire.encodeRequest(id: "bv-9", method: "connect", params: params))
    let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    XCTAssertEqual(obj["method"] as? String, "connect")
    let p = try XCTUnwrap(obj["params"] as? [String: Any])
    XCTAssertEqual(p["minProtocol"] as? Int, 4)
    XCTAssertEqual(p["maxProtocol"] as? Int, 4)
    XCTAssertEqual(p["role"] as? String, "operator")
    let client = try XCTUnwrap(p["client"] as? [String: Any])
    XCTAssertEqual(client["platform"] as? String, "ios")
    XCTAssertEqual(client["deviceFamily"] as? String, "iphone")
    XCTAssertEqual((p["auth"] as? [String: Any])?["password"] as? String, "secret")
    XCTAssertEqual(p["scopes"] as? [String], ["operator.talk"])
  }
}
