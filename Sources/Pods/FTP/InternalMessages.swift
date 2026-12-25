import Foundation

/// What `FileSystemError.detail` says when the code alone would leave the user without a clue
enum Message {
    static var noEncryption: String { String(localized: "This server does not offer encryption, so nothing was sent. FTPS needs a server that has it.") }
    static var openFiles: String { String(localized: "This server encrypts the password but not the files, so NSpace does not go on.") }
    static var noAgreement: String { String(localized: "NSpace and the server could not agree on a secure connection. It needs a server that has TLS 1.2.") }
    static var notFTP: String { String(localized: "This address does not answer like an FTP server.") }
    static var account: String { String(localized: "This server asks for an account besides the user name and the password, which NSpace does not support.") }
    static var crowded: String { String(localized: "The server allows no further connection. Close other programs that use it, or try again later.") }
    static var noPassive: String { String(localized: "The server offers no passive mode, which NSpace needs for files and lists.") }
    static var unreadableList: String { String(localized: "The server lists folders in a way NSpace does not know.") }
    static var cutOff: String { String(localized: "The connection ended before the server said it was done, so something may be missing.") }
    static var incomplete: String { String(localized: "The server did not store the whole file.") }
    static func oldKept(as name: String) -> String { String(localized: "The file that was there before is kept as “\(name)” in the same folder.") }
}
