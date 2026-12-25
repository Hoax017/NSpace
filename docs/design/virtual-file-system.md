# Virtual file system (V1)

How NSpace reaches files that are not on this Mac. This note fixes the contract that V2 to V7, the protocols (phase 3) and the clouds (phase 4) build on.

- Types: `Sources/NSpaceContracts/FileLocation.swift`, `FileSystemProvider.swift`, `FileSystemError.swift`, `Connections.swift`
- Test provider: `Tests/NSpaceTestSupport/InMemoryFileSystem.swift`

V1 adds these types and wires nothing in. What this note says about servers comes from knowledge of the protocols, not from a run against a server. Each protocol item re-checks its row before it codes.

## 1. Goals and non-goals

Goals:

1. One contract for this Mac and for every server, so that panes, transfers, undo and tests do not know which one they use.
2. A remote path can never be taken for a local one. This is the worst bug the phase could bring: `/etc/hosts` on a server opened, or deleted, on this Mac.
3. A provider says what it lacks. Nothing is faked, and nothing weaker happens in silence.
4. No loss of data when an answer is lost, a connection drops, or two people edit one file.
5. Local behaviour and speed do not change.

Non-goals:

- Mounting servers so that other apps see them (FUSE, Apple's File Provider extension).
- Replacing the local copy engine. See 3.6.
- Offline copies of whole folders, or sync. FolderSync stays local.
- Permissions, owners and extended attributes on servers. They can be added as features later.
- Resuming an upload after the app quits. `WriteOptions` can grow a resume token when P5 needs it.

## 2. How the app reaches files today

Everything is a `URL`, and most code goes on to `.path`. The lists below come from a search of the sources at `df1e0cb` for `FileManager`, `NSWorkspace`, resource values, `.path` and `deletingLastPathComponent`.

### 2.1 Shared vocabulary (`NSpaceContracts/Contracts.swift`)

`FileItem.url`, `DirectorySnapshot.directory`, `OperationSpec.sources` and `.destination`, `ArchiveOptions.extractInto`, `FileConflict.source` and `.existing`, `TrashedItem`, `OperationFailure.url`, `OperationReceipt.createdURLs`, and the `[URL: ConflictDecision]` dictionaries of `NodeContext` and `ConflictArbiter`. `NSpaceKernel` passes them on and never opens one.

### 2.2 Pods

| Pod | Assumes |
|---|---|
| DirectoryReader | `contentsOfDirectory` and resource values; one call returns the whole folder |
| DirectoryWatch | FSEvents on a path |
| Transfer | `copyfile`, `rename`, `lstat`, `realpath`, inode identity, volume identity, staging name next to the target. `keepBothName` and `uniqueName` test the disk synchronously by default |
| LocalOps | `moveItem`, `createFile`, `trashItem`; the parent comes from `deletingLastPathComponent` |
| Eraser | a fence made of paths, then `removeItem` |
| Scheduler | `LockPath.key` calls `realpath` and folds case; `ancestors` splits on `/` |
| TrashLedger | paths, a volume UUID, `lstat` |
| OperationHistory | steps are path strings, checked with `lstat`, and turned back into `URL(fileURLWithPath:)` for undo |
| SessionStore | `SessionTab.path` is a string |
| BookmarkStore, StashStore | bookmark data, which exists for local files only |
| Frecency, ViewStyles, HiddenRules, SidebarColors, QuickLocations | dictionaries or rules keyed by a path string |
| SearchEngine | Spotlight, then a walk with `FileManager` |
| FolderSize | a walk with `FileManager`, a cache keyed by location |
| ArchiveEngine | runs `tar`, `zip` and others on paths |
| BatchRename, FolderSync, FileHash, ImageConvert, FileInspector, FileMetadata, FileTemplates, IconThumb, PhotoLibrary | direct file access |
| PathComplete | lists folders by path string, synchronously |
| VolumeInfo | mounted volumes |
| ExtensionBridge, ScriptSupport, ServiceRequests, WindowRules | already check `isFileURL`; they stay local |

QuickLauncher, PreferencesTransfer and the other stores read only their own files on this Mac, which does not change. So do the FinderSync and Share extensions, whose input is always local.

### 2.3 App (`Sources/NSpaceApp`)

| Files | Assumes |
|---|---|
| `DirectoryViewModel` | reader and watcher by URL; `currentMTime` reads the folder's date on the main thread; `itemIndex` compares paths |
| `BrowserState` | history of URLs; "up" removes a path component; the root is `/` |
| `BreadcrumbBar`, `PathEditorField`, `QuickLocationsPanel` | build URLs from typed or split paths, test the disk, list subfolders |
| `PaneViewController`, `PaneViewController+Style`, `WorkspaceManager`, `MainWindowController`, `AppDelegate`, `TabSwitcher` | save and restore `tab.path`; a path that does not exist falls back to home; view rules by path |
| `FileListViewController`, `FileIconGridViewController`, `FileColumnViewController` | `NSWorkspace.open`, terminal, AirDrop, Quick Look by URL, file URLs on the drag pasteboard, selection compared by path, `volumeIsLocal` |
| `FileOpsCoordinator`, `+History`, `+Metadata`, `+DefaultApps` | pasteboard of file URLs, `isSameVolume`, `isSelfOrDescendant` by path prefix, Trash checks, undo by path |
| `DropFeedback`, `TopDeckView`, `StashShelfView`, `StashShelfViewController` | same-folder check by path, icons by path |
| `ConflictSheet` | reads size and date of both sides itself, with resource values |
| `TrashLocation`, `SidebarModel`, `SidebarViewController` | home folders, volumes, a synchronous "does it exist" |
| `Formatters`, `FileCellViews`, `InfoPanel`, `InspectorSectionView`, `PreviewSectionView`, `StatusBarView` | icon, kind, preview and free space by path |
| `HiddenItems` | hidden rules on the local path |
| `SearchPanelController`, `ArchiveBrowserWindow`, `ArchiveBrowserModel`, `FolderSyncSheet`, `BatchRenameSheet`, `QuickRenameSheet`, `FileHashSheet`, `ImageConvertSheet`, `MetadataMenu`, `TagPicker`, `CommentSheet`, `FolderIconSheet`, `TemplateMenu`, `PhotosBrowser`, `FileContextMenuBuilder` | local tools on local files |
| `ExternalOpen`, `ExtensionBridgeHub`, `Scripting`, `ServicesProvider`, `FinderIntegration`, `WindowManagementWiring`, `TerminalResolver`, `ActiveSpace`, `GlobalHotkey` | input from macOS, always local |

`NSpaceProbe` and `UISelfTest` build local paths on purpose and stay as they are.

### 2.4 What follows from it

- A remote URL in `FileItem.url` would compile everywhere and be wrong at every `.path`. The location must be another type.
- Path strings used as keys (`Frecency`, `ViewStyles`, `OperationHistory`, `Scheduler`) are the hidden half of the problem: no compiler finds them.
- Several checks are synchronous and run on the main thread. They are cheap on a disk and a frozen window on a server.

## 3. Decisions

### 3.1 The location is its own type, not a URL

`FileLocation` is an enum: `.local(LocalLocation)` or `.remote(RemoteLocation)`. Only `localURL` leads to a path, and it is nil for a remote item, so the compiler asks every caller what to do then.

| Rejected | Why |
|---|---|
| `URL` with a private scheme | `.path` still returns `/etc/hosts`, and `.path` is read all over the app |
| `URL` with `sftp://user@host/path` | the same, and it puts accounts, and one day passwords, into sessions and logs |
| A path string plus a provider id | the string goes to `FileManager` as easily as the URL |
| Ids only | cannot be shown, typed, or found again after an item was made anew |

**Identity.** A remote location is a connection id (a random UUID) and a list of components. A component is a name and, where the provider needs one, an `ItemID`: a Drive file id, an S3 key with an empty segment, or the raw bytes of an SFTP name that is not UTF-8. Every location a provider returns has its ids. A typed one may lack them, and `stat` returns the canonical one or `.ambiguousName`.

**Comparison.** Strict: same connection, same names byte by byte, same ids. `String` treats the two spellings of "é" as equal, and a Linux server can hold both, so names do not use `String` equality. "May be the same item" is another question, answered by `overlapKey`, which folds case and accents and errs on yes. Locks and "a folder into itself" use it.

**Display.** `displayName` and `displayPath` make control and direction characters visible. A remote path is always shown with the connection's name and icon. "Copy path" on a remote item copies an address without the account (V4 builds it).

**Saved form.** `{"local": "/path"}` or `{"remote": {connection, components}}`. No host, account or secret, so a session file tells nothing about the server but the names in the path. Names are checked again when decoded. `SessionTab.path` stays; a remote tab writes `path: ""` and a new optional `location`. An older version then opens the home folder, which is what it does today for a missing path. Bookmarks do the same with empty `bookmarkData`. History steps and Trash records too: every path is empty as soon as one side is remote, so an older version finds nothing to undo and touches nothing. A location whose connection was removed shows an error page in the pane, and is not dropped.

### 3.2 Names from a server

`RemoteName` cannot hold `/`, NUL, `.`, `..` or nothing, so appending one never leaves the folder. It has three forms: `value` addresses the item, `display` is for the screen, `local` is for a file on this Mac.

- A provider that addresses by name leaves such an item out, and `ListPage.unsafeNames` counts it. The pane says so. Deleting that folder then fails with `.folderNotEmpty` instead of taking unseen items along.
- A provider that addresses by id lists it under `RemoteName(sanitizing:)`. Google Drive allows "a/b" as a title.

Rejected: escaping, as in "a%2Fb". It needs decoding in the right place every time, and one place that forgets is a path traversal.

### 3.3 The provider contract

| Need | Contract |
|---|---|
| List | `list(folder, after: cursor)` returns a page. The caller pulls, so it can stop, show the first page early, and repeat one page. `listing(of:)` reads every page, counts the names left out, and fails rather than return some of the pages. `listAll` is its entries alone |
| Start | `locate(path, from: root)` turns a path the user wrote into a location: the initial path of a connection, or an address. "" is where the server puts the user, and "~" the home folder, which only the provider knows. Added by V4c |
| Stat | `stat`, about the link and not its target |
| Read | `read(range:expecting:)` gives a `FileReader`, pulled in chunks. Fails with `.changed` rather than mix two versions |
| Write | `write(options:)` gives a `FileWriter`: `write`, then `commit` or `abort`. Nothing shows under the final name before `commit` |
| Replace | `WriteDisposition`: `.createNew` by default, or `.replace(expecting: version)`. A folder is never replaced |
| Folder, link | `createFolder`, `createSymlink` |
| Date | `setModificationDate`, behind `.settableDates` |
| Move, copy | `move` and `copy` inside one provider, without the content passing through this Mac |
| Delete | `delete(recursively:expecting:)`. Without `recursively` a folder that is not empty is refused, even where the server would empty it |
| Trash | `trash` and `restore` |
| Changes | `watch` for `.push`; otherwise `capabilities.changes` says how often listing again is fair |
| Limits | `ProviderCapabilities`: features, `NameRules`, largest file, useful number of parallel requests |

Reasons for the less obvious choices:

- **Pulled readers and writers, not `AsyncThrowingStream`.** Such a stream buffers without limit by default: a fast server in front of a slow disk would fill the memory.
- **Staging belongs to the provider.** S3 has multipart uploads, Drive has upload sessions, SFTP needs a temporary name and a rename. Only the provider knows which one leaves nothing half-written. Staged names begin with `.nspace-partial-`.
- **Never write in place.** Where the server has no atomic replace (FTP), the provider uploads to a temporary name, gives the old file a hidden name, renames the new one, and then deletes the old one (4.4). The name is missing for a moment, which the absence of `.atomicReplace` announces. If the last step fails, the new content stays under its temporary name and the error gives that location, with `effect == .unknown`. It is then the only copy, so `abort` does not remove it: it throws with the same location, and the transfer reports a leftover.
- **A folder is dated after it is filled.** Adding an item changes the date of its folder on most systems, so a date given to `createFolder` would be lost at once. `setModificationDate` is called last, children before parents.
- **`capabilities(at:)` takes a location and is async.** An SFTP server tells its extensions after connecting, and two shares or two local volumes can differ. Menus use the value cached with the listing.
- **An option set for features, not a protocol per feature.** Features depend on the server and are known at run time, so casting to a protocol cannot tell them.
- **Polling is not in the provider.** Listing again and comparing is the same for everyone, so V5 does it once.
- **`FileEntry` has `isPackage` and `added`,** which only local items use, so that DirectoryReader can read this Mac through the same contract in V2.
- **Connections are not opened by the caller.** A provider connects when first used. `disconnect` lets go.

### 3.4 Errors and retries

A provider throws `FileSystemError` or `CancellationError`, nothing else. The code says what happened and `effect` says whether the server may have made the change.

| Codes | Class | What to do |
|---|---|---|
| `offline`, `timedOut`, `interrupted`, `throttled`, `serverFailure` | transient | `effect == .none`: repeat, not before `retryAfter`. `effect == .unknown`: look first |
| `authenticationRequired`, `authenticationFailed`, `untrustedServer`, `permissionDenied` | external | the user acts, then repeat |
| `alreadyExists`, `changed`, `folderNotEmpty`, `ambiguousName`, `invalidName`, `quotaExceeded` | external | the user decides, never an automatic retry |
| `notFound`, `wrongKind`, `fileTooLarge`, `unsupported` | external | report |
| `cursorExpired` | transient | list again from the first page, once |
| `invalidRequest` | logic | a bug in the caller |

`effect == .unknown` is the point of the model. When the answer to a delete or a commit is lost, repeating it blindly can remove or overwrite what someone else put there since. `retryAdvice` says `.checkFirst`: `stat` the item, compare its version, then decide.

**One place retries.** A provider never does. The V5 wrapper repeats reads and listings, at most three times, with growing and slightly random delays. Transfers (V3) do not repeat calls, or the two would multiply. They check a lost commit and offer Retry for each file.

Errors carry English text as a fallback. The app translates by `code`, which also avoids the untranslated pod messages of today. `detail` is what the server said: cleaned, cut to 300 characters, shown as a quote.

### 3.5 Concurrency

- Everything in the contract is `Sendable`. A provider is an actor, or a lock around small state. It never blocks a thread of the Swift pool: blocking system calls go to a queue of their own, as Transfer does.
- Calls on a provider may overlap, and it queues those above `maxConcurrentRequests`. A reader or a writer has one caller at a time.
- Cancelling ends a call within about a second, even when the server is silent, if need be by closing the socket.
- `FileReader.close` and `FileWriter.abort` run in tasks that are already cancelled, so they must not check for cancellation. An abort has its own time limit, and an abort that fails is reported: "leaves no partial output" cannot be promised on a dead connection, only told.
- Pausing: `Scheduler.waitWhilePaused` blocks a thread. V3 adds an async form beside it.

### 3.6 The local engine stays

The LocalFiles provider (V2) serves listing, stat, watch, and the local side of a streamed transfer. Copy, move, trash and rename between two local places keep going to TransferNode, LocalOpsNode and EraserNode, chosen by a routing node: if every location is local, the present node runs, unchanged.

A stream of bytes loses clones, extended attributes, Finder tags, ACLs and resource forks, which `copyfile` keeps. Rejected: rebuilding Transfer on the contract, which would undo track A to gain uniformity nobody sees.

### 3.7 When a provider lacks something

| Subject | Behaviour |
|---|---|
| No trash | The command becomes "Delete…" and asks first, saying that it cannot be undone. Rejected: a hidden trash folder on the server, which uses the quota and shows up for others; and a silent download to the local Trash |
| Trash | The `TrashedEntry` goes to the ledger. Put Back calls `restore`. The provider's trash is not a folder the app browses for now |
| Undo of a copy | Trash the new items. Without a trash, undo asks, and deletes only items that still have the version the copy left |
| Undo of a move | A move back, by `move` or by a transfer. Refused when the item changed since or the old place is taken |
| Undo of a replace or a delete | Not offered, as today |
| Undo while offline | Refused with the reason. The history line stays undoable |
| History | Steps hold locations and versions. Checks are async `stat` calls, never `lstat` on a remote path |
| Conflict panel | The planner passes both `FileEntry` values, so the panel reads no disk. An unknown size or date is shown as unknown, never as zero |
| Keep Both | The free name comes from a listing and `NameRules`. A name found free can be taken by the time it is used, so the write is `.createNew` and picks the next name on `.alreadyExists` |
| Replace a folder | Not offered, only Merge or Keep Both. Emptying a folder on a server is not one step, and could stop halfway |
| Replace a file that looks like the source | In a move, a target with the source's size and version or date may be the source itself, reached through a link or a second connection. It gets another name, or deleting the source would delete the only copy |
| Move that is not whole | Nothing copied through this Mac is deleted unless everything in the chosen item was copied. Files the server moved itself stay moved |
| Case unknown | "Report" and "report" are treated as a conflict |
| Names the target refuses | Found before anything is sent. The user can rename or skip |
| No `move` | Copy, check, then delete the source. On S3 renaming a folder is that for each object, so it shows progress and can be cancelled. The source is deleted with `expecting` |
| No `realFolders` | A pane whose folder disappeared shows an empty folder, not an error |
| No `conditionalWrite` | Looked at just before the commit. A small window stays open, and this note is where that is admitted |
| No `settableDates` | Folders show the date of the copy |
| No `modificationDate` | The date is the upload time. The transfer says so once |
| Links | Copied as links only if the target supports them, the link is relative, and it stays inside the copied folder. Anything else is reported as not copied, and a move then keeps the source |

**Locks.** `PathClaims` uses `overlapKey` for remote items: `remote:<connection>/a/b`. It never starts with `/`, so it cannot meet a local key, and the present `ancestors` works on it. Two limits:

- Links on the server can lead two paths to one item. Asking the server for every claim is too slow, so locks do not see it. The versions and `.createNew` still protect the data.
- Two connections to one account are two providers. V4 warns when the same host and user are saved twice.

`LockPath.ancestors` searched for the character `/`. A name that begins with a combining accent joins with it into another character and was missed, so a job on a folder did not wait for one inside such a name. V2 searches bytes, with a test.

### 3.8 Cache and staleness

- The cache holds listings and capabilities, in memory, with a limit on entries. Rejected: a cache on disk. It leaves the names on a private server behind on this Mac, and is mostly stale on the next launch.
- Every listing shows its age once it is not fresh. Offline, the last one stays visible, marked, and commands that need the server are disabled.
- **The cache is for the eyes only.** Before replace, delete or move, the operation calls `stat` or passes `expecting`.
- Our own change drops the listings of the folders it touched. `.mayHaveMissed` and a reconnect drop everything below that folder.
- Polling runs only for visible panes, and stops when they are hidden. Idle CPU must stay at 0.0%.

### 3.9 Security

- **Secrets.** `ConnectionProfile` has no field for one. `Secret` cannot be encoded and prints as `<secret>`. V4 keeps secrets in the Keychain, one item per connection and kind, and refuses a typed address that contains a password after offering to move it there.
- **Trust before secrets.** A provider asks `ServerTrust` before it sends a credential. A new SSH key is shown with its fingerprint and accepted once. A key that changed is a stop without a "continue" button: the old key has to be removed in the connection's settings. For TLS macOS decides, and an exception is for one certificate on one connection.
- **Unencrypted protocols.** FTP and plain HTTP work, with a mark in the manager, the sidebar and the pane. A server on the local network needs no question. For any other, nothing at all is sent before the user agrees (`ServerTrust.allowsClearText`, default no). A yes counts for one connection and its present host, port and scheme, is kept in `clear-text-consents.json`, and shows in the settings of the connection, where it can be taken back. An edit drops it, and so does an answer that cannot be written down. Nothing falls back from TLS to clear text by itself.
- **Redirects.** Credentials never follow to another host, and `https` never becomes `http`.
- **Hostile content.** Names as in 3.2. Listings have limits on size, on nesting and on a cursor that does not advance. XML is read without external entities. Server text is data to show.
- **Links.** A link target from a server is never followed on this Mac. While a downloaded folder is written, a path through a link that the same download created is refused.
- **Downloads** get the quarantine attribute, like those of a browser, so Gatekeeper checks an app that came from a server.
- **Logs** may hold a connection id, an operation and an error code. No name, host, account, URL or header.

### 3.10 SFTP through the system's ssh (P1)

Pod `SFTP`. It speaks SFTP version 3 itself over the standard input and output of `/usr/bin/ssh -s … sftp`. How ssh is started, whom it trusts and what it may ask is in the target `NSpaceSSH`, which the pod `RemoteCommands` (3.11) uses too, so the rules below exist once.

**Starting ssh.** An argument array, never a shell. Host and user are checked against a list of what a name can hold, because a `ProxyCommand` of the user passes them to a shell, and the host comes after `--`. ssh runs in a session of its own, so it cannot ask on a terminal and its helpers end with it.

**Configuration.** ssh gets a file of ours (`-F`), which holds NSpace's settings, then includes `~/.ssh/config` and `/etc/ssh/ssh_config`, then holds defaults. ssh keeps the first value it reads, so the user's file cannot turn off strict checking, and still gives hosts, keys, agents and jump hosts. ssh passes the file on to the ssh it starts for a jump host, so that one is as strict. The user's own `ControlMaster`, forwardings, `RemoteCommand` and `KnownHostsCommand` do not apply to NSpace. `UpdateHostKeys` is off, which with strict checking means that ssh writes nothing to `known_hosts`.

**Secrets.** `SSH_ASKPASS` and `KnownHostsCommand` are one small script in a private temporary folder, which is removed once connected. The script holds no secret. It inherits ssh's standard error, and that is a socket between this process and ssh: the question goes out on it and the answer comes back on it. The secret is in no argument, environment value or file.

| Rejected | Why |
|---|---|
| The secret in the environment | other processes of the user can read it |
| A named socket or FIFO for the script | any process of the user could connect and ask |
| A file, removed after use | it stays when NSpace is killed |

Messages of ssh come on the same socket, so a random word per connection marks the questions of the script. Only the ssh of this connection gets the secret, which its process id tells: the one for a jump host is refused. A passphrase goes only to the connection's own key. A server that asks for something other than a password, such as a one-time code, gets a dialog with its own words, cleaned and marked as a quotation. The answer is a `.oneTimeCode`, which is never kept. A password or passphrase that was typed and not saved stays in memory until the connection is closed, so a reconnect does not ask again.

**Host keys.** known_hosts decides first. ssh runs with strict checking and reports the key it saw. Three outcomes:

| Outcome | What happens |
|---|---|
| In known_hosts | goes on without a question |
| Known to neither | ssh stops before any secret is sent. `ServerTrust` is asked. On yes, ssh starts again and `KnownHostsCommand` gives it this one key |
| Differs from known_hosts, or revoked | `.untrustedServer` with a `detail`. `ServerTrust` is not asked, since a yes there must not outvote known_hosts. For a key that differs it is told the new fingerprint, and the file, line, key type and host name of the old one, which a dialog shows without offering to change the file |

ssh asks a server for the key types NSpace has on record first, so that a server which gained another type does not look changed. The identity of the connection's own server carries the host and port of the profile, not what `~/.ssh/config` makes of them, so that its settings find it again. A jump host keeps the name ssh gives.

Known gap: when known_hosts has only another key type for the server, ssh calls the server unknown, and so does the question.

So a server that only NSpace knows costs a second start of ssh, once for each provider object. Rejected: writing accepted keys to `~/.ssh/known_hosts`, and answering ssh's yes or no question, which would make ssh write there.

**Requests.** Up to 64 reads and 32 writes of 32 KB are on their way for one file, and up to 8 requests for names. An answer with an unknown number, a false length or a cut body ends the connection. A cancelled call returns at once; for a change that was already sent it waits up to a second for the outcome. A handle that arrives for a cancelled call is closed.

**What a server can and cannot do.** `.atomicReplace` needs `posix-rename`, `.serverCopy` needs `copy-data`, `space` needs `statvfs`, and the date of a link needs `lsetstat`. Taken names are looked at just before the rename, so `.conditionalWrite` is not claimed. OpenSSH's own rename also refuses to overwrite; some other servers may not.

### 3.11 Commands over SSH (P6)

Pod `RemoteCommands`, and a console window in the app. Only for SFTP connections. Each run has an ssh of its own, started through `NSpaceSSH`: the same host key rules, secrets and dialogs as the files. A server that only NSpace trusts costs a second start of ssh, and a server that asks for a one-time code asks for each run.

**Nothing runs by itself.** `CommandConsole.run` is the only way in. It is called for a click on Run, and for Return when the command differs from the last one. Opening the console, choosing a recent command, a saved session, an address and a link run nothing. If the settings of the connection changed since the window opened, it refuses: the user chose that other server.

**What reaches the server.** The login shell gets one fixed line in single quotes, which every shell reads alike: `exec /bin/sh -c '…'`. It has sh work out a sum. Only when the result comes back, which is not in the line that was sent, NSpace sends the command over the standard input. This gives four things:

- A server without a POSIX shell (Windows, a restricted shell, an account for SFTP only, a device that repeats what it gets) never sees any of the command, and the user is told so. fish and csh users get `/bin/sh`, which the window says.
- The command is in no list of processes, neither here nor there. The programs it starts are, as always.
- sh reads up to a random last word before it runs anything, so half a command does not run when the connection breaks.
- What startup files print is not mixed with the output.

**Names of items.** The one rule that matters: a name never becomes part of text that a shell reads as the command. The items are the positional parameters, set by a line of our own, and `"$@"` is added to the text or stands where the user wrote it. The text itself goes through `eval` as one quoted word, so an open quote in it cannot reach the names. Refused with items: `$@` without quotes, which would split names, and an end such as `;` or `|`, after which an item would be run as a program.

`Shell.quoted` puts single quotes around the bytes and writes `'` as `'\''`. NUL is refused. Our lines are read with `LC_ALL=C`: in a Japanese or Chinese locale, ksh was seen to change the bytes behind half a character. The locale of the server is back before the command runs. Items in the folder are passed as `./name`, so none starts with a dash. Names that are no text keep their bytes. The user's own text can still do anything with `"$@"`, such as handing it to another `eval` or using `$1` without quotes.

**How it ends.** ssh gives 255 for a lost connection, for a program ended by a signal, and for a program that says 255. So our script says the status itself, behind a random word that is taken out of the output. Without that word the result is unknown, never "failed" or "done", and nothing is repeated.

| Outcome | When |
|---|---|
| Exit status, and the usual meaning above 128 | the script said so |
| Stopped | Stop closes the connection. sshd does not end the program, so the console says that it may go on |
| Unknown | the connection ended first. ssh looks every 15 seconds whether the server is there, whatever `~/.ssh/config` says |
| Did not run | no connection, no shell, no such folder, or stopped before anything was sent |

A program left in the background keeps ssh open, as in a terminal. The console then gives the status and says why it still waits.

**No terminal, and no input.** The console shows output and is no terminal: a pty would need emulation, and would mix the two kinds of output. The standard input is `/dev/null`. Programs that ask for a terminal are recognized by their last words, and the user is sent to Terminal.

**Output is data.** Escape sequences are taken out, other control characters and those that turn text around are written out, links are not links. A sequence without an end hides 4 KB at most. The newest million characters are kept. Reading gives way to Stop after every 512 KB, and the window takes the changes at most ten times a second.

**Recent commands: in memory only.** A command can hold a password (`mysql -p…`), and people do not think of that when they type it. A file would also end up in backups. So the last 20 of each connection live until NSpace quits, and can be forgotten before. The window opts out of the system's window restoration, which would write the field to disk. Rejected: an option to keep them, which few would connect with that risk. No command and no output goes to a log.

**Known gaps.**

- A server can show another tree over SFTP than to its shell, as some NAS do. Mostly the folder is then missing and nothing runs. If the same path exists in both and means different places, NSpace cannot tell. The path is in the window.
- An account that only starts `sftp-server` says nothing, so it is recognized by silence, after 30 seconds.
- If NSpace is killed, its ssh stays until the command ends.

## 4. Check on paper

| | SFTP | FTP, FTPS | WebDAV | SMB | S3 | Google Drive |
|---|---|---|---|---|---|---|
| Address | path | path | path | path | key | id |
| List | handle, in batches | `MLSD`, else `LIST` to parse | `PROPFIND` depth 1, one answer | in batches | 1000 keys a page, with a delimiter | pages with a token |
| Read a range | yes | `REST` | `Range`, usually | yes | yes | yes, except Google documents |
| Staged write | temporary name, rename | temporary name, rename | temporary name, `MOVE` (4.1) | temporary name, rename | multipart, or one `PUT` | upload session |
| Atomic replace | with OpenSSH `posix-rename` | no | no, Apache deletes first (4.1) | yes | yes | yes, a new revision |
| "Only if free" by the server | rename without overwrite | no | `Overwrite: F`, `If-None-Match` | yes | `If-None-Match`, not on all compatible servers | no |
| Version | size and date, weak | size and date, weak | ETag | size and date, weak | ETag | revision id |
| Move | yes | `RNFR`, `RNTO` | yes | yes | **no** | yes, by changing the parent |
| Copy | with OpenSSH `copy-data` | no | yes | yes | yes, in parts above 5 GB | files only |
| Folder delete | item by item | item by item | always recursive | item by item | by prefix, in batches | always recursive |
| Trash | no | no | no | no | no | yes |
| Changes | poll | on demand | poll | push | poll, slowly | poll a change list |
| Date kept | yes | with `MFMT` | no | yes | no | yes |
| Names | bytes, maybe not UTF-8 | unknown encoding | URL-encoded | Windows rules, any case | 1024 bytes for the whole key | any title, repeated, with `/` |

What the check changed in the contract:

- **S3 has no folders.** Hence no `realFolders`, parents that appear with a write, and an emptied folder that may vanish. `createFolder` writes a marker object that listings hide. The limit of 1024 bytes is for the key, so the provider also checks the full length and answers `.invalidName`.
- **S3 has no rename**, so `move` is a feature and not a given.
- **Drive repeats names.** Hence `ItemID` and `.ambiguousName`. "Only if free" is a look before the commit, so two clients can still create two items of one name. Nothing is lost by it.
- **Drive has documents without bytes.** Hence `FileEntry.Kind.other`. Exporting them is a later feature.
- **WebDAV and Drive delete folders recursively**, always. Hence the duty to look first when `recursively` is false. An item added between the look and the delete is lost, which such a server cannot prevent.
- **FTP and SFTP versions are weak.** Equal weak versions prove nothing. V6 therefore keeps the downloaded original and says "possibly changed" when only a weak check is available.
- **SFTP names can be any bytes.** Hence an `ItemID` with the raw bytes next to a readable name.
- **SMB** is mounted by macOS already, and a mounted share is a `.local` location. P4 stays with that (section 7, and 4.5). The contract allows both.

### 4.1 WebDAV as built (P3)

Pod `WebDAV`, over URLSession. Checked against the Apache 2.4 that comes with macOS, run as the user on 127.0.0.1, and against scripted servers. Statements about other servers come from their documentation or source, and were not run.

**Root.** The root of the connection is `initialPath`. Above it a server usually speaks no WebDAV (`/remote.php/dav/files/me` on Nextcloud).

**An upload, step by step.**

1. Look at the target. A name that is taken, a folder, or another version is refused before anything is sent.
2. `PUT` to `.nspace-partial-<random>` in the same folder. Up to 256 KB go out in one request, which can be repeated after signing in. More is streamed and cannot be repeated, so an empty file is sent first when it is not known yet that the server takes uploads, and always with Digest, whose nonce can run out.
3. Look at the size of what arrived. Without a known size the body goes out in chunks, and some servers store such a body as an empty file and answer "Created".
4. `MOVE` to the final name, under a condition:

| At the target | Sent | Who checks |
|---|---|---|
| Must be free | `Overwrite: F` | the server, always |
| A file with an ETag | `Overwrite: T` and `If: <target> (["etag"])`, right after a look, even when the caller does not care about the version. Otherwise a folder that took the name in between would be deleted with all it holds | the server |
| A file with an ETag, and the server refuses the tag it just gave (Go's library, so rclone too) | `Overwrite: T`, right after a look. `.conditionalWrite` is no longer reported | NSpace, with a small gap |
| A file without an ETag | `Overwrite: T`, right after a look at size and date | NSpace, with a small gap |
| The server names its methods, and `MOVE` is not among them | nothing: uploads are `.unsupported` | |

Rejected: `PUT` straight to the final name with `If-None-Match` or `If-Match`. It is one step less, but a broken upload can leave half a file there, and everybody sees it grow. Rejected: `LOCK`. A lock stays behind when the connection drops, and other people are then locked out.

**No `.atomicReplace`.** RFC 4918 lets a server delete the target before the move, and Apache does: in a test with 1500 replacements, about one look in twenty found no file. After a `MOVE` that failed, the provider looks. If the old file is gone and the new one still has its hidden name, that is the only copy: `commit` and `abort` both say where it is, and nothing removes it.

**Lost answers.** Each change is sent once. URLSession repeats a `GET` by itself when a connection breaks, but not `PUT`, `MOVE`, `COPY`, `DELETE`, `MKCOL` or `PROPFIND` (tried, and one test counts a lost `DELETE`). A `DELETE` carries `If-Match` when the tag is strong.

**Versions.** The ETag without its `W/`, or else size and date. Apache calls a tag weak for the first second, because it counts in seconds, and strong after that. A tag seen as weak stays weak for the life of the provider, or an unchanged file would look edited. Folders have no version.

**Letter case.** On a server that takes "a" and "A" for one name, `Overwrite: T` from one to the other could delete the item before it moves. Before a move or copy between two names that differ only so, the provider lists the folder: with one of them there, it is a rename, through a third name when the server refuses the direct way.

**Signing in.** NSpace makes the `Authorization` header itself: Digest (SHA-256, MD5) before Basic, or a bearer token. URLSession offers Digest too, but learns the challenge by sending the start of an upload twice. Nothing is sent before the server asks. Plain http goes through the checks of section 4.3, whatever the scheme. Kerberos and client certificates are never offered. A redirect is never followed, except the one that adds the slash of a folder, and that request is built anew for our own server.

**Answers.** Addresses in a listing are read for the name in them and never contacted. One that names another host, another folder, an encoded slash, "..", or bytes that are not UTF-8 is left out and counted in `unsafeNames`. XML with a document type or an encoding other than UTF-8 and its relatives is refused, and so is more than 64 MB, 500,000 items or 32 levels. A listing that is cut short fails as a whole.

**Memory.** An open file has a URLSession of its own, kept for the next file. Its delegate does not return while the reader has more than 1 MB waiting, which stops the network. `suspend` and `resume` do not work for this: called in quick succession they get lost, and the task then hangs or fills the memory at full speed.

**Compressed answers.** URLSession unpacks a body with `Content-Encoding` even if none was asked for, so a server that labels "a.tar.gz" that way would give other bytes than the file. Such a download is refused.

**Not done.** Upload dates (`X-OC-Mtime` on Nextcloud and ownCloud), names that are not UTF-8, and resuming an upload.

### 4.2 S3 as built (P5)

Pod `S3`, over URLSession, with signature version 4 written on CryptoKit and checked against Amazon's published examples. **It has not met a real S3.** Its tests use a small server written for them (`Tests/S3Tests/TinyS3.swift`) and scripted hostile ones. What is said here about Amazon comes from its documentation.

**Root.** The bucket of the connection. Without one the root lists the buckets, which are neither made nor removed.

**Addresses.** The bucket goes into the host name when it is one plain label and the host has names below it. Otherwise it goes into the path: an address of numbers, a single word such as "nas", a bucket with a dot or a capital, or the option `pathStyle`. The region comes from the options or the host. A server that names another one is believed if the word is a plain one, and only the region changes, never the host of a server that is not Amazon's. Redirects are not followed.

**Files and folders of one name.** A bucket can hold the keys "a" and "a/b". Every folder in a location has the id "/", so deleting the file never takes the folder. Without an id, `stat` finds the file first.

**Listings.** Keys come percent-encoded where the server can do that, since XML cannot hold every character. A name that is empty, "." or "..", or a key outside the folder, is left out and counted in `unsafeNames`. A page that says there is more without saying how to get it fails. 2000 pages are the limit.

**An upload.** Up to 8 MB go in one `PUT` at the commit. More goes in parts, which nobody sees before `CompleteMultipartUpload`. A part is held in memory, 32 MB of them at once unless a part is larger, and is sent up to four times: the same number of the same upload, so a second one replaces the first. Nothing else is repeated. Without a known size the parts grow from 8 to 128 MB; Cloudflare R2 is said to want equal parts, and gets them when the size is known. An abort removes the parts, or says that some may be left.

**Conditions.** `If-None-Match: *` for a free name and `If-Match` for a replacement go along with every `PUT`, copy, completion and deletion, right after a look. Many servers ignore them without a word, so the first small upload to a free name finds out:

| Sent | A server that checks | One that does not |
|---|---|---|
| The file, with an `If-Match` that nothing has, and `If-None-Match: *` | refuses: proven | stores it, which was wanted |
| The file with `If-None-Match: *` | stores it | |
| The same again, with its own ETag in `If-Match`, and `If-None-Match: *` | refuses: proven | stores the same bytes again |

`.conditionalWrite` is reported only when both are proven. A server that does not take the two together (whether Amazon does is not known) never gets the feature this way, but its conditions still work. Nothing can prove them for `CompleteMultipartUpload`. A condition that is refused as unknown is left out from then on, and the look alone protects the file, with a small gap. On a bucket that keeps versions the third request adds one.

**No `.serverMove`.** S3 has no rename, and one made of copies and deletions can stop halfway. The caller copies, checks and deletes file by file (3.7).

**Copies** are made by the server, above 5 GB in parts, on condition that the source is still the version that was looked at. A `200` can hold an error: its body is read.

**Deleting a folder.** First all keys are read. If one of them could not be shown, nothing is deleted and the answer is `.folderNotEmpty`. Then they go page by page, and the marker of the folder last. When it stops halfway, the effect is unknown.

**Keys.** The secret is asked for at the first request, and again when it is refused, at most three times. The session token is asked for only when the key ID begins with "ASIA" or the server misses it. The secret never leaves this Mac, but plain http still needs the consent of section 4.3, because the files can be read and changed on the way. An empty host means Amazon, which has https, so http is refused there without a question. A clock that is wrong by less than a day is allowed for. Of an error only the code is shown: the rest can repeat what was signed.

**Not done.** Older versions of a file, storage classes, encryption with a key of one's own, tags, restoring from an archive, making buckets, and resuming an upload. A key without the right to list the bucket cannot write either, because the look before it is refused.

### 4.3 The checks before a request (`NSpaceWeb`)

The app has an App Transport Security exception (section 7), so macOS no longer stops plain http or an accepted certificate. NSpace decides instead, in one place: `Sources/NSpaceWeb/CheckedSession.swift`, and for FTP, which `URLSession` does not speak, `CheckedChannel.swift` beside it (4.4). The first alone makes a `URLSession` and does not hand it out, and `pod-lint-swift.sh` refuses any other way out (`URLSession`, `Network`, sockets of CFNetwork, a redirect or certificate callback) in the whole of `Sources`. Web pods depend on this target, not on each other. TLS 1.2 stays the minimum, as App Transport Security has it.

| | Local network | Any other server |
|---|---|---|
| http | allowed, marked "not encrypted" | refused until the user agrees, with a warning, even without a password |
| https, certificate macOS trusts | allowed | allowed |
| https, unknown certificate | confirmed once for the connection | the same, with a warning in red |
| https, certificate that is not the accepted one | refused, and no button accepts it: the old one has to be removed in the settings first | the same |

Cancel is the default button of each question. An edit of host, port or scheme drops what was accepted.

**What is local.** 127/8, 10/8, 172.16/12, 192.168/16, 169.254/16, ::1, fe80::/10 and fc00::/7, written in the usual way. "10.1" or "010.0.0.1" are not: `inet_pton` and `getaddrinfo` read the second one differently. Neither are 0.0.0.0, addresses for carriers and VPNs (100.64/10), and IPv4 addresses inside IPv6 ones.

**Names, for http.** `URLSession` tells the address only after it has connected, which is too late. So NSpace looks the name up itself, checks *every* address, and then sends the request to one of these addresses, with the name in the `Host` header and without a proxy. Another answer to the next look-up changes nothing, because there is no next look-up for that request, and each new request is checked again. Only "localhost", names below it, and names in `.local` can be local this way. A public name with a private address is not: on a strange network, whoever runs the DNS could otherwise send a password to himself without a question. A `.local` name with one public address is not either.

**Names, for https.** The address cannot take the place of the name there, because the certificate is for the name. So only an address typed as such counts as local, and a `.local` name gets the warning. That decides the words of the question, not whether there is one.

**Redirects** are never followed by `URLSession`. A provider that wants to go on makes a new request, which is checked like any other: another host or port, or http on a connection with https, is refused, and the consent of the first server does not count. WebDAV only takes up the slash at the end of a folder, on its own server and scheme.

**Limits.** An attacker on the local network can answer for a `.local` name or an address, and http then gives him the password: that is what allowing http there means, and why the mark stays. A certificate that macOS trusts is accepted even if an exception was given before, because it proves the name.

### 4.4 FTP and FTPS as built (P2)

Pod `FTP`, over `Sources/NSpaceWeb/CheckedChannel.swift`: a socket of NSpace's own, with the TLS of macOS's Secure Transport on it.

**Why this transport.** FTPS begins TLS in the middle of a connection, and many servers (vsftpd by default) refuse a data connection that does not resume the TLS session of the control connection. Three ways, tried on 2026-12-25 against small servers on the loopback address:

| | TLS in mid-connection | Data resumes the control session | NSpace's rules |
|---|---|---|---|
| Network.framework | works, with an `NWProtocolFramer` below TLS | never: it resumes only for the same port | can be enforced |
| `/usr/bin/curl` | built in | not tried | cannot all be enforced, see below |
| Secure Transport on a socket | works | works with TLS 1.2, by session id and by ticket | can be enforced |

curl was ruled out by reading, not by a test. Each call is a login of its own, which servers count. It decides itself what to send between a certificate and the password, so NSpace could only ask with a second connection. And it does not say which command was sent when an answer is lost, which is what tells "nothing happened" from "unknown".

**What Secure Transport costs.** It is deprecated since macOS 10.15 and still there. It ends at TLS 1.2, so a server that has only TLS 1.3 is refused with a message. Only ciphers with forward secrecy are offered. If macOS drops it, only the `SecureLayer` in that file has to be replaced.

**What the channel guarantees**, whatever the provider does:

- Without TLS, the way of 4.3 for http: a local address is looked up once, checked and used. For any other server nothing is sent, and no connection is made, before the user agrees.
- With AUTH TLS, the only bytes it sends in the clear are that request. Text that came before the handshake ends the connection, because it would pass for the first encrypted answer.
- The user name goes out after the certificate was checked, by macOS or by the user.
- A data connection goes to the same address as the control connection. It has to resume the session, or show the very certificate that was accepted. It never asks.

The table of 4.3 holds for FTP like http and FTPS like https. `pod-lint-swift.sh` refuses a socket or Secure Transport anywhere else.

**Encrypted files.** `PROT P` has to be accepted, or the connection ends. There is no way back to clear text.

**Passive only.** EPSV, then PASV. Only the port of the answer is used, and none below 1024.

**One command at a time.** Answers have no numbers. After an error, a cancel, a silence, or an answer nobody asked for, the connection is dropped, so that no answer passes for that of another command. There is no `ABOR`: what ends early costs the connection.

**Listing.** `CWD`, then `MLSD` without a path, so no name is taken for an option or a pattern. Without MLSD, `LIST` as Unix and Windows write it. Lines that cannot be read, and unsafe or double names, are counted. An encrypted list has to end with TLS's own goodbye: a list does not know its length. Servers that never say it can therefore not be listed. Without MLSD, a server may keep hidden files out of `LIST` whatever NSpace asks. A folder with only such files looks empty, and then it is up to the server to refuse to delete it.

**Versions.** With MLSD, size and date to the second, weak. With LIST no version at all, because its dates are to the minute or the day, without a time zone and often without a year. The entry says so with `version == nil`: the contract has no capability for it. The time zone is learned from one file with `MDTM`, for the eyes.

**550 means anything.** Missing, forbidden, exists, not empty. NSpace looks in the folder around the item, and takes a name for free only when that is certain.

**Replacing.** Servers differ in what `RNTO` does to a file in the way: replace, refuse, or delete first. NSpace never lets it come to that:

1. Upload to `.nspace-partial-…`, wait for the final answer, compare the size.
2. Rename the old file to `.nspace-old-…`.
3. Rename the new one to its name, which is free now, and look at it.
4. Delete the old one.

If step 3 is refused, the old file gets its name back. If the answer is lost, a new connection looks what is there. When neither is certain the effect is "unknown", nothing is deleted, and the message has the hidden name of the old file. Between 2 and 3 the name is missing, as the absence of `.atomicReplace` says. "Only if free" is a look just before, so a small gap is left.

**Connections.** Each open file has its own. When the server allows no more (421, or 530 next to one that works), a call waits for one to be given back, and then says so.

**Not done.** Proxies, client certificates, `ACCT`, active mode, and links to folders that only LIST shows as links.

### 4.5 SMB as built (P4)

SMB has no provider. macOS mounts the share (`NetFSMountURLAsync`), and its folder is a `.local` location. The pod `NetworkShares` holds the rules, behind a protocol for what macOS does (`ShareSystem`), so tests mount nothing. `ConnectionCenter+Shares.swift` joins it to the saved connections.

**Places.** A `.remote` location on an SMB connection stands for a folder that cannot be shown now: a saved tab, or a pane whose share went away. Nothing is listed or changed through it. It becomes the local folder once the share is mounted, by whomever, and its server has answered. A folder on the share of a saved connection is saved in the session as such a place. A connection without a share is to all shares of its server, and the first part of a path is then the share.

**Mounting.**
- Only an `smb://` address made by the pod goes to NetFS. It holds the server, the port and the share, never an account. Name and password go in as separate arguments.
- A share that is in macOS's mount table is used as it is. One that is mounted with another account is refused, not mounted a second time. Servers are compared by name; when one is known under two names, macOS's own "already mounted" is the second check. Nothing is unmounted at quit.
- With a user name, the password comes from NSpace's store and dialog, and macOS shows no dialog. Without one, macOS asks. A guest is only who ticked "Connect as a guest". Without a share, macOS shows its own list.
- A cancelled request is cancelled in NetFS. If macOS was just done, the share can still appear in the sidebar.

**Mount options.** `nosuid` and `nodev` are set: a server must not hand this Mac programs with another user's rights, or devices. The soft mount stays on, so that macOS gives up on a server that is gone. `quarantine` is not set: it would mark files for every app that uses the share, the Finder does not do it, and its effect on a share is not tested. A share the Finder mounted keeps the Finder's options.

**Signing and encryption.** macOS and the server agree on them. NetFS neither reports the result nor lets an app require it, so NSpace cannot tell whether a connection is encrypted, and says so in the settings of the connection. A server that refuses what macOS requires gives an error with a number at most. A user can require both for all shares in `/etc/nsmb.conf` (`signing_required`, `force_sess_encrypt`), and `smbutil statshares -a` shows what a mounted share uses. SMB has no server identity to confirm either.

**A server that stops answering.** What is mounted is read from the kernel's table (`getfsstat` with `MNT_NOWAIT`), which asks no server. The sidebar, saved bookmarks, the shelf, the status bar and the Trash checks use it, and take the path and the numbers it has instead of asking the share. The first question to a share is asked away from the main thread, with a limit of 5 seconds. A share that stays silent is not asked again until that question comes back, since each one holds a thread. At launch, a tab on a silent share without a saved connection opens the home folder. The limit accepted in section 7 stays: an open pane whose server goes away can still block in what asks the disk directly.

**Disconnecting.** macOS is asked to unmount, without force. When a file is open, or the server is silent for 20 seconds, NSpace says so and asks before it forces.

## 5. The in-memory provider

`InMemoryFileSystem` follows the contract in memory, with a profile for each column above (`.sftp`, `.ftp`, `.webDAV`, `.smb`, `.s3`, `.googleDrive`) and one with everything (`.full`). A test can:

- fail a chosen call, the nth time, with any code, before the change or after it (a lost answer);
- set a latency, which ends when the task is cancelled, or `hold` a call and act while it waits, without sleeping;
- go offline and come back;
- change files as another client would, and send unsafe names;
- limit space, file size and page size;
- count unfinished uploads, and read the log of calls.

It does not follow links, and treats them all as dangling. It does not queue calls above `maxConcurrentRequests`.

## 6. Plan for V2 to V7

Rules: each step is a commit that leaves the app working and all tests green. Only V2 edits `NSpaceContracts`; a later item that needs a change there asks for it as a commit of its own, merged first. No remote connection can be opened in the app before V2f, so a half-converted caller is never reached by a remote item.

### V2: local access behind the contract

| Step | Content | Owns |
|---|---|---|
| V2a | New pod `LocalFiles`: the provider for this Mac. Tests for no permission, full and ejected volume | `Sources/Pods/LocalFiles` |
| V2b | `FileItem` and `DirectorySnapshot` gain `location`, next to `url`. DirectoryReader reads through `FileSystemResolving`, keeps sorting and generations. Compare the time for a folder of 50,000 items with today | `Contracts.swift`, `DirectoryReader`, `DirectoryViewModel`, `AppDelegate` |
| V2c | Navigation and saved state use locations: history, breadcrumb, path field, sessions, bookmarks, stash. Old files still load, and older versions still read new ones | `BrowserState`, `BreadcrumbBar`, `PathEditorField`, `PaneViewController`, `WorkspaceManager`, `SidebarModel`, pods `SessionStore`, `BookmarkStore`, `StashStore` |
| V2d | `OperationSpec`, receipts, conflicts, trash and history steps use locations, with initializers from URLs. `FileConflict` carries both entries. Scheduler claims use `overlapKey`. A routing node sends all-local work to today's nodes | `Contracts.swift`, `OperationKernel`, `Scheduler`, `OperationHistory`, `TrashLedger`, `FileOpsCoordinator*`, `ConflictSheet` |
| V2e | Local-only features ask for `localURL` and are disabled, with a reason, when it is nil: open, Quick Look, terminal, AirDrop, tags, comments, hash, archives, sync, folder size, search, batch rename. Path-keyed stores ignore remote items | the three file views, `FileContextMenuBuilder`, `Formatters`, `InfoPanel`, `HiddenItems`, tool sheets |
| V2f | Remove `FileItem.url` and `DirectorySnapshot.directory` as URLs, so the compiler finds what is left. Add a lint rule against building a file URL from a display path. The gate for connections opens | all callers, `scripts/pod-lint-swift.sh` |

V2a runs alone. V2b, V2c, V2d are in order, because they share `Contracts.swift` and the view model. V2e can run next to V2d, except in files V2d owns.

### V3: transfers between two providers

| Step | Content | Owns |
|---|---|---|
| V3a | New pod `RemoteTransfer`: plan (walk, totals, name rules, conflicts), then one file at a time through reader and writer, two chunks in memory at most. Move is copy, check, delete with `expecting`. Tests between every pair of profiles | `Sources/Pods/RemoteTransfer` |
| V3b | Shortcuts: `move` and `copy` inside one provider; several small files at once within `maxConcurrentRequests` | the same pod |
| V3c | Wiring: routing node, async pause, new folder, rename, delete and trash on servers, undo rules, quarantine | `FileOpsCoordinator*`, `Scheduler`, `AppDelegate` |

**V3c as built.** `RemoteOperationNode` in the app takes every operation with a server in it. Transfers and renames go to `RemoteTransfer`, and new items, trash, restore and delete to a small pod of their own, `RemoteOps`.

- Views hand places to `FileOpsCoordinator+Servers`. When all of them are on this Mac, the call goes to the method for URLs that was there before.
- A receipt lists its `changes`: created, moved, or joined with something that was there. History takes them as they are, with versions, and guesses nothing. A file that has no version is not offered for undo.
- Undo looks at every item first. One that changed, a new item in a created folder, or a taken old place refuses the whole line.
- A move that stopped half way can be undone only for the items that went over completely.
- A lost answer is looked into with `stat`, and what is still unknown is a failure that says so. Nothing is sent twice.
- One connection counts as one volume for a drop: it moves there, and copies everywhere else.
- Items on a server are on the pasteboard in a type of this app, never as a path or a promise. So nothing can be dragged or pasted into another app yet.
- A name that the destination refuses is reported, and the item is left out. The conflict panel does not ask for another name.
- Items in a server's trash are not in the ledger, since Put Back is a command of the Trash folder and a server's trash is not browsed. Undo brings them back within the session, or from the history.

### V4: connections

| Step | Content | Owns |
|---|---|---|
| V4a | New pod `CredentialStore`: Keychain behind `CredentialSource`, with an injected store so tests never touch the login Keychain | `Sources/Pods/CredentialStore` |
| V4b | New pod `ConnectionStore`: profiles, accepted keys and certificates, address parsing that refuses secrets | `Sources/Pods/ConnectionStore` |
| V4c | Connection manager window, password and trust dialogs, sidebar section, "copy address" | new `ConnectionManager*.swift`, `SidebarModel` |

### V5: cache, offline, reconnect

| Step | Content | Owns |
|---|---|---|
| V5a | New pod `RemoteSession`: a provider that wraps another. It caches listings, repeats reads, polls, and publishes online, offline and reconnecting | `Sources/Pods/RemoteSession` |
| V5b | Wiring: age and offline mark in the pane, disabled commands, Reconnect | `DirectoryViewModel`, `PaneViewController`, `StatusBarView` |

**V5b as built.** `ConnectionCenter` makes one `RemoteSession` per connection. Each folder on screen, a column included, has a `ServerFolder` in the app: it follows the session, keeps the last list, and says how old it is and what is wrong.

- A list is called current only while the session is online and the list is younger than twice the polling interval. Anything else shows an age. A folder without a list never borrows the one of the folder before.
- When the server is gone the list stays. When the server *answers* that the folder is gone or forbidden, the list goes: keeping it would be a lie, not a cache.
- Sorting, hidden files and tag filters work on the last list and ask nobody.
- A pane follows its server only while it can be seen. A layout that hides it, a covered or minimized window, or another Space ends the streams, the polling, the reconnection and the timer of the age. A test moves the clock by an hour and counts requests and sleepers: none.
- After a refused sign-in, a refused identity, or Disconnect, only the user asks again. A window that comes back does not.
- Disconnect, and an edit of the connection, close the session for good, so that nothing on its way uses the old settings. When one pane connects again, the others go on with its session.
- A command that needs the server says "offline" only where it would work otherwise: a command that is for files on this Mac keeps that reason.

### V6: edit remote files

| Step | Content | Owns |
|---|---|---|
| V6a | New pod `RemoteEdits`: a private folder per edit, a manifest that survives a crash, states clean, dirty, uploading, conflict and failed. Upload with `.replace(expecting:)`. A dirty copy is never removed without asking. The app passes the change signal in, because pods do not import DirectoryWatch | `Sources/Pods/RemoteEdits` |
| V6b | Wiring: open a remote file, the panel of unsaved uploads, a question at quit | new `RemoteEditsPanel.swift`, the open action, `AppDelegate` |

As built (V6b), in `RemoteEditing.swift`:

- A save is sent after a second without another change, so an app that saves in several steps, or takes the file away in between, is not caught half way. Saves during an upload go after it.
- What an earlier run left is shown and never sent unasked. Nor is a copy that became empty: that is what an app leaves when it stops in the middle of a save.
- An upload that failed is tried again by the next save or by the user, not by a timer.
- A copy without changes stays, because the app that has it open can still save. It goes at a launch 30 days after its last use, or with Remove Copy.
- A save in most apps puts a new file in place, without the mark of a download. The pod puts the mark back when it notices the save, and insists on it before the copy is opened again.
- Quitting reads the copies again, asks, and waits at most 20 seconds for an upload and 3 for transfers to stop. No answer loses a change.

### V7: conformance suite

| Step | Content | Owns |
|---|---|---|
| V7a | One function per rule of the contract, taking a provider factory and its capabilities. Starts from `InMemoryContractTests`. Runs on every in-memory profile, then on `LocalFiles` | `Tests/NSpaceTestSupport/ProviderConformance.swift` |
| V7b | What needs a real server: a silent server and cancellation, lost answers, a broken upload. A small scripted server on the loopback address, for phase 3 | `Tests/NSpaceTestSupport/ScriptedServer.swift` |

The suite must not import Testing in `NSpaceTestSupport`, because `swift build` compiles that target without it. Each check throws a description, and the test target reports it.

### Order

```text
V1 --+-- V2a -- V2b -- V2c -- V2d + V2e -- V2f -- V4c -- V5b -- V3c -- V6b
     +-- V7a (then on LocalFiles) -- V7b
     +-- V3a -- V3b
     +-- V4a, V4b
     +-- V5a
     +-- V6a
```

Right after V1, six lanes can start: V2a, V3a, V4a with V4b, V5a, V6a and V7a. They only add new pods or files, plus the pod names in `Package.swift`, and are tested against the in-memory provider. All wiring waits for V2f and is merged in the order shown, because its steps meet in the pane and the coordinator.

## 7. Decided by the owner

The first two on 2026-12-24, before phase 3:

1. **SSH (P1, P6): the system's `/usr/bin/ssh`.** macOS offers apps no public SSH library, so NSpace speaks SFTP through the system's own tool. No dependency, and the user's keys, `~/.ssh/config` and agent keep working. Not chosen: a library, which would need a review and our own security updates.
2. **SMB (P4): mounting through macOS.** A mounted share is a `.local` location, so nearly everything works on it. Accepted limit: a share whose server stops answering can block for a while. Not chosen: our own SMB client, a large amount of security-sensitive code for little gain.
3. **App Transport Security (P3, P5), on 2026-12-25: an exception for the whole app** (`NSAllowsArbitraryLoads` in `Support/Info.plist`), and NSpace's own checks for each connection. macOS only takes exceptions for servers known when the app is built, and here the user types them. `NSAllowsLocalNetworking` alone would leave out a server elsewhere that the user accepts knowingly. The extensions keep the full protection. The rules are in 4.3.
