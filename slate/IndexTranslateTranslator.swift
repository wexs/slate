import Foundation

public struct IndexTranslateTranslator {
    private static let endpoint = URL(string: "https://index-translate.bilibili.com/v1/chat/completions")!
    private static let model = "Index-Translate-35B-A3B"

    public enum TranslationError: LocalizedError {
        case network(Error)
        case http(statusCode: Int, message: String)
        case invalidResponse
        case emptyResult

        public var errorDescription: String? {
            switch self {
            case .network(let error):
                return "Index-Translate 网络连接失败：\(error.localizedDescription)"
            case .http(let statusCode, let message):
                return "Index-Translate 接口错误（HTTP \(statusCode)）：\(message)"
            case .invalidResponse:
                return "无法解析 Index-Translate 接口响应"
            case .emptyResult:
                return "Index-Translate 未返回有效译文"
            }
        }
    }

    private struct ChatCompletionResponse: Decodable {
        struct Choice: Decodable {
            struct Message: Decodable {
                let content: String?
            }
            let message: Message
        }
        let choices: [Choice]?
        let error: APIError?
    }

    private struct APIError: Decodable {
        let message: String?
    }

    public static func translate(text: String, source: AppLanguage, target: AppLanguage) async throws -> String {
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedText.isEmpty else { return "" }

        let prompt = makePrompt(text: trimmedText, source: source, target: target)
        let body: [String: Any] = [
            "model": model,
            "messages": [["role": "user", "content": prompt]],
            "temperature": 0,
            "max_tokens": 4096,
            "chat_template_kwargs": ["enable_thinking": false]
        ]

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Index-Translate-Client/1.0", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 120
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw TranslationError.network(error)
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw TranslationError.invalidResponse
        }

        let decoded = try? JSONDecoder().decode(ChatCompletionResponse.self, from: data)
        guard (200..<300).contains(httpResponse.statusCode) else {
            let message = decoded?.error?.message
                ?? String(data: data, encoding: .utf8)
                ?? HTTPURLResponse.localizedString(forStatusCode: httpResponse.statusCode)
            throw TranslationError.http(statusCode: httpResponse.statusCode, message: message)
        }

        guard let content = decoded?.choices?.first?.message.content else {
            throw TranslationError.invalidResponse
        }
        let translation = stripThinking(content).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !translation.isEmpty else { throw TranslationError.emptyResult }
        return translation
    }

    public static func testConnection() async throws -> String {
        try await translate(text: "Hello", source: .english, target: .simplifiedChinese)
    }

    private static func makePrompt(text: String, source: AppLanguage, target: AppLanguage) -> String {
        let targetName = languageName(for: target.id)
        let sourceName = source.id == "auto" ? nil : languageName(for: source.id)
        let instruction: String
        if let sourceName {
            instruction = "请将以下\(sourceName)文本翻译为\(targetName)，直接输出翻译结果，不要进行任何解释。"
        } else {
            instruction = "请将以下文本翻译为\(targetName)，直接输出翻译结果，不要进行任何解释。"
        }
        return "\(instruction)\n\n\(text)"
    }

    private static func languageName(for id: String) -> String {
        switch id {
        case "zh-Hans": return "简体中文"
        case "zh-Hant": return "繁体中文"
        case "en": return "英语"
        case "ja": return "日语"
        case "ko": return "韩语"
        case "fr": return "法语"
        case "de": return "德语"
        case "es": return "西班牙语"
        case "it": return "意大利语"
        case "pt": return "葡萄牙语"
        case "ru": return "俄语"
        case "ar": return "阿拉伯语"
        case "th": return "泰语"
        case "vi": return "越南语"
        default: return id
        }
    }

    private static func stripThinking(_ text: String) -> String {
        guard let closingRange = text.range(of: "</think>", options: .backwards) else { return text }
        return String(text[closingRange.upperBound...])
    }
}
