# NSpace roadmap

Goal: reach feature parity with QSpace Pro 7.0.4 as a reliable native macOS app, without copying any QSpace code, assets or license logic.

Last updated: 2026-11-04.

## How to use this file

- Tick a box in the same PR that finishes the item.
- Every item has an ID, a size and its dependencies. Refer to the ID in branch names and commits, for example `feat/L03-batch-rename`.
- Add new work here before starting it.

| Size | Meaning |
|---|---|
| S | One focused change in one module |
| M | One feature, several files |
| L | A new module or a cross-cutting change |
| XL | Needs a design note before coding |

### Definition of done

An item is done only when all of this is true. There is no lighter standard for personal use.

- Behaviour is covered by tests, including failure cases: no permission, disk full, volume ejected, cancelled.
- Errors reach the user. No `try?` on a path that can lose data.
- Long work shows progress, can be cancelled, and leaves no partial output.
- Destructive actions can be undone or ask first.
- Works with keyboard and VoiceOver, in light and dark mode, and in all view modes.
- Idle CPU stays at 0.0% with four panes open.
- `scripts/test.sh`, `pod-lint-swift.sh`, `grid-lint.sh` and `ui-smoke.sh` pass.
- A change to how folders are read, shown or watched also passes `scripts/perf.sh`, on a Mac that does nothing else.

## What can run in parallel

```text
Phase 0  Safety baseline
  Tracks A to F run in parallel; G runs alongside them
        |
Gate 0: all P0 items closed, CI green  <-- required before any new feature
        |
Phase 1  Local parity
  Lanes 1 to 7 run in parallel, after their own first item
        |
Phase 2  Virtual file system  <-- sequential, blocks phases 3 and 4
        |
Phase 3  Protocols              Phase 4  Cloud
  Each protocol in parallel       Each provider in parallel
        |                              |
        +--------------+---------------+
                       |
Phase 5  Release quality
```

Rules for parallel work:

1. One lane, one git worktree, one branch.
2. A lane owns its files, listed under its heading. Two lanes must not edit the same file at once.
3. `Sources/NSpaceApp/MainMenu.swift`, `FileContextMenuBuilder.swift`, `SettingsWindowController.swift`, `KeyBindings.swift`, `Package.swift` and `Resources/en.lproj/Localizable.strings` are shared. Changes there are small, added last, and merged one at a time.
4. Changes to `Sources/NSpaceContracts` are never parallel: merge them first, then rebase the lanes.
5. New capability goes in a new pod under `Sources/Pods`, which is what makes lanes independent.

## Current state

Already in place, inherited from NSpace 0.19.27:

- [x] Multi-pane layouts, workspace tabs and session restore
- [x] List, icon and column views
- [x] Copy, move, rename, undo and conflict panel
- [x] Trash with Put Back, and permanent delete
- [x] Stash shelf with AirDrop
- [x] Search by name, content and kind, including hidden files
- [x] Sidebar bookmarks and volumes
- [x] Quick Look and Get Info
- [x] Compress to zip and tar.gz, extract tar, zip, gz, bz2 and xz
- [x] Configurable shortcuts, global hotkey and appearance settings
- [x] Reveal takeover, and "Open in NSpace" from Finder's Services menu

Done in the fork:

- [x] Self-updater removed
- [x] Repository in English
- [x] Unit tests build with Command Line Tools

## Phase 0: Safety baseline

Come from the 2026-11-04 code audit, by reading the code. Each fix starts with a test that reproduces the problem. If it cannot be reproduced, record that and close the item.

### Track A: Transfer engine

Owns `Sources/Pods/Transfer`. Sequential within the track.

- [x] **A1** (L) Atomic replace: copy to a temporary name, then swap, so a failed copy keeps the old target. `InternalEngine.swift:75`
- [x] **A2** (M) Stop treating unreadable folders as empty, which can delete the source on a cross-volume move. `InternalEngine.swift:119`
- [x] **A3** (M) Delete the source of a cross-volume move only after verifying the copy. `InternalEngine.swift:97`
- [x] **A4** (M) Block a folder moved or copied into itself, and moves that replace a parent of the source. `InternalPlan.swift:166`
- [x] **A5** (M) Preserve symlinks as symlinks, handle cycles and dangling links. `InternalEngine.swift:109,206`
- [x] **A6** (S) Copy with `COPYFILE_EXCL` so a file that appears after the conflict check is not overwritten. Files were already safe (`COPYFILE_CLONE` implies EXCL); a folder appearing in that window was merged into, which is fixed.
- [x] **A7** (M) Remove partial output when a folder copy is cancelled.
- [x] **A8** (S) Make merge replace file over file only, as its contract says. `InternalEngine.swift:128`

### Track B: Archives

Owns `Sources/Pods/ArchiveEngine`.

- [x] **B1** (M) Extraction must not delete an existing item without asking. `InternalArchive.swift:177`
- [x] **B2** (S) Pass `--` before file names so a name starting with `-` is not read as an option; check zip `-TT` exposure. `InternalArchive.swift:59,63`
- [x] **B3** (S) Read process pipes while running to avoid a hang on large output. `InternalProcess.swift:35,71`
- [x] **B4** (M) Stop putting passwords on the command line, and stop accepting a password for tar.gz. `InternalArchive.swift:58,62,141`
- [x] **B5** (S) Handle selections from several folders. `InternalArchive.swift:24`

### Track C: Trash and recovery

Owns `FileOpsCoordinator.swift`, `Sources/Pods/Eraser`, `Sources/Pods/TrashLedger`.

- [x] **C1** (S) Use the move receipt in restore, so a failed move cannot rename an unrelated file. `FileOpsCoordinator.swift:408`
- [x] **C2** (S) Keep the Put Back record until restore succeeds. `FileOpsCoordinator.swift:198`
- [x] **C3** (S) Keep Put Back records for items that failed to delete. `FileOpsCoordinator.swift:175`
- [x] **C4** (M) Apply the "not into Trash" guard to drops, F5/F6 and the stash. `FileOpsCoordinator.swift:351`
- [x] **C5** (S) Keep ledger entries for unmounted volumes. `TrashLedger/Node.swift:80`
- [x] **C6** (S) Resolve symlinks in the Eraser fence check. `Eraser/Contract.swift:27`

### Track D: Saved data

Owns `Sources/Pods/BookmarkStore`, `StashStore`, `SessionStore`.

- [x] **D1** (M) A corrupt JSON file must be kept aside and reported, never overwritten. `TrashLedger/Node.swift:73`, `StashStore/Node.swift:74`, `BookmarkStore/Node.swift:128`
- [x] **D2** (S) Report failed bookmark writes instead of showing success. `MainWindowController.swift:316`
- [x] **D3** (S) Add a way to clear the local history of opened paths. `Sources/Pods/Frecency`

### Track E: App entry points

Owns `AppDelegate.swift`, `FinderIntegration.swift`, `UISelfTest.swift`.

- [x] **E1** (M) Harden `nspace://`: separate open from reveal, reject network and automount paths, do no blocking work on the main thread. `AppDelegate.swift:183`
- [x] **E2** (M) Compile `UISelfTest` and all environment test hooks out of release builds. `AppDelegate.swift:34`, `UISelfTest.swift:11` Open: `MainWindowController.swift:227,231` still read `NSPACE_UITEST` in release, and `ui-smoke.sh:6` must build with `build-app.sh debug`.
- [x] **E3** (M) Isolate test runs from real preferences, bookmarks, stash and clipboard. `MainWindowController.swift:46`, `AppDelegate.swift:140`
- [x] **E4** (S) Provide a way to restore the system Reveal setting. `FinderIntegration.swift:69` Open: `FinderIntegration.restoreSystemReveal()` exists; the Settings button still has to be added.
- [x] **E5** (S) Stop storing the last opened path in defaults. `AppDelegate.swift:206`

### Track F: Interaction safety

Owns `ConflictSheet.swift` and the drop handlers in the three view controllers.

- [x] **F1** (S) Replace must not be the Return default. `ConflictSheet.swift:216`
- [x] **F2** (S) Drop feedback must match the action taken. `FileIconGridViewController.swift:838`, `FileColumnViewController.swift:351`
- [x] **F3** (S) Honour the terminal setting in all view modes. `FileIconGridViewController.swift:663`

### Track G: Engineering

Owns `.github`, `scripts`, docs.

- [x] **G1** (M) Run build, tests and lints on every pull request. Proven on `macos-26` with Xcode 26.6, including the `hdiutil` volume tests.
- [x] **G2** (S) Pin workflow actions to commit hashes, and restrict token permissions. `release.yml:15,36`
- [x] **G3** (S) Install the pre-commit checks the docs promise, or remove the claims. `scripts/install-hooks.sh` installs them; run it once per clone. meta-doctor claims removed: it is not in this repository.
- [x] **G4** (S) `ui-smoke.sh` must not kill a running NSpace. `ui-smoke.sh:7`
- [x] **G5** (S) Fix `build-app.sh` path handling and `run.sh` install order. `build-app.sh:48`, `run.sh:8`
- [x] **G6** (S) Correct the docs where they disagree with the code: `spec.md`, `PRODUCT.md`, `DESIGN.md`, `README.md`.
- [x] **G7** (S) Add a failure-injection test helper shared by tracks A to D. Do this first.

### Track H: Phase 0 follow-ups

Found while closing tracks A to F. H1 to H3 touch shared files, so they run one at a time.

- [x] **H1** (M) Show `takeProblem()` from the stores in the UI, and give TrashLedger the D1 treatment. Closes D1
- [x] **H2** (S) Settings: clear history (D3), restore Finder for Reveal (E4), and no "0 restored" toast after a failed seed restore. Closes D3 and E4
- [x] **H3** (S) Refuse Trash drops in `validateDrop` through `FileOpsCoordinator.isTrashDestination`, with a message instead of a beep
- [x] **H4** (S) Update text after password removal (B4): `Contracts.swift:109`, `settings.archiveCryptoNote`, `README.md`
- [x] **H5** (M) Add an `NSpaceAppTests` target and drop the symlinks in `Tests/NSpaceKernelTests/AppEntryPoints`
- [x] **H6** (S) Restore: use landed URLs from receipts, skip redo after a failed restore, keep records for trashed dangling links
- [x] **H7** (M) Keep folder dates, tags and modes on cross-volume moves, and clean leftover `.nspace-transfer-*` items after a crash
- [ ] **H8** (S) Check a drop with the "move" preference and Option held. AppKit may refuse it
- [ ] **H9** (M) Run `ui-smoke.sh` on the merged code, then check by hand: Return in the conflict panel, drops, terminal, Put Back, `nspace://`
  - 2026-11-05 run on main: 237 passed, 5 failed. All 5 read `~/.Trash` (I-62, I-63, I-64) and report it unreadable. Likely cause: the test build has no Full Disk Access. Rerun after granting it to the debug build

**Gate 0:** tracks A to F and H closed, and G1 in place. No Phase 1 work merges before this.

## Phase 1: Local parity

Lanes run in parallel. Depends on Gate 0.

### Lane 1: File metadata

New pod `FileMetadata`.

- [x] **L01** (M) Finder tags: read, set, filter, sort and a tag picker
- [x] **L02** (S) Finder comments
- [x] **L03** (M) File colours and rules
- [x] **L04** (M) Custom folder icons and emoji, folder styles
- [x] **L05** (M) Kind groups with a manager
- [x] **L06** (S) Set default app per file kind

### Lane 2: Batch tools

New pods `BatchRename`, `FileHash`, `ImageConvert`.

- [x] **L10** (L) Batch rename: processors, sequence, date, case, replace, preview and collision check
- [x] **L11** (M) Batch rename presets and logs, with undo
- [x] **L12** (S) Quick rename variant for a few files
- [x] **L13** (M) File hash: MD5, SHA-1, SHA-256, compare, cancel
- [x] **L14** (M) Image conversion and resize. Vision-based actions stay a later option
- [x] **L15** (M) Match and select by pattern
- [x] **L16** (S) Text processing of selected names
- [x] **L17** (S) Merge and flatten folders, depends on A8

### Lane 3: Viewing

Owns the view controllers and `Sources/Pods/IconThumb`.

- [x] **L20** (L) Side preview panel, with configurable actions
- [x] **L21** (L) File inspector panel
- [x] **L22** (M) View options per folder, and saved view styles with a manager
- [x] **L23** (M) Custom hidden items and exclusion rules
- [x] **L24** (M) Folder sizes in list view, with a setting
- [x] **L25** (M) Icon view options: size, spacing, label position
- [x] **L26** (S) Keyboard selection with Space
- [x] **L27** (M) Photos library browsing

### Lane 4: Navigation

Owns `BreadcrumbBar.swift`, `PathEditorField.swift`, `SidebarViewController.swift`, `TabBarView.swift`.

- [x] **L30** (M) Recent tab switcher
- [x] **L31** (M) Quick locations and go-to-bookmark panel
- [x] **L32** (M) Quick launcher with commands
- [x] **L33** (M) Sidebar item accent colours and palettes
- [x] **L34** (M) Tab drag-out and reorder
- [x] **L35** (S) Bring to active Space, drag-shake gesture

### Lane 5: Operations

Owns a new `Scheduler` pod and `ProgressWindowController.swift`. Depends on track A. L41 and L42 depend on L40.

- [x] **L40** (L) Scheduler: queue, priorities, per-path locks, pause and resume
- [x] **L41** (M) Task list window and toolbar status
- [x] **L42** (M) Operation history with undo groups
- [x] **L43** (L) Local folder sync: compare, filters, presets, direction, dry run. Must show a plan before any delete
- [x] **L44** (M) New file templates, with `$date(format)` names

### Lane 6: Archives

Owns `Sources/Pods/ArchiveEngine`. Depends on track B.

- [x] **L50** (L) Browse inside archives without extracting
- [x] **L51** (M) Quick Look inside archives
- [x] **L52** (L) 7z and RAR extraction, after a license and dependency review. Plain 7z and RAR work through the system `tar`.
  - Known gap, accepted by the owner on 2026-12-24: encrypted and split 7z or RAR archives are not supported. See the review below
- [x] **L53** (M) Compression settings and password list stored in Keychain

#### Review for L52: 7z and RAR

No dependency was added. Checked on macOS 26 (Darwin 25.5) with `/usr/bin/tar`, which is bsdtar 3.5.3 on libarchive 3.7.4. What is in place:

| Case | Status without a dependency |
|---|---|
| 7z: browse, Quick Look, extract | Works. The tests create archives with `tar --format=7zip` |
| RAR 4 and RAR 5: browse, Quick Look, extract | Works on stored data, tested with fixtures built byte by byte. Compressed RAR needs a real-world archive, see the manual checklist |
| RAR with encrypted entries | Refused by tar on compressed data, and the error reaches the user. Tested with a RAR 4 fixture. An encrypted entry stored without compression passes that check and should fail on its checksum: not tested on a real file |
| Password-protected 7z, or 7z with encrypted names | Not supported by libarchive, as far as its source goes. Not tested: no tool here can create one |
| Split archives (`.part1.rar`, `.r00`, `.7z.001`) | Not supported: `tar -f` opens one file. `.r00` and `.7z.001` are not offered. `.part1.rar` is offered and should fail at the volume's end: not tested on a real file |
| Creating RAR | Impossible without RAR's own software, and out of scope |

Other tools on the system: `xar` and `unzip` read neither format. There is no `7z`, `7zz`, `unrar` or `unar` on a stock Mac. Apple ships libarchive as a library without headers; linking it would bring passwords for zip only, run hostile data inside the app process, and rely on an undocumented API, so that route is rejected.

Limit of the current route: this behaviour is not documented by Apple, so a macOS update could change the formats tar reads. A failure then shows as an error, and tests catch it.

**Decided on 2026-12-24: option 1.** These were the options for encrypted and split 7z and RAR. Licence notes are from memory of the projects' terms; read the current text before shipping anything.

1. **Stay with the system `tar`.** Nothing to ship or maintain. Encrypted and split archives stay unsupported, and L52 closes with that recorded as a known gap.
2. **Use a tool the user installed** (`7zz` or `unar` from Homebrew), looked up in known locations, and offered only when found. Nothing to ship and no licence impact. The app starts trusting a binary outside `/usr/bin`, and the feature differs between machines.
3. **Bundle 7-Zip's `7zz`.** Covers everything for reading. LGPL 2.1 with a BSD part, plus the unRAR restriction: its RAR code must not be used to create a RAR compressor. As a separate process in an MIT app this is workable, with notices and source pointers. Costs: signing and notarizing a third-party binary, and security updates become ours. It needs an exception to "no third-party dependencies".
4. **Bundle `unar`.** LGPL, covers RAR and 7z with passwords, but its release pace is slow, which matters for a parser fed hostile files. Same costs as option 3.

Reopen with option 3 only if encrypted RAR or 7z turns out to be a real need.

### Lane 7: System integration

Owns new app extension targets. L60 and L61 need a proper Xcode target or an equivalent build step.

Build step, no Xcode needed: each extension is a plain SwiftPM executable whose main hands over to `NSExtensionMain`. `scripts/build-app.sh` wraps every folder under `Support/Extensions` (its Info.plist and sandbox entitlements) into `Contents/PlugIns/<name>.appex` and signs it before the app. `scripts/check-bundle.sh` checks the result in CI and in the release job. Extensions read what the app publishes in `Application Support/NSpace/Extensions` (ExtensionBridge pod) and ask for work only through `nspace://stash` links that carry its secret.

- [x] **L60** (L) Finder Sync extension with badges
- [x] **L61** (M) Share extension for the stash
- [x] **L62** (L) AppleScript support: windows, panes, selection, stash
- [x] **L63** (S) More Services: hash, batch rename, add to stash
- [x] **L64** (M) Context menu customization
- [x] **L65** (M) Preferences export and import
- [x] **L66** (M) Workspace and window management options, app exclusions
- [x] ~~**L67** (M) Desktop mode, if it is still useful on macOS 26~~ **Dropped** (2026-11-08). A desktop mode means a borderless NSpace window at desktop level in place of Finder's desktop icons. On macOS 26 it would fight the system rather than help: hiding Finder's icons means writing Finder's own preferences and relaunching it; the window would cover desktop widgets; "Click wallpaper to reveal desktop" and Stage Manager move ordinary windows aside to show Finder's desktop, not ours; and each display and Space needs its own window, kept in step forever. What it offers is already here: Desktop is a sidebar place, the global hotkey and Bring to Active Space (L35) put a window in front from any Space, and the drag-shake summons the stash shelf for a drop. Revisit only if macOS gives apps a supported desktop layer.
- [x] **L68** (M) French localization
  - Known gap: the AppleScript dictionary has no localization mechanism, so its terms and descriptions stay in English

**Gate 1:** all local items closed or explicitly dropped below.

## Phase 2: Virtual file system

Sequential. Nothing in phases 3 and 4 starts before this is merged. Depends on L40 and track A.

- [x] **V1** (XL) Design note: a file system provider contract covering list, stat, read, write, move, delete, watch, cancellation and capability flags. See `docs/design/virtual-file-system.md`, which also splits V2 to V7 into steps
- [x] **V2** (L) Move local file access behind the contract, with no behaviour change
  - [x] V2a `LocalFiles`, the provider for this Mac
  - [x] V2b `FileItem` and `DirectorySnapshot` carry a location, and DirectoryReader reads through the contract
  - [x] V2c Navigation and saved state use locations
  - [x] V2d Operations, conflicts, trash and history use locations. An operation, or an undo, that names a server is refused with a message until V3c
  - [x] V2e Local-only features are disabled, with a reason, away from this Mac. The table is `RemoteGate`: V3c and V4c take their commands out of it
  - [x] V2f `FileItem.url` is gone, `pod-lint-swift.sh` refuses a path built from display text, and a pane can show a folder on a server. Nothing in the app connects yet: that comes with V4c and phase 3
- [x] **V3** (L) Streaming transfers between any two providers
  - [x] V3a: pod `RemoteTransfer`, one file at a time, and moves that keep the original until its copy is confirmed. Tested against the in-memory servers only
  - [x] V3b: moves and copies done by the server itself, small files side by side
  - [x] V3c: copy, move, rename, duplicate, new items, delete and trash on servers, with conflicts, pause, history and undo. Pod `RemoteOps`. Tested with in-memory servers and macOS's own sftp-server. Not yet: dragging a server's item into another app, and a new name for one that the destination refuses
- [x] **V4** (M) Keychain credential store and connection manager UI
  - [x] V4a and V4b: credential store, saved connections, trusted keys, manager window
  - [x] V4c: password and trust dialogs, server addresses in the address field, "copy address", a warning and a mark for connections without encryption, Connect in the manager and the sidebar. Tested with in-memory servers, and the SFTP pod against a private sshd
  - A protocol adds one line to `Sources/NSpaceApp/RemoteProviders.swift`, and Connect, the sidebar, the address field and saved tabs follow. `ConnectionCenter` makes one provider per connection. Providers that know a home folder implement `locate`
  - Connections pod: `ConnectionLibrary` (connections and their secrets), `TrustStore` (SSH host keys and TLS exceptions), `SSHConfig`, `ConnectionAddress`. Providers get them through `SavedCredentialSource` and `SavedServerTrust`; the password and trust dialogs, the address field and "copy address" are still to do, with the first protocol. Connect stays off until phase 3 brings a protocol
- [x] **V5** (M) Remote listing cache, offline state and reconnect
  - [x] V5a: pod `RemoteSession`, a provider around another one, with the cache, repeated reads, polling, and the state of the connection
  - [x] V5b: age and offline mark in the pane, disabled commands, Reconnect. `ConnectionCenter` hands out one `RemoteSession` per connection, and `ServerFolder` follows one folder of it, only while its pane can be seen. The "server is offline" reason applies to each command as V3c opens it on servers
- [x] **V6** (M) Edit remote files: download, watch, upload, with a dirty files panel
  - [x] V6a: pod `RemoteEdits`. Unsent changes survive a crash, a failed upload and a changed remote file. The server's file is replaced only if it is still the one that was opened, or when the user says so
  - [x] V6b: files of a server open in their app, saves are sent by themselves, conflicts and unsent changes are in a panel (Go > Files Open from Servers), and quitting asks. `RemoteEditing` decides when to send, the pod whether it may. Tested with in-memory servers and the real folder watcher, without real editors. Not yet: Quick Look on a server, opening links, a new attempt by itself when a lost connection is back (saving again or Try Again does it)
- [x] **V7** (M) Conformance test suite every provider must pass
  - [x] V7a: one function per rule (`Tests/NSpaceTestSupport/ProviderConformance.swift`), passed by every in-memory profile. A provider with one planted mistake fails each time
  - [x] V7a on `LocalFiles`: every rule in temporary folders, except the one that would use the real Trash. Listings now carry a version, which adds about 10 % to a folder of 50,000 files
  - [x] V7b: a silent server, lost answers and a broken upload, against a scripted server on the loopback address (`Tests/NSpaceTestSupport/ScriptedServer.swift`)

## Phase 3: Protocols

Each provider is its own pod and can run in parallel. Depends on V7. Dependency reviews come first: no library goes in unread, given the audit history of this project.

- [ ] **P1** (L) SFTP, through the system's `/usr/bin/ssh`. Decided on 2026-12-24
  - [x] Pod `SFTP`: the provider. It passes the conformance suite against macOS's own `sftp-server`, with and without OpenSSH's extensions. Hostile, silent and dying servers are scripted, and ssh is tested against a private sshd on the loopback address. See 3.10 of `docs/design/virtual-file-system.md`
  - [x] Wiring: a connection opens it, with the password and trust dialogs, and one-time codes (V4c)
  - [ ] Tried against real servers: another SSH server than OpenSSH, a NAS, a slow line
  - [ ] Security keys (their PIN and touch), which need a question the contract does not have
- [ ] **P2** (M) FTP and FTPS
  - [x] Provider: pod `FTP` over a checked socket with the system's TLS. Passes the conformance suite against an FTP server written for the tests, which is no real one, in four profiles: MLSD or LIST, with and without TLS, session reuse demanded, few connections. Scripted hostile servers too. Why this transport, and how it writes safely: `docs/design/virtual-file-system.md`, 4.4
  - [x] App: open a saved FTP or FTPS connection through the provider, with the way encryption begins, `ftp://`, `ftps://` and `ftpes://` in the address field, and the questions of P3
  - [ ] Check against real servers: vsftpd, ProFTPD, Pure-FTPd, FileZilla Server, IIS, a NAS. See the manual checklist
  - [ ] Servers that have only TLS 1.3. The system's TLS that FTPS needs ends at 1.2
- [ ] **P3** (M) WebDAV
  - [x] Provider: pod `WebDAV` over URLSession. Passes the conformance suite against the Apache of macOS, with and without Digest, and tests against scripted hostile servers. How it writes safely: `docs/design/virtual-file-system.md`, 4.1
  - [x] App: open a saved WebDAV connection through the provider, with the certificate question and the consent to an unencrypted password
  - [x] App Transport Security: an exception for the app, decided by the owner on 2026-12-25, and NSpace's own rules for http, certificates and redirects in `NSpaceWeb`. The design note has them in 4.3
  - [ ] Check against real servers: Nextcloud, a NAS, rclone. See the manual checklist
- [ ] **P4** (M) SMB, mounted by macOS: connect, save and reconnect a share, no SMB client of our own. Decided on 2026-12-24
  - [x] Pod `NetworkShares` over NetFS: mount, reuse, look with a time limit, disconnect. Tested against a fake macOS, and unmounting against a disk image. No share was mounted. How it works: `docs/design/virtual-file-system.md`, 4.5
  - [x] App: connect from a saved connection and the address field, saved tabs that offer to reconnect, disconnect that asks before it forces, "Connected" in the sidebar
  - [x] A share whose server is gone does not hold up launch, session restore or the sidebar
  - [ ] Check against real servers: a Mac, a NAS, Windows, Samba. See the manual checklist
  - [ ] For the owner: whether NSpace should mount with `quarantine`. It does not now, see 4.5
- [ ] **P5** (L) S3 and S3-compatible, with multipart upload
  - [x] Provider: pod `S3` over URLSession, signature version 4 checked against Amazon's published examples. Passes the conformance suite against a small server written for the tests, which is not a real S3, and tests against scripted hostile servers. How it works: `docs/design/virtual-file-system.md`, 4.2
  - [x] App: open a saved S3 connection through the provider, with fields for the region, the bucket and path-style addresses, and a session token
  - [x] App Transport Security: the exception and the rules of P3, through the same code (`NSpaceWeb`)
  - [ ] Check against real servers: Amazon, MinIO, Cloudflare R2, a NAS. See the manual checklist
- [ ] **P6** (M) Remote commands over SSH, and a process console. Through the system's `ssh`, like P1
  - [x] `NSpaceSSH`: starting ssh, host keys, questions and stopping, shared by the pods that use ssh. SFTP behaves as before
  - [x] Pod `RemoteCommands`: one command in a folder, with items as arguments. Quoting is tested with hostile names in sh, dash, bash, ksh and zsh and in five locales, the runs against a private sshd on the loopback address. See 3.11 of `docs/design/virtual-file-system.md`
  - [x] Console window: Run Command… in the Go menu and the context menus, live output, status, Stop, Run Again, Copy, Clear, recent commands in memory, a question at close and at quit
  - [ ] Checked against real servers: a Linux server, a NAS, an account for SFTP only, Windows (manual checklist)

## Phase 4: Cloud

Each provider can run in parallel. Depends on V7 and a shared OAuth item.

- [ ] **C10** (M) Shared OAuth client using the system browser, tokens in Keychain. Do this first
- [ ] **C11** (L) Google Drive
- [ ] **C12** (L) Dropbox
- [ ] **C13** (L) OneDrive
- [ ] **C14** (M) iCloud Drive status: download, evict, progress
  - [x] Pod `CloudStatus` over macOS's public calls, tested against a fake macOS. No real cloud folder was read. Remove Download only calls `evictUbiquitousItem`, and is refused for anything not known to be uploaded, inside folders too
  - [x] App: a badge with text for VoiceOver in list, icon and column views, for rows that have a view only; Download Now, Remove Download and Stop Download in the File menu, and in the context menu for items of a cloud folder
  - [x] Work that nobody asked a download for no longer causes one: thumbnails, the side panel's preview and inspector, folder sizes, the search's own walk, and Folder Sync by contents, which now stops and says so
  - [ ] Check against a real iCloud Drive, and against Dropbox, OneDrive or Google Drive. See the manual checklist
  - What macOS does not give without an iCloud entitlement: `NSMetadataQuery` with the iCloud scopes, and so its percentages. The percentage and Stop Download depend on the `Progress` that the cloud's process publishes for a file. Without one, the badge says "Downloading" and Stop Download says that macOS offers no way
  - Still downloads, because the command needs the contents, and does not say so first: Copy, Compress, Duplicate, File Hash, Convert Images, uploads to a server, Quick Look with Space, and opening. Moving a folder within the same cloud lists all of it first, which can fetch the lists of folders that are only in the cloud (`preScan` in `InternalPlan.swift`). So do Folder Sync by size and date, and the icon of an app that is only in the cloud may read its bundle
  - The search does not say that it left out the inside of folders that are only in the cloud. Names that Spotlight knows are still found
- [ ] **C15** (M) Box

Each provider needs a developer app registration, owned by the maintainer.

Optional, only on request: Aliyun Drive, Aliyun OSS, Baidu Netdisk, Tencent COS, Qiniu, Upyun.

## Phase 5: Release quality

Can run in parallel with phases 3 and 4.

- [ ] **R1** (M) Developer ID signing, hardened runtime and notarization. Needs an Apple Developer account
- [ ] **R2** (M) Signed updates, if updates return: signature check, no automatic install without consent
- [x] **R3** (M) Performance suite: large folders, four panes, idle CPU, memory. `scripts/perf.sh`, with a budget for every number
- [ ] **R4** (M) VoiceOver and keyboard audit. Open: a person still has to go through the manual checklist
  - [x] Every control has a role and a name, held by a test that walks the windows (`AccessibilityAudit`): a new window gets one line in `AccessibilityWindowTests`
  - [x] The main window from the keyboard: Next Area and Previous Area (⌥⌘→, ⌥⌘←), Tab from control to control outside the files, Escape back to the files. Return never picks a destructive answer
  - [x] Reduce Motion, Increase Contrast and Differentiate Without Colour where the app draws, inks for problem text with a contrast of 4.5 or more, list text up to 18 pt
  - [x] Announcements: the end of file operations, failures, results, keyboard selection. The same words are not repeated
- [ ] **R5** (S) Support for macOS 27
- [ ] **R6** (S) First public release and install guide

## Manual test checklist

Things only a person can judge in the running app. Use `~/nspace-test` files only. Automated checks are not listed here. Tick items as you test them, and add a note when something is wrong.

### Conflicts and transfers

- [ ] Copy a file over an existing one: the panel opens, and Return chooses Keep Both
- [ ] Replace on purpose: the target is replaced and nothing else changes
- [ ] Cancel a large copy: no partial file remains in the target
- [ ] Copy a folder holding a symlink: the link stays a link
- [ ] Try to copy a folder into itself: it is refused with a clear message
- [ ] Move a file to another volume: the source goes only after the copy finishes
- [ ] Move a tagged folder to another volume: its tag, dates and permissions stay

### Files read through the file system layer (V2)

- [ ] Start with a session, bookmarks and stash from the previous version: windows, tabs, sidebar and shelf come back as they were
- [ ] Back, forward, up, the history menu and every breadcrumb menu lead where they did before
- [ ] Type a path in the address bar: a folder opens, a file is selected in its folder, and a wrong path shows a message
- [ ] Open a folder without permission: the message is the same as before
- [ ] Open a folder with many thousands of items: it appears as fast as before
- [ ] Copy over an existing file, then over an existing folder: the conflict panel shows the same icons, dates, sizes and buttons as before
- [ ] Start with the operation history and a Trash filled by the previous version: undo an old line, and Put Back an old item
- [ ] In list, icon and column views, try the context menu, the Batch Tools menu, the AirDrop and Terminal buttons and the side panel buttons on local files: all work as before, and none shows a "server" reason
- [ ] Switch between list, icons and columns with items selected, and go up a folder: the selection and the folder you came from stay selected
- [ ] Get Info, Select by Pattern and Hide on local files: same as before
- [ ] Restart with tabs, panes and a second window open, detach a tab to a new window, and drop a file on the stash and out again: titles, the icon in the title bar and the sidebar selection follow as before
- [ ] Open a folder on a server: gated menu entries are gray, a pause of the pointer shows the reason, and VoiceOver reads it. Space, Delete, a double click and a drop show it as a message

### Drag and drop

- [ ] Drag between panes in list, icon and column views: the cursor matches the action taken
- [ ] Set the drag preference to Move, then drag with Option held
- [ ] Drop onto the Trash folder: refused, with a message

### Trash

- [ ] Move to Trash, then Put Back
- [ ] Put Back when the original name is taken
- [ ] Empty Trash with one item that cannot be deleted: its record stays
- [ ] Undo a Trash whose restore fails, put an unrelated file at the original path, then Redo: the unrelated file stays

### Archives

- [ ] Extract over an existing folder: it asks first, and nothing is overwritten silently
- [ ] Compress files from one folder, then from search results across folders
- [ ] Compress with Password: the zip opens here with that password, and a wrong password asks again
- [ ] Extract a password zip with its password saved in Settings > Archive: no question is asked
- [ ] Tick Save in Keychain, then find the item "NSpace archive passwords" in Keychain Access, and no password anywhere in `~/Library/Preferences`
- [ ] After a rebuild, macOS asks once to let the new build read the Keychain item (ad-hoc signature); Always Allow works
- [ ] Remove a saved password: it asks first, and the item goes from Keychain Access with the last one
- [ ] Compression level: None gives a larger archive than Best, for zip and tar.gz
- [ ] Browse a password zip: Quick Look and Extract To ask for the password once per window
- [ ] Right-click a zip and a tar.gz, Browse Archive: the tree, sizes and dates match the content, and the file on disk does not change
- [ ] In the browser, select a file and a folder, Extract To: only those land, and a name already taken asks first
- [ ] Extract To with nothing selected extracts the whole archive
- [ ] Open a large tar.gz in the browser and press Cancel or Escape: reading stops
- [ ] The browser works with VoiceOver and the keyboard, in light and dark mode
- [ ] In the browser, press Space on an image, a PDF and a text file: each previews, and arrows page through the list
- [ ] Double-click a file in the browser: it previews. Press Space on a folder: only a beep
- [ ] Close the browser: no `nspace-archive-` folder stays in the temporary directory
- [ ] Browse and extract a real `.rar` made by WinRAR (compressed, both RAR 4 and RAR 5) and a real `.7z` made by 7-Zip: tests cover stored RAR data only
- [ ] Open an encrypted `.7z` and an encrypted `.rar`: a clear error, nothing lands
- [ ] Extract a `.part1.rar`: a clear error, nothing lands

### App behaviour

- [ ] Open `nspace://open?path=...` from a browser: it navigates and does nothing else
- [ ] Open a `/net/...` path through `nspace://`: the UI stays responsive
- [ ] Open a terminal from each view mode: it uses your terminal setting
- [ ] Corrupt `bookmarks.json` in a copy of the app data: you get a warning and a kept-aside file
- [ ] Clear history in Settings
- [ ] Enable Reveal takeover, then restore Finder in Settings
- [ ] Corrupt `trash-ledger.json` or `stash.json` in a copy of the app data: a warning names the kept-aside file, and the Full Disk Access prompt does not overlap it
- [ ] Make a restore of default bookmarks fail (read-only app data): the error shows, not "0 restored"

### Context menu, preferences and windows

- [ ] Settings, Context Menu: hide entries and reorder them in both menus. The next right-click in list, icon and column views matches, with no doubled separator. Restore Default Menu brings everything back
- [ ] The Context Menu page works with VoiceOver: each up and down button names its entry
- [ ] NSpace > Export Preferences, then change a few settings, then Import Preferences: it asks first, the settings come back, and `preferences-before-import.json` in the app data holds the changed ones
- [ ] Import a damaged file and a file with one bad value: a clear message, and no setting changes
- [ ] Open an exported file: no archive password, window position or session in it
- [ ] Settings, Windows, At launch: Open one window at Home, then quit and relaunch: one window at Home. Switch back: the last windows and tabs return
- [ ] New windows open at the current folder: File > New Window shows the front pane's folder, and Home when that folder was deleted
- [ ] Closing the last tab keeps the window: ⌘W on the last tab sends it Home and the window stays; the red close button still closes it
- [ ] Quit when the last window closes: closing the last window quits, and the session reopens next launch
- [ ] Exclude an app, set a global hotkey, bring that app to the front: the combo reaches the app. Switch to another app: the hotkey summons NSpace again
- [ ] With drag-shake on, shake a file drag in an excluded app: nothing happens. In Finder: the stash shelf appears

### File metadata

- [ ] Tag a file here, then open Get Info in Finder: same tags and colours. Tag one in Finder: NSpace shows it after a moment
- [ ] Remove the last tag here: Finder shows none, not a leftover colour
- [ ] Tag dots look right in list, icon and column views, in light and dark mode, and on a selected row
- [ ] Edit Tags sheet with several items selected: a tag on some items shows a dash, and leaving it alone changes nothing. Tab and Return work, and VoiceOver reads each tag
- [ ] Filter by Tag and Sort by Tags from the empty-space menu in all three views. The "Tagged" pill clears the filter in one click
- [ ] Tags column in the list: shows in the header menu and sorts on click
- [ ] Undo and Redo a tag change with ⌘Z and ⇧⌘Z
- [ ] Tag a few thousand items: the progress sheet appears, and Cancel leaves them all unchanged
- [ ] Edit Comment on a file: macOS asks once to let NSpace control Finder. Allow it, then Finder's Get Info shows the comment
- [ ] Refuse that request, then edit a comment: a toast says Finder may show the old one, and the comment is still saved here
- [ ] Comment column in the list, and the Comment line in Get Info. With several items selected and differing comments, the sheet says so
- [ ] A comment set in Finder shows here, and Undo restores the old comment in both places
- [ ] File Color from the context menu: the name is coloured in list, icon and column views, in light and dark mode, stays readable on a selected row, and Undo works
- [ ] Settings, File Colors: add, edit, reorder, disable and remove a rule. Open rows recolour at once, and the page fits the window
- [ ] Corrupt `file-metadata.json` in a copy of the app data: a warning names the kept-aside file
- [ ] Folder Icon with a colour, an emoji, both, and a picture: the preview matches, the list, icon and column views show it, and so does Finder
- [ ] Emoji Picker button opens the system picker and the chosen emoji lands in the field
- [ ] Remove Custom Icon, and Undo and Redo of an icon change
- [ ] Set an icon on a folder in a read-only location: a toast explains the failure
- [ ] Sort by Kind with Use Groups on, in list and icon views: headers show the kind groups in the manager's order, with Other last
- [ ] Right-click a kind header, Show Only This Group, then Show All Groups
- [ ] Settings, Kind Groups: rename, edit matches, reorder, add and remove. Open panes regroup at once. Reset to Defaults asks first
- [ ] Open With, Always Open With: it asks first, then a double-click and Finder both use the new app. Undo puts the old app back
- [ ] Always Open With, Other: choose an app outside the list
- [ ] Always Open With is absent for folders and for files of an unknown kind

### Needs a decision

- [ ] "Always Move" with Option held (H8): macOS may refuse this drop. Decide what the preference should do. It also copies across volumes, despite its name
- [ ] Grant Full Disk Access to the debug build, rerun `scripts/ui-smoke.sh`, and confirm the five Trash checks pass (H9)

### Batch tools

- [ ] Batch Rename (⇧⌘R) on ten files: type a replace, add a number step, and the preview follows each key
- [ ] Rename onto a name already in the folder: the row is red, Rename stays disabled, and nothing changes
- [ ] Swap two names with Replace, then press ⌘Z once: both come back; ⇧⌘Z repeats it
- [ ] Batch rename in list, icon and column views, with the keyboard only and with VoiceOver: the sheet reads as a form
- [ ] The sheet in light and dark mode: blocked rows stay readable
- [ ] Save a preset, quit, reopen, and load it: the steps come back; delete it from the same menu
- [ ] Quick Rename on three files: edit the lines, paste a list over them, then ⌘Return; a wrong line count is explained in place
- [ ] Rename Log after a restart: Undo reverses an old batch; move a file away first and it refuses with a clear message

- [ ] File Hash on a large file: the bar moves, Cancel stops it at once, and the digest matches `shasum -a 256`
- [ ] Paste a digest copied from a download page: the matching cell turns green; in dark mode too

- [ ] Convert a folder of photos to JPEG at 50%: progress moves, Cancel stops after the current image, and the originals are untouched
- [ ] Convert a photo taken in portrait: it stays upright. Convert an animated GIF to GIF: it still plays
- [ ] Convert to a folder on a nearly full drive: a clear error, and no hidden leftovers in that folder
- [ ] ⌘Z after converting: the new files go to the Trash and the originals stay; ⇧⌘Z brings them back

- [ ] Select by Pattern with `*.jpg; *.png` in list, icon and column views: the count is live, and the status bar shows the new selection
- [ ] Add to and remove from a selection with the same sheet; a bad regular expression is explained in place

- [ ] Batch Tools > Text Processing > Remove accents: the rename sheet opens with the preview ready; Rename, then ⌘Z restores
- [ ] Copy Names on several items, paste into a text editor: one name per line

- [ ] Merge two folders holding a same-named subfolder and a same-named file: the panel asks for each, and Merge combines the subfolders
- [ ] Skip a clash during a merge: that folder stays, with the skipped file in it
- [ ] Flatten a nested folder: same-named files become "name 2", and the empty subfolders are in the Trash, restorable with ⌘Z
- [ ] Flatten across an unreadable subfolder: a clear error before anything moves

### Operations

- [ ] Copy a large folder and a second one to another folder at the same time: both progress
- [ ] Copy into a folder, then rename an item being replaced there: the rename waits for the copy
- [ ] Two copies with conflicts: one panel at a time
- [ ] The tasks icon shows a count and a tooltip while work runs, and goes back to plain when idle; idle CPU stays at 0
- [ ] Pause a cross-volume copy mid-file: bytes stop within a moment; Resume continues, Cancel leaves nothing
- [ ] Pause All with a copy running and one queued, then add a third: nothing starts until Resume All
- [ ] With 1 at once, queue two copies and set the second to High: it runs next
- [ ] A failed task stays in the list until Clear Finished; finished ones go by themselves
- [ ] Window > Operation History after a copy, a move, a rename and a Trash: each is listed, and Undo takes each back, also after a restart
- [ ] Undo a copy: the copy goes to the Trash. Undo a copy that merged into a folder: the folder stays
- [ ] Undo a move when the original place is taken: nothing changes, and the sheet says why
- [ ] Flatten a folder, then Undo its one history line: the files return and the emptied folders come back
- [ ] Folder Sync in `~/nspace-test` with Dry Run on: Compare lists every action, Dry Run reports them, and no file changes
- [ ] Mirror with Dry Run off: the delete question lists the extras, Return does nothing, and Cancel leaves everything
- [ ] After a Mirror, Compare again: nothing to do. Undo its one history line: everything is back, the extras too
- [ ] Mirror from an empty folder: the warning names the risk of a wrong folder or an unmounted volume
- [ ] Edit a file after Compare, then Sync: it is left alone and the report says so
- [ ] Sync with an unreadable subfolder: the summary says so, and the plan holds no delete
- [ ] Cancel during Compare with Contents on a large folder, and during Sync: it stops, and a second Compare shows what is left
- [ ] Save a preset with folders, reopen the sheet, choose it: everything returns. Delete Preset removes it
- [ ] Save a file as a template, name it `Log $date(yyyy-MM-dd).md` in the templates folder: the menu shows today's name, and New from Template selects it for renaming
- [ ] New from Template twice in one folder: the second gets "2", with no panel. A folder template copies whole
- [ ] New from Template in list, icon and column views, from the File menu and the right-click menu; grayed out in the Trash
- [ ] The task list works in light and dark mode, and with VoiceOver: Pause, Priority and Cancel are named

### Viewing

- [ ] View > Preview Panel (⌥⌘P): the panel opens right of the panes and previews the selection in list, icon and column views; the window size stays
- [ ] Arrow quickly through a folder of large files: the preview keeps up and nothing stutters
- [ ] Preview a video: it waits for play. Hide the panel while it plays: the sound stops
- [ ] Select several items: a count and size show. Clear the selection: "No selection"
- [ ] Drag the panel's left edge: it stops at its limits, and the width survives a restart
- [ ] Settings > Side Panel: turn actions off, reorder them; the panel follows at once. Reset brings the defaults back
- [ ] Panel buttons act on the selection of the active pane, and gray out in the Trash where the menus do. Move to Trash can be undone
- [ ] The panel looks right in light and dark mode, and VoiceOver names each button
- [ ] View > Inspector Panel (⌥⌘I): facts of the selection, or of the folder with nothing selected. With the preview on too, each takes half the column
- [ ] Inspect an image, a video, a PDF, a symlink and a broken symlink: dimensions, duration, pages, target and "missing" show
- [ ] Select a big folder: "Calculating…", then the size. Move on while it counts: it stops, with no CPU left running
- [ ] Select several items with a folder among them: the total arrives, or says "At least" when part cannot be read
- [ ] Values can be selected and copied; VoiceOver reads each with its label
- [ ] View > View Options > Remember for This Folder: set icons sorted by size, leave, come back: the view returns. Other folders keep the pane's own view, also after Back
- [ ] Include Subfolders: subfolders follow, until one has its own rule
- [ ] Change the view in a remembered folder: the change sticks. Quit and reopen: it is still there
- [ ] Save View as Style, apply it elsewhere from the menu. A duplicate or blank name is refused with a message
- [ ] Manage Styles: rename, remove (asks first), forget a folder; keyboard and VoiceOver work in the sheet
- [ ] Right-click > Hide: the item goes in every view mode, and ⌘Z brings it back. Show Hidden Files shows it dimmed
- [ ] Settings > Hidden Items: add `*.log`: open panes update at once. Set it to Exclude: Show Hidden Files no longer brings it back
- [ ] A rule with a scope applies in that folder and below only. Clearing a pattern says what is wrong and keeps the old rule on disk
- [ ] Nothing changes in Finder: the rules only change what NSpace shows
- [ ] List view: visible folders show "…", then their size. Scroll a big folder off screen: the walk stops
- [ ] Settings > Behavior > Folder sizes: Never shows "—" at once; Local volumes only leaves a network share alone; All folders walks it
- [ ] Hide the Size column: no folder is walked
- [ ] A folder without permission shows "—" and is not retried while you scroll
- [ ] Select a folder whose size is known: the status bar total includes it. Sorting by size still orders folders by name, since most sizes are unknown at that moment
- [ ] Icon view: the slider runs from 32 to 256; images stay sharp when large
- [ ] The button beside the slider, and View > View Options > Icon Options: spacing changes at once, and Name Beside Icon reflows the grid; the selection stays
- [ ] Both also work grouped by date, in light and dark mode, and with a long file name in two lines
- [ ] Remember a folder in icon view with its own size and spacing: another folder keeps the general setting
- [ ] Icon Options are gray in list and column views
- [ ] Settings > Behavior: turn on "Space selects items". In list, icon and column views, Space toggles the item and moves on; an outline shows the next item; arrows move the outline and keep the selection
- [ ] A click, or an arrow with no outline showing, returns to normal selection. Group headers are skipped
- [ ] With the setting on, Shift-Space previews, and Space closes an open preview. With it off, Space previews as before
- [ ] In column view, picking one folder with Space opens its column, like a click; the cursor stays in the column you are in
- [ ] The outline stays visible in light and dark mode
- [ ] Go > Photos Library on a fresh permission: a message and Allow Access. The system prompt appears only after pressing it, and it gives the reason from Info.plist
- [ ] Don't Allow: the window explains, Open System Settings goes to the Photos pane, and allowing there works when you return to the window
- [ ] Allowed: albums on the left, thumbnails on the right, with a mark on videos; scrolling a large library stays smooth and downloads nothing
- [ ] Select several, Copy to Active Pane: originals arrive in the active pane's folder under their own names; a taken name gets a number
- [ ] An item stored only in iCloud downloads and arrives. Cancel during a copy: only finished files remain, no partial file
- [ ] Limited access shows only the chosen photos. The library in Photos is unchanged. VoiceOver reads kind and date

### Cloud folders (C14)

- [ ] In iCloud Drive, items only in the cloud, being downloaded, being uploaded and on this Mac each show their own symbol in list, icon and column views. A pause of the pointer says which, and VoiceOver reads it with the row. A folder outside iCloud shows none
- [ ] Open a folder with many items that are only in the cloud, scroll it, select items with the side panel open, and turn folder sizes on: nothing starts to download
- [ ] Download Now on a large file: the badge changes to a download, with a percentage if macOS gives one, and then to "on this Mac". Note whether Stop Download is offered, and whether it stops
- [ ] Download Now on a folder that holds items only in the cloud: note whether macOS downloads all of them
- [ ] Remove Download on an uploaded file, then on a folder: the items stay in place, the badge changes, and Download Now brings the contents back
- [ ] With the network off, change a file in iCloud Drive: the badge says it waits, and Remove Download on it and on its folder is refused with the reason. Then turn the network on
- [ ] The three commands are gray with a reason on a file outside iCloud, with nothing selected, and on a server
- [ ] The same in a Dropbox, OneDrive or Google Drive folder of `~/Library/CloudStorage`: note which badges and commands work
- [ ] After a download ends, the preview and the inspector fill in without another click
- [ ] With four panes open and nothing in transit, idle CPU stays at 0.0%

### Navigation

- [ ] With several tabs open, hold Option and press Tab: after a moment a panel lists tabs by last use; each Tab steps, Shift-Tab steps back, and releasing Option switches. A quick press and release swaps the last two tabs with no flash
- [ ] Esc while the panel shows stays on the current tab, and a click on a row switches to it. Window > Recent Tabs stays open until Return, Esc or a click, and works with arrow keys
- [ ] The panel reads well in light and dark mode, and VoiceOver announces each tab as you step
- [ ] Go > Quick Locations (Shift-Command-G): bookmarks, iCloud, volumes and recent folders appear; typing filters, also by abbreviation; arrows move, Return goes, Esc or a click elsewhere closes and focus returns to the pane
- [ ] Type /usr/bin or ~/Documents: a Go to Path row comes first. A path to a file opens its folder with the file selected. A path that does not exist says so
- [ ] Command-Return opens the location in a new tab. Go > Go to Bookmark (Option-Command-B) lists bookmarks only
- [ ] A deleted folder never shows as recent, and a bookmark deleted while the panel is open shows a message instead of an empty pane
- [ ] Panel reads well in light and dark mode; VoiceOver names the field and reads the rows
- [ ] Go > Quick Launcher (Shift-Command-P): recently used commands come first, then the rest. Typing finds menu commands with their menu path and shortcut, and locations in the same list
- [ ] A command that the menus gray out right now, such as Duplicate with nothing selected, is not offered. Return runs a command in the active pane, in list, icon and column views
- [ ] Start with > and only commands remain. A path or a location still goes there, and Command-Return opens it in a new tab
- [ ] After restart, recent commands are still first
- [ ] Right-click a bookmark, iCloud or a volume: Color lists system colours with swatches and None. A choice tints that row's icon at once in every window, and the current colour is ticked
- [ ] A folder with a real file icon, and a volume, switch to a symbol that shows the colour; None brings the real icon back
- [ ] Sidebar Palette, from the right-click menu or Settings > Appearance: Spectrum, Cool, Warm and Monochrome colour every row, and an item's own colour stays. Standard returns to the usual look
- [ ] Colours survive a restart and a moved bookmark folder. They read well in light and dark mode, and selected rows stay legible
- [ ] Clicking a tab still switches on the first click, also when coming from another app. Dragging a tab along the strip shows a mark in the gap, and dropping moves it; the same workspace stays active
- [ ] Drag a tab clear of the window and release: it opens in its own window at that spot, with its panes and paths. Dragging onto the window itself, or pressing Esc during the drag, changes nothing
- [ ] Drag a tab to another window's strip: it joins there at the mark. If it was the source window's last tab, that window closes
- [ ] The last tab in a window cannot be dragged out into a new window. File > Move Tab Left, Right and to New Window do the same from the keyboard and gray out when they cannot apply
- [ ] Dragging files onto the tab strip, and tabs onto panes, has no effect. VoiceOver reads each tab and can switch to it. After a restart moved tabs and detached windows come back
- [ ] With a window on another Space: Window > Bring to Active Space, or the same item in the Dock menu, moves all windows here without switching Space. The window then stays on this Space when you change Space
- [ ] Settings > Behavior, Summoning NSpace brings its window: the global hotkey and a Dock click bring the window here. Off, they switch to the window's Space as before. A full-screen window is only raised
- [ ] Settings > Behavior, Shake the pointer: drag files from Finder and shake left and right a few times: NSpace comes to this Space with the sidebar open, and the files drop on the stash shelf
- [ ] Shaking while dragging text or a window does nothing, and a slow drag does not trigger it. Check a shake during a drag started inside NSpace too
- [ ] With the shake setting off, and with it on at rest, idle CPU stays at 0.0%

### System integration (lane 7a)

- [ ] Build with `scripts/build-app.sh`, open Settings > Permissions > Open Extension Settings, and turn on NSpace under Finder: after Re-check, the status line says it is on
- [ ] Stash a file in NSpace: Finder shows the stash badge on it within a second, and the badge goes when you remove it from the shelf. Badges also follow Clear and Move Here
- [ ] Right-click files in Finder > Add to NSpace Stash: they land on the shelf of the front window, and a toast counts them. With NSpace quit, NSpace opens and stashes them
- [ ] Right-click a folder, a file and the background of a Finder window > Open in NSpace: the folder opens, the file shows selected in its folder. The NSpace toolbar button does the same, once added through View > Customize Toolbar
- [ ] Open `nspace://stash?path=/tmp` from a browser: nothing is stashed, and a message says the link is not from NSpace
- [ ] With the extension on, Finder's CPU stays at rest when nothing changes, and NSpace's idle CPU stays at 0.0%
- [ ] Turn on NSpace Stash under Sharing in the extension settings. In Finder, select files and a folder, Share > NSpace Stash: the sheet names what will be stashed, Add puts them on the front window's shelf, and Cancel or Esc adds nothing
- [ ] Share a file from another app, such as Preview: it lands on the shelf too. Sharing only text or a web page from Safari does not offer NSpace Stash, or says only files can be stashed
- [ ] Before NSpace has ever run, Share > NSpace Stash > Add says to open NSpace first. The sheet reads well in light and dark mode and works with VoiceOver and the keyboard
- [ ] Script Editor > File > Open Dictionary > NSpace: the Standard Suite and the NSpace Suite show, with browser windows, panes, stash items, add to stash and remove from stash
- [ ] `tell application "NSpace" to get path of every pane of browser window 1`, `get selection of active pane of browser window 1` and `get name of browser windows` answer for the front window, in list, icon and column views
- [ ] `set path of pane 1 of browser window 1 to POSIX file "/Users/<you>/nspace-test"` goes there, and a file path shows the file selected in its folder. `set selection of active pane of browser window 1 to {}` clears it
- [ ] `set active of pane 2 of browser window 1 to true` in a two-pane layout focuses it; `get browser window id <n>` finds the same window again
- [ ] `add to stash POSIX file "…"` and `remove from stash …` change the shelf of the front window, `get stash items` lists it, and the files themselves stay untouched
- [ ] A missing path, an item from another folder in a selection, and pane 9 each give the script an error with a clear message, and nothing changes. The first script asks for automation permission once
- [ ] After a rebuild, run `/System/Library/CoreServices/pbs -update` or log out and in: Finder's right-click > Services lists Show File Hashes in NSpace (files only), Batch Rename in NSpace and Add to NSpace Stash. Turn them on under Keyboard Shortcuts > Services if they are missing
- [ ] Show File Hashes on two files: NSpace comes forward with the hash sheet for them, and Cancel stops a large file. On folders only, a message says hashes are for files
- [ ] Batch Rename on files from one folder: the rename sheet previews them, Rename renames, and Undo in NSpace puts the names back. Items in the Trash are refused with a message
- [ ] Add to NSpace Stash: the items land on the front window's shelf. With NSpace quit, each service launches it and still acts once the window is up
- [ ] With a sheet already open in NSpace, a hash or rename service says to close it first and opens nothing

### French localization (lane 7c)

Switch NSpace alone to French: System Settings > General > Language & Region > Applications > + > NSpace > Français, then quit and relaunch NSpace. Switch back to English the same way when done.

- [ ] Every menu, including the app menu, File, Edit, View, Go and Window, reads in French, and AppKit's own items (Services, Start Dictation, Emoji & Symbols) follow
- [ ] Each Settings page fits in French: no label cut off or overlapping, in light and dark mode. Longer texts such as Permissions and Open Mode wrap cleanly
- [ ] The context menus in list, icon and column views, the conflict panel, the batch rename, hash, image, sync and history sheets, and the archive browser read in French and nothing is clipped
- [ ] Toasts with counts and names, such as copying files and emptying the Trash, show the number and the name in the right place
- [ ] The typography is right: a no-break space before : ; ! ? and inside « », the … character, and no line starts with a lone ? or :
- [ ] Dates in lists, the inspector and the history follow French formats; sizes show "Go" and "Mo"
- [ ] The Photos permission prompt and the Desktop, Documents and Downloads prompts show the French text (reset them first with `tccutil reset Photos com.nspace.NSpace` if they were already answered)
- [ ] With the whole Mac in French: Finder's right-click > Services shows the four NSpace entries in French (after `/System/Library/CoreServices/pbs -update`), the Share menu says Réserve NSpace, and the Finder extension menu and badge tooltip are in French. Extensions follow the system language, not the per-app setting
- [ ] Set NSpace to a language it does not have, such as Deutsch: it shows in English
- [ ] Counts read right in both languages: select one item, then two (status bar), copy one item, open an empty folder ("0 élément", "0 items")
- [ ] Errors read in French: rename an item to a name already taken, open an archive with a wrong password, and copy into a folder without permission. The part macOS supplies follows the app's language too
- [ ] VoiceOver reads the French labels with a French voice

### Connections (V4)

- [ ] Go > Connections… opens the window. With a connection of a kind without a protocol selected, Connect is off, and the text under it says why. The window and every kind of the sheet read well in light and dark mode, in English and French, with nothing cut off
- [ ] For S3 the sheet asks for the access key ID (kept in `connections.json`, like a user name), the secret access key and the session token (both in the Keychain)
- [ ] Add an SFTP connection with a made-up password, quit, relaunch: it is back in its folder, and Keychain Access has an item named NSpace connection. `connections.json` in Application Support/NSpace does not hold the password
- [ ] Edit it: the password field says one is saved without showing it. Saving without typing keeps it, Forget deletes the Keychain item
- [ ] Duplicate, then delete the original: the copy keeps its password. Delete asks first, Return cancels, and the Keychain item goes too
- [ ] After a rebuild, duplicating raises the Keychain prompt. Deny it: NSpace says so and offers a copy without passwords. The app stays usable while the prompt is up
- [ ] Lock the login Keychain in Keychain Access, then save a password: NSpace reports it and the sheet stays open
- [ ] More > Import from SSH Config… lists the hosts and asks before it adds anything. A second import finds nothing new
- [ ] Keyboard only: arrows, Return to edit, Delete to delete, Option-Up and Option-Down to reorder, Tab through the whole sheet, Esc to cancel
- [ ] VoiceOver reads folders, connections, every field of the sheet, a problem when Save refuses, and why Connect is off
- [ ] In the sidebar, Connections lists them after the bookmarks and iCloud. A kind without a protocol is gray, and a pause of the pointer says why. The context menu copies the address, which has no user name, and opens the settings. The group can be dragged elsewhere and stays there after a relaunch
- [ ] The sheet of an FTP connection, or of WebDAV without HTTPS, warns that it is not encrypted. A second connection with the same server and user is pointed out
- [ ] Type `gopher://x`, then `sftp://me:secret@host/`, in the address field (Cmd-L): the first is refused in place. The second asks to move the password to the Keychain and the password is gone from the field either way

With SFTP, and the other protocols once they are there:

- [ ] Connect from the manager, the sidebar and the address field: progress shows, Esc or Cancel stops it, and the pane opens at the initial path. The window title and the first part of the path show the connection's name
- [ ] First contact with an SSH server: the fingerprint matches `ssh-keygen -lf` on the server. Return and Esc refuse. After accepting, it is not asked again
- [ ] Change the host key of a test server: both fingerprints show, nothing in the dialog accepts the new one, and Connection Settings… leads to the old one with Remove. After that the server is met as a new one
- [ ] A wrong password is asked again with a red line. "Save in my Keychain" is off for a new one, and what is typed never shows
- [ ] A TLS server with its own certificate: the exception counts for that connection only, and goes with it when it is deleted
- [ ] A connection without encryption asks once. The answer shows in the settings of the connection, Take Back ends the connection, and the next connect asks again. Another port or host asks again too. The path then starts with an orange open lock, in light and dark mode
- [ ] Copy Path is called Copy Address on a server, in the menu bar and the context menu. The copied text opens the same place when pasted into the address field
- [ ] Relaunch with two panes on the same server: one password question, not two. Refusing it leaves both panes empty, with the reason
- [ ] All dialogs with the keyboard only, and with VoiceOver: the warning is read when the dialog opens, and each fingerprint and field has its name

### Offline, age and Reconnect

On a test server that can be switched off, or with Wi-Fi turned off.

- [ ] Switch the server off: the list stays, the bottom of the pane says "Offline" with the age, which goes on by itself, and Reconnect. In list, icon and column views, in light and dark mode, in English and French
- [ ] Switch it back on: the pane catches up by itself, and at once with Reconnect or Go > Reconnect to Server
- [ ] Offline, go back to a folder seen before: its list shows with its age. A folder never seen gives the reason, not "empty"
- [ ] Offline, change the sort order and show hidden files: the list follows
- [ ] Narrow a pane with that message to its minimum: nothing overlaps and the window does not grow
- [ ] VoiceOver reads the change to offline once, the button, and the reason of a disabled command
- [ ] A server pane behind other windows, in a minimized window, on another Space, and hidden by a layout with fewer panes: after a minute Activity Monitor shows 0.0% CPU for NSpace, and the server's log no request. Shown again, the pane is current within seconds
- [ ] Let the Mac sleep for an hour with a server pane open: on waking the list never looks current before it was read again

### File operations on servers

Use a folder made for the test, on a server that you can lose files on.

- [ ] Copy a folder from a server to this Mac and back: with copy and paste, by dragging between two panes, with F5, and through the stash. In list, icon and column views
- [ ] While dragging, the cursor shows a copy between a server and this Mac, and a move inside one connection. ⌥ makes that a copy
- [ ] The task list shows progress and names for a transfer of a few GB. Pause stops the network traffic, Resume goes on, and Cancel leaves no unfinished file on either side
- [ ] Copy over an existing file on the server: the conflict panel shows both sizes and dates, and each choice does what it says
- [ ] Move a folder to this Mac and turn Wi-Fi off half way: no file is lost, and the message says what stayed
- [ ] A server without a trash: the menu says "Delete…", the question names the server, and Return and Esc delete nothing
- [ ] Rename a file on the server to a taken name: the old name stays and the message says why
- [ ] New Folder, New File, New from Template and Duplicate on a server: the new item is selected, and its name can be edited in list view
- [ ] Undo an upload from the history: it asks first where there is no trash. After the file was changed on the server, it refuses and names it
- [ ] An app copied from a server asks before it opens for the first time, as a download does
- [ ] Offline, these commands are disabled and say that the server cannot be reached
- [ ] The messages in English and in French fit, and none shows raw words of the server

### Edit files on a server (V6b)

- [ ] Double-click, Return, ⌘↓, Open and Open With on a text, a PDF and an image, in list, icon and column views. Folders still open in the pane
- [ ] A large file: the panel comes up with the progress, Cancel stops it and leaves nothing, and the panel goes away when the file opens
- [ ] Save in TextEdit, Preview, Pages, Xcode or VS Code, vim, and an Office app if you have one: a message says that the file is on the server, and it is. Save twice quickly, and during a slow upload: the last version arrives
- [ ] Change the file on the server from elsewhere, then save here: the panel asks. Return and Esc change nothing, and each of the three choices does what it says. TextEdit shows the server's version after it was kept
- [ ] Turn Wi-Fi off, save, and turn it on again: the panel shows the failure, and Try Again sends it
- [ ] Quit with an unsent change: Return and Esc stay. "Quit, Upload Later" quits within seconds with the server off, and the next launch shows the change. Log out of macOS with one: the question comes and holds the logout
- [ ] Force Quit NSpace, save in the editor, start NSpace again: the change is offered, and not sent unasked
- [ ] Delete a connection with an unsent change: the question names the file. Show Local Copy leads to it
- [ ] Discard asks first, and Return keeps the change
- [ ] Open a `.command` file and an installer from a server, the first again after saving it in an editor: macOS warns as for a download, and nothing runs by itself
- [ ] The panel in light and dark mode, in English and French, with the keyboard only, and with VoiceOver

### SFTP (after V4c)

- [ ] Connect with a password to a server that is not in `~/.ssh/known_hosts`: the fingerprint is shown once, and `known_hosts` does not change
- [ ] Connect to a server that only `~/.ssh/config` describes, with a key in the agent, and through a `ProxyJump`
- [ ] A server whose key differs from `~/.ssh/known_hosts` is refused. The dialog names the file and line, has only Close, and the file does not change
- [ ] A server that asks for a one-time code: the dialog quotes its question, has no box to save it, and asks again after a wrong one
- [ ] Type a password without saving it, turn Wi-Fi off and on, and reload the folder: it is not asked again. After Disconnect it is
- [ ] Turn off Wi-Fi during a copy: it ends with an error within a minute, and Activity Monitor shows no `ssh` of NSpace left
- [ ] List a folder of 10,000 files on a distant server: the list comes in seconds

### Commands on a server (P6)

On test servers, with commands that change nothing.

- [ ] On an SFTP folder, right-click empty space and a selection, and use the Go menu, in list, icon and column views: Run Command… opens a window that names the server and the folder, and nothing runs. On an FTP, WebDAV or S3 folder the entry is disabled and says why, and on this Mac the context menus do not have it
- [ ] `ls -l` with two selected items, one with a space and a quote in its name: the line under the field shows them quoted, and the output is about these two
- [ ] A Linux server, and accounts whose shell is bash, zsh and fish. The folder is the one of the pane, and `echo $PATH` is as expected
- [ ] A NAS (Synology, QNAP): whether the shell has the folder under the same path. If not, the window says that the folder cannot be opened
- [ ] An account for SFTP only, and Windows with OpenSSH: a clear refusal
- [ ] `ping -c 20` of the server's own gateway: lines come one by one. Stop, and look with `ps` on the server whether it still runs
- [ ] `yes`: the window stays quick, memory stays flat in Activity Monitor, Stop (⌘.) works at once, and Clear works meanwhile. Scroll up during output: the text does not jump to the end
- [ ] Turn Wi-Fi off during `sleep 300; echo done`: within a minute the window says that the result is not known, and nothing starts again when Wi-Fi is back
- [ ] `vim`, `top`, `sudo -k id`: each ends, with a hint about the terminal
- [ ] A server that asks for a one-time code asks again for each run. A saved password is not asked for
- [ ] Close the window during a command, then quit during one: both ask, Return and Esc change nothing, and after quitting no `ssh` of NSpace is left
- [ ] After a relaunch the recent commands are gone and no console window comes back
- [ ] Type quotes and two dashes with smart punctuation on in System Settings: they stay straight
- [ ] The window in light and dark mode, in English and French, with the keyboard only and with VoiceOver, which reads how the command ended

### WebDAV

Use an account and a folder made for the test.

- [ ] Nextcloud over https with an app password: browse, upload, replace, rename, delete, and names with accents and emoji
- [ ] A NAS with its own certificate: the question shows the fingerprint, "no" sends no password, and "yes" is remembered for this connection only
- [ ] Packaged app, http to a NAS on the local network, by address and by its `.local` name: it opens without a question, and the manager, the sidebar and the path say "Not encrypted"
- [ ] Packaged app, http to a server on the internet: a warning comes before anything is sent, Return and Esc refuse, and the pane says why. After "Connect Without Encryption" it opens, and does not ask again after a relaunch
- [ ] Take that back in the settings of the connection: the pane shows "Not connected", and the next attempt asks again. So does a change of host, port or HTTPS
- [ ] Replace the certificate of a test server that was accepted: refused, with both fingerprints and no button to accept
- [ ] The first http connection to a `.local` name: macOS may ask whether NSpace may use the local network. After "Don't Allow" the pane says that the server cannot be reached
- [ ] Copy a file of several GB each way: memory stays flat, and cancelling leaves no `.nspace-partial-` file on the server
- [ ] Turn off the network during an upload: the error says so, and the old file is intact

### FTP and FTPS

Use an account and a folder made for the test. The provider has only met servers written for its tests.

- [ ] vsftpd with its default `require_ssl_reuse=YES`, over FTPS: browse, upload, replace, rename, delete, and names with accents
- [ ] ProFTPD, Pure-FTPd, FileZilla Server and a NAS: the same, with AUTH TLS and, where they have it, implicit TLS
- [ ] IIS, which lists in the style of Windows: the dates and sizes are right
- [ ] A server with its own certificate: the question shows the fingerprint once, "no" sends no user name, and a changed certificate is refused without a button to accept it
- [ ] Packaged app, FTP to a NAS on the local network: no question, and "Not encrypted" in the manager, the sidebar and the path
- [ ] Packaged app, FTP to a server on the internet: the warning comes first, "no" connects nowhere, and the consent can be taken back in the settings of the connection
- [ ] FTPS to a server that has only plain FTP: refused with a clear message, and no password in the log of the server
- [ ] A server that allows two connections, with a copy running: browsing waits or says that no further connection is allowed, and the copy goes on
- [ ] Turn off the network during an upload over an existing file: the old file is intact, or its hidden name is in the message
- [ ] Cancel a large upload and a large download: no `.nspace-partial-` file stays, and browsing goes on at once

### S3

Use a bucket and a key made for the test. The provider has only met a server written for its tests.

- [ ] Amazon, with a bucket in another region than the one given: browse, upload, replace, delete, folders, and names with accents, spaces and "+"
- [ ] Amazon: whether `If-Match` and `If-None-Match` can go together. If not, `.conditionalWrite` is never reported there
- [ ] MinIO on a port of its own over http, and Cloudflare R2: the same, and a file above 8 MB
- [ ] A file of several GB each way: memory stays flat, and cancelling leaves no unfinished upload in the bucket (`aws s3api list-multipart-uploads`)
- [ ] A copy of a file above 5 GB inside the bucket
- [ ] A wrong secret key asks again, and temporary keys ask for their token
- [ ] Turn off the network during an upload: the error says so, and the old file is intact

### SMB (P4)

No real share was ever mounted by the tests. Use an account and a share made for the test.

- [ ] A Mac, a NAS, Windows and Samba, each with a saved password: connect, browse, copy both ways, disconnect. Then with a domain account (`DOMAIN` and user in their own fields)
- [ ] A wrong password is asked again. An unknown share, a guest where none is allowed and a server that is off each give their own message
- [ ] No user name: macOS shows its own dialog. No share: macOS shows its list, and the chosen share opens. Esc in either leaves the pane as it was, without an error
- [ ] "Connect as a guest" on a share that allows it, and on one that does not
- [ ] `smb://server/share/folder` in the address field, for a saved connection and a new one
- [ ] Mount the share in the Finder first, also by the server's address instead of its name: NSpace uses it and the sidebar has it once. Quit NSpace: it stays mounted
- [ ] `mount` in Terminal shows `nosuid` and `nodev` on a share NSpace mounted
- [ ] Disconnect with a file of the share open in TextEdit: it is refused, the dialog names the app, Return keeps the share. "Disconnect Anyway" ends it
- [ ] Quit with a tab on the share, eject it in the Finder, relaunch: the tab says that it is not connected and Reconnect brings it back. Nothing mounts by itself
- [ ] Turn the server off while a pane shows the share: NSpace may block for a while in that pane. Quit, relaunch: the window comes up within seconds, and the sidebar works
- [ ] Turn the server off and connect: Esc stops it at once
- [ ] The form in light and dark mode, in English and French, with the keyboard only and with VoiceOver: ticking the guest box hides the password and keeps the focus

### VoiceOver, keyboard and display options

Tests check names, roles and key handling in the view trees. How it sounds and looks was never heard or seen.

- [ ] VoiceOver through the main window: pane ("Pane 1 of 2, folder"), list, icons and columns, tabs, breadcrumbs, sidebar, stash, status bar, side panel. Each says what it is and what is selected, and nothing is read twice
- [ ] Icon view with VoiceOver: moving between items, selecting with VO-Space, opening. Each item is one element now
- [ ] VoiceOver in Settings, search (⌘F), quick launcher, tab switcher, task list, conflict panel, history, connection manager and its questions, open server files, command console
- [ ] Copy many files, let one fail, cancel one: the end is said once, a failure at once, a cancel not at all
- [ ] Without a pointer: ⌥⌘→ and ⌥⌘← go round the window, Tab and ⇧Tab go through the controls, Escape goes back to the files. The focus ring shows everywhere, also on tabs and on the edge of the side panel (arrow keys resize it)
- [ ] The same with "Keyboard navigation" on in System Settings > Keyboard, and with a right-to-left system language
- [ ] AirDrop and Terminal in the toolbar, reached with Tab and pressed with Space, act on the selected files
- [ ] After each sheet and dialog the keyboard is back where it was. Escape cancels, also in questions where Return means Cancel (remove a password, remove a view style, import preferences)
- [ ] Arrow keys in the sidebar open each place they pass, as before, also saved servers. Decide whether Return should be needed for servers
- [ ] Settings search: ↓ goes to the hits, Return opens one and the keyboard lands on that setting
- [ ] Increase Contrast and Differentiate Without Colour, light and dark, switched while the app runs: active pane, active tab, selected icon and keyboard cursor have a line
- [ ] Reduce Motion: no shake in the address field, no fade of messages, a still ring in Settings search. Reduce Transparency: sidebar and quick panels are opaque
- [ ] List text at 16 and 18 pt in list and column view: nothing is cut off
- [ ] Green, orange and red texts in light mode are darker than before: compare them with the design

### Overall feel

- [ ] Interface density and appearance compared with QSpace
- [ ] Speed in a large folder
- [ ] Idle CPU with four panes open

## Not planned

- Payment, activation, invitations, accounts and other QSpace licensing features
- Making NSpace the default handler for folders: macOS 26 and later keep this for Finder. Reveal takeover and Services remain the supported paths

## Sources and limits

The QSpace feature list comes from QSpace Pro 7.0.4 bundle metadata: frameworks, class names, localized resources and its scripting definition. The list says what exists, not how well it works, so check each lane against the real app before designing it. Implementations must come from observed behaviour and our own design.
