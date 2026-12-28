import Foundation

public struct HistoryEntry: Codable, Equatable, Sendable {
    public var surface: String
    public var count: Int
    public var lastUsed: TimeInterval
    public var wasRangeAdjusted: Bool

    public init(surface: String, count: Int, lastUsed: TimeInterval, wasRangeAdjusted: Bool) {
        self.surface = surface
        self.count = count
        self.lastUsed = lastUsed
        self.wasRangeAdjusted = wasRangeAdjusted
    }
}

/// Persistent conversion learning store using Apple's native LZFSE compression (`NSData.CompressionAlgorithm.lzfse`)
/// so tens of thousands of conversion history entries occupy minimal disk and memory footprint.
public final class LearningStore: @unchecked Sendable {
    private struct Snapshot: Codable {
        var version: Int = 1
        var unigrams: [String: [HistoryEntry]] = [:]
        var bigrams: [String: [HistoryEntry]] = [:]
        var rangeLearnedReadings: Set<String> = []
    }

    private let storageURL: URL?
    private let maxReadings: Int
    private let maxEntriesPerReading: Int
    private let lock = NSLock()
    private var snapshot = Snapshot()

    public init(storageURL: URL? = LearningStore.defaultStorageURL(), maxReadings: Int = 20_000, maxEntriesPerReading: Int = 6) {
        self.storageURL = storageURL
        self.maxReadings = maxReadings
        self.maxEntriesPerReading = maxEntriesPerReading
        if let url = storageURL {
            load(from: url)
        }
    }

    public static func defaultStorageURL() -> URL? {
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        let dir = appSupport.appendingPathComponent("Wakamurasaki", isDirectory: true)
        return dir.appendingPathComponent("history.lzfse")
    }

    /// Records a committed conversion `(readingKatakana -> surface)` with optional `leftContext`
    /// and a flag indicating whether the user explicitly resized the range via Shift+Left/Right.
    public func record(
        readingKatakana: String,
        surface: String,
        leftContext: String = "",
        wasRangeAdjusted: Bool = false,
        now: TimeInterval = Date().timeIntervalSince1970
    ) {
        guard !readingKatakana.isEmpty, !surface.isEmpty else { return }

        lock.lock()
        upsert(into: &snapshot.unigrams, key: readingKatakana, surface: surface, wasRangeAdjusted: wasRangeAdjusted, now: now)

        let ctxKey = Self.contextKey(leftContext: leftContext, readingKatakana: readingKatakana)
        if let ctxKey {
            upsert(into: &snapshot.bigrams, key: ctxKey, surface: surface, wasRangeAdjusted: wasRangeAdjusted, now: now)
        }

        if wasRangeAdjusted && readingKatakana.count >= 2 {
            snapshot.rangeLearnedReadings.insert(readingKatakana)
        }

        pruneIfNeededLocked()
        let encodedSnapshot = snapshot
        lock.unlock()

        if let url = storageURL {
            try? Self.saveCompressed(snapshot: encodedSnapshot, to: url)
        }
    }

    /// Looks up learned surfaces for `readingKatakana` ranked by bigram match, recency, and frequency.
    public func lookup(readingKatakana: String, leftContext: String = "") -> [ZenzCandidate] {
        guard !readingKatakana.isEmpty else { return [] }
        let now = Date().timeIntervalSince1970

        lock.lock()
        let bigramMatches: [HistoryEntry]
        if let ctxKey = Self.contextKey(leftContext: leftContext, readingKatakana: readingKatakana) {
            bigramMatches = snapshot.bigrams[ctxKey] ?? []
        } else {
            bigramMatches = []
        }
        let unigramMatches = snapshot.unigrams[readingKatakana] ?? []
        lock.unlock()

        var bestBySurface: [String: Float] = [:]

        for entry in bigramMatches {
            let recencyBonus = Float(max(0.0, 1.0 - (now - entry.lastUsed) / (86_400.0 * 14.0)))
            let score = 20.0 + log2f(Float(entry.count + 1)) + recencyBonus * 2.0
            bestBySurface[entry.surface] = max(bestBySurface[entry.surface] ?? -.infinity, score)
        }

        for entry in unigramMatches {
            let recencyBonus = Float(max(0.0, 1.0 - (now - entry.lastUsed) / (86_400.0 * 14.0)))
            let score = 10.0 + log2f(Float(entry.count + 1)) + recencyBonus * 1.5
            bestBySurface[entry.surface] = max(bestBySurface[entry.surface] ?? -.infinity, score)
        }

        return bestBySurface
            .sorted { $0.value > $1.value }
            .map { ZenzCandidate(surface: $0.key, score: $0.value, source: .history) }
    }

    /// If `readingKatakana` starts with a previously range-specified conversion prefix (`wasRangeAdjusted`),
    /// returns the longest matching `(prefixReading, learnedSurface, remainingReading)`.
    public func longestLearnedRangePrefix(in readingKatakana: String, leftContext: String = "") -> (prefixReading: String, prefixSurface: String, remainderReading: String)? {
        guard readingKatakana.count >= 3 else { return nil }
        lock.lock()
        let rangeSet = snapshot.rangeLearnedReadings
        lock.unlock()

        guard !rangeSet.isEmpty else { return nil }

        // Check prefixes from longest (< full length) down to 2 chars
        let chars = Array(readingKatakana)
        for prefixLen in stride(from: chars.count - 1, through: 2, by: -1) {
            let prefix = String(chars[0..<prefixLen])
            guard rangeSet.contains(prefix) else { continue }
            if let top = lookup(readingKatakana: prefix, leftContext: leftContext).first {
                let remainder = String(chars[prefixLen..<chars.count])
                return (prefix, top.surface, remainder)
            }
        }
        return nil
    }

    public func flushToDisk() throws {
        guard let url = storageURL else { return }
        lock.lock()
        let snap = snapshot
        lock.unlock()
        try Self.saveCompressed(snapshot: snap, to: url)
    }

    // MARK: - Internal Helpers

    private static func contextKey(leftContext: String, readingKatakana: String) -> String? {
        let trimmed = leftContext.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let suffix = String(trimmed.suffix(2))
        return "\(suffix)\t\(readingKatakana)"
    }

    private func upsert(
        into table: inout [String: [HistoryEntry]],
        key: String,
        surface: String,
        wasRangeAdjusted: Bool,
        now: TimeInterval
    ) {
        var list = table[key] ?? []
        if let idx = list.firstIndex(where: { $0.surface == surface }) {
            list[idx].count += 1
            list[idx].lastUsed = now
            if wasRangeAdjusted {
                list[idx].wasRangeAdjusted = true
            }
        } else {
            list.append(HistoryEntry(surface: surface, count: 1, lastUsed: now, wasRangeAdjusted: wasRangeAdjusted))
        }
        list.sort { lhs, rhs in
            if lhs.lastUsed != rhs.lastUsed {
                return lhs.lastUsed > rhs.lastUsed
            }
            return lhs.count > rhs.count
        }
        if list.count > maxEntriesPerReading {
            list.removeSubrange(maxEntriesPerReading..<list.count)
        }
        table[key] = list
    }

    private func pruneIfNeededLocked() {
        if snapshot.unigrams.count > maxReadings {
            let sortedKeys = snapshot.unigrams.keys.sorted { a, b in
                let la = snapshot.unigrams[a]?.first?.lastUsed ?? 0
                let lb = snapshot.unigrams[b]?.first?.lastUsed ?? 0
                return la > lb
            }
            for key in sortedKeys.dropFirst(maxReadings) {
                snapshot.unigrams.removeValue(forKey: key)
                snapshot.rangeLearnedReadings.remove(key)
            }
        }
        if snapshot.bigrams.count > maxReadings * 2 {
            let sortedKeys = snapshot.bigrams.keys.sorted { a, b in
                let la = snapshot.bigrams[a]?.first?.lastUsed ?? 0
                let lb = snapshot.bigrams[b]?.first?.lastUsed ?? 0
                return la > lb
            }
            for key in sortedKeys.dropFirst(maxReadings * 2) {
                snapshot.bigrams.removeValue(forKey: key)
            }
        }
    }

    private func load(from url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            let compressed = try Data(contentsOf: url)
            let decompressed = try (compressed as NSData).decompressed(using: .lzfse) as Data
            let decoded = try JSONDecoder().decode(Snapshot.self, from: decompressed)
            lock.lock()
            self.snapshot = decoded
            lock.unlock()
        } catch {
            // Ignore corrupted history file and start clean
        }
    }

    private static func saveCompressed(snapshot: Snapshot, to url: URL) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let json = try JSONEncoder().encode(snapshot)
        let compressed = try (json as NSData).compressed(using: .lzfse) as Data
        try compressed.write(to: url, options: [.atomic])
    }
}
