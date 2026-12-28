import Foundation
import WakamurasakiCore

@main
struct WakamurasakiCLI {
    static func main() throws {
        let args = Array(CommandLine.arguments.dropFirst())
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        var modelDir = cwd.appendingPathComponent("Resources/Model")
        var dictURL = UserDictionary.defaultDictionaryURL()
        var context = ""
        var beamWidth = 5
        var runBench = false
        var readings: [String] = []

        var i = 0
        while i < args.count {
            switch args[i] {
            case "--model-dir":
                i += 1
                if i < args.count { modelDir = URL(fileURLWithPath: args[i]) }
            case "--dict":
                i += 1
                if i < args.count { dictURL = URL(fileURLWithPath: args[i]) }
            case "--dict-list":
                let dict = UserDictionary(fileURL: dictURL)
                let entries = dict.entries
                print("[若紫] ユーザー辞書 (\(dict.fileURL?.path ?? "memory")): \(entries.count) 件")
                for (idx, e) in entries.enumerated() {
                    print("  \(idx + 1). \(e.readingHiragana)\t→ \(e.surface) [\(e.category.rawValue)]" + (e.comment.isEmpty ? "" : " (\(e.comment))"))
                }
                return
            case "--dict-add":
                guard i + 2 < args.count else {
                    fputs("Usage: wakamurasaki-cli --dict-add <よみ> <表記> [姓|名|人名|固有名詞|一般]\n", stderr)
                    exit(1)
                }
                let reading = args[i + 1]
                let surface = args[i + 2]
                var cat: DictionaryCategory = .general
                if i + 3 < args.count && !args[i + 3].hasPrefix("-") {
                    cat = DictionaryCategory.parse(args[i + 3])
                    i += 3
                } else {
                    i += 2
                }
                let dict = UserDictionary(fileURL: dictURL)
                guard let entry = UserDictionaryEntry(reading: reading, surface: surface, category: cat) else {
                    fputs("Invalid dictionary entry.\n", stderr)
                    exit(1)
                }
                try dict.addEntry(entry)
                print("[若紫] 追加しました: \(entry.readingHiragana) → \(entry.surface) [\(entry.category.rawValue)]")
                print("保存先: \(dict.fileURL?.path ?? "")")
                return
            case "--context", "-c":
                i += 1
                if i < args.count { context = args[i] }
            case "--beam", "-b":
                i += 1
                if i < args.count, let v = Int(args[i]) { beamWidth = v }
            case "--bench":
                runBench = true
            default:
                readings.append(args[i])
            }
            i += 1
        }

        let t0 = CFAbsoluteTimeGetCurrent()
        let engine = try ZenzEngine(modelDirectory: modelDir)
        let loadMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        print(String(format: "[若紫] Loaded zenz-v3.5-xsmall in %.1f ms", loadMs))

        let userDict = UserDictionary(fileURL: dictURL)
        let sysDict = SystemDictionary(url: modelDir.appendingPathComponent("system_dictionary.bin"))
        let session = ConversionSession(engine: engine, userDictionary: userDict, systemDictionary: sysDict)
        session.beamWidth = beamWidth

        if readings.isEmpty {
            readings = [
                "キョウトデハタラク",
                "ジサクノカナカンジヘンカンエンジンヲツクル",
                "ワカムラサキハゲンジモノガタリノマキメイデス"
            ]
        }

        for reading in readings {
            session.reset()
            if !context.isEmpty {
                session.setExternalLeftContext(context)
            }
            let hira = RomajiComposer.katakanaToHiragana(reading)
            for ch in hira {
                _ = session.handle(.character(ch, shiftHeld: false))
            }
            let start = CFAbsoluteTimeGetCurrent()
            let res = session.handle(.space(shiftHeld: false))
            let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
            print("\n読み: \(reading)" + (context.isEmpty ? "" : " (文脈: \(context))") + String(format: " [%.2f ms]", elapsedMs))
            for (idx, cand) in res.renderState.candidates.prefix(beamWidth + 2).enumerated() {
                print(String(format: "  %d. %@ [%@] (score: %.3f)", idx + 1, cand.surface, cand.source.rawValue, cand.score))
            }
        }

        if runBench {
            _ = engine.convertGreedy(readingKatakana: "キョウトデハタラク")
            let iterations = 50
            let benchStart = CFAbsoluteTimeGetCurrent()
            for idx in 0..<iterations {
                let ctx = idx.isMultiple(of: 2) ? "明日から" : "春から"
                _ = engine.convertGreedy(readingKatakana: "キョウトデハタラク", leftContext: ctx)
            }
            let avgMs = ((CFAbsoluteTimeGetCurrent() - benchStart) * 1000.0) / Double(iterations)
            print(String(format: "\n[Benchmark] Greedy full conversion avg: %.2f ms / phrase (%d runs)", avgMs, iterations))
        }
    }
}
