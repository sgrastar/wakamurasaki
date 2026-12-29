import Accelerate
import CWakamurasakiBLAS
import Foundation

public struct ZenzCandidate: Equatable, Hashable, Sendable {
    public let surface: String
    public let score: Float
    public let source: Source

    public enum Source: String, Sendable {
        case userDictionary
        case history
        case systemDictionary
        case neural
        case typoRescue
        case fallback
    }

    public init(surface: String, score: Float, source: Source) {
        self.surface = surface
        self.score = score
        self.source = source
    }
}

/// High-speed dedicated Swift + Accelerate inference engine for `Miwa-Keita/zenz-v3.5-xsmall`.
public final class ZenzEngine: @unchecked Sendable {
    public static let vocabSize = 6000
    public static let hiddenSize = 256
    public static let intermediateSize = 512
    public static let numLayers = 8
    public static let numQHeads = 8
    public static let numKVHeads = 2
    public static let headDim = 32
    public static let kvDim = numKVHeads * headDim // 64
    public static let perTokenKVStride = numLayers * kvDim // 512 floats (2 KB per token!)
    public static let qkvDim = (numQHeads + 2 * numKVHeads) * headDim // 384
    public static let numStreams = 4
    public static let joinedStreamDim = numStreams * hiddenSize // 1024
    public static let maxSeqLen = 256
    public static let rmsEps: Float = 1e-6

    private struct RouterWeights {
        let weight: [Float] // [8, 1024]
        let bias: [Float]   // [8]
    }

    private struct FFNWeights {
        let gateUp: [Float] // [1024, 256]
        let down: [Float]   // [256, 512]
    }

    private enum LayerMLP {
        case dense(FFNWeights)
        case moe(router: [Float], experts: [FFNWeights])
    }

    private struct LayerWeights {
        let attnRouter: RouterWeights
        let ffnRouter: RouterWeights
        let inputNorm: [Float]
        let postAttnNorm: [Float]
        let qkvProj: [Float]
        let oProj: [Float]
        let mlp: LayerMLP
    }

    private struct EngramWeights {
        let table2: TensorMeta
        let table3: TensorMeta
        let table4: TensorMeta
        let value: [Float]
        let query: [Float]
        let key: [Float]
    }

    /// Position-major compact KV cache (`[seqLen, numLayers, kvDim]`),
    /// so beam copies only duplicate `tokens.count * 2 KB` instead of a full 256-token buffer.
    public struct KVState {
        var kCache: [Float] = []
        var vCache: [Float] = []
        var tokens: [Int] = []

        mutating func truncate(to length: Int) {
            if tokens.count > length {
                tokens.removeSubrange(length..<tokens.count)
            }
            let targetFloats = length * ZenzEngine.perTokenKVStride
            if kCache.count > targetFloats {
                kCache.removeSubrange(targetFloats..<kCache.count)
            }
            if vCache.count > targetFloats {
                vCache.removeSubrange(targetFloats..<vCache.count)
            }
        }
    }

    public let tokenizer: ZenzTokenizer
    private let safetensors: SafetensorsFile
    private let embedWeights: [Float]
    private let finalNorm: [Float]
    private let engram: EngramWeights
    private let layers: [LayerWeights]
    private let ropeCos: [Float]
    private let ropeSin: [Float]

    private let lock = NSLock()
    private var cachedPromptState = KVState()
    private var cachedPromptLastLogits: [Float] = []

    private var residualBuf = [Float](repeating: 0, count: joinedStreamDim)
    private var norm1024Buf = [Float](repeating: 0, count: joinedStreamDim)
    private var gates8Buf = [Float](repeating: 0, count: 8)
    private var hiddenBuf = [Float](repeating: 0, count: hiddenSize)
    private var norm256Buf = [Float](repeating: 0, count: hiddenSize)
    private var qkvBuf = [Float](repeating: 0, count: qkvDim)
    private var attnOutBuf = [Float](repeating: 0, count: hiddenSize)
    private var proj256Buf = [Float](repeating: 0, count: hiddenSize)
    private var scoresSeqBuf = [Float](repeating: 0, count: maxSeqLen)
    private var gateUpBuf = [Float](repeating: 0, count: intermediateSize * 2)
    private var swigluBuf = [Float](repeating: 0, count: intermediateSize)
    private var moeScoresBuf = [Float](repeating: 0, count: 8)
    private var engramMemBuf = [Float](repeating: 0, count: 64)
    private var engramValBuf = [Float](repeating: 0, count: hiddenSize)
    private var engramQBuf = [Float](repeating: 0, count: 32)
    private var engramKBuf = [Float](repeating: 0, count: 32)

    public convenience init(modelDirectory: URL) throws {
        let modelURL = modelDirectory.appendingPathComponent("model.safetensors")
        let vocabURL = modelDirectory.appendingPathComponent("vocab.json")
        let mergesURL = modelDirectory.appendingPathComponent("merges.txt")
        let tokenizer = try ZenzTokenizer(vocabURL: vocabURL, mergesURL: mergesURL)
        try self.init(safetensorsURL: modelURL, tokenizer: tokenizer)
    }

    public init(safetensorsURL: URL, tokenizer: ZenzTokenizer) throws {
        self.tokenizer = tokenizer
        let st = try SafetensorsFile(url: safetensorsURL)
        self.safetensors = st

        self.embedWeights = try st.loadFloatArray(name: "embed_tokens.weight", expectedShape: [Self.vocabSize, Self.hiddenSize])
        self.finalNorm = try st.loadFloatArray(name: "norm.weight", expectedShape: [Self.hiddenSize])

        self.engram = EngramWeights(
            table2: try st.meta(for: "engram.table2", expectedShape: [131072, 32]),
            table3: try st.meta(for: "engram.table3", expectedShape: [524288, 16]),
            table4: try st.meta(for: "engram.table4", expectedShape: [262144, 16]),
            value: try st.loadFloatArray(name: "engram.value", expectedShape: [Self.hiddenSize, 64]),
            query: try st.loadFloatArray(name: "engram.query", expectedShape: [32, Self.hiddenSize]),
            key: try st.loadFloatArray(name: "engram.key", expectedShape: [32, 64])
        )

        let moeLayerIndices: Set<Int> = [3, 5, 7]
        var loadedLayers: [LayerWeights] = []
        loadedLayers.reserveCapacity(Self.numLayers)

        for l in 0..<Self.numLayers {
            let prefix = "layers.\(l)"
            let attnRouter = RouterWeights(
                weight: try st.loadFloatArray(name: "\(prefix).attn.router.weight", expectedShape: [8, Self.joinedStreamDim]),
                bias: try st.loadFloatArray(name: "\(prefix).attn.router.bias", expectedShape: [8])
            )
            let ffnRouter = RouterWeights(
                weight: try st.loadFloatArray(name: "\(prefix).ffn.router.weight", expectedShape: [8, Self.joinedStreamDim]),
                bias: try st.loadFloatArray(name: "\(prefix).ffn.router.bias", expectedShape: [8])
            )
            let inputNorm = try st.loadFloatArray(name: "\(prefix).input_layernorm.weight", expectedShape: [Self.hiddenSize])
            let postNorm = try st.loadFloatArray(name: "\(prefix).post_attention_layernorm.weight", expectedShape: [Self.hiddenSize])

            let qkv = try st.loadPackedFloatArray(
                names: [
                    "\(prefix).self_attn.q_proj.weight",
                    "\(prefix).self_attn.k_proj.weight",
                    "\(prefix).self_attn.v_proj.weight"
                ],
                expectedShapes: [
                    [Self.hiddenSize, Self.hiddenSize],
                    [Self.kvDim, Self.hiddenSize],
                    [Self.kvDim, Self.hiddenSize]
                ]
            )
            let oProj = try st.loadFloatArray(name: "\(prefix).self_attn.o_proj.weight", expectedShape: [Self.hiddenSize, Self.hiddenSize])

            let mlp: LayerMLP
            if moeLayerIndices.contains(l) {
                let router = try st.loadFloatArray(name: "\(prefix).mlp.router.weight", expectedShape: [8, Self.hiddenSize])
                var experts: [FFNWeights] = []
                experts.reserveCapacity(8)
                for e in 0..<8 {
                    let gateUp = try st.loadPackedFloatArray(
                        names: [
                            "\(prefix).mlp.experts.\(e).gate_proj.weight",
                            "\(prefix).mlp.experts.\(e).up_proj.weight"
                        ],
                        expectedShapes: [
                            [Self.intermediateSize, Self.hiddenSize],
                            [Self.intermediateSize, Self.hiddenSize]
                        ]
                    )
                    let down = try st.loadFloatArray(
                        name: "\(prefix).mlp.experts.\(e).down_proj.weight",
                        expectedShape: [Self.hiddenSize, Self.intermediateSize]
                    )
                    experts.append(FFNWeights(gateUp: gateUp, down: down))
                }
                mlp = .moe(router: router, experts: experts)
            } else {
                let gateUp = try st.loadPackedFloatArray(
                    names: [
                        "\(prefix).mlp.gate_proj.weight",
                        "\(prefix).mlp.up_proj.weight"
                    ],
                    expectedShapes: [
                        [Self.intermediateSize, Self.hiddenSize],
                        [Self.intermediateSize, Self.hiddenSize]
                    ]
                )
                let down = try st.loadFloatArray(
                    name: "\(prefix).mlp.down_proj.weight",
                    expectedShape: [Self.hiddenSize, Self.intermediateSize]
                )
                mlp = .dense(FFNWeights(gateUp: gateUp, down: down))
            }

            loadedLayers.append(
                LayerWeights(
                    attnRouter: attnRouter,
                    ffnRouter: ffnRouter,
                    inputNorm: inputNorm,
                    postAttnNorm: postNorm,
                    qkvProj: qkv,
                    oProj: oProj,
                    mlp: mlp
                )
            )
        }
        self.layers = loadedLayers

        let halfHead = Self.headDim / 2
        var cosTable = [Float](repeating: 0, count: Self.maxSeqLen * halfHead)
        var sinTable = [Float](repeating: 0, count: Self.maxSeqLen * halfHead)
        for pos in 0..<Self.maxSeqLen {
            for j in 0..<halfHead {
                let omega = powf(10_000.0, -Float(2 * j) / Float(Self.headDim))
                let angle = Float(pos) * omega
                cosTable[pos * halfHead + j] = cosf(angle)
                sinTable[pos * halfHead + j] = sinf(angle)
            }
        }
        self.ropeCos = cosTable
        self.ropeSin = sinTable
    }

    public func convertGreedy(readingKatakana: String, leftContext: String = "", maxNewTokens: Int = 32) -> String {
        let candidates = generateCandidates(
            readingKatakana: readingKatakana,
            leftContext: leftContext,
            beamWidth: 1,
            maxNewTokens: maxNewTokens
        )
        return candidates.first?.surface ?? readingKatakana
    }

    public func generateCandidates(
        readingKatakana: String,
        leftContext: String = "",
        beamWidth: Int = 4,
        maxNewTokens: Int = 32
    ) -> [ZenzCandidate] {
        if readingKatakana.isEmpty { return [] }
        let promptTokens = tokenizer.buildPromptTokens(readingKatakana: readingKatakana, leftContext: leftContext)
        guard !promptTokens.isEmpty, promptTokens.count < Self.maxSeqLen - 2 else {
            return []
        }

        lock.lock()
        defer { lock.unlock() }

        var commonPrefix = 0
        let maxCommon = min(cachedPromptState.tokens.count, promptTokens.count)
        while commonPrefix < maxCommon && cachedPromptState.tokens[commonPrefix] == promptTokens[commonPrefix] {
            commonPrefix += 1
        }

        var lastLogits = [Float](repeating: 0, count: Self.vocabSize)
        if commonPrefix == promptTokens.count && cachedPromptState.tokens.count == promptTokens.count && !cachedPromptLastLogits.isEmpty {
            lastLogits = cachedPromptLastLogits
        } else {
            cachedPromptState.truncate(to: commonPrefix)
            for idx in commonPrefix..<promptTokens.count {
                let computeLogits = (idx == promptTokens.count - 1)
                forwardSingleTokenLocked(
                    tokenID: promptTokens[idx],
                    state: &cachedPromptState,
                    computeLogits: computeLogits,
                    logitsOut: &lastLogits
                )
            }
            cachedPromptLastLogits = lastLogits
        }

        let effectiveMaxNew = min(
            maxNewTokens,
            min(Self.maxSeqLen - promptTokens.count, max(12, readingKatakana.count * 2 + 6))
        )

        if beamWidth <= 1 {
            var state = cachedPromptState
            var generated: [Int] = []
            generated.reserveCapacity(effectiveMaxNew)
            var currentLogits = lastLogits
            var logProbSum: Float = 0

            for _ in 0..<effectiveMaxNew {
                let (bestID, bestLogProb) = Self.top1Token(from: currentLogits)
                if bestID == tokenizer.eosTokenID {
                    break
                }
                logProbSum += bestLogProb
                generated.append(bestID)
                if state.tokens.count >= Self.maxSeqLen { break }
                forwardSingleTokenLocked(tokenID: bestID, state: &state, computeLogits: true, logitsOut: &currentLogits)
            }

            if let text = tokenizer.decode(generated, skipSpecialTokens: true), !text.isEmpty {
                let cleaned = Self.sanitizeSurface(text)
                if !cleaned.isEmpty {
                    let normScore = logProbSum / powf(Float(max(1, generated.count)), 0.7)
                    return [ZenzCandidate(surface: cleaned, score: normScore, source: .neural)]
                }
            }
            return []
        }

        struct Beam {
            var state: KVState
            var generated: [Int]
            var logProb: Float
            var nextLogits: [Float]
        }

        struct CompletedHypothesis {
            let tokens: [Int]
            let normalizedScore: Float
        }

        let initialTop = Self.topKTokens(from: lastLogits, k: beamWidth + 2, eosID: tokenizer.eosTokenID).top
        var activeBeams: [Beam] = []
        var completed: [CompletedHypothesis] = []

        for (tokID, lp) in initialTop {
            if tokID == tokenizer.eosTokenID || tokID <= tokenizer.bosTokenID {
                continue
            }
            var nextState = cachedPromptState
            var logits = [Float](repeating: 0, count: Self.vocabSize)
            forwardSingleTokenLocked(tokenID: tokID, state: &nextState, computeLogits: true, logitsOut: &logits)
            activeBeams.append(Beam(state: nextState, generated: [tokID], logProb: lp, nextLogits: logits))
            if activeBeams.count >= beamWidth { break }
        }

        for _ in 1..<effectiveMaxNew {
            if activeBeams.isEmpty { break }

            struct Proposal {
                let beamIndex: Int
                let tokenID: Int
                let totalLogProb: Float
                let normalizedScore: Float
            }

            var proposals: [Proposal] = []
            proposals.reserveCapacity(activeBeams.count * (beamWidth + 2))

            for (bIdx, beam) in activeBeams.enumerated() {
                let (topChoices, eosLP) = Self.topKTokens(from: beam.nextLogits, k: beamWidth + 1, eosID: tokenizer.eosTokenID)
                var sawEOS = false
                for (tokID, stepLP) in topChoices {
                    if tokID == tokenizer.unkTokenID || tokID == tokenizer.padTokenID || tokID == tokenizer.bosTokenID {
                        continue
                    }
                    if tokID == tokenizer.eosTokenID { sawEOS = true }
                    let newLP = beam.logProb + stepLP
                    let len = Float(beam.generated.count + (tokID == tokenizer.eosTokenID ? 0 : 1))
                    let norm = newLP / powf(max(1.0, len), 0.7)
                    proposals.append(Proposal(beamIndex: bIdx, tokenID: tokID, totalLogProb: newLP, normalizedScore: norm))
                }
                if !sawEOS && eosLP > -6.0 {
                    let newLP = beam.logProb + eosLP
                    let norm = newLP / powf(Float(max(1, beam.generated.count)), 0.7)
                    proposals.append(Proposal(beamIndex: bIdx, tokenID: tokenizer.eosTokenID, totalLogProb: newLP, normalizedScore: norm))
                }
            }

            proposals.sort { $0.normalizedScore > $1.normalizedScore }

            var nextBeams: [Beam] = []
            nextBeams.reserveCapacity(beamWidth)

            for prop in proposals {
                if prop.tokenID == tokenizer.eosTokenID {
                    completed.append(
                        CompletedHypothesis(
                            tokens: activeBeams[prop.beamIndex].generated,
                            normalizedScore: prop.normalizedScore
                        )
                    )
                    continue
                }
                if nextBeams.count >= beamWidth {
                    continue
                }
                let parent = activeBeams[prop.beamIndex]
                if parent.state.tokens.count >= Self.maxSeqLen {
                    continue
                }
                var childState = parent.state
                var childGenerated = parent.generated
                childGenerated.append(prop.tokenID)
                var childLogits = [Float](repeating: 0, count: Self.vocabSize)
                forwardSingleTokenLocked(tokenID: prop.tokenID, state: &childState, computeLogits: true, logitsOut: &childLogits)
                nextBeams.append(Beam(state: childState, generated: childGenerated, logProb: prop.totalLogProb, nextLogits: childLogits))
            }

            activeBeams = nextBeams
            if completed.count >= beamWidth,
               let bestAlive = activeBeams.map({ $0.logProb / powf(Float(max(1, $0.generated.count)), 0.7) }).max() {
                let sortedDone = completed.map(\.normalizedScore).sorted(by: >)
                let kthDone = sortedDone[min(beamWidth - 1, sortedDone.count - 1)]
                if kthDone > bestAlive {
                    break
                }
            }
        }

        // Only fold remaining unfinished beams by charging their true EOS step log-probability
        for beam in activeBeams {
            let (_, eosLP) = Self.topKTokens(from: beam.nextLogits, k: 1, eosID: tokenizer.eosTokenID)
            let totalLP = beam.logProb + eosLP
            let norm = totalLP / powf(Float(max(1, beam.generated.count)), 0.7)
            completed.append(CompletedHypothesis(tokens: beam.generated, normalizedScore: norm))
        }

        completed.sort { $0.normalizedScore > $1.normalizedScore }

        let inputHasTrailingPunct = Self.endsWithPunctuation(readingKatakana)
        let bestScore = completed.first?.normalizedScore ?? 0

        var seen = Set<String>()
        var results: [ZenzCandidate] = []
        results.reserveCapacity(beamWidth)

        for hyp in completed {
            guard let rawText = tokenizer.decode(hyp.tokens, skipSpecialTokens: true, requireValidUTF8: true) else {
                continue
            }
            let cleaned = Self.sanitizeSurface(rawText)
            guard !cleaned.isEmpty, !seen.contains(cleaned) else { continue }

            // Filter low-probability beam tails that hallucinate unrequested trailing punctuation (e.g. "食べる!")
            if !results.isEmpty && !inputHasTrailingPunct && Self.endsWithPunctuation(cleaned) && hyp.normalizedScore < bestScore - 2.0 {
                continue
            }

            seen.insert(cleaned)
            results.append(ZenzCandidate(surface: cleaned, score: hyp.normalizedScore, source: .neural))
            if results.count >= beamWidth {
                break
            }
        }
        return results
    }

    /// Evaluates the exact length-normalized neural log-probability of candidate `surfaces`
    /// given `(leftContext, readingKatakana)`, reusing `cachedPromptState` for ~0.3ms/token speed.
    public func scoreCandidateSurfaces(
        _ surfaces: [String],
        readingKatakana: String,
        leftContext: String = ""
    ) -> [String: Float] {
        guard !surfaces.isEmpty, !readingKatakana.isEmpty else { return [:] }
        let promptTokens = tokenizer.buildPromptTokens(readingKatakana: readingKatakana, leftContext: leftContext)
        guard !promptTokens.isEmpty, promptTokens.count < Self.maxSeqLen - 2 else { return [:] }

        lock.lock()
        defer { lock.unlock() }

        var commonPrefix = 0
        let maxCommon = min(cachedPromptState.tokens.count, promptTokens.count)
        while commonPrefix < maxCommon && cachedPromptState.tokens[commonPrefix] == promptTokens[commonPrefix] {
            commonPrefix += 1
        }

        var promptLogits = [Float](repeating: 0, count: Self.vocabSize)
        if commonPrefix == promptTokens.count && cachedPromptState.tokens.count == promptTokens.count && !cachedPromptLastLogits.isEmpty {
            promptLogits = cachedPromptLastLogits
        } else {
            cachedPromptState.truncate(to: commonPrefix)
            for idx in commonPrefix..<promptTokens.count {
                let computeLogits = (idx == promptTokens.count - 1)
                forwardSingleTokenLocked(
                    tokenID: promptTokens[idx],
                    state: &cachedPromptState,
                    computeLogits: computeLogits,
                    logitsOut: &promptLogits
                )
            }
            cachedPromptLastLogits = promptLogits
        }

        var scores: [String: Float] = [:]
        scores.reserveCapacity(surfaces.count)

        for surface in surfaces {
            if scores[surface] != nil { continue }
            let targetTokens = tokenizer.encode(surface)
            guard !targetTokens.isEmpty, promptTokens.count + targetTokens.count < Self.maxSeqLen else {
                continue
            }

            var state = cachedPromptState
            var currentLogits = promptLogits
            var totalLP: Float = 0

            for tok in targetTokens {
                totalLP += Self.tokenLogProb(tokenID: tok, from: currentLogits)
                forwardSingleTokenLocked(tokenID: tok, state: &state, computeLogits: true, logitsOut: &currentLogits)
            }
            // Include EOS log-probability so partial prefixes aren't artificially favored
            totalLP += Self.tokenLogProb(tokenID: tokenizer.eosTokenID, from: currentLogits)
            let norm = totalLP / powf(Float(max(1, targetTokens.count)), 0.7)
            scores[surface] = norm
        }

        return scores
    }

    private static let trailingPunctSet: Set<Character> = ["!", "！", "?", "？", "。", "、", ".", ",", ")", "）", "]", "」"]

    private static func endsWithPunctuation(_ text: String) -> Bool {
        guard let last = text.last else { return false }
        return trailingPunctSet.contains(last)
    }

    private static func sanitizeSurface(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(text.unicodeScalars.count)
        for s in text.unicodeScalars {
            if s.value >= 0xEE00 && s.value <= 0xEE0F {
                break
            }
            scalars.append(s)
        }
        return String(scalars)
    }

    // MARK: - Single-Token Forward Pass

    private func forwardSingleTokenLocked(
        tokenID: Int,
        state: inout KVState,
        computeLogits: Bool,
        logitsOut: inout [Float]
    ) {
        let pos = state.tokens.count
        precondition(pos < Self.maxSeqLen, "Sequence position exceeded maxSeqLen (256)")
        let safeToken = (tokenID >= 0 && tokenID < Self.vocabSize) ? tokenID : tokenizer.unkTokenID
        state.tokens.append(safeToken)
        state.kCache.append(contentsOf: repeatElement(Float(0), count: Self.perTokenKVStride))
        state.vCache.append(contentsOf: repeatElement(Float(0), count: Self.perTokenKVStride))

        let embOffset = safeToken * Self.hiddenSize
        embedWeights.withUnsafeBufferPointer { embPtr in
            let tokenEmb = embPtr.baseAddress!.advanced(by: embOffset)
            residualBuf.withUnsafeMutableBufferPointer { resPtr in
                for s in 0..<Self.numStreams {
                    memcpy(
                        resPtr.baseAddress!.advanced(by: s * Self.hiddenSize),
                        tokenEmb,
                        Self.hiddenSize * MemoryLayout<Float>.size
                    )
                }
            }
        }

        let engramSlots = computeEngramSlots(tokens: state.tokens, pos: pos)
        let seqLen = pos + 1
        let attnScale: Float = 1.0 / sqrtf(Float(Self.headDim))
        let headsPerKV = Self.numQHeads / Self.numKVHeads
        let halfHead = Self.headDim / 2
        let ropeBase = pos * halfHead

        for layerIdx in 0..<Self.numLayers {
            let layer = layers[layerIdx]

            let attnWrite = applyStreamRouter(router: layer.attnRouter, residual: &residualBuf, hiddenOut: &hiddenBuf)

            if layerIdx == 1 {
                applyEngram(slots: engramSlots, hidden: &hiddenBuf)
            }

            Self.rmsNormWeighted(input: hiddenBuf, weight: layer.inputNorm, count: Self.hiddenSize, output: &norm256Buf)
            Self.matVecMul(matrix: layer.qkvProj, rows: Self.qkvDim, cols: Self.hiddenSize, vector: norm256Buf, output: &qkvBuf)

            ropeCos.withUnsafeBufferPointer { cosPtr in
                ropeSin.withUnsafeBufferPointer { sinPtr in
                    let c = cosPtr.baseAddress!.advanced(by: ropeBase)
                    let s = sinPtr.baseAddress!.advanced(by: ropeBase)
                    qkvBuf.withUnsafeMutableBufferPointer { qkvPtr in
                        for h in 0..<Self.numQHeads {
                            Self.applyRoPEInPlace(head: qkvPtr.baseAddress!.advanced(by: h * Self.headDim), cos: c, sin: s, halfDim: halfHead)
                        }
                        for h in 0..<Self.numKVHeads {
                            Self.applyRoPEInPlace(head: qkvPtr.baseAddress!.advanced(by: Self.hiddenSize + h * Self.headDim), cos: c, sin: s, halfDim: halfHead)
                        }
                    }
                }
            }

            let posLayerOffset = pos * Self.perTokenKVStride + layerIdx * Self.kvDim
            qkvBuf.withUnsafeBufferPointer { qkvPtr in
                _ = state.kCache.withUnsafeMutableBufferPointer { kDst in
                    memcpy(
                        kDst.baseAddress!.advanced(by: posLayerOffset),
                        qkvPtr.baseAddress!.advanced(by: Self.hiddenSize),
                        Self.kvDim * MemoryLayout<Float>.size
                    )
                }
                _ = state.vCache.withUnsafeMutableBufferPointer { vDst in
                    memcpy(
                        vDst.baseAddress!.advanced(by: posLayerOffset),
                        qkvPtr.baseAddress!.advanced(by: Self.hiddenSize + Self.kvDim),
                        Self.kvDim * MemoryLayout<Float>.size
                    )
                }
            }

            qkvBuf.withUnsafeBufferPointer { qkvPtr in
                state.kCache.withUnsafeBufferPointer { kCachePtr in
                    state.vCache.withUnsafeBufferPointer { vCachePtr in
                        attnOutBuf.withUnsafeMutableBufferPointer { outPtr in
                            scoresSeqBuf.withUnsafeMutableBufferPointer { scorePtr in
                                let scores = scorePtr.baseAddress!
                                let layerOffset = layerIdx * Self.kvDim
                                for qh in 0..<Self.numQHeads {
                                    let kvh = qh / headsPerKV
                                    let kvHeadOffset = layerOffset + kvh * Self.headDim
                                    let qHead = qkvPtr.baseAddress!.advanced(by: qh * Self.headDim)
                                    let outHead = outPtr.baseAddress!.advanced(by: qh * Self.headDim)

                                    var maxScore: Float = -.greatestFiniteMagnitude
                                    for t in 0..<seqLen {
                                        let kHead = kCachePtr.baseAddress!.advanced(by: t * Self.perTokenKVStride + kvHeadOffset)
                                        var dot: Float = 0
                                        vDSP_dotpr(qHead, 1, kHead, 1, &dot, vDSP_Length(Self.headDim))
                                        let scaled = dot * attnScale
                                        scores[t] = scaled
                                        if scaled > maxScore { maxScore = scaled }
                                    }

                                    var sumExp: Float = 0
                                    for t in 0..<seqLen {
                                        let e = expf(scores[t] - maxScore)
                                        scores[t] = e
                                        sumExp += e
                                    }
                                    let invSum = 1.0 / sumExp
                                    vDSP_vsmul(scores, 1, [invSum], scores, 1, vDSP_Length(seqLen))

                                    memset(outHead, 0, Self.headDim * MemoryLayout<Float>.size)
                                    for t in 0..<seqLen {
                                        let w = scores[t]
                                        let vHead = vCachePtr.baseAddress!.advanced(by: t * Self.perTokenKVStride + kvHeadOffset)
                                        vDSP_vsma(vHead, 1, [w], outHead, 1, outHead, 1, vDSP_Length(Self.headDim))
                                    }
                                }
                            }
                        }
                    }
                }
            }

            Self.matVecMul(matrix: layer.oProj, rows: Self.hiddenSize, cols: Self.hiddenSize, vector: attnOutBuf, output: &proj256Buf)
            Self.addGatedResidual(residual: &residualBuf, branch: proj256Buf, writeGates: attnWrite)

            let ffnWrite = applyStreamRouter(router: layer.ffnRouter, residual: &residualBuf, hiddenOut: &hiddenBuf)
            Self.rmsNormWeighted(input: hiddenBuf, weight: layer.postAttnNorm, count: Self.hiddenSize, output: &norm256Buf)

            switch layer.mlp {
            case .dense(let ffn):
                runSwiGLUFFN(ffn: ffn, input: norm256Buf, output: &proj256Buf)
            case .moe(let routerWeight, let experts):
                Self.matVecMul(matrix: routerWeight, rows: 8, cols: Self.hiddenSize, vector: norm256Buf, output: &moeScoresBuf)
                var bestIdx = 0
                var bestVal = moeScoresBuf[0]
                for e in 1..<8 where moeScoresBuf[e] > bestVal {
                    bestVal = moeScoresBuf[e]
                    bestIdx = e
                }
                runSwiGLUFFN(ffn: experts[bestIdx], input: norm256Buf, output: &proj256Buf)
            }

            Self.addGatedResidual(residual: &residualBuf, branch: proj256Buf, writeGates: ffnWrite)
        }

        guard computeLogits else { return }

        residualBuf.withUnsafeBufferPointer { resPtr in
            hiddenBuf.withUnsafeMutableBufferPointer { avgPtr in
                let s0 = resPtr.baseAddress!
                let s1 = s0.advanced(by: Self.hiddenSize)
                let s2 = s1.advanced(by: Self.hiddenSize)
                let s3 = s2.advanced(by: Self.hiddenSize)
                let dst = avgPtr.baseAddress!
                for d in 0..<Self.hiddenSize {
                    dst[d] = 0.25 * (s0[d] + s1[d] + s2[d] + s3[d])
                }
            }
        }
        Self.rmsNormWeighted(input: hiddenBuf, weight: finalNorm, count: Self.hiddenSize, output: &norm256Buf)
        Self.matVecMul(matrix: embedWeights, rows: Self.vocabSize, cols: Self.hiddenSize, vector: norm256Buf, output: &logitsOut)
    }

    @inline(__always)
    private func computeEngramSlots(tokens: [Int], pos: Int) -> (Int, Int, Int) {
        @inline(__always)
        func at(_ lag: Int) -> Int32 {
            let idx = pos - lag
            return idx >= 0 ? Int32(tokens[idx]) : Int32(Self.vocabSize)
        }

        @inline(__always)
        func isOutputMarker(_ i: Int) -> Bool {
            at(i) == 203 && at(i + 1) == 120 && at(i + 2) == 172
        }

        let markers = (isOutputMarker(0), isOutputMarker(1), isOutputMarker(2), isOutputMarker(3))
        let seedSalt = Int32(bitPattern: 0x9E3779B1)
        let salts: (Int32, Int32, Int32) = (
            Int32(bitPattern: 0x85EBCA77),
            Int32(bitPattern: 0xC2B2AE3D),
            Int32(bitPattern: 0x27D4EB2F)
        )
        let mixConst = Int32(bitPattern: 0x7FEB352D)

        let firstTok = markers.0 ? at(3) : at(0)
        var code = (firstTok &+ 1) &* seedSalt
        var recent = markers.0

        @inline(__always)
        func step(lag: Int, marker: Bool, salt: Int32, mask: Int32) -> Int {
            recent = recent || marker
            let tok = recent ? at(lag + 3) : at(lag)
            code = code ^ ((tok &+ 1) &* salt)
            let mixed = (code ^ ((code >> 16) & 0xFFFF)) &* mixConst
            let slot = (mixed ^ ((mixed >> 15) & 0x1FFFF)) & mask
            return Int(slot)
        }

        return (
            step(lag: 1, marker: markers.1, salt: salts.0, mask: 131072 - 1),
            step(lag: 2, marker: markers.2, salt: salts.1, mask: 524288 - 1),
            step(lag: 3, marker: markers.3, salt: salts.2, mask: 262144 - 1)
        )
    }

    private func applyEngram(slots: (Int, Int, Int), hidden: inout [Float]) {
        engramMemBuf.withUnsafeMutableBufferPointer { memPtr in
            let base = memPtr.baseAddress!
            safetensors.readBF16Row(table: engram.table2, row: slots.0, into: base)
            safetensors.readBF16Row(table: engram.table3, row: slots.1, into: base.advanced(by: 32))
            safetensors.readBF16Row(table: engram.table4, row: slots.2, into: base.advanced(by: 48))
        }

        Self.matVecMul(matrix: engram.value, rows: Self.hiddenSize, cols: 64, vector: engramMemBuf, output: &engramValBuf)
        Self.matVecMul(matrix: engram.query, rows: 32, cols: Self.hiddenSize, vector: hidden, output: &engramQBuf)
        Self.matVecMul(matrix: engram.key, rows: 32, cols: 64, vector: engramMemBuf, output: &engramKBuf)

        Self.rmsNormUnweightedInPlace(vector: &engramQBuf, count: 32)
        Self.rmsNormUnweightedInPlace(vector: &engramKBuf, count: 32)

        var dot: Float = 0
        vDSP_dotpr(engramQBuf, 1, engramKBuf, 1, &dot, vDSP_Length(32))
        let score = dot * (1.0 / sqrtf(32.0))
        let gate = 2.0 / (1.0 + expf(-score))

        vDSP_vsma(engramValBuf, 1, [gate], hidden, 1, &hidden, 1, vDSP_Length(Self.hiddenSize))
    }

    private func applyStreamRouter(
        router: RouterWeights,
        residual: inout [Float],
        hiddenOut: inout [Float]
    ) -> SIMD4<Float> {
        Self.rmsNormUnweighted(input: residual, count: Self.joinedStreamDim, output: &norm1024Buf)
        Self.matVecMul(matrix: router.weight, rows: 8, cols: Self.joinedStreamDim, vector: norm1024Buf, output: &gates8Buf)
        for i in 0..<8 {
            gates8Buf[i] += router.bias[i]
        }

        let maxR = max(max(gates8Buf[0], gates8Buf[1]), max(gates8Buf[2], gates8Buf[3]))
        let r0 = expf(gates8Buf[0] - maxR)
        let r1 = expf(gates8Buf[1] - maxR)
        let r2 = expf(gates8Buf[2] - maxR)
        let r3 = expf(gates8Buf[3] - maxR)
        let invR = 1.0 / (r0 + r1 + r2 + r3)
        let read = SIMD4<Float>(r0 * invR, r1 * invR, r2 * invR, r3 * invR)

        let write = SIMD4<Float>(
            2.0 / (1.0 + expf(-gates8Buf[4])),
            2.0 / (1.0 + expf(-gates8Buf[5])),
            2.0 / (1.0 + expf(-gates8Buf[6])),
            2.0 / (1.0 + expf(-gates8Buf[7]))
        )

        residual.withUnsafeBufferPointer { resPtr in
            hiddenOut.withUnsafeMutableBufferPointer { outPtr in
                let s0 = resPtr.baseAddress!
                let s1 = s0.advanced(by: Self.hiddenSize)
                let s2 = s1.advanced(by: Self.hiddenSize)
                let s3 = s2.advanced(by: Self.hiddenSize)
                let dst = outPtr.baseAddress!

                vDSP_vsmul(s0, 1, [read[0]], dst, 1, vDSP_Length(Self.hiddenSize))
                vDSP_vsma(s1, 1, [read[1]], dst, 1, dst, 1, vDSP_Length(Self.hiddenSize))
                vDSP_vsma(s2, 1, [read[2]], dst, 1, dst, 1, vDSP_Length(Self.hiddenSize))
                vDSP_vsma(s3, 1, [read[3]], dst, 1, dst, 1, vDSP_Length(Self.hiddenSize))
            }
        }
        return write
    }

    private func runSwiGLUFFN(ffn: FFNWeights, input: [Float], output: inout [Float]) {
        Self.matVecMul(
            matrix: ffn.gateUp,
            rows: Self.intermediateSize * 2,
            cols: Self.hiddenSize,
            vector: input,
            output: &gateUpBuf
        )
        gateUpBuf.withUnsafeBufferPointer { guPtr in
            swigluBuf.withUnsafeMutableBufferPointer { actPtr in
                let gate = guPtr.baseAddress!
                let up = gate.advanced(by: Self.intermediateSize)
                let dst = actPtr.baseAddress!
                for i in 0..<Self.intermediateSize {
                    let g = gate[i]
                    dst[i] = (g / (1.0 + expf(-g))) * up[i]
                }
            }
        }
        Self.matVecMul(
            matrix: ffn.down,
            rows: Self.hiddenSize,
            cols: Self.intermediateSize,
            vector: swigluBuf,
            output: &output
        )
    }

    @inline(__always)
    private static func addGatedResidual(residual: inout [Float], branch: [Float], writeGates: SIMD4<Float>) {
        branch.withUnsafeBufferPointer { brPtr in
            residual.withUnsafeMutableBufferPointer { resPtr in
                let br = brPtr.baseAddress!
                for s in 0..<numStreams {
                    let dst = resPtr.baseAddress!.advanced(by: s * hiddenSize)
                    let g = writeGates[s]
                    vDSP_vsma(br, 1, [g], dst, 1, dst, 1, vDSP_Length(hiddenSize))
                }
            }
        }
    }

    @inline(__always)
    private static func applyRoPEInPlace(
        head: UnsafeMutablePointer<Float>,
        cos: UnsafePointer<Float>,
        sin: UnsafePointer<Float>,
        halfDim: Int
    ) {
        for j in 0..<halfDim {
            let f = head[j]
            let s = head[j + halfDim]
            let cVal = cos[j]
            let sVal = sin[j]
            head[j] = f * cVal - s * sVal
            head[j + halfDim] = s * cVal + f * sVal
        }
    }

    @inline(__always)
    private static func rmsNormUnweighted(input: [Float], count: Int, output: inout [Float]) {
        var meanSq: Float = 0
        vDSP_measqv(input, 1, &meanSq, vDSP_Length(count))
        let scale = 1.0 / sqrtf(meanSq + rmsEps)
        vDSP_vsmul(input, 1, [scale], &output, 1, vDSP_Length(count))
    }

    @inline(__always)
    private static func rmsNormUnweightedInPlace(vector: inout [Float], count: Int) {
        var meanSq: Float = 0
        vDSP_measqv(vector, 1, &meanSq, vDSP_Length(count))
        let scale = 1.0 / sqrtf(meanSq + rmsEps)
        vDSP_vsmul(vector, 1, [scale], &vector, 1, vDSP_Length(count))
    }

    @inline(__always)
    private static func rmsNormWeighted(input: [Float], weight: [Float], count: Int, output: inout [Float]) {
        var meanSq: Float = 0
        vDSP_measqv(input, 1, &meanSq, vDSP_Length(count))
        let scale = 1.0 / sqrtf(meanSq + rmsEps)
        vDSP_vsmul(input, 1, [scale], &output, 1, vDSP_Length(count))
        vDSP_vmul(output, 1, weight, 1, &output, 1, vDSP_Length(count))
    }

    @inline(__always)
    private static func matVecMul(
        matrix: [Float],
        rows: Int,
        cols: Int,
        vector: [Float],
        output: inout [Float]
    ) {
        matrix.withUnsafeBufferPointer { matPtr in
            vector.withUnsafeBufferPointer { vecPtr in
                output.withUnsafeMutableBufferPointer { outPtr in
                    wakamurasaki_sgemv(
                        Int32(rows),
                        Int32(cols),
                        matPtr.baseAddress!,
                        vecPtr.baseAddress!,
                        outPtr.baseAddress!
                    )
                }
            }
        }
    }

    private static func top1Token(from logits: [Float]) -> (Int, Float) {
        var maxVal: Float = -.greatestFiniteMagnitude
        var maxIdx: vDSP_Length = 0
        vDSP_maxvi(logits, 1, &maxVal, &maxIdx, vDSP_Length(logits.count))

        var sumExp: Float = 0
        for v in logits {
            sumExp += expf(v - maxVal)
        }
        let logProb = -logf(sumExp)
        return (Int(maxIdx), logProb)
    }

    private static func topKTokens(from logits: [Float], k: Int, eosID: Int) -> (top: [(Int, Float)], eosLogProb: Float) {
        let limit = min(k, logits.count)
        var top: [(Int, Float)] = []
        top.reserveCapacity(limit + 1)

        var maxVal: Float = -.greatestFiniteMagnitude
        for v in logits where v > maxVal {
            maxVal = v
        }

        var sumExp: Float = 0
        for (idx, val) in logits.enumerated() {
            sumExp += expf(val - maxVal)
            if top.count < limit {
                top.append((idx, val))
                if top.count == limit {
                    top.sort { $0.1 > $1.1 }
                }
            } else if val > top[limit - 1].1 {
                top[limit - 1] = (idx, val)
                var pos = limit - 1
                while pos > 0 && top[pos].1 > top[pos - 1].1 {
                    top.swapAt(pos, pos - 1)
                    pos -= 1
                }
            }
        }

        let logZ = maxVal + logf(sumExp)
        let eosLP = logits[eosID] - logZ
        return (top.map { ($0.0, $0.1 - logZ) }, eosLP)
    }

    @inline(__always)
    private static func tokenLogProb(tokenID: Int, from logits: [Float]) -> Float {
        guard tokenID >= 0 && tokenID < logits.count else { return -20.0 }
        var maxVal: Float = -.greatestFiniteMagnitude
        vDSP_maxv(logits, 1, &maxVal, vDSP_Length(logits.count))
        var sumExp: Float = 0
        for v in logits {
            sumExp += expf(v - maxVal)
        }
        return logits[tokenID] - (maxVal + logf(sumExp))
    }
}
