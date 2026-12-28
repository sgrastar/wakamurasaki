import AppKit
import WakamurasakiCore

/// Native AppKit window for registering and editing user dictionary entries (especially surnames & given names).
@MainActor
public final class UserDictionaryWindowController: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    public static let shared = UserDictionaryWindowController()

    private var window: NSWindow?
    private var tableView: NSTableView!
    private var readingField: NSTextField!
    private var surfaceField: NSTextField!
    private var categoryPopup: NSPopUpButton!
    private var countLabel: NSTextField!

    private var cachedEntries: [UserDictionaryEntry] = []

    private override init() {
        super.init()
    }

    public func showWindow() {
        if window == nil {
            buildWindow()
        }
        reloadData()
        NSApp.setActivationPolicy(.accessory)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(readingField)
    }

    private func buildWindow() {
        let rect = NSRect(x: 0, y: 0, width: 560, height: 420)
        let win = NSWindow(
            contentRect: rect,
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        win.title = "若紫 — ユーザー辞書"
        win.minSize = NSSize(width: 480, height: 320)
        win.isReleasedWhenClosed = false
        win.level = .floating
        win.center()

        let content = NSView(frame: rect)
        content.translatesAutoresizingMaskIntoConstraints = false
        win.contentView = content

        // Top Input Row: [読み] [表記] [カテゴリ(姓/名/人名...)] [追加]
        readingField = NSTextField()
        readingField.placeholderString = "よみ（例: たかなし）"
        readingField.translatesAutoresizingMaskIntoConstraints = false

        surfaceField = NSTextField()
        surfaceField.placeholderString = "表記（例: 小鳥遊）"
        surfaceField.translatesAutoresizingMaskIntoConstraints = false

        categoryPopup = NSPopUpButton(frame: .zero, pullsDown: false)
        for cat in DictionaryCategory.allCases {
            categoryPopup.addItem(withTitle: cat.rawValue)
        }
        categoryPopup.selectItem(withTitle: DictionaryCategory.personName.rawValue)
        categoryPopup.translatesAutoresizingMaskIntoConstraints = false

        let addButton = NSButton(title: "追加", target: self, action: #selector(addEntryClicked(_:)))
        addButton.bezelStyle = .rounded
        addButton.keyEquivalent = "\r"
        addButton.translatesAutoresizingMaskIntoConstraints = false

        let hintLabel = NSTextField(
            labelWithString: "ヒント: 「姓」と「名」を分けて登録すると、フルネーム（姓＋名）や「〜さん」付きの文も自動変換されます。"
        )
        hintLabel.font = NSFont.systemFont(ofSize: 11)
        hintLabel.textColor = .secondaryLabelColor
        hintLabel.translatesAutoresizingMaskIntoConstraints = false

        // Center Table View
        tableView = NSTableView()
        tableView.usesAlternatingRowBackgroundColors = true
        tableView.allowsMultipleSelection = false
        tableView.rowHeight = 24

        let colReading = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("reading"))
        colReading.title = "よみ"
        colReading.width = 160
        tableView.addTableColumn(colReading)

        let colSurface = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("surface"))
        colSurface.title = "表記"
        colSurface.width = 190
        tableView.addTableColumn(colSurface)

        let colCategory = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("category"))
        colCategory.title = "カテゴリ"
        colCategory.width = 90
        tableView.addTableColumn(colCategory)

        tableView.dataSource = self
        tableView.delegate = self

        let scrollView = NSScrollView()
        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.borderType = .bezelBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        // Bottom Toolbar
        let deleteButton = NSButton(title: "選択項目を削除", target: self, action: #selector(deleteSelectedClicked(_:)))
        deleteButton.bezelStyle = .rounded
        deleteButton.translatesAutoresizingMaskIntoConstraints = false

        let openFileButton = NSButton(title: "TSVをエディタで開く…", target: self, action: #selector(openTSVInEditor(_:)))
        openFileButton.bezelStyle = .rounded
        openFileButton.translatesAutoresizingMaskIntoConstraints = false

        let reloadButton = NSButton(title: "再読込", target: self, action: #selector(reloadClicked(_:)))
        reloadButton.bezelStyle = .rounded
        reloadButton.translatesAutoresizingMaskIntoConstraints = false

        countLabel = NSTextField(labelWithString: "0 件")
        countLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        countLabel.textColor = .secondaryLabelColor
        countLabel.translatesAutoresizingMaskIntoConstraints = false

        content.addSubview(readingField)
        content.addSubview(surfaceField)
        content.addSubview(categoryPopup)
        content.addSubview(addButton)
        content.addSubview(hintLabel)
        content.addSubview(scrollView)
        content.addSubview(deleteButton)
        content.addSubview(countLabel)
        content.addSubview(reloadButton)
        content.addSubview(openFileButton)

        NSLayoutConstraint.activate([
            readingField.topAnchor.constraint(equalTo: content.topAnchor, constant: 14),
            readingField.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            readingField.widthAnchor.constraint(greaterThanOrEqualToConstant: 150),

            surfaceField.centerYAnchor.constraint(equalTo: readingField.centerYAnchor),
            surfaceField.leadingAnchor.constraint(equalTo: readingField.trailingAnchor, constant: 8),
            surfaceField.widthAnchor.constraint(equalTo: readingField.widthAnchor),

            categoryPopup.centerYAnchor.constraint(equalTo: readingField.centerYAnchor),
            categoryPopup.leadingAnchor.constraint(equalTo: surfaceField.trailingAnchor, constant: 8),
            categoryPopup.widthAnchor.constraint(equalToConstant: 96),

            addButton.centerYAnchor.constraint(equalTo: readingField.centerYAnchor),
            addButton.leadingAnchor.constraint(equalTo: categoryPopup.trailingAnchor, constant: 8),
            addButton.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            addButton.widthAnchor.constraint(equalToConstant: 64),

            hintLabel.topAnchor.constraint(equalTo: readingField.bottomAnchor, constant: 6),
            hintLabel.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            hintLabel.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),

            scrollView.topAnchor.constraint(equalTo: hintLabel.bottomAnchor, constant: 10),
            scrollView.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            scrollView.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            scrollView.bottomAnchor.constraint(equalTo: deleteButton.topAnchor, constant: -12),

            deleteButton.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            deleteButton.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14),

            countLabel.centerYAnchor.constraint(equalTo: deleteButton.centerYAnchor),
            countLabel.leadingAnchor.constraint(equalTo: deleteButton.trailingAnchor, constant: 12),

            reloadButton.centerYAnchor.constraint(equalTo: deleteButton.centerYAnchor),
            reloadButton.trailingAnchor.constraint(equalTo: openFileButton.leadingAnchor, constant: -8),

            openFileButton.centerYAnchor.constraint(equalTo: deleteButton.centerYAnchor),
            openFileButton.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16)
        ])

        self.window = win
    }

    public func reloadData() {
        let dict = WakamurasakiRuntime.shared.userDictionary
        dict.reloadIfNeeded(force: true)
        cachedEntries = dict.entries
        tableView?.reloadData()
        countLabel?.stringValue = "\(cachedEntries.count) 件登録済み"
    }

    @objc private func addEntryClicked(_ sender: Any?) {
        let rawReading = readingField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawSurface = surfaceField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let selectedCatTitle = categoryPopup.selectedItem?.title ?? DictionaryCategory.general.rawValue
        let cat = DictionaryCategory.parse(selectedCatTitle)

        // If the user typed Romaji in `readingField` (e.g. "takanashi"), convert it cleanly to Hiragana!
        let normalizedReading: String
        if rawReading.allSatisfy({ $0.isASCII && ($0.isLetter || $0 == "-" || $0 == "'") }) {
            var comp = RomajiComposer()
            for ch in rawReading.lowercased() { comp.insert(ch) }
            normalizedReading = comp.hiraganaString(finalizeTrailingN: true)
        } else {
            normalizedReading = rawReading
        }

        guard let entry = UserDictionaryEntry(reading: normalizedReading, surface: rawSurface, category: cat) else {
            NSSound.beep()
            return
        }

        do {
            try WakamurasakiRuntime.shared.userDictionary.addEntry(entry)
            readingField.stringValue = ""
            surfaceField.stringValue = ""
            reloadData()
            window?.makeFirstResponder(readingField)
        } catch {
            NSSound.beep()
        }
    }

    @objc private func deleteSelectedClicked(_ sender: Any?) {
        let row = tableView.selectedRow
        guard row >= 0 && row < cachedEntries.count else {
            NSSound.beep()
            return
        }
        try? WakamurasakiRuntime.shared.userDictionary.removeEntry(at: row)
        reloadData()
    }

    @objc private func reloadClicked(_ sender: Any?) {
        reloadData()
    }

    @objc private func openTSVInEditor(_ sender: Any?) {
        guard let url = WakamurasakiRuntime.shared.userDictionary.fileURL else { return }
        NSWorkspace.shared.open(url)
    }

    // MARK: - NSTableViewDataSource & Delegate

    public func numberOfRows(in tableView: NSTableView) -> Int {
        cachedEntries.count
    }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row >= 0 && row < cachedEntries.count, let colID = tableColumn?.identifier else {
            return nil
        }
        let item = cachedEntries[row]
        let text: String
        switch colID.rawValue {
        case "reading":
            text = item.readingHiragana
        case "surface":
            text = item.surface
        case "category":
            text = item.category.rawValue
        default:
            text = ""
        }

        let cellID = NSUserInterfaceItemIdentifier("Cell_\(colID.rawValue)")
        let label: NSTextField
        if let reused = tableView.makeView(withIdentifier: cellID, owner: self) as? NSTextField {
            label = reused
        } else {
            label = NSTextField(labelWithString: "")
            label.identifier = cellID
            label.lineBreakMode = .byTruncatingTail
        }
        label.stringValue = text
        return label
    }
}
