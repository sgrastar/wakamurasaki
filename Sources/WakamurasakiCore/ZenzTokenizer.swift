import Foundation

public enum ZenzSpecialMarker {
    /// `\u{EE00}`: Input katakana reading start marker
    public static let inputStart = "\u{EE00}"
    /// `\u{EE01}`: Output surface text start marker
    public static let outputStart = "\u{EE01}"
    /// `\u{EE02}`: Left context start marker
    public static let contextStart = "\u{EE02}"
    /// `\u{EE03}`: Optional profile/domain hint marker
    public static let profileStart = "\u{EE03}"
}

private struct TokenPair: Hashable {
    let first: String
    let second: String
}

/// Exact GPT-2 byte-level BPE tokenizer matching `AutoTokenizer.from_pretrained(..., use_fast=False)`
/// for `Miwa-Keita/zenz-v3.5-xsmall`.
public final class ZenzTokenizer: @unchecked Sendable {
    public let unkTokenID: Int = 0
    public let padTokenID: Int = 1
    public let bosTokenID: Int = 2
    public let eosTokenID: Int = 3

    private let encoder: [String: Int]
    private let decoder: [Int: String]
    private let bpeRanks: [TokenPair: Int]
    private let byteEncoder: [UInt8: Character]
    private let byteDecoder: [Character: UInt8]
    private let specialTokenBytes: [Int: [UInt8]]
    private let preTokenizerRegex: NSRegularExpression

    private let cacheLock = NSLock()
    private var bpeCache: [String: [String]] = [:]

    public init(vocabURL: URL, mergesURL: URL) throws {
        let vocabData = try Data(contentsOf: vocabURL)
        guard let rawVocab = try JSONSerialization.jsonObject(with: vocabData) as? [String: Int] else {
            throw NSError(domain: "ZenzTokenizer", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid vocab.json"])
        }
        self.encoder = rawVocab
        var inv: [Int: String] = [:]
        inv.reserveCapacity(rawVocab.count)
        for (k, v) in rawVocab {
            inv[v] = k
        }
        self.decoder = inv

        let mergesText = try String(contentsOf: mergesURL, encoding: .utf8)
        var ranks: [TokenPair: Int] = [:]
        var rankIndex = 0
        for line in mergesText.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("#") { continue }
            let parts = line.split(separator: " ", omittingEmptySubsequences: true)
            guard parts.count == 2 else { continue }
            let pair = TokenPair(first: String(parts[0]), second: String(parts[1]))
            ranks[pair] = rankIndex
            rankIndex += 1
        }
        self.bpeRanks = ranks

        // Standard GPT-2 bytes_to_unicode bijection
        var bs: [Int] = []
        bs.append(contentsOf: Int(UInt8(ascii: "!"))...Int(UInt8(ascii: "~")))
        bs.append(contentsOf: 0xA1...0xAC)
        bs.append(contentsOf: 0xAE...0xFF)
        var cs = bs
        let existing = Set(bs)
        var extra = 0
        for b in 0..<256 where !existing.contains(b) {
            bs.append(b)
            cs.append(256 + extra)
            extra += 1
        }

        var b2u: [UInt8: Character] = [:]
        var u2b: [Character: UInt8] = [:]
        for (b, c) in zip(bs, cs) {
            let ch = Character(UnicodeScalar(c)!)
            let byte = UInt8(b)
            b2u[byte] = ch
            u2b[ch] = byte
        }
        self.byteEncoder = b2u
        self.byteDecoder = u2b

        // Precompute raw UTF-8 bytes for every token ID so decoding is O(tokens) with zero allocations
        var idToBytes: [Int: [UInt8]] = [:]
        idToBytes.reserveCapacity(rawVocab.count)
        let specialIDs: Set<Int> = [0, 1, 2, 3]
        for (tokenStr, id) in rawVocab where !specialIDs.contains(id) {
            var bytes: [UInt8] = []
            bytes.reserveCapacity(tokenStr.count)
            var valid = true
            for ch in tokenStr {
                if let b = u2b[ch] {
                    bytes.append(b)
                } else {
                    valid = false
                    break
                }
            }
            if valid {
                idToBytes[id] = bytes
            } else {
                idToBytes[id] = Array(tokenStr.utf8)
            }
        }
        self.specialTokenBytes = idToBytes

        let pattern = #"'s|'t|'re|'ve|'m|'ll|'d| ?\p{L}+| ?\p{N}+| ?[^\s\p{L}\p{N}]+|\s+(?!\S)|\s+"#
        self.preTokenizerRegex = try NSRegularExpression(pattern: pattern, options: [])
    }

    public var vocabSize: Int {
        encoder.count
    }

    /// Encodes text into token IDs (matching `add_special_tokens=False`).
    public func encode(_ text: String) -> [Int] {
        if text.isEmpty { return [] }
        let nsText = text as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)
        let matches = preTokenizerRegex.matches(in: text, options: [], range: fullRange)

        var tokenIDs: [Int] = []
        tokenIDs.reserveCapacity(text.utf8.count)

        for match in matches {
            let chunk = nsText.substring(with: match.range)
            var mapped = String()
            mapped.reserveCapacity(chunk.utf8.count)
            for byte in chunk.utf8 {
                if let ch = byteEncoder[byte] {
                    mapped.append(ch)
                }
            }
            let bpeTokens = bpe(mapped)
            for piece in bpeTokens {
                tokenIDs.append(encoder[piece] ?? unkTokenID)
            }
        }
        return tokenIDs
    }

    /// Builds the `zenz-v3.5` prompt token sequence:
    /// - With context: `\uEE02{context}\uEE00{readingKatakana}\uEE01`
    /// - Without context: `\uEE00{readingKatakana}\uEE01`
    public func buildPromptTokens(readingKatakana: String, leftContext: String = "") -> [Int] {
        let trimmedContext = Self.trimContext(leftContext, maxCharacters: 40)
        let prompt: String
        if trimmedContext.isEmpty {
            prompt = "\(ZenzSpecialMarker.inputStart)\(readingKatakana)\(ZenzSpecialMarker.outputStart)"
        } else {
            prompt = "\(ZenzSpecialMarker.contextStart)\(trimmedContext)\(ZenzSpecialMarker.inputStart)\(readingKatakana)\(ZenzSpecialMarker.outputStart)"
        }
        return encode(prompt)
    }

    /// Decodes token IDs back into a UTF-8 Swift String.
    /// Returns `nil` if `requireValidUTF8` is true and the byte sequence ends mid-character.
    public func decode(_ ids: [Int], skipSpecialTokens: Bool = true, requireValidUTF8: Bool = false) -> String? {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(ids.count * 3)
        for id in ids {
            if id == unkTokenID || id == padTokenID || id == bosTokenID || id == eosTokenID {
                if !skipSpecialTokens, let raw = decoder[id] {
                    bytes.append(contentsOf: raw.utf8)
                }
                continue
            }
            if let tokenBytes = specialTokenBytes[id] {
                bytes.append(contentsOf: tokenBytes)
            }
        }
        if requireValidUTF8 {
            return String(bytes: bytes, encoding: .utf8)
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func trimContext(_ context: String, maxCharacters: Int) -> String {
        if context.isEmpty { return "" }
        // Keep only the last line / clause up to maxCharacters so token count stays well within 256
        let lastLine = context.split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
        if lastLine.count <= maxCharacters {
            return lastLine
        }
        return String(lastLine.suffix(maxCharacters))
    }

    private func bpe(_ token: String) -> [String] {
        cacheLock.lock()
        if let cached = bpeCache[token] {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()

        var word = token.map { String($0) }
        if word.count <= 1 {
            return word
        }

        while word.count > 1 {
            var bestRank = Int.max
            var bestPair: TokenPair?

            for i in 0..<(word.count - 1) {
                let candidate = TokenPair(first: word[i], second: word[i + 1])
                if let rank = bpeRanks[candidate], rank < bestRank {
                    bestRank = rank
                    bestPair = candidate
                }
            }

            guard let pair = bestPair else {
                break
            }

            var nextWord: [String] = []
            nextWord.reserveCapacity(word.count)
            var i = 0
            while i < word.count {
                if i < word.count - 1 && word[i] == pair.first && word[i + 1] == pair.second {
                    nextWord.append(pair.first + pair.second)
                    i += 2
                } else {
                    nextWord.append(word[i])
                    i += 1
                }
            }
            word = nextWord
        }

        cacheLock.lock()
        if bpeCache.count > 8192 {
            bpeCache.removeAll(keepingCapacity: true)
        }
        bpeCache[token] = word
        cacheLock.unlock()
        return word
    }
}
