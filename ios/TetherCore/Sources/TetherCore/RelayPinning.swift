#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

#if canImport(Security)
import Security

private final class RelayPinnedSessionDelegate: NSObject, URLSessionDelegate, @unchecked Sendable {
    private let pin: String

    init(pin: String) {
        self.pin = pin
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }

        guard let trust = challenge.protectionSpace.serverTrust,
              let certificate = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }

        let certificateDER = SecCertificateCopyData(certificate) as Data
        guard RelayPinning.pin(forCertificateDER: certificateDER) == pin else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }
}

private final class RelayPinSessionCache: @unchecked Sendable {
    static let shared = RelayPinSessionCache()

    private let lock = NSLock()
    private var sessions: [String: URLSession] = [:]

    func session(pin: String) -> URLSession {
        lock.lock()
        defer { lock.unlock() }
        if let session = sessions[pin] { return session }

        let session = URLSession(configuration: .default,
                                 delegate: RelayPinnedSessionDelegate(pin: pin),
                                 delegateQueue: nil)
        sessions[pin] = session
        return session
    }
}
#endif

/// Computes and enforces the relay's SHA-256 leaf-certificate pin.
public enum RelayPinning {
    /// Unpadded base64url SHA-256 digest of a certificate's DER encoding.
    public static func pin(forCertificateDER certificateDER: Data) -> String {
        Data(SHA256.hash(data: certificateDER)).base64URL()
    }

    #if canImport(Security)
    /// Uses system trust when no pin is configured; otherwise reuses a session bound to that leaf pin.
    public static func session(pin: String?) -> URLSession {
        guard let pin else { return .shared }
        return RelayPinSessionCache.shared.session(pin: pin)
    }
    #endif
}
