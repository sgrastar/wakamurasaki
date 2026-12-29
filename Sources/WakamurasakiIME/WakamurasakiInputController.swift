import AppKit
import InputMethodKit
import WakamurasakiCore

/// InputMethodKit controller exported under the Objective-C name `WakamurasakiInputController`
/// to match `InputMethodServerControllerClass` in `Info.plist`.
@objc(WakamurasakiInputController)
public final class WakamurasakiInputController: IMKInputController {
    private var session: ConversionSession?
    private weak var activeClient: (any IMKTextInput)?
    private var hadMarkedText: Bool = false

    private func ensureSession() -> ConversionSession {
        let runtime = WakamurasakiRuntime.shared
        if let session {
            session.liveConversionEnabled = runtime.liveConversionEnabled
            return session
        }
        let created = ConversionSession(
            engine: runtime.engine,
            learningStore: runtime.learningStore,
            userDictionary: runtime.userDictionary,
            systemDictionary: runtime.systemDictionary
        )
        created.liveConversionEnabled = runtime.liveConversionEnabled
        self.session = created
        return created
    }

    public override func activateServer(_ sender: Any!) {
        super.activateServer(sender)
        activeClient = sender as? (any IMKTextInput)
        // Trigger lazy engine attach if background warmup finished after session creation
        if let existing = session, (existing.engine == nil || existing.systemDictionary == nil) {
            let runtime = WakamurasakiRuntime.shared
            if runtime.engine != nil || runtime.systemDictionary != nil {
                let mode = existing.inputMode
                let upgraded = ConversionSession(
                    engine: runtime.engine,
                    learningStore: runtime.learningStore,
                    userDictionary: runtime.userDictionary,
                    systemDictionary: runtime.systemDictionary
                )
                upgraded.liveConversionEnabled = runtime.liveConversionEnabled
                if mode == .ascii {
                    _ = upgraded.handle(.switchToASCII)
                }
                self.session = upgraded
            }
        }
    }

    public override func deactivateServer(_ sender: Any!) {
        if let client = sender as? (any IMKTextInput), let committed = session?.flushPendingCommit() {
            client.insertText(committed, replacementRange: NSRange(location: NSNotFound, length: NSNotFound))
        } else {
            session?.reset()
        }
        hadMarkedText = false
        Task { @MainActor in
            CandidatePanel.shared.hide()
        }
        super.deactivateServer(sender)
    }

    public override func commitComposition(_ sender: Any!) {
        guard let client = (sender as? (any IMKTextInput)) ?? activeClient else { return }
        if let committed = session?.flushPendingCommit() {
            client.insertText(committed, replacementRange: NSRange(location: NSNotFound, length: NSNotFound))
        } else if hadMarkedText {
            client.setMarkedText(
                "",
                selectionRange: NSRange(location: 0, length: 0),
                replacementRange: NSRange(location: NSNotFound, length: NSNotFound)
            )
        }
        hadMarkedText = false
        Task { @MainActor in
            CandidatePanel.shared.hide()
        }
    }

    public override func setValue(_ value: Any!, forTag tag: Int, client sender: Any!) {
        super.setValue(value, forTag: tag, client: sender)
        guard let modeString = value as? String else { return }
        let sess = ensureSession()
        let client = sender as? (any IMKTextInput)
        if modeString.hasSuffix(".Roman") {
            let res = sess.handle(.switchToASCII)
            if let client { applyResult(res, to: client) }
        } else if modeString.hasSuffix(".Japanese") {
            let res = sess.handle(.switchToJapanese)
            if let client { applyResult(res, to: client) }
        }
    }

    public override func handle(_ event: NSEvent!, client sender: Any!) -> Bool {
        guard let event, event.type == .keyDown else {
            return false
        }
        guard let client = sender as? (any IMKTextInput) else {
            return false
        }
        activeClient = client
        let sess = ensureSession()

        // Pass Command shortcuts straight through (committing active text first if needed)
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.command) {
            if sess.currentRenderState().phase != .idle {
                if let flushed = sess.flushPendingCommit() {
                    client.insertText(flushed, replacementRange: NSRange(location: NSNotFound, length: NSNotFound))
                }
                hadMarkedText = false
                Task { @MainActor in CandidatePanel.shared.hide() }
            }
            return false
        }

        guard let command = Self.translateEvent(event, currentPhase: sess.currentRenderState().phase) else {
            return false
        }

        // Capture external surrounding text right before starting a new composition
        let externalContext: String?
        if sess.currentRenderState().phase == .idle {
            externalContext = Self.readSurroundingLeftContext(from: client)
        } else {
            externalContext = nil
        }

        let result = sess.handle(command, externalContext: externalContext)
        applyResult(result, to: client)
        return result.handled
    }

    // MARK: - Menu Bar Menu

    public override func menu() -> NSMenu! {
        let menu = NSMenu(title: "若紫")

        let titleItem = NSMenuItem(title: "若紫 — zenz-v3.5-xsmall", action: nil, keyEquivalent: "")
        titleItem.isEnabled = false
        menu.addItem(titleItem)
        menu.addItem(.separator())

        let jaItem = NSMenuItem(title: "日本語モード (Ctrl+J)", action: #selector(selectJapaneseMode(_:)), keyEquivalent: "")
        jaItem.target = self
        jaItem.state = (session?.inputMode ?? .japanese) == .japanese ? .on : .off
        menu.addItem(jaItem)

        let enItem = NSMenuItem(title: "英数モード (Ctrl+;)", action: #selector(selectASCIIMode(_:)), keyEquivalent: "")
        enItem.target = self
        enItem.state = (session?.inputMode == .ascii) ? .on : .off
        menu.addItem(enItem)

        menu.addItem(.separator())
        let liveItem = NSMenuItem(title: "ライブ変換", action: #selector(toggleLiveConversion(_:)), keyEquivalent: "")
        liveItem.target = self
        liveItem.state = WakamurasakiRuntime.shared.liveConversionEnabled ? .on : .off
        menu.addItem(liveItem)

        menu.addItem(.separator())
        let dictWindowItem = NSMenuItem(title: "ユーザー辞書を編集…", action: #selector(openUserDictionaryWindow(_:)), keyEquivalent: "")
        dictWindowItem.target = self
        menu.addItem(dictWindowItem)

        let dictFileItem = NSMenuItem(title: "辞書ファイル (TSV) を開く…", action: #selector(openUserDictionaryFile(_:)), keyEquivalent: "")
        dictFileItem.target = self
        menu.addItem(dictFileItem)

        let flushItem = NSMenuItem(title: "学習履歴を今すぐ保存", action: #selector(saveHistoryNow(_:)), keyEquivalent: "")
        flushItem.target = self
        menu.addItem(flushItem)

        return menu
    }

    @objc private func selectJapaneseMode(_ sender: Any?) {
        let sess = ensureSession()
        let res = sess.handle(.switchToJapanese)
        if let activeClient { applyResult(res, to: activeClient) }
    }

    @objc private func selectASCIIMode(_ sender: Any?) {
        let sess = ensureSession()
        let res = sess.handle(.switchToASCII)
        if let activeClient { applyResult(res, to: activeClient) }
    }

    @objc private func toggleLiveConversion(_ sender: Any?) {
        let runtime = WakamurasakiRuntime.shared
        runtime.liveConversionEnabled.toggle()
        let sess = ensureSession()
        sess.liveConversionEnabled = runtime.liveConversionEnabled
        if let activeClient, sess.currentRenderState().phase != .idle {
            let state = sess.currentRenderState()
            applyResult(KeyActionResult(handled: true, committedText: nil, renderState: state), to: activeClient)
        }
    }

    @objc private func saveHistoryNow(_ sender: Any?) {
        try? WakamurasakiRuntime.shared.learningStore.flushToDisk()
    }

    @objc private func openUserDictionaryWindow(_ sender: Any?) {
        Task { @MainActor in
            UserDictionaryWindowController.shared.showWindow()
        }
    }

    @objc private func openUserDictionaryFile(_ sender: Any?) {
        if let url = WakamurasakiRuntime.shared.userDictionary.fileURL {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Rendering Marked Text & Candidates

    private func applyResult(_ result: KeyActionResult, to client: any IMKTextInput) {
        if let committed = result.committedText, !committed.isEmpty {
            client.insertText(committed, replacementRange: NSRange(location: NSNotFound, length: NSNotFound))
        }

        let state = result.renderState
        if state.markedText.isEmpty {
            if hadMarkedText {
                client.setMarkedText(
                    "",
                    selectionRange: NSRange(location: 0, length: 0),
                    replacementRange: NSRange(location: NSNotFound, length: NSNotFound)
                )
                hadMarkedText = false
            }
            Task { @MainActor in
                CandidatePanel.shared.hide()
            }
            return
        }

        hadMarkedText = true
        let attributed = buildMarkedAttributedString(for: state)
        client.setMarkedText(
            attributed,
            selectionRange: NSRange(location: state.cursorUTF16, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: NSNotFound)
        )

        if !state.candidates.isEmpty && (state.phase == .converting || state.phase == .composing) {
            var lineRect = NSRect.zero
            _ = client.attributes(forCharacterIndex: 0, lineHeightRectangle: &lineRect)
            let cands = state.candidates
            let selIdx = state.selectedCandidateIndex
            Task { @MainActor [weak self] in
                CandidatePanel.shared.onSelectCandidate = { [weak self] clickedIdx in
                    guard let self, let activeClient = self.activeClient else { return }
                    let sess = self.ensureSession()
                    let clickRes = sess.commitCandidate(at: clickedIdx)
                    self.applyResult(clickRes, to: activeClient)
                }
                CandidatePanel.shared.show(candidates: cands, selectedIndex: selIdx, cursorRect: lineRect)
            }
        } else {
            Task { @MainActor in
                CandidatePanel.shared.hide()
            }
        }
    }

    private func buildMarkedAttributedString(for state: SessionRenderState) -> NSAttributedString {
        let attr = NSMutableAttributedString(string: state.markedText)
        let fullLen = state.markedText.utf16.count
        let fullRange = NSRange(location: 0, length: fullLen)

        switch state.phase {
        case .idle, .composing:
            let attrs = (mark(forStyle: kTSMHiliteRawText, at: fullRange) as? [NSAttributedString.Key: Any]) ?? [
                .underlineStyle: NSUnderlineStyle.single.rawValue
            ]
            attr.setAttributes(attrs, range: fullRange)

        case .converting:
            let activeRange = state.activeRangeUTF16
            if activeRange.length > 0 && NSMaxRange(activeRange) <= fullLen {
                var selectedAttrs = (mark(forStyle: kTSMHiliteSelectedConvertedText, at: activeRange) as? [NSAttributedString.Key: Any]) ?? [:]
                selectedAttrs[.underlineStyle] = NSUnderlineStyle.thick.rawValue
                attr.setAttributes(selectedAttrs, range: activeRange)

                let remStart = NSMaxRange(activeRange)
                if remStart < fullLen {
                    let remRange = NSRange(location: remStart, length: fullLen - remStart)
                    var remAttrs = (mark(forStyle: kTSMHiliteConvertedText, at: remRange) as? [NSAttributedString.Key: Any]) ?? [:]
                    remAttrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
                    attr.setAttributes(remAttrs, range: remRange)
                }
            } else {
                attr.addAttribute(.underlineStyle, value: NSUnderlineStyle.thick.rawValue, range: fullRange)
            }
        }
        return attr
    }

    private static func readSurroundingLeftContext(from client: any IMKTextInput) -> String? {
        let sel = client.selectedRange()
        guard sel.location != NSNotFound, sel.location > 0 else {
            return nil
        }
        let maxContextUTF16 = 36
        let start = max(0, sel.location - maxContextUTF16)
        let range = NSRange(location: start, length: sel.location - start)
        return client.attributedSubstring(from: range)?.string
    }

    // MARK: - US Keyboard NSEvent Translation

    private static func translateEvent(_ event: NSEvent, currentPhase: SessionRenderState.Phase) -> KeyCommand? {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let shift = flags.contains(.shift)
        let control = flags.contains(.control)
        let option = flags.contains(.option)
        let keyCode = event.keyCode

        // Hardware JIS / Karabiner Eisuu (102) & Kana (104) keys
        if keyCode == 104 { return .switchToJapanese }
        if keyCode == 102 { return .switchToASCII }

        // Function keys F6 (97), F7 (98), F10 (109)
        if keyCode == 97 { return .convertHiragana }
        if keyCode == 98 { return .convertKatakana }
        if keyCode == 109 { return .convertRawASCII }

        // Control shortcuts tailored for US keyboards
        if control, let chars = event.charactersIgnoringModifiers?.lowercased(), let ch = chars.first {
            switch ch {
            case ";":
                return .toggleInputMode
            case "j":
                return (currentPhase == .idle) ? .switchToJapanese : .convertHiragana
            case "k":
                if currentPhase != .idle { return .convertKatakana }
            case "l":
                if currentPhase != .idle { return .convertRawASCII }
            case "h":
                if currentPhase != .idle { return .backspace(optionHeld: true) }
            case "n":
                if currentPhase != .idle { return .moveDown }
            case "p":
                if currentPhase != .idle { return .moveUp }
            case "b":
                if currentPhase != .idle { return .moveLeft(shiftHeld: shift, optionHeld: false) }
            case "f":
                if currentPhase != .idle { return .moveRight(shiftHeld: shift, optionHeld: false) }
            case "g", "[":
                if currentPhase != .idle { return .escape }
            default:
                break
            }
            return nil
        }

        // Special navigation & editing keys
        switch keyCode {
        case 36, 76: // Return / Keypad Enter
            return .enter
        case 48: // Tab
            return .tab(shiftHeld: shift)
        case 49: // Space
            return .space(shiftHeld: shift)
        case 51: // Backspace
            return .backspace(optionHeld: option)
        case 53: // Escape
            return .escape
        case 123: // Left Arrow
            return .moveLeft(shiftHeld: shift, optionHeld: option)
        case 124: // Right Arrow
            return .moveRight(shiftHeld: shift, optionHeld: option)
        case 126: // Up Arrow
            return .moveUp
        case 125: // Down Arrow
            return .moveDown
        default:
            break
        }

        if control || option {
            return nil
        }

        guard let characters = event.characters, characters.count == 1, let ch = characters.first else {
            return nil
        }
        guard let scalar = ch.unicodeScalars.first, scalar.value >= 0x21 && scalar.value <= 0x7E else {
            return nil
        }
        return .character(ch, shiftHeld: shift)
    }
}
