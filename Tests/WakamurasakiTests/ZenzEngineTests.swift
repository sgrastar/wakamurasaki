import Foundation
import XCTest
@testable import WakamurasakiCore

final class ZenzEngineTests: XCTestCase {
    private static var sharedEngine: ZenzEngine?

    private func loadEngine() throws -> ZenzEngine {
        if let existing = Self.sharedEngine {
            return existing
        }
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let modelDir = repoRoot.appendingPathComponent("Resources/Model", isDirectory: true)
        let engine = try ZenzEngine(modelDirectory: modelDir)
        Self.sharedEngine = engine
        return engine
    }

    func testTokenizerPUAMarkersAndRoundtrip() throws {
        let engine = try loadEngine()
        let tok = engine.tokenizer

        // Verify exact byte-level token IDs required by ZenzEngram's `\uEE01` marker detector (172, 120, 203)
        XCTAssertEqual(tok.encode("\u{EE00}"), [172, 120, 202])
        XCTAssertEqual(tok.encode("\u{EE01}"), [172, 120, 203])
        XCTAssertEqual(tok.encode("\u{EE02}"), [172, 120, 204])

        let sample = "若紫で日本語を高速に変換する！"
        let ids = tok.encode(sample)
        XCTAssertFalse(ids.isEmpty)
        XCTAssertEqual(tok.decode(ids), sample)
    }

    func testNeuralReferenceConversionAndContext() throws {
        let engine = try loadEngine()

        // Official zenz-v3.5-xsmall README reference check
        let kyoto = engine.convertGreedy(readingKatakana: "キョウトデハタラク")
        XCTAssertEqual(kyoto, "京都で働く")

        // Context-aware homophone disambiguation
        let guitarString = engine.convertGreedy(readingKatakana: "ゲン", leftContext: "ギターの")
        XCTAssertEqual(guitarString, "弦")

        // Verify KV prefix cache reuse produces identical output when extending or changing reading
        let first = engine.convertGreedy(readingKatakana: "ワカムラサキ", leftContext: "源氏物語の")
        let extended = engine.convertGreedy(readingKatakana: "ワカムラサキヲヨム", leftContext: "源氏物語の")
        let freshEngine = try ZenzEngine(
            modelDirectory: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("Resources/Model")
        )
        let freshExtended = freshEngine.convertGreedy(readingKatakana: "ワカムラサキヲヨム", leftContext: "源氏物語の")
        XCTAssertEqual(first, "若紫")
        XCTAssertEqual(extended, freshExtended)
    }

    func testRomajiMidStringEditingAndReconnection() {
        // Case 1: Missed vowel ("kto" -> "kと"), move cursor left once ("k|to"), insert "o" -> "こと"
        var composer = RomajiComposer()
        for ch in "kto" { composer.insert(ch) }
        XCTAssertEqual(composer.composedDisplay().text, "kと")

        composer.moveCursorLeftSegment() // moves before "と", right after "k"
        composer.insert("o")
        XCTAssertEqual(composer.hiraganaString(), "こと")

        // Case 2: Typed "ka" ("か"), Option+Backspace removes 1 raw letter -> "k", type "ya" -> "きゃ"
        composer.clear()
        for ch in "ka" { composer.insert(ch) }
        XCTAssertEqual(composer.hiraganaString(), "か")

        composer.deleteBackwardRawCharacter()
        XCTAssertEqual(composer.composedDisplay().text, "k")
        for ch in "ya" { composer.insert(ch) }
        XCTAssertEqual(composer.hiraganaString(), "きゃ")

        // Case 3: Typed "ka" ("か"), Option+Left steps inside ("k|a"), insert "y" -> "きゃ"
        composer.clear()
        for ch in "ka" { composer.insert(ch) }
        composer.moveCursorLeftRaw()
        composer.insert("y")
        XCTAssertEqual(composer.hiraganaString(), "きゃ")
    }

    func testTypoToleranceAndNeuralTypoRescue() throws {
        var composer = RomajiComposer()
        for ch in "shimbun" { composer.insert(ch) }
        XCTAssertEqual(composer.hiraganaString(), "しんぶん")

        composer.clear()
        for ch in "kkka" { composer.insert(ch) }
        XCTAssertEqual(composer.hiraganaString(), "っか")

        composer.clear()
        for ch in "arigatoudeshta" { composer.insert(ch) }
        XCTAssertEqual(composer.hiraganaString(), "ありがとうでした")

        // Neural typo rescue: typing "annai" (missing 3rd 'n' for あんない) rescues "案内"
        let engine = try loadEngine()
        let session = ConversionSession(engine: engine)
        for ch in "annai" {
            _ = session.handle(.character(ch, shiftHeld: false))
        }
        let res = session.handle(.space(shiftHeld: false))
        let surfaces = res.renderState.candidates.map(\.surface)
        XCTAssertTrue(surfaces.contains("案内"), "Expected typo rescue to include '案内', got: \(surfaces)")
    }

    func testShiftArrowRangeAdjustmentAndPartialCommit() throws {
        let engine = try loadEngine()
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("wakamurasaki-test-\(UUID().uuidString).lzfse")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let store = LearningStore(storageURL: tempURL)
        let session = ConversionSession(engine: engine, learningStore: store)

        // Type "kyoutodehataraku" -> "きょうとではたらく" (9 hiragana chars)
        for ch in "kyoutodehataraku" {
            _ = session.handle(.character(ch, shiftHeld: false))
        }
        _ = session.handle(.space(shiftHeld: false))
        XCTAssertEqual(session.currentRenderState().phase, .converting)

        // Shrink range 5 times with Shift+Left: 9 -> 4 chars ("きょうと")
        for _ in 0..<5 {
            _ = session.handle(.moveLeft(shiftHeld: true, optionHeld: false))
        }
        let midState = session.currentRenderState()
        XCTAssertTrue(midState.markedText.hasSuffix("ではたらく"), "Expected remainder 'ではたらく', got: \(midState.markedText)")

        // Partial commit with Enter -> commits active clause ("京都") and continues converting "ではたらく"!
        let partialCommit = session.handle(.enter)
        XCTAssertEqual(partialCommit.committedText, "京都")
        XCTAssertEqual(partialCommit.renderState.phase, .converting)

        // Commit remainder ("で働く")
        let finalCommit = session.handle(.enter)
        XCTAssertEqual(finalCommit.committedText, "で働く")
        XCTAssertEqual(finalCommit.renderState.phase, .idle)

        // Verify LZFSE persistence reloaded into a fresh store
        let reloadedStore = LearningStore(storageURL: tempURL)
        let learned = reloadedStore.lookup(readingKatakana: "キョウト")
        XCTAssertEqual(learned.first?.surface, "京都")
    }

    func testUserDictionaryPersonNamesAndCompoundStitching() throws {
        let engine = try loadEngine()
        let dictURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("wakamurasaki-dict-\(UUID().uuidString).tsv")
        defer { try? FileManager.default.removeItem(at: dictURL) }

        let dict = UserDictionary(fileURL: dictURL)
        try dict.addEntry(XCTUnwrap(UserDictionaryEntry(reading: "たかなし", surface: "小鳥遊", category: .surname)))
        try dict.addEntry(XCTUnwrap(UserDictionaryEntry(reading: "ゆうた", surface: "悠太", category: .givenName)))
        try dict.addEntry(XCTUnwrap(UserDictionaryEntry(reading: "まい", surface: "舞", category: .givenName)))

        let session = ConversionSession(engine: engine, userDictionary: dict)

        func topCandidate(for romaji: String) -> String? {
            session.reset()
            for ch in romaji {
                _ = session.handle(.character(ch, shiftHeld: false))
            }
            let res = session.handle(.space(shiftHeld: false))
            return res.renderState.candidates.first?.surface
        }

        // 1. Exact surname match
        XCTAssertEqual(topCandidate(for: "takanashi"), "小鳥遊")

        // 2. Surname + Given Name automatic full-name chaining
        XCTAssertEqual(topCandidate(for: "takanashiyuuta"), "小鳥遊悠太")
        XCTAssertEqual(topCandidate(for: "takanashimai"), "小鳥遊舞")

        // 3. Full name + honorific + verb phrase stitched with neural context
        //    Works with BOTH strict 3-'n' ("sannni") AND fast-typing 2-'n' ("sanni")!
        XCTAssertEqual(topCandidate(for: "takanashiyuutasannnirenrakusuru"), "小鳥遊悠太さんに連絡する")
        XCTAssertEqual(topCandidate(for: "takanashiyuutasannirenrakusuru"), "小鳥遊悠太さんに連絡する")

        // 4. Short 2-kana given name ("まい" -> "舞") must NOT hijack common word "毎日" ("mainichi"),
        //    but MUST activate when followed by honorific "さん" ("maisannnirenrakusuru" / "maisannirenrakusuru")!
        XCTAssertEqual(topCandidate(for: "mainichi"), "毎日")
        XCTAssertEqual(topCandidate(for: "maisannnirenrakusuru"), "舞さんに連絡する")
        XCTAssertEqual(topCandidate(for: "maisannirenrakusuru"), "舞さんに連絡する")

        // 5. External TSV file edit hot-reload check
        let updatedTSV = """
        # TSV hot-reload test
        つづきもり\t躑躅森\t姓
        """
        Thread.sleep(forTimeInterval: 0.05)
        try updatedTSV.write(to: dictURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(2)], ofItemAtPath: dictURL.path)

        XCTAssertEqual(topCandidate(for: "tsudzukimorisannniaimasu"), "躑躅森さんに会います")
        XCTAssertEqual(topCandidate(for: "tsudzukimorisanniaimasu"), "躑躅森さんに会います")
    }

    func testHybridSystemDictionaryAndContextualReranking() throws {
        let engine = try loadEngine()
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let sysDictURL = repoRoot.appendingPathComponent("Resources/Model/system_dictionary.bin")
        let sysDict = try XCTUnwrap(SystemDictionary(url: sysDictURL))
        XCTAssertGreaterThan(sysDict.totalReadings, 400_000)

        let session = ConversionSession(engine: engine, systemDictionary: sysDict)

        func topCandidate(for romaji: String, context: String = "") -> String? {
            session.reset()
            if !context.isEmpty {
                session.setExternalLeftContext(context)
            }
            for ch in romaji {
                _ = session.handle(.character(ch, shiftHeld: false))
            }
            let res = session.handle(.space(shiftHeld: false))
            return res.renderState.candidates.first?.surface
        }

        // 1. Standalone vocabulary & okurigana precision ("こころざし" -> "志", "そご" -> "齟齬", "はんよう" -> "汎用")
        XCTAssertEqual(topCandidate(for: "kokorozashi"), "志")
        XCTAssertEqual(topCandidate(for: "sogo"), "齟齬")
        XCTAssertEqual(topCandidate(for: "hannyou"), "汎用")

        // 2. Sentence-embedded unconverted-vocabulary rescue ("たかいこころざしをもつ" -> "高い志を持つ")
        XCTAssertEqual(topCandidate(for: "takaikokorozashiwomotsu"), "高い志を持つ")

        // 3. Contextual homophone disambiguation over system dictionary entries ("お椀と" + "はし" -> "箸", "川に架かる" + "はし" -> "橋")
        XCTAssertEqual(topCandidate(for: "hashi", context: "お椀と"), "箸")
        XCTAssertEqual(topCandidate(for: "hashi", context: "川に架かる"), "橋")
    }

    func testLiveConversionAndAlwaysVisibleCandidates() throws {
        let engine = try loadEngine()
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let sysDict = try XCTUnwrap(SystemDictionary(url: repoRoot.appendingPathComponent("Resources/Model/system_dictionary.bin")))
        let session = ConversionSession(engine: engine, systemDictionary: sysDict)
        XCTAssertTrue(session.liveConversionEnabled)

        // 1. Typing "kyoutod" shows live-converted "京都d" inline AND keeps candidate list populated during `.composing`
        for ch in "kyoutod" {
            _ = session.handle(.character(ch, shiftHeld: false))
        }
        let midRomajiState = session.currentRenderState()
        XCTAssertEqual(midRomajiState.phase, .composing)
        XCTAssertEqual(midRomajiState.markedText, "京都d")
        XCTAssertFalse(midRomajiState.candidates.isEmpty)

        // 2. Completing "ehataraku" -> "京都で働く" without pressing Space, and Enter commits "京都で働く" directly!
        for ch in "ehataraku" {
            _ = session.handle(.character(ch, shiftHeld: false))
        }
        let fullLiveState = session.currentRenderState()
        XCTAssertEqual(fullLiveState.phase, .composing)
        XCTAssertEqual(fullLiveState.markedText, "京都で働く")
        XCTAssertEqual(fullLiveState.candidates.first?.surface, "京都で働く")

        let enterCommit = session.handle(.enter)
        XCTAssertEqual(enterCommit.committedText, "京都で働く")
        XCTAssertEqual(enterCommit.renderState.phase, .idle)

        // 3. Trailing single 'n' ("nihon") previews "日本" live, and continuing with "go" seamlessly updates to "日本語"
        for ch in "nihon" {
            _ = session.handle(.character(ch, shiftHeld: false))
        }
        XCTAssertEqual(session.currentRenderState().markedText, "日本")
        for ch in "go" {
            _ = session.handle(.character(ch, shiftHeld: false))
        }
        XCTAssertEqual(session.currentRenderState().markedText, "日本語")
        XCTAssertEqual(session.handle(.enter).committedText, "日本語")

        // 4. For <=3-character words (e.g. "hashi", "hoshina"), Hiragana & Katakana sit right at #2 and #3,
        //    so pressing Space once highlights Hiragana ("はし"), twice highlights Katakana ("ハシ"), third time highlights #2 Kanji ("箸")!
        session.reset()
        for ch in "hashi" {
            _ = session.handle(.character(ch, shiftHeld: false))
        }
        XCTAssertEqual(session.currentRenderState().markedText, "橋")
        let space1 = session.handle(.space(shiftHeld: false))
        XCTAssertEqual(space1.renderState.phase, .converting)
        XCTAssertEqual(space1.renderState.selectedCandidateIndex, 1)
        XCTAssertEqual(space1.renderState.markedText, "はし")

        let space2 = session.handle(.space(shiftHeld: false))
        XCTAssertEqual(space2.renderState.markedText, "ハシ")

        let space3 = session.handle(.space(shiftHeld: false))
        XCTAssertEqual(space3.renderState.markedText, "箸")

        // Verify 3-character reading "hoshina" ("ほしな") places ["保科", "ほしな", "ホシナ", ...] at top 3
        session.reset()
        for ch in "hoshina" {
            _ = session.handle(.character(ch, shiftHeld: false))
        }
        let hoshinaTop3 = Array(session.currentRenderState().candidates.prefix(3).map(\.surface))
        XCTAssertEqual(hoshinaTop3, ["保科", "ほしな", "ホシナ"])

        // 5. Turning Live Conversion OFF restores traditional hiragana composing + empty candidate list until Space
        session.reset()
        session.liveConversionEnabled = false
        for ch in "kyouto" {
            _ = session.handle(.character(ch, shiftHeld: false))
        }
        let manualState = session.currentRenderState()
        XCTAssertEqual(manualState.markedText, "きょうと")
        XCTAssertTrue(manualState.candidates.isEmpty)
        XCTAssertEqual(session.handle(.enter).committedText, "きょうと")
    }

    func testKeystrokeOrderReversalAndSafety() throws {
        let engine = try loadEngine()
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let sysDict = try XCTUnwrap(SystemDictionary(url: repoRoot.appendingPathComponent("Resources/Model/system_dictionary.bin")))
        let session = ConversionSession(engine: engine, systemDictionary: sysDict)

        func typeAndReadLive(_ romaji: String) -> String {
            session.reset()
            for ch in romaji {
                _ = session.handle(.character(ch, shiftHeld: false))
            }
            return session.currentRenderState().markedText
        }

        // 1. Reversed vowel+consonant slips ("ot" -> "と", "ak" -> "か", "ok" -> "こ")
        XCTAssertEqual(typeAndReadLive("ot"), "と")
        XCTAssertEqual(session.handle(.enter).committedText, "と")

        XCTAssertEqual(typeAndReadLive("ak"), "か")
        XCTAssertEqual(typeAndReadLive("ok"), "こ")

        // 2. Continuing after "ot" into valid words ("oto" -> "音", "otto" -> "夫", "otsukaresama" -> "お疲れ様") MUST NOT break!
        session.reset()
        _ = session.handle(.character("o", shiftHeld: false))
        _ = session.handle(.character("t", shiftHeld: false))
        XCTAssertEqual(session.currentRenderState().markedText, "と") // tentative while at "ot"
        _ = session.handle(.character("o", shiftHeld: false))
        XCTAssertEqual(session.currentRenderState().markedText, "音") // seamlessly resolves "oto" -> "おと" -> "音"!

        var comp = RomajiComposer()
        for ch in "otto" { comp.insert(ch) }
        XCTAssertEqual(comp.hiraganaString(), "おっと")

        comp.clear()
        for ch in "otsukaresama" { comp.insert(ch) }
        XCTAssertEqual(comp.hiraganaString(), "おつかれさま")

        comp.clear()
        for ch in "aka" { comp.insert(ch) }
        XCTAssertEqual(comp.hiraganaString(), "あか")

        comp.clear()
        for ch in "oka" { comp.insert(ch) }
        XCTAssertEqual(comp.hiraganaString(), "おか")

        // 3. Mid-word & cluster order reversals ("otki" -> "とき", "koot" -> "こと", "deus" -> "です", "ykou" -> "きょう")
        comp.clear()
        for ch in "otki" { comp.insert(ch) }
        XCTAssertEqual(comp.hiraganaString(), "とき")

        comp.clear()
        for ch in "koot" { comp.insert(ch) }
        XCTAssertEqual(comp.hiraganaString(), "こと")

        comp.clear()
        for ch in "deus" { comp.insert(ch) }
        XCTAssertEqual(comp.hiraganaString(), "です")

        comp.clear()
        for ch in "ykou" { comp.insert(ch) }
        XCTAssertEqual(comp.hiraganaString(), "きょう")

        // 4. Arrow symbol candidates on "->" ("ー>") include →, ↑, ↓, ← at top 4
        session.reset()
        _ = session.handle(.character("-", shiftHeld: false))
        _ = session.handle(.character(">", shiftHeld: true))
        let arrowTop4 = Array(session.currentRenderState().candidates.prefix(4).map(\.surface))
        XCTAssertEqual(arrowTop4, ["→", "↑", "↓", "←"])
    }
}
