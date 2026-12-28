import Foundation

struct Window: Equatable {
    var name: String
    var used: Double          // percent, 0...100
    var resets: Date?
}

struct Usage: Equatable {
    var windows: [Window]
    var plan = ""
}

struct Failure: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

func json(_ data: Data?) -> [String: Any]? {
    data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
}

/// Limits of the account signed into a given Codex home folder (the ChatGPT app writes auth.json there).
func chatGPTUsage(home: String) async throws -> Usage {
    guard let tokens = json(FileManager.default.contents(atPath: home + "/auth.json"))?["tokens"] as? [String: Any],
          let token = tokens["access_token"] as? String
    else { throw Failure("Not signed in yet") }

    var request = URLRequest(url: URL(string: "https://chatgpt.com/backend-api/wham/usage")!,
                             cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    request.setValue("AIUsage/1.0", forHTTPHeaderField: "User-Agent")
    if let account = tokens["account_id"] as? String {
        request.setValue(account, forHTTPHeaderField: "ChatGPT-Account-Id")
    }
    let (data, response) = try await URLSession.shared.data(for: request)
    switch (response as? HTTPURLResponse)?.statusCode ?? 0 {
    case 200: break
    case 401, 403: throw Failure("Session expired. Switch to this account to refresh it.")
    case let status: throw Failure("Server error (\(status))")
    }

    let body = json(data) ?? [:]
    let limits = body["rate_limit"] as? [String: Any] ?? [:]
    let windows: [Window] = ["primary_window", "secondary_window"].compactMap { key in
        guard let w = limits[key] as? [String: Any], let used = w["used_percent"] as? Double else { return nil }
        let length = w["limit_window_seconds"] as? Double ?? 0
        let reset = (w["reset_at"] as? Double).map { Date(timeIntervalSince1970: $0) }
        return Window(name: length <= 6 * 3600 ? "Session" : "Weekly", used: used, resets: reset)
    }
    if windows.isEmpty { throw Failure("No limit data") }
    return Usage(windows: windows, plan: (body["plan_type"] as? String ?? "").capitalized)
}

/// Parses the usage object claude.ai returns.
func claudeUsage(_ body: [String: Any]) -> Usage {
    let precise = ISO8601DateFormatter()
    precise.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let plain = ISO8601DateFormatter()
    let names = [("five_hour", "Session"), ("seven_day", "Weekly"),
                 ("seven_day_opus", "Opus"), ("seven_day_sonnet", "Sonnet")]
    return Usage(windows: names.compactMap { key, name in
        guard let w = body[key] as? [String: Any], let used = w["utilization"] as? Double else { return nil }
        let reset = (w["resets_at"] as? String).flatMap { precise.date(from: $0) ?? plain.date(from: $0) }
        return Window(name: name, used: used, resets: reset)
    })
}
