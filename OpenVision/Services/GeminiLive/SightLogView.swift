// OpenVision - SightLogView.swift
// Debug surface: every sight Q&A with the exact frame that was sent, timestamps, evidence and verdict.

import SwiftUI

struct SightLogView: View {
    @ObservedObject private var ledger = SightLedger.shared

    private static let fmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    var body: some View {
        List {
            if ledger.records.isEmpty {
                Text("No sight questions yet.").foregroundColor(.secondary)
            }
            ForEach(ledger.records) { rec in
                NavigationLink(destination: SightRecordDetail(record: rec)) {
                    HStack(alignment: .top, spacing: 12) {
                        if let img = ledger.image(for: rec) {
                            Image(uiImage: img).resizable().scaledToFill()
                                .frame(width: 64, height: 64).clipped().cornerRadius(6)
                        } else {
                            RoundedRectangle(cornerRadius: 6).fill(Color.gray.opacity(0.3))
                                .frame(width: 64, height: 64)
                                .overlay(Text("no frame").font(.caption2).foregroundColor(.secondary))
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            Text(rec.rawCommand ?? rec.question).font(.subheadline).lineLimit(2)
                            Text(rec.answer).font(.footnote).foregroundColor(.secondary).lineLimit(2)
                            Text("\(rec.verdict.rawValue) · \(Self.fmt.string(from: rec.askedAt))")
                                .font(.caption2).foregroundColor(rec.verdict == .answered ? .green : .orange)
                        }
                    }
                }
            }
        }
        .navigationTitle("Sight log")
        .toolbar {
            Button("Clear") { ledger.clear() }
        }
    }
}

struct SightRecordDetail: View {
    let record: SightRecord
    private static let fmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    private func t(_ d: Date?) -> String { d.map { Self.fmt.string(from: $0) } ?? "-" }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if let img = SightLedger.shared.image(for: record) {
                    Image(uiImage: img).resizable().scaledToFit().cornerRadius(8)
                } else {
                    Text("No frame was sent for this question.").foregroundColor(.secondary)
                }
                Group {
                    Text("Question: \(record.question)")
                    Text("Spoken answer: \(record.answer)")
                    if let err = record.error {
                        Text("Error: \(err)")
                    }
                    Text("Evidence (model): \(record.evidence ?? "-")")
                    Text("Verdict: \(record.verdict.rawValue)   Source: \(record.source)")
                    Text("Asked: \(t(record.askedAt))")
                    Text("Frame received: \(t(record.frameReceivedAt))")
                    Text("Sent: \(t(record.sentAt))")
                    Text("Frame SHA-256: \(record.frameSHA256 ?? "-")")
                    Text("JPEG bytes: \(record.jpegBytes)")
                    Text(String(format: "Brightness mean/spread: %.1f / %.1f",
                                record.luminanceMean ?? -1, record.luminanceStdDev ?? -1))
                }
                .font(.footnote)
                .textSelection(.enabled)
            }
            .padding()
        }
        .navigationTitle("Sight detail")
    }
}
