import Foundation

enum URLPolicy {
    static let previewSchemes: Set<String> = ["http", "https"]
    private static let externalSchemes: Set<String> = [
        "mailto", "tel", "sms", "facetime", "facetime-audio", "maps",
        "macappstore", "itms-apps", "tg", "zoommtg", "msteams", "slack", "discord"
    ]
    private static let sensitiveHistoryNames: Set<String> = [
        "accesstoken", "refreshtoken", "idtoken", "authtoken", "sessiontoken", "token", "jwt",
        "code", "codeverifier", "codechallenge", "oauthtoken", "oauthverifier",
        "state", "session", "sessionid", "sid", "password", "pass", "secret",
        "clientsecret", "apikey", "auth", "authorization", "credential", "signature", "sig",
        "xamzsignature", "xamzcredential", "xamzsecuritytoken",
        "xgoogsignature", "xgoogcredential"
    ]

    static func canPreview(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return previewSchemes.contains(scheme)
    }

    static func canRequestExternalApp(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), externalSchemes.contains(scheme) else { return false }
        return url.user == nil && url.password == nil
    }

    /// Only for stored browsing history. Navigation and browser handoff keep the original URL.
    static func historyURL(_ url: URL) -> URL? {
        guard canPreview(url), url.host?.isEmpty == false else { return nil }
        guard url.user != nil || url.password != nil || url.query != nil || url.fragment != nil else { return url }
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        components.user = nil
        components.password = nil
        if let items = components.percentEncodedQueryItems {
            let kept = items.filter { !isSensitiveHistoryName($0.name) }
            if kept.count != items.count { components.percentEncodedQueryItems = kept.isEmpty ? nil : kept }
        }
        if let fragment = components.fragment,
           fragment.split(whereSeparator: { "&?;#".contains($0) }).contains(where: { part in
               guard let equals = part.firstIndex(of: "=") else { return false }
               return isSensitiveHistoryName(String(part[..<equals]))
           }) {
            components.fragment = nil
        }
        return components.url
    }

    private static func isSensitiveHistoryName(_ name: String) -> Bool {
        let decoded = name.removingPercentEncoding ?? name
        let normalized = decoded.lowercased().filter { $0 != "-" && $0 != "_" }
        return sensitiveHistoryNames.contains(normalized)
    }

    static func normalizedURL(from input: String) -> URL? {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }

        if let url = URL(string: value), canPreview(url) {
            return url
        }

        if !value.contains("://"),
           let url = URL(string: "https://\(value)"),
           canPreview(url) {
            return url
        }

        return nil
    }
}
