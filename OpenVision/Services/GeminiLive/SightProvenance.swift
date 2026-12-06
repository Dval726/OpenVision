// OpenVision - SightProvenance.swift
// Provenance record + on-device ledger for every "sight" answer.
// For each sight Q&A we keep: the exact JPEG that was sent, when the question was asked,
// when the frame arrived, the question, the answer that was spoken, and a verdict.
// If an answer is ever wrong, the saved JPEG shows exactly what the model was given.

import Foundation
import UIKit
import CryptoKit

struct SightRecord: Identifiable, Codable {
    enum Verdict: String, Codable {
        case answered        // frame captured for this question, model answered from it with evidence
        case cannotSee       // frame was fine but the picture doesn't show enough; app said so
        case noFrame         // no fresh frame arrived: app said it can't see
        case darkFrame       // frame essentially black (covered camera): app said so
        case requestFailed   // the single verified-vision request failed: app said it can't verify
        case refused         // feature intentionally blocked (e.g. ungated Live Video)
        case blocked         // sightfix4: a non-gate model reply contained a sight claim and was discarded
    }

    let id: UUID
    let source: String              // "voice-command" | "look_closely" | "describe_scene" | "live-video"
    let question: String
    let askedAt: Date
    var frameReceivedAt: Date?      // app receipt time (the SDK capture timestamp is not exposed)
    var sentAt: Date?
    var frameSHA256: String?
    var jpegFile: String?
    var jpegBytes: Int
    var luminanceMean: Double?
    var luminanceStdDev: Double?
    var verdict: Verdict
    var answer: String              // exactly what the user was told
    var evidence: String?           // what the model said it saw that supports the answer
    var modelRaw: String?
    var error: String? = nil        // sightfix2: why the gated request failed, when it did
    var rawCommand: String? = nil   // sightfix2: the user's raw spoken words, before prompt wrapping
}

@MainActor
final class SightLedger: ObservableObject {
    static let shared = SightLedger()
    static let maxRecords = 60

    @Published private(set) var records: [SightRecord] = []

    private let dir: URL
    private var indexURL: URL { dir.appendingPathComponent("index.json") }

    private init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        dir = docs.appendingPathComponent("SightLog", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // sightfix4: sight frames are on-device audit material, not data to sync off the phone.
        var dirValues = URLResourceValues()
        dirValues.isExcludedFromBackup = true
        var dirCopy = dir
        try? dirCopy.setResourceValues(dirValues)
        if let data = try? Data(contentsOf: indexURL),
           let decoded = try? JSONDecoder().decode([SightRecord].self, from: data) {
            records = decoded
        }
    }

    /// Stores the record (newest first) and, when given, the exact JPEG that was sent.
    func append(_ record: SightRecord, jpeg: Data?) {
        var rec = record
        if let jpeg = jpeg {
            let name = "\(rec.id.uuidString).jpg"
            do {
                try jpeg.write(to: dir.appendingPathComponent(name), options: .atomic)
                rec.jpegFile = name
            } catch {
                NSLog("[OV][sight] could not save JPEG: \(error.localizedDescription)")
            }
        }
        records.insert(rec, at: 0)
        if records.count > Self.maxRecords {
            for old in records[Self.maxRecords...] {
                if let f = old.jpegFile { try? FileManager.default.removeItem(at: dir.appendingPathComponent(f)) }
            }
            records = Array(records.prefix(Self.maxRecords))
        }
        if let data = try? JSONEncoder().encode(records) {
            try? data.write(to: indexURL, options: .atomic)
        }
        NSLog("[OV][sight] %@ verdict=%@ sha=%@ q=\"%@\" a=\"%@\"",
              rec.source, rec.verdict.rawValue, String(rec.frameSHA256?.prefix(8) ?? "-"),
              rec.question, rec.answer)
    }

    func image(for record: SightRecord) -> UIImage? {
        guard let f = record.jpegFile,
              let data = try? Data(contentsOf: dir.appendingPathComponent(f)) else { return nil }
        return UIImage(data: data)
    }

    func clear() {
        for r in records { if let f = r.jpegFile { try? FileManager.default.removeItem(at: dir.appendingPathComponent(f)) } }
        records = []
        try? FileManager.default.removeItem(at: indexURL)
    }
}

enum SightHash {
    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// Cheap, deterministic frame check (no model involved): mean brightness and spread on a 32x32 grayscale copy.
enum FrameQuality {
    static func measure(jpeg: Data) -> (mean: Double, stdDev: Double)? {
        guard let cg = UIImage(data: jpeg)?.cgImage else { return nil }
        let w = 32, h = 32
        var pixels = [UInt8](repeating: 0, count: w * h)
        let ok: Bool = pixels.withUnsafeMutableBytes { buf in
            guard let base = buf.baseAddress,
                  let ctx = CGContext(data: base, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.interpolationQuality = .low
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }
        let n = Double(pixels.count)
        let mean = pixels.reduce(0.0) { $0 + Double($1) } / n
        let variance = pixels.reduce(0.0) { $0 + (Double($1) - mean) * (Double($1) - mean) } / n
        return (mean, variance.squareRoot())
    }
}

/// sightfix4: output-side sight filter. The gate is the only path allowed to
/// turn a model reply about sight into speech. Any OTHER backend reply that
/// contains a sight claim is discarded, replaced with the canned line, and
/// logged as a .blocked SightRecord holding the discarded text, so every
/// block can be audited in the Sight log. Narrow exemptions: gate answers are
/// spoken by the app itself (verifiedSight), and a look_closely /
/// describe_scene result the Live model repeats inside the relay window is
/// allowed through (allowVerifiedRelay is armed by the gate on .answered).
enum SightFilter {
    static let canned = "I can't see that unless you ask me to look. Say look at this."
    private static let claims = [
        "i see", "i can see", "you are holding", "you're holding",
        "looks like", "in front of you", "fingers", "wearing",
        "the color is", "reads"
    ]
    private static var relayUntil: Date = .distantPast
    static func allowVerifiedRelay(seconds: TimeInterval = 30) {
        relayUntil = Date().addingTimeInterval(seconds)
    }
    static var relayActive: Bool { Date() < relayUntil }
    static func blockedClaim(in text: String) -> Bool {
        let low = text.lowercased()
        return claims.contains { low.contains($0) }
    }
    @MainActor static func logBlocked(text: String, source: String) {
        let rec = SightRecord(id: UUID(), source: source, question: "",
                              askedAt: Date(), frameReceivedAt: nil, sentAt: nil,
                              jpegBytes: 0, luminanceMean: nil, luminanceStdDev: nil,
                              frameSHA256: nil, model: "output-filter", verdict: .blocked,
                              answer: canned, evidence: nil, modelRaw: text)
        SightLedger.shared.append(rec, jpeg: nil)
    }
}
