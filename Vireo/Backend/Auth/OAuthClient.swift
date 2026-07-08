import Foundation

/// The app's embedded OAuth client — read at runtime from a **gitignored**
/// bundled `oauth-client.json` (copy `oauth-client.example.json` and fill in).
///
/// Keeping it out of source means the secret never lands in the public repo,
/// and the build doesn't depend on the file existing: if it's absent or still a
/// placeholder, `embedded` is nil and per-server config (Settings → Servers) is
/// used instead. See OAUTH.md.
enum OAuthClient {
    private struct Credentials: Decodable { let clientID: String; let clientSecret: String }

    static let embedded: (id: String, secret: String)? = {
        guard let url = Bundle.main.url(forResource: "oauth-client", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let creds = try? JSONDecoder().decode(Credentials.self, from: data),
              !creds.clientID.isEmpty, !creds.clientID.contains("YOUR_") else { return nil }
        return (creds.clientID, creds.clientSecret)
    }()
}
