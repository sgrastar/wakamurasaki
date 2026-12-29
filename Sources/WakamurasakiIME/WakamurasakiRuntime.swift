import AppKit
import Foundation
import WakamurasakiCore

/// Shared singleton runtime holding the warmed `ZenzEngine` and compressed `LearningStore`
/// across all `WakamurasakiInputController` client connections.
public final class WakamurasakiRuntime: @unchecked Sendable {
    public static let shared = WakamurasakiRuntime()

    private static let liveConversionDefaultsKey = "liveConversionEnabled"

    public let learningStore: LearningStore
    public let userDictionary: UserDictionary
    private let lock = NSLock()
    private var loadedEngine: ZenzEngine?
    private var loadedSystemDict: SystemDictionary?
    private var loadAttempted = false

    /// Persisted user preference for Live Conversion (defaults to `true`).
    public var liveConversionEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: Self.liveConversionDefaultsKey) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: Self.liveConversionDefaultsKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.liveConversionDefaultsKey)
        }
    }

    private init() {
        self.learningStore = LearningStore()
        self.userDictionary = UserDictionary()
        // Pre-warm neural model & mmap system dictionary asynchronously on startup
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            _ = self?.engine
            _ = self?.systemDictionary
        }
    }

    public var systemDictionary: SystemDictionary? {
        lock.lock()
        if let loadedSystemDict {
            lock.unlock()
            return loadedSystemDict
        }
        lock.unlock()

        for candidateDir in Self.candidateModelDirectories() {
            let dictURL = candidateDir.appendingPathComponent("system_dictionary.bin")
            if let sysDict = SystemDictionary(url: dictURL) {
                NSLog("[若紫] Mapped system_dictionary.bin (%d readings) from %@", sysDict.totalReadings, dictURL.path)
                lock.lock()
                self.loadedSystemDict = sysDict
                lock.unlock()
                return sysDict
            }
        }
        return nil
    }

    public var engine: ZenzEngine? {
        lock.lock()
        defer { lock.unlock() }
        if loadAttempted {
            return loadedEngine
        }
        loadAttempted = true

        for candidateDir in Self.candidateModelDirectories() {
            let safetensorsPath = candidateDir.appendingPathComponent("model.safetensors").path
            if FileManager.default.fileExists(atPath: safetensorsPath) {
                do {
                    let eng = try ZenzEngine(modelDirectory: candidateDir)
                    NSLog("[若紫] Loaded zenz-v3.5-xsmall from %@", candidateDir.path)
                    self.loadedEngine = eng
                    return eng
                } catch {
                    NSLog("[若紫] Failed loading model from %@: %@", candidateDir.path, String(describing: error))
                }
            }
        }
        NSLog("[若紫] Warning: model.safetensors not found in bundle or Application Support.")
        return nil
    }

    private static func candidateModelDirectories() -> [URL] {
        var dirs: [URL] = []
        if let resourceURL = Bundle.main.resourceURL {
            dirs.append(resourceURL.appendingPathComponent("Model", isDirectory: true))
            dirs.append(resourceURL)
        }
        if let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            dirs.append(appSupport.appendingPathComponent("Wakamurasaki/Model", isDirectory: true))
        }
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        dirs.append(cwd.appendingPathComponent("Resources/Model", isDirectory: true))
        return dirs
    }
}
