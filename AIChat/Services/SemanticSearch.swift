import Foundation

#if canImport(MLXEmbedders)
import MLX
import MLXNN
import MLXLMCommon
import MLXEmbedders
import MLXHuggingFace
import Tokenizers
#endif

/// Sémantické hledání v přílohách přes embedding model multilingual-e5 (XLM-RoBERTa).
///
/// Doplňuje BM25 v `DocumentIndex`, nenahrazuje ho: čísla, názvy položek a přesné
/// formulace trefí líp shoda na slovech, zato embeddingy najdou pasáž i tehdy, když
/// dotaz s textem nesdílí jediné slovo – typicky český dotaz nad anglickým 10-K,
/// kde se dosud musel nejdřív překládat přes model, který odpovídá.
///
/// Model je volitelný (Nastavení → Parametry → „Sémantické hledání“), stahuje se zvlášť
/// a do chatovacích modelů se nemíchá. Vektory podkladu se počítají jednou a drží se,
/// dokud se podklad nezmění; ke každému dotazu se pak počítá už jen jeden krátký průchod.
enum SemanticSearch {
    /// Repozitář modelu. Váhy jsou ve float16 (1,1 GB), při načtení se kvantizují na 8 bitů.
    static let repo = "mlx-community/multilingual-e5-large-mlx"
    static let title = "Multilingual E5 Large"
    static let sizeLabel = "1,1 GB"

    static var folderName: String { ModelPaths.mlxFolderName(repo: repo) }
    static var modelID: String { "mlx:" + folderName }
    static var directory: URL { ModelPaths.mlx.appending(path: folderName, directoryHint: .isDirectory) }

    static var isInstalled: Bool {
        FileManager.default.fileExists(atPath: directory.appending(path: "config.json").path(percentEncoded: false))
    }

    /// Kodéry (BERT, RoBERTa, XLM-R…) neumí generovat text, takže do výběru chatovacích
    /// modelů nepatří – i kdyby si je uživatel stáhl ručně pod jiným názvem.
    static func isEncoder(_ directory: URL) -> Bool {
        guard let data = try? Data(contentsOf: directory.appending(path: "config.json")),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["model_type"] as? String else { return false }
        return encoderTypes.contains(type.lowercased())
    }

    /// Už kvantizovaný převod (config.json má klíč `quantization`) se znovu nekvantizuje.
    static var isQuantized: Bool {
        guard let data = try? Data(contentsOf: directory.appending(path: "config.json")),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return json["quantization"] != nil || json["quantization_config"] != nil
    }

    private static let encoderTypes: Set<String> = ["xlm-roberta", "roberta", "bert", "distilbert", "nomic_bert"]

    /// Podobnost, od které se dotaz bere jako „týká se přílohy“, i když s ní nesdílí
    /// žádné slovo. E5 má kosinové podobnosti stlačené do pásma 0,7–0,9: nesouvisející
    /// text vychází kolem 0,75–0,8, pasáž s odpovědí obvykle nad 0,85.
    static let relevanceThreshold: Float = 0.84
}

// MARK: - Vektory podkladu

/// Normalizované vektory kusů jednoho indexu. Pořadí odpovídá `DocumentIndex.chunks`.
struct ChunkEmbeddings: Sendable {
    let fingerprint: Int
    let dimension: Int
    /// Řádky po `dimension` floatech, každý s jednotkovou délkou.
    let vectors: [Float]

    /// Kosinová podobnost dotazu s každým kusem (vektory jsou normalizované → skalární součin).
    func similarities(to query: [Float]) -> [Float] {
        guard query.count == dimension, dimension > 0 else { return [] }
        let count = vectors.count / dimension
        var result = [Float](repeating: 0, count: count)
        vectors.withUnsafeBufferPointer { rows in
            query.withUnsafeBufferPointer { q in
                for row in 0..<count {
                    var dot: Float = 0
                    let base = row * dimension
                    for i in 0..<dimension { dot += rows[base + i] * q[i] }
                    result[row] = dot
                }
            }
        }
        return result
    }
}

#if canImport(MLXEmbedders)

/// Načtený embedding model. Drží se jen chvíli po posledním použití – 600 MB v RAM
/// navíc k modelu, který odpovídá, je na iPhonu znát, a mezi dotazy ho nikdo nepotřebuje.
actor SemanticEmbedder {
    static let shared = SemanticEmbedder()

    private static let log = EngineLog(category: "semantic")
    /// Po jak dlouhé nečinnosti se model uvolní.
    private static let idleSeconds: UInt64 = 90
    /// E5 se trénoval na 512 tokenech; delší vstup by přetekl poziční embeddingy.
    private static let maxTokens = 512
    private static let batchSize = 8

    private var container: EmbedderModelContainer?
    private var loading: Task<EmbedderModelContainer, Error>?
    private var idleTask: Task<Void, Never>?
    private var cached: ChunkEmbeddings?

    // MARK: Veřejné API

    /// Vektory kusů indexu. Napoprvé se počítají (u 10-K desítky sekund), pak se berou z cache.
    func embeddings(for index: DocumentIndex) async throws -> ChunkEmbeddings {
        if let cached, cached.fingerprint == index.fingerprint { return cached }
        let texts = index.chunks.map { chunk in
            "passage: " + (chunk.section.isEmpty ? chunk.text : chunk.section + "\n" + chunk.text)
        }
        let started = Date()
        let (dimension, vectors) = try await embed(texts)
        let result = ChunkEmbeddings(fingerprint: index.fingerprint, dimension: dimension, vectors: vectors.flatMap { $0 })
        cached = result
        Self.log.notice("embeddingy podkladu: \(texts.count) kusů za \(String(format: "%.1f", Date().timeIntervalSince(started))) s")
        return result
    }

    func hasEmbeddings(for index: DocumentIndex) -> Bool {
        cached?.fingerprint == index.fingerprint
    }

    /// Vektor dotazu (s předponou „query: “, jak to E5 vyžaduje).
    func embed(query: String) async throws -> [Float] {
        try await embed(["query: " + query]).vectors.first ?? []
    }

    func unload() {
        idleTask?.cancel()
        idleTask = nil
        container = nil
        loading = nil
        Memory.clearCache()
    }

    // MARK: Načtení

    private func model() async throws -> EmbedderModelContainer {
        if let container { return container }
        if let loading { return try await loading.value }
        guard SemanticSearch.isInstalled else {
            throw ProviderError.notConfigured("Model pro sémantické hledání není stažený.")
        }
        let task = Task<EmbedderModelContainer, Error> {
            await XLMRobertaEmbedder.register()
            let loaded = try await EmbedderModelFactory.shared.loadContainer(
                from: SemanticSearch.directory,
                using: #huggingFaceTokenizerLoader()
            )
            // float16 → 8 bitů: z 1,1 GB na ~600 MB, na pořadí výsledků to znát není.
            if !SemanticSearch.isQuantized {
                await loaded.perform { context in
                    quantize(model: context.model, groupSize: 64, bits: 8)
                    eval(context.model)
                }
            }
            return loaded
        }
        loading = task
        do {
            let loaded = try await task.value
            container = loaded
            loading = nil
            Self.log.notice("embedding model načten")
            return loaded
        } catch {
            loading = nil
            throw ProviderError.engine("Embedding model se nepodařilo načíst: \(error.localizedDescription)")
        }
    }

    private func scheduleUnload() {
        idleTask?.cancel()
        idleTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.idleSeconds * 1_000_000_000)
            guard !Task.isCancelled else { return }
            await self?.unload()
        }
    }

    // MARK: Výpočet

    /// Embeddingy textů: mean pooling přes platné tokeny + L2 normalizace (postup E5).
    private func embed(_ texts: [String]) async throws -> (dimension: Int, vectors: [[Float]]) {
        guard !texts.isEmpty else { return (0, []) }
        let loaded = try await model()
        defer { scheduleUnload() }

        let maxTokens = Self.maxTokens
        let batchSize = Self.batchSize
        let result: (Int, [[Float]]) = try await loaded.perform { context in
            let tokenizer = context.tokenizer
            let padID = 1  // <pad> u XLM-R
            let encoded: [[Int]] = texts.map { text in
                var ids = tokenizer.encode(text: text, addSpecialTokens: true)
                if ids.count > maxTokens {
                    // Ořízne se konec textu, koncový token </s> zůstane.
                    let last = ids.last!
                    ids = Array(ids.prefix(maxTokens - 1)) + [last]
                }
                return ids
            }
            // Dávky z podobně dlouhých vstupů – méně paddingu, méně počítání.
            let order = encoded.indices.sorted { encoded[$0].count < encoded[$1].count }
            var vectors = [[Float]](repeating: [], count: texts.count)
            var dimension = 0

            for start in stride(from: 0, to: order.count, by: batchSize) {
                try Task.checkCancellation()
                let batch = Array(order[start..<min(start + batchSize, order.count)])
                let length = batch.map { encoded[$0].count }.max() ?? 1
                var ids: [Int32] = []
                var mask: [Int32] = []
                ids.reserveCapacity(batch.count * length)
                for item in batch {
                    let row = encoded[item]
                    ids += row.map(Int32.init) + Array(repeating: Int32(padID), count: length - row.count)
                    mask += Array(repeating: 1, count: row.count) + Array(repeating: 0, count: length - row.count)
                }
                let inputs = MLXArray(ids, [batch.count, length])
                let attention = MLXArray(mask, [batch.count, length])

                let output = context.model(
                    inputs, positionIds: nil, tokenTypeIds: MLXArray.zeros(like: inputs),
                    attentionMask: attention)
                guard let hidden = output.hiddenStates else { continue }
                let weights = attention.asType(hidden.dtype).expandedDimensions(axis: -1)
                let pooled = (hidden * weights).sum(axis: 1) / weights.sum(axis: 1)
                let normalized = pooled.asType(.float32).l2Normalized()
                eval(normalized)
                dimension = normalized.dim(1)
                let flat = normalized.asArray(Float.self)
                for (row, item) in batch.enumerated() {
                    vectors[item] = Array(flat[(row * dimension)..<((row + 1) * dimension)])
                }
            }
            return (dimension, vectors)
        }
        return result
    }
}

// MARK: - XLM-RoBERTa

/// XLM-RoBERTa jako embedding model.
///
/// MLXEmbedders typ `xlm-roberta` sice zná, ale posílá ho do obecného `BertModel`, který
/// čísluje pozice od nuly. RoBERTa je čísluje od `pad_token_id + 1` (tedy od 2) a padding
/// má pozici 1 – s pozicemi od nuly by každý token dostal poziční embedding o dvě místa
/// vedle a vektory by se od originálu (sentence-transformers) znatelně lišily.
/// `BertModel` je `public`, ne `open`, takže se nedá podědit – proto vlastní třída.
/// Klíče vah jsou stejné jako u `BertModel`, aby šly načíst i jiné převody RoBERTy.
final class XLMRobertaEmbedder: Module, EmbeddingModel {
    struct Configuration: Decodable, Sendable {
        var hiddenSize = 1024
        var heads = 16
        var intermediateSize = 4096
        var layers = 24
        var vocabularySize = 250_002
        var typeVocabularySize = 1
        var maxPositionEmbeddings = 514
        var layerNormEps: Float = 1e-5
        var padTokenID = 1

        enum CodingKeys: String, CodingKey {
            case hiddenSize = "hidden_size"
            case heads = "num_attention_heads"
            case intermediateSize = "intermediate_size"
            case layers = "num_hidden_layers"
            case vocabularySize = "vocab_size"
            case typeVocabularySize = "type_vocab_size"
            case maxPositionEmbeddings = "max_position_embeddings"
            case layerNormEps = "layer_norm_eps"
            case padTokenID = "pad_token_id"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            hiddenSize = try c.decodeIfPresent(Int.self, forKey: .hiddenSize) ?? hiddenSize
            heads = try c.decodeIfPresent(Int.self, forKey: .heads) ?? heads
            intermediateSize = try c.decodeIfPresent(Int.self, forKey: .intermediateSize) ?? intermediateSize
            layers = try c.decodeIfPresent(Int.self, forKey: .layers) ?? layers
            vocabularySize = try c.decodeIfPresent(Int.self, forKey: .vocabularySize) ?? vocabularySize
            typeVocabularySize = try c.decodeIfPresent(Int.self, forKey: .typeVocabularySize) ?? typeVocabularySize
            maxPositionEmbeddings = try c.decodeIfPresent(Int.self, forKey: .maxPositionEmbeddings) ?? maxPositionEmbeddings
            layerNormEps = try c.decodeIfPresent(Float.self, forKey: .layerNormEps) ?? layerNormEps
            padTokenID = try c.decodeIfPresent(Int.self, forKey: .padTokenID) ?? padTokenID
        }
    }

    fileprivate final class Embeddings: Module {
        @ModuleInfo(key: "word_embeddings") var words: Embedding
        @ModuleInfo(key: "position_embeddings") var positions: Embedding
        @ModuleInfo(key: "token_type_embeddings") var tokenTypes: Embedding?
        @ModuleInfo(key: "norm") var norm: LayerNorm

        init(_ config: Configuration) {
            _words.wrappedValue = Embedding(embeddingCount: config.vocabularySize, dimensions: config.hiddenSize)
            _positions.wrappedValue = Embedding(embeddingCount: config.maxPositionEmbeddings, dimensions: config.hiddenSize)
            if config.typeVocabularySize > 0 {
                _tokenTypes.wrappedValue = Embedding(embeddingCount: config.typeVocabularySize, dimensions: config.hiddenSize)
            }
            _norm.wrappedValue = LayerNorm(dimensions: config.hiddenSize, eps: config.layerNormEps)
        }

        func callAsFunction(_ ids: MLXArray, positions positionIDs: MLXArray, tokenTypes typeIDs: MLXArray?) -> MLXArray {
            var h = words(ids) + positions(positionIDs)
            if let tokenTypes {
                h = h + tokenTypes(typeIDs ?? MLXArray.zeros(like: ids))
            }
            return norm(h)
        }
    }

    fileprivate final class Layer: Module {
        let attention: MultiHeadAttention
        @ModuleInfo(key: "ln1") var ln1: LayerNorm
        @ModuleInfo(key: "ln2") var ln2: LayerNorm
        @ModuleInfo(key: "linear1") var up: Linear
        @ModuleInfo(key: "linear2") var down: Linear

        init(_ config: Configuration) {
            attention = MultiHeadAttention(dimensions: config.hiddenSize, numHeads: config.heads, bias: true)
            _ln1.wrappedValue = LayerNorm(dimensions: config.hiddenSize, eps: config.layerNormEps)
            _ln2.wrappedValue = LayerNorm(dimensions: config.hiddenSize, eps: config.layerNormEps)
            _up.wrappedValue = Linear(config.hiddenSize, config.intermediateSize)
            _down.wrappedValue = Linear(config.intermediateSize, config.hiddenSize)
        }

        func callAsFunction(_ x: MLXArray, mask: MLXArray?) -> MLXArray {
            // Post-LN jako v původním BERTu/RoBERTě.
            let h = ln1(x + attention(x, keys: x, values: x, mask: mask))
            return ln2(h + down(gelu(up(h))))
        }
    }

    fileprivate final class Encoder: Module {
        let layers: [Layer]
        init(_ config: Configuration) {
            layers = (0..<config.layers).map { _ in Layer(config) }
        }
    }

    @ModuleInfo(key: "embeddings") fileprivate var embeddings: Embeddings
    fileprivate let encoder: Encoder

    let vocabularySize: Int
    private let maxPositions: Int
    private let padTokenID: Int

    /// Pozice jdou od `pad + 1`, takže na tokeny zbývá o dvě míň než velikost tabulky.
    var maxPositionEmbeddings: Int? { maxPositions - padTokenID - 1 }
    var poolingStrategy: Pooling.Strategy? { .mean }

    init(_ config: Configuration) {
        vocabularySize = config.vocabularySize
        maxPositions = config.maxPositionEmbeddings
        padTokenID = config.padTokenID
        _embeddings.wrappedValue = Embeddings(config)
        encoder = Encoder(config)
    }

    func callAsFunction(
        _ inputs: MLXArray,
        positionIds: MLXArray?,
        tokenTypeIds: MLXArray?,
        attentionMask: MLXArray?
    ) -> EmbeddingModelOutput {
        var ids = inputs.ndim == 1 ? inputs.reshaped(1, -1) : inputs
        var mask = attentionMask.map { $0.ndim == 1 ? $0.reshaped(1, -1) : $0 }
        var types = tokenTypeIds
        var positions = positionIds
        if let limit = maxPositionEmbeddings, ids.dim(1) > limit {
            ids = ids[0..., ..<limit]
            mask = mask?[0..., ..<limit]
            types = types?[0..., ..<limit]
            positions = positions?[0..., ..<limit]
        }

        // RoBERTa: pozice = kumulativní počet platných tokenů + pad, padding má pozici pad.
        let valid = (mask ?? (ids .!= MLXArray(Int32(padTokenID)))).asType(.int32)
        let positionIDs = positions ?? (MLX.cumsum(valid, axis: 1) * valid + MLXArray(Int32(padTokenID)))

        let hidden0 = embeddings(ids, positions: positionIDs, tokenTypes: types)
        // Aditivní maska: 0 pro platné tokeny, −∞ pro padding.
        let additive = MLX.log(valid.asType(hidden0.dtype)).expandedDimensions(axes: [1, 2])
        var h = hidden0
        for layer in encoder.layers {
            h = layer(h, mask: additive)
        }
        return EmbeddingModelOutput(hiddenStates: h, pooledOutput: nil)
    }

    /// Klíče z Hugging Face → názvy modulů. Pořadí náhrad je stejné jako v `BertModel`
    /// (`attention.output.dense` se musí přejmenovat dřív než obecné `output.dense`).
    func sanitize(weights: [String: MLXArray]) -> [String: MLXArray] {
        var result: [String: MLXArray] = [:]
        for (original, value) in weights {
            var key = original
            for prefix in ["roberta.", "xlm_roberta.", "bert.", "model."] where key.hasPrefix(prefix) {
                key = String(key.dropFirst(prefix.count))
            }
            // Pooler (CLS + tanh) a hlava MLM se pro embeddingy nepoužívají.
            if key.hasPrefix("pooler.") || key.hasPrefix("lm_head.") || key.hasPrefix("cls.")
                || key == "embeddings.position_ids" {
                continue
            }
            key = key
                .replacingOccurrences(of: ".layer.", with: ".layers.")
                .replacingOccurrences(of: ".self.key.", with: ".key_proj.")
                .replacingOccurrences(of: ".self.query.", with: ".query_proj.")
                .replacingOccurrences(of: ".self.value.", with: ".value_proj.")
                .replacingOccurrences(of: ".attention.output.dense.", with: ".attention.out_proj.")
                .replacingOccurrences(of: ".attention.output.LayerNorm.", with: ".ln1.")
                .replacingOccurrences(of: ".output.LayerNorm.", with: ".ln2.")
                .replacingOccurrences(of: ".intermediate.dense.", with: ".linear1.")
                .replacingOccurrences(of: ".output.dense.", with: ".linear2.")
                .replacingOccurrences(of: ".LayerNorm.", with: ".norm.")
            result[key] = value
        }
        return result
    }

    // MARK: Registrace

    private static let registration = Registration()

    /// Přepíše výchozí `xlm-roberta` → `BertModel` v registru MLXEmbedders.
    static func register() async {
        guard await registration.claim() else { return }
        await EmbedderTypeRegistry.shared.registerModelType("xlm-roberta") { data in
            XLMRobertaEmbedder(try JSONDecoder().decode(Configuration.self, from: data))
        }
    }

    private actor Registration {
        private var done = false
        func claim() -> Bool {
            defer { done = true }
            return !done
        }
    }
}

#endif
