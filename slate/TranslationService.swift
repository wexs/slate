import Foundation
import SwiftUI
import NaturalLanguage
import Combine

/// Tracks successfully translated source characters locally for the status menu.
@MainActor
final class TranslationUsageTracker {
    static let shared = TranslationUsageTracker()

    private struct Entry: Codable {
        let date: Date
        let characters: Int
    }

    private let storageKey = "translation_usage_entries"
    private var entries: [Entry]

    private init() {
        if let data = UserDefaults.standard.data(forKey: storageKey),
           let savedEntries = try? JSONDecoder().decode([Entry].self, from: data) {
            entries = savedEntries
        } else {
            entries = []
        }
    }

    func recordSuccessfulTranslation(_ text: String) {
        let count = text.count
        guard count > 0 else { return }
        entries.append(Entry(date: Date(), characters: count))
        // Keep enough history to cover a full year while bounding local storage.
        let cutoff = Calendar.current.date(byAdding: .year, value: -1, to: Date()) ?? .distantPast
        entries.removeAll { $0.date < cutoff }
        persist()
    }

    func summary() -> (day: Int, week: Int, month: Int) {
        let calendar = Calendar.current
        let now = Date()
        let dayStart = calendar.startOfDay(for: now)
        let weekStart = calendar.dateInterval(of: .weekOfYear, for: now)?.start ?? dayStart
        let monthStart = calendar.dateInterval(of: .month, for: now)?.start ?? dayStart

        func total(since start: Date) -> Int {
            entries.reduce(0) { $0 + ($1.date >= start ? $1.characters : 0) }
        }
        return (total(since: dayStart), total(since: weekStart), total(since: monthStart))
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(entries) else { return }
        UserDefaults.standard.set(data, forKey: storageKey)
    }
}

@MainActor
final class TranslationService: ObservableObject {
    static let shared = TranslationService()
    
    @Published var inputText: String = ""
    @Published var translatedText: String = ""
    @Published var isTranslating: Bool = false
    @Published var hasSubmitted: Bool = false
    @Published var lastTranslatedInput: String = ""
    @Published var errorMessage: String? = nil
    @Published var enabledProviders: Set<TranslationProvider> = [] {
        didSet {
            UserDefaults.standard.set(enabledProviders.map(\.rawValue), forKey: "app_enabled_translation_providers")
            var cancelledProviderTask = false
            for provider in oldValue.subtracting(enabledProviders) {
                if let task = providerTranslationTasks.removeValue(forKey: provider) {
                    task.cancel()
                    cancelledProviderTask = true
                }
                translatingProviders.remove(provider)
            }
            if cancelledProviderTask { isTranslating = !translatingProviders.isEmpty }
        }
    }
    @Published var visibleProviders: Set<TranslationProvider> = Set(TranslationProvider.allCases.filter {
        ![.papago, .baidu, .alibaba].contains($0)
    }) {
        didSet { UserDefaults.standard.set(visibleProviders.map(\.rawValue), forKey: "app_visible_translation_providers") }
    }
    @Published private(set) var providerOrder: [TranslationProvider] = TranslationProvider.allCases {
        didSet { UserDefaults.standard.set(providerOrder.map(\.rawValue), forKey: "app_translation_provider_order") }
    }
    @Published var providerResults: [TranslationProvider: String] = [:]
    @Published var providerErrors: [TranslationProvider: String] = [:]
    @Published var translatingProviders: Set<TranslationProvider> = []
    @Published var collapsedProviders: Set<TranslationProvider> = []

    var orderedVisibleProviders: [TranslationProvider] {
        orderedProviders.filter { visibleProviders.contains($0) }
    }

    var orderedEnabledProviders: [TranslationProvider] {
        orderedProviders.filter { enabledProviders.contains($0) }
    }

    private var orderedProviders: [TranslationProvider] {
        providerOrder + TranslationProvider.allCases.filter { !providerOrder.contains($0) }
    }
    
    var hasContent: Bool {
        return !inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
               !translatedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
               hasSubmitted
    }
    
    @Published var sourceLanguage: AppLanguage = .auto
    @Published var targetLanguage: AppLanguage = .autoSelect
    @Published public private(set) var detectedSourceLanguage: AppLanguage? = nil
    private var lastTranslatedPairKey: String = ""
    
    @Published var primaryLanguage: AppLanguage {
        didSet {
            UserDefaults.standard.set(primaryLanguage.id, forKey: "app_primary_language")
        }
    }
    
    @Published var secondaryLanguage: AppLanguage {
        didSet {
            UserDefaults.standard.set(secondaryLanguage.id, forKey: "app_secondary_language")
        }
    }
    
    public var effectiveSourceLanguage: AppLanguage {
        if sourceLanguage.id != "auto" {
            return sourceLanguage
        }
        if let detected = detectedSourceLanguage {
            return detected
        }
        let trimmed = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return AppLanguage.detectLanguage(for: trimmed)
        }
        return .english
    }
    
    public var effectiveTargetLanguage: AppLanguage {
        if targetLanguage.id != "auto" {
            return targetLanguage
        }
        
        let effSource = effectiveSourceLanguage
        let isSourcePrimary: Bool
        if primaryLanguage.isChinese {
            isSourcePrimary = effSource.isChinese
        } else {
            isSourcePrimary = (effSource.id == primaryLanguage.id)
        }
        
        // When input is primary language, translate to secondary; otherwise translate to primary
        if isSourcePrimary {
            return secondaryLanguage
        } else {
            return primaryLanguage
        }
    }
    
    public var hasSourceLanguageMismatch: Bool {
        guard sourceLanguage.id != "auto" else { return false }
        let trimmed = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let detected = detectedSourceLanguage ?? AppLanguage.detectLanguage(for: trimmed)
        if detected.isChinese && sourceLanguage.isChinese {
            return false
        }
        return detected.id != sourceLanguage.id
    }
    
    public var detectedLanguageForInput: AppLanguage {
        let trimmed = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .simplifiedChinese }
        return detectedSourceLanguage ?? AppLanguage.detectLanguage(for: trimmed)
    }
    
    @Published var currentProvider: TranslationProvider {
        didSet {
            UserDefaults.standard.set(currentProvider.rawValue, forKey: "app_translation_provider")
            let trimmed = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
            if shouldTranslateOnProviderChange && !trimmed.isEmpty && (hasSubmitted || !translatedText.isEmpty) {
                submitTranslation()
            }
        }
    }
    
    private var shouldTranslateOnProviderChange = true
    private var translationTask: Task<Void, Never>?
    private var providerTranslationTasks: [TranslationProvider: Task<Void, Never>] = [:]
    private var attemptedProviders: Set<TranslationProvider> = []
    private var batchSubmissionID = UUID()
    private var usageRecordedSubmissionID: UUID?
    
    init() {
        let savedProvider = UserDefaults.standard.string(forKey: "app_translation_provider") ?? "system"
        let restoredCurrentProvider = TranslationProvider(rawValue: savedProvider) ?? .system
        self.currentProvider = restoredCurrentProvider.requiresConfig && !restoredCurrentProvider.isConfigured ? .system : restoredCurrentProvider
        if restoredCurrentProvider.requiresConfig && !restoredCurrentProvider.isConfigured {
            UserDefaults.standard.set(TranslationProvider.system.rawValue, forKey: "app_translation_provider")
        }
        let savedProviders = UserDefaults.standard.stringArray(forKey: "app_enabled_translation_providers") ?? []
        let restoredEnabledProviders = Set(savedProviders.compactMap(TranslationProvider.init(rawValue:)))
            .filter { !$0.requiresConfig || $0.isConfigured }
        self.enabledProviders = restoredEnabledProviders
        if restoredEnabledProviders.count != savedProviders.compactMap(TranslationProvider.init(rawValue:)).count {
            UserDefaults.standard.set(restoredEnabledProviders.map(\.rawValue), forKey: "app_enabled_translation_providers")
        }
        if let savedVisibleProviders = UserDefaults.standard.stringArray(forKey: "app_visible_translation_providers") {
            let restoredVisibleProviders = Set(savedVisibleProviders.compactMap(TranslationProvider.init(rawValue:)))
            self.visibleProviders = restoredVisibleProviders.isEmpty
                ? Set(TranslationProvider.allCases.filter { ![.papago, .baidu, .alibaba].contains($0) })
                : restoredVisibleProviders
        } else {
            self.visibleProviders = Set(TranslationProvider.allCases.filter { ![.papago, .baidu, .alibaba].contains($0) })
        }
        let savedOrder = UserDefaults.standard.stringArray(forKey: "app_translation_provider_order") ?? []
        let restoredOrder = savedOrder.compactMap(TranslationProvider.init(rawValue:))
        var uniqueOrder = restoredOrder.reduce(into: [TranslationProvider]()) { result, provider in
            if !result.contains(provider) { result.append(provider) }
        }
        let missingProviders = TranslationProvider.allCases.filter { !uniqueOrder.contains($0) }
        uniqueOrder.append(contentsOf: missingProviders)
        self.providerOrder = uniqueOrder
        if uniqueOrder.map(\.rawValue) != savedOrder {
            UserDefaults.standard.set(uniqueOrder.map(\.rawValue), forKey: "app_translation_provider_order")
        }
        
        let primaryId = UserDefaults.standard.string(forKey: "app_primary_language") ?? "zh-Hans"
        let primary = AppLanguage.concreteTargetLanguages.first(where: { $0.id == primaryId }) ?? .simplifiedChinese
        self.primaryLanguage = primary
        
        let secondaryId = UserDefaults.standard.string(forKey: "app_secondary_language") ?? "en"
        let secondary = AppLanguage.concreteTargetLanguages.first(where: { $0.id == secondaryId }) ?? .english
        self.secondaryLanguage = secondary
        
        self.sourceLanguage = .auto
        self.targetLanguage = .autoSelect
    }
    
    func setProvider(_ provider: TranslationProvider, retranslate: Bool = true) {
        guard provider != currentProvider else { return }
        if !retranslate {
            shouldTranslateOnProviderChange = false
            translationTask?.cancel()
            isTranslating = false
        }
        currentProvider = provider
        shouldTranslateOnProviderChange = true
    }
    
    public func invalidateActiveSession() {
        self.translationTask?.cancel()
        cancelProviderTranslationTasks()
        if self.isTranslating {
            self.isTranslating = false
        }
    }
    
    func resetLanguagesToAuto() {
        sourceLanguage = .auto
        targetLanguage = .autoSelect
        detectedSourceLanguage = nil
    }

    func onInputChanged(_ newText: String) {
        let trimmed = newText.trimmingCharacters(in: .whitespacesAndNewlines)
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if trimmed.isEmpty {
                self.clearContent()
            } else {
                if trimmed != self.lastTranslatedInput {
                    self.resetLanguagesToAuto()
                }
                self.adjustLanguagesIfNeeded(for: trimmed)
            }
        }
    }
    
    public func setPrimaryLanguage(_ lang: AppLanguage) {
        guard lang != primaryLanguage else { return }
        primaryLanguage = lang
        if secondaryLanguage.id == lang.id {
            secondaryLanguage = (lang.id == "en" ? .simplifiedChinese : .english)
        }
        if hasSubmitted && !inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            submitTranslation()
        }
    }
    
    public func setSecondaryLanguage(_ lang: AppLanguage) {
        guard lang != secondaryLanguage else { return }
        secondaryLanguage = lang
        if primaryLanguage.id == lang.id {
            primaryLanguage = (lang.id == "zh-Hans" ? .english : .simplifiedChinese)
        }
        if hasSubmitted && !inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            submitTranslation()
        }
    }
    
    public func adjustLanguagesIfNeeded(for text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            if detectedSourceLanguage != nil {
                detectedSourceLanguage = nil
            }
            return
        }
        
        let detected = AppLanguage.detectLanguage(for: trimmed)
        guard detected != self.detectedSourceLanguage else { return }
        self.detectedSourceLanguage = detected
    }
    
    func clearContent() {
        translationTask?.cancel()
        cancelProviderTranslationTasks()
        SpeechManager.shared.stop()
        inputText = ""
        translatedText = ""
        lastTranslatedInput = ""
        lastTranslatedPairKey = ""
        detectedSourceLanguage = nil
        sourceLanguage = .auto
        targetLanguage = .autoSelect
        hasSubmitted = false
        isTranslating = false
        errorMessage = nil
        providerResults = [:]
        providerErrors = [:]
        translatingProviders = []
        attemptedProviders = []
    }
    
    func submitTranslation(onAlreadyTranslatedCopy: (() -> Void)? = nil) {
        var rawInput = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawInput.isEmpty else { return }
        
        if UserDefaults.standard.bool(forKey: "app_smart_line_break_merge") {
            let processed = TextProcessingUtils.smartMergeLineBreaks(rawInput)
            if processed != rawInput {
                rawInput = processed
                self.inputText = processed
            }
        }
        
        let trimmed = rawInput
        if !enabledProviders.isEmpty {
            submitBatchTranslation(text: trimmed)
            return
        }
        let currentPairKey = "\(currentProvider.rawValue)_\(effectiveSourceLanguage.id)_\(effectiveTargetLanguage.id)"
        
        // If already translated for the same input, same provider, and same pair, copy to clipboard
        if enabledProviders.isEmpty && hasSubmitted && !translatedText.isEmpty && trimmed == lastTranslatedInput && currentPairKey == lastTranslatedPairKey {
            DispatchQueue.main.async {
                onAlreadyTranslatedCopy?()
            }
            return
        }
        
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            var rawInput = self.inputText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawInput.isEmpty else { return }
            
            if UserDefaults.standard.bool(forKey: "app_smart_line_break_merge") {
                let processed = TextProcessingUtils.smartMergeLineBreaks(rawInput)
                if processed != rawInput {
                    rawInput = processed
                    self.inputText = processed
                }
            }
            let trimmed = rawInput
            
            self.adjustLanguagesIfNeeded(for: trimmed)
            let currentPairKey = "\(self.currentProvider.rawValue)_\(self.effectiveSourceLanguage.id)_\(self.effectiveTargetLanguage.id)"
            
            self.lastTranslatedPairKey = currentPairKey
            self.hasSubmitted = true
            self.isTranslating = true
            self.errorMessage = nil
            
            self.performTranslation(for: trimmed, provider: self.currentProvider)
        }
    }

    private func submitBatchTranslation(text: String) {
        translationTask?.cancel()
        cancelProviderTranslationTasks()
        adjustLanguagesIfNeeded(for: text)
        hasSubmitted = true
        lastTranslatedInput = text
        translatedText = ""
        errorMessage = nil
        providerResults = [:]
        providerErrors = [:]
        batchSubmissionID = UUID()
        usageRecordedSubmissionID = nil
        let providers = orderedEnabledProviders.filter {
            enabledProviders.count == 1 || !collapsedProviders.contains($0)
        }
        attemptedProviders = Set(providers)
        translatingProviders = Set(providers)
        isTranslating = true
        let source = effectiveSourceLanguage
        let target = effectiveTargetLanguage
        for provider in providers {
            startProviderTranslation(provider, text: text, source: source, target: target, submissionID: batchSubmissionID)
        }
        isTranslating = !providers.isEmpty
    }

    func setProviderCollapsed(_ provider: TranslationProvider, collapsed: Bool) {
        guard enabledProviders.count > 1, enabledProviders.contains(provider) else { return }

        if collapsed {
            collapsedProviders.insert(provider)
            if let task = providerTranslationTasks.removeValue(forKey: provider) {
                task.cancel()
                attemptedProviders.remove(provider)
                translatingProviders.remove(provider)
                isTranslating = !translatingProviders.isEmpty
            }
            return
        }

        collapsedProviders.remove(provider)
        let trimmedInput = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard hasSubmitted,
              trimmedInput == lastTranslatedInput,
              !attemptedProviders.contains(provider),
              providerResults[provider] == nil,
              providerErrors[provider] == nil else { return }

        attemptedProviders.insert(provider)
        translatingProviders.insert(provider)
        isTranslating = true
        startProviderTranslation(
            provider,
            text: trimmedInput,
            source: effectiveSourceLanguage,
            target: effectiveTargetLanguage,
            submissionID: batchSubmissionID
        )
    }

    func moveProvider(_ provider: TranslationProvider, to target: TranslationProvider) {
        guard provider != target else { return }
        var order = orderedProviders
        guard let sourceIndex = order.firstIndex(of: provider),
              let targetIndex = order.firstIndex(of: target) else { return }
        order.remove(at: sourceIndex)
        order.insert(provider, at: min(targetIndex, order.count))
        providerOrder = order
    }

    private func startProviderTranslation(
        _ provider: TranslationProvider,
        text: String,
        source: AppLanguage,
        target: AppLanguage,
        submissionID: UUID
    ) {
        providerTranslationTasks[provider]?.cancel()
        providerTranslationTasks[provider] = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await self.translate(text: text, provider: provider, source: source, target: target)
                guard !Task.isCancelled, self.batchSubmissionID == submissionID else { return }
                self.providerResults[provider] = result
                if self.translatedText.isEmpty { self.translatedText = result }
                if self.usageRecordedSubmissionID != submissionID {
                    TranslationUsageTracker.shared.recordSuccessfulTranslation(text)
                    self.usageRecordedSubmissionID = submissionID
                }
            } catch {
                guard !Task.isCancelled, self.batchSubmissionID == submissionID else { return }
                self.providerErrors[provider] = error.localizedDescription
            }
            guard self.batchSubmissionID == submissionID else { return }
            self.providerTranslationTasks.removeValue(forKey: provider)
            self.translatingProviders.remove(provider)
            self.isTranslating = !self.translatingProviders.isEmpty
        }
    }

    private func cancelProviderTranslationTasks() {
        providerTranslationTasks.values.forEach { $0.cancel() }
        providerTranslationTasks.removeAll()
        translatingProviders.removeAll()
    }

    private func translate(text: String, provider: TranslationProvider, source: AppLanguage, target: AppLanguage) async throws -> String {
        guard !provider.requiresConfig || provider.isConfigured else {
            throw NSError(domain: "Translation", code: 1, userInfo: [NSLocalizedDescriptionKey: LocalizationManager.shared.t("service_not_configured_prompt", provider.title)])
        }
        switch provider {
        case .system: return try await BuiltinOnlineTranslator.translate(text: text, source: source, target: target)
        case .indexTranslate: return try await IndexTranslateTranslator.translate(text: text, source: source, target: target)
        case .google:
            let pair = resolveGoogleLanguagePair(for: text)
            return try await GoogleTranslator.translate(text: text, sourceCode: pair.source, targetCode: pair.target, apiKey: GoogleConfig.shared.apiKey)
        case .deepl:
            let pair = resolveDeepLLanguagePair(for: text)
            return try await DeepLTranslator.translate(text: text, sourceCode: pair.source, targetCode: pair.target, authKey: DeepLConfig.shared.authKey)
        case .microsoft:
            let pair = resolveMicrosoftLanguagePair(for: text)
            return try await MicrosoftTranslator.translate(text: text, sourceCode: pair.source, targetCode: pair.target, apiKey: MicrosoftConfig.shared.apiKey, region: MicrosoftConfig.shared.region)
        case .papago:
            let pair = resolvePapagoLanguagePair(for: text)
            return try await PapagoTranslator.translate(text: text, sourceCode: pair.source, targetCode: pair.target, clientId: PapagoConfig.shared.clientId, clientSecret: PapagoConfig.shared.clientSecret)
        case .baidu:
            let pair = resolveBaiduLanguagePair(for: text)
            return try await BaiduTranslator.translate(text: text, sourceCode: pair.source, targetCode: pair.target, appId: BaiduConfig.shared.appId, secretKey: BaiduConfig.shared.secretKey)
        case .alibaba:
            let pair = resolveAlibabaLanguagePair(for: text)
            return try await AlibabaTranslator.translate(text: text, sourceCode: pair.source, targetCode: pair.target, accessKeyId: AlibabaConfig.shared.accessKeyId, accessKeySecret: AlibabaConfig.shared.accessKeySecret)
        case .volcengine:
            let pair = resolveVolcengineLanguagePair(for: text)
            return try await VolcengineTranslator.translate(text: text, sourceCode: pair.source, targetCode: pair.target, accessKey: VolcengineConfig.shared.accessKey, secretKey: VolcengineConfig.shared.secretKey)
        }
    }
    
    // MARK: - Translation Dispatch
    private func performTranslation(for text: String, provider: TranslationProvider) {
        translationTask?.cancel()
        
        // Check credentials if required
        if provider.requiresConfig && !provider.isConfigured {
            self.isTranslating = false
            self.errorMessage = LocalizationManager.shared.t("service_not_configured_prompt", provider.title)
            return
        }
        
        translationTask = Task { [weak self] in
            guard let self = self else { return }
            do {
                let result: String
                switch provider {
                case .system:
                    result = try await BuiltinOnlineTranslator.translate(
                        text: text,
                        source: self.effectiveSourceLanguage,
                        target: self.effectiveTargetLanguage
                    )
                case .indexTranslate:
                    result = try await IndexTranslateTranslator.translate(
                        text: text,
                        source: self.effectiveSourceLanguage,
                        target: self.effectiveTargetLanguage
                    )
                case .google:
                    let pair = self.resolveGoogleLanguagePair(for: text)
                    result = try await GoogleTranslator.translate(
                        text: text,
                        sourceCode: pair.source,
                        targetCode: pair.target,
                        apiKey: GoogleConfig.shared.apiKey
                    )
                case .deepl:
                    let pair = self.resolveDeepLLanguagePair(for: text)
                    result = try await DeepLTranslator.translate(
                        text: text,
                        sourceCode: pair.source,
                        targetCode: pair.target,
                        authKey: DeepLConfig.shared.authKey
                    )
                case .microsoft:
                    let pair = self.resolveMicrosoftLanguagePair(for: text)
                    result = try await MicrosoftTranslator.translate(
                        text: text,
                        sourceCode: pair.source,
                        targetCode: pair.target,
                        apiKey: MicrosoftConfig.shared.apiKey,
                        region: MicrosoftConfig.shared.region
                    )
                case .papago:
                    let pair = self.resolvePapagoLanguagePair(for: text)
                    result = try await PapagoTranslator.translate(
                        text: text,
                        sourceCode: pair.source,
                        targetCode: pair.target,
                        clientId: PapagoConfig.shared.clientId,
                        clientSecret: PapagoConfig.shared.clientSecret
                    )
                case .baidu:
                    let pair = self.resolveBaiduLanguagePair(for: text)
                    result = try await BaiduTranslator.translate(
                        text: text,
                        sourceCode: pair.source,
                        targetCode: pair.target,
                        appId: BaiduConfig.shared.appId,
                        secretKey: BaiduConfig.shared.secretKey
                    )
                case .alibaba:
                    let pair = self.resolveAlibabaLanguagePair(for: text)
                    result = try await AlibabaTranslator.translate(
                        text: text,
                        sourceCode: pair.source,
                        targetCode: pair.target,
                        accessKeyId: AlibabaConfig.shared.accessKeyId,
                        accessKeySecret: AlibabaConfig.shared.accessKeySecret
                    )
                case .volcengine:
                    let pair = self.resolveVolcengineLanguagePair(for: text)
                    result = try await VolcengineTranslator.translate(
                        text: text,
                        sourceCode: pair.source,
                        targetCode: pair.target,
                        accessKey: VolcengineConfig.shared.accessKey,
                        secretKey: VolcengineConfig.shared.secretKey
                    )
                }
                
                guard !Task.isCancelled else { return }
                let trimmedResult = result.trimmingCharacters(in: .whitespacesAndNewlines)
                let trimmedInput = text.trimmingCharacters(in: .whitespacesAndNewlines)
                
                // If translation returned empty or returned the untranslated input itself
                // when there is an obvious source language mismatch:
                if (trimmedResult.isEmpty || trimmedResult == trimmedInput) && self.hasSourceLanguageMismatch {
                    self.translatedText = ""
                    let detected = self.detectedLanguageForInput
                    self.errorMessage = LocalizationManager.shared.t(
                        "lang_mismatch_desc",
                        detected.name,
                        self.sourceLanguage.name
                    )
                } else {
                    self.translatedText = result
                    self.lastTranslatedInput = text
                    TranslationUsageTracker.shared.recordSuccessfulTranslation(text)
                    self.errorMessage = nil
                }
                self.isTranslating = false
            } catch {
                guard !Task.isCancelled else { return }
                if (error as? CancellationError) != nil { return }
                self.isTranslating = false
                self.translatedText = ""
                if self.hasSourceLanguageMismatch {
                    let detected = self.detectedLanguageForInput
                    self.errorMessage = LocalizationManager.shared.t(
                        "lang_mismatch_desc",
                        detected.name,
                        self.sourceLanguage.name
                    )
                } else {
                    self.errorMessage = error.localizedDescription
                }
            }
        }
    }
    
    // MARK: - Language Pair Resolvers
    public func resolveGoogleLanguagePair(for text: String) -> (source: String, target: String) {
        let sourceCode = (sourceLanguage.id == "auto" ? "auto" : (sourceLanguage.googleCode ?? "auto"))
        let targetCode = effectiveTargetLanguage.googleCode ?? "zh-CN"
        return (sourceCode, targetCode)
    }
    
    public func resolveDeepLLanguagePair(for text: String) -> (source: String?, target: String) {
        let sourceCode = (sourceLanguage.id == "auto" ? nil : sourceLanguage.deeplSourceCode)
        let targetCode = effectiveTargetLanguage.deeplCode ?? "ZH"
        return (sourceCode, targetCode)
    }
    
    public func resolveMicrosoftLanguagePair(for text: String) -> (source: String?, target: String) {
        let sourceCode = (sourceLanguage.id == "auto" ? nil : sourceLanguage.microsoftCode)
        let targetCode = effectiveTargetLanguage.microsoftCode ?? "zh-Hans"
        return (sourceCode, targetCode)
    }
    
    public func resolvePapagoLanguagePair(for text: String) -> (source: String, target: String) {
        let sourceCode = (sourceLanguage.id == "auto" ? "auto" : (sourceLanguage.papagoCode ?? "auto"))
        let targetCode = effectiveTargetLanguage.papagoCode ?? (primaryLanguage.papagoCode ?? "ko")
        return (sourceCode, targetCode)
    }
    
    public func resolveBaiduLanguagePair(for text: String) -> (source: String, target: String) {
        let sourceCode = (sourceLanguage.id == "auto" ? "auto" : (sourceLanguage.baiduCode ?? "auto"))
        let targetCode = effectiveTargetLanguage.baiduCode ?? "zh"
        return (sourceCode, targetCode)
    }
    
    public func resolveAlibabaLanguagePair(for text: String) -> (source: String, target: String) {
        let sourceCode = (sourceLanguage.id == "auto" ? "auto" : (sourceLanguage.alibabaCode ?? "auto"))
        let targetCode = effectiveTargetLanguage.alibabaCode ?? "zh"
        return (sourceCode, targetCode)
    }
    
    public func resolveVolcengineLanguagePair(for text: String) -> (source: String?, target: String) {
        let sourceCode = (sourceLanguage.id == "auto" ? nil : sourceLanguage.volcengineCode)
        let targetCode = effectiveTargetLanguage.volcengineCode ?? "zh"
        return (sourceCode, targetCode)
    }
    
    func swapLanguages() {
        if sourceLanguage.id == "auto" && targetLanguage.id == "auto" {
            let curSource = effectiveSourceLanguage
            let curTarget = effectiveTargetLanguage
            sourceLanguage = curTarget
            targetLanguage = curSource
        } else if sourceLanguage.id == "auto" {
            let currentSource = effectiveSourceLanguage
            let currentTarget = targetLanguage
            sourceLanguage = currentTarget
            targetLanguage = currentSource
        } else if targetLanguage.id == "auto" {
            let currentSource = sourceLanguage
            let currentTarget = effectiveTargetLanguage
            sourceLanguage = currentTarget
            targetLanguage = currentSource
        } else {
            let oldSource = sourceLanguage
            let oldTarget = targetLanguage
            sourceLanguage = oldTarget
            targetLanguage = oldSource
        }
        
        if hasSubmitted && !inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            submitTranslation()
        }
    }
    
    func setSource(_ lang: AppLanguage) {
        guard lang != sourceLanguage else { return }
        sourceLanguage = lang
        if sourceLanguage.id != "auto" && sourceLanguage == targetLanguage {
            targetLanguage = (sourceLanguage.id == primaryLanguage.id ? secondaryLanguage : primaryLanguage)
        }
        if hasSubmitted && !inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            submitTranslation()
        }
    }
    
    func setTarget(_ lang: AppLanguage) {
        guard lang != targetLanguage else { return }
        targetLanguage = lang
        if sourceLanguage.id != "auto" && sourceLanguage == targetLanguage {
            sourceLanguage = (targetLanguage.id == primaryLanguage.id ? secondaryLanguage : primaryLanguage)
        }
        if hasSubmitted && !inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            submitTranslation()
        }
    }
}
