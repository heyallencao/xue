import Foundation

/// Fetches a provider's model id list (GET base + /models). Read-only,
/// configuration-time, and never retried blindly: any failure returns nil and
/// the caller falls back to the curated list. The credential is sent with the
/// protocol-appropriate header; neither it nor response bodies are logged.
public enum ModelListProbe {
    public static func modelsListURLString(endpoint: String, serviceProtocol: ModelServiceProtocol) -> String? {
        guard let validatedEndpoint = ModelServiceEndpointValidator.validatedEndpointString(from: endpoint),
              var components = URLComponents(string: validatedEndpoint) else { return nil }
        var base = components.path
        while base.hasSuffix("/") { base = String(base.dropLast()) }
        switch serviceProtocol {
        case .openAICompletions:
            base = base.hasSuffix("/chat/completions") ? String(base.dropLast("/chat/completions".count)) : base
        case .openAIResponses:
            base = base.hasSuffix("/responses") ? String(base.dropLast("/responses".count)) : base
        case .anthropicMessages:
            base = base.hasSuffix("/v1/messages") ? String(base.dropLast("/v1/messages".count)) : base
        }
        // Mirror the protocol's own route convention: responses inserts /v1
        // for a bare host (openAIResponsesURL), anthropic always lives under
        // /v1, completions never inserts anything.
        let modelsPath: String
        switch serviceProtocol {
        case .openAICompletions:
            modelsPath = "/models"
        case .openAIResponses:
            modelsPath = base.isEmpty ? "/v1/models" : "/models"
        case .anthropicMessages:
            modelsPath = "/v1/models"
        }
        // Modify only the path so a permitted api-version query stays intact.
        components.path = base + modelsPath
        guard let candidate = components.string else { return nil }
        return ModelServiceEndpointValidator.validatedEndpointString(from: candidate)
    }

    public static func fetchModelIDs(
        endpoint: String,
        serviceProtocol: ModelServiceProtocol,
        credential: String,
        transport: any ModelHTTPTransport
    ) async -> [String]? {
        guard let urlString = modelsListURLString(endpoint: endpoint, serviceProtocol: serviceProtocol),
              let url = URL(string: urlString) else {
            return nil
        }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = "GET"
        request.setValue("xue", forHTTPHeaderField: "User-Agent")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        switch serviceProtocol {
        case .openAICompletions, .openAIResponses:
            if !credential.isEmpty {
                request.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")
            }
        case .anthropicMessages:
            if !credential.isEmpty {
                request.setValue(credential, forHTTPHeaderField: "x-api-key")
                request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            }
        }
        do {
            let (data, response) = try await transport.data(for: request)
            guard (200..<300).contains(response.statusCode) else { return nil }
            return parseModelIDs(data)
        } catch {
            return nil
        }
    }

    /// Accepts the OpenAI/Anthropic `{"data":[{"id":…}]}` envelope and a bare
    /// array; ids must pass the model-identifier validator.
    public static func parseModelIDs(_ data: Data) -> [String]? {
        let json = try? JSONSerialization.jsonObject(with: data)
        var items: [Any]?
        if let dictionary = json as? [String: Any] {
            items = dictionary["data"] as? [Any]
        } else if let array = json as? [Any] {
            items = array
        }
        guard let entries = items else { return nil }
        let ids = entries.compactMap { ($0 as? [String: Any])?["id"] as? String }
            .filter { ModelIdentifierValidator.validatedModelIdentifier(from: $0) != nil }
        return ids.isEmpty ? nil : ids
    }
}
