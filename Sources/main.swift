// secret — Touch ID–gated secrets stored in the macOS login keychain.
//
// Items are created by this binary, so the keychain's ACL trusts only this
// (code-signed) binary. Any other app reading them gets a macOS password dialog;
// this binary itself requires Touch ID (or your login password) before every
// operation that reveals or changes a secret.

import Darwin
import Foundation
import LocalAuthentication
import Security

let service = "touchid-secrets"

let usage = """
    usage:
      secret list                          list stored secret names
      secret get NAME                      print a secret
      secret set NAME                      store a secret (prompts, or reads stdin)
      secret delete NAME                   delete a secret
      secret env NAME...                   print `export NAME='…'` lines for eval
      secret exec [NAME...] -- CMD [ARGS]  run CMD with NAMEs in its environment and
                                           {NAME} placeholders in ARGS replaced
                                           ({{ and }} for literal braces)
      secret import FILE                   import KEY=value lines from an env file

    """

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("secret: \(message)\n".utf8))
    exit(1)
}

func describe(_ status: OSStatus) -> String {
    (SecCopyErrorMessageString(status, nil) as String?) ?? "OSStatus \(status)"
}

func isValidName(_ name: String) -> Bool {
    name.first.map { $0 == "_" || ($0.isASCII && $0.isLetter) } == true
        && name.allSatisfy { $0 == "_" || ($0.isASCII && ($0.isLetter || $0.isNumber)) }
}

func validate(_ name: String) {
    if !isValidName(name) { fail("invalid name '\(name)' (use letters, digits and underscores)") }
}

// MARK: - Authentication

func authenticate(_ reason: String) async {
    let context = LAContext()
    var error: NSError?
    // .deviceOwnerAuthentication = Touch ID, falling back to the login password
    // (e.g. when the lid is closed or no fingerprint is enrolled).
    guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
        fail("authentication unavailable: \(error?.localizedDescription ?? "unknown error")")
    }
    do {
        _ = try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
    } catch {
        fail("authentication failed: \(error.localizedDescription)")
    }
}

// MARK: - Keychain

func query(_ name: String? = nil) -> [String: Any] {
    var query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service,
    ]
    if let name { query[kSecAttrAccount as String] = name }
    return query
}

func names() -> [String] {
    var q = query()
    q[kSecReturnAttributes as String] = true
    q[kSecMatchLimit as String] = kSecMatchLimitAll
    var result: CFTypeRef?
    let status = SecItemCopyMatching(q as CFDictionary, &result)
    if status == errSecItemNotFound { return [] }
    guard status == errSecSuccess, let items = result as? [[String: Any]] else {
        fail("could not list secrets: \(describe(status))")
    }
    return items.compactMap { $0[kSecAttrAccount as String] as? String }.sorted()
}

/// Fails before any Touch ID prompt if a requested secret doesn't exist.
/// Listing names doesn't read secret data, so it needs no authentication.
func requireExisting(_ requested: [String]) {
    let stored = Set(names())
    let missing = requested.filter { !stored.contains($0) }
    if !missing.isEmpty {
        fail("no secret named \(missing.map { "'\($0)'" }.joined(separator: ", "))")
    }
}

func read(_ name: String) -> String {
    var q = query(name)
    q[kSecReturnData as String] = true
    q[kSecMatchLimit as String] = kSecMatchLimitOne
    var result: CFTypeRef?
    let status = SecItemCopyMatching(q as CFDictionary, &result)
    if status == errSecItemNotFound { fail("no secret named '\(name)'") }
    guard status == errSecSuccess, let data = result as? Data,
        let value = String(data: data, encoding: .utf8)
    else { fail("could not read '\(name)': \(describe(status))") }
    return value
}

func store(_ name: String, _ value: String) {
    let attributes: [String: Any] = [
        kSecValueData as String: Data(value.utf8),
        kSecAttrLabel as String: "\(service): \(name)",
    ]
    var status = SecItemUpdate(query(name) as CFDictionary, attributes as CFDictionary)
    if status == errSecItemNotFound {
        status = SecItemAdd(query(name).merging(attributes) { $1 } as CFDictionary, nil)
    }
    guard status == errSecSuccess else { fail("could not store '\(name)': \(describe(status))") }
}

func delete(_ name: String) {
    let status = SecItemDelete(query(name) as CFDictionary)
    if status == errSecItemNotFound { fail("no secret named '\(name)'") }
    guard status == errSecSuccess else { fail("could not delete '\(name)': \(describe(status))") }
}

// MARK: - Input

func readValue(for name: String) -> String {
    if isatty(STDIN_FILENO) != 0 {
        var buffer = [CChar](repeating: 0, count: 16384)
        defer { memset_s(&buffer, buffer.count, 0, buffer.count) }
        guard let line = readpassphrase("Value for \(name): ", &buffer, buffer.count, RPP_REQUIRE_TTY)
        else { fail("could not read value") }
        // readpassphrase silently truncates input that fills the buffer.
        if strlen(line) >= buffer.count - 1 {
            fail("value too long to type (16 KB max); pipe it in on stdin instead")
        }
        return String(cString: line)
    }
    // Piped input may be multi-line (e.g. a private key); drop one trailing newline.
    var value = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
    if value.hasSuffix("\n") { value.removeLast() }
    return value
}

/// Parses the part of an env-file line after `=`, following dotenv conventions:
/// 'single quotes' are literal, "double quotes" understand \n \t \r \" \\ \$ escapes,
/// and an unquoted value ends at a ` #` comment. Text after a closing quote is ignored.
/// Returns nil for an unterminated quote.
func parseEnvValue(_ raw: Substring) -> String? {
    let start = raw.drop(while: { $0 == " " || $0 == "\t" })
    guard let quote = start.first, quote == "'" || quote == "\"" else {
        var value = String(raw)
        if let comment = [" #", "\t#"].compactMap({ value.range(of: $0) }).min(by: { $0.lowerBound < $1.lowerBound }) {
            value = String(value[..<comment.lowerBound])
        }
        return value.trimmingCharacters(in: .whitespaces)
    }
    var value = ""
    var escaped = false
    for char in start.dropFirst() {
        if escaped {
            switch char {
            case "n": value.append("\n")
            case "t": value.append("\t")
            case "r": value.append("\r")
            case "\"", "\\", "$": value.append(char)
            default: value.append("\\"); value.append(char)
            }
            escaped = false
        } else if char == "\\" && quote == "\"" {
            escaped = true
        } else if char == quote {
            return value
        } else {
            value.append(char)
        }
    }
    return nil
}

/// Parses `KEY=value` / `export KEY=value` lines (see `parseEnvValue` for quoting).
/// Never echoes values: problem lines are reported by line number only.
func parseEnvFile(_ path: String) -> [(String, String)] {
    guard let contents = try? String(contentsOfFile: path, encoding: .utf8) else {
        fail("could not read \(path)")
    }
    var entries: [(String, String)] = []
    for (index, rawLine) in contents.components(separatedBy: .newlines).enumerated() {
        var line = rawLine.trimmingCharacters(in: .whitespaces)
        if line.isEmpty || line.hasPrefix("#") { continue }
        if line.hasPrefix("export ") { line = String(line.dropFirst(7)) }
        guard let equals = line.firstIndex(of: "=") else {
            FileHandle.standardError.write(Data("secret: skipping line \(index + 1): no '='\n".utf8))
            continue
        }
        let name = line[..<equals].trimmingCharacters(in: .whitespaces)
        validate(name)
        guard let value = parseEnvValue(line[line.index(after: equals)...]) else {
            fail("line \(index + 1): unterminated quote (multi-line values aren't supported; use `secret set \(name)` with stdin)")
        }
        if value.isEmpty {
            FileHandle.standardError.write(Data("secret: skipping line \(index + 1): empty value\n".utf8))
            continue
        }
        entries.append((name, value))
    }
    return entries
}

/// Replaces each `{NAME}` (NAME a valid secret name) with `resolve(NAME)`.
/// `{{` and `}}` produce literal braces; other brace text (`{}`, `{a: .b}`) is left alone.
func expandPlaceholders(_ arg: String, _ resolve: (String) -> String) -> String {
    var result = ""
    var i = arg.startIndex
    while i < arg.endIndex {
        let char = arg[i]
        let next = arg.index(after: i)
        if char == "{" || char == "}", next < arg.endIndex, arg[next] == char {
            result.append(char)
            i = arg.index(after: next)
            continue
        }
        if char == "{", let close = arg[next...].firstIndex(of: "}"), isValidName(String(arg[next..<close])) {
            result += resolve(String(arg[next..<close]))
            i = arg.index(after: close)
            continue
        }
        result.append(char)
        i = next
    }
    return result
}

func shellQuote(_ value: String) -> String {
    "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

// MARK: - Commands

var args = Array(CommandLine.arguments.dropFirst())
guard let command = args.first else {
    FileHandle.standardError.write(Data(usage.utf8))
    exit(2)
}
args.removeFirst()

func requireArgs(_ count: Int) {
    if args.count != count {
        FileHandle.standardError.write(Data(usage.utf8))
        exit(2)
    }
}

switch command {
case "list", "ls":
    requireArgs(0)
    names().forEach { print($0) }

case "get":
    requireArgs(1)
    let name = args[0]
    requireExisting([name])
    await authenticate("read \(name)")
    let value = read(name)
    FileHandle.standardOutput.write(Data((isatty(STDOUT_FILENO) != 0 ? value + "\n" : value).utf8))

case "set":
    requireArgs(1)
    let name = args[0]
    validate(name)
    let value = readValue(for: name)
    if value.isEmpty { fail("refusing to store an empty value") }
    await authenticate("store \(name)")
    store(name, value)

case "delete", "rm":
    requireArgs(1)
    let name = args[0]
    requireExisting([name])
    await authenticate("delete \(name)")
    delete(name)

case "env":
    if args.isEmpty { requireArgs(1) }
    args.forEach(validate)
    requireExisting(args)
    await authenticate("read \(args.joined(separator: ", "))")
    for name in args { print("export \(name)=\(shellQuote(read(name)))") }

case "exec":
    guard let separator = args.firstIndex(of: "--"), separator < args.count - 1 else {
        fail("usage: secret exec [NAME...] -- CMD [ARGS]")
    }
    let envNames = Array(args[..<separator])
    envNames.forEach(validate)
    var placeholderNames: [String] = []
    for arg in args[(separator + 1)...] {
        _ = expandPlaceholders(arg) { placeholderNames.append($0); return "" }
    }
    var allNames: [String] = []
    for name in envNames + placeholderNames where !allNames.contains(name) { allNames.append(name) }
    if allNames.isEmpty { fail("no secrets requested (name them before '--' or use {NAME} placeholders)") }

    requireExisting(allNames)
    let program = args[separator + 1]
    await authenticate("read \(allNames.joined(separator: ", ")) for \(program)")
    var values: [String: String] = [:]
    for name in allNames { values[name] = read(name) }
    for name in envNames { setenv(name, values[name]!, 1) }
    let commandLine = args[(separator + 1)...].map { expandPlaceholders($0) { values[$0]! } }
    var argv = commandLine.map { strdup($0) } + [nil]
    execvp(commandLine[0], &argv)
    fail("could not run \(commandLine[0]): \(String(cString: strerror(errno)))")

case "import":
    requireArgs(1)
    let entries = parseEnvFile(args[0])
    if entries.isEmpty { fail("no KEY=value lines found in \(args[0])") }
    await authenticate("import \(entries.count) secrets")
    for (name, value) in entries {
        store(name, value)
        print("imported \(name)")
    }

case "help", "-h", "--help":
    print(usage, terminator: "")

default:
    fail("unknown command '\(command)'\n\n\(usage)")
}
