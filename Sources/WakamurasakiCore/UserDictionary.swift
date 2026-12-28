import Foundation

public enum DictionaryCategory: String, Codable, CaseIterable, Sendable {
    case surname = "姓"
    case givenName = "名"
    case personName = "人名"
    case properNoun = "固有名詞"
    case general = "一般"

    public var isPersonRelated: Bool {
        switch self {
        case .surname, .givenName, .personName:
            return true
        case .properNoun, .general:
            return false
        }
    }

    /// Parses Japanese / Google-IME / ATOK / macOS POS labels into `DictionaryCategory`.
    public static func parse(_ raw: String) -> DictionaryCategory {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return .general }
        if trimmed == "姓" || trimmed.contains("姓") || trimmed.contains("苗字") || trimmed.lowercased() == "surname" {
            return .surname
        }
        if trimmed == "名" || (trimmed.contains("名") && !trimmed.contains("人名") && !trimmed.contains("固有名") && !trimmed.contains("名詞")) || trimmed.lowercased() == "given" {
            return .givenName
        }
        if trimmed.contains("人名") || trimmed.lowercased() == "person" || trimmed.lowercased() == "name" {
            return .personName
        }
        if trimmed.contains("固有") || trimmed.contains("地名") || trimmed.contains("組織") || trimmed.lowercased() == "proper" {
            return .properNoun
        }
        return .general
    }
}

public struct UserDictionaryEntry: Equatable, Hashable, Codable, Sendable {
    /// Reading stored in normalized Hiragana for human-friendly display
    public let readingHiragana: String
    /// Reading normalized to Katakana for conversion engine matching
    public let readingKatakana: String
    /// Target converted surface string (e.g. "小鳥遊", "悠太")
    public let surface: String
    /// Word category (e.g. `.surname`, `.givenName`, `.personName`, `.properNoun`, `.general`)
    public let category: DictionaryCategory
    /// Optional note/comment
    public let comment: String

    public init?(reading: String, surface: String, category: DictionaryCategory = .general, comment: String = "") {
        let cleanReading = reading.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanSurface = surface.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanReading.isEmpty, !cleanSurface.isEmpty else { return nil }

        self.readingHiragana = RomajiComposer.katakanaToHiragana(cleanReading)
        self.readingKatakana = RomajiComposer.hiraganaToKatakana(cleanReading)
        self.surface = cleanSurface
        self.category = category
        self.comment = comment.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// High-speed TSV-backed User Dictionary supporting:
/// - Automatic mtime-based hot reload whenever `user_dictionary.tsv` is edited externally
/// - Compatible with Google日本語入力 / macOS / ATOK TSV exports (`よみ<TAB>単語<TAB>品詞<TAB>コメント`)
/// - Smart Japanese person-name composition:
///   - `姓 + 名` full-name chaining (`たかなし` + `ゆうた` -> `小鳥遊悠太`)
///   - Person name + honorifics (`さん`, `様`, `くん`, `ちゃん`, `先生`, `氏`) even for short 2-kana names
///   - Phrase-embedded spans stitched seamlessly with `ZenzEngine` contextual neural conversion
public final class UserDictionary: @unchecked Sendable {
    public struct CompoundPlan: Equatable, Sendable {
        public let prefixKatakana: String
        public let dictionarySurface: String
        public let suffixKatakana: String
        /// True when confident enough to rank ahead of the unassisted neural top-1 candidate
        public let highConfidence: Bool
    }

    public let fileURL: URL?
    private let lock = NSLock()
    private var allEntries: [UserDictionaryEntry] = []
    private var byReading: [String: [UserDictionaryEntry]] = [:]
    private var lastLoadedModDate: Date?

    private static let honorificPrefixes: [String] = [
        "センセイ", "チャン", "サン", "サマ", "クン", "ドノ", "シ"
    ]

    public init(fileURL: URL? = UserDictionary.defaultDictionaryURL()) {
        self.fileURL = fileURL
        if let url = fileURL {
            Self.ensureStarterFileExists(at: url)
            reloadIfNeeded(force: true)
        }
    }

    public static func defaultDictionaryURL() -> URL? {
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return appSupport
            .appendingPathComponent("Wakamurasaki", isDirectory: true)
            .appendingPathComponent("user_dictionary.tsv")
    }

    public var entries: [UserDictionaryEntry] {
        reloadIfNeeded(force: false)
        lock.lock()
        defer { lock.unlock() }
        return allEntries
    }

    // MARK: - CRUD & Hot Reload

    public func reloadIfNeeded(force: Bool = false) {
        guard let url = fileURL else { return }
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return }

        let attrs = try? fm.attributesOfItem(atPath: url.path)
        let modDate = attrs?[.modificationDate] as? Date

        lock.lock()
        let unchanged = !force && (modDate != nil && modDate == lastLoadedModDate)
        lock.unlock()
        if unchanged { return }

        guard let content = try? String(contentsOf: url, encoding: .utf8) else { return }
        let parsed = Self.parseTSV(content)

        lock.lock()
        rebuildIndexLocked(with: parsed)
        lastLoadedModDate = modDate
        lock.unlock()
    }

    public func addEntry(_ entry: UserDictionaryEntry) throws {
        reloadIfNeeded(force: false)
        lock.lock()
        if !allEntries.contains(where: { $0.readingKatakana == entry.readingKatakana && $0.surface == entry.surface && $0.category == entry.category }) {
            allEntries.append(entry)
            rebuildIndexLocked(with: allEntries)
        }
        let snapshot = allEntries
        lock.unlock()
        try saveEntries(snapshot)
    }

    public func removeEntry(at index: Int) throws {
        reloadIfNeeded(force: false)
        lock.lock()
        guard index >= 0 && index < allEntries.count else {
            lock.unlock()
            return
        }
        allEntries.remove(at: index)
        rebuildIndexLocked(with: allEntries)
        let snapshot = allEntries
        lock.unlock()
        try saveEntries(snapshot)
    }

    public func replaceAllEntries(_ newEntries: [UserDictionaryEntry]) throws {
        lock.lock()
        rebuildIndexLocked(with: newEntries)
        lock.unlock()
        try saveEntries(newEntries)
    }

    // MARK: - Matching & Person-Name Chaining

    /// Returns direct matches for `readingKatakana`, including exact single-entry matches
    /// AND exact `姓 + 名` full-name concatenations (e.g. `タカナシ` + `ユウタ` -> `小鳥遊悠太`).
    public func lookupExactOrFullName(readingKatakana: String) -> [ZenzCandidate] {
        guard !readingKatakana.isEmpty else { return [] }
        reloadIfNeeded(force: false)

        lock.lock()
        let index = byReading
        lock.unlock()
        if index.isEmpty { return [] }

        var results: [ZenzCandidate] = []
        var seen = Set<String>()

        // 1. Exact single entry matches
        if let exactList = index[readingKatakana] {
            for (offset, item) in exactList.enumerated() where !seen.contains(item.surface) {
                seen.insert(item.surface)
                results.append(ZenzCandidate(surface: item.surface, score: 50.0 - Float(offset) * 0.1, source: .userDictionary))
            }
        }

        // 2. Exact `姓 + 名` (or `人名 + 名` / `姓 + 人名`) full-name match
        let chars = Array(readingKatakana)
        if chars.count >= 2 {
            for split in 1..<chars.count {
                let leftKata = String(chars[0..<split])
                let rightKata = String(chars[split..<chars.count])
                guard let leftEntries = index[leftKata], let rightEntries = index[rightKata] else {
                    continue
                }
                for l in leftEntries where (l.category == .surname || l.category == .personName) {
                    for r in rightEntries where (r.category == .givenName || r.category == .personName) {
                        let fullName = l.surface + r.surface
                        if !seen.contains(fullName) {
                            seen.insert(fullName)
                            results.append(ZenzCandidate(surface: fullName, score: 49.0, source: .userDictionary))
                        }
                    }
                }
            }
        }

        return results
    }

    /// Finds embedded dictionary / person-name spans inside a longer clause or sentence
    /// (e.g. `"キョウタカナシユウタサンニアッタ"` -> prefix `"キョウ"`, dict `"小鳥遊悠太"`, suffix `"サンニアッタ"`),
    /// carefully guarding short 1-2 kana entries so common words like `"毎日"` (`まいにち`) are never hijacked.
    public func planEmbeddedCompounds(in readingKatakana: String, maxPlans: Int = 2) -> [CompoundPlan] {
        let chars = Array(readingKatakana)
        guard chars.count >= 3 else { return [] }
        reloadIfNeeded(force: false)

        lock.lock()
        let index = byReading
        lock.unlock()
        if index.isEmpty { return [] }

        struct SpanCandidate {
            let start: Int
            let end: Int
            let surface: String
            let isFullNamePair: Bool
            let isPerson: Bool
            let priority: Int
        }

        var spans: [SpanCandidate] = []
        let n = chars.count

        for start in 0..<n {
            for end in (start + 1)...n {
                let len = end - start
                // Exclude full-string match (already handled by `lookupExactOrFullName`)
                if len == n { continue }
                let subKata = String(chars[start..<end])
                let remainderAfter = String(chars[end..<n])
                let followedByHonorific = Self.startsWithHonorific(remainderAfter)

                // Check chained `姓 + 名` span `[start..<end]`
                if len >= 2 {
                    for mid in (start + 1)..<end {
                        let lKata = String(chars[start..<mid])
                        let rKata = String(chars[mid..<end])
                        if let lList = index[lKata], let rList = index[rKata] {
                            for l in lList where (l.category == .surname || l.category == .personName) {
                                for r in rList where (r.category == .givenName || r.category == .personName) {
                                    // Avoid matching two ultra-short 1-char pieces inside unrelated words unless at start or before honorific
                                    if len >= 3 || start == 0 || followedByHonorific {
                                        let prio = len * 10 + 25 + (followedByHonorific ? 15 : 0) + (start == 0 ? 5 : 0)
                                        spans.append(
                                            SpanCandidate(
                                                start: start,
                                                end: end,
                                                surface: l.surface + r.surface,
                                                isFullNamePair: true,
                                                isPerson: true,
                                                priority: prio
                                            )
                                        )
                                    }
                                }
                            }
                        }
                    }
                }

                // Check single dictionary entry span `[start..<end]`
                guard let entries = index[subKata] else { continue }
                for entry in entries {
                    // Guard against short 1-2 kana false positives inside unrelated words (like "まい" in "まいにち"):
                    // - Length 1: skip inside compounds (exact conversion or `姓+名` still works!)
                    // - Length 2: ONLY trigger if followed by a person honorific ("まいさん", "けんくん")
                    //             OR if non-person properNoun/general explicitly at start with length >= 3
                    if len == 1 {
                        continue
                    }
                    if len == 2 {
                        guard entry.category.isPersonRelated && followedByHonorific else {
                            continue
                        }
                    }
                    let prio = len * 10
                        + (followedByHonorific && entry.category.isPersonRelated ? 18 : 0)
                        + (start == 0 ? 6 : 0)
                        + (entry.category != .general ? 4 : 0)
                    spans.append(
                        SpanCandidate(
                            start: start,
                            end: end,
                            surface: entry.surface,
                            isFullNamePair: false,
                            isPerson: entry.category.isPersonRelated,
                            priority: prio
                        )
                    )
                }
            }
        }

        guard !spans.isEmpty else { return [] }
        spans.sort { lhs, rhs in
            if lhs.priority != rhs.priority { return lhs.priority > rhs.priority }
            return (lhs.end - lhs.start) > (rhs.end - rhs.start)
        }

        var plans: [CompoundPlan] = []
        var seenKey = Set<String>()

        for sp in spans {
            let prefix = String(chars[0..<sp.start])
            let suffix = String(chars[sp.end..<n])
            let key = "\(prefix)|\(sp.surface)|\(suffix)"
            guard !seenKey.contains(key) else { continue }
            seenKey.insert(key)

            let spanLen = sp.end - sp.start
            let highConf = sp.isFullNamePair
                || spanLen >= 4
                || (spanLen >= 3 && (sp.start == 0 || sp.isPerson))
                || (sp.isPerson && Self.startsWithHonorific(suffix))

            plans.append(
                CompoundPlan(
                    prefixKatakana: prefix,
                    dictionarySurface: sp.surface,
                    suffixKatakana: suffix,
                    highConfidence: highConf
                )
            )
            if plans.count >= maxPlans {
                break
            }
        }

        return plans
    }

    // MARK: - TSV Parsing & Serialization

    public static func parseTSV(_ content: String) -> [UserDictionaryEntry] {
        var parsed: [UserDictionaryEntry] = []
        for rawLine in content.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix("//") {
                continue
            }
            let cols: [String]
            if line.contains("\t") {
                cols = line.components(separatedBy: "\t")
            } else {
                cols = line.split(whereSeparator: \.isWhitespace).map(String.init)
            }
            guard cols.count >= 2 else { continue }
            let reading = cols[0]
            let surface = cols[1]
            let category = cols.count >= 3 ? DictionaryCategory.parse(cols[2]) : .general
            let comment = cols.count >= 4 ? cols[3] : ""
            if let entry = UserDictionaryEntry(reading: reading, surface: surface, category: category, comment: comment) {
                parsed.append(entry)
            }
        }
        return parsed
    }

    public static func serializeTSV(_ entries: [UserDictionaryEntry]) -> String {
        var lines: [String] = [
            "# 若紫 (Wakamurasaki) ユーザー辞書",
            "# 書式: よみ<TAB>表記<TAB>カテゴリ(姓 / 名 / 人名 / 固有名詞 / 一般)<TAB>メモ(任意)",
            "# Google日本語入力・macOS・ATOK形式のTSVもそのまま貼り付け可能です。保存すると即座に反映されます。",
            ""
        ]
        for entry in entries {
            if entry.comment.isEmpty {
                lines.append("\(entry.readingHiragana)\t\(entry.surface)\t\(entry.category.rawValue)")
            } else {
                lines.append("\(entry.readingHiragana)\t\(entry.surface)\t\(entry.category.rawValue)\t\(entry.comment)")
            }
        }
        lines.append("")
        return lines.joined(separator: "\n")
    }

    private func rebuildIndexLocked(with list: [UserDictionaryEntry]) {
        self.allEntries = list
        var map: [String: [UserDictionaryEntry]] = [:]
        for item in list {
            map[item.readingKatakana, default: []].append(item)
        }
        self.byReading = map
    }

    private func saveEntries(_ list: [UserDictionaryEntry]) throws {
        guard let url = fileURL else { return }
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let text = Self.serializeTSV(list)
        try text.write(to: url, atomically: true, encoding: .utf8)
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        lock.lock()
        lastLoadedModDate = attrs?[.modificationDate] as? Date
        lock.unlock()
    }

    private static func ensureStarterFileExists(at url: URL) {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: url.path) else { return }
        let dir = url.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let starter = serializeTSV([])
        try? starter.write(to: url, atomically: true, encoding: .utf8)
    }

    private static func startsWithHonorific(_ katakana: String) -> Bool {
        for h in honorificPrefixes where katakana.hasPrefix(h) {
            return true
        }
        return false
    }
}
