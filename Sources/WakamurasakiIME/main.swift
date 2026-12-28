import AppKit
import InputMethodKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var server: IMKServer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        installStandardEditingMenu()

        let bundleID = Bundle.main.bundleIdentifier ?? "com.wakamurasaki.inputmethod.Wakamurasaki"
        let connectionName = (Bundle.main.infoDictionary?["InputMethodConnectionName"] as? String)
            ?? "com.wakamurasaki.inputmethod.Wakamurasaki_Connection"

        server = IMKServer(name: connectionName, bundleIdentifier: bundleID)
        _ = WakamurasakiRuntime.shared
        NSLog("[若紫] IMKServer started (connection: %@, bundle: %@)", connectionName, bundleID)
    }

    func applicationWillTerminate(_ notification: Notification) {
        try? WakamurasakiRuntime.shared.learningStore.flushToDisk()
    }

    /// Provides standard Cmd+X/C/V/A/W key equivalents for text fields inside the User Dictionary window.
    private func installStandardEditingMenu() {
        let mainMenu = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "ウィンドウを閉じる", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "編集")
        editMenu.addItem(withTitle: "取り消す", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "やり直す", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "カット", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "コピー", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "ペースト", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "すべてを選択", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        NSApp.mainMenu = mainMenu
    }
}

@main
struct WakamurasakiIMEMain {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}
