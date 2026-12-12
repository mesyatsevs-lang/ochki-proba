// BVGateway.swift — клиент Gateway WS protocol v4 для Swift.
// Конверт — BVWire (снят с frames.ts); здесь только соединение и диспетчеризация:
//   сервер → event connect.challenge {nonce, ts}
//   клиент → req connect (ConnectParamsSchema: minProtocol/maxProtocol, client,
//             role, scopes, auth{password}) → res payload {type:"hello-ok", ...}
//   дальше любые методы шлюза — req/res по id, события — наружу через onEvent.
// Парольная авторизация не требует подписи устройства (gateway.auth.mode=password);
// отказ шлюза остаётся честной ошибкой, ничем не подменяется.

import Foundation

public struct BVGatewayConfig: Sendable, Equatable {
  public var url: URL
  public var password: String
  // client.id и client.mode — закрытые перечни шлюза (client-info.ts:
  // GATEWAY_CLIENT_IDS / GATEWAY_CLIENT_MODES), произвольное значение отвергается.
  public var clientId: String = "openclaw-ios"
  public var clientMode: String = "ui"
  public var version: String = "0.1.0"
  public var platform: String = "ios"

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
  case requestFailed(method: String, code: String, message: String)
  case socketClosed(code: Int, reason: String)
  case notConnected

  public var errorDescription: String? {
    switch self {
    case .badURL: return "неверный адрес шлюза"
    case .challengeTimeout(let ms): return "шлюз не прислал challenge за \(ms) мс"
    case .challengeWithoutNonce: return "challenge без nonce"
    case .connectRefused(let code, let message): return "шлюз отказал: \(code) — \(message)"
    case .requestFailed(let method, let code, let message): return "\(method): \(code) — \(message)"
    case .socketClosed(let code, let reason): return "соединение закрыто (\(code)): \(reason)"
    case .notConnected: return "нет соединения с шлюзом"
    }
  }
}

public final class BVGatewayClient: @unchecked Sendable {

  public typealias JSON = Any

  private let config: BVGatewayConfig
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
  public var onEvent: (@Sendable (_ event: String, _ payload: JSON) -> Void)?
  public var onClose: (@Sendable (_ code: Int, _ reason: String) -> Void)?

  public init(config: BVGatewayConfig, session: URLSession = .shared) {
    self.config = config
    self.session = session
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

    // 2) req connect — параметры по ConnectParamsSchema (frames.ts)
    let connectParams: [String: Any] = [
      "minProtocol": 4,
      "maxProtocol": 4,
      "client": [
        "id": config.clientId,
        "version": config.version,
        "platform": config.platform,
        "mode": config.clientMode,
      ],
      "role": "operator",
      "scopes": ["operator.read", "operator.write"],
      "auth": ["password": config.password],
    ]
    let helloValue = try await request(method: "connect", params: connectParams)
    guard let helloDict = helloValue as? [String: Any],
      (helloDict["type"] as? String) == "hello-ok"
    else {
      throw BVGatewayError.connectRefused(code: "NO_HELLO", message: "ответ не hello-ok")
    }
    q.sync { self.hello = helloDict }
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
    case .challenge(let payload):
      let payloadDict = payloadNonce(payload)
      let cont: CheckedContinuation<[String: Any], Error>? = q.sync {
        if let cont = challengeCont {
          challengeCont = nil
          return cont
        }
        bufferedChallenge = payloadDict
        return nil
      }
      cont?.resume(returning: payloadDict)
    case .event(let name, let payload):
      onEvent?(name, payload)
    case .response(let id, let ok, let payload, let code, let message):
      if ok {
        resolve(id: id, with: .success(JSONBox(value: payload)))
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

  private func payloadNonce(_ nonce: String) -> [String: Any] {
    // challenge распарсен в BVWire только до nonce; остальной payload не нужен
    ["nonce": nonce]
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
