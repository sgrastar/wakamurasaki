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
}
