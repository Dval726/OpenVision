// OpenVision - SightGate.swift
// The ONLY way the app answers a question about what the camera sees.
//
// Design: the question and the JPEG travel in ONE request to Gemini (REST generateContent). The model
// cannot answer that question from anything except that image, and the answer is spoken by the app —
// the Live voice session is never asked a sight question and never receives an injected still.
// Every step fails closed: no fresh frame, dark frame, failed request, or an answer without visible
// evidence all produce an honest "I can't see / can't tell" — never a description.
// Every attempt is written to SightLedger with the exact JPEG, so any wrong answer is attributable.

import Foundation
import UIKit

enum GatedVision {
    /// Set once at launch to read the Gemini key from Settings (do not hardcode keys), e.g.
    /// GatedVision.apiKeyProvider = { SettingsManager.shared.settings.<geminiKeyProperty> }
    static var apiKeyProvider: () -> String = { "" }
    static let model = "gemini-3.5-flash-lite"  // sightfix3: 2.5-flash retired for new users (Google 404, Dec 6 test)

    struct Reply {
        let visible: Bool
        let answer: String
        let evidence: String
        let raw: String
    }

    enum GateError: Error { case noKey, http(Int), httpBody(Int, String), empty, malformed }

    private static let systemPrompt = """
    You receive ONE photo captured moments ago from smart glasses, plus a question about it.
    Answer ONLY from what is literally visible in this photo. Never guess, never infer, never fill gaps.
    - If the photo does not clearly show what is needed (too dark, blurry, cut off, object absent, text unreadable), set "visible" to false and say what you can't tell.
    - Brand, model, size, era, price: only if readable as text or clearly identifiable in the photo; otherwise say it is not visible.
    - Counting (fingers, items): count only items that are fully and clearly visible, and list each counted item in the evidence field one by one. If items overlap, are partly hidden, or the count is uncertain, say you cannot tell, or give the visible count with that caveat, instead of a single confident number.
    - "evidence" must name the concrete visible features that support your answer (for example: "two extended fingers, index and middle, right hand, center of frame"). If you cannot name any, "visible" must be false.
    - "answer" is at most two short spoken sentences. When "visible" is false it must begin with "I can't tell".
    Respond as JSON only.
    """

    static func ask(question: String, jpeg: Data) async throws -> Reply {
        let key = apiKeyProvider()
        guard !key.isEmpty else { throw GateError.noKey }
        var req = URLRequest(url: URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(model):generateContent")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 25
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(key, forHTTPHeaderField: "x-goog-api-key")

        let body: [String: Any] = [
            "systemInstruction": ["parts": [["text": systemPrompt]]],
            "contents": [[
                "role": "user",
                "parts": [
                    ["text": question],
                    ["inline_data": ["mime_type": "image/jpeg", "data": jpeg.base64EncodedString()]]
                ]
            ]],
            "generationConfig": [
                "temperature": 0,
                "responseMimeType": "application/json",
                "responseSchema": [
                    "type": "OBJECT",
                    "properties": [
                        "visible": ["type": "BOOLEAN"],
                        "answer": ["type": "STRING"],
                        "evidence": ["type": "STRING"]
                    ],
                    "required": ["visible", "answer", "evidence"],
                    "propertyOrdering": ["visible", "evidence", "answer"]
                ]
            ]
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, resp) = try await URLSession.shared.data(for: req)
        if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            // sightfix2: carry Google's own error text back (status + first 300 chars
            // of the body - the body never contains the API key) so a failure is
            // diagnosable on screen instead of a bare refusal.
            throw GateError.httpBody(http.statusCode, String(String(decoding: data, as: UTF8.self).prefix(300)))
        }
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cands = root["candidates"] as? [[String: Any]],
              let content = cands.first?["content"] as? [String: Any],
              let parts = content["parts"] as? [[String: Any]] else { throw GateError.empty }
        let text = parts.compactMap { $0["text"] as? String }.joined()
        guard !text.isEmpty else { throw GateError.empty }
        guard let obj = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let visible = obj["visible"] as? Bool,
              let answer = obj["answer"] as? String,
              let evidence = obj["evidence"] as? String else { throw GateError.malformed }
        return Reply(visible: visible, answer: answer, evidence: evidence, raw: text)
    }
}

@MainActor
final class SightGate {
    static let shared = SightGate()
    private init() {}

    // Step 0 (sight fix): serialize sight answers — one at a time, and never two
    // within 2.5 s, so doubled commands can't race the camera stream.
    private var inFlight = false
    private var lastDoneAt = Date.distantPast

    /// Live Video mode streams frames with no per-question gate, so a spoken answer there cannot be
    /// tied to a frame. Until it is rebuilt on this gate, it stays off.
    static let liveVideoEnabled = false

    static let maxFrameAgeAtSend: TimeInterval = 3
    static let darkMeanThreshold = 12.0

    static let refusalNoFrame = "I can't see right now. The glasses camera isn't giving me a picture."
    static let refusalDark = "The camera picture is almost completely black, so I can't see anything. Is the camera covered?"
    static let refusalFailed = "I couldn't get a verified look at that, so I'm not going to guess."
    static let refusalLiveVideo = "Live video is turned off because I can't verify what I say in that mode. Ask me a question and I'll take a fresh look."

    /// Answers one sight question from a frame captured AFTER the question was asked.
    /// The returned record's `answer` is exactly what should be spoken.
    /// Returns nil when another sight answer is in flight or one finished <2.5 s ago
    /// (a doubled command) — the caller then stays silent instead of double-answering.
    func answer(question: String, source: String, rawCommand: String? = nil) async -> SightRecord? {
        if inFlight || Date().timeIntervalSince(lastDoneAt) < 2.5 {
            NSLog("[OV][sight] dropped (busy/recent): source=%@ q=\"%@\"", source, question)
            return nil
        }
        inFlight = true
        let rec = await answerInner(question: question, source: source, rawCommand: rawCommand)
        inFlight = false
        lastDoneAt = Date()
        return rec
    }

    private func answerInner(question: String, source: String, rawCommand: String?) async -> SightRecord {
        let askedAt = Date()
        var rec = SightRecord(id: UUID(), source: source, question: question, askedAt: askedAt,
                              frameReceivedAt: nil, sentAt: nil, frameSHA256: nil, jpegFile: nil,
                              jpegBytes: 0, luminanceMean: nil, luminanceStdDev: nil,
                              verdict: .noFrame, answer: Self.refusalNoFrame, evidence: nil, modelRaw: nil)
        rec.rawCommand = rawCommand

        // 1. A frame that did not exist when the question was asked is never usable.
        guard let grab = await Self.captureFreshFrame(askedAt: askedAt) else {
            SightLedger.shared.append(rec, jpeg: nil)
            return rec
        }
        rec.frameReceivedAt = grab.receivedAt
        rec.jpegBytes = grab.jpeg.count
        rec.frameSHA256 = SightHash.sha256(grab.jpeg)

        // 2. Frame must still be fresh at the moment of sending.
        if Date().timeIntervalSince(grab.receivedAt) > Self.maxFrameAgeAtSend {
            rec.verdict = .noFrame
            SightLedger.shared.append(rec, jpeg: grab.jpeg)
            return rec
        }

        // 3. Deterministic dark-frame check (covered camera) before any model is involved.
        if let q = FrameQuality.measure(jpeg: grab.jpeg) {
            rec.luminanceMean = q.mean
            rec.luminanceStdDev = q.stdDev
            if q.mean < Self.darkMeanThreshold {
                rec.verdict = .darkFrame
                rec.answer = Self.refusalDark
                SightLedger.shared.append(rec, jpeg: grab.jpeg)
                return rec
            }
        }

        // 4. ONE request carrying the question and this exact JPEG.
        rec.sentAt = Date()
        NSLog("[OV][sight] gated request: key length %d", GatedVision.apiKeyProvider().count)
        do {
            let reply = try await GatedVision.ask(question: question, jpeg: grab.jpeg)
            rec.modelRaw = reply.raw
            rec.evidence = reply.evidence
            let evidenceOK = reply.evidence.trimmingCharacters(in: .whitespacesAndNewlines).count >= 8
            let answerText = reply.answer.trimmingCharacters(in: .whitespacesAndNewlines)
            if reply.visible && evidenceOK && !answerText.isEmpty {
                rec.verdict = .answered
                rec.answer = answerText
                SightFilter.allowVerifiedRelay()
            } else {
                rec.verdict = .cannotSee
                rec.answer = answerText.lowercased().hasPrefix("i can't tell") && !answerText.isEmpty
                    ? answerText
                    : "I can't tell from what the camera shows right now."
            }
        } catch {
            NSLog("[OV][sight] request failed: \(error)")
            if case GatedVision.GateError.noKey = error {
                rec.error = "no key"
            } else {
                rec.error = String(describing: error)
            }
            rec.verdict = .requestFailed
            rec.answer = Self.refusalFailed
        }
        SightLedger.shared.append(rec, jpeg: grab.jpeg)
        return rec
    }

    /// For the `look_closely` tool: returns text for the Live model, which must repeat only this.
    func toolResult(question: String) async -> String {
        guard let rec = await answer(question: question, source: "look_closely") else {
            return "NO VERIFIED SIGHT (busy): tell the user to ask again, do NOT describe anything"
        }
        let sha = String(rec.frameSHA256?.prefix(8) ?? "none")
        switch rec.verdict {
        case .answered:
            return "VERIFIED SIGHT (frame \(sha), captured for this question): \(rec.answer) Evidence: \(rec.evidence ?? ""). "
                + "Say only what is stated here. Do not add details, brand, size or condition that are not stated."
        default:
            return "NO VERIFIED SIGHT (\(rec.verdict.rawValue)): \(rec.answer) "
                + "Tell the user exactly this. Do NOT describe anything, do NOT guess, do NOT call get_sold_comps."
        }
    }

    // MARK: - Frame capture

    /// Step 3 (sight fix): the stream counts as live only if `lastFrameTime` advanced
    /// within the last 2 s. Waits up to 4 s for a frame received at/after `askedAt`
    /// plus a second, later frame (proves the stream is flowing, not a buffered
    /// warm-up frame). If none arrives: stop + start the stream ONCE and wait 4 s
    /// more. On final failure the stream is stopped (so isStreaming reads false,
    /// matching reality) and nil is returned. On success the stream is left running
    /// so a follow-up question doesn't pay stream-start again.
    static func captureFreshFrame(askedAt: Date) async -> (jpeg: Data, receivedAt: Date)? {
        let gm = GlassesManager.shared
        guard gm.isRegistered else { return nil }

        let streamStale = gm.isStreaming && Date().timeIntervalSince(gm.lastFrameTime) > 2
        if !gm.isStreaming {
            await gm.startStreaming()
        } else if streamStale {
            NSLog("[OV][sight] stream stale (no frame for >2s) - restarting before capture")
            await gm.stopStreaming()
            await gm.startStreaming()
        }

        if let hit = await flowingFrame(gm: gm, askedAt: askedAt, window: 4) {
            return hit
        }

        NSLog("[OV][sight] no fresh frame in 4s - one stream restart, one more window")
        await gm.stopStreaming()
        await gm.startStreaming()
        if let hit = await flowingFrame(gm: gm, askedAt: askedAt, window: 4) {
            return hit
        }

        await gm.stopStreaming()
        return nil
    }

    /// Two-frame flow proof inside one wait window: a frame at/after `askedAt`, then
    /// a strictly later one. Returns the second frame as a JPEG.
    private static func flowingFrame(gm: GlassesManager, askedAt: Date, window: TimeInterval) async -> (jpeg: Data, receivedAt: Date)? {
        var firstSeen: Date?
        let deadline = Date().addingTimeInterval(window)
        while Date() < deadline {
            let t = gm.lastFrameTime
            if t >= askedAt, let img = gm.lastFrame {
                if let first = firstSeen {
                    if t > first.addingTimeInterval(0.15) {
                        guard let jpeg = img.jpegData(compressionQuality: 0.7) else { return nil }
                        return (jpeg, t)
                    }
                } else {
                    firstSeen = t
                }
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return nil
    }
}
