import Foundation

public enum InputMode: Sendable {
    case japanese
    case ascii
}

public enum KeyCommand: Equatable, Sendable {
    case character(Character, shiftHeld: Bool)
    case space(shiftHeld: Bool)
    case tab(shiftHeld: Bool)
    case enter
    case backspace(optionHeld: Bool)
    case escape
    case moveLeft(shiftHeld: Bool, optionHeld: Bool)
    case moveRight(shiftHeld: Bool, optionHeld: Bool)
    case moveUp
    case moveDown
    case convertHiragana   // Ctrl+J / F6
    case convertKatakana   // Ctrl+K / F7
    case convertRawASCII   // Ctrl+L / F10
    case switchToJapanese  // KANA key (104) / Ctrl+Shift+J
    case switchToASCII     // EISUU key (102) / Ctrl+;
    case toggleInputMode
}

/// Visual state returned after handling each keystroke so the InputMethodKit UI or tests
/// can render marked text, active range underline, and the candidate window deterministically.
public struct SessionRenderState: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case idle
        case composing
        case converting
    }

    public let mode: InputMode
    public let phase: Phase
    /// Full uncommitted marked string (`activeSegmentText + remainderHiragana` when converting)
    public let markedText: String
    /// UTF-16 range inside `markedText` representing the focused conversion clause (thick underline)
    public let activeRangeUTF16: NSRange
    /// Cursor position in UTF-16 code units inside `markedText`
    public let cursorUTF16: Int
    /// Ranked candidates for the active clause when in `.converting`
    public let candidates: [ZenzCandidate]
    /// Index of the currently highlighted candidate (`0..<candidates.count`)
    public let selectedCandidateIndex: Int
}

public struct KeyActionResult: Equatable, Sendable {
    /// Whether the IME consumed the key event (`true`) or passes it through to the client app (`false`)
    public let handled: Bool
    /// Text committed to the client app during this keystroke, if any
    public let committedText: String?
    /// Current marked text / candidate UI state after processing
    public let renderState: SessionRenderState

    public init(handled: Bool, committedText: String?, renderState: SessionRenderState) {
        self.handled = handled
        self.committedText = committedText
        self.renderState = renderState
    }
}

/// Pure-Swift interactive IME session coordinating:
/// - `RomajiComposer` (US keyboard romaji, mid-string reconnection, typo rescue)
/// - `UserDictionary` (surname/given-name chaining, phrase-embedded neural stitching, TSV hot-reload)
/// - `SystemDictionary` (480k-reading mmap Mozc dictionary for complete vocabulary & single-kanji coverage)
/// - `ZenzEngine` (neural context-aware conversion, beam candidates & dictionary reranking)
/// - `LearningStore` (history prioritization & Shift+Arrow custom range learning)
public final class ConversionSession {
    public let engine: ZenzEngine?
    public let learningStore: LearningStore
    public let userDictionary: UserDictionary
    public let systemDictionary: SystemDictionary?
    public var beamWidth: Int = 5
    /// Enables real-time Live Conversion + live candidate list while typing in `.composing`.
    public var liveConversionEnabled: Bool = true
    public var liveBeamWidth: Int = 3

    public private(set) var inputMode: InputMode = .japanese
    public private(set) var composer = RomajiComposer()

    // Rolling internal left-context buffer (used alongside client app's surrounding text)
    private var rollingContext: String = ""

    // Cached live-conversion results during `.composing` so consonant keystrokes do zero redundant inference
    private var lastLiveReadingKata: String = ""
    private var lastLiveContext: String = ""
    private var liveCandidates: [ZenzCandidate] = []
    private var liveConvertedPrefix: String = ""
    private var livePendingTail: String = ""

    // Active `.converting` state
    private var isConverting: Bool = false
    /// Remaining uncommitted kana characters (as Hiragana characters) being converted clause-by-clause
    private var convertingHiraganaChars: [Character] = []
    /// Active conversion prefix length (`1...convertingHiraganaChars.count`)
    private var activeClauseLength: Int = 0
    /// True if the user pressed Shift+Left / Shift+Right on the current clause
    private var activeClauseWasResized: Bool = false
    private var candidates: [ZenzCandidate] = []
    private var selectedIndex: Int = 0

    public init(
        engine: ZenzEngine?,
        learningStore: LearningStore = LearningStore(storageURL: nil),
        userDictionary: UserDictionary = UserDictionary(fileURL: nil),
        systemDictionary: SystemDictionary? = nil
    ) {
        self.engine = engine
        self.learningStore = learningStore
        self.userDictionary = userDictionary
        self.systemDictionary = systemDictionary
    }

    public func setExternalLeftContext(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .newlines)
        if !trimmed.isEmpty {
            rollingContext = String(trimmed.suffix(48))
        }
    }

    public func reset() {
        composer.clear()
        clearLiveConversionCache()
        isConverting = false
        convertingHiraganaChars.removeAll()
        activeClauseLength = 0
        activeClauseWasResized = false
        candidates.removeAll()
        selectedIndex = 0
    }

    private func clearLiveConversionCache() {
        lastLiveReadingKata = ""
        lastLiveContext = ""
        liveCandidates.removeAll(keepingCapacity: true)
        liveConvertedPrefix = ""
        livePendingTail = ""
    }

    /// Commits any in-progress marked text (e.g. when focus changes or user clicks elsewhere).
    public func flushPendingCommit() -> String? {
        if isConverting {
            let text = currentConvertingMarkedText()
            appendRollingContext(text)
            reset()
            return text.isEmpty ? nil : text
        }
        if !composer.isEmpty {
            if liveConversionEnabled {
                refreshLiveConversionIfNeeded()
                let committed = currentLiveTopText()
                recordLiveCommitLearning(surface: liveConvertedPrefix)
                appendRollingContext(committed)
                reset()
                return committed.isEmpty ? nil : committed
            }
            let text = composer.hiraganaString(finalizeTrailingN: true)
            appendRollingContext(text)
            reset()
            return text.isEmpty ? nil : text
        }
        return nil
    }

    public func currentRenderState() -> SessionRenderState {
        if isConverting {
            let activeSurface = currentSelectedSurface()
            let remainder = String(convertingHiraganaChars.dropFirst(activeClauseLength))
            let fullMarked = activeSurface + remainder
            let activeUTF16Len = activeSurface.utf16.count
            return SessionRenderState(
                mode: inputMode,
                phase: .converting,
                markedText: fullMarked,
                activeRangeUTF16: NSRange(location: 0, length: activeUTF16Len),
                cursorUTF16: activeUTF16Len,
                candidates: candidates,
                selectedCandidateIndex: selectedIndex
            )
        }

        if !composer.isEmpty {
            if liveConversionEnabled {
                refreshLiveConversionIfNeeded()
                let isCursorAtEnd = (composer.rawCursor == composer.entries.count)
                if isCursorAtEnd && !liveConvertedPrefix.isEmpty {
                    let display = liveConvertedPrefix + livePendingTail
                    return SessionRenderState(
                        mode: inputMode,
                        phase: .composing,
                        markedText: display,
                        activeRangeUTF16: NSRange(location: 0, length: display.utf16.count),
                        cursorUTF16: display.utf16.count,
                        candidates: liveCandidates,
                        selectedCandidateIndex: 0
                    )
                } else {
                    let (text, cursor) = composer.composedDisplay(finalizeTrailingN: false)
                    return SessionRenderState(
                        mode: inputMode,
                        phase: .composing,
                        markedText: text,
                        activeRangeUTF16: NSRange(location: 0, length: text.utf16.count),
                        cursorUTF16: cursor,
                        candidates: liveCandidates,
                        selectedCandidateIndex: 0
                    )
                }
            }

            let (text, cursor) = composer.composedDisplay(finalizeTrailingN: false)
            return SessionRenderState(
                mode: inputMode,
                phase: .composing,
                markedText: text,
                activeRangeUTF16: NSRange(location: 0, length: text.utf16.count),
                cursorUTF16: cursor,
                candidates: [],
                selectedCandidateIndex: 0
            )
        }

        return SessionRenderState(
            mode: inputMode,
            phase: .idle,
            markedText: "",
            activeRangeUTF16: NSRange(location: 0, length: 0),
            cursorUTF16: 0,
            candidates: [],
            selectedCandidateIndex: 0
        )
    }

    // MARK: - Key Command Dispatch

    public func handle(_ command: KeyCommand, externalContext: String? = nil) -> KeyActionResult {
        if let externalContext, !externalContext.isEmpty {
            setExternalLeftContext(externalContext)
        }

        // Mode switches always work
        switch command {
        case .switchToJapanese:
            let flushed = flushPendingCommit()
            inputMode = .japanese
            return KeyActionResult(handled: true, committedText: flushed, renderState: currentRenderState())
        case .switchToASCII:
            let flushed = flushPendingCommit()
            inputMode = .ascii
            return KeyActionResult(handled: true, committedText: flushed, renderState: currentRenderState())
        case .toggleInputMode:
            let flushed = flushPendingCommit()
            inputMode = (inputMode == .japanese) ? .ascii : .japanese
            return KeyActionResult(handled: true, committedText: flushed, renderState: currentRenderState())
        default:
            break
        }

        if inputMode == .ascii {
            return KeyActionResult(handled: false, committedText: nil, renderState: currentRenderState())
        }

        if isConverting {
            return handleWhileConverting(command)
        } else if !composer.isEmpty {
            return handleWhileComposing(command)
        } else {
            return handleWhileIdle(command)
        }
    }

    /// Directly selects and commits a candidate by index (`0..<candidates.count`),
    /// supporting mouse clicks in `CandidatePanel` during BOTH `.composing` (Live Conversion) and `.converting`.
    public func commitCandidate(at index: Int) -> KeyActionResult {
        if isConverting {
            guard index >= 0 && index < candidates.count else {
                return KeyActionResult(handled: false, committedText: nil, renderState: currentRenderState())
            }
            selectedIndex = index
            let committed = commitActiveClauseAndAdvance()
            return KeyActionResult(handled: true, committedText: committed, renderState: currentRenderState())
        }
        if !composer.isEmpty && liveConversionEnabled {
            refreshLiveConversionIfNeeded()
            guard index >= 0 && index < liveCandidates.count else {
                return KeyActionResult(handled: false, committedText: nil, renderState: currentRenderState())
            }
            let chosen = liveCandidates[index].surface
            recordLiveCommitLearning(surface: chosen)
            let committed = chosen + livePendingTail
            appendRollingContext(committed)
            reset()
            return KeyActionResult(handled: true, committedText: committed, renderState: currentRenderState())
        }
        return KeyActionResult(handled: false, committedText: nil, renderState: currentRenderState())
    }

    // MARK: - Idle State

    private func handleWhileIdle(_ command: KeyCommand) -> KeyActionResult {
        switch command {
        case .character(let ch, let shiftHeld):
            // Start composing when typing letters or Japanese-mapped punctuation
            if Self.shouldStartComposition(for: ch) {
                composer.insert(ch, forceLiteralASCII: shiftHeld && ch.isASCII && ch.isLetter)
                return KeyActionResult(handled: true, committedText: nil, renderState: currentRenderState())
            }
            return KeyActionResult(handled: false, committedText: nil, renderState: currentRenderState())

        case .space:
            // On US keyboards, idle Space inserts a clean half-width space directly
            appendRollingContext(" ")
            return KeyActionResult(handled: true, committedText: " ", renderState: currentRenderState())

        default:
            return KeyActionResult(handled: false, committedText: nil, renderState: currentRenderState())
        }
    }

    // MARK: - Composing State

    private func handleWhileComposing(_ command: KeyCommand) -> KeyActionResult {
        switch command {
        case .character(let ch, let shiftHeld):
            composer.insert(ch, forceLiteralASCII: shiftHeld && ch.isASCII && ch.isLetter)
            return KeyActionResult(handled: true, committedText: nil, renderState: currentRenderState())

        case .space(let shiftHeld):
            if shiftHeld {
                // Shift+Space commits current text + inserts half-width space ("入力中も変換中も半角スペースを入れられる")
                let baseText: String
                if liveConversionEnabled {
                    refreshLiveConversionIfNeeded()
                    baseText = currentLiveTopText()
                    recordLiveCommitLearning(surface: liveConvertedPrefix)
                } else {
                    baseText = composer.hiraganaString(finalizeTrailingN: true)
                }
                let committed = baseText + " "
                appendRollingContext(committed)
                reset()
                return KeyActionResult(handled: true, committedText: committed, renderState: currentRenderState())
            }
            // If purely literal ASCII (e.g. user typed `Shift+S` `wift`), Space inserts ASCII space or converts
            if composer.entries.allSatisfy(\.isLiteralASCII) {
                composer.insert(" ", forceLiteralASCII: true)
                return KeyActionResult(handled: true, committedText: nil, renderState: currentRenderState())
            }
            let advanceToSecond = liveConversionEnabled && !liveCandidates.isEmpty
            beginConversion()
            if advanceToSecond && candidates.count > 1 {
                selectNextCandidate()
            }
            return KeyActionResult(handled: true, committedText: nil, renderState: currentRenderState())

        case .tab(let shiftHeld):
            let advance = liveConversionEnabled && !liveCandidates.isEmpty
            beginConversion()
            if advance && candidates.count > 1 {
                if shiftHeld {
                    selectPreviousCandidate()
                } else {
                    selectNextCandidate()
                }
            }
            return KeyActionResult(handled: true, committedText: nil, renderState: currentRenderState())

        case .enter:
            if liveConversionEnabled {
                refreshLiveConversionIfNeeded()
                let text = currentLiveTopText()
                recordLiveCommitLearning(surface: liveConvertedPrefix)
                appendRollingContext(text)
                reset()
                return KeyActionResult(handled: true, committedText: text, renderState: currentRenderState())
            }
            let text = composer.hiraganaString(finalizeTrailingN: true)
            appendRollingContext(text)
            reset()
            return KeyActionResult(handled: true, committedText: text, renderState: currentRenderState())

        case .backspace(let optionHeld):
            if optionHeld {
                composer.deleteBackwardRawCharacter()
            } else {
                composer.deleteBackwardSegment()
            }
            return KeyActionResult(handled: true, committedText: nil, renderState: currentRenderState())

        case .escape:
            reset()
            return KeyActionResult(handled: true, committedText: nil, renderState: currentRenderState())

        case .moveLeft(let shiftHeld, let optionHeld):
            if shiftHeld {
                // Shift+Left directly from composing enters conversion and shrinks range by 1!
                beginConversion()
                adjustActiveClauseLength(by: -1)
                return KeyActionResult(handled: true, committedText: nil, renderState: currentRenderState())
            }
            if optionHeld {
                composer.moveCursorLeftRaw()
            } else {
                composer.moveCursorLeftSegment()
            }
            return KeyActionResult(handled: true, committedText: nil, renderState: currentRenderState())

        case .moveRight(let shiftHeld, let optionHeld):
            if shiftHeld {
                beginConversion()
                return KeyActionResult(handled: true, committedText: nil, renderState: currentRenderState())
            }
            if optionHeld {
                composer.moveCursorRightRaw()
            } else {
                composer.moveCursorRightSegment()
            }
            return KeyActionResult(handled: true, committedText: nil, renderState: currentRenderState())

        case .moveDown:
            let advanceToSecond = liveConversionEnabled && !liveCandidates.isEmpty
            beginConversion()
            if advanceToSecond && candidates.count > 1 {
                selectNextCandidate()
            }
            return KeyActionResult(handled: true, committedText: nil, renderState: currentRenderState())

        case .moveUp:
            return KeyActionResult(handled: true, committedText: nil, renderState: currentRenderState())

        case .convertHiragana:
            if composer.isInInlineASCIISpan {
                // Ctrl+J while in inline ASCII span closes the ASCII span so user can continue typing Hiragana inline!
                composer.endInlineASCIISpan()
                return KeyActionResult(handled: true, committedText: nil, renderState: currentRenderState())
            }
            let text = composer.hiraganaString(finalizeTrailingN: true)
            appendRollingContext(text)
            reset()
            return KeyActionResult(handled: true, committedText: text, renderState: currentRenderState())

        case .convertKatakana:
            let text = composer.katakanaReading(finalizeTrailingN: true)
            appendRollingContext(text)
            reset()
            return KeyActionResult(handled: true, committedText: text, renderState: currentRenderState())

        case .convertRawASCII:
            let text = composer.rawString
            appendRollingContext(text)
            reset()
            return KeyActionResult(handled: true, committedText: text, renderState: currentRenderState())

        case .switchToJapanese, .switchToASCII, .toggleInputMode:
            return KeyActionResult(handled: true, committedText: nil, renderState: currentRenderState())
        }
    }

    // MARK: - Converting State

    private func handleWhileConverting(_ command: KeyCommand) -> KeyActionResult {
        switch command {
        case .space(let shiftHeld):
            if shiftHeld {
                // Commit all converting text + half-width space
                let committed = currentConvertingMarkedText() + " "
                recordActiveClauseLearning()
                appendRollingContext(committed)
                reset()
                return KeyActionResult(handled: true, committedText: committed, renderState: currentRenderState())
            }
            selectNextCandidate()
            return KeyActionResult(handled: true, committedText: nil, renderState: currentRenderState())

        case .tab(let shiftHeld):
            if shiftHeld {
                selectPreviousCandidate()
            } else {
                selectNextCandidate()
            }
            return KeyActionResult(handled: true, committedText: nil, renderState: currentRenderState())

        case .moveDown:
            selectNextCandidate()
            return KeyActionResult(handled: true, committedText: nil, renderState: currentRenderState())

        case .moveUp:
            selectPreviousCandidate()
            return KeyActionResult(handled: true, committedText: nil, renderState: currentRenderState())

        case .moveLeft(let shiftHeld, _):
            if shiftHeld {
                adjustActiveClauseLength(by: -1)
            } else {
                adjustActiveClauseLength(by: -1)
            }
            return KeyActionResult(handled: true, committedText: nil, renderState: currentRenderState())

        case .moveRight(let shiftHeld, _):
            if shiftHeld {
                adjustActiveClauseLength(by: 1)
                return KeyActionResult(handled: true, committedText: nil, renderState: currentRenderState())
            }
            // Right arrow without Shift during partial conversion commits active clause and moves to remainder!
            if activeClauseLength < convertingHiraganaChars.count {
                let committed = commitActiveClauseAndAdvance()
                return KeyActionResult(handled: true, committedText: committed, renderState: currentRenderState())
            }
            return KeyActionResult(handled: true, committedText: nil, renderState: currentRenderState())

        case .enter:
            let committed = commitActiveClauseAndAdvance()
            return KeyActionResult(handled: true, committedText: committed, renderState: currentRenderState())

        case .escape, .backspace:
            // Return smoothly from `.converting` back to `.composing` so the user can fix their reading!
            returnToComposingFromConversion()
            return KeyActionResult(handled: true, committedText: nil, renderState: currentRenderState())

        case .convertHiragana:
            let activeHira = String(convertingHiraganaChars.prefix(activeClauseLength))
            return commitExplicitSurfaceAndAdvance(activeHira)

        case .convertKatakana:
            let activeHira = String(convertingHiraganaChars.prefix(activeClauseLength))
            let activeKata = RomajiComposer.hiraganaToKatakana(activeHira)
            return commitExplicitSurfaceAndAdvance(activeKata)

        case .convertRawASCII:
            if activeClauseLength == convertingHiraganaChars.count && !composer.rawString.isEmpty {
                let raw = composer.rawString
                appendRollingContext(raw)
                reset()
                return KeyActionResult(handled: true, committedText: raw, renderState: currentRenderState())
            }
            return KeyActionResult(handled: true, committedText: nil, renderState: currentRenderState())

        case .character(let ch, let shiftHeld):
            // Number keys 1..9 directly select & commit that candidate!
            if !shiftHeld, let digit = ch.wholeNumberValue, digit >= 1, digit <= 9, digit <= candidates.count {
                selectedIndex = digit - 1
                let committed = commitActiveClauseAndAdvance()
                return KeyActionResult(handled: true, committedText: committed, renderState: currentRenderState())
            }
            // Typing a new letter commits all currently converting text and immediately begins the next composition!
            let committed = commitAllConvertingClauses()
            if Self.shouldStartComposition(for: ch) {
                composer.insert(ch, forceLiteralASCII: shiftHeld && ch.isASCII && ch.isLetter)
                return KeyActionResult(handled: true, committedText: committed, renderState: currentRenderState())
            } else {
                let combined = committed + String(ch)
                appendRollingContext(String(ch))
                return KeyActionResult(handled: true, committedText: combined, renderState: currentRenderState())
            }

        case .switchToJapanese, .switchToASCII, .toggleInputMode:
            return KeyActionResult(handled: true, committedText: nil, renderState: currentRenderState())
        }
    }

    // MARK: - Conversion & Range Management

    private func beginConversion() {
        let hira = composer.hiraganaString(finalizeTrailingN: true)
        guard !hira.isEmpty else { return }
        convertingHiraganaChars = Array(hira)
        activeClauseLength = convertingHiraganaChars.count
        activeClauseWasResized = false
        isConverting = true
        rebuildCandidatesForActiveClause(allowTypoRescue: true)
    }

    private func adjustActiveClauseLength(by delta: Int) {
        guard !convertingHiraganaChars.isEmpty else { return }
        let nextLen = min(max(1, activeClauseLength + delta), convertingHiraganaChars.count)
        guard nextLen != activeClauseLength else { return }
        activeClauseLength = nextLen
        activeClauseWasResized = true
        rebuildCandidatesForActiveClause(allowTypoRescue: false)
    }

    private func rebuildCandidatesForActiveClause(allowTypoRescue: Bool) {
        let activeHira = String(convertingHiraganaChars.prefix(activeClauseLength))
        candidates = computeCandidates(
            forHiragana: activeHira,
            rawRomajiForFallback: (activeClauseLength == convertingHiraganaChars.count) ? composer.rawString : "",
            beamCount: beamWidth,
            allowTypoRescue: allowTypoRescue && (activeClauseLength == convertingHiraganaChars.count),
            isResizedClause: activeClauseWasResized
        )
        selectedIndex = 0
    }

    private func refreshLiveConversionIfNeeded() {
        guard !composer.isEmpty else {
            clearLiveConversionCache()
            return
        }
        if composer.entries.allSatisfy(\.isLiteralASCII) {
            let raw = composer.rawString
            liveConvertedPrefix = raw
            livePendingTail = ""
            lastLiveReadingKata = ""
            liveCandidates = [ZenzCandidate(surface: raw, score: 10.0, source: .fallback)]
            return
        }

        let finalizeN = composer.entries.count >= 2
        let segs = composer.segments(finalizeTrailingN: finalizeN)

        var pendingTailCount = 0
        for seg in segs.reversed() {
            if seg.isPendingRomaji {
                pendingTailCount += 1
            } else {
                break
            }
        }

        let confirmedSegs = segs.dropLast(pendingTailCount)
        let tailSegs = segs.suffix(pendingTailCount)
        livePendingTail = tailSegs.map(\.hiragana).joined()

        let confirmedHira = confirmedSegs.map(\.hiragana).joined()
        let confirmedKata = confirmedSegs.map(\.katakana).joined()

        guard !confirmedKata.isEmpty else {
            liveConvertedPrefix = ""
            lastLiveReadingKata = ""
            liveCandidates = []
            return
        }

        if confirmedKata == lastLiveReadingKata && rollingContext == lastLiveContext && !liveCandidates.isEmpty {
            liveConvertedPrefix = liveCandidates[0].surface
            return
        }

        let computed = computeCandidates(
            forHiragana: confirmedHira,
            rawRomajiForFallback: pendingTailCount == 0 ? composer.rawString : "",
            beamCount: max(2, liveBeamWidth),
            allowTypoRescue: pendingTailCount == 0,
            isResizedClause: false
        )
        lastLiveReadingKata = confirmedKata
        lastLiveContext = rollingContext
        liveCandidates = computed
        liveConvertedPrefix = computed.first?.surface ?? confirmedHira
    }

    private func currentLiveTopText() -> String {
        if liveConvertedPrefix.isEmpty {
            return composer.hiraganaString(finalizeTrailingN: true)
        }
        return liveConvertedPrefix + livePendingTail
    }

    private func recordLiveCommitLearning(surface: String) {
        guard !lastLiveReadingKata.isEmpty, !surface.isEmpty else { return }
        learningStore.record(
            readingKatakana: lastLiveReadingKata,
            surface: surface,
            leftContext: rollingContext,
            wasRangeAdjusted: false
        )
    }

    private func computeCandidates(
        forHiragana activeHira: String,
        rawRomajiForFallback: String,
        beamCount: Int,
        allowTypoRescue: Bool,
        isResizedClause: Bool
    ) -> [ZenzCandidate] {
        let activeKata = RomajiComposer.hiraganaToKatakana(activeHira)

        var merged: [ZenzCandidate] = []
        var seen = Set<String>()

        func appendCandidate(_ cand: ZenzCandidate) {
            guard !cand.surface.isEmpty, !seen.contains(cand.surface) else { return }
            seen.insert(cand.surface)
            merged.append(cand)
        }

        // 0. Built-in directional arrow & symbol groups (e.g. "->" / "ー>" -> →, ↑, ↓, ←)
        if let symbolGroup = Self.specialSymbolCandidates(for: activeKata) {
            for (offset, sym) in symbolGroup.enumerated() {
                appendCandidate(ZenzCandidate(surface: sym, score: 60.0 - Float(offset) * 0.1, source: .systemDictionary))
            }
        }

        // 1. Direct User Dictionary matches (exact reading or `姓 + 名` full-name pair).
        let historyList = learningStore.lookup(readingKatakana: activeKata, leftContext: rollingContext)
        let historyScores = Dictionary(uniqueKeysWithValues: historyList.map { ($0.surface, $0.score) })

        var directDict = userDictionary.lookupExactOrFullName(readingKatakana: activeKata)
        if directDict.count > 1 && !historyScores.isEmpty {
            directDict.sort { (historyScores[$0.surface] ?? -1) > (historyScores[$1.surface] ?? -1) }
        }
        for dictCand in directDict {
            appendCandidate(dictCand)
        }

        // 1b. High-confidence phrase-embedded User Dictionary compounds
        var compoundCandidates: [(candidate: ZenzCandidate, highConfidence: Bool, neuralScore: Float)] = []
        for plan in userDictionary.planEmbeddedCompounds(in: activeKata, maxPlans: 2) {
            let (stitched, neuralScore) = synthesizeDictionaryCompound(plan)
            let cand = ZenzCandidate(surface: stitched, score: plan.highConfidence ? 45.0 : 5.0, source: .userDictionary)
            compoundCandidates.append((cand, plan.highConfidence, neuralScore))
        }

        if allowTypoRescue {
            let bestPrimaryCompoundNeural = compoundCandidates.map(\.neuralScore).max() ?? -10.0
            let rawLower = composer.rawString.lowercased()
            let hasHonorificTwoNSlip = rawLower.contains("sanni") || rawLower.contains("sanno")
                || rawLower.contains("kunni") || rawLower.contains("kunno")
                || rawLower.contains("channi") || rawLower.contains("channo")

            for altKata in composer.typoRescueReadings(primaryKatakana: activeKata) {
                for altPlan in userDictionary.planEmbeddedCompounds(in: altKata, maxPlans: 1) {
                    let (altStitched, altNeuralScore) = synthesizeDictionaryCompound(altPlan)
                    let promote = (hasHonorificTwoNSlip && altPlan.highConfidence)
                        || (altNeuralScore > bestPrimaryCompoundNeural + 0.35)
                    let rescuedCand = ZenzCandidate(
                        surface: altStitched,
                        score: promote ? 46.0 : 6.0,
                        source: .userDictionary
                    )
                    if promote {
                        compoundCandidates.insert((rescuedCand, altPlan.highConfidence, altNeuralScore), at: 0)
                    } else {
                        compoundCandidates.append((rescuedCand, false, altNeuralScore))
                    }
                }
            }
        }

        var deferredLowConfDictCandidates: [ZenzCandidate] = []
        for item in compoundCandidates {
            if item.highConfidence {
                appendCandidate(item.candidate)
            } else {
                deferredLowConfDictCandidates.append(item.candidate)
            }
        }

        // 2. Exact learned history candidates (Unigram + Context Bigram)
        for learned in historyList {
            appendCandidate(learned)
        }

        // 2b. Previously Shift+Arrow range-learned prefix synthesis
        if !isResizedClause,
           let split = learningStore.longestLearnedRangePrefix(in: activeKata, leftContext: rollingContext) {
            let tailSurface: String
            if let engine {
                let combinedCtx = rollingContext + split.prefixSurface
                tailSurface = engine.convertGreedy(readingKatakana: split.remainderReading, leftContext: combinedCtx)
            } else {
                tailSurface = RomajiComposer.katakanaToHiragana(split.remainderReading)
            }
            appendCandidate(
                ZenzCandidate(
                    surface: split.prefixSurface + tailSurface,
                    score: 8.0,
                    source: .history
                )
            )
        }

        // 3. Hybrid Neural (`zenz-v3.5-xsmall`) + `SystemDictionary` (Mozc 480k readings)
        let sysEntries = systemDictionary?.lookup(readingKatakana: activeKata, limit: 16) ?? []
        var primaryBestNeuralScore: Float = -10.0
        var primaryBestNeuralSurface: String = ""

        if let engine {
            let neural = engine.generateCandidates(
                readingKatakana: activeKata,
                leftContext: rollingContext,
                beamWidth: beamCount
            )
            if let first = neural.first {
                primaryBestNeuralScore = first.score
                primaryBestNeuralSurface = first.surface
            }

            if !sysEntries.isEmpty && !SystemDictionary.hiraganaPreferredReadings.contains(activeKata) {
                let topSys = Array(sysEntries.prefix(8))
                var neuralScoreMap: [String: Float] = [:]
                for nc in neural {
                    neuralScoreMap[nc.surface] = nc.score
                }
                let missingSurfaces = topSys.map(\.surface).filter { neuralScoreMap[$0] == nil }
                if !missingSurfaces.isEmpty {
                    let extraScores = engine.scoreCandidateSurfaces(
                        missingSurfaces,
                        readingKatakana: activeKata,
                        leftContext: rollingContext
                    )
                    for (surf, sc) in extraScores {
                        neuralScoreMap[surf] = sc
                    }
                }

                let sysMap = Dictionary(uniqueKeysWithValues: sysEntries.map { ($0.surface, $0) })
                let hasStrongDictWord = topSys.contains(where: { !$0.isStemOrAffix && $0.cost <= 6800 })

                var hybridPool: [ZenzCandidate] = []
                var poolSeen = Set<String>()

                for entry in topSys where !poolSeen.contains(entry.surface) {
                    poolSeen.insert(entry.surface)
                    let dictPrior = (6500.0 - Float(entry.cost)) / 1200.0 - (entry.isStemOrAffix ? 1.00 : 0.0)
                    let nScore = max(neuralScoreMap[entry.surface] ?? -3.2, -3.2)
                    let combined = dictPrior + 0.85 * nScore
                    hybridPool.append(ZenzCandidate(surface: entry.surface, score: combined, source: .systemDictionary))
                }

                for nc in neural where !poolSeen.contains(nc.surface) {
                    poolSeen.insert(nc.surface)
                    if let entry = sysMap[nc.surface] {
                        let dictPrior = (6500.0 - Float(entry.cost)) / 1200.0 - (entry.isStemOrAffix ? 1.00 : 0.0)
                        let combined = dictPrior + 0.85 * max(nc.score, -3.2)
                        hybridPool.append(ZenzCandidate(surface: nc.surface, score: combined, source: .systemDictionary))
                    } else {
                        let isPureKana = (nc.surface == activeHira || nc.surface == activeKata)
                        let penalty: Float = hasStrongDictWord ? (isPureKana ? -2.4 : -3.4) : 0.0
                        hybridPool.append(ZenzCandidate(surface: nc.surface, score: nc.score + penalty, source: .neural))
                    }
                }

                hybridPool.sort { $0.score > $1.score }
                for (idx, hc) in hybridPool.enumerated() {
                    appendCandidate(hc)
                    if idx == 0 {
                        for lowConf in deferredLowConfDictCandidates {
                            appendCandidate(lowConf)
                        }
                    }
                }
                for extra in sysEntries.dropFirst(8) {
                    let dictScore = -5.0 - Float(extra.cost) / 10000.0
                    appendCandidate(ZenzCandidate(surface: extra.surface, score: dictScore, source: .systemDictionary))
                }
            } else {
                if let repaired = repairUnconvertedVocabularySpan(in: neural) {
                    appendCandidate(repaired)
                }

                for (idx, cand) in neural.enumerated() {
                    appendCandidate(cand)
                    if idx == 0 {
                        for lowConf in deferredLowConfDictCandidates {
                            appendCandidate(lowConf)
                        }
                    }
                }
                if neural.isEmpty {
                    for lowConf in deferredLowConfDictCandidates {
                        appendCandidate(lowConf)
                    }
                }
                for entry in sysEntries {
                    appendCandidate(ZenzCandidate(surface: entry.surface, score: -4.0, source: .systemDictionary))
                }
            }

            // 4. Typo-rescue alternate readings
            if allowTypoRescue {
                let rescueReadings = composer.typoRescueReadings(primaryKatakana: activeKata)
                var rescueCandidates: [ZenzCandidate] = []
                for altKata in rescueReadings {
                    for altCand in engine.generateCandidates(readingKatakana: altKata, leftContext: rollingContext, beamWidth: 2) {
                        rescueCandidates.append(
                            ZenzCandidate(surface: altCand.surface, score: altCand.score - 0.15, source: .typoRescue)
                        )
                    }
                }
                rescueCandidates.sort { $0.score > $1.score }
                for rc in rescueCandidates {
                    if sysEntries.isEmpty && rc.score > primaryBestNeuralScore + 0.45, !seen.contains(rc.surface) {
                        seen.insert(rc.surface)
                        let insertPos = merged.firstIndex(where: { $0.source != .history && $0.source != .userDictionary }) ?? merged.count
                        merged.insert(rc, at: insertPos)
                    } else {
                        appendCandidate(rc)
                    }
                }
            }
        } else {
            for entry in sysEntries {
                appendCandidate(ZenzCandidate(surface: entry.surface, score: 1.0 - Float(entry.cost) / 10000.0, source: .systemDictionary))
            }
        }

        // 5. Utility / phonetic fallbacks & <=3-character Hiragana/Katakana promotion:
        // For short readings up to 3 kana characters (e.g. "ほしな", "はし", "テスト", "と"):
        // - If length == 1 (e.g. particles "と", "か", "は") and neither UserDictionary/History nor strong context neural (> -0.35) claimed #1,
        //   place Hiragana at #1 so single-kana typing in Live Conversion doesn't unexpectedly turn particles into obscure single Kanji!
        // - Place Hiragana & Katakana right at the top (#2 and #3, right after #1) so pressing Space once/twice immediately reaches them!
        let kanaCharCount = activeHira.count
        let containsHiragana = activeHira.contains(where: Self.isHiragana)
        if kanaCharCount <= 3 && containsHiragana {
            let singleKanaParticles: Set<String> = [
                "は", "が", "を", "に", "で", "と", "も", "の", "か", "や", "へ", "ね", "よ", "な", "わ"
            ]
            let originalTop = merged.first
            let firstSource = originalTop?.source
            let hasExplicitUserOrHistoryTop = (firstSource == .userDictionary || firstSource == .history)
            let neuralStronglyPrefersKanji = !singleKanaParticles.contains(activeHira)
                && !primaryBestNeuralSurface.isEmpty
                && primaryBestNeuralSurface != activeHira
                && primaryBestNeuralSurface != activeKata
                && primaryBestNeuralScore >= -0.08
            let promoteHiraganaToFirst = (kanaCharCount == 1)
                && !hasExplicitUserOrHistoryTop
                && !neuralStronglyPrefersKanji

            let hiraCand = ZenzCandidate(surface: activeHira, score: -1.0, source: .fallback)
            let kataCand = ZenzCandidate(surface: activeKata, score: -1.1, source: .fallback)

            if promoteHiraganaToFirst || originalTop == nil {
                merged.removeAll { $0.surface == activeHira || $0.surface == activeKata }
                var reordered: [ZenzCandidate] = [hiraCand]
                if activeKata != activeHira {
                    reordered.append(kataCand)
                }
                reordered.append(contentsOf: merged)
                merged = reordered
            } else if let topOne = originalTop {
                // Keep #1 (e.g. "保科", "橋", "テスト", or learned "と"), and insert Hiragana & Katakana right at #2 / #3!
                merged.removeAll { $0.surface == topOne.surface || $0.surface == activeHira || $0.surface == activeKata }
                var reordered: [ZenzCandidate] = [topOne]
                if topOne.surface != activeHira {
                    reordered.append(hiraCand)
                }
                if topOne.surface != activeKata && activeKata != activeHira {
                    reordered.append(kataCand)
                }
                reordered.append(contentsOf: merged)
                merged = reordered
            }
        } else {
            appendCandidate(ZenzCandidate(surface: activeHira, score: -10.0, source: .fallback))
            appendCandidate(ZenzCandidate(surface: activeKata, score: -11.0, source: .fallback))
        }

        if !rawRomajiForFallback.isEmpty && !merged.contains(where: { $0.surface == rawRomajiForFallback }) {
            merged.append(ZenzCandidate(surface: rawRomajiForFallback, score: -12.0, source: .fallback))
        }

        return merged
    }

    private func synthesizeDictionaryCompound(_ plan: UserDictionary.CompoundPlan) -> (surface: String, neuralScore: Float) {
        var scoreSum: Float = 0
        var neuralParts: Int = 0

        let prefixSurface: String
        if plan.prefixKatakana.isEmpty {
            prefixSurface = ""
        } else if let dictHit = userDictionary.lookupExactOrFullName(readingKatakana: plan.prefixKatakana).first {
            prefixSurface = dictHit.surface
        } else if let histHit = learningStore.lookup(readingKatakana: plan.prefixKatakana, leftContext: rollingContext).first {
            prefixSurface = histHit.surface
        } else if let engine, let best = engine.generateCandidates(readingKatakana: plan.prefixKatakana, leftContext: rollingContext, beamWidth: 1).first {
            prefixSurface = best.surface
            scoreSum += best.score
            neuralParts += 1
        } else {
            prefixSurface = RomajiComposer.katakanaToHiragana(plan.prefixKatakana)
        }

        let suffixSurface: String
        if plan.suffixKatakana.isEmpty {
            suffixSurface = ""
        } else if let dictHit = userDictionary.lookupExactOrFullName(readingKatakana: plan.suffixKatakana).first {
            suffixSurface = dictHit.surface
        } else if let engine, let best = engine.generateCandidates(
            readingKatakana: plan.suffixKatakana,
            leftContext: rollingContext + prefixSurface + plan.dictionarySurface,
            beamWidth: 1
        ).first {
            suffixSurface = best.surface
            scoreSum += best.score
            neuralParts += 1
        } else {
            suffixSurface = RomajiComposer.katakanaToHiragana(plan.suffixKatakana)
        }

        let avgNeural = neuralParts > 0 ? (scoreSum / Float(neuralParts)) : 0
        return (prefixSurface + plan.dictionarySurface + suffixSurface, avgNeural)
    }

    /// Scans the top neural output for any >=3-character unconverted Hiragana span (like "こころざし" in "高いこころざしを持つ")
    /// that matches a high-confidence common noun in `SystemDictionary`, repairing it into Kanji ("高い志を持つ").
    private func repairUnconvertedVocabularySpan(in neuralCandidates: [ZenzCandidate]) -> ZenzCandidate? {
        guard let systemDictionary, let top = neuralCandidates.first else { return nil }
        let chars = Array(top.surface)
        guard chars.count >= 3 else { return nil }

        // Extract contiguous Hiragana runs of length >= 3
        var i = 0
        while i < chars.count {
            guard Self.isHiragana(chars[i]) else {
                i += 1
                continue
            }
            var end = i + 1
            while end < chars.count && Self.isHiragana(chars[end]) {
                end += 1
            }
            let runLen = end - i
            if runLen >= 3 {
                // Try longest sub-spans (>= 3 chars) within this Hiragana run
                for spanLen in stride(from: runLen, through: 3, by: -1) {
                    for start in i...(end - spanLen) {
                        let subHira = String(chars[start..<(start + spanLen)])
                        let subKata = RomajiComposer.hiraganaToKatakana(subHira)
                        if SystemDictionary.hiraganaPreferredReadings.contains(subKata) {
                            continue
                        }
                        let hits = systemDictionary.lookup(readingKatakana: subKata, limit: 2)
                        guard let best = hits.first,
                              best.isCommonWord,
                              !best.isStemOrAffix,
                              best.cost <= 5800
                        else {
                            continue
                        }
                        let prefix = String(chars[0..<start])
                        let tailFromRun = String(chars[(start + spanLen)..<end])
                        let afterRun = String(chars[end..<chars.count])

                        // If there is a >=2-char trailing hiragana predicate (e.g. "をもつ" in "こころざしをもつ"),
                        // let zenz-v3.5 convert that trailing part with the repaired Kanji in context ("を持つ")!
                        let repairedTail: String
                        if afterRun.isEmpty && tailFromRun.count >= 2, let engine {
                            let tailKata = RomajiComposer.hiraganaToKatakana(tailFromRun)
                            repairedTail = engine.convertGreedy(
                                readingKatakana: tailKata,
                                leftContext: rollingContext + prefix + best.surface
                            )
                        } else {
                            repairedTail = tailFromRun + afterRun
                        }

                        let candidateSurface = prefix + best.surface + repairedTail
                        if candidateSurface != top.surface {
                            return ZenzCandidate(surface: candidateSurface, score: top.score + 0.1, source: .systemDictionary)
                        }
                    }
                }
            }
            i = end
        }
        return nil
    }

    @inline(__always)
    private static func isHiragana(_ ch: Character) -> Bool {
        guard let s = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else { return false }
        return s.value >= 0x3041 && s.value <= 0x3096
    }

    private static func specialSymbolCandidates(for readingKatakana: String) -> [String]? {
        switch readingKatakana {
        case "ー>", "ー＞", "->":
            return ["→", "↑", "↓", "←", "⇒", "⇑", "⇓", "⇐", "↔"]
        case "<ー", "＜ー", "<-":
            return ["←", "→", "↑", "↓", "⇐", "⇒", "⇑", "⇓", "↔"]
        case "=＞", "=>":
            return ["⇒", "→", "⇑", "⇓", "⇐", "⇔"]
        default:
            return nil
        }
    }

    private func selectNextCandidate() {
        guard !candidates.isEmpty else { return }
        selectedIndex = (selectedIndex + 1) % candidates.count
    }

    private func selectPreviousCandidate() {
        guard !candidates.isEmpty else { return }
        selectedIndex = (selectedIndex - 1 + candidates.count) % candidates.count
    }

    private func currentSelectedSurface() -> String {
        if selectedIndex >= 0 && selectedIndex < candidates.count {
            return candidates[selectedIndex].surface
        }
        return String(convertingHiraganaChars.prefix(activeClauseLength))
    }

    private func currentConvertingMarkedText() -> String {
        let active = currentSelectedSurface()
        let remainder = String(convertingHiraganaChars.dropFirst(activeClauseLength))
        return active + remainder
    }

    private func recordActiveClauseLearning(explicitSurface: String? = nil) {
        let activeHira = String(convertingHiraganaChars.prefix(activeClauseLength))
        let activeKata = RomajiComposer.hiraganaToKatakana(activeHira)
        let chosen = explicitSurface ?? currentSelectedSurface()
        learningStore.record(
            readingKatakana: activeKata,
            surface: chosen,
            leftContext: rollingContext,
            wasRangeAdjusted: activeClauseWasResized
        )
    }

    private func commitActiveClauseAndAdvance() -> String {
        let chosen = currentSelectedSurface()
        recordActiveClauseLearning(explicitSurface: chosen)
        appendRollingContext(chosen)

        if activeClauseLength < convertingHiraganaChars.count {
            // Partial commit! Advance directly into converting the remaining kana with updated leftContext!
            convertingHiraganaChars.removeFirst(activeClauseLength)
            composer.clear()
            activeClauseLength = convertingHiraganaChars.count
            activeClauseWasResized = false
            rebuildCandidatesForActiveClause(allowTypoRescue: false)
            return chosen
        } else {
            reset()
            return chosen
        }
    }

    private func commitExplicitSurfaceAndAdvance(_ surface: String) -> KeyActionResult {
        recordActiveClauseLearning(explicitSurface: surface)
        appendRollingContext(surface)
        if activeClauseLength < convertingHiraganaChars.count {
            convertingHiraganaChars.removeFirst(activeClauseLength)
            composer.clear()
            activeClauseLength = convertingHiraganaChars.count
            activeClauseWasResized = false
            rebuildCandidatesForActiveClause(allowTypoRescue: false)
            return KeyActionResult(handled: true, committedText: surface, renderState: currentRenderState())
        } else {
            reset()
            return KeyActionResult(handled: true, committedText: surface, renderState: currentRenderState())
        }
    }

    private func commitAllConvertingClauses() -> String {
        let chosen = currentSelectedSurface()
        recordActiveClauseLearning(explicitSurface: chosen)
        appendRollingContext(chosen)

        if activeClauseLength < convertingHiraganaChars.count {
            let remHira = String(convertingHiraganaChars.dropFirst(activeClauseLength))
            let remKata = RomajiComposer.hiraganaToKatakana(remHira)
            let remSurface: String
            if let engine {
                remSurface = engine.convertGreedy(readingKatakana: remKata, leftContext: rollingContext)
            } else {
                remSurface = remHira
            }
            appendRollingContext(remSurface)
            reset()
            return chosen + remSurface
        } else {
            reset()
            return chosen
        }
    }

    private func returnToComposingFromConversion() {
        isConverting = false
        candidates.removeAll()
        selectedIndex = 0
        activeClauseWasResized = false
        // If composer was cleared after a partial commit, reconstruct remaining hiragana into composer
        if composer.isEmpty && !convertingHiraganaChars.isEmpty {
            for ch in convertingHiraganaChars {
                composer.insert(ch)
            }
        }
        convertingHiraganaChars.removeAll()
        activeClauseLength = 0
    }

    private func appendRollingContext(_ committed: String) {
        guard !committed.isEmpty else { return }
        rollingContext.append(committed)
        if rollingContext.count > 48 {
            rollingContext = String(rollingContext.suffix(48))
        }
    }

    private static let japanesePunctStarters: Set<Character> = [",", ".", "/", "[", "]", "-", "~", "!", "?"]

    private static func shouldStartComposition(for ch: Character) -> Bool {
        if ch.isASCII && ch.isLetter {
            return true
        }
        if japanesePunctStarters.contains(ch) {
            return true
        }
        if let scalar = ch.unicodeScalars.first, scalar.value >= 0x3040 && scalar.value <= 0x30FF {
            return true
        }
        return false
    }
}
