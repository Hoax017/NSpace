import Foundation

/// What `FileSystemError.detail` says when the code alone would leave the user without a clue
enum Message {
    static var elsewhere: String { String(localized: "The server sends this address to another one. Check the address of the connection.") }
    static var notS3: String { String(localized: "This address does not answer like an S3 server.") }
    static var compressed: String { String(localized: "The server changes this file while sending it, so an exact copy is not possible.") }
    static var unreadable: String { String(localized: "The answer of the server cannot be read, or is too long.") }
    static var incomplete: String { String(localized: "The server did not store the whole file.") }
    static var tooMany: String { String(localized: "This folder holds too many items to be listed.") }
    static var clock: String { String(localized: "The clock of this Mac and that of the server are too far apart.") }
    static var archived: String { String(localized: "This file is in an archive and has to be restored there first.") }
    static var unfinished: String { String(localized: "Parts of an unfinished upload may be left on the server.") }
}
