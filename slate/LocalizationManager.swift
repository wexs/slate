import Foundation
import SwiftUI
import Combine

public enum AppInterfaceLanguage: String, CaseIterable, Identifiable {
    case system = "system"
    case en = "en"
    case ja = "ja"
    case ko = "ko"
    case ru = "ru"
    case es = "es"
    case fr = "fr"
    case zhHans = "zh-Hans"
    case zhHant = "zh-Hant"
    
    public var id: String { rawValue }
    
    public var displayName: String {
        switch self {
        case .system: return LocalizationManager.shared.t("lang_system")
        case .en: return "English"
        case .ja: return "日本語"
        case .ko: return "한국어"
        case .ru: return "Русский"
        case .es: return "Español"
        case .fr: return "Français"
        case .zhHans: return "简体中文"
        case .zhHant: return "繁體中文"
        }
    }
}

@MainActor
public final class LocalizationManager: ObservableObject {
    public static let shared = LocalizationManager()
    
    @Published public private(set) var selectedLanguage: AppInterfaceLanguage
    @Published public private(set) var currentResolvedLanguage: String = "zh-Hans"
    
    private init() {
        let saved = UserDefaults.standard.string(forKey: "app_interface_language") ?? "system"
        let initialLang = AppInterfaceLanguage(rawValue: saved) ?? .system
        self.selectedLanguage = initialLang
        self.currentResolvedLanguage = Self.resolveSystemLanguage(for: initialLang)
    }
    
    public func setLanguage(_ language: AppInterfaceLanguage) {
        guard language != selectedLanguage else { return }
        selectedLanguage = language
        UserDefaults.standard.set(language.rawValue, forKey: "app_interface_language")
        currentResolvedLanguage = Self.resolveSystemLanguage(for: language)
        SettingsWindowController.shared.updateLocalization()
    }
    
    public static func resolveSystemLanguage(for language: AppInterfaceLanguage) -> String {
        if language != .system {
            return language.rawValue
        }
        
        for pref in Locale.preferredLanguages {
            let lower = pref.lowercased()
            if lower.hasPrefix("zh-hant") || lower.hasPrefix("zh-tw") || lower.hasPrefix("zh-hk") || lower.hasPrefix("zh-mo") {
                return "zh-Hant"
            }
            if lower.hasPrefix("zh") {
                return "zh-Hans"
            }
            if lower.hasPrefix("ja") {
                return "ja"
            }
            if lower.hasPrefix("ko") {
                return "ko"
            }
            if lower.hasPrefix("ru") {
                return "ru"
            }
            if lower.hasPrefix("es") {
                return "es"
            }
            if lower.hasPrefix("fr") {
                return "fr"
            }
            if lower.hasPrefix("en") {
                return "en"
            }
        }
        return "zh-Hans"
    }
    
    public func languageName(for id: String) -> String {
        switch id {
        case "auto": return t("lang_auto")
        case "zh-Hans": return t("lang_zh_Hans")
        case "zh-Hant": return t("lang_zh_Hant")
        case "en": return t("lang_en")
        case "ja": return t("lang_ja")
        case "ko": return t("lang_ko")
        case "fr": return t("lang_fr")
        case "de": return t("lang_de")
        case "es": return t("lang_es")
        case "it": return t("lang_it")
        case "pt": return t("lang_pt")
        case "ru": return t("lang_ru")
        case "ar": return t("lang_ar")
        case "th": return t("lang_th")
        case "vi": return t("lang_vi")
        default: return id
        }
    }

    // MARK: - String Catalog Lookup
    public func t(_ key: String) -> String {
        for language in [currentResolvedLanguage, "zh-Hans", "en"] {
            if let value = LocalizableCatalog.string(for: key, language: language), !value.isEmpty {
                return value
            }
        }
        switch key {
        case "target_language":
            switch currentResolvedLanguage {
            case "zh-Hant": return "目標語言"
            case "ja": return "対象言語"
            case "ko": return "도착어"
            case "ru": return "Целевой язык"
            case "es": return "Idioma de destino"
            case "fr": return "Langue cible"
            case "en": return "Target Language"
            default: return "目标语言"
            }
        case "source_language":
            switch currentResolvedLanguage {
            case "zh-Hant": return "來源語言"
            case "ja": return "送信元言語"
            case "ko": return "출발어"
            case "ru": return "Исходный язык"
            case "es": return "Idioma de origen"
            case "fr": return "Langue source"
            case "en": return "Source Language"
            default: return "源语言"
            }
        case "config_services":
            switch currentResolvedLanguage {
            case "zh-Hant": return "設定翻譯服務..."
            case "ja": return "翻訳サービスを設定..."
            case "ko": return "번역 서비스 설정..."
            case "ru": return "Настройка сервисов..."
            case "es": return "Configurar servicios..."
            case "fr": return "Configurer les services..."
            case "en": return "Configure Services..."
            default: return "配置翻译服务..."
            }
        case "lang_mismatch_title":
            switch currentResolvedLanguage {
            case "zh-Hant": return "語言可能不匹配"
            case "ja": return "言語が一致しない可能性があります"
            case "ko": return "언어가 일치하지 않을 수 있습니다"
            case "ru": return "Возможно несоответствие языка"
            case "es": return "Posible desajuste de idioma"
            case "fr": return "Incompatibilité de langue possible"
            case "en": return "Language Mismatch"
            default: return "语言可能不匹配"
            }
        case "lang_mismatch_desc":
            switch currentResolvedLanguage {
            case "zh-Hant": return "檢測到輸入可能為「%@」，與所選「%@」不一致"
            case "ja": return "入力は「%@」の可能性がありますが、選択された「%@」と異なります"
            case "ko": return "입력이 '%@'일 수 있으나 선택한 '%@'와(과) 일치하지 않습니다"
            case "ru": return "Введенный текст может быть на %@, что не совпадает с выбранным %@"
            case "es": return "La entrada puede ser %@, que no coincide con %@ seleccionado"
            case "fr": return "Le texte saisi semble être du %@, ce qui ne correspond pas au %@ sélectionné"
            case "en": return "Input may be %@, which does not match selected %@"
            default: return "检测到输入可能为「%@」，与所选「%@」不一致"
            }
        case "restore_auto_detect":
            switch currentResolvedLanguage {
            case "zh-Hant": return "恢復自動檢測"
            case "ja": return "自動検出に戻す"
            case "ko": return "자동 감지로 복원"
            case "ru": return "Вернуть автоопределение"
            case "es": return "Restaurar autodetección"
            case "fr": return "Rétablir détection auto"
            case "en": return "Restore Auto-Detect"
            default: return "恢复自动检测"
            }
        case "no_translation_result":
            switch currentResolvedLanguage {
            case "zh-Hant": return "未獲取到翻譯內容"
            case "ja": return "翻訳結果を取得できませんでした"
            case "ko": return "번역 결과를 가져오지 못했습니다"
            case "ru": return "Не удалось получить перевод"
            case "es": return "No se obtuvo resultado"
            case "fr": return "Aucun résultat de traduction"
            case "en": return "No translation result"
            default: return "未获取到翻译内容"
            }
        case "retry_translation":
            switch currentResolvedLanguage {
            case "zh-Hant": return "重試"
            case "ja": return "再試行"
            case "ko": return "재시도"
            case "ru": return "Повторить"
            case "es": return "Reintentar"
            case "fr": return "Réessayer"
            case "en": return "Retry"
            default: return "重试"
            }
        default:
            return key
        }
    }

    public func t(_ key: String, _ args: CVarArg...) -> String {
        let formatStr = t(key)
        return String(format: formatStr, locale: Locale(identifier: currentResolvedLanguage), arguments: args)
    }

    private func localizedString(_ key: String, language: String) -> String {
        LocalizableCatalog.string(for: key, language: language) ?? key
    }
}

// Global convenience accessor
public func loc(_ key: String) -> String {
    LocalizationManager.shared.t(key)
}

public func loc(_ key: String, _ args: CVarArg...) -> String {
    let formatStr = LocalizationManager.shared.t(key)
    return String(format: formatStr, locale: Locale(identifier: LocalizationManager.shared.currentResolvedLanguage), arguments: args)
}
