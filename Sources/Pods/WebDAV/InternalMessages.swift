import Foundation

/// What `FileSystemError.detail` says when the code alone would leave the user without a clue
enum Message {
    static var clearText: String { String(localized: "The password was not sent, because this connection is not encrypted.") }
    static var notAllowed: String { String(localized: "macOS does not let NSpace use this connection, because it is not encrypted.") }
    static var notSecure: String { String(localized: "macOS and the server could not agree on a secure connection.") }
    static var noSignIn: String { String(localized: "The server offers no way to sign in that NSpace knows.") }
    static var elsewhere: String { String(localized: "The server sends this address to another one. Check the address of the connection.") }
    static var notWebDAV: String { String(localized: "This address does not answer like a WebDAV server.") }
    static var compressed: String { String(localized: "The server changes this file while sending it, so an exact copy is not possible.") }
    static var noMove: String { String(localized: "This server cannot rename, so an upload could not be kept hidden until it is complete.") }
    static var unreadable: String { String(localized: "The answer of the server cannot be read, or is too long.") }
    static var anotherAddress: String { String(localized: "The server answered about another address.") }
    static var incomplete: String { String(localized: "The server did not store the whole file.") }
}
