import CryptoKit
import Darwin
import Foundation
import Security

public enum ServerTLSError: Error, LocalizedError, Sendable {
    case pkcs12GenerationFailed(String)
    case pkcs12ImportFailed(OSStatus)
    case missingIdentity
    case certificateExtractionFailed

    public var errorDescription: String? {
        switch self {
        case let .pkcs12GenerationFailed(detail):
            return "Failed to generate local LAN TLS certificate: \(detail)"
        case let .pkcs12ImportFailed(status):
            return "Failed to import PKCS#12 TLS identity (OSStatus \(status))"
        case .missingIdentity:
            return "PKCS#12 archive did not contain a valid TLS identity"
        case .certificateExtractionFailed:
            return "Could not extract certificate from TLS identity"
        }
    }
}

/// Loaded TLS identity plus the SHA-256 fingerprint of its leaf DER certificate for client certificate pinning.
public struct LoadedTLSIdentity: @unchecked Sendable {
    public let secIdentity: sec_identity_t
    public let certificateSHA256: String
    public let pkcs12URL: URL

    public init(secIdentity: sec_identity_t, certificateSHA256: String, pkcs12URL: URL) {
        self.secIdentity = secIdentity
        self.certificateSHA256 = certificateSHA256
        self.pkcs12URL = pkcs12URL
    }
}

public enum ServerTLSIdentityLoader {
    public static func workspaceTLSDirectory(workspaceRoot: URL) -> URL {
        workspaceRoot.appendingPathComponent(".tls", isDirectory: true)
    }

    public static func savedWorkspaceFingerprint(workspaceRoot: URL) -> String? {
        let url = workspaceTLSDirectory(workspaceRoot: workspaceRoot).appendingPathComponent("lan-server.sha256")
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let hex = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return hex.count == 64 ? hex : nil
    }

    /// Loads an existing PKCS#12 identity into process memory (`kSecImportToMemoryOnly` on macOS 15+)
    /// so TLS handshakes never write to the login keychain or block on ACL dialogs across rebuilds.
    public static func loadPKCS12(at url: URL, password: String) throws -> LoadedTLSIdentity {
        let data = try Data(contentsOf: url)
        var options: [String: Any] = [kSecImportExportPassphrase as String: password]
        if #available(macOS 15.0, *) {
            options[kSecImportToMemoryOnly as String] = true
        }
        var rawItems: CFArray?
        let status = SecPKCS12Import(data as CFData, options as CFDictionary, &rawItems)
        guard status == errSecSuccess else {
            throw ServerTLSError.pkcs12ImportFailed(status)
        }
        guard let items = rawItems as? [[String: Any]],
              let first = items.first,
              let identityRef = first[kSecImportItemIdentity as String] else {
            throw ServerTLSError.missingIdentity
        }
        let rawIdentity = identityRef as! SecIdentity
        guard let nwIdentity = sec_identity_create(rawIdentity) else {
            throw ServerTLSError.missingIdentity
        }

        var certRef: SecCertificate?
        guard SecIdentityCopyCertificate(rawIdentity, &certRef) == errSecSuccess, let certRef else {
            throw ServerTLSError.certificateExtractionFailed
        }
        let certDER = SecCertificateCopyData(certRef) as Data
        let sha256 = SHA256.hash(data: certDER).map { String(format: "%02x", $0) }.joined()
        return LoadedTLSIdentity(secIdentity: nwIdentity, certificateSHA256: sha256, pkcs12URL: url)
    }

    /// Loads or generates a persistent self-signed RSA-2048 TLS identity stored under `<workspaceRoot>/.tls/`.
    /// Permissions are restricted to owner-only (`0700` dir, `0600` files).
    public static func ensureWorkspaceSelfSignedIdentity(
        workspaceRoot: URL,
        extraIPAddresses: [String] = []
    ) throws -> LoadedTLSIdentity {
        let fm = FileManager.default
        let tlsDir = workspaceTLSDirectory(workspaceRoot: workspaceRoot)
        try fm.createDirectory(at: tlsDir, withIntermediateDirectories: true)
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tlsDir.path)

        let p12URL = tlsDir.appendingPathComponent("lan-server.p12")
        let passURL = tlsDir.appendingPathComponent("lan-server.pass")
        let shaURL = tlsDir.appendingPathComponent("lan-server.sha256")

        if fm.fileExists(atPath: p12URL.path),
           let password = try? String(contentsOf: passURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           !password.isEmpty,
           let loaded = try? loadPKCS12(at: p12URL, password: password) {
            try? loaded.certificateSHA256.write(to: shaURL, atomically: true, encoding: .utf8)
            return loaded
        }

        let passwordBytes = SymmetricKey(size: .bits192).withUnsafeBytes { Data($0) }
        let password = passwordBytes.map { String(format: "%02x", $0) }.joined()

        let keyURL = tlsDir.appendingPathComponent("lan-server.key")
        let certURL = tlsDir.appendingPathComponent("lan-server.crt")
        let confURL = tlsDir.appendingPathComponent("openssl.cnf")
        defer {
            try? fm.removeItem(at: keyURL)
            try? fm.removeItem(at: confURL)
        }

        var sanEntries = ["DNS:localhost", "IP:127.0.0.1"]
        let detectedIPs = Set(activeLocalIPv4Addresses() + extraIPAddresses)
        for ip in detectedIPs.sorted() where ip != "127.0.0.1" {
            sanEntries.append("IP:\(ip)")
        }

        let opensslConfig = """
        [req]
        default_bits = 2048
        prompt = no
        default_md = sha256
        distinguished_name = dn
        x509_extensions = v3_req

        [dn]
        CN = Sonook Local Server

        [v3_req]
        basicConstraints = CA:FALSE
        keyUsage = digitalSignature, keyEncipherment
        extendedKeyUsage = serverAuth
        subjectAltName = \(sanEntries.joined(separator: ","))
        """
        try opensslConfig.write(to: confURL, atomically: true, encoding: .utf8)

        try runOpenSSL([
            "req", "-x509", "-newkey", "rsa:2048",
            "-nodes", "-days", "825",
            "-keyout", keyURL.path,
            "-out", certURL.path,
            "-config", confURL.path
        ])
        try runOpenSSL([
            "pkcs12", "-export",
            "-inkey", keyURL.path,
            "-in", certURL.path,
            "-out", p12URL.path,
            "-passout", "pass:\(password)"
        ])

        try password.write(to: passURL, atomically: true, encoding: .utf8)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: p12URL.path)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: passURL.path)
        try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: certURL.path)

        let loaded = try loadPKCS12(at: p12URL, password: password)
        try loaded.certificateSHA256.write(to: shaURL, atomically: true, encoding: .utf8)
        return loaded
    }

    private static func runOpenSSL(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        process.arguments = arguments
        let stderrPipe = Pipe()
        process.standardError = stderrPipe
        process.standardOutput = Pipe()
        try process.run()
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            let message = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw ServerTLSError.pkcs12GenerationFailed(message.isEmpty ? "exit \(process.terminationStatus)" : message)
        }
    }

    private static func activeLocalIPv4Addresses() -> [String] {
        var addresses: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return addresses }
        defer { freeifaddrs(first) }

        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            defer { ptr = current.pointee.ifa_next }
            guard let addr = current.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                let utf8Bytes = host.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
                let text = String(decoding: utf8Bytes, as: UTF8.self)
                if !text.hasPrefix("169.254.") {
                    addresses.append(text)
                }
            }
        }
        return addresses
    }
}
