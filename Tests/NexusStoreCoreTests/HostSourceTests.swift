import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import NexusStoreCore

/// MediaFire / 1Fichier / MEGA / Drive support: the app must recognise the host, open the page,
/// and never claim a share page is a verified file.
final class HostSourceTests: XCTestCase {

    final class Stub: URLProtocol {
        nonisolated(unsafe) static var handler: ((URLRequest) -> (Int, [String: String], Data))?
        nonisolated(unsafe) static var requests: [URL] = []
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            if let url = request.url { Self.requests.append(url) }
            guard let handler = Self.handler else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            let (status, headers, data) = handler(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    private var session: URLSession!

    override func setUpWithError() throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Stub.self]
        session = URLSession(configuration: configuration)
        Stub.handler = nil
        Stub.requests = []
    }

    override func tearDownWithError() throws { Stub.handler = nil }

    // MARK: - Detection

    func testHostDetection() {
        XCTAssertEqual(HostSource.detect(from: "https://www.mediafire.com/file/abc123/game.pkg/file"), .mediafire)
        XCTAssertEqual(HostSource.detect(from: "https://1fichier.com/?xyz987"), .oneFichier)
        XCTAssertEqual(HostSource.detect(from: "https://mega.nz/file/abc#key"), .mega)
        XCTAssertEqual(HostSource.detect(from: "https://drive.google.com/uc?export=download&id=1abc"), .googleDrive)
        XCTAssertEqual(HostSource.detect(from: "https://cdn.mysite.com/jogo.pkg"), .generic)
        XCTAssertEqual(HostSource.detect(from: "não é url"), .generic)
    }

    func testEveryShareHostIsFlaggedAsManual() {
        for host in [HostSource.mediafire, .oneFichier, .mega, .googleDrive] {
            XCTAssertTrue(host.requiresManualStep, "\(host) exige passo manual")
            XCTAssertFalse(host.manualStepNote.isEmpty)
        }
        XCTAssertFalse(HostSource.generic.requiresManualStep)
    }

    // MARK: - Inspection

    func testMediaFirePageIsReachableButNeverVerified() async {
        let html = "<html><head><title>SEKIRO_PS4.pkg - MediaFire</title></head><body>12.5 GB</body></html>"
        Stub.handler = { request in
            XCTAssertEqual(request.url?.host, "www.mediafire.com")
            return (200, ["Content-Type": "text/html"], Data(html.utf8))
        }
        let result = await HostSourceInspector(session: session)
            .inspect("https://www.mediafire.com/file/abc/game.pkg/file")

        XCTAssertEqual(result.host, .mediafire)
        XCTAssertFalse(result.status.isVerified, "página de compartilhamento não é arquivo verificado")
        XCTAssertTrue(result.status.isRecognisedSharePage)
        XCTAssertEqual(result.fileName, "SEKIRO_PS4.pkg - MediaFire")
        XCTAssertEqual(result.sizeText, "12.5GB")
        XCTAssertTrue(result.status.detail.contains("MediaFire"))
    }

    func testOneFichierLinkIsOpenedAndExplained() async {
        Stub.handler = { _ in (200, ["Content-Type": "text/html"], Data("<title>Jogo</title>".utf8)) }
        let result = await HostSourceInspector(session: session).inspect("https://1fichier.com/?abc")
        XCTAssertEqual(result.host, .oneFichier)
        XCTAssertTrue(result.status.detail.contains("1Fichier"))
        XCTAssertTrue(result.status.detail.lowercased().contains("fila") || result.status.detail.lowercased().contains("captcha"))
    }

    func testMissingSharePageIsRejected() async {
        Stub.handler = { _ in (404, [:], Data()) }
        let result = await HostSourceInspector(session: session).inspect("https://www.mediafire.com/file/naoexiste/x.pkg/file")
        if case .rejected(let reason) = result.status {
            XCTAssertTrue(reason.contains("404"))
        } else {
            XCTFail("esperado rejected, veio \(result.status)")
        }
    }

    func testDirectFileStillUsesTheStrictVerifier() async {
        Stub.handler = { _ in (200, ["Content-Type": "application/octet-stream", "Content-Length": "4294967296"], Data()) }
        let result = await HostSourceInspector(session: session).inspect("https://cdn.example.com/jogo.pkg")
        XCTAssertEqual(result.host, .generic)
        XCTAssertTrue(result.status.isVerified, "arquivo direto continua verificado de verdade")
    }

    func testHTTPShareLinkIsRejectedWithoutRequest() async {
        let result = await HostSourceInspector(session: session).inspect("http://www.mediafire.com/file/abc/x.pkg/file")
        XCTAssertFalse(result.status.isVerified)
        XCTAssertTrue(Stub.requests.isEmpty)
    }

    // MARK: - Approval rules

    func testCandidateWithRecognisedSharePageCanBeApproved() {
        var candidate = CatalogCandidate(title: "Sekiro", categories: ["acao"], sizeText: "12 GB")
        candidate.downloadURLString = "https://www.mediafire.com/file/abc/sekiro.pkg/file"
        candidate.hostSource = .mediafire
        candidate.pkgStatus = .notChecked(HostSource.mediafire.manualStepNote)
        XCTAssertTrue(candidate.isReady, "link de hospedagem reconhecido não deve bloquear o cadastro")
    }

    func testCandidateWithUncheckedRandomLinkStaysBlocked() {
        var candidate = CatalogCandidate(title: "Sekiro", categories: ["acao"], sizeText: "12 GB")
        candidate.downloadURLString = "https://site-aleatorio.test/x.pkg"
        candidate.pkgStatus = .notChecked("nunca testado")
        XCTAssertFalse(candidate.pkgStatus.isRecognisedSharePage,
                       "um link qualquer não pode se passar por hospedagem reconhecida")
        XCTAssertFalse(candidate.isReady)
    }

    func testOnlyRealHostNotesCountAsRecognised() {
        XCTAssertTrue(PKGLinkStatus.notChecked(HostSource.mediafire.manualStepNote).isRecognisedSharePage)
        XCTAssertTrue(PKGLinkStatus.notChecked(HostSource.oneFichier.manualStepNote).isRecognisedSharePage)
        XCTAssertFalse(PKGLinkStatus.notChecked("Verificação automática desativada nos ajustes.").isRecognisedSharePage)
        XCTAssertFalse(PKGLinkStatus.notChecked("").isRecognisedSharePage)
    }

    func testVerifiedDirectLinkStillCounts() {
        var candidate = CatalogCandidate(title: "Bloodborne", categories: ["acao"], sizeText: "30 GB")
        candidate.downloadURLString = "https://cdn.example.com/b.pkg"
        candidate.pkgStatus = .verified(byteCount: 32_212_254_720, contentType: "application/octet-stream")
        XCTAssertTrue(candidate.isReady)
    }
}
