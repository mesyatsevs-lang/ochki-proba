// BVLiveLink.swift — доставка кадров в активную голосовую сессию Бро.
// Путь повторяет bro-live.ts (03-vps/bro-talk), поля не выдуманы:
//   шлюз talk.client.create {sessionKey, capabilities:[voice-transcript,
//     voice-selection, camera-frame]} → дескриптор {transport:"provider-websocket",
//     protocol:"google-live-bidi", websocketUrl, clientSecret, voiceSessionId,
//     initialMessage, model}
//   → прямое WebSocket к wss://generativelanguage.googleapis.com с
//     access_token=clientSecret → initialMessage при открытии → setupComplete
//   → кадры {realtimeInput:{video:{data, mimeType}}}, текст {realtimeInput:{text}},
//     ответы serverContent.modelTurn + turnComplete
//   → talk.client.close {sessionKey, voiceSessionId}.
// Одна ссылка = одна сессия: повторный start — ошибка alreadyRunning,
// параллельных голосовых потоков ссылка не создаёт.

import Foundation

public enum BVLiveLinkError: Error, LocalizedError, Equatable {
  case alreadyRunning
  case badDescriptor(field: String)
  case wrongTransport(String)
  case setupTimeout(ms: Int)
  case googleClosed(code: Int, reason: String)
  case askTimeout(ms: Int)
  case notReady

  public var errorDescription: String? {
    switch self {
    case .alreadyRunning: return "голосовая сессия уже открыта"
    case .badDescriptor(let field): return "шлюз вернул дескриптор без поля \(field)"
    case .wrongTransport(let t): return "неожиданный транспорт сессии: \(t)"
    case .setupTimeout(let ms): return "Google не подтвердил setup за \(ms) мс"
    case .googleClosed(let code, let reason): return "Google закрыл соединение (\(code)): \(reason)"
    case .askTimeout(let ms): return "ответ модели не пришёл за \(ms) мс"
    case .notReady: return "сессия не готова"
    }
  }
}

public final class BVLiveLink: @unchecked Sendable {

  private let gateway: BVGatewayClient
  public let sessionKey: String
  private let capabilities: [String]

  private let q = DispatchQueue(label: "brovision.livelink")
  private var google: URLSessionWebSocketTask?
  private var voiceSessionId: String?
  private var running = false
  private var setupDone = false
  private var setupCont: CheckedContinuation<Void, Error>?
  private var answerParts: [String] = []
  private var answerCont: CheckedContinuation<String, Error>?

  public init(gateway: BVGatewayClient, sessionKey: String, capabilities: [String] = [
    "voice-transcript", "voice-selection", "camera-frame",
  ]) {
    self.gateway = gateway
    self.sessionKey = sessionKey
    self.capabilities = capabilities
  }

  public var isActive: Bool { q.sync { running && setupDone } }

  // MARK: - Открытие сессии

  /// Возвращает имя модели голосовой сессии. При любой ошибке закрывает за собой всё.
  @discardableResult
  public func start(setupTimeoutMs: Int = 10_000) async throws -> String? {
    let already = q.sync { () -> Bool in
      if running { return true }
      running = true
      return false
    }
    if already { throw BVLiveLinkError.alreadyRunning }
    do {
      let model = try await openSession(setupTimeoutMs: setupTimeoutMs)
      return model
    } catch {
      await finish()
      throw error
    }
  }

  private func openSession(setupTimeoutMs: Int) async throws -> String? {
    let payload = try await gateway.request(
      method: "talk.client.create",
      params: ["sessionKey": sessionKey, "capabilities": capabilities] as [String: Any]
    )
    guard let d = payload as? [String: Any] else { throw BVLiveLinkError.badDescriptor(field: "payload") }
    guard let transport = d["transport"] as? String, transport == "provider-websocket" else {
      throw BVLiveLinkError.badDescriptor(field: "transport")
    }
    guard (d["protocol"] as? String) == "google-live-bidi" else {
      throw BVLiveLinkError.badDescriptor(field: "protocol")
    }
    guard let urlStr = d["websocketUrl"] as? String,
      let url = URL(string: urlStr),
      url.scheme?.lowercased() == "wss",
      url.host == "generativelanguage.googleapis.com"
    else {
      throw BVLiveLinkError.badDescriptor(field: "websocketUrl")
    }
    guard let clientSecret = d["clientSecret"] as? String, !clientSecret.isEmpty else {
      throw BVLiveLinkError.badDescriptor(field: "clientSecret")
    }
    guard let vsid = d["voiceSessionId"] as? String, !vsid.isEmpty else {
      throw BVLiveLinkError.badDescriptor(field: "voiceSessionId")
    }
    let model = d["model"] as? String
    q.sync { voiceSessionId = vsid }

    // access_token=clientSecret в query — как bro-live.ts
    guard var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
      throw BVLiveLinkError.badDescriptor(field: "websocketUrl")
    }
    var items = comps.queryItems ?? []
    items.append(URLQueryItem(name: "access_token", value: clientSecret))
    comps.queryItems = items
    guard let googleURL = comps.url else {
      throw BVLiveLinkError.badDescriptor(field: "websocketUrl")
    }

    let task = URLSession.shared.webSocketTask(with: googleURL)
    q.sync { google = task }
    task.resume()
    receiveLoop(task)

    // initialMessage при открытии (или {setup:{}})
    let initial: Any = d["initialMessage"] ?? ["setup": [String: Any]()]
    let initialData = try JSONSerialization.data(withJSONObject: initial)
    guard let initialText = String(data: initialData, encoding: .utf8) else {
      throw BVLiveLinkError.badDescriptor(field: "initialMessage")
    }
    try await task.send(.string(initialText))

    // ждём setupComplete — с тайм-аутом, снимающим continuation
    if q.sync(execute: { setupDone }) { return model }
    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
      let already = q.sync { () -> Bool in
        if setupDone { return true }
        setupCont = cont
        return false
      }
      if already {
        cont.resume()
        return
      }
      q.asyncAfter(deadline: .now() + .milliseconds(setupTimeoutMs)) { [weak self] in
        guard let self else { return }
        let waiting: CheckedContinuation<Void, Error>? = self.q.sync {
          guard let c = self.setupCont else { return nil }
          self.setupCont = nil
          return c
        }
        waiting?.resume(throwing: BVLiveLinkError.setupTimeout(ms: setupTimeoutMs))
      }
    }
    return model
  }

  // MARK: - Отправка

  private func googleTask() throws -> URLSessionWebSocketTask {
    guard let task = q.sync(execute: { google }), q.sync(execute: { running && setupDone }) else {
      throw BVLiveLinkError.notReady
    }
    return task
  }

  private func sendJSON(_ frame: [String: Any]) async throws {
    let task = try googleTask()
    let data = try JSONSerialization.data(withJSONObject: frame)
    guard let text = String(data: data, encoding: .utf8) else {
      throw BVLiveLinkError.notReady
    }
    try await task.send(.string(text))
  }

  /// Кадр в активную сессию: {realtimeInput:{video:{data, mimeType}}}.
  public func sendFrame(jpeg: Data) async throws {
    try await sendJSON([
      "realtimeInput": [
        "video": [
          "data": jpeg.base64EncodedString(),
          "mimeType": "image/jpeg",
        ] as [String: Any],
      ] as [String: Any]
    ])
  }

  /// Текст (маркер кадра или вопрос) в активную сессию: {realtimeInput:{text}}.
  public func sendText(_ text: String) async throws {
    try await sendJSON(["realtimeInput": ["text": text] as [String: Any]])
  }

  /// Вопрос и сбор ответа до turnComplete. Одновременно — один вопрос.
  public func ask(_ question: String, timeoutMs: Int = 20_000) async throws -> String {
    try await sendText(question)
    return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<String, Error>) in
      // второй ask поверх первого не поддерживаем
      let occupied = q.sync { () -> Bool in
        if answerCont != nil { return true }
        answerParts.removeAll()
        answerCont = cont
        return false
      }
      if occupied {
        cont.resume(throwing: BVLiveLinkError.notReady)
        return
      }
      q.asyncAfter(deadline: .now() + .milliseconds(timeoutMs)) { [weak self] in
        guard let self else { return }
        let waiting: CheckedContinuation<String, Error>? = self.q.sync {
          guard let c = self.answerCont else { return nil }
          self.answerCont = nil
          return c
        }
        waiting?.resume(throwing: BVLiveLinkError.askTimeout(ms: timeoutMs))
      }
    }
  }

  // MARK: - Приём от Google

  private func receiveLoop(_ task: URLSessionWebSocketTask) {
    task.receive { [weak self, weak task] result in
      guard let self, let task, task === self.google else { return }
      switch result {
      case .success(let message):
        self.handleGoogle(message)
        self.receiveLoop(task)
      case .failure(let error):
        self.handleGoogleClose(error)
      }
    }
  }

  private func handleGoogle(_ message: URLSessionWebSocketTask.Message) {
    let text: String
    switch message {
    case .string(let s): text = s
    case .data(let d): text = String(data: d, encoding: .utf8) ?? ""
    @unknown default: return
    }
    guard let data = text.data(using: .utf8),
      let obj = try? JSONSerialization.jsonObject(with: data),
      let dict = obj as? [String: Any]
    else { return }

    if dict["setupComplete"] != nil {
      let cont: CheckedContinuation<Void, Error>? = q.sync {
        setupDone = true
        defer { setupCont = nil }
        return setupCont
      }
      cont?.resume()
      return
    }
    guard let serverContent = dict["serverContent"] as? [String: Any] else { return }
    if let turn = serverContent["modelTurn"] as? [String: Any],
      let parts = turn["parts"] as? [[String: Any]]
    {
      let texts = parts.compactMap { $0["text"] as? String }
      if !texts.isEmpty {
        q.sync { answerParts.append(contentsOf: texts) }
      }
    }
    if (serverContent["turnComplete"] as? Bool) == true {
      q.sync {
        guard answerCont != nil else {
          answerParts.removeAll()
          return
        }
        let answer = answerParts.joined()
        answerParts.removeAll()
        let cont = answerCont
        answerCont = nil
        cont?.resume(returning: answer)
      }
    }
    // toolCall / goAway и прочие события визуального ответа не требуют
  }

  private func handleGoogleClose(_ error: Error) {
    let code = (error as? URLError)?.code.rawValue ?? -1
    let reason = error.localizedDescription
    q.sync {
      running = false
      google = nil
    }
    let setupC: CheckedContinuation<Void, Error>? = q.sync {
      defer { setupCont = nil }
      return setupCont
    }
    setupC?.resume(throwing: BVLiveLinkError.googleClosed(code: code, reason: reason))
    let answerC: CheckedContinuation<String, Error>? = q.sync {
      defer { answerCont = nil }
      return answerCont
    }
    answerC?.resume(throwing: BVLiveLinkError.googleClosed(code: code, reason: reason))
  }

  // MARK: - Закрытие

  public func finish() async {
    q.sync {
      running = false
      setupDone = false
    }
    google?.cancel(with: .goingAway, reason: nil)
    q.sync { google = nil }
    let vsid: String? = q.sync {
      defer { voiceSessionId = nil }
      return voiceSessionId
    }
    // ожидающих продолжений не оставляем
    let setupC: CheckedContinuation<Void, Error>? = q.sync {
      defer { setupCont = nil }
      return setupCont
    }
    setupC?.resume(throwing: BVLiveLinkError.notReady)
    let answerC: CheckedContinuation<String, Error>? = q.sync {
      defer { answerCont = nil }
      return answerCont
    }
    answerC?.resume(throwing: BVLiveLinkError.notReady)
    if let vsid {
      _ = try? await gateway.request(
        method: "talk.client.close",
        params: ["sessionKey": sessionKey, "voiceSessionId": vsid] as [String: Any]
      )
    }
  }
}
