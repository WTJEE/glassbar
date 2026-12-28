import Foundation

/// Claude keeps the list of local Code sessions per account, while the conversations themselves sit in
/// ~/.claude/projects, shared by every account. Copying the list is enough to see the same chats everywhere.
///
/// Only the closed profile that is about to open is written to; the others are just read.
enum ChatSync {
    static var isOn: Bool {
        get { UserDefaults.standard.object(forKey: "syncChats") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "syncChats") }
    }

    /// Connectors belong to an account, so each one keeps its own.
    private static let accountFields = ["remoteMcpServersConfig", "connectorKeyHolders", "cloudSpawnedTasks",
                                        "startedFromEnvironmentId", "envScopeId"]
    private static let files = FileManager.default
    private static var root: String { DesktopApp.claude.root }
    private static var ledger: String { root + "/.synced.json" }

    /// Session folder of the account signed into a profile; nil until it has signed in and opened once.
    static func folder(_ profile: Profile) -> String? {
        let data = DesktopApp.claude.userData(profile) ?? NSHomeDirectory() + "/Library/Application Support/Claude"
        let sessions = data + "/claude-code-sessions"
        func children(_ path: String) -> [String] {
            ((try? files.contentsOfDirectory(atPath: path)) ?? []).filter { UUID(uuidString: $0) != nil }.map { path + "/" + $0 }
        }
        func modified(_ path: String) -> Date {
            (try? files.attributesOfItem(atPath: path))?[.modificationDate] as? Date ?? .distantPast
        }
        var accounts = children(sessions)
        if let last = json(files.contents(atPath: data + "/config.json"))?["lastKnownAccountUuid"] as? String {
            accounts = accounts.filter { $0.hasSuffix("/" + last) }
        }
        return accounts.flatMap(children).max { modified($0) < modified($1) }
    }

    private static func sessions(_ folder: String) -> [String] {
        ((try? files.contentsOfDirectory(atPath: folder)) ?? []).filter { $0.hasPrefix("local_") && $0.hasSuffix(".json") }
    }

    private static func activity(_ record: [String: Any]) -> Double {
        [record["lastActivityAt"], record["createdAt"]].compactMap { ($0 as? NSNumber)?.doubleValue }.max() ?? 0
    }

    /// Brings a closed profile up to date. Returns how many chats were added or updated.
    @discardableResult
    static func bringUpToDate(_ target: Profile, from others: [Profile]) throws -> Int {
        guard let destination = folder(target) else { return 0 }
        // Chats seen here before and now gone were deleted by the user: do not bring them back.
        var known = json(files.contents(atPath: ledger)) as? [String: [String]] ?? [:]
        let seen = Set(known[target.id] ?? [])
        var present = Set(sessions(destination))

        var newest: [String: (record: [String: Any], time: Double)] = [:]
        for source in others.compactMap(folder) where source != destination {
            for name in sessions(source) {
                guard let record = json(files.contents(atPath: source + "/" + name)),
                      record["sessionId"] as? String == String(name.dropLast(5)) else { continue }
                let time = activity(record)
                if time > newest[name]?.time ?? -1 { newest[name] = (record, time) }
            }
        }

        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let backup = root + "/.backup/" + stamp
        let closed: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        var count = 0
        for (name, found) in newest {
            let path = destination + "/" + name
            var record = found.record
            accountFields.forEach { record[$0] = nil }
            if present.contains(name) {
                guard let mine = json(files.contents(atPath: path)), activity(mine) < found.time else { continue }
                accountFields.forEach { record[$0] = mine[$0] }
                try files.createDirectory(atPath: backup, withIntermediateDirectories: true, attributes: closed)
                try files.copyItem(atPath: path, toPath: backup + "/" + name)
            } else if seen.contains(name) {
                continue
            }
            let data = try JSONSerialization.data(withJSONObject: record, options: .withoutEscapingSlashes)
            try data.write(to: URL(fileURLWithPath: path), options: .atomic)
            try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
            present.insert(name)
            count += 1
        }

        known[target.id] = present.sorted()
        try files.createDirectory(atPath: root, withIntermediateDirectories: true, attributes: closed)
        try JSONSerialization.data(withJSONObject: known).write(to: URL(fileURLWithPath: ledger), options: .atomic)

        let old = ((try? files.contentsOfDirectory(atPath: root + "/.backup")) ?? []).sorted().dropLast(10)
        old.forEach { try? files.removeItem(atPath: root + "/.backup/" + $0) }
        return count
    }
}
