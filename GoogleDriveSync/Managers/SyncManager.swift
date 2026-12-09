//
//  SyncManager.swift
//  DriveSync
//
//  Created by saihgupr on 2024-12-11.
//  Edited by MichasCoup on 2026-07-26.
//

import Foundation
import SwiftUI
import UserNotifications
import ServiceManagement

@MainActor
class SyncManager: ObservableObject {
    
    struct GitHubRelease: Codable {
        let tagName: String
        let htmlUrl: String
        
        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case htmlUrl = "html_url"
        }
    }

    // MARK: - Published State
    
    @Published var folders: [SyncFolder] = []
    @Published var settings: AppSettings
    @Published var isRcloneInstalled: Bool = false
    @Published var rcloneVersion: String = ""
    @Published var availableRemotes: [RcloneRemote] = []
    @Published var isSyncing: Bool = false
    @Published var currentSyncFolder: SyncFolder?
    @Published var lastSyncDate: Date?
    @Published var syncProgress: String = ""
    @Published var syncProgressPercent: Double? = nil  // 0.0 to 1.0
    @Published private(set) var syncCancelled: Bool = false
    
    /// Remotes Google rejected during the last sync. Cleared by a successful
    /// sync, or by reconnecting the account.
    @Published var accountsNeedingReconnect: Set<String> = [] {
        didSet {
            UserDefaults.standard.set(
                Array(accountsNeedingReconnect).sorted(),
                forKey: Self.reconnectAccountsKey
            )
        }
    }
    
    /// Set by the menu bar so Settings can open the right sheet. Consumed by
    /// the Accounts tab once it appears.
    @Published var requestedReconnectRemote: String?
    
    private static let reconnectAccountsKey = "DriveSync.AccountsNeedingReconnect"
    
    // MARK: - Computed Properties
    
    /// Enabled folders only (for UI display)
    var enabledFolders: [SyncFolder] {
        folders.filter { $0.isEnabled }
    }
    
    var statusIcon: String {
        if !isRcloneInstalled {
            return "exclamationmark.icloud"
        } else if isSyncing {
            return "arrow.triangle.2.circlepath.icloud"
        } else if enabledFolders.contains(where: { $0.lastSyncStatus == .error }) {
            return "xmark.icloud"
        } else {
            return "checkmark.icloud"
        }
    }
    
    var statusText: String {
        if !isRcloneInstalled {
            return "rclone not installed"
        } else if isSyncing {
            if let folder = currentSyncFolder {
                return "Syncing \(folder.displayName)..."
            }
            return "Syncing..."
        } else if accountsNeedingReconnect.count == 1 {
            return "Google sign-in expired"
        } else if accountsNeedingReconnect.count > 1 {
            return "\(accountsNeedingReconnect.count) accounts need sign-in"
        } else {
            let errorCount = enabledFolders.filter { $0.lastSyncStatus == .error }.count
            if errorCount > 0 {
                return "\(errorCount) folder\(errorCount == 1 ? "" : "s") failed to sync"
            } else if let lastSync = lastSyncDate {
                let formatter = RelativeDateTimeFormatter()
                formatter.unitsStyle = .abbreviated
                return "Last sync: \(formatter.localizedString(for: lastSync, relativeTo: Date()))"
            } else {
                return "Ready"
            }
        }
    }
    
    // MARK: - Private Properties
    
    private var rclone: RcloneWrapper!
    private var syncTimer: Timer?
    private let userDefaultsKey = "DriveSync.Folders"
    private let settingsKey = "DriveSync.Settings"
    
    // MARK: - Initialization
    
    init() {
        // Load settings first
        if let data = UserDefaults.standard.data(forKey: settingsKey),
           var savedSettings = try? JSONDecoder().decode(AppSettings.self, from: data) {
            // Always check if there's a bundled rclone path that should override or update the saved one
            if let bundledPath = AppSettings.detectRclonePath() {
                savedSettings.rclonePath = bundledPath
            }
            self.settings = savedSettings
        } else {
            // Auto-detect rclone path (defaults to bundle if present)
            let detectedPath = AppSettings.detectRclonePath() ?? AppSettings.defaultRclonePath
            self.settings = AppSettings(rclonePath: detectedPath)
        }
        
        // Now initialize rclone with settings
        self.rclone = RcloneWrapper(rclonePath: self.settings.rclonePath)
        
        // Load folders
        loadFolders()
        
        // Seed from errors stored by an older version, then restore this
        // version's list. Drop names with no folder so an account deleted
        // outside the app cannot leave a permanent banner.
        var needingReconnect = Set(
            folders
                .filter { $0.lastSyncStatus == .error }
                .compactMap { folder -> String? in
                    guard let message = folder.lastError,
                          RcloneError.isAuthorizationMessage(message) else { return nil }
                    return folder.remoteName
                }
        )
        if let saved = UserDefaults.standard.stringArray(forKey: Self.reconnectAccountsKey) {
            needingReconnect.formUnion(saved)
        }
        let knownRemotes = Set(folders.map(\.remoteName))
        accountsNeedingReconnect = needingReconnect.intersection(knownRemotes)
        
        // Initial setup
        Task {
            await checkRcloneInstallation()
            await refreshRemotes()
            await clearStaleReconnectState()
            scheduleSync()
            
            if settings.syncOnLaunch && !folders.isEmpty {
                await syncAll()
            }
            
            if settings.checkUpdatesAutomatically {
                performAutomaticUpdateCheck()
            }
        }
    }
    
    // MARK: - Persistence
    
    private func loadFolders() {
        if let data = UserDefaults.standard.data(forKey: userDefaultsKey),
           let savedFolders = try? JSONDecoder().decode([SyncFolder].self, from: data) {
            self.folders = savedFolders
        }
    }
    
    func saveFolders() {
        if let data = try? JSONEncoder().encode(folders) {
            UserDefaults.standard.set(data, forKey: userDefaultsKey)
        }
    }
    
    func saveSettings() {
        if let data = try? JSONEncoder().encode(settings) {
            UserDefaults.standard.set(data, forKey: settingsKey)
        }
        
        // Update rclone wrapper with new path
        rclone = RcloneWrapper(rclonePath: settings.rclonePath)
        
        // Update launch at login
        updateLaunchAtLogin()
        
        // Restart timer with new interval
        scheduleSync()
    }
    
    // MARK: - rclone Management
    
    func checkRcloneInstallation() async {
        isRcloneInstalled = await rclone.isInstalled()
        if isRcloneInstalled {
            do {
                rcloneVersion = try await rclone.version()
            } catch {
                rcloneVersion = "Unknown"
            }
        }
    }
    
    func refreshRemotes() async {
        guard isRcloneInstalled else { return }
        
        do {
            // We now support all remotes, not just drive
            availableRemotes = try await rclone.listRemotes()
        } catch {
            print("Failed to list remotes: \(error)")
        }
    }
    
    /// The rclone wrapper, for flows that run several rclone commands with
    /// their own progress state (see `DriveAccountConnector`).
    var rcloneWrapper: RcloneWrapper { rclone }
    
    // Quick setup removed in favor of generic support
    
    /// Rename a remote to a user-friendly name
    func renameRemote(from oldName: String, to newName: String) async -> Bool {
        do {
            try await rclone.renameRemote(from: oldName, to: newName)
            await refreshRemotes()
            
            // Update any existing folders that use this remote
            for index in folders.indices where folders[index].remoteName == oldName {
                folders[index].remoteName = newName
                folders[index].bisyncState = .uninitialized
            }
            saveFolders()
            
            return true
        } catch {
            print("Failed to rename remote: \(error)")
            return false
        }
    }
    
    /// Delete a remote
    func deleteRemote(name: String) async {
        do {
            try await rclone.deleteRemote(name: name)
            await refreshRemotes()
            
            // Remove any folders that use this remote
            folders.removeAll { $0.remoteName == name }
            saveFolders()
        } catch {
            print("Failed to delete remote: \(error)")
        }
    }
    
    // MARK: - Folder Management
    
    func addFolder(
        localPath: String,
        remoteName: String,
        remotePath: String = "",
        syncMode: SyncMode = .sync
    ) {
        let folder = SyncFolder(
            localPath: localPath,
            remoteName: remoteName,
            remotePath: remotePath,
            syncMode: syncMode
        )
        folders.append(folder)
        saveFolders()
    }
    
    func removeFolder(_ folder: SyncFolder) {
        folders.removeAll { $0.id == folder.id }
        saveFolders()
    }
    
    /// Clears the reconnect banner after a successful re-authorization.
    ///
    /// Folders are only reset to idle. The next sync proves the account works;
    /// nothing is marked successful on the strength of a token alone.
    func markAccountReconnected(_ remoteName: String) {
        accountsNeedingReconnect.remove(remoteName)
        
        for index in folders.indices where folders[index].remoteName == remoteName {
            if folders[index].lastSyncStatus == .error {
                folders[index].lastSyncStatus = .idle
                folders[index].lastError = nil
            }
        }
        
        saveFolders()
    }
    
    /// Queues a reconnect request for the Accounts tab. The menu bar popover is
    /// transient, so the sign-in sheet lives in the Settings window instead.
    func requestReconnect(_ remote: String) {
        requestedReconnectRemote = remote
    }
    
    /// Returns and clears the queued request, if any.
    func takeReconnectRequest() -> String? {
        defer { requestedReconnectRemote = nil }
        return requestedReconnectRemote
    }
    
    /// Drops remotes that still authenticate, so upgrading with an error
    /// stored by an older version cannot show a stale reconnect banner when
    /// the token was already fixed outside the app.
    private func clearStaleReconnectState() async {
        guard !accountsNeedingReconnect.isEmpty else { return }
        
        for remote in Array(accountsNeedingReconnect) {
            if (try? await rclone.verifyRemote(name: remote)) != nil {
                accountsNeedingReconnect.remove(remote)
            }
        }
    }
    
    /// Records an auth failure per account so the UI can offer one reconnect
    /// action instead of repeating the raw rclone error on every folder.
    private func noteSyncFailure(_ error: Error, remoteName: String) {
        guard let rcloneError = error as? RcloneError, rcloneError.isAuthorizationFailure else {
            return
        }
        accountsNeedingReconnect.insert(remoteName)
    }
    
    func updateFolder(_ folder: SyncFolder) {
        guard let index = folders.firstIndex(where: {
            $0.id == folder.id
        }) else {
            return
        }

        let oldFolder = folders[index]
        var updatedFolder = folder

        let syncConfigurationChanged =
            oldFolder.localPath != folder.localPath ||
            oldFolder.remoteName != folder.remoteName ||
            oldFolder.remotePath != folder.remotePath ||
            oldFolder.ignoredPatterns != folder.ignoredPatterns ||
            oldFolder.syncMode != folder.syncMode

        if syncConfigurationChanged {
            updatedFolder.bisyncState = .uninitialized
        }

        folders[index] = updatedFolder
        saveFolders()
    }
    
    /// Open the folder in the provider's web interface (if supported) or just open the browser
    func openRemoteFolder(_ folder: SyncFolder) async {
        // Attempt to guess the web URL based on remote type
        // This is non-trivial for generic remotes.
        // For now, we'll try to support Drive if possible, or just fail gracefully.
        
        guard let remote = availableRemotes.first(where: { $0.name == folder.remoteName }) else { return }
        
        if remote.type == "drive" {
            // Google Drive specific logic
            if let folderID = await rclone.getFolderID(remote: folder.remoteName, path: folder.remotePath) {
                var urlString: String
                if folderID == "root" {
                     urlString = "https://drive.google.com/drive/my-drive"
                } else {
                     urlString = "https://drive.google.com/drive/folders/\(folderID)"
                }
                 if let encodedEmail = folder.remoteName.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
                    urlString += "?authuser=\(encodedEmail)"
                }
                
                if let url = URL(string: urlString) {
                    await MainActor.run { _ = NSWorkspace.shared.open(url) }
                }
            }
        } else if remote.type == "dropbox" {
            // Basic Dropbox support could go here
             if let url = URL(string: "https://www.dropbox.com/home") {
                await MainActor.run { _ = NSWorkspace.shared.open(url) }
             }
        } else {
             // Generic fallback
        }
    }
    
    // MARK: - Sync Operations
    
    func syncAll() async {
        guard !isSyncing else { return }
        syncCancelled = false
        isSyncing = true

        let folderIDs = folders
            .filter { $0.isEnabled }
            .map { $0.id }

        for folderID in folderIDs {
            guard !syncCancelled else {
                break
            }

            guard let index = folders.firstIndex(where: {
                $0.id == folderID
            }) else {
                continue
            }

            currentSyncFolder = folders[index]
            folders[index].lastSyncStatus = .syncing
            
            let localPath = folders[index].localPath
            let remotePath = folders[index].fullRemotePath
            let ignoredPatterns = folders[index].ignoredPatterns
            let syncMode = folders[index].syncMode
            let bisyncState = folders[index].bisyncState

            // Resolve the actual local path (handling Volume-1 issues).
            // A disconnected volume is a waiting state, not a failure
            // (#17): skip this folder and keep syncing the rest.
            let resolvedPath: String
            switch resolveLocalPathDetailed(localPath) {
            case .ready(let path):
                resolvedPath = path
            case .waitingForDrive:
                folders[index].lastSyncStatus = .waitingForDrive
                folders[index].lastError = nil
                continue
            case .missing:
                resolvedPath = localPath
            }

            do {
                let result: SyncResult

                switch syncMode {
                case .sync:
                    result = try await rclone.sync(
                        source: resolvedPath,
                        destination: remotePath,
                        ignoredPatterns: ignoredPatterns
                    ) { [weak self] progress in
                        Task { @MainActor in
                            self?.syncProgress =
                                self?.simplifyProgress(progress) ?? progress

                            self?.syncProgressPercent =
                                self?.parseProgressPercent(from: progress)
                        }
                    }

                case .bisync:
                    let mode: BisyncMode
                    switch bisyncState {
                    case .uninitialized: mode = .initial
                    case .ready: mode = .normal
                    case .needsResync: mode = .resync
                    }

                    result = try await rclone.bidirectionalSync(
                        local: resolvedPath,
                        remote: remotePath,
                        ignoredPatterns: ignoredPatterns,
                        mode: mode
                    ) { [weak self] progress in
                        Task { @MainActor in
                            self?.syncProgress =
                                self?.simplifyProgress(progress) ?? progress

                            self?.syncProgressPercent =
                                self?.parseProgressPercent(from: progress)
                        }
                    }
                }

                // The array may have changed during await,
                // so resolve the index again.
                guard let currentIndex = folders.firstIndex(where: {
                    $0.id == folderID
                }) else {
                    continue
                }

                let configurationUnchanged =
                    folders[currentIndex].localPath == localPath &&
                    folders[currentIndex].fullRemotePath == remotePath &&
                    folders[currentIndex].ignoredPatterns == ignoredPatterns &&
                    folders[currentIndex].syncMode == syncMode

                if result.success && syncMode == .bisync && configurationUnchanged {
                    folders[currentIndex].bisyncState = .ready
                }

                folders[currentIndex].lastSyncDate = Date()
                folders[currentIndex].lastSyncStatus = result.success ? .success : .error
                folders[currentIndex].lastError = nil
                accountsNeedingReconnect.remove(folders[currentIndex].remoteName)

            } catch {
                // The array may also have changed when an error
                // occurred during the awaited operation.
                guard let currentIndex = folders.firstIndex(where: {
                    $0.id == folderID
                }) else {
                    continue
                }

                if syncCancelled {
                    folders[currentIndex].lastSyncStatus = .idle
                    folders[currentIndex].lastError = nil
                } else {
                    let configurationUnchanged =
                        folders[currentIndex].localPath == localPath &&
                        folders[currentIndex].fullRemotePath == remotePath &&
                        folders[currentIndex].ignoredPatterns == ignoredPatterns &&
                        folders[currentIndex].syncMode == syncMode

                    if syncMode == .bisync,
                       configurationUnchanged,
                       let rcloneError = error as? RcloneError,
                       case .bisyncNeedsResync(_) = rcloneError {

                        folders[currentIndex].bisyncState = .needsResync
                    }

                    folders[currentIndex].lastSyncStatus = .error
                    folders[currentIndex].lastError = error.localizedDescription
                    noteSyncFailure(error, remoteName: folders[currentIndex].remoteName)
                }
            }
        }

        let wasCancelled = syncCancelled
        currentSyncFolder = nil
        syncProgress = ""
        syncProgressPercent = nil
        syncCancelled = false
        isSyncing = false

        if !wasCancelled {
            lastSyncDate = Date()
        }

        saveFolders()

        if !wasCancelled {
            await sendSyncNotification(folders)
        }
    }

    /// Cancel the current sync operation
    func cancelSync() {
        guard isSyncing else { return }
        syncCancelled = true
        syncProgress = "Cancelling..."
        
        // Terminate the rclone process immediately
        Task {
            await rclone.cancelCurrentOperation()
        }
    }
    
    func syncFolder(_ folder: SyncFolder) async {
        guard !isSyncing else { return }

        let folderID = folder.id
        guard let index = folders.firstIndex(where:{ $0.id == folderID }) else { return }
        
        syncCancelled = false
        isSyncing = true
        currentSyncFolder = folders[index]
        folders[index].lastSyncStatus = .syncing
        
        let localPath = folders[index].localPath
        let remotePath = folders[index].fullRemotePath
        let ignoredPatterns = folders[index].ignoredPatterns
        let syncMode = folders[index].syncMode
        let bisyncState = folders[index].bisyncState

        // Resolve the actual local path (handling Volume-1 issues).
        // A disconnected volume is a waiting state, not a failure (#17).
        let resolvedPath: String
        switch resolveLocalPathDetailed(localPath) {
        case .ready(let path):
            resolvedPath = path
        case .waitingForDrive:
            folders[index].lastSyncStatus = .waitingForDrive
            folders[index].lastError = nil
            currentSyncFolder = nil
            syncProgress = ""
            syncProgressPercent = nil
            isSyncing = false
            saveFolders()
            return
        case .missing:
            resolvedPath = localPath
        }
        
        do {
            let result: SyncResult

            switch syncMode {
            case .sync:
                result = try await rclone.sync(
                    source: resolvedPath,
                    destination: remotePath,
                    ignoredPatterns: ignoredPatterns
                ) { [weak self] progress in
                    Task { @MainActor in
                        self?.syncProgress =
                            self?.simplifyProgress(progress) ?? progress

                        self?.syncProgressPercent =
                            self?.parseProgressPercent(from: progress)
                    }
                }

            case .bisync:
                let mode: BisyncMode
                switch bisyncState {
                case .uninitialized: mode = .initial
                case .ready: mode = .normal
                case .needsResync: mode = .resync
                }

                result = try await rclone.bidirectionalSync(
                    local: resolvedPath,
                    remote: remotePath,
                    ignoredPatterns: ignoredPatterns,
                    mode: mode
                ) { [weak self] progress in
                    Task { @MainActor in
                        self?.syncProgress =
                            self?.simplifyProgress(progress) ?? progress

                        self?.syncProgressPercent =
                            self?.parseProgressPercent(from: progress)
                    }
                }
            }
            
            if let currentIndex = folders.firstIndex(where: {$0.id == folderID}) {
                let configurationUnchanged =
                    folders[currentIndex].localPath == localPath &&
                    folders[currentIndex].fullRemotePath == remotePath &&
                    folders[currentIndex].ignoredPatterns == ignoredPatterns &&
                    folders[currentIndex].syncMode == syncMode

                if result.success && syncMode == .bisync && configurationUnchanged {
                    folders[currentIndex].bisyncState = .ready
                }

                folders[currentIndex].lastSyncDate = Date()
                folders[currentIndex].lastSyncStatus = result.success ? .success : .error
                folders[currentIndex].lastError = nil
                accountsNeedingReconnect.remove(folders[currentIndex].remoteName)
            }
            
        } catch {
            if let currentIndex = folders.firstIndex(where: {$0.id == folderID}) {
                if syncCancelled {
                    folders[currentIndex].lastSyncStatus = .idle
                    folders[currentIndex].lastError = nil
                } else {
                    let configurationUnchanged =
                        folders[currentIndex].localPath == localPath &&
                        folders[currentIndex].fullRemotePath == remotePath &&
                        folders[currentIndex].ignoredPatterns == ignoredPatterns &&
                        folders[currentIndex].syncMode == syncMode

                    if syncMode == .bisync,
                       configurationUnchanged,
                       let rcloneError = error as? RcloneError,
                       case .bisyncNeedsResync(_) = rcloneError {

                        folders[currentIndex].bisyncState = .needsResync
                    }

                    folders[currentIndex].lastSyncStatus = .error
                    folders[currentIndex].lastError = error.localizedDescription
                    noteSyncFailure(error, remoteName: folders[currentIndex].remoteName)
                }
            }
        }
        
        let wasCancelled = syncCancelled
        currentSyncFolder = nil
        syncProgress = ""
        syncProgressPercent = nil
        syncCancelled = false
        isSyncing = false

        if !wasCancelled {
            lastSyncDate = Date()
        }

        saveFolders()
    }
    
    private enum LocalPathResolution {
        case ready(String)
        case waitingForDrive
        case missing
    }

    /// Resolve the correct path for a volume that might have a suffix
    /// (e.g. /Volumes/Name-1). A configured path whose volume is not
    /// mounted at all reports `.waitingForDrive` (#17) so callers can
    /// skip it without counting a failure. A mounted volume with a
    /// missing subfolder reports `.missing` and syncs (and fails) as
    /// before, so real configuration errors still surface.
    private func resolveLocalPathDetailed(_ path: String) -> LocalPathResolution {
        // If path exists as is, use it
        if FileManager.default.fileExists(atPath: path) {
            return .ready(path)
        }

        // Only try to be smart about /Volumes paths
        guard path.hasPrefix("/Volumes/") else { return .missing }

        // Example: /Volumes/Media/Backup -> components: ["", "Volumes", "Media", "Backup"]
        let components = path.components(separatedBy: "/")
        guard components.count >= 3 else { return .missing }

        let volumeName = components[2] // "Media"
        let relativePath = components.dropFirst(3).joined(separator: "/") // "Backup"

        // Remove trailing number if present (e.g., "Media-1" -> "Media")
        func baseName(_ name: String) -> String {
            var base = name
            if let range = base.range(of: "-[0-9]+$", options: .regularExpression) {
                base.removeSubrange(range)
            }
            return base
        }
        let baseVolumeName = baseName(volumeName)

        do {
            let volumes = try FileManager.default.contentsOfDirectory(atPath: "/Volumes")
            let matching = volumes.filter { baseName($0) == baseVolumeName }

            // No mounted volume matches at all: the drive is disconnected.
            if matching.isEmpty {
                return .waitingForDrive
            }

            // Look for the configured subfolder on a matching volume.
            for candidate in matching {
                let newVolumePath = "/Volumes/\(candidate)"
                let fullNewPath = relativePath.isEmpty ? newVolumePath : "\(newVolumePath)/\(relativePath)"

                if FileManager.default.fileExists(atPath: fullNewPath) {
                    if path != fullNewPath {
                        print("Smart Resolve: Remapped \(path) -> \(fullNewPath)")
                    }
                    return .ready(fullNewPath)
                }
            }
        } catch {
            print("Error listing /Volumes: \(error)")
        }

        return .missing
    }

    private func resolveLocalPath(_ path: String) -> String {
        switch resolveLocalPathDetailed(path) {
        case .ready(let resolved): return resolved
        case .waitingForDrive, .missing: return path
        }
    }
    
    /// Parse percentage from rclone progress output
    private func parseProgressPercent(from output: String) -> Double? {
        // rclone outputs progress like: "Transferred: 5 / 10, 50%" or just "50%"
        let pattern = #"(\d+)%"#
        if let regex = try? NSRegularExpression(pattern: pattern),
           let match = regex.firstMatch(in: output, range: NSRange(output.startIndex..., in: output)),
           let range = Range(match.range(at: 1), in: output),
           let percent = Double(output[range]) {
            return percent / 100.0
        }
        return nil
    }
    
    /// Simplify rclone progress output to just show transferred/total and ETA
    /// Input: "5.459 MiB / 6.622 MiB, 82%, ... 63 KiB/s, ETA 2s (xfr#20/29)"
    /// Output: "5.5 / 6.6 MiB • ETA 2s"
    private func simplifyProgress(_ progress: String) -> String {
        var transferred = ""
        var total = ""
        var unit = ""
        var eta = ""
        
        // Extract transferred/total bytes (e.g., "5.459 MiB / 6.622 MiB")
        let bytesPattern = #"([\d.]+)\s*([\w]+)\s*/\s*([\d.]+)\s*([\w]+)"#
        if let regex = try? NSRegularExpression(pattern: bytesPattern),
           let match = regex.firstMatch(in: progress, range: NSRange(progress.startIndex..., in: progress)) {
            if let range1 = Range(match.range(at: 1), in: progress),
               let range3 = Range(match.range(at: 3), in: progress),
               let range4 = Range(match.range(at: 4), in: progress) {
                let t = Double(progress[range1]) ?? 0
                let tot = Double(progress[range3]) ?? 0
                transferred = String(format: "%.1f", t)
                total = String(format: "%.1f", tot)
                unit = String(progress[range4])
            }
        }
        
        // Extract ETA (e.g., "ETA 2s" or "ETA 1m30s")
        let etaPattern = #"ETA\s+([\w\d]+)"#
        if let regex = try? NSRegularExpression(pattern: etaPattern),
           let match = regex.firstMatch(in: progress, range: NSRange(progress.startIndex..., in: progress)),
           let range = Range(match.range(at: 1), in: progress) {
            eta = String(progress[range])
        }
        
        // Build simplified string
        if !transferred.isEmpty && !total.isEmpty {
            var result = "\(transferred) / \(total) \(unit)"
            if !eta.isEmpty && eta != "-" {
                result += " • ETA \(eta)"
            }
            return result
        }
        
        return progress
    }
    
    // MARK: - Timer
    
    private func scheduleSync() {
        syncTimer?.invalidate()
        
        // For daily sync, schedule at specific time
        if case .daily = settings.syncInterval {
            scheduleDailySync()
            return
        }
        
        // For other intervals, use fixed interval timer
        guard let interval = settings.syncInterval.intervalSeconds else { return }
        
        syncTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                await self?.syncAll()
            }
        }
    }
    
    /// Schedule a sync at the user's preferred daily sync time
    private func scheduleDailySync() {
        let calendar = Calendar.current
        let syncTimeComponents = calendar.dateComponents([.hour, .minute], from: settings.dailySyncTime)
        
        // Calculate next occurrence of this time
        var nextSyncDate: Date
        
        // Get today at the sync time
        var todayComponents = calendar.dateComponents([.year, .month, .day], from: Date())
        todayComponents.hour = syncTimeComponents.hour
        todayComponents.minute = syncTimeComponents.minute
        todayComponents.second = 0
        
        if let todayAtSyncTime = calendar.date(from: todayComponents) {
            if todayAtSyncTime > Date() {
                // Sync time is still coming today
                nextSyncDate = todayAtSyncTime
            } else {
                // Sync time already passed, schedule for tomorrow
                nextSyncDate = calendar.date(byAdding: .day, value: 1, to: todayAtSyncTime) ?? todayAtSyncTime
            }
        } else {
            // Fallback: schedule for 24 hours from now
            nextSyncDate = Date().addingTimeInterval(24 * 60 * 60)
        }
        
        let timeUntilSync = nextSyncDate.timeIntervalSince(Date())
        
        // Schedule one-shot timer, then reschedule after sync
        syncTimer = Timer.scheduledTimer(withTimeInterval: timeUntilSync, repeats: false) { [weak self] _ in
            Task { @MainActor in
                await self?.syncAll()
                // Reschedule for the next day
                self?.scheduleDailySync()
            }
        }
    }
    
    // MARK: - Notifications
    
    private func sendSyncNotification(_ folders: [SyncFolder]) async {
        let errorCount = folders.filter { $0.lastSyncStatus == .error }.count
        let hasErrors = errorCount > 0
        
        // Check settings - if neither is enabled, return early
        if !settings.showNotifications && !(hasErrors && settings.notifyOnError) {
            return
        }
        
        let content = UNMutableNotificationContent()
        content.sound = .default
        
        if !accountsNeedingReconnect.isEmpty {
            content.title = "Google sign-in expired"
            let names = accountsNeedingReconnect.sorted().joined(separator: ", ")
            content.body = "Reconnect \(names) to resume syncing. Your files are unchanged."
            content.categoryIdentifier = "SYNC_ERROR"
            
            if #available(macOS 12.0, *) {
                content.interruptionLevel = .timeSensitive
            }
        } else if hasErrors {
            content.title = "Sync Failed"
            content.body = "\(errorCount) folder(s) encountered errors"
            content.categoryIdentifier = "SYNC_ERROR"
            
            // Mark as time sensitive for errors
            if #available(macOS 12.0, *) {
                content.interruptionLevel = .timeSensitive
            }
        } else {
            // Success case - only proceed if showNotifications is true
            guard settings.showNotifications else { return }
            
            content.title = "Sync Complete"
            content.body = "\(folders.count) folder(s) synced successfully"
        }
        
        let request = UNNotificationRequest(
            identifier: UUID().uuidString,
            content: content,
            trigger: nil
        )
        
        try? await UNUserNotificationCenter.current().add(request)
    }
    
    func requestNotificationPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
            print("Notification permission: \(granted)")
        }
    }
    
    // MARK: - Launch at Login
    
    private func updateLaunchAtLogin() {
        do {
            if settings.launchAtLogin {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            print("Failed to update launch at login: \(error)")
        }
    }
    // MARK: - Updates
    
    private func performAutomaticUpdateCheck() {
        Task {
            do {
                let (isAvailable, latestVersion, _) = try await checkForUpdates()
                if isAvailable {
                    await sendUpdateNotification(version: latestVersion)
                }
            } catch {
                print("Failed to check for updates: \(error)")
            }
        }
    }
    
    private func sendUpdateNotification(version: String) async {
        let content = UNMutableNotificationContent()
        content.title = "Update Available"
        content.body = "Version \(version) is available on GitHub."
        content.sound = .default
        
        // Use a fixed identifier to avoid spamming the user if they don't update
        let request = UNNotificationRequest(
            identifier: "UPDATE_AVAILABLE",
            content: content,
            trigger: nil
        )
        
        try? await UNUserNotificationCenter.current().add(request)
    }
    
    /// Check for updates via GitHub API
    /// Returns: (isUpdateAvailable, latestVersion, releaseURL)
    func checkForUpdates() async throws -> (Bool, String, URL?) {
        let repoName = "GoogleDriveSync"
        let url = URL(string: "https://api.github.com/repos/saihgupr/\(repoName)/releases/latest")!
        var request = URLRequest(url: url)
        request.setValue("application/vnd.github.v3+json", forHTTPHeaderField: "Accept")
        
        let currentVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
        request.setValue("\(repoName)/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        
        let (data, response) = try await URLSession.shared.data(for: request)
        
        if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode != 200 {
            print("Update check failed with status code: \(httpResponse.statusCode)")
            if httpResponse.statusCode == 404 {
                print("No 'Latest' release found on GitHub. Make sure your release is not marked as a draft or pre-release.")
            }
            throw URLError(.badServerResponse)
        }
        
        let release = try JSONDecoder().decode(GitHubRelease.self, from: data)
        
        let latestVersion = release.tagName.replacingOccurrences(of: "v", with: "")
        
        let isUpdateAvailable = compareVersions(latest: latestVersion, current: currentVersion)
        
        return (isUpdateAvailable, release.tagName, URL(string: release.htmlUrl))
    }
    
    private func compareVersions(latest: String, current: String) -> Bool {
        let latestComponents = latest.split(separator: ".").compactMap { Int($0) }
        let currentComponents = current.split(separator: ".").compactMap { Int($0) }
        
        let maxCount = max(latestComponents.count, currentComponents.count)
        
        for i in 0..<maxCount {
            let v1 = i < latestComponents.count ? latestComponents[i] : 0
            let v2 = i < currentComponents.count ? currentComponents[i] : 0
            
            if v1 > v2 { return true }
            if v1 < v2 { return false }
        }
        
        return false
    }
}
