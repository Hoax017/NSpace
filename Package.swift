// swift-tools-version: 6.1
import PackageDescription

// Pod list: adding a capability = append a name here + create a Sources/Pods/<name>/ directory (the single explicit point of BG-11 incremental addition)
let pods: [String] = ["DirectoryReader", "Transfer", "PathComplete", "DirectoryWatch", "FolderSize", "IconThumb", "LocalOps", "VolumeInfo", "BookmarkStore", "SessionStore", "StashStore", "SearchEngine", "ArchiveEngine", "Frecency", "Eraser", "TrashLedger", "FileMetadata", "BatchRename", "FileHash", "ImageConvert", "Scheduler", "OperationHistory", "FolderSync", "FileTemplates", "ArchivePasswords", "SidePanel", "FileInspector", "ViewStyles", "HiddenRules", "KeyboardSelection", "PhotoLibrary", "TabNavigation", "QuickLocations", "QuickLauncher", "SidebarColors", "TabDrag", "DragShake", "ContextMenuLayout", "PreferencesTransfer", "WindowRules", "RemoteTransfer"]
    + ["ExtensionBridge", "ScriptSupport", "ServiceRequests"]   // Lane 7: system integration
    + ["RemoteSession", "RemoteEdits"]   // Phase 2: remote file systems
    + ["Connections"]   // Phase 2: virtual file system
    + ["RemoteOps"]   // V3c: changes on one server
    + ["LocalFiles"]   // V2: this Mac behind the file system contract
    + ["SFTP"]   // P1: phase 3 protocols
    + ["WebDAV"]   // P3
    + ["S3"]   // P5
    + ["FTP"]   // P2
    + ["NetworkShares"]   // P4
    + ["RemoteCommands"]   // P6
    + ["CloudStatus"]   // C14

/// Pods that reach a server themselves share one checked way out, which alone may make a URLSession or a socket
let webPods: Set<String> = ["WebDAV", "S3", "FTP"]
/// Pods that go through the system's ssh share how it is started, whom it trusts and what it may ask
let sshPods: Set<String> = ["SFTP", "RemoteCommands"]
/// Pods that read files nobody asked to download share how to tell, and how not to
let cloudPods: Set<String> = ["CloudStatus", "IconThumb", "FolderSize", "FileInspector", "SearchEngine", "FolderSync"]
func shared(_ pod: String) -> [Target.Dependency] {
    (webPods.contains(pod) ? ["NSpaceWeb"] : []) + (sshPods.contains(pod) ? ["NSpaceSSH"] : [])
        + (cloudPods.contains(pod) ? ["NSpaceCloudOnly"] : [])
}
let podTargets: [Target] = pods.map {
    .target(name: $0, dependencies: ["NSpaceContracts"] + shared($0), path: "Sources/Pods/\($0)")
}
/// Pods whose tests need another pod to stand in for the app: DirectoryReader is given a file system, and reads this Mac's
let podTestExtras: [String: [Target.Dependency]] = ["DirectoryReader": ["LocalFiles"]]
let podTestTargets: [Target] = pods.map {
    .testTarget(name: "\($0)Tests", dependencies: [.target(name: $0), "NSpaceContracts", "NSpaceTestSupport"] + shared($0) + (podTestExtras[$0] ?? []))
}
let podDeps: [Target.Dependency] = pods.map { .target(name: $0) }

let package = Package(
    name: "NSpace",
    platforms: [.macOS("26.0")],
    products: [
        .executable(name: "NSpace", targets: ["NSpaceApp"]),
        .executable(name: "nspace-probe", targets: ["NSpaceProbe"]),
        // App extensions (Lane 7): plain executables that scripts/build-app.sh wraps into .appex bundles
        .executable(name: "NSpaceFinderSync", targets: ["NSpaceFinderSync"]),
        .executable(name: "NSpaceShare", targets: ["NSpaceShare"]),
    ],
    targets: [
        .target(name: "NSpaceContracts"),
        .target(name: "NSpaceWeb", dependencies: ["NSpaceContracts"]),
        .target(name: "NSpaceSSH", dependencies: ["NSpaceContracts"]),
        .target(name: "NSpaceCloudOnly"),
        .testTarget(name: "NSpaceWebTests", dependencies: ["NSpaceWeb", "NSpaceContracts", "NSpaceTestSupport"]),
        .target(name: "NSpaceKernel", dependencies: ["NSpaceContracts"]),
        .executableTarget(
            name: "NSpaceApp",
            dependencies: ["NSpaceKernel", "NSpaceContracts", "NSpaceWeb", "NSpaceCloudOnly"] + podDeps
        ),
        .executableTarget(
            name: "NSpaceProbe",
            dependencies: ["NSpaceKernel", "NSpaceContracts"] + podDeps
        ),
        .executableTarget(name: "NSpaceFinderSync", dependencies: ["ExtensionBridge"]),
        .executableTarget(name: "NSpaceShare", dependencies: ["ExtensionBridge"]),
        .target(name: "NSpaceTestSupport", dependencies: ["NSpaceContracts"], path: "Tests/NSpaceTestSupport"),
        .testTarget(name: "NSpaceTestSupportTests", dependencies: ["NSpaceTestSupport", "NSpaceContracts"]),
        .testTarget(name: "NSpaceContractsTests", dependencies: ["NSpaceContracts", "NSpaceTestSupport"]),
        .testTarget(name: "NSpaceKernelTests", dependencies: ["NSpaceKernel", "NSpaceContracts", "NSpaceTestSupport"]),
        .testTarget(name: "NSpaceAppTests", dependencies: ["NSpaceApp", "NSpaceSSH", "NSpaceContracts", "NSpaceTestSupport"] + podDeps),
    ] + podTargets + podTestTargets
)
