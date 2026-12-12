// BVGateway.swift — клиент Gateway WS protocol v4 для Swift.
// Конверт — BVWire (снят с frames.ts); здесь соединение и диспетчеризация:
//   сервер → event connect.challenge {nonce, ts}
//   клиент → req connect (ConnectParamsSchema: minProtocol/maxProtocol, client,
//             role, scopes, auth{password, deviceToken?}, device{id, publicKey,
//             signature, signedAt, nonce}) → res payload {type:"hello-ok",
//             grantedScopes, deviceToken, ...}
//   дальше любые методы шлюза — req/res по id, события — наружу через onEvent.
//
// Почему нужен блок device: шлюз чистит scopes до пустого при password-входе
// без идентичности устройства (shouldClearUnboundScopesForMissingDeviceIdentity;
// на практике: hello-ok + grantedScopes=[] → talk.client.create FORBIDDEN
// missing scope: operator.talk, id=bv-2, 12.12). Штатный путь — подпись
// challenge ключом устройства (payload v3, BVDeviceIdentity) и одобрение
// устройства на шлюзе; обход защиты не используется.
//
// Удалённый клиент (телефон по Tailscale — не loopback) получает на connect
// ошибку PAIRING_REQUIRED с details.requestId; после `openclaw devices
// approve` шлюз закрывает сокет — приложение переподключается и получает
// hello-ok с правами. Доказано живым прогоном device-auth-test.mjs 13.12
// (loopback: hello-ok grantedScopes=["operator.talk"], deviceToken выдан,
// реконнект по токену — тоже hello-ok).

import Foundation
import CryptoKit

public struct BVGatewayConfig: Sendable, Equatable {
  public var url: URL
  public var password: String
  // client.id и client.mode — закрытые перечисления шлюза (client-info.ts:
  // GATEWAY_CLIENT_IDS / GATEWAY_CLIENT_MODES), произвольное значение отвергается.
  public var clientId: String = "openclaw-ios"
  public var clientMode: String = "ui"
  public var version: String = "0.1.0"
  public var platform: String = "ios"
  // platform/deviceFamily валидируются (message-handler-*.mjs): для openclaw-ios
  // — ios|ipados и iphone|ipad|ios; после спаривания прибиты к устройству.
  // deviceFamily обязателен и в клиентском блоке connect: сервер по нему
  // восстанавливает payload v3 для проверки подписи.
  public var deviceFamily: String = "iphone"
  /// Минимальный набор прав: operator.talk один открывает talk.client.*.
  public var scopes: [String] = ["operator.talk"]

  public init(url: URL, password: String) {
    self.url = url
    self.password = password
  }
}

public enum BVGatewayError: Error, LocalizedError, Equatable {
  case badURL
  case challengeTimeout(ms: Int)
  case challengeWithoutNonce
  case connectRefused(code: String, message: String)
  /// Шлюз ждёт одобрения устройства (удалённый клиент). requestId — чем
  /// одобрять на шлюзе (openclaw devices approve <requestId>).
  case pairingRequired(requestId: String?)
  /// hello-ok пришёл, но права не выданы — голос на таком соединении невозможен.
  case scopesNotGranted(requested: [String], granted: [String])
  case requestFailed(method: String, code: String, message: String)
  case socketClosed(code: Int, reason: String)
  case notConnected

  public var errorDescription: String? {
    switch self {
    case .badURL: return "неверный адрес шлюза"
    case .challengeTimeout(let ms): return "шлюз не прислал challenge за \(ms) мс"
    case .challengeWithoutNonce: return "challenge без nonce"
    case .connectRefused(let code, let message): return "шлюз отказал: \(code) — \(message)"
    case .pairingRequired(let requestId):
      return "устройство ждёт одобрения на шлюзе\(requestId.map { " (запрос \($0)" } ?? "")"
    case .scopesNotGranted(let requested, let granted):
      return "шлюз не выдал права \(requested.joined(separator: ", ")); выдано: \(granted.isEmpty ? "ничего" : granted.joined(separator: ", "))"
    case .requestFailed(let method, let code, let message): return "\(method): \(code) — \(message)"
    case .socketClosed(let code, let reason): return "соединение закрыто (\(code)): \(reason)"
    case .notConnected: return "нет соединения с шлюзом"
    }
  }
}

public final class BVGatewayClient: @unchecked Sendable {

  public typealias JSON = Any

  private let config: BVGatewayConfig
  /// Идентичность устройства (Ed25519 + Keychain). nil — вход паролем без
  /// устройства: шлюз честно выдаст пустые права (используется только тестами
  /// контракта; приложение всегда передаёт хранилище).
  private let identity: BVDeviceIdentityStore?
  private let session: URLSession
  private var task: URLSessionWebSocketTask?
  private let q = DispatchQueue(label: "brovision.gateway")
  private var nextId = 1

  /// Ответ шлюза в Sendable-обёртке: payload — это Any, а resume(returning:)
  /// в Swift 6 передаёт значение через границу изоляции (sending) и для
  /// параметра region-isolation расходимость не доказывает — CI-сборка 5
  /// поймала именно это («sending 'value' risks causing data races»).
  private struct JSONBox: @unchecked Sendable { let value: JSON }

  private var pending: [String: CheckedContinuation<JSONBox, Error>] = [:]
  private var challengeCont: CheckedContinuation<[String: Any], Error>?
  private var bufferedChallenge: [String: Any]?
  private var closedByUs = false
  public private(set) var hello: [String: Any]?
  /// Права, реально выданные шлюзом в последнем hello-ok.
  public private(set) var grantedScopes: [String] = []

  /// Шлюз выдал/продлил deviceToken — вызывающий сохраняет его в Keychain.
  public var onDeviceToken: (@Sendable (String) -> Void)?
  public var onEvent: (@Sendable (_ event: String, _ payload: JSON) -> Void)?
  public var onClose: (@Sendable (_ code: Int, _ reason: String) -> Void)?

  public init(config: BVGatewayConfig, session: URLSession = .shared,
              identity: BVDeviceIdentityStore? = nil) {
    self.config = config
    self.session = session
    self.identity = identity
  }

  // MARK: - Подключение

  public func connect(timeoutMs: Int = 10_000) async throws -> [String: Any] {
    let scheme = config.url.scheme?.lowercased() ?? ""
    guard ["ws", "wss"].contains(scheme), config.url.host != nil else {
      throw BVGatewayError.badURL
    }
    let task = session.webSocketTask(with: config.url)
    q.sync {
      self.task = task
      closedByUs = false
    }
    task.resume()
    receiveLoop(task)

    // 1) ждём event connect.challenge — с буфером на случай гонки «challenge раньше continuation»
    //    и тайм-аутом, снимающим именно continuation (никаких утечек при выигрыше тайм-аута)
    let challenge: [String: Any] = try await withCheckedThrowingContinuation {
      (cont: CheckedContinuation<[String: Any], Error>) in
      let gotBuffered = q.sync { () -> Bool in
        if let buffered = bufferedChallenge {
          bufferedChallenge = nil
          cont.resume(returning: buffered)
          return true
        }
        challengeCont = cont
        return false
      }
      guard !gotBuffered else { return }
      q.asyncAfter(deadline: .now() + .milliseconds(timeoutMs)) { [weak self] in
        guard let self else { return }
        let waiting: CheckedContinuation<[String: Any], Error>? = self.q.sync {
          guard let c = self.challengeCont else { return nil }
          self.challengeCont = nil
          return c
        }
        waiting?.resume(throwing: BVGatewayError.challengeTimeout(ms: timeoutMs))
      }
    }
    guard let nonce = challenge["nonce"] as? String, !nonce.isEmpty else {
      throw BVGatewayError.challengeWithoutNonce
    }
    // Подпись обязана стоять на времени сервера (skew ±120 с). ts отсутствует
    // только у древнего шлюза — тогда лучший доступный вариант: локальные часы.
    let ts = (challenge["ts"] as? Int).flatMap { $0 > 0 ? $0 : nil }
      ?? Int(Date().timeIntervalSince1970 * 1000)

    // 2) req connect — параметры по ConnectParamsSchema (frames.ts)
    var auth: [String: Any] = ["password": config.password]
    var connectParams: [String: Any] = [
      "minProtocol": 4,
      "maxProtocol": 4,
      "client": [
        "id": config.clientId,
        "version": config.version,
        "platform": config.platform,
        "deviceFamily": config.deviceFamily,
        "mode": config.clientMode,
      ],
      "role": "operator",
      "scopes": config.scopes,
    ]

    // Идентичность устройства: payload v3 (BVDeviceIdentity) подписывается
    // закрытым ключом; при наличии выданного токена — едем по токену.
    if let identity {
      let (key, stored) = try identity.loadOrCreate()
      let material = BVDeviceIdentityStore.material(of: key, token: stored.deviceToken)
      if let token = material.deviceToken {
        auth["deviceToken"] = token
      }
      let payload = BVDeviceAuthPayload.v3(
        deviceId: material.deviceId,
        clientId: config.clientId,
        clientMode: config.clientMode,
        role: "operator",
        scopes: config.scopes,
        signedAtMs: ts,
        token: material.deviceToken,
        nonce: nonce,
        platform: config.platform,
        deviceFamily: config.deviceFamily)
      connectParams["auth"] = auth
      connectParams["device"] = [
        "id": material.deviceId,
        "publicKey": material.publicKeyBase64URL,
        "signature": BVDeviceIdentityStore.sign(payload: payload, with: key),
        "signedAt": ts,
        "nonce": nonce,
      ]
    } else {
      connectParams["auth"] = auth
    }

    let helloValue = try await request(method: "connect", params: connectParams)
    guard let helloDict = helloValue as? [String: Any],
      (helloDict["type"] as? String) == "hello-ok"
    else {
      throw BVGatewayError.connectRefused(code: "NO_HELLO", message: "ответ не hello-ok")
    }

    // hello-ok ≠ права: проверяем фактически выданные scopes. Пусто — значит
    // шлюз чистит права (нет устройства) и голос не заработает; это ошибка,
    // а не «подключено».
    let granted = (helloDict["grantedScopes"] as? [String]) ?? []
    let missing = config.scopes.filter { !granted.contains($0) }
    guard missing.isEmpty else {
      throw BVGatewayError.scopesNotGranted(requested: config.scopes, granted: granted)
    }
    if let token = helloDict["deviceToken"] as? String, !token.isEmpty {
      onDeviceToken?(token)
    }
    q.sync {
      self.hello = helloDict
      self.grantedScopes = granted
    }
    return helloDict
  }

  // MARK: - Запросы

  @discardableResult
  public func request(method: String, params: Any?, timeoutMs: Int = 15_000) async throws -> JSON {
    let id = q.sync { () -> String in
      let value = "bv-\(nextId)"
      nextId += 1
      return value
    }
    guard let data = BVWire.encodeRequest(id: id, method: method, params: params),
      let text = String(data: data, encoding: .utf8)
    else {
      throw BVGatewayError.requestFailed(method: method, code: "ENCODE", message: "запрос не сериализуется")
    }
    if task == nil {
      throw BVGatewayError.notConnected
    }

    let box: JSONBox = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<JSONBox, Error>) in
      let registered = q.sync { () -> Bool in
        guard !closedByUs else { return false }
        pending[id] = cont
        return true
      }
      guard registered else {
        cont.resume(throwing: BVGatewayError.notConnected)
        return
      }
      task?.send(.string(text)) { [weak self] error in
        if let error {
          self?.resolve(id: id, with: .failure(error))
        }
      }
      q.asyncAfter(deadline: .now() + .milliseconds(timeoutMs)) { [weak self] in
        self?.resolve(
          id: id,
          with: .failure(BVGatewayError.requestFailed(method: method, code: "TIMEOUT", message: "нет ответа"))
        )
      }
    }
    return box.value
  }

  private func resolve(id: String, with result: Result<JSONBox, Error>) {
    let cont: CheckedContinuation<JSONBox, Error>? = q.sync {
      defer { pending[id] = nil }
      return pending[id]
    }
    switch result {
    case .success(let box): cont?.resume(returning: box)
    case .failure(let error): cont?.resume(throwing: error)
    }
  }

  public func close() {
    q.sync { closedByUs = true }
    task?.cancel(with: .normalClosure, reason: nil)
  }

  // MARK: - Приём

  private func receiveLoop(_ task: URLSessionWebSocketTask) {
    task.receive { [weak self, weak task] result in
      guard let self, let task, task === self.task else { return }
      switch result {
      case .success(let message):
        self.handle(message: message)
        self.receiveLoop(task)
      case .failure(let error):
        let code = (error as? URLError)?.code.rawValue ?? -1
        self.handleClose(code: code, reason: error.localizedDescription)
      }
    }
  }

  private func handle(message: URLSessionWebSocketTask.Message) {
    let text: String
    switch message {
    case .string(let s): text = s
    case .data(let d): text = String(data: d, encoding: .utf8) ?? ""
    @unknown default: return
    }
    guard let data = text.data(using: .utf8), let parsed = BVWire.parse(data) else { return }
    switch parsed {
    case .challenge(let nonce, let ts):
      let dict: [String: Any] = ["nonce": nonce, "ts": ts]
      let cont: CheckedContinuation<[String: Any], Error>? = q.sync {
        if let cont = challengeCont {
          challengeCont = nil
          return cont
        }
        bufferedChallenge = dict
        return nil
      }
      cont?.resume(returning: dict)
    case .event(let name, let payload):
      onEvent?(name, payload)
    case .response(let id, let ok, let payload, let code, let message, let details):
      if ok {
        resolve(id: id, with: .success(JSONBox(value: payload)))
      } else if code == "PAIRING_REQUIRED" || details?.code == "PAIRING_REQUIRED" {
        resolve(id: id, with: .failure(BVGatewayError.pairingRequired(requestId: details?.requestId)))
      } else {
        resolve(
          id: id,
          with: .failure(BVGatewayError.requestFailed(method: id, code: code ?? "ERROR", message: message ?? ""))
        )
      }
    case .other:
      break
    }
  }

  private func handleClose(code: Int, reason: String) {
    let wasByUs = q.sync { closedByUs }
    let ids = q.sync { Array(pending.keys) }
    for id in ids {
      resolve(id: id, with: .failure(BVGatewayError.socketClosed(code: code, reason: reason)))
    }
    let cont: CheckedContinuation<[String: Any], Error>? = q.sync {
      defer { challengeCont = nil }
      return challengeCont
    }
    cont?.resume(throwing: BVGatewayError.socketClosed(code: code, reason: reason))
    if !wasByUs {
      onClose?(code, reason)
    }
  }
}
