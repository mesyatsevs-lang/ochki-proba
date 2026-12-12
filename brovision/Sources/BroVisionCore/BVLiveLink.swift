// BVLiveLink.swift — доставка кадров в активную голосовую сессию Бро.
// Путь повторяет bro-live.ts (03-vps/bro-talk), поля не выдуманы:
//   шлюз talk.client.create {sessionKey, capabilities:[voice-transcript,
//     voice-selection, camera-frame]} → дескриптор {transport:"provider-websocket",
//     protocol:"google-live-bidi", websocketUrl, clientSecret, voiceSessionId,
//     initialMessage, model}
//   → прямое WebSocket к wss://generativelanguage.googleapis.com с
//     access_token=clientSecret → initialMessage при открытии → setupComplete
//   → кадры {realtimeInput:{video:{data, mimeType}}}, текст {realtimeInput:{text}},
//     аудио {realtimeInput:{audio:{data, mimeType:"audio/pcm;rate=16000"}}},
//     ответы serverContent.modelTurn (текст + inlineData-звук), транскрипты
//     inputTranscription/outputTranscription, interrupted, toolCall →
//     обязательный toolResponse (иначе ход виснет — bro-live.ts)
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
  case interrupted
  case notReady

  public var errorDescription: String? {
    switch self {
    case .alreadyRunning: return "голосовая сессия уже открыта"
    case .badDescriptor(let field): return "шлюз вернул дескриптор без поля \(field)"
    case .wrongTransport(let t): return "неожиданный транспорт сессии: \(t)"
    case .setupTimeout(let ms): return "Google не подтвердил setup за \(ms) мс"
    case .googleClosed(let code, let reason): return "Google закрыл соединение (\(code)): \(reason)"
    case .askTimeout(let ms): return "ответ модели не пришёл за \(ms) мс"
    case .interrupted: return "реплика прервана"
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
  /// Сколько кадров реально ушло в сессию — честный ответ на describe_view.
  private var framesSent = 0

  public init(gateway: BVGatewayClient, sessionKey: String, capabilities: [String] = [
    "voice-transcript", "voice-selection", "camera-frame",
  ]) {
    self.gateway = gateway
    self.sessionKey = sessionKey
    self.capabilities = capabilities
  }

  public var isActive: Bool { q.sync { running && setupDone } }
  /// Сколько кадров ушло в сессию (для панели и describe_view).
  public var framesSentCount: Int { q.sync { framesSent } }

  // MARK: - Колбэки голосового потока

  /// Порция звука ответа модели: base64 PCM16 24 кГц моно → в плеер.
  public var onAudio: (@Sendable (String) -> Void)?
  /// Транскрипт реплики: (от человека = true, текст).
  public var onTranscript: (@Sendable (Bool, String) -> Void)?
  /// Модель прервана (человек заговорил поверх) — снять воспроизведение.
  public var onInterrupted: (@Sendable () -> Void)?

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
    q.sync { framesSent += 1 }
  }

  /// Порция микрофона (base64 PCM16 16 кГц моно, ~100 мс):
  /// {realtimeInput:{audio:{data, mimeType:"audio/pcm;rate=16000"}}}.
  public func sendAudioChunk(base64: String) async throws {
    try await sendJSON([
      "realtimeInput": [
        "audio": [
          "data": base64,
          "mimeType": "audio/pcm;rate=16000",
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
    if let toolCall = dict["toolCall"] as? [String: Any],
      let calls = toolCall["functionCalls"] as? [[String: Any]]
    {
      respondTools(calls)
      return
    }

    guard let serverContent = dict["serverContent"] as? [String: Any] else { return }

    // Прерывание: человек заговорил поверх — модель сбрасывает ход.
    if (serverContent["interrupted"] as? Bool) == true {
      onInterrupted?()
      let cont: CheckedContinuation<String, Error>? = q.sync {
        answerParts.removeAll()
        defer { answerCont = nil }
        return answerCont
      }
      cont?.resume(throwing: BVLiveLinkError.interrupted)
      return
    }

    // Транскрипты — что слышит модель и что она говорит.
    if let inTr = serverContent["inputTranscription"] as? [String: Any],
      let text = inTr["text"] as? String, !text.isEmpty
    {
      onTranscript?(true, text)
    }
    if let outTr = serverContent["outputTranscription"] as? [String: Any],
      let text = outTr["text"] as? String, !text.isEmpty
    {
      onTranscript?(false, text)
    }

    if let turn = serverContent["modelTurn"] as? [String: Any],
      let parts = turn["parts"] as? [[String: Any]]
    {
      for part in parts {
        if let text = part["text"] as? String, !text.isEmpty {
          q.sync { answerParts.append(text) }
        }
        if let inline = part["inlineData"] as? [String: Any],
          let data = inline["data"] as? String, !data.isEmpty,
          let mime = inline["mimeType"] as? String, mime.contains("audio/pcm")
        {
          onAudio?(data)
        }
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
    // goAway и прочие события визуального ответа не требуют действий
  }

  /// toolCall обязан получить toolResponse по каждому вызову, иначе ход
  /// модели виснет (bro-live.ts). Проба очков: describe_view отвечает честно
  /// по счётчику кадров, всё остальное (включая поручения агенту) — честный
  /// отказ: это проба голоса и зрения, а не рабочий ассистент.
  private func respondTools(_ calls: [[String: Any]]) {
    let responses: [[String: Any]] = calls.map { call in
      let id = call["id"] as? String ?? ""
      let name = call["name"] as? String ?? ""
      var response: [String: Any]
      if name == "describe_view" {
        response = ["ok": true, "cameraStreamActive": q.sync { framesSent } > 0]
      } else {
        response = ["error": "поручения недоступны в пробе очков"]
      }
      return [
        "id": id,
        "name": name,
        "response": response,
      ] as [String: Any]
    }
    let frame: [String: Any] = ["toolResponse": ["functionResponses": responses]]
    Task { [weak self] in
      try? await self?.sendJSON(frame)
    }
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
      framesSent = 0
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
