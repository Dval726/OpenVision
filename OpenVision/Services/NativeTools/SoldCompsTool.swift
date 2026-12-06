// OpenVision - SoldCompsTool.swift
// Sold-comp pricing for thrift/resale finds (CompSniper), plus a "look closely"
// fresh-frame tool that makes the model study a sharp frame before pricing.
//
// Added for Davian's resale workflow: at the bins he asks "what's this worth,
// is it worth picking up" — look_closely pins the item down, get_sold_comps
// answers from real completed eBay sales instead of asking prices.

import Foundation
import UIKit

/// Look up real eBay SOLD prices via the CompSniper API (free tier: 100 requests/month).
/// Returns a spoken summary: median, the p25-p75 range most sales land in, the sample
/// size, and a few recent sales. Prices come back cleaned of accessories/parts/wrong
/// models by CompSniper's relevance pass; `matchQuality: "similar"` is surfaced honestly.
struct SoldCompsTool: NativeTool {
    let name = "get_sold_comps"
    let description = "Look up what an item actually SELLS for on eBay, from real completed sales (via CompSniper). Use whenever the user asks what something is worth, what it sells for, or whether a price is good. Pass a specific query: brand + item + model/details + size when known."
    let parametersSchema: [String: Any] = [
        "type": "object",
        "properties": [
            "query": ["type": "string", "description": "Specific search, e.g. 'Nike Dwyane Wade Miami Heat Vice Swingman jersey size L'"],
            "condition": ["type": "string", "description": "Optional condition hint, e.g. 'used' or 'new with tags'"],
            "store_price": ["type": "number", "description": "Optional: what the store is charging for it, in dollars. Pass it when the user names the price tag so the tool can work out the rough margin."]
        ],
        "required": ["query"]
    ]

    func execute(args: [String: Any]) async throws -> String {
        let key = await MainActor.run { SettingsManager.shared.settings.compSniperAPIKey.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard !key.isEmpty else {
            return "Sold comps aren't set up yet. The user needs to add a free CompSniper API key in Settings, on the Gemini Live page, before I can check sold prices."
        }
        guard let query = args["query"] as? String, !query.isEmpty else {
            return "I need a specific item description to look up sold prices."
        }
        var fullQuery = query
        if let condition = args["condition"] as? String, !condition.isEmpty {
            fullQuery += " " + condition
        }
        var components = URLComponents(string: "https://api.compsniper.com/v1/scrape")!
        components.queryItems = [
            URLQueryItem(name: "keyword", value: fullQuery),
            URLQueryItem(name: "count", value: "240"),
            URLQueryItem(name: "bestOfferPrice", value: "true")
        ]
        guard let url = components.url else { return "I couldn't build that search." }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 30

        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            switch http.statusCode {
            case 401, 403:
                return "CompSniper rejected the API key. It may need to be re-entered in Settings."
            case 429:
                return "CompSniper is rate-limiting right now. Try again in a bit."
            default:
                return "CompSniper returned an error (HTTP \(http.statusCode))."
            }
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let summary = json["summary"] as? [String: Any] else {
            return "No sold listings came back for \"\(query)\". The item may be too rare, or the description too specific."
        }
        let count = (summary["count"] as? NSNumber)?.intValue ?? (json["totalItems"] as? NSNumber)?.intValue ?? 0
        guard count > 0, let median = (summary["median"] as? NSNumber)?.doubleValue else {
            return "No sold listings came back for \"\(query)\"."
        }
        func money(_ v: Double) -> String {
            v >= 20 ? String(format: "$%.0f", v) : String(format: "$%.2f", v)
        }
        var out = "Sold comps for \"\(query)\" from \(count) eBay sales: median \(money(median))"
        if let p25 = (summary["p25"] as? NSNumber)?.doubleValue,
           let p75 = (summary["p75"] as? NSNumber)?.doubleValue {
            out += ", most sold between \(money(p25)) and \(money(p75))"
        }
        out += "."
        if let mq = json["matchQuality"] as? String, mq == "similar" {
            out += " Careful: no exact sales matched, so these are close matches (same brand and product, other sizes or colors), not this exact item."
        }
        if count < 5 {
            out += " That's thin data, only \(count) sales, so treat the number as a rough guide."
        }
        // Sales velocity: how OFTEN it sells matters as much as the price. Use the
        // dated sales in the sample to derive a sell rate over the window they span.
        if let items = json["items"] as? [[String: Any]], items.count >= 2 {
            let fmt = DateFormatter()
            fmt.dateFormat = "yyyy-MM-dd"
            fmt.locale = Locale(identifier: "en_US_POSIX")
            let dates = items.compactMap { ($0["endedAt"] as? String).flatMap { fmt.date(from: $0) } }.sorted()
            if let oldest = dates.first, let newest = dates.last {
                let spanDays = max(Calendar.current.dateComponents([.day], from: oldest, to: newest).day ?? 0, 1)
                let perWeek = Double(count) / (Double(spanDays) / 7.0)
                if perWeek >= 7 {
                    out += String(format: " It moves fast: about %.0f sales a week (%d sales in the last %d days).", perWeek, count, spanDays)
                } else if perWeek >= 1 {
                    out += String(format: " It sells steady: about %.1f sales a week (%d sales in the last %d days).", perWeek, count, spanDays)
                } else {
                    let weeksPerSale = 1.0 / max(perWeek, 0.01)
                    out += String(format: " It sells SLOW: roughly one sale every %.0f weeks (%d sales in %d days). A high price on a slow item means money sitting on a rack.", weeksPerSale, count, spanDays)
                }
            }
        }
        // Rough margin when the store's price is known: median minus eBay's ~13%
        // final value fee, minus the store price. Shipping varies, so say "before shipping".
        if let storePrice = (args["store_price"] as? NSNumber)?.doubleValue, storePrice > 0 {
            let afterFees = median * 0.87
            let margin = afterFees - storePrice
            if margin > 0 {
                out += String(format: " At the store's $%.0f, after eBay's roughly 13 percent fees you'd gross about $%.0f on the median sale, before shipping.", storePrice, margin)
            } else {
                out += String(format: " At the store's $%.0f, the median sale doesn't clear it after eBay's roughly 13 percent fees. That's a pass unless it sells at the top of the range.", storePrice)
            }
        }
        if let items = json["items"] as? [[String: Any]], !items.isEmpty {
            let recent = items.prefix(3).compactMap { item -> String? in
                guard let price = item["soldPrice"] as? String else { return nil }
                let date = (item["endedAt"] as? String) ?? ""
                return date.isEmpty ? "$\(price)" : "$\(price) on \(date)"
            }
            if !recent.isEmpty {
                out += " Recent sales: " + recent.joined(separator: "; ") + "."
            }
        }
        return out
    }
}

/// Grab a fresh frame from the glasses stream and push it into the live session so the
/// model studies a sharp, current frame before identifying/pricing an item. Mirrors the
/// view model's own freshLiveFrame(notBefore:) approach: the one-shot photo API is
/// unreliable on this SDK, a live frame is not.
struct LookCloselyTool: NativeTool {
    let name = "look_closely"
    let description = "Grab a fresh, sharp frame from the glasses camera and study it before answering. Use FIRST whenever the user asks what something is worth or whether to buy it: look closely, identify the brand, model, size, era and condition from the frame, then call get_sold_comps with those details."
    let parametersSchema: [String: Any] = [
        "type": "object",
        "properties": [:] as [String: Any]
    ]

    func execute(args: [String: Any]) async throws -> String {
        guard let jpeg = await Self.captureFreshFrame() else {
            // v3.4: the old failure text ordered the model to "use your current view,
            // describe the item carefully" — but in backend mode the model HAS no current
            // view (no frames stream to the Live session; a still arrives only via this
            // tool or a photo command), so it invented an item and priced the invention.
            // Fail closed: no frame means no description, no comps, no price.
            return "No frame could be captured from the glasses camera, so you cannot see the item right now. Tell the user you can't see it right now. Do NOT describe the item, do NOT guess any detail about it, and do NOT call get_sold_comps or state any price — there is nothing verified to base it on."
        }
        await GeminiLiveService.shared.sendStillFrame(jpeg)
        return "Fresh frame captured and sent for a close look. Now identify the item precisely (brand, model, size, era, condition details), then call get_sold_comps with those details before answering."
    }

    /// Mirrors VoiceAgentViewModel.freshLiveFrame(notBefore:): GlassesManager is
    /// @MainActor, so the whole grab (including the stall-restart retry) runs on the
    /// main actor. v3.4: same gate as the view model — a frame counts only if it was
    /// received after this grab started AND a newer frame follows it (proof the stream
    /// is flowing, not a one-off buffered/warm-up frame handed over at stream start).
    /// The old version returned the first frame to land after clearing lastFrame.
    @MainActor
    private static func captureFreshFrame() async -> Data? {
        let manager = GlassesManager.shared
        guard manager.isRegistered else { return nil }
        if !manager.isStreaming {
            await manager.startStreaming()
        }
        let grabStart = Date()
        if let hit = await flowingFrame(manager: manager, notBefore: grabStart, timeout: 2.5) {
            return hit
        }
        await manager.stopStreaming()
        try? await Task.sleep(nanoseconds: 400_000_000)
        await manager.startStreaming()
        return await flowingFrame(manager: manager, notBefore: grabStart, timeout: 2.5)
    }

    @MainActor
    private static func flowingFrame(manager: GlassesManager, notBefore: Date, timeout: TimeInterval) async -> Data? {
        manager.lastFrame = nil
        let deadline = Date().addingTimeInterval(timeout)
        var firstSeenAt: Date?
        while Date() < deadline {
            if let f = manager.lastFrame {
                let t = manager.lastFrameTime
                if t >= notBefore {
                    if let first = firstSeenAt, t > first {
                        return f.jpegData(compressionQuality: 0.9)
                    }
                    if firstSeenAt == nil { firstSeenAt = t }
                }
            }
            try? await Task.sleep(nanoseconds: 80_000_000)
        }
        return nil
    }
}
