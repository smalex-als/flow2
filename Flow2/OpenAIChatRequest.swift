/// Translation and Smart Dictate use the same Chat Completions parameters.
struct OpenAIChatRequest: Encodable {
    struct Message: Encodable {
        let role: String
        let content: String
    }

    let model: String
    let serviceTier: String
    let reasoningEffort: String
    let temperature: Double?
    let messages: [Message]

    init(model: String, serviceTier: String, temperature: Double, messages: [Message]) {
        self.model = model
        self.serviceTier = serviceTier
        // Use the lowest supported effort for interactive dictation, including dated snapshots.
        let reasoningModels: [TranslationModelPreset] = [.gpt6Astra, .gpt61Sol, .gpt62Sol, .gpt62Astra, .gpt63Astra]
        let requiresReasoning = reasoningModels.contains {
            model == $0.rawValue || model.hasPrefix($0.rawValue + "-")
        }
        self.reasoningEffort = requiresReasoning ? "low" : "none"
        self.temperature = requiresReasoning ? nil : temperature
        self.messages = messages
    }

    private enum CodingKeys: String, CodingKey {
        case model
        case serviceTier = "service_tier"
        case reasoningEffort = "reasoning_effort"
        case temperature
        case messages
    }
}
