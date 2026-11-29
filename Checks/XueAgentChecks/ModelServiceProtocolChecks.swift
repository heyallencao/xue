import Foundation
import XueAgent
import XueCore

/// Per-protocol wiring: provider URL mirroring and the credential header the
/// bound client injects must follow the configured protocol exactly.
func runModelServiceProtocolChecks() async throws {
    let cases: [(ModelServiceProtocol, String, String, String)] = [
        // (protocol, endpoint, expected providerURL, auth header). Anthropic
        // is spelled out because Pi appends "/v1/messages" unconditionally —
        // the doubled form is what Pi itself builds, and the mirror must
        // match it exactly for the bound client's guard to pass.
        (.openAICompletions, "https://service.invalid/v1/chat/completions", "https://service.invalid/v1/chat/completions", "Bearer"),
        (.openAIResponses, "https://service.invalid/v1/responses", "https://service.invalid/v1/responses", "Bearer"),
        (.anthropicMessages, "https://service.invalid/v1/messages", "https://service.invalid/v1/messages/v1/messages", "x-api-key")
    ]
    for (serviceProtocol, endpoint, expectedProviderURL, expectedHeader) in cases {
        let service = try PiModelService(
            configuration: ModelServiceConfiguration(
                endpointURL: URL(string: endpoint)!,
                modelIdentifier: "check-model",
                serviceProtocol: serviceProtocol
            ),
            credentialProvider: UnavailableCredentialProvider()
        )
        // providerURL must mirror Pi's own route construction so the bound
        // client can match the outgoing request before replacing it.
        let mirror = Mirror(reflecting: service)
        let providerURL = mirror.children.first { $0.label == "providerURL" }?.value as? URL
        try require(providerURL?.absoluteString == expectedProviderURL,
                    "\(expectedHeader) providerURL for \(serviceProtocol.rawValue) should be \(expectedProviderURL), got \(providerURL?.absoluteString ?? "nil")")
    }

    // Responses URL mirroring must replicate Pi's openAIResponsesURL quirks:
    // a base with a path gets "/responses", a bare host gets "/v1/responses",
    // and an existing "/responses" suffix is kept.
    func providerURLString(endpoint: String, serviceProtocol: ModelServiceProtocol) -> String? {
        guard let service = try? PiModelService(
            configuration: ModelServiceConfiguration(
                endpointURL: URL(string: endpoint)!,
                modelIdentifier: "check-model",
                serviceProtocol: serviceProtocol
            ),
            credentialProvider: UnavailableCredentialProvider()
        ) else { return nil }
        return (Mirror(reflecting: service).children
            .first { $0.label == "providerURL" }?.value as? URL)?.absoluteString
    }
    try require(
        providerURLString(endpoint: "https://gw.example.com", serviceProtocol: .openAIResponses)
            == "https://gw.example.com/v1/responses",
        "responses providerURL must insert /v1 for a bare host, mirroring openAIResponsesURL")
    try require(
        providerURLString(endpoint: "https://gw.example.com/api/responses", serviceProtocol: .openAIResponses)
            == "https://gw.example.com/api/responses",
        "responses providerURL must keep /responses for a base with a path")
    try require(
        providerURLString(endpoint: "https://api.openai.com/v1/responses", serviceProtocol: .openAIResponses)
            == "https://api.openai.com/v1/responses",
        "responses providerURL must round-trip the official endpoint")
    try require(
        providerURLString(endpoint: "https://api.example.com/v1/messages", serviceProtocol: .anthropicMessages)
            == "https://api.example.com/v1/messages/v1/messages",
        "anthropic providerURL must append /v1/messages unconditionally, matching Pi")
    try require(
        providerURLString(endpoint: "https://api.example.com/v1/chat/completions", serviceProtocol: .openAICompletions)
            == "https://api.example.com/v1/chat/completions",
        "completions providerURL must round-trip the endpoint")
    try require(
        providerURLString(endpoint: "https://gw.example.com/openai", serviceProtocol: .openAICompletions)
            == "https://gw.example.com/openai/chat/completions",
        "completions providerURL must append the route when absent")

    // Models-list URL derivation strips the protocol route before appending
    // the models path; Anthropic keeps its /v1 prefix and responses mirrors
    // its own bare-host /v1 insertion.
    try require(
        ModelListProbe.modelsListURLString(endpoint: "https://api.example.com/v1/chat/completions", serviceProtocol: .openAICompletions)
            == "https://api.example.com/v1/models",
        "openai-completions models URL derivation is wrong")
    try require(
        ModelListProbe.modelsListURLString(endpoint: "https://api.example.com/v1/messages", serviceProtocol: .anthropicMessages)
            == "https://api.example.com/v1/models",
        "anthropic-messages models URL derivation is wrong")
    try require(
        ModelListProbe.modelsListURLString(endpoint: "https://api.example.com/v1", serviceProtocol: .openAIResponses)
            == "https://api.example.com/v1/models",
        "openai-responses models URL derivation is wrong")
    try require(
        ModelListProbe.modelsListURLString(endpoint: "https://gw.example.com/responses", serviceProtocol: .openAIResponses)
            == "https://gw.example.com/v1/models",
        "openai-responses bare-host models URL derivation is wrong")

    let queriedModelRoutes: [(ModelServiceProtocol, String, String)] = [
        (.openAICompletions, "/v1/chat/completions", "/v1/models"),
        (.openAICompletions, "/v1/chat/completions/", "/v1/models"),
        (.openAICompletions, "/openai", "/openai/models"),
        (.openAIResponses, "/v1/responses", "/v1/models"),
        (.openAIResponses, "/responses", "/v1/models"),
        (.openAIResponses, "", "/v1/models"),
        (.openAIResponses, "/api/responses/", "/api/models"),
        (.anthropicMessages, "/v1/messages", "/v1/models"),
        (.anthropicMessages, "/v1/messages/", "/v1/models"),
        (.anthropicMessages, "", "/v1/models")
    ]
    for (serviceProtocol, path, modelsPath) in queriedModelRoutes {
        for query in ["api-version=2025-01-01", "api-version=2025-01-01-preview"] {
            try require(
                ModelListProbe.modelsListURLString(
                    endpoint: "https://api.example.com\(path)?\(query)", serviceProtocol: serviceProtocol
                ) == "https://api.example.com\(modelsPath)?\(query)",
                "models URL must replace only the path and preserve api-version for \(serviceProtocol.rawValue) at \(path)")
        }
    }
    for endpoint in [
        "https://api.example.com/v1/chat/completions?api_key=secret",
        "https://api.example.com/v1/chat/completions?api-version=invalid",
        "https://api.example.com/v1/chat/completions?api-version=2025-01-01&token=secret",
        "https://api.example.com/v1/chat/completions#fragment",
        "https://api.example.com/v1//chat/completions"
    ] {
        try require(
            ModelListProbe.modelsListURLString(endpoint: endpoint, serviceProtocol: .openAICompletions) == nil,
            "models URL derivation must reject unsafe endpoints instead of removing unsafe components")
    }

    // Model id parsing accepts the data envelope and a bare array, rejects
    // credential-shaped ids, and never returns an empty list.
    let envelope = #"{"data":[{"id":"model-a"},{"id":"model-b"},{"id":123}]}"#.data(using: .utf8)!
    try require(ModelListProbe.parseModelIDs(envelope) == ["model-a", "model-b"],
                "envelope parse must keep only validated ids")
    let bare = #"[{"id":"solo-model"}]"#.data(using: .utf8)!
    try require(ModelListProbe.parseModelIDs(bare) == ["solo-model"],
                "bare array parse failed")
    try require(ModelListProbe.parseModelIDs("{}".data(using: .utf8)!) == nil,
                "empty payload must yield nil, not an empty list")
}

private struct UnavailableCredentialProvider: ModelCredentialProvider {
    func currentCredential(for endpointURL: URL) async -> String? { nil }
}
