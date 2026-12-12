// BVWire.swift — конверт Gateway WS protocol v4. Формат снят с исходников openclaw
// (packages/gateway-protocol/src/schema/frames.ts), а не выдуман:
//   request  {type:"req", id, method, params?}
//   response {type:"res", id, ok, payload? | error:{code, message, retryable?, retryAfterMs?}}
//   event    {type:"event", event, payload?, seq?, stateVersion?}
// Чистые функции без сети — тестируются в CI напрямую (GatewayEnvelopeTests).

import Foundation

public enum BVWire {

  public enum Parsed {
    case challenge(nonce: String)
    case response(id: String, ok: Bool, payload: [String: Any], errorCode: String?, errorMessage: String?)
    case event(name: String, payload: [String: Any])
    case other(type: String?)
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
        return .challenge(nonce: nonce)
      }
      return .event(name: name, payload: payload)
    case "res":
      let id = dict["id"] as? String ?? ""
      let ok = dict["ok"] as? Bool ?? false
      let payload = dict["payload"] as? [String: Any] ?? [:]
      var code: String?
      var message: String?
      if let err = dict["error"] as? [String: Any] {
        code = err["code"] as? String
        message = err["message"] as? String
      }
      return .response(id: id, ok: ok, payload: payload, errorCode: code, errorMessage: message)
    default:
      return .other(type: type)
    }
  }
}
