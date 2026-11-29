import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A file host the admin may point a game at.
///
/// The app does **not** scrape these services and does not turn a share page into a direct file. It
/// detects the host, runs an honest reachability check, and (when possible) reads public metadata
/// such as the file name and declared size. The download itself stays manual: the admin opens the
/// link, resolves any captcha/wait, and gets the real file URL.
public enum HostSource: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case mediafire
    case oneFichier
    case mega
    case googleDrive
    case generic

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .mediafire: return "MediaFire"
        case .oneFichier: return "1Fichier"
        case .mega: return "MEGA"
        case .googleDrive: return "Google Drive"
        case .generic: return "Servidor genérico"
        }
    }

    /// Host that must answer for the link to be reachable.
    public var canonicalHost: String? {
        switch self {
        case .mediafire: return "www.mediafire.com"
        case .oneFichier: return "1fichier.com"
        case .mega: return "mega.nz"
        case .googleDrive: return "drive.google.com"
        case .generic: return nil
        }
    }

    /// True when the service needs human interaction (captcha, queue, browser decryption) before a
    /// direct file URL exists. The app says so instead of pretending it can download automatically.
    public var requiresManualStep: Bool {
        switch self {
        case .mediafire, .oneFichier, .mega, .googleDrive: return true
        case .generic: return false
        }
    }

    public var manualStepNote: String {
        switch self {
        case .mediafire:
            return "O MediaFire exige abrir o link no navegador e tocar em Download. Copie o endereço final do arquivo para o campo do .pkg."
        case .oneFichier:
            return "O 1Fichier aplica fila de espera e captcha. Abra o link, aguarde e copie a URL direta do arquivo."
        case .mega:
            return "O MEGA criptografa no navegador: o link começa com # e a chave vem depois. Use o app do MEGA para baixar; a transferência direta não é suportada."
        case .googleDrive:
            return "O Google Drive aceita link direto apenas em arquivos públicos. Use https://drive.google.com/uc?export=download&id=SEU_ID e verifique o tamanho."
        case .generic:
            return "Confirme no navegador que o link entrega o arquivo e copie a URL final para o campo do .pkg."
        }
    }

    /// Identifies the host of a URL, if any.
    public static func detect(from urlString: String) -> HostSource {
        guard let url = URL(string: urlString.trimmingCharacters(in: .whitespacesAndNewlines)),
              let host = url.host?.lowercased() else { return .generic }
        if host.hasSuffix("mediafire.com") { return .mediafire }
        if host.hasSuffix("1fichier.com") { return .oneFichier }
        if host.hasSuffix("mega.nz") || host.hasSuffix("mega.co.nz") { return .mega }
        if host.hasSuffix("drive.google.com") || host.hasSuffix("docs.google.com") { return .googleDrive }
        return .generic
    }
}

/// Reads public metadata from a host page (no login, no bypass).
public struct HostSourceInspector: Sendable {

    public struct Result: Sendable {
        public var status: PKGLinkStatus
        /// File name advertised by the page, when present.
        public var fileName: String?
        /// Size advertised by the page, parsed when possible.
        public var sizeText: String?
        public var host: HostSource
    }

    private let verifier: PKGLinkVerifier
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
        self.verifier = PKGLinkVerifier(session: session)
    }

    /// - Parameter acceptsSharePages: share pages are not `.pkg` URLs, so the strict `.pkg` rule of
    ///   `PKGLinkVerifier` is relaxed here and replaced by host detection.
    public func inspect(_ raw: String, acceptsSharePages: Bool = true) async -> Result {
        let host = HostSource.detect(from: raw)
        if acceptsSharePages, host != .generic {
            return await inspectSharePage(raw, host: host)
        }
        let status = await verifier.verify(raw)
        return Result(status: status, fileName: nil, sizeText: nil, host: host)
    }

    private func inspectSharePage(_ raw: String, host: HostSource) async -> Result {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), url.scheme?.lowercased() == "https" else {
            return Result(
                status: .rejected("O link precisa começar com https."),
                fileName: nil,
                sizeText: nil,
                host: host
            )
        }
        // The URL was already classified as this host; just make sure it still matches the family.
        guard HostSource.detect(from: trimmed) == host else {
            return Result(
                status: .rejected("O link não é do domínio \(host.displayName)."),
                fileName: nil,
                sizeText: nil,
                host: host
            )
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue("Mozilla/5.0 (iPhone)", forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return Result(status: .notChecked("Resposta inválida."), fileName: nil, sizeText: nil, host: host)
            }
            guard (200...299).contains(http.statusCode) else {
                let reason = http.statusCode == 404
                    ? "A página não existe mais (HTTP 404)."
                    : "O servidor respondeu HTTP \(http.statusCode)."
                return Result(status: .rejected(reason), fileName: nil, sizeText: nil, host: host)
            }
            let html = String(data: data.prefix(512 * 1024), encoding: .utf8) ?? ""
            let (name, size) = Self.parse(html: html, host: host)
            let detail = host.requiresManualStep
                ? "Página do \(host.displayName) responde. \(host.manualStepNote)"
                : "Página responde."
            return Result(
                status: .notChecked(detail),
                fileName: name,
                sizeText: size,
                host: host
            )
        } catch {
            return Result(
                status: .notChecked("Não foi possível abrir o link agora: \(error.localizedDescription)"),
                fileName: nil,
                sizeText: nil,
                host: host
            )
        }
    }

    /// Extracts obvious metadata from the page. Deliberately conservative: only values the page
    /// literally shows (title and a size next to a `.pkg` name).
    static func parse(html: String, host: HostSource) -> (name: String?, size: String?) {
        let name: String? = {
            if let range = html.range(of: "<title>(.*?)</title>", options: [.regularExpression, .caseInsensitive]) {
                let raw = String(html[range])
                    .replacingOccurrences(of: "<title>", with: "", options: .caseInsensitive)
                    .replacingOccurrences(of: "</title>", with: "", options: .caseInsensitive)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return raw.isEmpty ? nil : raw
            }
            return nil
        }()

        let size: String? = {
            // e.g. "1.2 GB" or "700 MB" anywhere in the page.
            let pattern = "([0-9]+(?:[.,][0-9]+)?)\\s?(GB|MB|KB)"
            guard let range = html.range(of: pattern, options: [.regularExpression, .caseInsensitive]) else {
                return nil
            }
            return String(html[range]).replacingOccurrences(of: " ", with: "")
        }()
        return (name, size)
    }
}
