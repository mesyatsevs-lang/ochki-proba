// GatewayEnvelopeTests.swift — конверт Gateway WS v4 без сети: кодирование запросов
// и разбор ответов по точному wire-формату (frames.ts). Ничего не выдумано:
// золотые строки взяты из схемы полей {type,id,method,params} / {type,event,payload}
// / {type,res,id,ok,payload|error{code,message}}.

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

  func testParseChallenge() throws {
    let json = #"{"type":"event","event":"connect.challenge","payload":{"nonce":"abc123","ts":1702345678}}"#
    let parsed = BVWire.parse(Data(json.utf8))
    guard case let .challenge(nonce) = parsed else {
      return XCTFail("ожидался challenge, получено \(String(describing: parsed))")
    }
    XCTAssertEqual(nonce, "abc123")
  }

  func testParseChallengeWithoutNonceIsEmpty() {
    let json = #"{"type":"event","event":"connect.challenge","payload":{"ts":1}}"#
    guard case let .challenge(nonce) = BVWire.parse(Data(json.utf8)) else {
      return XCTFail("ожидался challenge")
    }
    XCTAssertEqual(nonce, "")
  }

  func testParseHelloOkResponse() throws {
    let json = #"{"type":"res","id":"bv-1","ok":true,"payload":{"type":"hello-ok","protocol":4}}"#
    guard case let .response(id, ok, payload, code, message) = BVWire.parse(Data(json.utf8)) else {
      return XCTFail("ожидался response")
    }
    XCTAssertEqual(id, "bv-1")
    XCTAssertTrue(ok)
    XCTAssertEqual(payload["type"] as? String, "hello-ok")
    XCTAssertEqual(payload["protocol"] as? Int, 4)
    XCTAssertNil(code)
    XCTAssertNil(message)
  }

  func testParseErrorResponse() {
    let json = #"{"type":"res","id":"bv-2","ok":false,"error":{"code":"BAD_AUTH","message":"неверный пароль","retryable":false}}"#
    guard case let .response(id, ok, _, code, message) = BVWire.parse(Data(json.utf8)) else {
      return XCTFail("ожидался response")
    }
    XCTAssertEqual(id, "bv-2")
    XCTAssertFalse(ok)
    XCTAssertEqual(code, "BAD_AUTH")
    XCTAssertEqual(message, "неверный пароль")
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
    // minProtocol/maxProtocol=4, client{id,version,platform,mode}, role, scopes, auth.
    // client.id/client.mode — закрытые перечисления шлюза (client-info.ts:
    // GATEWAY_CLIENT_IDS = webchat-ui, openclaw-control-ui, openclaw-browser-copilot,
    // openclaw-tui, webchat, cli, gateway-client, openclaw-macos, openclaw-linux,
    // openclaw-ios, openclaw-watchos, openclaw-android, node-host, openclaw-worker,
    // test, fingerprint, openclaw-probe; GATEWAY_CLIENT_MODES = webchat, cli, ui,
    // backend, node, worker, probe, test). Произвольные значения живой шлюз
    // отвергает INVALID_REQUEST (проверено gateway-handshake-test 12.12.2026).
    let params: [String: Any] = [
      "minProtocol": 4,
      "maxProtocol": 4,
      "client": ["id": "openclaw-ios", "version": "0.1.0", "platform": "ios", "mode": "ui"],
      "role": "operator",
      "scopes": ["operator.read", "operator.write"],
      "auth": ["password": "secret"],
    ]
    let data = try XCTUnwrap(BVWire.encodeRequest(id: "bv-9", method: "connect", params: params))
    let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    XCTAssertEqual(obj["method"] as? String, "connect")
    let p = try XCTUnwrap(obj["params"] as? [String: Any])
    XCTAssertEqual(p["minProtocol"] as? Int, 4)
    XCTAssertEqual(p["maxProtocol"] as? Int, 4)
    XCTAssertEqual(p["role"] as? String, "operator")
    XCTAssertEqual((p["client"] as? [String: Any])?["platform"] as? String, "ios")
    XCTAssertEqual((p["auth"] as? [String: Any])?["password"] as? String, "secret")
    XCTAssertEqual((p["scopes"] as? [String])?.sorted(), ["operator.read", "operator.write"])
  }
}
