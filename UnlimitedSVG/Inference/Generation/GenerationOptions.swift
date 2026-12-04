import Foundation

public struct RGBColor: Codable, Equatable, Hashable, Sendable {
    public var r: UInt8
    public var g: UInt8
    public var b: UInt8

    public init(r: UInt8, g: UInt8, b: UInt8) {
        self.r = r
        self.g = g
        self.b = b
    }

    public static let white = Self(r: 255, g: 255, b: 255)
    public static let black = Self(r: 0, g: 0, b: 0)
    public static let midGray = Self(r: 127, g: 127, b: 127)
    public static let darkCanvas = Self(r: 28, g: 28, b: 32)
}

public enum AlphaBackgroundMode: String, Codable, CaseIterable, Sendable {
    case auto, white, black, custom
}

public struct SamplingConfig: Equatable, Sendable {
    public enum Kind: String, Codable, CaseIterable, Sendable {
        case greedy, sampled
    }

    public var kind: Kind
    public var temperature: Double
    public var topK: Int
    public var topP: Double
    public var repetitionPenalty: Float
    public var seed: UInt64

    public init(
        kind: Kind = .greedy,
        temperature: Double = 0.35,
        topK: Int = 24,
        topP: Double = 0.92,
        repetitionPenalty: Float = 1.03,
        seed: UInt64 = 0
    ) {
        self.kind = kind
        self.temperature = temperature
        self.topK = topK
        self.topP = topP
        self.repetitionPenalty = repetitionPenalty
        self.seed = seed
    }
}

public struct RefineBudget: Equatable, Sendable {
    public var maxRegions: Int
    public var cropTokenLimit: Int
    public var timeoutSeconds: Double

    public init(
        maxRegions: Int = 2,
        cropTokenLimit: Int = 1_536,
        timeoutSeconds: Double = 35
    ) {
        self.maxRegions = maxRegions
        self.cropTokenLimit = cropTokenLimit
        self.timeoutSeconds = timeoutSeconds
    }
}

public struct GenerationOptions: Equatable, Sendable {
    public var mode: GenerationMode
    public var maxOutputTokens: Int?
    public var allowExtendedContext: Bool
    public var extendedContextLimit: Int
    public var sampling: SamplingConfig
    public var refine: RefineBudget
    public var alphaBackground: RGBColor

    public init(
        mode: GenerationMode = .adaptive,
        maxOutputTokens: Int? = nil,
        allowExtendedContext: Bool = false,
        extendedContextLimit: Int = 49_152,
        sampling: SamplingConfig = .init(),
        refine: RefineBudget = .init(),
        alphaBackground: RGBColor = .white
    ) {
        self.mode = mode
        self.maxOutputTokens = maxOutputTokens
        self.allowExtendedContext = allowExtendedContext
        self.extendedContextLimit = extendedContextLimit
        self.sampling = sampling
        self.refine = refine
        self.alphaBackground = alphaBackground
    }

    public var effectiveContextLimit: Int {
        allowExtendedContext ? max(ModelConfiguration.context, min(65_536, extendedContextLimit)) : ModelConfiguration.context
    }

    public func effectiveOutputBudget(prefixLength: Int = 1060) -> Int {
        let remaining = max(1, effectiveContextLimit - prefixLength)
        return maxOutputTokens.map { max(1, min($0, remaining)) } ?? remaining
    }
}

public struct ContinuationRequest: Equatable, Sendable {
    public enum Source: Equatable, Sendable {
        case activeSession
        case partialSVG(String, trimToCleanTag: Bool)
    }

    public var source: Source
    public var additionalTokens: Int?
    public var breakLoopOrEOS: Bool

    public init(
        source: Source,
        additionalTokens: Int? = nil,
        breakLoopOrEOS: Bool = true
    ) {
        self.source = source
        self.additionalTokens = additionalTokens
        self.breakLoopOrEOS = breakLoopOrEOS
    }
}

public struct MemoryDiagnostics: Sendable {
    public let totalPhysicalBytes: UInt64
    public let metalRecommendedWorkingSetBytes: UInt64
    public let mlxActiveBytes: Int64
    public let mlxCacheBytes: Int64
    public let mlxPeakBytes: Int64
    public let loadedModelID: String?
    public let hasVisualCache: Bool
    public let hasActiveSession: Bool
    public let activeSessionTokens: Int
    public let activeSessionKVBytes: Int64

    public init(
        totalPhysicalBytes: UInt64,
        metalRecommendedWorkingSetBytes: UInt64,
        mlxActiveBytes: Int64,
        mlxCacheBytes: Int64,
        mlxPeakBytes: Int64,
        loadedModelID: String?,
        hasVisualCache: Bool,
        hasActiveSession: Bool,
        activeSessionTokens: Int,
        activeSessionKVBytes: Int64
    ) {
        self.totalPhysicalBytes = totalPhysicalBytes
        self.metalRecommendedWorkingSetBytes = metalRecommendedWorkingSetBytes
        self.mlxActiveBytes = mlxActiveBytes
        self.mlxCacheBytes = mlxCacheBytes
        self.mlxPeakBytes = mlxPeakBytes
        self.loadedModelID = loadedModelID
        self.hasVisualCache = hasVisualCache
        self.hasActiveSession = hasActiveSession
        self.activeSessionTokens = activeSessionTokens
        self.activeSessionKVBytes = activeSessionKVBytes
    }
}

public struct VisualEvaluationSummary: Sendable {
    public let similarity: Double
    public let heatmapPNGData: Data?
    public let errorRegionCount: Int

    public init(similarity: Double, heatmapPNGData: Data?, errorRegionCount: Int) {
        self.similarity = similarity
        self.heatmapPNGData = heatmapPNGData
        self.errorRegionCount = errorRegionCount
    }
}
