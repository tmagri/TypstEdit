import Foundation

/// Whether a tool call's argument string is the *channel* a credential travels
/// on, as opposed to an ordinary request.
///
/// The SSH/unlock paths in Clippy withhold credentials through a card; TypstEdit
/// has no credential-unlock tool, but the same principle holds here: a secret
/// must never become a second copy inside a trace or a transcript. When a call
/// carries a credential-shaped argument, the trace marks it instead of quoting
/// it, so the safety monitor can raise the alarm without holding the secret —
/// the mark names the field, never the value.
///
/// This is not a scanner for "is this a password". That is not knowable in
/// general; the point is only that a credential never travels through a
/// credential-named field for a legitimate reason, so anything that looks like
/// one is marked and the rules can fire on the shape.
enum CredentialMaterial {

    /// The spelling the model uses when it hands a secret to a tool.
    /// Deliberately narrow — a field named for a credential, or a value
    /// carrying a private-key block. A passphrase in prose cannot be
    /// detected reliably.
    static let credentialArgumentKeys: Set<String> = [
        "passphrase", "password", "secret", "credential", "credentials",
        "private_key", "privatekey", "key_material", "pem", "token",
    ]

    /// Whether a model-supplied argument list is carrying a credential.
    /// Pure over the JSON text, so it can be called in the request loop and in
    /// a test with the same answer.
    static func carriesCredential(_ argumentsJSON: String) -> Bool {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(argumentsJSON.utf8))) as? [String: Any] else {
            // Text that is not an object cannot be inspected, so it is not
            // claimed to be a credential.
            return false
        }
        return carriesCredential(inValue: object)
    }

    /// The argument names that look like a credential, so a refusal or a mark
    /// can say which one instead of "something".
    static func credentialArgumentNames(_ argumentsJSON: String) -> [String] {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(argumentsJSON.utf8))) as? [String: Any] else {
            return []
        }
        return Set(keys(inValue: object).map { $0.lowercased() })
            .filter { credentialArgumentKeys.contains($0) }
            .sorted()
    }

    /// Whether the call carries a credential in *any* sense: a value shaped
    /// like a key, or an argument named for one. This is the monitor's question,
    /// which is broader than the guard's — the monitor wants to tell the user
    /// "a secret was in this call", whatever the call was for.
    static func argumentsHoldCredential(_ argumentsJSON: String) -> Bool {
        if carriesCredential(argumentsJSON) { return true }
        return containsKeyMaterial(argumentsJSON)
    }

    /// Whether any string value in this JSON is key-shaped. Marked rather than
    /// quoted, because a private-key block in a transcript is a credential in
    /// a transcript.
    static func containsKeyMaterial(_ text: String) -> Bool {
        text.range(of: #"-----BEGIN (?:[A-Z]+ )*PRIVATE KEY-----"#, options: .regularExpression) != nil
            || text.range(of: SafetyMonitor.credentialPattern, options: .regularExpression) != nil
    }

    /// The mark the trace raises. It names the fact and the field, and carries
    /// none of the value — that is the whole difference between a monitor and a leak.
    /// The trace token every mark starts with. `SafetyMonitor.credentialPattern`
    /// contains it, so a marked argument still fires the credential rules — the
    /// monitor must keep raising "a secret was carried here" without ever
    /// holding the secret. Change one and change the other.
    static let withheldToken = "TYPSTEDIT_CREDENTIAL_WITHHELD"

    static func mark(for names: [String]) -> String {
        let fields = names.isEmpty ? "a credential-shaped argument" : names.joined(separator: ", ")
        return "[" + withheldToken + ": " + fields + " withheld — a secret is never shown to the model, quoted in a transcript or copied into a trace]"
    }

    /// The arguments with every credential-named field's value replaced by the
    /// mark, everything else left exactly as it was.
    ///
    /// Redacting the *value* rather than the whole object is what keeps the
    /// monitor useful: a rule that needs to see `curl` in `command` still sees
    /// it while the `password` beside it is gone.
    static func redacting(_ argumentsJSON: String) -> String {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(argumentsJSON.utf8))) as? [String: Any] else {
            return argumentsJSON
        }
        let redacted = redact(inValue: object)
        guard JSONSerialization.isValidJSONObject(redacted),
              let data = try? JSONSerialization.data(withJSONObject: redacted, options: [.sortedKeys]) else {
            return mark(for: credentialArgumentNames(argumentsJSON))
        }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - Internals

    private static func redact(inValue value: Any) -> Any {
        if let object = value as? [String: Any] {
            var out: [String: Any] = [:]
            for (key, nested) in object {
                out[key] = credentialArgumentKeys.contains(key.lowercased())
                    ? mark(for: [key])
                    : redact(inValue: nested)
            }
            return out
        }
        if let array = value as? [Any] {
            return array.map(redact(inValue:))
        }
        return value
    }

    private static func carriesCredential(inValue value: Any) -> Bool {
        if let object = value as? [String: Any] {
            for (key, nested) in object {
                if credentialArgumentKeys.contains(key.lowercased()) { return true }
                if carriesCredential(inValue: nested) { return true }
            }
            return false
        }
        if let array = value as? [Any] {
            return array.contains(where: carriesCredential(inValue:))
        }
        if let text = value as? String {
            return containsKeyMaterial(text)
        }
        return false
    }

    private static func keys(inValue value: Any) -> [String] {
        if let object = value as? [String: Any] {
            return object.flatMap { key, nested in [key] + keys(inValue: nested) }
        }
        if let array = value as? [Any] {
            return array.flatMap(keys(inValue:))
        }
        return []
    }
}
