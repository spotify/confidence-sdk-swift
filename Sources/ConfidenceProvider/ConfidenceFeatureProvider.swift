import Foundation
import Combine
@_spi(ProviderDebug)
import Confidence
@preconcurrency import OpenFeature
import os

struct Metadata: ProviderMetadata {
    var name: String?
}

/// Boxes a Combine `Future` promise so it can be captured in a `Task` under Swift 6
/// strict concurrency. `Future` promises are thread-safe to fulfill from any task,
/// but their closure type is not marked `Sendable` (pre-concurrency API).
private final class FuturePromiseBox: @unchecked Sendable {
    private let promise: Future<Void, Never>.Promise

    init(_ promise: @escaping Future<Void, Never>.Promise) {
        self.promise = promise
    }

    func resolve() {
        promise(.success(()))
    }
}

/// The implementation of the Confidence Feature Provider. This implementation allows to pre-cache evaluations.
public class ConfidenceFeatureProvider: FeatureProvider, @unchecked Sendable {
    // `@unchecked Sendable`: mutable state (`hooks`, `cancellables`) is guarded by `lock`
    // and `ProviderStatusTracker`; OpenFeature types are pre-Swift 6 and imported
    // with `@preconcurrency` until upstream adopts strict concurrency.
    public static let providerId: String = "SDK_ID_SWIFT_PROVIDER"
    public var metadata: ProviderMetadata
    public var hooks: [any Hook] = []
    private let lock = UnfairLock()
    private let initializationStrategy: InitializationStrategy
    private let statusTracker = ProviderStatusTracker()
    private let confidence: Confidence
    private let confidenceFeatureProviderQueue = DispatchQueue(label: "com.provider.queue")
    private var cancellables = Set<AnyCancellable>()

    /**
    Initialize the Provider via a `Confidence` object.
    The `initializationStrategy` defines when the Provider is ready to read flags, before or after
    a refresh of the flag evaluation.
    */
    public convenience init(
        confidence: Confidence,
        initializationStrategy: InitializationStrategy = .fetchAndActivate
    ) {
        self.init(confidence: confidence, initializationStrategy: initializationStrategy, session: nil)
    }

    internal init(
        confidence: Confidence,
        initializationStrategy: InitializationStrategy,
        session: URLSession?
    ) {
        self.metadata = Metadata(name: ConfidenceFeatureProvider.providerId)
        self.initializationStrategy = initializationStrategy
        self.confidence = confidence
        confidence.setTelemetryLibraryOpenFeature()
    }

    @_spi(ProviderDebug)
    public func readFlagResolutionsForDebug() throws -> (stored: DebugFlagResolution, active: DebugFlagResolution) {
        try confidence.readFlagResolutionsForDebug()
    }

    public var status: ProviderStatus {
        statusTracker.status
    }

    public func initialize(initialContext: OpenFeature.EvaluationContext?) -> Future<Void, Never> {
        // OpenFeature's `EvaluationContext` predates strict concurrency and is not Sendable:
        // convert it to Sendable Confidence types before capturing it in a Task.
        let initialConfidenceContext = ConfidenceTypeMapper.from(
            ctx: initialContext ?? ImmutableContext(attributes: [:])
        )
        return Future { promise in
            // Combine `Future` promises are thread-safe to fulfill from any task but their
            // closure type predates strict concurrency; box it to cross into the Task.
            let fulfillment = FuturePromiseBox(promise)
            Task {
                do {
                    self.confidence.putContextLocal(context: initialConfidenceContext)
                    if self.initializationStrategy == .activateAndFetchAsync {
                        try self.confidence.activate()
                        self.statusTracker.send(.ready(nil))
                        fulfillment.resolve()
                        await self.confidence.asyncFetch()
                    } else {
                        try await self.confidence.fetchAndActivate()
                        self.statusTracker.send(.ready(nil))
                        fulfillment.resolve()
                    }
                } catch {
                    self.statusTracker.send(.error(ProviderEventDetails(message: error.localizedDescription)))
                    fulfillment.resolve()
                }
            }
        }
    }

    public func shutdown() {
        confidence.stop()
        for cancellable in cancellables {
            cancellable.cancel()
        }
        cancellables.removeAll()
    }

    public func onContextSet(
        oldContext: OpenFeature.EvaluationContext?,
        newContext: OpenFeature.EvaluationContext
    ) -> Future<Void, Never> {
        // OpenFeature contexts predate strict concurrency and are not Sendable:
        // compute the Sendable inputs before capturing them in a Task.
        let newContextMap = newContext.asMap()
        let newKeys = Set(Array(newContextMap.keys))
        let targetingKey = newContext.getTargetingKey()

        let removedKeys: [String] = oldContext.map { oldCtx in
            let oldKeys = Array(oldCtx.asMap().keys)
            return Array(Set(oldKeys).subtracting(newKeys))
        } ?? []

        let newConfidenceContext = ConfidenceTypeMapper.from(contextMap: newContextMap, targetingKey: targetingKey)

        return Future { promise in
            // Combine `Future` promises are thread-safe to fulfill from any task but their
            // closure type predates strict concurrency; box it to cross into the Task.
            let fulfillment = FuturePromiseBox(promise)
            Task {
                self.statusTracker.send(.reconciling(nil))
                let result = await self.confidence.reconcileContext(
                    context: newConfidenceContext,
                    removedKeys: removedKeys
                )
                switch result {
                case .success:
                    self.statusTracker.send(.contextChanged(nil))
                case .failure(let error):
                    self.statusTracker.send(.stale(ProviderEventDetails(message: error.localizedDescription)))
                }
                fulfillment.resolve()
            }
        }
    }

    public func getBooleanEvaluation(key: String, defaultValue: Bool, context: EvaluationContext?) throws
    -> OpenFeature.ProviderEvaluation<Bool>
    {
        try confidence.getEvaluation(key: key, defaultValue: defaultValue).toProviderEvaluation()
    }

    public func getStringEvaluation(key: String, defaultValue: String, context: EvaluationContext?) throws
    -> OpenFeature.ProviderEvaluation<String>
    {
        try confidence.getEvaluation(key: key, defaultValue: defaultValue).toProviderEvaluation()
    }

    public func getIntegerEvaluation(key: String, defaultValue: Int64, context: EvaluationContext?) throws
    -> OpenFeature.ProviderEvaluation<Int64>
    {
        try confidence.getEvaluation(key: key, defaultValue: defaultValue).toProviderEvaluation()
    }

    public func getDoubleEvaluation(key: String, defaultValue: Double, context: EvaluationContext?) throws
    -> OpenFeature.ProviderEvaluation<Double>
    {
        try confidence.getEvaluation(key: key, defaultValue: defaultValue).toProviderEvaluation()
    }

    public func getObjectEvaluation(key: String, defaultValue: OpenFeature.Value, context: EvaluationContext?)
    throws -> OpenFeature.ProviderEvaluation<OpenFeature.Value>
    {
        switch defaultValue {
        case .structure:
            guard let nativeDefault = defaultValue.asNativeDictionary() else {
                throw OpenFeatureError.generalError(message: "Unexpected error handling the default value")
            }
            let evaluation = confidence.getEvaluation(key: key, defaultValue: nativeDefault)
            return try evaluation.toProviderEvaluationWithValueConversion()
        case .list(let values):
            let nativeDefault = values.map { $0.asNativeType() }
            return try confidence.getEvaluation(
                key: key,
                defaultValue: nativeDefault)
            .toProviderEvaluationWithValueConversion()
        default:
            throw OpenFeatureError.generalError(message: "Unexpected default value type: must be Dictionary or Array")
        }
    }

    public func track(key: String, context: (any EvaluationContext)?, details: (any TrackingEventDetails)?) throws {
        var data = ConfidenceTypeMapper.from(trackingDetails: details)
        let openFeatureContext = ConfidenceTypeMapper.from(ctx: context)
        if data["context"] == nil && !openFeatureContext.isEmpty {
            data["context"] = ConfidenceValue(
                structure: ConfidenceTypeMapper.mergeEventContext(
                    sessionContext: confidence.getContext(),
                    openFeatureContext: openFeatureContext
                )
            )
        }
        try confidence.track(eventName: key, data: data)
    }

    public func observe() -> AnyPublisher<OpenFeature.ProviderEvent, Never> {
        statusTracker.observe()
    }

    private func withLock(callback: @escaping (ConfidenceFeatureProvider) -> Void) {
        confidenceFeatureProviderQueue.sync {  [weak self] in
            guard let self = self else {
                return
            }
            callback(self)
        }
    }
}

extension Evaluation {
    /// Throws an OpenFeature error if this evaluation contains an error code
    internal func throwIfError() throws {
        if let errorCode = self.errorCode {
            switch errorCode {
            case .providerNotReady:
                throw OpenFeatureError.providerNotReadyError
            case .invalidContext:
                throw OpenFeatureError.invalidContextError
            case .flagNotFound:
                throw OpenFeatureError.flagNotFoundError(key: self.errorMessage ?? "unknown key")
            case .evaluationError:
                throw OpenFeatureError.generalError(message: self.errorMessage ?? "unknown error")
            case .typeMismatch:
                throw OpenFeatureError.typeMismatchError
            case .parseError(message: let message):
                throw OpenFeatureError.parseError(message: message)
            case .generalError(message: let message):
                throw OpenFeatureError.generalError(message: message)
            }
        }
    }

    func toProviderEvaluation() throws -> ProviderEvaluation<T> {
        try throwIfError()
        return ProviderEvaluation(
            value: self.value,
            variant: self.variant,
            reason: self.reason.rawValue,
            errorCode: nil,
            errorMessage: nil
        )
    }
}

extension Evaluation where T == [String: Any] {
    func toProviderEvaluationWithValueConversion() throws -> ProviderEvaluation<OpenFeature.Value> {
        try throwIfError()
        let openFeatureValue = try OpenFeature.Value.fromNativeDictionary(self.value)
        return ProviderEvaluation(
            value: openFeatureValue,
            variant: self.variant,
            reason: self.reason.rawValue,
            errorCode: nil,
            errorMessage: nil
        )
    }
}

extension Evaluation where T == [Any] {
    func toProviderEvaluationWithValueConversion() throws -> ProviderEvaluation<OpenFeature.Value> {
        try throwIfError()
        let openFeatureValue = try OpenFeature.Value.fromNativeType(self.value)
        return ProviderEvaluation(
            value: openFeatureValue,
            variant: self.variant,
            reason: self.reason.rawValue,
            errorCode: nil,
            errorMessage: nil
        )
    }
}
