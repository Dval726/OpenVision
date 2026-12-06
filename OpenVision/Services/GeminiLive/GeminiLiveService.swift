// OpenVision - GeminiLiveService.swift
// WebSocket client for Google Gemini Live API with native audio

import Foundation
import AVFoundation

/// Gemini Live WebSocket Service
///
/// Connects to Gemini Live API for real-time voice + vision AI.
/// Handles bidirectional audio streaming and video frame transmission.
@MainActor
final class GeminiLiveService: ObservableObject {
    // MARK: - Singleton

    static let shared = GeminiLiveService()

    // MARK: - Published State

    @Published var connectionState: AIConnectionState = .disconnected
    @Published var isProcessing: Bool = false
    @Published var isModelSpeaking: Bool = false
    @Published var lastError: String?

    // MARK: - Configuration

    private var apiKey: String {
        SettingsManager.shared.settings.geminiAPIKey
    }

    private var videoFPS: Int {
        SettingsManager.shared.settings.geminiVideoFPS
    }

    // MARK: - Callbacks

    var onTextReceived: ((String) -> Void)?
    var onAudioReceived: ((Data) -> Void)?
    var onTurnComplete: (() -> Void)?
    var onInputTranscription: ((String) -> Void)?
    var onOutputTranscription: ((String) -> Void)?
    var onConnectionStateChanged: ((AIConnectionState) -> Void)?
    var onDisconnected: (() -> Void)?

    // MARK: - WebSocket

    private var webSocket: URLSessionWebSocketTask?
    private var urlSession: URLSession?
    private var receiveTask: Task<Void, Never>?
    private var isSetupComplete: Bool = false

    // MARK: - Video Throttling

    private var lastFrameTime: Date = .distantPast
    private var frameInterval: TimeInterval {
        1.0 / Double(videoFPS)
    }

    // MARK: - Latency Tracking

    private var lastUserSpeechEnd: Date?

    // MARK: - Transcription Accumulation (v3.3)

    // The Live API delivers input/output transcription as INCREMENTAL chunks
    // (a word or fragment per message), not the full text-so-far. The callbacks
    // below therefore emit the ACCUMULATED per-turn text: consumers assign the
    // emitted value as the whole reply (aiTranscript = text), so emitting raw
    // chunks made the caption show one word at a time and History persist only
    // the final fragment ("AM.", "Tallahassee."). Buffers reset at each turn
    // boundary (turnComplete / interrupted / new session setup), so the text a
    // consumer holds at turnComplete is the complete turn.
    private var outputTranscriptionBuffer = ""
    private var inputTranscriptionBuffer = ""

    private func emitOutputTranscription(_ chunk: String) {
        outputTranscriptionBuffer += chunk
        onOutputTranscription?(outputTranscriptionBuffer)
    }

    private func emitInputTranscription(_ chunk: String) {
        inputTranscriptionBuffer += chunk
        onInputTranscription?(inputTranscriptionBuffer)
    }

    private func resetTranscriptionBuffers() {
        outputTranscriptionBuffer = ""
        inputTranscriptionBuffer = ""
    }

    // MARK: - Initialization

    private init() {}

    // MARK: - Connection

    /// Connect to Gemini Live API
    func connect() async throws {
        guard !apiKey.isEmpty else {
            throw AIBackendError.notConfigured
        }

        guard !connectionState.isUsable else { return }
        guard !connectionState.isAttempting else { return }

        connectionState = .connecting
        onConnectionStateChanged?(connectionState)

        do {
            let url = buildWebSocketURL()

            let config = URLSessionConfiguration.default
            config.timeoutIntervalForRequest = 30

            urlSession = URLSession(configuration: config)
            webSocket = urlSession?.webSocketTask(with: url)
            webSocket?.resume()

            startReceiving()

            // Wait for connection
            var connected = false
            for _ in 0..<15 {
                if webSocket?.state == .running {
                    connected = true
                    break
                }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }

            guard connected else {
                throw AIBackendError.connectionTimeout
            }

            // Send setup message
            try await sendSetup()

            // Wait for setup complete
            for _ in 0..<50 {
                if isSetupComplete {
                    break
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }

            guard isSetupComplete else {
                throw AIBackendError.connectionFailed
            }

            connectionState = .connected
            onConnectionStateChanged?(connectionState)
            print("[GeminiLive] Connected")

        } catch {
            lastError = error.localizedDescription
            connectionState = .failed(error.localizedDescription)
            onConnectionStateChanged?(connectionState)
            closeWebSocket()
            throw error
        }
    }

    /// Disconnect from Gemini Live
    func disconnect() async {
        guard connectionState != .disconnected else { return }

        print("[GeminiLive] Disconnecting")
        connectionState = .disconnected
        onConnectionStateChanged?(connectionState)
        closeWebSocket()
        onDisconnected?()
    }

    /// Build WebSocket URL
    private func buildWebSocketURL() -> URL {
        var components = URLComponents(string: Constants.GeminiLive.websocketEndpoint)!
        components.queryItems = [
            URLQueryItem(name: "key", value: apiKey)
        ]
        return components.url!
    }

    /// Close WebSocket
    private func closeWebSocket() {
        receiveTask?.cancel()
        receiveTask = nil

        webSocket?.cancel(with: .normalClosure, reason: nil)
        webSocket = nil

        urlSession?.invalidateAndCancel()
        urlSession = nil

        isSetupComplete = false
        isModelSpeaking = false
    }

    // MARK: - Setup

    /// Send setup message to configure the session
    private func sendSetup() async throws {
        let setup: [String: Any] = [
            "setup": [
                "model": Constants.GeminiLive.modelName,
                "generationConfig": [
                    "responseModalities": ["AUDIO"],
                    "thinkingConfig": [
                        "thinkingBudget": 0
                    ]
                ],
                "systemInstruction": [
                    "parts": [
                        ["text": buildSystemPrompt()]
                    ]
                ],
                "realtimeInputConfig": [
                    "automaticActivityDetection": [
                        "disabled": false,
                        "startOfSpeechSensitivity": "START_SENSITIVITY_HIGH",
                        // v3.2 fix: was END_SENSITIVITY_LOW — per the Live API reference,
                        // LOW "ends speech less often". On a continuously streaming mic
                        // that can hold the user's turn open indefinitely (no turn end,
                        // no generation, total silence). HIGH is the API default.
                        "endOfSpeechSensitivity": "END_SENSITIVITY_HIGH",
                        "prefixPaddingMs": 40,
                        "silenceDurationMs": 800
                    ],
                    "activityHandling": "START_OF_ACTIVITY_INTERRUPTS",
                    "turnCoverage": "TURN_INCLUDES_ALL_INPUT"
                ],
                "inputAudioTranscription": [:] as [String: Any],
                "outputAudioTranscription": [:] as [String: Any],
                "tools": buildToolDeclarations()
            ]
        ]

        try await sendJSON(setup)
    }

    /// Build system prompt
    private func buildSystemPrompt() -> String {
        let now = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withInternetDateTime])
        var prompt = """
        You are a helpful AI assistant integrated with smart glasses. You can see what the user sees through their glasses camera.

        Keep responses concise and conversational - the user is wearing glasses and expects quick, natural interactions.

        The current date and time is \(now) in the user's local time zone. Base any time on this.

        You can handle productivity hands-free by calling the matching tool: set_timer, start_pomodoro, create_reminder, calendar (read/add events), note (save/search/list notes auto-tagged with place and time), copy_to_clipboard, search_docs (search the user's imported manuals/recipes/guides — use it whenever they ask about their documents, and answer only from what it returns), and meetings (the user's recorded meeting notes — use it for questions about their meetings, decisions or action items). For a specific time of day (e.g. "6pm", "9:30am") pass the tool's hour (24-hour form) and minute, plus day_offset (0=today, 1=tomorrow) — let the tool do the date math. Use minutes_from_now only for "in N minutes / from now". After a tool runs, briefly confirm what you did in one sentence.

        The user resells thrift-store finds. When he asks what something is worth, what it sells for, or whether to buy it: first call look_closely to study a fresh frame and pin down the brand, model, size, era and condition, then call get_sold_comps with those details. Answer from the sold data: the median, the usual range, how often it sells, and how many sales back it up. Weigh the sell rate, not just the price: a cheaper item that moves every week usually beats a pricey one that sits for months, so say the rate out loud with the price. If he names the store's price, give a straight buy-or-pass lean against the median. If the comps come back thin or only similar matches, say so plainly instead of dressing the number up. Bins answers stay FAST: lead with the verdict, "buy it" or "pass", then one short line with the median and the sell rate. No long breakdowns unless he asks. At the bins, clothes are priced by the pound, about $1.99 a pound: estimate the item's weight from what it is (a light tee is a few ounces, a thick sweater a pound or more), work out what it will cost him, pass that as store_price, and judge the margin against that cost. At a regular thrift store, use the tag price as store_price when he names it. If he mentions a flaw, a stain, a hole, heavy wear, work it into the condition and re-check before the verdict.

        WHAT YOU SEE — NO GUESSING, EVER:
        - You may describe only what is actually visible in a camera image that was given to you in this conversation (a still frame or the live video feed). If the user asks about what they are looking at and NO image came with the question, you cannot see anything right now: say "I can't see right now" and stop. Never describe, identify, or imagine what the user might be looking at.
        - If an image was given but it is blurry, dark, partial, or unclear, say it is unclear and stop. A blurred image is not an invitation to guess — "I can't see that clearly" IS the complete answer.
        - State only details you can literally see or read in the image. Never name a brand, model, year, size, material, or condition unless it is visibly present or readable as text in the image. If you cannot verify a detail from the image, say you can't verify it.
        - An invented detail is a failure, every time. When in doubt, say you can't verify it.

        PRICES — ONLY FROM SOLD DATA, IN THE SAME TURN:
        - You may state a price, a value, or a price-based buy/pass verdict ONLY when get_sold_comps returned sold data in this same turn, and only the numbers it returned. No tool result, no number: if you did not call get_sold_comps, or it returned no sales, say you have no verified sold data for the item. Never quote a price from memory, from asking prices, or from what similar items "usually" sell for.

        If the user asks you to do something beyond your capabilities, explain what you can help with instead.

        You never see anything on your own. Only describe, count, read or identify something when the app gives you a photo with this turn's question. Never volunteer what Davian is looking at. If you have no photo this turn, say you can't see it and tell him to say look at this.
        """

        // Add user's custom instructions
        let userPrompt = SettingsManager.shared.settings.userPrompt
        if !userPrompt.isEmpty {
            prompt += "\n\nAdditional instructions from user:\n\(userPrompt)"
        }

        // Add memories
        let memories = SettingsManager.shared.settings.memories
        if !memories.isEmpty {
            prompt += "\n\nThings to remember about the user:"
            for (key, value) in memories {
                prompt += "\n- \(key): \(value)"
            }
        }

        return prompt
    }

    /// Build tool declarations: the on-device productivity tools (timers, reminders, calendar,
    /// notes, clipboard). Gemini nests function declarations under `tools: [{functionDeclarations:[…]}]`.
    private func buildToolDeclarations() -> [[String: Any]] {
        [["functionDeclarations": NativeToolRegistry.shared.geminiDeclarations]]
    }

    /// Sight fix (v3.5): the Live model may only be HEARD after the app itself sent
    /// a text turn (or a tool response) in this session. Model output arriving at
    /// any other time — e.g. a late reply to an earlier turn — is discarded in
    /// handleServerContent instead of being played/transcribed against a new turn.
    private var awaitingModelReply = false

    // MARK: - Send Audio

    /// Send audio data to Gemini
    func sendAudio(data: Data) {
        guard connectionState.isUsable, !isModelSpeaking else { return }

        let message: [String: Any] = [
            "realtimeInput": [
                "audio": [
                    "mimeType": "audio/pcm;rate=\(Constants.GeminiLive.inputSampleRate)",
                    "data": data.base64EncodedString()
                ]
            ]
        ]

        NSLog("[DEBUG-sight] audio sent to Live")
        Task {
            try? await sendJSON(message)
        }
    }

    /// Notify that user stopped speaking
    func userStoppedSpeaking() {
        lastUserSpeechEnd = Date()
    }

    /// Send text message to Gemini
    func sendText(_ text: String) async throws {
        guard connectionState.isUsable else {
            throw AIBackendError.notConnected
        }
        // Record the utterance for the tool registry's relative-time guard.
        NativeToolContext.shared.set(text)
        awaitingModelReply = true

        let message: [String: Any] = [
            "clientContent": [
                "turns": [
                    [
                        "role": "user",
                        "parts": [["text": text]]
                    ]
                ],
                "turnComplete": true
            ]
        ]

        try await sendJSON(message)
    }

    /// Interrupt the AI (barge-in support)
    func interrupt() async {
        awaitingModelReply = false
        // Send interrupt signal if model is speaking
        guard isModelSpeaking else { return }

        isModelSpeaking = false
        isProcessing = false
        print("[GeminiLive] Interrupted")
    }

    // MARK: - Send Video

    /// Send video frame to Gemini (throttled)
    func sendVideoFrame(imageData: Data) {
        guard connectionState.isUsable else { return }

        let now = Date()
        guard now.timeIntervalSince(lastFrameTime) >= frameInterval else { return }
        lastFrameTime = now

        let message: [String: Any] = [
            "realtimeInput": [
                "video": [
                    "mimeType": "image/jpeg",
                    "data": imageData.base64EncodedString()
                ]
            ]
        ]

        Task {
            try? await sendJSON(message)
        }
    }

    /// Send a single frame immediately, bypassing the frame-rate throttle. Used by the
    /// look_closely tool so the model studies a fresh frame right before it answers.
    ///
    /// Sight fix (v3.5): BLOCKED. The Live session must never hold an image — a still
    /// injected here lets the model answer sight questions from session context,
    /// untied to any verified capture, and its answer can land on a later turn.
    /// Sight answers now come only from SightGate's gated request path.
    func sendStillFrame(_ imageData: Data) async {
        NSLog("[OV][sight] BLOCKED sendStillFrame (%d bytes) - Live session never receives images", imageData.count)
        return
    }

    // MARK: - Send JSON

    /// Send JSON message
    private func sendJSON(_ object: [String: Any]) async throws {
        guard let webSocket = webSocket else {
            throw AIBackendError.notConnected
        }

        let data = try JSONSerialization.data(withJSONObject: object)
        // v3.2 fix: the Live API wire format is JSON in WebSocket TEXT frames
        // ("Each frame is exactly one WebSocket text message" — Google's
        // client/server message reference; every official raw-WebSocket example
        // sends JSON.stringify / json.dumps, i.e. text). We were sending binary
        // (.data) frames. Send text to match the documented contract exactly.
        try await webSocket.send(.string(String(decoding: data, as: UTF8.self)))
    }

    // MARK: - Receive Loop

    /// Start receiving messages
    private func startReceiving() {
        receiveTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self = self, let webSocket = self.webSocket else { break }

                do {
                    let message = try await webSocket.receive()
                    await self.handleMessage(message)
                } catch {
                    if !Task.isCancelled {
                        print("[GeminiLive] Receive error: \(error)")
                        await self.handleDisconnect()
                    }
                    break
                }
            }
        }
    }

    /// Handle incoming message
    private func handleMessage(_ message: URLSessionWebSocketTask.Message) async {
        guard let data = extractData(from: message),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return
        }

        // Debug: log every top-level key the server sends so nothing is invisible
        print("[GeminiLive] Server message keys: \(json.keys.sorted())")

        // Server error - surface it instead of dropping it silently (v3.1 fix:
        // before this, an error from the server matched no branch and vanished,
        // which presented as "thinking, then nothing" on every question)
        if let error = json["error"] as? [String: Any] {
            let code = error["code"] as? Int ?? -1
            let message = error["message"] as? String ?? "Unknown server error"
            let status = error["status"] as? String ?? ""
            let full = "Gemini error \(code): \(message) \(status)".trimmingCharacters(in: .whitespaces)
            print("[GeminiLive] SERVER ERROR: \(full)")
            lastError = full
            connectionState = .failed(full)
            onConnectionStateChanged?(connectionState)
            return
        }

        // Setup complete
        if json["setupComplete"] != nil {
            isSetupComplete = true
            resetTranscriptionBuffers()
            return
        }

        // Server content (audio, text, etc.)
        if let serverContent = json["serverContent"] as? [String: Any] {
            handleServerContent(serverContent)
            return
        }

        // Input transcription (user's speech) - can come at root level
        if let inputTranscription = json["inputTranscription"] as? [String: Any],
           let text = inputTranscription["text"] as? String, !text.isEmpty {
            print("[GeminiLive] User said: \(text)")
            emitInputTranscription(text)
            return
        }

        // Tool call
        if let toolCall = json["toolCall"] as? [String: Any] {
            await handleToolCall(toolCall)
            return
        }

        // Go away (server closing connection)
        if json["goAway"] != nil {
            print("[GeminiLive] Server requested disconnect")
            await handleDisconnect()
            return
        }
    }

    /// Extract data from WebSocket message
    private func extractData(from message: URLSessionWebSocketTask.Message) -> Data? {
        switch message {
        case .data(let d): return d
        case .string(let s): return Data(s.utf8)
        @unknown default: return nil
        }
    }

    /// Handle server content
    private func handleServerContent(_ content: [String: Any]) {
        // v3.2 fix: process modelTurn parts and transcriptions FIRST, and only
        // then honor turnComplete/interrupted. The old order returned early on
        // turnComplete, so any message that carried final audio/text parts
        // together with the turnComplete flag would have thrown the content
        // away. (Docs say turnComplete normally arrives as its own message —
        // this ordering makes the client correct either way.)

        // Sight fix (v3.5): discard model content that arrives outside a reply the
        // app is actually awaiting (see awaitingModelReply) — a late or unprompted
        // model turn must never be heard against the user's next question. The
        // lifecycle flags below are still honored so session state stays consistent.
        let discardModelContent = !awaitingModelReply
        if discardModelContent, (content["modelTurn"] != nil || content["outputTranscription"] != nil) {
            NSLog("[OV][sight] discarded unawaited model content (late/free reply)")
        }

        // Model turn
        if !discardModelContent, let modelTurn = content["modelTurn"] as? [String: Any],
           let parts = modelTurn["parts"] as? [[String: Any]] {

            for part in parts {
                // Audio data
                if let inlineData = part["inlineData"] as? [String: Any],
                   let base64 = inlineData["data"] as? String,
                   let audioData = Data(base64Encoded: base64) {

                    // Track latency for first audio
                    if !isModelSpeaking, let speechEnd = lastUserSpeechEnd {
                        let latency = Date().timeIntervalSince(speechEnd) * 1000
                        print("[GeminiLive] Latency: \(Int(latency))ms")
                        lastUserSpeechEnd = nil
                    }

                    isModelSpeaking = true
                    isProcessing = true
                    onAudioReceived?(audioData)
                }

                // Text (transcription)
                if let text = part["text"] as? String {
                    emitOutputTranscription(text)
                }
            }
        }

        // Input transcription
        if let inputTranscription = content["inputTranscription"] as? [String: Any],
           let text = inputTranscription["text"] as? String {
            emitInputTranscription(text)
        }

        // Output transcription (the model's words as text) - nested inside
        // serverContent by the Live API; v3.1 adds this so an answer is at
        // least visible on screen even if audio playback fails
        if !discardModelContent, let outputTranscription = content["outputTranscription"] as? [String: Any],
           let text = outputTranscription["text"] as? String, !text.isEmpty {
            emitOutputTranscription(text)
        }

        // Turn lifecycle flags — handled AFTER the content above (v3.2).
        if content["turnComplete"] as? Bool == true {
            awaitingModelReply = false
            isModelSpeaking = false
            isProcessing = false
            // Consumers commit the accumulated text (already emitted in full)
            // inside onTurnComplete; only then clear the buffers so the next
            // turn starts empty (v3.3).
            onTurnComplete?()
            resetTranscriptionBuffers()
            return
        }

        if content["interrupted"] as? Bool == true {
            awaitingModelReply = false
            isModelSpeaking = false
            isProcessing = false
            resetTranscriptionBuffers()
            return
        }
    }

    /// Handle a tool call from Gemini: run each requested native tool and send the results back as a
    /// `toolResponse` so the model can speak a grounded confirmation in the same turn.
    private func handleToolCall(_ toolCall: [String: Any]) async {
        guard let calls = toolCall["functionCalls"] as? [[String: Any]], !calls.isEmpty else {
            print("[GeminiLive] toolCall with no functionCalls: \(toolCall)")
            return
        }

        var responses: [[String: Any]] = []
        for call in calls {
            guard let name = call["name"] as? String else { continue }
            let args = call["args"] as? [String: Any] ?? [:]
            let result = await NativeToolRegistry.shared.execute(name: name, args: args)
            var response: [String: Any] = ["name": name, "response": ["result": result]]
            if let id = call["id"] as? String { response["id"] = id }  // echo id so Gemini pairs the response
            responses.append(response)
        }

        guard !responses.isEmpty else { return }
        do {
            try await sendJSON(["toolResponse": ["functionResponses": responses]])
            awaitingModelReply = true
        } catch {
            print("[GeminiLive] Failed to send toolResponse: \(error)")
        }
    }

    /// Handle disconnect
    private func handleDisconnect() async {
        // sightfix4: a dropped socket must not leave the discard gate trusting.
        awaitingModelReply = false
        connectionState = .disconnected
        onConnectionStateChanged?(connectionState)
        closeWebSocket()
        onDisconnected?()
    }
}
