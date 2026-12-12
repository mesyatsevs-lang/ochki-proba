// BVWire.swift — конверт Gateway WS protocol v4. Формат снят с исходников openclaw
// (packages/gateway-protocol/src/schema/frames.ts), а не выдуман:
//   request  {type:"req", id, method, params?}
//   response {type:"res", id, ok, payload? | error:{code, message, retryable?, retryAfterMs?, details?}}
//   event    {type:"event", event, payload?, seq?, stateVersion?}
// challenge хранит ts: подпись устройства (device.signedAt) обязана стоять на
// времени сервера (connect-device-proof.ts, DEVICE_SIGNATURE_SKEW_MS = 120 000).
// В ошибке ответа сохраняется details: код PAIRING_REQUIRED несёт requestId,
// по которому на шлюзе одобряют устройство (openclaw devices approve).
// Чистые функции без сети — тестируются в CI напрямую (GatewayEnvelopeTests).

import Foundation

public struct BVResponseDetails: Equatable {
  public let code: String?
  public let requestId: String?
  public init(code: String?, requestId: String?) {
    self.code = code
    self.requestId = requestId
  }
}

public enum BVWire {

  public enum Parsed: Equatable {
    case challenge(nonce: String, ts: Int)
    case response(
      id: String, ok: Bool, payload: [String: Any],
      errorCode: String?, errorMessage: String?, details: BVResponseDetails?)
    case event(name: String, payload: [String: Any])
    case other(type: String?)

    public static func == (lhs: Parsed, rhs: Parsed) -> Bool {
      switch (lhs, rhs) {
      case let (.challenge(n1, t1), .challenge(n2, t2)): return n1 == n2 && t1 == t2
      case let (.event(n1, _), .event(n2, _)): return n1 == n2
      case let (.other(t1), .other(t2)): return t1 == t2
      default: return false
      }
    }
  }

  /// Кодирование запроса. nil = параметры не сериализуются (тест ловит).
  public static func encodeRequest(id: String, method: String, params: Any?) -> Data? {
    guard !id.isEmpty, !method.isEmpty else { return nil }
    var frame: [String: Any] = ["type": "req", "id": id, "method": method]
    if let params { frame["params"] = params }
    return try? JSONSerialization.data(withJSONObject: frame)
  }

  /// Разбор кадра с сервера. nil = не JSON / нет поля type.
  public static func parse(_ data: Data) -> Parsed? {
    guard let obj = try? JSONSerialization.jsonObject(with: data),
      let dict = obj as? [String: Any],
      let type = dict["type"] as? String
    else { return nil }
    switch type {
    case "event":
      let name = dict["event"] as? String ?? ""
      let payload = dict["payload"] as? [String: Any] ?? [:]
      if name == "connect.challenge" {
        let nonce = payload["nonce"] as? String ?? ""
        // ts приходит числом (мс, время сервера); строки не принимаем — подпись
        // устройства должна стоять на числе, иначе шлюз отвергнет по skew.
        let ts = payload["ts"] as? Int ?? 0
        return .challenge(nonce: nonce, ts: ts)
      }
      return .event(name: name, payload: payload)
    case "res":
      let id = dict["id"] as? String ?? ""
      let ok = dict["ok"] as? Bool ?? false
      let payload = dict["payload"] as? [String: Any] ?? [:]
      var code: String?
      var message: String?
      var details: BVResponseDetails?
      if let err = dict["error"] as? [String: Any] {
        code = err["code"] as? String
        message = err["message"] as? String
        if let d = err["details"] as? [String: Any] {
          details = BVResponseDetails(
            code: d["code"] as? String,
            requestId: d["requestId"] as? String
          )
        }
      }
      return .response(
        id: id, ok: ok, payload: payload,
        errorCode: code, errorMessage: message, details: details)
    default:
      return .other(type: type)
    }
  }
}
