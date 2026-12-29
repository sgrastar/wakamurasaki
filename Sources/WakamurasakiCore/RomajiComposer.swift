import Foundation

public struct KanaSegment: Equatable, Sendable {
    public let hiragana: String
    public let katakana: String
    /// Half-open range of indices in the underlying `RomajiComposer.entries` array
    public let rawRange: Range<Int>
    /// True if this segment is still an unconfirmed trailing consonant cluster (e.g. `"k"`, `"sh"`)
    public let isPendingRomaji: Bool
}

/// US-keyboard specialized Romaji composer supporting:
/// - Mid-string cursor movement & seamless Romaji reconnection ("ローマ字入力失敗して戻った時、途中から繋げられる")
/// - Both Kana-unit editing (Left/Right/Backspace) and raw Romaji-letter editing (Option+Left/Right/Backspace)
/// - Inline typo normalization (`m` before `b/p/m` -> `ん`, triple consonants -> `っ`, `sht` -> `した`, etc.)
/// - Typo-rescue alternate Katakana reading generation (`annai` -> `アンナイ`, missing `u`/`o`, vowel swaps)
public struct RomajiComposer: Sendable {
    public struct Entry: Equatable, Sendable {
        public let character: Character
        /// When true (e.g. entered via Shift+Letter inline English span), character bypasses Romaji->Kana conversion.
        public let isLiteralASCII: Bool

        public init(_ character: Character, isLiteralASCII: Bool = false) {
            self.character = character
            self.isLiteralASCII = isLiteralASCII
        }
    }

    public private(set) var entries: [Entry] = []
    /// Cursor index within `entries` (`0...entries.count`)
    public private(set) var rawCursor: Int = 0
    /// Whether subsequent letters should be treated as an inline ASCII word (activated by Shift+Letter)
    public var isInInlineASCIISpan: Bool = false

    public init() {}

    public var isEmpty: Bool {
        entries.isEmpty
    }

    public var rawString: String {
        String(entries.map(\.character))
    }

    public mutating func clear() {
        entries.removeAll(keepingCapacity: true)
        rawCursor = 0
        isInInlineASCIISpan = false
    }

    /// Inserts a typed character at `rawCursor`.
    /// When any letter is inserted adjacent to an unconfirmed consonant (e.g. inserting `"o"` into `"k|to"`
    /// or `"y"` into `"k|a"`), dynamic re-parsing automatically connects them into `"こと"` / `"きゃ"`.
    public mutating func insert(_ ch: Character, forceLiteralASCII: Bool = false) {
        let literal: Bool
        if forceLiteralASCII {
            literal = true
        } else if ch.isASCII && ch.isUppercase {
            isInInlineASCIISpan = true
            literal = true
        } else if isInInlineASCIISpan {
            if ch.isASCII && (ch.isLetter || ch.isNumber || ch == "_" || ch == "-" || ch == ".") {
                literal = true
            } else {
                isInInlineASCIISpan = false
                literal = false
            }
        } else {
            literal = false
        }

        let storedChar = literal ? ch : Character(ch.lowercased())
        entries.insert(Entry(storedChar, isLiteralASCII: literal), at: rawCursor)
        rawCursor += 1
    }

    public mutating func endInlineASCIISpan() {
        isInInlineASCIISpan = false
    }

    /// Deletes one raw Romaji character before the cursor (`Option+Backspace`),
    /// allowing `"か"` (`"ka"`) -> `"k"` so typing `"ya"` immediately forms `"きゃ"`.
    @discardableResult
    public mutating func deleteBackwardRawCharacter() -> Bool {
        guard rawCursor > 0 else { return false }
        rawCursor -= 1
        entries.remove(at: rawCursor)
        if entries.isEmpty { isInInlineASCIISpan = false }
        return true
    }

    /// Deletes the kana/pending segment immediately preceding `rawCursor` (standard `Backspace`).
    /// If `rawCursor` is inside a multi-letter romaji syllable, deletes from the start of that syllable up to `rawCursor`.
    @discardableResult
    public mutating func deleteBackwardSegment() -> Bool {
        guard rawCursor > 0 else { return false }
        let segs = segments(finalizeTrailingN: false, allowTransposition: false)
        if let seg = segs.last(where: { $0.rawRange.lowerBound < rawCursor }) {
            let removeStart = seg.rawRange.lowerBound
            let removeEnd = min(seg.rawRange.upperBound, rawCursor)
            entries.removeSubrange(removeStart..<removeEnd)
            rawCursor = removeStart
            if entries.isEmpty { isInInlineASCIISpan = false }
            return true
        }
        return deleteBackwardRawCharacter()
    }

    /// Moves cursor left by one parsed segment (standard `Left Arrow`).
    public mutating func moveCursorLeftSegment() {
        guard rawCursor > 0 else { return }
        let segs = segments(finalizeTrailingN: false, allowTransposition: false)
        if let seg = segs.last(where: { $0.rawRange.lowerBound < rawCursor }) {
            rawCursor = seg.rawRange.lowerBound
        } else {
            rawCursor -= 1
        }
        isInInlineASCIISpan = false
    }

    /// Moves cursor right by one parsed segment (standard `Right Arrow`).
    public mutating func moveCursorRightSegment() {
        guard rawCursor < entries.count else { return }
        let segs = segments(finalizeTrailingN: false, allowTransposition: false)
        if let seg = segs.first(where: { $0.rawRange.upperBound > rawCursor }) {
            rawCursor = seg.rawRange.upperBound
        } else {
            rawCursor += 1
        }
        isInInlineASCIISpan = false
    }

    /// Moves cursor left by a single raw Romaji letter (`Option+Left Arrow`), e.g. `"ka|"` -> `"k|a"`.
    public mutating func moveCursorLeftRaw() {
        if rawCursor > 0 {
            rawCursor -= 1
            isInInlineASCIISpan = false
        }
    }

    /// Moves cursor right by a single raw Romaji letter (`Option+Right Arrow`), e.g. `"k|a"` -> `"ka|"`.
    public mutating func moveCursorRightRaw() {
        if rawCursor < entries.count {
            rawCursor += 1
            isInInlineASCIISpan = false
        }
    }

    // MARK: - Rendering & Segmentation

    /// Display Hiragana text (with any unconfirmed romaji consonants shown inline) and UTF-16 cursor offset.
    public func composedDisplay(finalizeTrailingN: Bool = false) -> (text: String, utf16Cursor: Int) {
        let segs = segments(finalizeTrailingN: finalizeTrailingN)
        var text = String()
        var cursorUTF16: Int?

        for seg in segs {
            if cursorUTF16 == nil {
                if rawCursor <= seg.rawRange.lowerBound {
                    cursorUTF16 = text.utf16.count
                } else if rawCursor < seg.rawRange.upperBound {
                    // Cursor sits mid-syllable (via Option+Left): show raw romaji split or place cursor at start of syllable
                    cursorUTF16 = text.utf16.count
                }
            }
            text.append(seg.hiragana)
        }
        let finalCursor = cursorUTF16 ?? text.utf16.count
        return (text, finalCursor)
    }

    /// Full Hiragana string suitable for committing or F6 conversion (finalizes trailing `n` -> `ん`).
    public func hiraganaString(finalizeTrailingN: Bool = true) -> String {
        segments(finalizeTrailingN: finalizeTrailingN).map(\.hiragana).joined()
    }

    /// Full Katakana reading string suitable for `zenz-v3.5-xsmall` (`\uEE00...\uEE01`).
    public func katakanaReading(finalizeTrailingN: Bool = true) -> String {
        segments(finalizeTrailingN: finalizeTrailingN).map(\.katakana).joined()
    }

    /// Generates 1-2 high-plausibility typo-rescued Katakana readings when the raw Romaji
    /// contains common fast-typing slips (e.g. `annai` -> `アンナイ`, `kyto` -> `キョウト`,
    /// `deshta` -> handled inline, swapped trailing vowel `ou`/`uo`, stray consonant drop).
    public func typoRescueReadings(primaryKatakana: String) -> [String] {
        guard !entries.isEmpty, entries.allSatisfy({ !$0.isLiteralASCII }) else {
            return []
        }
        let raw = rawString
        var candidates: [String] = []

        func addVariant(_ modifiedRaw: String) {
            guard modifiedRaw != raw else { return }
            var temp = RomajiComposer()
            for ch in modifiedRaw {
                temp.insert(ch)
            }
            // Only keep variants that leave no stray unparsed single ASCII consonants
            let segs = temp.segments(finalizeTrailingN: true)
            guard segs.allSatisfy({ !$0.isPendingRomaji }) else { return }
            let kata = segs.map(\.katakana).joined()
            if !kata.isEmpty && kata != primaryKatakana && !candidates.contains(kata) {
                candidates.append(kata)
            }
        }

        // 1. `nn` + vowel slip -> `nnn` + vowel (e.g. "annai" -> "annnai" = アンナイ, "kinnen" -> "kinnnen" = キンネン)
        if let nnFix = Self.replaceNNBeforeVowel(in: raw) {
            addVariant(nnFix)
        }

        // 2. Missing vowel in common clusters (`kyt` -> `kyout`, `kyk` -> `kyouk`, `shtm` -> `shitm`, `msn` -> `masen`)
        let commonClusterRepairs: [(String, String)] = [
            ("kyto", "kyouto"),
            ("kyka", "kyouka"),
            ("kysa", "kyousa"),
            ("tkou", "toukyou"),
            ("toukyo", "toukyou"),
            ("arigatu", "arigatou"),
            ("ohayuo", "ohayou"),
            ("shta", "shita"),
            ("shte", "shite"),
            ("shti", "shiti"),
            ("mashta", "mashita"),
            ("deshta", "deshita"),
            ("kudasai", "kudasai"),
            ("kudasi", "kudasai"),
            ("onegai", "onegai"),
            ("onegi", "onegai")
        ]
        for (typo, fixed) in commonClusterRepairs where raw.contains(typo) {
            addVariant(raw.replacingOccurrences(of: typo, with: fixed))
        }

        // 3. Adjacent vowel+consonant transposition causing a dangling consonant (e.g. "kayku" -> "kyaku", "saykai" -> "syakai")
        if segments(finalizeTrailingN: true).contains(where: \.isPendingRomaji) || raw.contains("ay") || raw.contains("uy") || raw.contains("oy") {
            let transpositions: [(String, String)] = [
                ("kay", "kya"), ("gay", "gya"), ("say", "sya"), ("zay", "zya"),
                ("tay", "tya"), ("nay", "nya"), ("hay", "hya"), ("bay", "bya"),
                ("pay", "pya"), ("may", "mya"), ("ray", "rya"),
                ("koy", "kyo"), ("soy", "syo"), ("toy", "tyo"), ("hoy", "hyo"), ("roy", "ryo"),
                ("kuy", "kyu"), ("suy", "syu"), ("tuy", "tyu"), ("ruy", "ryu")
            ]
            for (bad, good) in transpositions where raw.contains(bad) {
                addVariant(raw.replacingOccurrences(of: bad, with: good))
            }
        }

        // 4. Stray unparsed consonant removal if a finger brushed an extra consonant (e.g. "kashikomarixmasu")
        let parsed = segments(finalizeTrailingN: true)
        if parsed.contains(where: \.isPendingRomaji) {
            let cleanedKata = parsed.filter { !$0.isPendingRomaji }.map(\.katakana).joined()
            if !cleanedKata.isEmpty && cleanedKata != primaryKatakana && !candidates.contains(cleanedKata) {
                candidates.append(cleanedKata)
            }
        }

        return Array(candidates.prefix(2))
    }

    private static func replaceNNBeforeVowel(in text: String) -> String? {
        let chars = Array(text)
        guard chars.count >= 3 else { return nil }
        let vowels: Set<Character> = ["a", "i", "u", "e", "o", "y"]
        var out: [Character] = []
        var changed = false
        var i = 0
        while i < chars.count {
            if i + 2 < chars.count,
               chars[i] == "n",
               chars[i + 1] == "n",
               chars[i + 2] != "n",
               vowels.contains(chars[i + 2]),
               (i == 0 || chars[i - 1] != "n") {
                out.append("n")
                out.append("n")
                out.append("n")
                changed = true
                i += 2
            } else {
                out.append(chars[i])
                i += 1
            }
        }
        return changed ? String(out) : nil
    }

    // MARK: - Core Romaji Parser

    private struct WorkingEntry {
        var character: Character
        var isLiteralASCII: Bool
        var rawStart: Int
        var rawEnd: Int
    }

    /// Non-destructively repairs reversed keystroke orders around stranded consonants
    /// (e.g. `"ot" -> "to" (と)`, `"ak" -> "ka" (か)`, `"ok" -> "ko" (こ)`, `"otki" -> "toki" (とき)`,
    /// `"koot" -> "koto" (こと)`, `"deus" -> "desu" (です)`, `"ykou" -> "kyou" (きょう)`)
    /// without mutating `entries`, so continuing `"o" -> "ot" -> "oto" (音)` or `"otsukare" (お疲れ)` works untouched.
    private func normalizedWorkingEntries(finalizeTrailing: Bool, allowTransposition: Bool) -> [WorkingEntry] {
        var items = entries.enumerated().map { idx, e in
            WorkingEntry(character: e.character, isLiteralASCII: e.isLiteralASCII, rawStart: idx, rawEnd: idx + 1)
        }
        guard allowTransposition, items.count >= 2 else { return items }

        let pureVowels: Set<Character> = ["a", "i", "u", "e", "o"]

        func isLowercaseRomajiLetter(_ item: WorkingEntry) -> Bool {
            !item.isLiteralASCII && item.character.isASCII && item.character.isLetter
        }

        func isStrandedConsonant(_ c: Character, at idx: Int, count: Int) -> Bool {
            if idx == count - 1 {
                return finalizeTrailing
            }
            let nextItem = items[idx + 1]
            if !isLowercaseRomajiLetter(nextItem) {
                return true
            }
            let next = nextItem.character
            if pureVowels.contains(next) { return false }
            if c == next { return false } // sokuon e.g. "otto" -> "おっと"
            if c == "t" && next == "c" { return false } // "otcha" -> "おっちゃ"
            if Self.validRomajiPrefixes.contains(String([c, next])) { return false } // "otsu", "ocha", "oshi", "okya"
            return true
        }

        func swapItems(_ a: Int, _ b: Int) {
            let minStart = min(items[a].rawStart, items[b].rawStart)
            let maxEnd = max(items[a].rawEnd, items[b].rawEnd)
            items.swapAt(a, b)
            items[a].rawStart = minStart
            items[a].rawEnd = maxEnd
            items[b].rawStart = minStart
            items[b].rawEnd = maxEnd
        }

        var idx = 0
        while idx < items.count {
            // 1. Digraph/palatalized leading reversal: `C2 + C1 + V -> C1 + C2 + V` (e.g. "ykou" -> "kyou", "hsi" -> "shi", "stu" -> "tsu")
            if idx + 2 < items.count,
               isLowercaseRomajiLetter(items[idx]),
               isLowercaseRomajiLetter(items[idx + 1]),
               isLowercaseRomajiLetter(items[idx + 2]) {
                let c2 = items[idx].character
                let c1 = items[idx + 1].character
                let v = items[idx + 2].character
                let prevCanAttach = idx > 0 && isLowercaseRomajiLetter(items[idx - 1])
                    && !pureVowels.contains(items[idx - 1].character)
                    && items[idx - 1].character != "n"
                if !prevCanAttach,
                   (c2 == "y" || c2 == "h" || c2 == "s"),
                   !pureVowels.contains(c1),
                   pureVowels.contains(v),
                   c2 != c1,
                   !Self.validRomajiPrefixes.contains(String([c2, c1])),
                   Self.romajiMap[String([c1, c2, v])] != nil {
                    swapItems(idx, idx + 1)
                    idx += 3
                    continue
                }
            }

            // 2. Digraph/palatalized trailing reversal: `C1 + V + C2 -> C1 + C2 + V` (e.g. "kay" -> "kya", "koy" -> "kyo", "sih" -> "shi", "tus" -> "tsu")
            if idx + 2 < items.count,
               isLowercaseRomajiLetter(items[idx]),
               isLowercaseRomajiLetter(items[idx + 1]),
               isLowercaseRomajiLetter(items[idx + 2]) {
                let c1 = items[idx].character
                let v = items[idx + 1].character
                let c2 = items[idx + 2].character
                if !pureVowels.contains(c1),
                   c1 != "n",
                   pureVowels.contains(v),
                   (c2 == "y" || c2 == "h" || c2 == "s"),
                   Self.romajiMap[String([c1, c2, v])] != nil,
                   isStrandedConsonant(c2, at: idx + 2, count: items.count) {
                    swapItems(idx + 1, idx + 2)
                    idx += 3
                    continue
                }
            }

            // 3. Basic vowel + consonant reversal: `V + C -> C + V` (e.g. "ot" -> "to", "ak" -> "ka", "ok" -> "ko", "otki" -> "toki", "deus" -> "desu")
            if idx + 1 < items.count,
               isLowercaseRomajiLetter(items[idx]),
               isLowercaseRomajiLetter(items[idx + 1]) {
                let v = items[idx].character
                let c = items[idx + 1].character
                if pureVowels.contains(v), !pureVowels.contains(c), c != "n" {
                    let isStandaloneVowel: Bool
                    if idx == 0 {
                        isStandaloneVowel = true
                    } else if !isLowercaseRomajiLetter(items[idx - 1]) {
                        isStandaloneVowel = true
                    } else if pureVowels.contains(items[idx - 1].character) {
                        isStandaloneVowel = true
                    } else if items[idx - 1].character == "n" && idx >= 2 && isLowercaseRomajiLetter(items[idx - 2]) && items[idx - 2].character == "n" {
                        isStandaloneVowel = true // after "nn" (ん)
                    } else {
                        isStandaloneVowel = false
                    }

                    if isStandaloneVowel,
                       Self.romajiMap[String([c, v])] != nil,
                       isStrandedConsonant(c, at: idx + 1, count: items.count) {
                        swapItems(idx, idx + 1)
                        idx += 2
                        continue
                    }
                }
            }

            idx += 1
        }
        return items
    }

    public func segments(finalizeTrailingN: Bool, allowTransposition: Bool = true) -> [KanaSegment] {
        let items = normalizedWorkingEntries(finalizeTrailing: finalizeTrailingN, allowTransposition: allowTransposition)
        var result: [KanaSegment] = []
        let count = items.count
        var i = 0

        func rangeOf(_ start: Int, _ end: Int) -> Range<Int> {
            let lo = items[start].rawStart
            let hi = items[end - 1].rawEnd
            return min(lo, hi)..<max(lo + 1, hi)
        }

        while i < count {
            // 1. Literal ASCII span (e.g. Shift+Letter inline English)
            if items[i].isLiteralASCII {
                var j = i + 1
                while j < count && items[j].isLiteralASCII {
                    j += 1
                }
                let str = String(items[i..<j].map(\.character))
                result.append(KanaSegment(hiragana: str, katakana: str, rawRange: rangeOf(i, j), isPendingRomaji: false))
                i = j
                continue
            }

            let ch = items[i].character

            // 2. Punctuation / digits / non-letters
            if let punct = Self.punctuationTable[ch] {
                result.append(KanaSegment(hiragana: punct, katakana: punct, rawRange: rangeOf(i, i + 1), isPendingRomaji: false))
                i += 1
                continue
            }
            if !ch.isASCII || !ch.isLetter {
                let s = String(ch)
                result.append(KanaSegment(hiragana: s, katakana: s, rawRange: rangeOf(i, i + 1), isPendingRomaji: false))
                i += 1
                continue
            }

            // 3. Typo-friendly `m` before `b`, `p`, `m` -> `ん` (e.g. "shimbun" -> "しんぶん", "sampo" -> "さんぽ")
            if ch == "m", i + 1 < count, !items[i + 1].isLiteralASCII {
                let next = items[i + 1].character
                if next == "b" || next == "p" || next == "m" {
                    result.append(KanaSegment(hiragana: "ん", katakana: "ン", rawRange: rangeOf(i, i + 1), isPendingRomaji: false))
                    i += 1
                    continue
                }
            }

            // 4. `n` rules (`nn` -> `ん`, `n'` -> `ん`, `n` + non-vowel/non-y -> `ん`, trailing `n` when finalized -> `ん`)
            if ch == "n" {
                if i + 1 < count && !items[i + 1].isLiteralASCII {
                    let next = items[i + 1].character
                    if next == "'" {
                        result.append(KanaSegment(hiragana: "ん", katakana: "ン", rawRange: rangeOf(i, i + 2), isPendingRomaji: false))
                        i += 2
                        continue
                    }
                    if next == "n" {
                        result.append(KanaSegment(hiragana: "ん", katakana: "ン", rawRange: rangeOf(i, i + 2), isPendingRomaji: false))
                        i += 2
                        continue
                    }
                    if !Self.vowelsAndY.contains(next) {
                        result.append(KanaSegment(hiragana: "ん", katakana: "ン", rawRange: rangeOf(i, i + 1), isPendingRomaji: false))
                        i += 1
                        continue
                    }
                } else if finalizeTrailingN {
                    result.append(KanaSegment(hiragana: "ん", katakana: "ン", rawRange: rangeOf(i, i + 1), isPendingRomaji: false))
                    i += 1
                    continue
                }
            }

            // 5. Fast-typing typo rescue: `sh` + consonant (like `t` in "deshta" / "mashta") -> `し`
            if ch == "s", i + 2 < count,
               !items[i + 1].isLiteralASCII, items[i + 1].character == "h",
               !items[i + 2].isLiteralASCII {
                let third = items[i + 2].character
                if third == "t" || third == "m" || third == "k" || third == "n" {
                    result.append(KanaSegment(hiragana: "し", katakana: "シ", rawRange: rangeOf(i, i + 2), isPendingRomaji: false))
                    i += 2
                    continue
                }
            }

            // 6. Double / Triple consonant sokuon (`っ`), e.g. "kka" -> "っか", accidental triple "kkka" -> single "っか"
            if Self.sokuonConsonants.contains(ch), i + 1 < count, !items[i + 1].isLiteralASCII, items[i + 1].character == ch {
                var runEnd = i + 1
                while runEnd < count && !items[runEnd].isLiteralASCII && items[runEnd].character == ch {
                    runEnd += 1
                }
                if runEnd < count && (runEnd - i) <= 3 {
                    result.append(KanaSegment(hiragana: "っ", katakana: "ッ", rawRange: rangeOf(i, runEnd - 1), isPendingRomaji: false))
                    i = runEnd - 1
                    continue
                } else {
                    result.append(KanaSegment(hiragana: "っ", katakana: "ッ", rawRange: rangeOf(i, i + 1), isPendingRomaji: false))
                    i += 1
                    continue
                }
            }
            // `tch` -> `っち` (e.g. "matcha" -> "まっちゃ")
            if ch == "t", i + 2 < count,
               !items[i + 1].isLiteralASCII, items[i + 1].character == "c",
               !items[i + 2].isLiteralASCII, items[i + 2].character == "h" {
                result.append(KanaSegment(hiragana: "っ", katakana: "ッ", rawRange: rangeOf(i, i + 1), isPendingRomaji: false))
                i += 1
                continue
            }

            // 7. Longest-match Romaji syllable lookup (up to 4 chars)
            var matched = false
            let maxLen = min(4, count - i)
            for len in stride(from: maxLen, through: 1, by: -1) {
                var sliceValid = true
                var key = String()
                key.reserveCapacity(len)
                for offset in 0..<len {
                    if items[i + offset].isLiteralASCII {
                        sliceValid = false
                        break
                    }
                    key.append(items[i + offset].character)
                }
                guard sliceValid else { continue }
                if let pair = Self.romajiMap[key] {
                    result.append(
                        KanaSegment(
                            hiragana: pair.hira,
                            katakana: pair.kata,
                            rawRange: rangeOf(i, i + len),
                            isPendingRomaji: false
                        )
                    )
                    i += len
                    matched = true
                    break
                }
            }
            if matched { continue }

            // 8. Pending prefix check (e.g. trailing `"k"`, `"sh"`, `"ky"`, `"ts"`, `"lt"`)
            var pendingLen = 1
            while i + pendingLen < count,
                  pendingLen < 3,
                  !items[i + pendingLen].isLiteralASCII {
                let candidatePrefix = String(items[i...(i + pendingLen)].map(\.character))
                if Self.validRomajiPrefixes.contains(candidatePrefix) {
                    pendingLen += 1
                } else {
                    break
                }
            }
            let pendingStr = String(items[i..<(i + pendingLen)].map(\.character))
            result.append(
                KanaSegment(
                    hiragana: pendingStr,
                    katakana: pendingStr,
                    rawRange: rangeOf(i, i + pendingLen),
                    isPendingRomaji: true
                )
            )
            i += pendingLen
        }

        return result
    }

    // MARK: - Static Conversion Tables

    private static let vowelsAndY: Set<Character> = ["a", "i", "u", "e", "o", "y"]
    private static let sokuonConsonants: Set<Character> = [
        "b", "c", "d", "f", "g", "h", "j", "k", "l", "m", "p", "q", "r", "s", "t", "v", "w", "x", "y", "z"
    ]

    private static let punctuationTable: [Character: String] = [
        ",": "、",
        ".": "。",
        "/": "・",
        "[": "「",
        "]": "」",
        "-": "ー",
        "~": "〜",
        "!": "！",
        "?": "？",
        ":": "：",
        ";": "；"
    ]

    public static func hiraganaToKatakana(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(text.unicodeScalars.count)
        for s in text.unicodeScalars {
            if s.value >= 0x3041 && s.value <= 0x3096 {
                scalars.append(UnicodeScalar(s.value + 0x60)!)
            } else {
                scalars.append(s)
            }
        }
        return String(scalars)
    }

    public static func katakanaToHiragana(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(text.unicodeScalars.count)
        for s in text.unicodeScalars {
            if s.value >= 0x30A1 && s.value <= 0x30F6 {
                scalars.append(UnicodeScalar(s.value - 0x60)!)
            } else {
                scalars.append(s)
            }
        }
        return String(scalars)
    }

    private struct KanaPair: Sendable {
        let hira: String
        let kata: String
    }

    private static let romajiMap: [String: KanaPair] = {
        let rawHira: [(String, String)] = [
            // Vowels
            ("a", "あ"), ("i", "い"), ("u", "う"), ("e", "え"), ("o", "お"),
            ("yi", "い"), ("wu", "う"), ("whu", "う"),
            // Small vowels
            ("la", "ぁ"), ("li", "ぃ"), ("lu", "ぅ"), ("le", "ぇ"), ("lo", "ぉ"),
            ("xa", "ぁ"), ("xi", "ぃ"), ("xu", "ぅ"), ("xe", "ぇ"), ("xo", "ぉ"),
            ("lyi", "ぃ"), ("xyi", "ぃ"), ("lye", "ぇ"), ("xye", "ぇ"),
            // K / G
            ("ka", "か"), ("ki", "き"), ("ku", "く"), ("ke", "け"), ("ko", "こ"),
            ("ca", "か"), ("cu", "く"), ("co", "こ"), ("qu", "く"),
            ("kya", "きゃ"), ("kyi", "きぃ"), ("kyu", "きゅ"), ("kye", "きぇ"), ("kyo", "きょ"),
            ("kwa", "くぁ"), ("kwi", "くぃ"), ("kwu", "くぅ"), ("kwe", "くぇ"), ("kwo", "くぉ"),
            ("qa", "くぁ"), ("qi", "くぃ"), ("qe", "くぇ"), ("qo", "くぉ"),
            ("ga", "が"), ("gi", "ぎ"), ("gu", "ぐ"), ("ge", "げ"), ("go", "ご"),
            ("gya", "ぎゃ"), ("gyi", "ぎぃ"), ("gyu", "ぎゅ"), ("gye", "ぎぇ"), ("gyo", "ぎょ"),
            ("gwa", "ぐぁ"), ("gwi", "ぐぃ"), ("gwu", "ぐぅ"), ("gwe", "ぐぇ"), ("gwo", "ぐぉ"),
            // S / Z / J
            ("sa", "さ"), ("si", "し"), ("shi", "し"), ("ci", "し"), ("su", "す"), ("se", "せ"), ("ce", "せ"), ("so", "そ"),
            ("sha", "しゃ"), ("shu", "しゅ"), ("she", "しぇ"), ("sho", "しょ"),
            ("sya", "しゃ"), ("syi", "しぃ"), ("syu", "しゅ"), ("sye", "しぇ"), ("syo", "しょ"),
            ("swa", "すぁ"), ("swi", "すぃ"), ("swu", "すぅ"), ("swe", "すぇ"), ("swo", "すぉ"),
            ("za", "ざ"), ("zi", "じ"), ("ji", "じ"), ("zu", "ず"), ("ze", "ぜ"), ("zo", "ぞ"),
            ("ja", "じゃ"), ("ju", "じゅ"), ("je", "じぇ"), ("jo", "じょ"),
            ("jya", "じゃ"), ("jyi", "じぃ"), ("jyu", "じゅ"), ("jye", "じぇ"), ("jyo", "じょ"),
            ("zya", "じゃ"), ("zyi", "じぃ"), ("zyu", "じゅ"), ("zye", "じぇ"), ("zyo", "じょ"),
            // T / D / C
            ("ta", "た"), ("ti", "ち"), ("chi", "ち"), ("tu", "つ"), ("tsu", "つ"), ("te", "て"), ("to", "と"),
            ("cha", "ちゃ"), ("chu", "ちゅ"), ("che", "ちぇ"), ("cho", "ちょ"),
            ("tya", "ちゃ"), ("tyi", "ちぃ"), ("tyu", "ちゅ"), ("tye", "ちぇ"), ("tyo", "ちょ"),
            ("cya", "ちゃ"), ("cyi", "ちぃ"), ("cyu", "ちゅ"), ("cye", "ちぇ"), ("cyo", "ちょ"),
            ("tsa", "つぁ"), ("tsi", "つぃ"), ("tse", "つぇ"), ("tso", "つぉ"),
            ("tha", "てゃ"), ("thi", "てぃ"), ("thu", "てゅ"), ("the", "てぇ"), ("tho", "てょ"),
            ("twa", "とぁ"), ("twi", "とぃ"), ("twu", "とぅ"), ("twe", "とぇ"), ("two", "とぉ"),
            ("da", "だ"), ("di", "ぢ"), ("du", "づ"), ("dzu", "づ"), ("de", "で"), ("do", "ど"),
            ("dya", "ぢゃ"), ("dyi", "ぢぃ"), ("dyu", "ぢゅ"), ("dye", "ぢぇ"), ("dyo", "ぢょ"),
            ("dha", "でゃ"), ("dhi", "でぃ"), ("dhu", "でゅ"), ("dhe", "でぇ"), ("dho", "でょ"),
            ("dwa", "どぁ"), ("dwi", "どぃ"), ("dwu", "どぅ"), ("dwe", "どぇ"), ("dwo", "どぉ"),
            ("ltu", "っ"), ("xtu", "っ"), ("ltsu", "っ"), ("xtsu", "っ"),
            // N
            ("na", "な"), ("ni", "に"), ("nu", "ぬ"), ("ne", "ね"), ("no", "の"),
            ("nya", "にゃ"), ("nyi", "にぃ"), ("nyu", "にゅ"), ("nye", "にぇ"), ("nyo", "にょ"),
            // H / B / P / F
            ("ha", "は"), ("hi", "ひ"), ("hu", "ふ"), ("fu", "ふ"), ("he", "へ"), ("ho", "ほ"),
            ("hya", "ひゃ"), ("hyi", "ひぃ"), ("hyu", "ひゅ"), ("hye", "ひぇ"), ("hyo", "ひょ"),
            ("fa", "ふぁ"), ("fi", "ふぃ"), ("fe", "ふぇ"), ("fo", "ふぉ"),
            ("fya", "ふゃ"), ("fyi", "ふぃ"), ("fyu", "ふゅ"), ("fye", "ふぇ"), ("fyo", "ふょ"),
            ("ba", "ば"), ("bi", "び"), ("bu", "ぶ"), ("be", "べ"), ("bo", "ぼ"),
            ("bya", "びゃ"), ("byi", "びぃ"), ("byu", "びゅ"), ("bye", "びぇ"), ("byo", "びょ"),
            ("pa", "ぱ"), ("pi", "ぴ"), ("pu", "ぷ"), ("pe", "ぺ"), ("po", "ぽ"),
            ("pya", "ぴゃ"), ("pyi", "ぴぃ"), ("pyu", "ぴゅ"), ("pye", "ぴぇ"), ("pyo", "ぴょ"),
            // M
            ("ma", "ま"), ("mi", "み"), ("mu", "む"), ("me", "め"), ("mo", "も"),
            ("mya", "みゃ"), ("myi", "みぃ"), ("myu", "みゅ"), ("mye", "みぇ"), ("myo", "みょ"),
            // Y
            ("ya", "や"), ("yu", "ゆ"), ("ye", "いぇ"), ("yo", "よ"),
            ("lya", "ゃ"), ("lyu", "ゅ"), ("lyo", "ょ"),
            ("xya", "ゃ"), ("xyu", "ゅ"), ("xyo", "ょ"),
            // R
            ("ra", "ら"), ("ri", "り"), ("ru", "る"), ("re", "れ"), ("ro", "ろ"),
            ("rya", "りゃ"), ("ryi", "りぃ"), ("ryu", "りゅ"), ("rye", "りぇ"), ("ryo", "りょ"),
            // W / V
            ("wa", "わ"), ("wi", "うぃ"), ("we", "うぇ"), ("wo", "を"),
            ("wha", "うぁ"), ("whi", "うぃ"), ("whe", "うぇ"), ("who", "うぉ"),
            ("wyi", "ゐ"), ("wye", "ゑ"),
            ("lwa", "ゎ"), ("xwa", "ゎ"),
            ("va", "ゔぁ"), ("vi", "ゔぃ"), ("vu", "ゔ"), ("ve", "ゔぇ"), ("vo", "ゔぉ"),
            ("vya", "ゔゃ"), ("vyu", "ゔゅ"), ("vyo", "ゔょ")
        ]

        var table: [String: KanaPair] = [:]
        table.reserveCapacity(rawHira.count + 4)
        for (romaji, hira) in rawHira {
            table[romaji] = KanaPair(hira: hira, kata: hiraganaToKatakana(hira))
        }
        table["lka"] = KanaPair(hira: "ヵ", kata: "ヵ")
        table["xka"] = KanaPair(hira: "ヵ", kata: "ヵ")
        table["lke"] = KanaPair(hira: "ヶ", kata: "ヶ")
        table["xke"] = KanaPair(hira: "ヶ", kata: "ヶ")
        return table
    }()

    private static let validRomajiPrefixes: Set<String> = {
        var prefixes: Set<String> = []
        for key in romajiMap.keys where key.count > 1 {
            for len in 1..<key.count {
                prefixes.insert(String(key.prefix(len)))
            }
        }
        return prefixes
    }()
}
