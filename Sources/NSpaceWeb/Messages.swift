import Foundation

/// What `FileSystemError.detail` says when the code alone would leave the user without a clue
enum Message {
    static var clearText: String { String(localized: "Nothing was sent, because this connection is not encrypted.") }
    static var notAllowed: String { String(localized: "macOS does not let NSpace use this connection, because it is not encrypted.") }
    static var notSecure: String { String(localized: "macOS and the server could not agree on a secure connection.") }
    static var unreadable: String { String(localized: "The answer of the server cannot be read, or is too long.") }
}
