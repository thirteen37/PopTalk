import Testing
@testable import PoptalkCore

// Fake keys in the right shape (#178). Each is split so no literal in the repo looks like a live key to a secret scanner.
private let aws = "AKIA" + "IOSFODNN7EXAMPLE"  // AWS's documented example key ID
private let stripe = "sk_" + "live_" + "FAKEfake0000FAKEfake0000"
private let openai = "sk-" + "proj-" + "FAKEfake0000FAKEfake0000FAKE"
private let github = "gh" + "p_" + String(repeating: "Fake0", count: 8)
private let githubPAT = "github_" + "pat_" + "11FAKE0000" + String(repeating: "x", count: 30)
private let google = "AI" + "za" + "SyFAKEfake0000FAKEfake0000FAKEfake0"
private let slack = "xo" + "xb-" + "0000000000-FAKEfake0000"
private let jwt = "eyJhbGciOiJIUzI1NiJ9" + "." + "eyJzdWIiOiJ0ZXN0In0" + "." + "ZmFrZXNpZ25hdHVyZQ"
private let R = SecretRedactor.placeholder

private func redact(_ s: String) -> String { SecretRedactor.redact(s) }

@Test func apiKeysAndTokensAreRedacted() {
    for key in [aws, stripe, openai, github, githubPAT, google, slack, jwt] {
        #expect(redact("use \(key) here") == "use \(R) here", "\(key)")
    }
    #expect(redact("curl -H 'Authorization: Bearer FAKEfake0000FAKEfake0000'") == "curl -H 'Authorization: Bearer \(R)'")
}

@Test func privateKeyBlocksAreRedacted() {
    let pem = "-----BEGIN RSA PRIVATE KEY-----\nMIIEfakeFAKEfake\nfakeFAKE==\n-----END RSA PRIVATE KEY-----"
    #expect(redact("key:\n\(pem)\nnext line") == "key:\n\(R)\nnext line")
    // Cut off by the nearby-text or OCR budget: redacted to the end.
    #expect(redact("see\n-----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaC1rZXktdjEFAKE") == "see\n\(R)")
    // Public material stays.
    let cert = "-----BEGIN CERTIFICATE-----\nMIIBfake\n-----END CERTIFICATE-----"
    #expect(redact(cert) == cert)
}

@Test func passwordPairsAreRedacted() {
    #expect(redact("password=hunter2") == "password=\(R)")
    #expect(redact("DB_PASSWORD=\"correct horse\"") == "DB_PASSWORD=\"\(R)\"")
    #expect(redact(#"{"passwd": "s3cret!", "user": "admin"}"#) == #"{"passwd": "\#(R)", "user": "admin"}"#)
    #expect(redact("let password = \"hunter2\"") == "let password = \"\(R)\"")
    #expect(redact("Password: hunter2") == "Password: \(R)")
    #expect(redact("client_secret=AbCdEf123") == "client_secret=\(R)")
    #expect(redact("x-api-key: abcd1234efgh") == "x-api-key: \(R)")
    #expect(redact("https://example.com/feed?token=abc123&page=2") == "https://example.com/feed?token=\(R)&page=2")
}

@Test func urlCredentialsAndSignaturesAreRedacted() {
    #expect(redact("https://admin:hunter2@db.example.com/app") == "https://admin:\(R)@db.example.com/app")
    #expect(redact("postgres://app:p4ss@localhost:5432/main") == "postgres://app:\(R)@localhost:5432/main")
    #expect(redact("https://files.example.net/a.png?se=2026-12-31&sig=AbC123%2Bxyz%3D&sp=r")
        == "https://files.example.net/a.png?se=2026-12-31&sig=\(R)&sp=r")
    #expect(redact("https://bucket.s3.amazonaws.com/f?X-Amz-Date=20261208&X-Amz-Signature=0123abcdfake")
        == "https://bucket.s3.amazonaws.com/f?X-Amz-Date=20261208&X-Amz-Signature=\(R)")
}

@Test func secretExportLinesAreRedacted() {
    #expect(redact("export STRIPE_KEY=not a real one\nls") == "export STRIPE_KEY=\(R)\nls")
    #expect(redact("  export GITHUB_TOKEN=abc") == "  export GITHUB_TOKEN=\(R)")
    #expect(redact("export AWS_SECRET_ACCESS_KEY=\"fake/Fake+fake\"") == "export AWS_SECRET_ACCESS_KEY=\(R)")
    for line in ["export PATH=/usr/local/bin:$PATH", "export KEYBOARD_LAYOUT=us", "export EDITOR=vim"] {
        #expect(redact(line) == line)
    }
}

@Test func ibansWithAValidChecksumAreRedacted() {
    #expect(redact("Pay to DE89 3704 0044 0532 0130 00 by Friday") == "Pay to \(R) by Friday")
    #expect(redact("IBAN GB82WEST12345698765432.") == "IBAN \(R).")
    #expect(redact("DE88 3704 0044 0532 0130 00") == "DE88 3704 0044 0532 0130 00")  // bad check digits
}

@Test func ordinaryTextIsUntouched() {
    for s in [
        "Let's ship the Kubernetes PR for FluidAudio on Friday.",
        "PoptalkCore TermExtractor skip_test_cases sk-learn ghp_short xoxb AKIA max_tokens=512",
        "commit 179110c4e1f2a3b4c5d6e7f8091a2b3c4d5e6f70 and 3E4F44ED-EBFD-4667-957F-D016D19EC259",
        "https://github.com/owner/repo/pull/42?tab=files https://example.com:8080/path git@github.com:owner/repo.git",
        "mailto:someone@example.com https://user@example.com/",
        "func checkPassword(_ password: String) -> Bool { if password.isEmpty { return false } }",
        "let password = readLine()", "password = \"\"", "if password==input {", "Forgot password?", "Password:",
        "token: String", "secret: true", "The secret is out.", "passwordField.stringValue = value",
        "ISO 8601 and AB12 CDEF GHIJ KLMN",
    ] {
        #expect(redact(s) == s, "\(s)")
    }
}

@Test func snapshotRedactsEverySourceAndKeepsTheCursor() {
    let field = "key \(openai) end"
    let snap = ScreenSnapshot(windowTitle: "token=abc123 - Notes", text: field + "\nnearby \(github)",
                              cursorOffset: field.utf16.count, fieldLength: field.utf16.count, ocrText: "ocr \(aws)")
    let r = snap.redacted()
    let newField = "key \(R) end"
    #expect(r.text == newField + "\nnearby \(R)")
    #expect(r.cursorOffset == newField.utf16.count)
    #expect(r.fieldLength == newField.utf16.count)
    #expect(r.ocrText == "ocr \(R)")
    #expect(r.windowTitle == "token=\(R) - Notes")
    // A cursor inside a secret lands after its placeholder; one before it doesn't move.
    #expect(ScreenSnapshot(text: "a \(openai)", cursorOffset: 5).redacted().cursorOffset == 2 + R.utf16.count)
    #expect(ScreenSnapshot(text: "a \(openai)", cursorOffset: 1).redacted().cursorOffset == 1)
    #expect(snap.redacted() == r && ScreenSnapshot(text: "plain").redacted() == ScreenSnapshot(text: "plain"))
}

@Test func redactedSecretsNeverBecomeBoostTerms() {
    let snap = ScreenSnapshot(text: "Set \(github) for FluidAudio").redacted()
    let terms = Pipeline.boostTerms(saved: [], context: snap).map(\.text)
    #expect(!terms.contains { $0.contains("Fake0") || $0.lowercased().contains("redacted") })
    #expect(terms.contains("FluidAudio"))
}
