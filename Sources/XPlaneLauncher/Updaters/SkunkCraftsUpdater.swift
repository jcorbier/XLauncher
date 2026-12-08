//
//  Copyright (c) 2026 Jeremie Corbier
//
//  Permission is hereby granted, free of charge, to any person obtaining a copy
//  of this software and associated documentation files (the "Software"), to deal
//  in the Software without restriction, including without limitation the rights
//  to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
//  copies of the Software, and to permit persons to whom the Software is
//  furnished to do so, subject to the following conditions:
//
//  The above copyright notice and this permission notice shall be included in all
//  copies or substantial portions of the Software.
//
//  THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
//  IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
//  FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
//  AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
//  LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
//  OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
//  SOFTWARE.
//

import Foundation
import zlib

struct SkunkCraftsPackMember: Sendable, Equatable, Hashable {
    let memberId: String
    let defaultFolder: String
    let depotURL: String
}

struct SkunkCraftsChannelInfo: Sendable, Equatable {
    var name: String
    var module: String
    var zone: String
    var isPublic: Bool
}

struct SkunkCraftsRemoteConfig: Sendable {
    var name: String? = nil
    var version: String? = nil
    var module: String? = nil
    var zone: String? = nil
    var protocolLevel: Int? = nil
    var manifestFileName: String? = nil
    var isLocked: Bool = false
    var mainName: String? = nil
    var changelogPath: String? = nil
    var readmePath: String? = nil
    var packKeys: [String: String] = [:]
    var publicChannels: [(name: String, url: String)] = []
}

struct SkunkCraftsCRCCacheEntry: Sendable, Equatable {
    let size: Int64
    let mtime: Int64
    let crc: UInt32
}

struct SkunkCraftsConfig: Sendable {
    var name: String
    var version: String?
    var remoteManifestURL: String?
    var baseURL: String?
    var configFileName: String? = nil
    var isBetaEnabled: Bool = false
    var protocolLevel: Int = 1
    var zone: String? = nil
    var manifestFileName: String? = nil
    var activeChannel: String = "stable"
    var availableChannels: [String] = []
    var channels: [SkunkCraftsChannelInfo] = []
    var changelogPath: String? = nil
    var readmePath: String? = nil
    var isDisabled: Bool = false
    var isLocked: Bool = false
    var liveriesEnabled: Bool = true
    var mainName: String? = nil
    var packId: String? = nil
    var memberId: String? = nil
    var packName: String? = nil
    var packMembers: [SkunkCraftsPackMember] = []

    var publicChannels: [SkunkCraftsChannelInfo] {
        channels
            .filter { $0.isPublic }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}

struct SkunkCraftsFileItem: Sendable {
    let relativePath: String
    let expectedCRC: String?
    let expectedSize: Int64?
}

actor SkunkCraftsUpdaterService {
    static let shared = SkunkCraftsUpdaterService()
    private var fileManager: FileManager { .default }
    private let session: URLSession

    init(session: URLSession? = nil) {
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            config.urlCache = nil
            config.timeoutIntervalForRequest = 30
            config.timeoutIntervalForResource = 300
            // Present as a standard web browser (PUBLISHING.md §4 #6, client 4.1.1+)
            config.httpAdditionalHeaders = [
                "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"
            ]
            self.session = URLSession(configuration: config)
        }
    }

    // MARK: - Remote Config Parsing

    nonisolated func parseRemoteConfigMetadata(from content: String) -> SkunkCraftsRemoteConfig {
        var result = SkunkCraftsRemoteConfig()
        let lines = content.components(separatedBy: .newlines)

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") || trimmed.hasPrefix(";") { continue }

            let parts: [String]
            if trimmed.contains("|") {
                parts = trimmed.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            } else if trimmed.contains("=") {
                parts = trimmed.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            } else {
                continue
            }

            guard parts.count >= 2 else { continue }
            let rawKey = parts[0].trimmingCharacters(in: .whitespaces)
            let key = rawKey.lowercased()
            let val = parts[1].trimmingCharacters(in: .whitespaces)

            if key == "name" {
                result.name = val
            } else if key == "version" || key == "build" {
                result.version = val
            } else if key == "module" || key == "url" || key == "base_url" {
                result.module = val
            } else if key == "zone" {
                result.zone = val
            } else if key == "protocol" {
                if let p = Int(val), p >= 1 { result.protocolLevel = p }
            } else if key == "manifest" {
                result.manifestFileName = val
            } else if key == "locked" {
                result.isLocked = (val.lowercased() == "true" || val == "1")
            } else if key == "main_name" {
                let lowerVal = val.lowercased()
                if !val.isEmpty && lowerVal != "stable" {
                    result.mainName = val
                }
            } else if key == "changelog" {
                result.changelogPath = val
            } else if key == "readme" {
                result.readmePath = val
            } else if ["pack", "member", "pack_name", "pack_members"].contains(key) {
                result.packKeys[key] = val
            } else if key.hasPrefix("channel.") {
                let rawSub = String(rawKey.dropFirst("channel.".count)).trimmingCharacters(in: .whitespaces)
                let lowerSub = rawSub.lowercased()
                if rawSub.isEmpty || lowerSub == "main" || lowerSub == "stable" ||
                    lowerSub.hasSuffix(".module") || lowerSub.hasSuffix(".zone") || lowerSub.hasSuffix(".url") {
                    continue
                }
                if !val.isEmpty {
                    result.publicChannels.append((name: rawSub, url: val))
                }
            }
        }

        return result
    }

    // MARK: - URL & CDN Zone Resolution

    nonisolated func resolveBaseURL(module: String?, zone: String? = nil) -> URL? {
        guard var raw = module?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }

        // 1. IP address replacements (e.g. legacy Thranda server addresses)
        raw = raw.replacingOccurrences(of: "72.2.11.3:8080", with: "updates.thranda.org")
        raw = raw.replacingOccurrences(of: "72.2.11.34:8080", with: "updates.thranda.org")

        // 2. Remove common config / manifest suffixes if mistakenly appended to the base module
        let knownSuffixes = [
            "skunkcrafts_updater.cfg",
            "skunkcrafts_updater_beta.cfg",
            "skunkcrafts_updater_manifest.txt",
            "skunkcrafts_updater_whitelist.txt"
        ]
        for suffix in knownSuffixes {
            if raw.lowercased().hasSuffix(suffix) {
                raw = String(raw.dropLast(suffix.count))
                break
            }
        }

        // 3. CDN Zone Resolution
        var baseString: String
        let cleanZone = zone?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let cleanZone, !cleanZone.isEmpty, cleanZone.lowercased() != "custom" {
            var pathPart = raw
            if let schemeRange = pathPart.range(of: "://") {
                pathPart = String(pathPart[schemeRange.upperBound...])
            }
            while pathPart.hasPrefix("/") {
                pathPart.removeFirst()
            }
            baseString = "http://\(cleanZone)-ccd.kxcdn.com/\(pathPart)"
        } else {
            baseString = raw
        }

        while baseString.hasSuffix("/") {
            baseString.removeLast()
        }
        baseString += "/"

        return URL(string: baseString)
    }

    // MARK: - Protected Client Files

    nonisolated func isProtectedClientFile(_ relativePath: String) -> Bool {
        var normalized = relativePath.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "\\", with: "/")
        while normalized.hasPrefix("/") {
            normalized.removeFirst()
        }
        let lower = normalized.lowercased()
        if lower == "skunkcrafts_updater.cfg" ||
           lower == "skunkcrafts_updater_ignore.txt" ||
           lower == "skunkcrafts" ||
           lower.hasPrefix("skunkcrafts/") {
            return true
        }
        if lower.hasPrefix("skunkcrafts_updater_beta") && lower.hasSuffix(".cfg") {
            return true
        }
        return false
    }

    // MARK: - Channel Management

    nonisolated func hasBetaChannel(in folderURL: URL) -> Bool {
        // 1. Legacy v3 beta file in root
        let betaURL = folderURL.appendingPathComponent("skunkcrafts_updater_beta.cfg")
        if FileManager.default.fileExists(atPath: betaURL.path) {
            return true
        }

        // 2. Any root file matching skunkcrafts_updater_beta*.cfg
        if let files = try? FileManager.default.contentsOfDirectory(atPath: folderURL.path) {
            if files.contains(where: { $0.lowercased().hasPrefix("skunkcrafts_updater_beta") && $0.lowercased().hasSuffix(".cfg") }) {
                return true
            }
        }

        // 3. Modern v4 channel files in skunkcrafts/channels/
        let channelsDir = folderURL.appendingPathComponent("skunkcrafts/channels")
        if let channelFiles = try? FileManager.default.contentsOfDirectory(atPath: channelsDir.path) {
            if channelFiles.contains(where: { $0.lowercased().hasSuffix(".cfg") }) {
                return true
            }
        }

        // 4. Declared in skunkcrafts_updater.cfg directly
        let cfgURL = folderURL.appendingPathComponent("skunkcrafts_updater.cfg")
        if let parsed = parseConfig(at: cfgURL, defaultName: folderURL.lastPathComponent) {
            if parsed.availableChannels.contains(where: { $0.lowercased() != "stable" }) {
                return true
            }
        }

        return false
    }

    nonisolated func normalizedDepotURL(module: String?, zone: String? = nil) -> String? {
        resolveBaseURL(module: module, zone: zone)?.absoluteString.lowercased()
    }

    nonisolated func safeChannelFileStem(_ name: String) -> String {
        var stem = name.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .replacingOccurrences(of: ":", with: "_")
        while stem.contains("..") {
            stem = stem.replacingOccurrences(of: "..", with: "_")
        }
        return stem.isEmpty ? "channel" : stem
    }

    nonisolated func activeChannelNameFromDisk(in folderURL: URL) -> String? {
        let activeChannelCfg = folderURL.appendingPathComponent("skunkcrafts/channel.cfg")
        guard let chData = try? String(contentsOf: activeChannelCfg, encoding: .utf8) else {
            return nil
        }
        for chLine in chData.components(separatedBy: .newlines) {
            let trimmed = chLine.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#"), !trimmed.hasPrefix(";") else { continue }
            let chParts = trimmed.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            if chParts.count >= 2 && chParts[0].trimmingCharacters(in: .whitespaces).lowercased() == "channel" {
                let val = chParts[1].trimmingCharacters(in: .whitespaces)
                return val.isEmpty ? nil : val
            }
        }
        return nil
    }

    private nonisolated func parseStoredChannelFile(at fileURL: URL, defaultName: String) -> SkunkCraftsChannelInfo? {
        guard let content = try? String(contentsOf: fileURL, encoding: .utf8) else { return nil }
        var name = defaultName
        var module: String? = nil
        var zone: String = "custom"
        var isPublic: Bool = false

        for line in content.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#"), !trimmed.hasPrefix(";") else { continue }
            let parts = trimmed.contains("|")
                ? trimmed.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
                : trimmed.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            guard parts.count >= 2 else { continue }
            let k = parts[0].trimmingCharacters(in: .whitespaces).lowercased()
            let v = parts[1].trimmingCharacters(in: .whitespaces)
            if k == "channel" && !v.isEmpty {
                name = v
            } else if k == "module" || k == "url" || k == "base_url" {
                module = v
            } else if k == "zone" && !v.isEmpty {
                zone = v
            } else if k == "public" {
                isPublic = (v.lowercased() == "true" || v == "1")
            }
        }

        return SkunkCraftsChannelInfo(
            name: name,
            module: module ?? "",
            zone: zone,
            isPublic: isPublic
        )
    }

    nonisolated func loadStoredChannels(in folderURL: URL) -> (
        active: [(fileURL: URL, info: SkunkCraftsChannelInfo)],
        removed: [(fileURL: URL, info: SkunkCraftsChannelInfo)],
        withdrawn: [(fileURL: URL, info: SkunkCraftsChannelInfo)]
    ) {
        let channelsDir = folderURL.appendingPathComponent("skunkcrafts/channels")
        guard let files = try? FileManager.default.contentsOfDirectory(atPath: channelsDir.path) else {
            return ([], [], [])
        }

        var active: [(fileURL: URL, info: SkunkCraftsChannelInfo)] = []
        var removed: [(fileURL: URL, info: SkunkCraftsChannelInfo)] = []
        var withdrawn: [(fileURL: URL, info: SkunkCraftsChannelInfo)] = []

        for file in files.sorted() {
            let lower = file.lowercased()
            let fileURL = channelsDir.appendingPathComponent(file)
            if lower.hasSuffix(".cfg") {
                let stem = String(file.dropLast(".cfg".count))
                if let info = parseStoredChannelFile(at: fileURL, defaultName: stem) {
                    active.append((fileURL, info))
                }
            } else if lower.hasSuffix(".cfg.removed") {
                let stem = String(file.dropLast(".cfg.removed".count))
                if let info = parseStoredChannelFile(at: fileURL, defaultName: stem) {
                    removed.append((fileURL, info))
                }
            } else if lower.hasSuffix(".cfg.withdrawn") {
                let stem = String(file.dropLast(".cfg.withdrawn".count))
                if let info = parseStoredChannelFile(at: fileURL, defaultName: stem) {
                    withdrawn.append((fileURL, info))
                }
            }
        }

        return (active, removed, withdrawn)
    }

    private nonisolated func writeStoredChannel(_ info: SkunkCraftsChannelInfo, to fileURL: URL) {
        var content = "channel|\(info.name)\nmodule|\(info.module)\nzone|\(info.zone)\n"
        if info.isPublic {
            content += "public|true\n"
        }
        try? content.write(to: fileURL, atomically: true, encoding: .utf8)
    }

    nonisolated func setChannel(_ channelName: String, in folderURL: URL) {
        let skunkDir = folderURL.appendingPathComponent("skunkcrafts")
        try? FileManager.default.createDirectory(at: skunkDir, withIntermediateDirectories: true)
        let channelCfgURL = skunkDir.appendingPathComponent("channel.cfg")
        let normalized = channelName.lowercased() == "stable" ? "stable" : channelName
        let content = "channel|\(normalized)\n"
        try? content.write(to: channelCfgURL, atomically: true, encoding: .utf8)
    }

    nonisolated func removeChannel(_ channelName: String, in folderURL: URL) {
        let stored = loadStoredChannels(in: folderURL)
        let fm = FileManager.default
        let targetLower = channelName.lowercased()

        for entry in stored.active where entry.info.name.lowercased() == targetLower {
            let removedURL = URL(fileURLWithPath: entry.fileURL.path + ".removed")
            try? fm.removeItem(at: removedURL)
            try? fm.moveItem(at: entry.fileURL, to: removedURL)
        }

        if let current = activeChannelNameFromDisk(in: folderURL), current.lowercased() == targetLower {
            setChannel("stable", in: folderURL)
        }
    }

    nonisolated func syncPublicChannels(
        _ declared: [(name: String, url: String)],
        in folderURL: URL,
        isProductionDepot: Bool,
        productionBaseURL: String?
    ) {
        let fm = FileManager.default
        let channelsDir = folderURL.appendingPathComponent("skunkcrafts/channels")
        var stored = loadStoredChannels(in: folderURL)

        if !declared.isEmpty {
            try? fm.createDirectory(at: channelsDir, withIntermediateDirectories: true)
        }

        let currentActiveName = activeChannelNameFromDisk(in: folderURL) ?? "stable"
        var matchedActiveURLs = Set<URL>()

        for (rawName, rawURL) in declared {
            let name = rawName.trimmingCharacters(in: .whitespaces)
            let lower = name.lowercased()
            if name.isEmpty || lower == "main" || lower == "stable" ||
                lower.hasSuffix(".module") || lower.hasSuffix(".zone") || lower.hasSuffix(".url") {
                continue
            }
            guard let normURL = normalizedDepotURL(module: rawURL, zone: "custom") else { continue }
            if let prodURL = productionBaseURL, normURL == prodURL {
                continue
            }

            // Never re-offer a channel the user explicitly removed (§2.6)
            let isRemoved = stored.removed.contains { entry in
                entry.info.name.lowercased() == lower ||
                normalizedDepotURL(module: entry.info.module, zone: entry.info.zone) == normURL
            }
            if isRemoved {
                continue
            }

            // A tester who already follows the same depot through a private channel keeps that channel (§2.6)
            if stored.active.contains(where: {
                !$0.info.isPublic && normalizedDepotURL(module: $0.info.module, zone: $0.info.zone) == normURL
            }) {
                continue
            }

            // Match existing public channel by normalized URL (detects rename)
            if let existingIdx = stored.active.firstIndex(where: {
                $0.info.isPublic && normalizedDepotURL(module: $0.info.module, zone: $0.info.zone) == normURL
            }) {
                let existing = stored.active[existingIdx]
                matchedActiveURLs.insert(existing.fileURL)

                if existing.info.name != name {
                    let targetURL = channelsDir.appendingPathComponent("\(safeChannelFileStem(name)).cfg")
                    let updatedInfo = SkunkCraftsChannelInfo(name: name, module: rawURL, zone: "custom", isPublic: true)
                    writeStoredChannel(updatedInfo, to: targetURL)
                    if existing.fileURL != targetURL {
                        try? fm.removeItem(at: existing.fileURL)
                        matchedActiveURLs.insert(targetURL)
                    }
                    stored.active[existingIdx] = (targetURL, updatedInfo)

                    if currentActiveName.lowercased() == existing.info.name.lowercased() {
                        setChannel(name, in: folderURL)
                    }
                }
                continue
            }

            // Match existing public channel by name (detects depot URL move, for followers too)
            if let existingIdx = stored.active.firstIndex(where: {
                $0.info.isPublic && $0.info.name.lowercased() == lower
            }) {
                let existing = stored.active[existingIdx]
                matchedActiveURLs.insert(existing.fileURL)
                let updatedInfo = SkunkCraftsChannelInfo(name: name, module: rawURL, zone: "custom", isPublic: true)
                let targetURL = channelsDir.appendingPathComponent("\(safeChannelFileStem(name)).cfg")
                writeStoredChannel(updatedInfo, to: targetURL)
                if existing.fileURL != targetURL {
                    try? fm.removeItem(at: existing.fileURL)
                    matchedActiveURLs.insert(targetURL)
                }
                stored.active[existingIdx] = (targetURL, updatedInfo)
                continue
            }

            // Also avoid clobbering a private channel with the exact same name
            if stored.active.contains(where: { !$0.info.isPublic && $0.info.name.lowercased() == lower }) {
                continue
            }

            // Brand-new public channel: add without switching active channel (user stays on Main)
            let targetURL = channelsDir.appendingPathComponent("\(safeChannelFileStem(name)).cfg")
            let withdrawnURL = URL(fileURLWithPath: targetURL.path + ".withdrawn")
            if fm.fileExists(atPath: withdrawnURL.path) {
                try? fm.removeItem(at: withdrawnURL)
            }
            let newInfo = SkunkCraftsChannelInfo(name: name, module: rawURL, zone: "custom", isPublic: true)
            writeStoredChannel(newInfo, to: targetURL)
            matchedActiveURLs.insert(targetURL)
            stored.active.append((targetURL, newInfo))
        }

        // Only the production depot's configuration can withdraw a public channel (§2.6)
        if isProductionDepot {
            let activeFollowed = (activeChannelNameFromDisk(in: folderURL) ?? "stable").lowercased()
            for entry in stored.active where entry.info.isPublic && !matchedActiveURLs.contains(entry.fileURL) {
                // Keep for users currently following it until they go back to Main (§2.6)
                if entry.info.name.lowercased() == activeFollowed {
                    continue
                }
                let withdrawnURL = URL(fileURLWithPath: entry.fileURL.path + ".withdrawn")
                try? fm.removeItem(at: withdrawnURL)
                try? fm.moveItem(at: entry.fileURL, to: withdrawnURL)
            }
        }
    }

    nonisolated func absorbBetaFiles(in folderURL: URL) {
        guard let files = try? FileManager.default.contentsOfDirectory(atPath: folderURL.path) else { return }
        let betaFiles = files.filter {
            let lower = $0.lowercased()
            return lower.hasPrefix("skunkcrafts_updater_beta") && lower.hasSuffix(".cfg")
        }
        guard !betaFiles.isEmpty else { return }

        // Read production URL from local skunkcrafts_updater.cfg if available (§2.4 Rule 1)
        var productionNormURL: String? = nil
        let mainCfgURL = folderURL.appendingPathComponent("skunkcrafts_updater.cfg")
        if let mainContent = try? String(contentsOf: mainCfgURL, encoding: .utf8) {
            let remote = parseRemoteConfigMetadata(from: mainContent)
            productionNormURL = normalizedDepotURL(module: remote.module, zone: remote.zone)
        }

        let channelsDir = folderURL.appendingPathComponent("skunkcrafts/channels")
        try? FileManager.default.createDirectory(at: channelsDir, withIntermediateDirectories: true)
        let channelCfgURL = folderURL.appendingPathComponent("skunkcrafts/channel.cfg")
        var hasActiveCfg = FileManager.default.fileExists(atPath: channelCfgURL.path)

        for file in betaFiles.sorted() {
            let fileURL = folderURL.appendingPathComponent(file)
            guard let content = try? String(contentsOf: fileURL, encoding: .utf8) else { continue }
            var chModule: String? = nil
            var chZone: String = "custom"
            var chName: String? = nil
            var chEnabled: Bool = true

            let lines = content.components(separatedBy: .newlines)
            for line in lines {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty || trimmed.hasPrefix("#") || trimmed.hasPrefix(";") { continue }
                let parts = trimmed.contains("|")
                    ? trimmed.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
                    : trimmed.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
                guard parts.count >= 2 else { continue }
                let k = parts[0].trimmingCharacters(in: .whitespaces).lowercased()
                let v = parts[1].trimmingCharacters(in: .whitespaces)
                if k == "module" || k == "url" || k == "base_url" {
                    chModule = v
                } else if k == "zone" && !v.isEmpty {
                    chZone = v
                } else if k == "channel" {
                    chName = v
                } else if k == "enabled" {
                    chEnabled = (v.lowercased() == "true" || v == "1")
                }
            }

            guard let mod = chModule, !mod.isEmpty else {
                try? FileManager.default.removeItem(at: fileURL)
                continue
            }

            let newNormURL = normalizedDepotURL(module: mod, zone: chZone)

            // §2.4 Rule 1: A file pointing at production depot adds nothing.
            if let prodURL = productionNormURL, let newURL = newNormURL, newURL == prodURL {
                try? FileManager.default.removeItem(at: fileURL)
                continue
            }

            let baseWithoutPrefix = String(file.dropFirst("skunkcrafts_updater_beta".count))
            var stem = String(baseWithoutPrefix.dropLast(".cfg".count))
            if stem.hasPrefix("_") { stem.removeFirst() }
            let defaultName = stem.isEmpty ? "beta" : stem
            let hasExplicitChannelName = (chName != nil && !chName!.trimmingCharacters(in: .whitespaces).isEmpty)
            let effectiveName = hasExplicitChannelName ? chName!.trimmingCharacters(in: .whitespaces) : defaultName

            let stored = loadStoredChannels(in: folderURL)

            // §2.4 Rule 2 & 4.2.10: Existing channel already following the same depot URL
            if let newURL = newNormURL,
               let existingSameURL = stored.active.first(where: { normalizedDepotURL(module: $0.info.module, zone: $0.info.zone) == newURL }) {
                if hasExplicitChannelName && existingSameURL.info.name != effectiveName {
                    let targetURL = channelsDir.appendingPathComponent("\(safeChannelFileStem(effectiveName)).cfg")
                    let updated = SkunkCraftsChannelInfo(
                        name: effectiveName,
                        module: existingSameURL.info.module.isEmpty ? mod : existingSameURL.info.module,
                        zone: existingSameURL.info.zone.isEmpty ? chZone : existingSameURL.info.zone,
                        isPublic: existingSameURL.info.isPublic
                    )
                    writeStoredChannel(updated, to: targetURL)
                    if existingSameURL.fileURL != targetURL {
                        try? FileManager.default.removeItem(at: existingSameURL.fileURL)
                    }
                    if let currentActive = activeChannelNameFromDisk(in: folderURL),
                       currentActive.lowercased() == existingSameURL.info.name.lowercased() {
                        setChannel(effectiveName, in: folderURL)
                    }
                }
                // Never modify active channel choice for an existing channel (client 4.2.10)
                try? FileManager.default.removeItem(at: fileURL)
                continue
            }

            // §2.4 Rule 3 & 4.2.10: Existing channel matching effectiveName or defaultName -> move URL & rename if needed
            if let existingSameName = stored.active.first(where: {
                $0.info.name.lowercased() == effectiveName.lowercased() ||
                $0.info.name.lowercased() == defaultName.lowercased()
            }) {
                let targetURL = channelsDir.appendingPathComponent("\(safeChannelFileStem(effectiveName)).cfg")
                let updated = SkunkCraftsChannelInfo(
                    name: effectiveName,
                    module: mod,
                    zone: chZone,
                    isPublic: existingSameName.info.isPublic
                )
                writeStoredChannel(updated, to: targetURL)
                if existingSameName.fileURL != targetURL {
                    try? FileManager.default.removeItem(at: existingSameName.fileURL)
                }
                if let currentActive = activeChannelNameFromDisk(in: folderURL),
                   currentActive.lowercased() == existingSameName.info.name.lowercased(),
                   existingSameName.info.name != effectiveName {
                    setChannel(effectiveName, in: folderURL)
                }
                // Never override user's current channel choice (client 4.2.10)
                try? FileManager.default.removeItem(at: fileURL)
                continue
            }

            // §2.4 Rule 4 & 4.2.10: Brand-new channel
            let targetChannelURL = channelsDir.appendingPathComponent("\(safeChannelFileStem(effectiveName)).cfg")
            let newInfo = SkunkCraftsChannelInfo(name: effectiveName, module: mod, zone: chZone, isPublic: false)
            writeStoredChannel(newInfo, to: targetChannelURL)

            if !hasActiveCfg && chEnabled {
                let act = "channel|\(effectiveName)\n"
                try? act.write(to: channelCfgURL, atomically: true, encoding: .utf8)
                hasActiveCfg = true
            }

            try? FileManager.default.removeItem(at: fileURL)
        }
    }

    nonisolated func resolveChannel(channelName: String, in folderURL: URL) -> (module: String?, zone: String?)? {
        if channelName.lowercased() == "stable" { return nil }
        let stored = loadStoredChannels(in: folderURL)
        if let match = stored.active.first(where: { $0.info.name.lowercased() == channelName.lowercased() }) {
            return (match.info.module.isEmpty ? nil : match.info.module, match.info.zone)
        }
        return nil
    }

    // MARK: - Packs (Part 5)

    nonisolated func parsePackMembers(_ content: String) -> [SkunkCraftsPackMember] {
        var members: [SkunkCraftsPackMember] = []
        let entries = content.components(separatedBy: ";")
        for entry in entries {
            let trimmed = entry.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            let parts = trimmed.components(separatedBy: "=")
            guard parts.count >= 3 else { continue }
            let memberId = parts[0].trimmingCharacters(in: .whitespaces)
            let defaultFolder = parts[1].trimmingCharacters(in: .whitespaces)
            let depotURL = parts[2].trimmingCharacters(in: .whitespaces)

            guard !memberId.isEmpty, !defaultFolder.isEmpty, !depotURL.isEmpty else { continue }
            guard isPackPathAllowed(defaultFolder) else { continue }

            members.append(SkunkCraftsPackMember(
                memberId: memberId,
                defaultFolder: defaultFolder,
                depotURL: depotURL
            ))
        }
        return members
    }

    nonisolated func isPackPathAllowed(_ relPath: String) -> Bool {
        let trimmed = relPath.trimmingCharacters(in: .whitespaces)
        guard !trimmed.hasPrefix("/"), !trimmed.hasPrefix("\\") else {
            return false
        }
        var norm = trimmed.replacingOccurrences(of: "\\", with: "/")
        while norm.hasSuffix("/") { norm.removeLast() }
        guard !norm.isEmpty, !norm.contains(".."), !norm.contains(":"), norm.contains("/") else {
            return false
        }
        let lower = norm.lowercased()
        let forbidden = [
            "resources/default", "resources/bitmaps", "resources/dlls", "resources/sounds",
            "resources/cif", "resources/fonts", "resources/shaders", "resources/skins",
            "global scenery", "output", "custom data"
        ]
        for forb in forbidden {
            if lower == forb || lower.hasPrefix(forb + "/") {
                return false
            }
        }
        return true
    }

    nonisolated func createPackMemberFolder(
        in xplaneRoot: URL,
        decl: SkunkCraftsPackMember,
        packId: String,
        packName: String?
    ) throws -> URL {
        guard isPackPathAllowed(decl.defaultFolder) else {
            throw AppError.invalidConfig("Disallowed pack path: \(decl.defaultFolder)")
        }
        let folderURL = xplaneRoot.appendingPathComponent(decl.defaultFolder)
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        let cfgURL = folderURL.appendingPathComponent("skunkcrafts_updater.cfg")
        var content = "# created by SkunkCrafts Updater for pack member; the first update fills the folder\n"
        content += "name|\(decl.memberId)\n"
        content += "module|\(decl.depotURL)\n"
        content += "version|none\n"
        content += "zone|custom\n"
        content += "disabled|false\n"
        content += "pack|\(packId)\n"
        content += "member|\(decl.memberId)\n"
        if let pName = packName, !pName.isEmpty, pName != packId {
            content += "pack_name|\(pName)\n"
        }
        try content.write(to: cfgURL, atomically: true, encoding: .utf8)
        return folderURL
    }

    // MARK: - CRC Cache (skunkcrafts/crc_cache.txt)

    nonisolated func loadCRCCache(for addonFolder: URL) -> [String: SkunkCraftsCRCCacheEntry] {
        let cacheFileURL = addonFolder.appendingPathComponent("skunkcrafts/crc_cache.txt")
        guard let content = try? String(contentsOf: cacheFileURL, encoding: .utf8) else {
            return [:]
        }
        var cache: [String: SkunkCraftsCRCCacheEntry] = [:]
        let lines = content.components(separatedBy: .newlines)
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }
            let parts = trimmed.components(separatedBy: "|")
            guard parts.count >= 4 else { continue }
            let relPath = parts[0]
            guard let size = Int64(parts[1]),
                  let mtime = Int64(parts[2]),
                  let crc = UInt32(parts[3]) else { continue }
            cache[relPath] = SkunkCraftsCRCCacheEntry(size: size, mtime: mtime, crc: crc)
        }
        return cache
    }

    nonisolated func saveCRCCache(_ cache: [String: SkunkCraftsCRCCacheEntry], for addonFolder: URL) {
        let skunkDir = addonFolder.appendingPathComponent("skunkcrafts")
        try? FileManager.default.createDirectory(at: skunkDir, withIntermediateDirectories: true)
        let cacheFileURL = skunkDir.appendingPathComponent("crc_cache.txt")
        var content = ""
        for (relPath, entry) in cache {
            content += "\(relPath)|\(entry.size)|\(entry.mtime)|\(entry.crc)\n"
        }
        try? content.write(to: cacheFileURL, atomically: true, encoding: .utf8)
    }

    // MARK: - In-Place Local Configuration Updating

    nonisolated func updateLocalConfigFile(
        at url: URL,
        remoteName: String?,
        remoteVersion: String?,
        remoteModule: String?,
        remoteZone: String?,
        mainName: String?,
        packKeys: [String: String] = [:],
        isStable: Bool,
        clearMainName: Bool = false,
        changelogPath: String? = nil,
        readmePath: String? = nil
    ) throws {
        var updates: [String: String] = [:]
        if let remoteName, !remoteName.isEmpty { updates["name"] = remoteName }
        if let remoteVersion, !remoteVersion.isEmpty { updates["version"] = remoteVersion }
        if isStable {
            if let remoteModule, !remoteModule.isEmpty { updates["module"] = remoteModule }
            if let remoteZone, !remoteZone.isEmpty { updates["zone"] = remoteZone }
        }
        if let mainName, !mainName.isEmpty, mainName.lowercased() != "stable" {
            updates["main_name"] = mainName
        }
        if let changelogPath, !changelogPath.isEmpty {
            updates["changelog"] = changelogPath
        }
        if let readmePath, !readmePath.isEmpty {
            updates["readme"] = readmePath
        }
        for (k, v) in packKeys {
            updates[k] = v
        }

        let keysToRemove: Set<String> = (clearMainName && updates["main_name"] == nil) ? ["main_name"] : []

        guard let existingContent = try? String(contentsOf: url, encoding: .utf8) else {
            var newContent = ""
            for (k, v) in updates {
                newContent += "\(k)|\(v)\n"
            }
            try newContent.write(to: url, atomically: true, encoding: .utf8)
            return
        }

        let lines = existingContent.components(separatedBy: .newlines)
        var updatedLines: [String] = []
        var appliedKeys = Set<String>()

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") || trimmed.hasPrefix(";") {
                updatedLines.append(line)
                continue
            }
            let parts = trimmed.contains("|")
                ? trimmed.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
                : trimmed.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            if parts.count >= 2 {
                let key = parts[0].trimmingCharacters(in: .whitespaces).lowercased()
                if keysToRemove.contains(key) {
                    continue
                }
                if let newVal = updates[key] {
                    updatedLines.append("\(key)|\(newVal)")
                    appliedKeys.insert(key)
                    continue
                }
            }
            updatedLines.append(line)
        }

        for (key, val) in updates {
            if !appliedKeys.contains(key) {
                updatedLines.append("\(key)|\(val)")
            }
        }

        let newContent = updatedLines.joined(separator: "\n")
        try newContent.write(to: url, atomically: true, encoding: .utf8)
    }

    // MARK: - Config Detection & Parsing

    nonisolated func findConfig(in folderURL: URL, preferBeta: Bool = false) -> URL? {
        // Migrate early 4.0-beta layout if present
        let legacyBeta4URL = folderURL.appendingPathComponent("skunkcrafts/updater.cfg")
        let standardURL = folderURL.appendingPathComponent("skunkcrafts_updater.cfg")
        if FileManager.default.fileExists(atPath: legacyBeta4URL.path) {
            if !FileManager.default.fileExists(atPath: standardURL.path) {
                try? FileManager.default.moveItem(at: legacyBeta4URL, to: standardURL)
            } else {
                try? FileManager.default.removeItem(at: legacyBeta4URL)
            }
        }
        let legacyIgnoreURL = folderURL.appendingPathComponent("skunkcrafts/ignore.txt")
        let standardIgnoreURL = folderURL.appendingPathComponent("skunkcrafts_updater_ignore.txt")
        if FileManager.default.fileExists(atPath: legacyIgnoreURL.path) {
            if FileManager.default.fileExists(atPath: standardIgnoreURL.path) {
                if let oldIgnore = try? String(contentsOf: legacyIgnoreURL, encoding: .utf8),
                   let fileHandle = try? FileHandle(forWritingTo: standardIgnoreURL) {
                    fileHandle.seekToEndOfFile()
                    if let data = ("\n" + oldIgnore).data(using: .utf8) {
                        fileHandle.write(data)
                    }
                    try? fileHandle.close()
                }
            } else {
                try? FileManager.default.moveItem(at: legacyIgnoreURL, to: standardIgnoreURL)
            }
            try? FileManager.default.removeItem(at: legacyIgnoreURL)
        }

        if preferBeta {
            let betaURL = folderURL.appendingPathComponent("skunkcrafts_updater_beta.cfg")
            if FileManager.default.fileExists(atPath: betaURL.path) {
                return betaURL
            }
        }
        let skunkcraftsFiles = [
            "skunkcrafts_updater.cfg",
            "skunkcrafts_updater_beta.cfg",
            "skunkcrafts_updater.json",
            "skunkcrafts_updater_config.txt"
        ]
        for name in skunkcraftsFiles {
            let url = folderURL.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: url.path) {
                return url
            }
        }
        return nil
    }

    nonisolated func parseConfig(at url: URL, defaultName: String, overrideChannel: String? = nil) -> SkunkCraftsConfig? {
        guard let content = try? String(contentsOf: url, encoding: .utf8) else {
            return nil
        }

        var name = defaultName
        var version: String? = nil
        var remoteURL: String? = nil
        var baseURL: String? = nil
        var zone: String? = nil
        var protocolLevel: Int = 1
        var manifestFileName: String? = nil
        var activeChannel: String = "stable"
        var changelogPath: String? = nil
        var readmePath: String? = nil
        var isDisabled: Bool = false
        var isLocked: Bool = false
        var liveriesEnabled: Bool = true
        var mainName: String? = nil
        var packId: String? = nil
        var memberId: String? = nil
        var packName: String? = nil
        var packMembers: [SkunkCraftsPackMember] = []

        var localChannelNames: [String: String] = [:]
        var localChannelModules: [String: String] = [:]
        var localChannelZones: [String: String] = [:]
        var localChannelPublic: [String: Bool] = [:]

        let lines = content.components(separatedBy: .newlines)
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") || trimmed.hasPrefix(";") { continue }

            let parts: [String]
            if trimmed.contains("|") {
                parts = trimmed.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            } else if trimmed.contains("=") {
                parts = trimmed.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            } else {
                continue
            }

            guard parts.count >= 2 else { continue }
            let rawKey = parts[0].trimmingCharacters(in: .whitespaces)
            let key = rawKey.lowercased()
            let val = parts[1].trimmingCharacters(in: .whitespaces)

            if key == "name" {
                name = val
            } else if key == "version" || key == "build" {
                version = val
            } else if key == "url" || key == "manifest_url" || key == "base_url" || key == "module" {
                if key == "base_url" || key == "module" { baseURL = val; remoteURL = val }
                else { remoteURL = val }
            } else if key == "zone" {
                zone = val
            } else if key == "protocol" {
                if let proto = Int(val), proto >= 1 {
                    protocolLevel = proto
                }
            } else if key == "manifest" {
                manifestFileName = val
            } else if key == "channel" {
                activeChannel = val.lowercased() == "stable" ? "stable" : val
            } else if key == "changelog" {
                changelogPath = val
            } else if key == "readme" {
                readmePath = val
            } else if key == "disabled" {
                isDisabled = (val.lowercased() == "true" || val == "1")
            } else if key == "locked" {
                isLocked = (val.lowercased() == "true" || val == "1")
            } else if key == "liveries" {
                liveriesEnabled = (val.lowercased() != "false" && val != "0")
            } else if key == "main_name" {
                if !val.isEmpty && val.lowercased() != "stable" {
                    mainName = val
                }
            } else if key == "pack" {
                packId = val
            } else if key == "member" {
                memberId = val
            } else if key == "pack_name" {
                packName = val
            } else if key == "pack_members" {
                packMembers = parsePackMembers(val)
            } else if key.hasPrefix("channel.") {
                let rawSub = String(rawKey.dropFirst("channel.".count)).trimmingCharacters(in: .whitespaces)
                let lowerSub = rawSub.lowercased()
                if lowerSub.hasSuffix(".module") || lowerSub.hasSuffix(".url") {
                    let suffixLen = lowerSub.hasSuffix(".module") ? ".module".count : ".url".count
                    let chName = String(rawSub.dropLast(suffixLen)).trimmingCharacters(in: .whitespaces)
                    let chLower = chName.lowercased()
                    if !chName.isEmpty && chLower != "main" && chLower != "stable" {
                        localChannelNames[chLower] = localChannelNames[chLower] ?? chName
                        localChannelModules[chLower] = val
                        localChannelPublic[chLower] = localChannelPublic[chLower] ?? false
                    }
                } else if lowerSub.hasSuffix(".zone") {
                    let chName = String(rawSub.dropLast(".zone".count)).trimmingCharacters(in: .whitespaces)
                    let chLower = chName.lowercased()
                    if !chName.isEmpty && chLower != "main" && chLower != "stable" {
                        localChannelNames[chLower] = localChannelNames[chLower] ?? chName
                        localChannelZones[chLower] = val
                    }
                } else if !rawSub.isEmpty && lowerSub != "main" && lowerSub != "stable" {
                    // 4.2.0 public channel declaration: channel.<name>|<URL>
                    localChannelNames[lowerSub] = rawSub
                    localChannelModules[lowerSub] = val
                    localChannelPublic[lowerSub] = true
                }
            }
        }

        // Folder where config is located
        let folderURL = url.deletingLastPathComponent()

        // Absorb any legacy or tester beta files at the root into skunkcrafts/channels/
        absorbBetaFiles(in: folderURL)

        let stored = loadStoredChannels(in: folderURL)
        var channelsByLower: [String: SkunkCraftsChannelInfo] = [:]

        // Local cfg channel declarations (filtered against removed channels)
        for (lower, displayName) in localChannelNames {
            let mod = localChannelModules[lower] ?? ""
            let z = localChannelZones[lower] ?? "custom"
            let normURL = normalizedDepotURL(module: mod, zone: z)
            let isRemoved = stored.removed.contains { entry in
                entry.info.name.lowercased() == lower ||
                (normURL != nil && normalizedDepotURL(module: entry.info.module, zone: entry.info.zone) == normURL)
            }
            if isRemoved { continue }

            channelsByLower[lower] = SkunkCraftsChannelInfo(
                name: displayName,
                module: mod,
                zone: z,
                isPublic: localChannelPublic[lower] ?? false
            )
        }

        // Stored skunkcrafts/channels/*.cfg entries
        for entry in stored.active {
            let lower = entry.info.name.lowercased()
            channelsByLower[lower] = entry.info
        }

        // Check for legacy beta files at the root (fallback if any remain)
        let betaCfgURL = folderURL.appendingPathComponent("skunkcrafts_updater_beta.cfg")
        if FileManager.default.fileExists(atPath: betaCfgURL.path) {
            var betaMod = channelsByLower["beta"]?.module ?? ""
            if betaMod.isEmpty, let betaContent = try? String(contentsOf: betaCfgURL, encoding: .utf8) {
                for bLine in betaContent.components(separatedBy: .newlines) {
                    let bParts = bLine.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
                    if bParts.count >= 2 {
                        let k = bParts[0].trimmingCharacters(in: .whitespaces).lowercased()
                        let v = bParts[1].trimmingCharacters(in: .whitespaces)
                        if k == "url" || k == "module" || k == "base_url" {
                            betaMod = v
                        }
                    }
                }
            }
            if channelsByLower["beta"] == nil {
                channelsByLower["beta"] = SkunkCraftsChannelInfo(name: "beta", module: betaMod, zone: "custom", isPublic: false)
            } else if !betaMod.isEmpty && channelsByLower["beta"]?.module.isEmpty == true {
                channelsByLower["beta"]?.module = betaMod
            }
        }

        // Check skunkcrafts/channel.cfg for active channel override
        if let diskActive = activeChannelNameFromDisk(in: folderURL) {
            activeChannel = diskActive.lowercased() == "stable" ? "stable" : diskActive
        }

        if let override = overrideChannel?.trimmingCharacters(in: .whitespaces), !override.isEmpty {
            activeChannel = override.lowercased() == "stable" ? "stable" : override
        }

        let activeLower = activeChannel.lowercased()
        if activeLower == "stable" {
            activeChannel = "stable"
        } else if let matched = channelsByLower[activeLower] {
            activeChannel = matched.name
        }

        var availableSet: [String: String] = ["stable": "stable"]
        for (lower, info) in channelsByLower {
            availableSet[lower] = info.name
        }
        if activeLower != "stable" && availableSet[activeLower] == nil {
            availableSet[activeLower] = activeChannel
        }

        // 4.2.11: main_name cannot be "stable" nor match one of the user's channels (§2.7)
        if let mn = mainName {
            let mnLower = mn.lowercased()
            if mnLower == "stable" || availableSet[mnLower] != nil {
                mainName = nil
            }
        }

        let isBeta = url.lastPathComponent.lowercased().contains("beta") || activeLower.contains("beta")

        // If non-stable active channel is selected and has custom module/zone, override
        if activeLower != "stable" {
            if let ch = channelsByLower[activeLower] {
                if !ch.module.isEmpty {
                    remoteURL = ch.module
                    baseURL = ch.module
                }
                if !ch.zone.isEmpty {
                    zone = ch.zone
                }
            } else if let ch = resolveChannel(channelName: activeChannel, in: folderURL) {
                if let m = ch.module {
                    remoteURL = m
                    baseURL = m
                }
                if let z = ch.zone {
                    zone = z
                }
            }
        }

        let resolvedBase = resolveBaseURL(module: baseURL ?? remoteURL, zone: zone)

        let sortedChannels = availableSet.values.sorted { a, b in
            if a.lowercased() == "stable" { return true }
            if b.lowercased() == "stable" { return false }
            return a.localizedCaseInsensitiveCompare(b) == .orderedAscending
        }

        let sortedChannelInfos = channelsByLower.values.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }

        return SkunkCraftsConfig(
            name: name,
            version: version,
            remoteManifestURL: remoteURL,
            baseURL: resolvedBase?.absoluteString ?? baseURL ?? remoteURL,
            configFileName: url.lastPathComponent,
            isBetaEnabled: isBeta,
            protocolLevel: protocolLevel,
            zone: zone,
            manifestFileName: manifestFileName,
            activeChannel: activeChannel,
            availableChannels: sortedChannels,
            channels: sortedChannelInfos,
            changelogPath: changelogPath,
            readmePath: readmePath,
            isDisabled: isDisabled,
            isLocked: isLocked,
            liveriesEnabled: liveriesEnabled,
            mainName: mainName,
            packId: packId,
            memberId: memberId,
            packName: packName,
            packMembers: packMembers
        )
    }

    // MARK: - Ignore & Blacklist Parsing

    nonisolated func parseIgnoreFile(in folderURL: URL) -> Set<String> {
        let ignoreFileURL = folderURL.appendingPathComponent("skunkcrafts_updater_ignore.txt")
        guard let content = try? String(contentsOf: ignoreFileURL, encoding: .utf8) else {
            return []
        }
        return parseBlacklist(content: content)
    }

    nonisolated func parseBlacklist(content: String) -> Set<String> {
        var paths = Set<String>()
        let lines = content.components(separatedBy: .newlines)
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") || trimmed.hasPrefix(";") { continue }
            var normalized = trimmed.replacingOccurrences(of: "\\", with: "/")
            while normalized.hasPrefix("/") {
                normalized.removeFirst()
            }
            while normalized.hasSuffix("/") {
                normalized.removeLast()
            }
            if !normalized.isEmpty {
                paths.insert(normalized)
            }
        }
        return paths
    }

    nonisolated func isIgnored(relativePath: String, ignoredSet: Set<String>) -> Bool {
        let normalizedPath = relativePath.replacingOccurrences(of: "\\", with: "/")
        for ignoreEntry in ignoredSet {
            if normalizedPath == ignoreEntry || normalizedPath.hasPrefix(ignoreEntry + "/") {
                return true
            }
            if ignoreEntry.hasPrefix("*") {
                let suffix = ignoreEntry.dropFirst()
                if normalizedPath.hasSuffix(suffix) {
                    return true
                }
            }
        }
        return false
    }

    // MARK: - Manifest & Whitelist Parsing

    nonisolated func parseWhitelist(content: String) -> [SkunkCraftsFileItem] {
        var items: [SkunkCraftsFileItem] = []
        let metadataKeys: Set<String> = [
            "name", "version", "build", "url", "manifest_url", "base_url", "module",
            "disabled", "locked", "zone", "liveries", "protocol", "manifest", "channel",
            "changelog", "readme", "pack", "pack_name", "pack_members", "member"
        ]
        let lines = content.components(separatedBy: .newlines)
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") || trimmed.hasPrefix(";") { continue }

            let parts: [String]
            if trimmed.contains("|") {
                parts = trimmed.components(separatedBy: "|")
            } else if trimmed.contains(":") {
                parts = trimmed.components(separatedBy: ":")
            } else {
                parts = [trimmed]
            }

            guard !parts.isEmpty else { continue }
            let firstPart = parts[0].trimmingCharacters(in: .whitespaces)
            let lowerFirst = firstPart.lowercased()
            if metadataKeys.contains(lowerFirst) || lowerFirst.hasPrefix("channel.") {
                continue
            }

            var rawPath = firstPart.replacingOccurrences(of: "\\", with: "/")
            while rawPath.hasPrefix("/") {
                rawPath.removeFirst()
            }
            guard !rawPath.isEmpty else { continue }

            // Security check: reject path traversal and protected skunkcrafts internal directory
            if rawPath.contains("..") || rawPath.contains(":") || rawPath.lowercased().hasPrefix("skunkcrafts/") {
                continue
            }

            var expectedCRC: String? = nil
            var expectedSize: Int64? = nil

            if parts.count >= 2 {
                let secondPart = parts[1].trimmingCharacters(in: .whitespaces)
                if !secondPart.isEmpty {
                    expectedCRC = secondPart
                }
            }
            if parts.count >= 3 {
                let thirdPart = parts[2].trimmingCharacters(in: .whitespaces)
                expectedSize = Int64(thirdPart)
            }

            items.append(SkunkCraftsFileItem(relativePath: rawPath, expectedCRC: expectedCRC, expectedSize: expectedSize))
        }
        return items
    }

    nonisolated func parseManifest(content: String) -> [SkunkCraftsFileItem] {
        var items: [SkunkCraftsFileItem] = []
        let metadataKeys: Set<String> = [
            "name", "version", "build", "url", "manifest_url", "base_url", "module",
            "disabled", "locked", "zone", "liveries", "protocol", "manifest", "channel",
            "changelog", "readme", "pack", "pack_name", "pack_members", "member"
        ]
        let lines = content.components(separatedBy: .newlines)
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") || trimmed.hasPrefix(";") { continue }

            let parts: [String]
            if trimmed.contains("|") {
                parts = trimmed.components(separatedBy: "|")
            } else if trimmed.contains(":") {
                parts = trimmed.components(separatedBy: ":")
            } else {
                continue
            }

            guard parts.count >= 2 else { continue }
            let firstPart = parts[0].trimmingCharacters(in: .whitespaces)
            let lowerFirst = firstPart.lowercased()
            if metadataKeys.contains(lowerFirst) || lowerFirst.hasPrefix("channel.") {
                continue
            }

            if firstPart.hasPrefix("/") || firstPart.hasPrefix("\\") {
                continue
            }

            let rawPath = firstPart.replacingOccurrences(of: "\\", with: "/")
            guard !rawPath.isEmpty else { continue }

            // Security check: reject directory traversal and paths in internal skunkcrafts/ folder
            if rawPath.contains("..") || rawPath.contains(":") || rawPath.lowercased().hasPrefix("skunkcrafts/") {
                continue
            }

            var expectedCRC: String? = nil
            var expectedSize: Int64? = nil

            let secondPart = parts[1].trimmingCharacters(in: .whitespaces)
            if !secondPart.isEmpty && secondPart != "-1" {
                expectedCRC = secondPart
            }

            if parts.count >= 3 {
                let thirdPart = parts[2].trimmingCharacters(in: .whitespaces)
                if let size = Int64(thirdPart), size >= 0 {
                    expectedSize = size
                }
            }

            items.append(SkunkCraftsFileItem(relativePath: rawPath, expectedCRC: expectedCRC, expectedSize: expectedSize))
        }
        return items
    }

    nonisolated func parseSizesList(content: String) -> [String: Int64] {
        var sizes: [String: Int64] = [:]
        let lines = content.components(separatedBy: .newlines)
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") || trimmed.hasPrefix(";") { continue }
            let parts = trimmed.contains("|") ? trimmed.components(separatedBy: "|") : trimmed.components(separatedBy: ":")
            guard parts.count >= 2 else { continue }
            var rawPath = parts[0].trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "\\", with: "/")
            while rawPath.hasPrefix("/") {
                rawPath.removeFirst()
            }
            guard !rawPath.isEmpty, let size = Int64(parts[1].trimmingCharacters(in: .whitespaces)), size >= 0 else {
                continue
            }
            sizes[rawPath] = size
        }
        return sizes
    }

    // MARK: - Remote Data Fetching & CRC Verification

    private func executeFetchText(_ url: URL) async throws -> String {
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        request.setValue("no-cache", forHTTPHeaderField: "Pragma")
        URLCache.shared.removeCachedResponse(for: request)

        let (data, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        guard (200...299).contains(httpResponse.statusCode) else {
            if httpResponse.statusCode == 404 {
                throw URLError(.fileDoesNotExist)
            }
            throw URLError(.badServerResponse)
        }
        guard let content = String(data: data, encoding: .utf8) else {
            throw URLError(.cannotDecodeContentData)
        }
        let trimmed = content.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines).lowercased()
        if trimmed.hasPrefix("<!doctype") || trimmed.hasPrefix("<html") {
            throw URLError(.cannotParseResponse)
        }
        return content
    }

    private func fetchTextContent(
        from url: URL,
        queryParam: (key: String, value: String)? = nil
    ) async throws -> String {
        var targetURL = url
        if let (k, v) = queryParam {
            if var components = URLComponents(url: url, resolvingAgainstBaseURL: true) {
                var queryItems = components.queryItems ?? []
                queryItems.append(URLQueryItem(name: k, value: v))
                components.queryItems = queryItems
                if let u = components.url {
                    targetURL = u
                }
            }
        }

        do {
            return try await executeFetchText(targetURL)
        } catch {
            if queryParam != nil {
                return try await executeFetchText(url)
            }
            throw error
        }
    }

    nonisolated func parseCRC32(_ string: String) -> UInt32? {
        let trimmed = string.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }

        // 1. Explicit hex with 0x / 0X prefix
        if trimmed.hasPrefix("0x") || trimmed.hasPrefix("0X") {
            let hexStr = String(trimmed.dropFirst(2))
            return UInt32(hexStr, radix: 16)
        }

        // 2. Unsigned decimal
        if let dec = UInt32(trimmed) {
            return dec
        }

        // 3. Signed decimal (from signed 32-bit CRC generators e.g. Python 2)
        if let signed = Int32(trimmed) {
            return UInt32(bitPattern: signed)
        }

        // 4. Hex without 0x prefix (e.g. "ABCD1234", "a1b2c3d4")
        if let hex = UInt32(trimmed, radix: 16) {
            return hex
        }

        return nil
    }

    nonisolated func calculateCRC32UInt32(for url: URL) -> UInt32? {
        guard let fileHandle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? fileHandle.close() }
        var crc: uLong = zlib.crc32(0, nil, 0)
        let bufferSize = 65536
        while true {
            let chunk = fileHandle.readData(ofLength: bufferSize)
            if chunk.isEmpty { break }
            chunk.withUnsafeBytes { ptr in
                if let base = ptr.baseAddress {
                    crc = zlib.crc32(crc, base.assumingMemoryBound(to: Bytef.self), uInt(chunk.count))
                }
            }
        }
        return UInt32(crc)
    }

    private func resolveInitialDepotURL(for config: SkunkCraftsConfig, in folderURL: URL) -> URL? {
        var effectiveBaseURLString = config.baseURL ?? config.remoteManifestURL
        var effectiveZone = config.zone

        if config.activeChannel.lowercased() != "stable" {
            if let ch = resolveChannel(channelName: config.activeChannel, in: folderURL) {
                if let m = ch.module { effectiveBaseURLString = m }
                if let z = ch.zone { effectiveZone = z }
            } else if let ch = config.channels.first(where: { $0.name.lowercased() == config.activeChannel.lowercased() }) {
                if !ch.module.isEmpty { effectiveBaseURLString = ch.module }
                if !ch.zone.isEmpty { effectiveZone = ch.zone }
            }
        }

        return resolveBaseURL(module: effectiveBaseURLString, zone: effectiveZone)
    }

    private func productionNormalizedURL(in folderURL: URL, fallbackURL: URL?, isProductionDepot: Bool) -> String? {
        let localCfgURL = folderURL.appendingPathComponent("skunkcrafts_updater.cfg")
        if let localContent = try? String(contentsOf: localCfgURL, encoding: .utf8) {
            let localMeta = parseRemoteConfigMetadata(from: localContent)
            if let norm = normalizedDepotURL(module: localMeta.module, zone: localMeta.zone) {
                return norm
            }
        }
        if isProductionDepot {
            return fallbackURL?.absoluteString.lowercased()
        }
        return nil
    }

    private func fetchRemoteConfigWith404Fallback(
        baseURL: URL,
        config: SkunkCraftsConfig,
        logHandler: @Sendable @escaping @MainActor (String) -> Void
    ) async throws -> (content: String, effectiveBaseURL: URL, usedFallbackChannel: String?) {
        let remoteConfigURL = baseURL.appendingPathComponent("skunkcrafts_updater.cfg")
        let timestamp = "\(Int(Date().timeIntervalSince1970))"

        do {
            let content = try await fetchTextContent(from: remoteConfigURL, queryParam: ("t", timestamp))
            return (content, baseURL, nil)
        } catch let error as URLError where error.code == .fileDoesNotExist {
            // Client 4.2.3+ fallback: ONLY when on Main ("stable") and main depot returned HTTP 404
            guard config.activeChannel.lowercased() == "stable" else {
                throw error
            }
            for publicChannel in config.publicChannels {
                guard let fallbackURL = resolveBaseURL(module: publicChannel.module, zone: publicChannel.zone) else {
                    continue
                }
                await logHandler("[SkunkCrafts] Main depot has no release yet (HTTP 404); checking public channel '\(publicChannel.name)'")
                let fallbackContent = try await fetchTextContent(
                    from: fallbackURL.appendingPathComponent("skunkcrafts_updater.cfg"),
                    queryParam: ("t", timestamp)
                )
                return (fallbackContent, fallbackURL, publicChannel.name)
            }
            throw error
        }
    }

    private func fetchManifestItems(
        from baseURL: URL,
        protocolLevel: Int,
        manifestName: String?,
        versionQuery: (key: String, value: String)?,
        includeSizes: Bool,
        logHandler: (@Sendable @MainActor (String) -> Void)? = nil
    ) async -> [SkunkCraftsFileItem] {
        var manifestItems: [SkunkCraftsFileItem] = []

        if protocolLevel >= 2 {
            let name = manifestName ?? "skunkcrafts_updater_manifest.txt"
            let manifestURL = baseURL.appendingPathComponent(name)
            if let manifestText = try? await fetchTextContent(from: manifestURL, queryParam: versionQuery) {
                manifestItems = parseManifest(content: manifestText)
                if let logHandler {
                    await logHandler("[SkunkCrafts] Fetched \(name) (\(manifestItems.count) entries, protocol 2)")
                }
            }
        } else {
            let whitelistURL = baseURL.appendingPathComponent("skunkcrafts_updater_whitelist.txt")
            if let whitelistText = try? await fetchTextContent(from: whitelistURL, queryParam: versionQuery) {
                manifestItems = parseWhitelist(content: whitelistText)
                if let logHandler {
                    await logHandler("[SkunkCrafts] Fetched skunkcrafts_updater_whitelist.txt (\(manifestItems.count) entries, protocol 1)")
                }
            }
            if includeSizes {
                let sizesURL = baseURL.appendingPathComponent("skunkcrafts_updater_sizeslist.txt")
                if let sizesText = try? await fetchTextContent(from: sizesURL, queryParam: versionQuery) {
                    let sizes = parseSizesList(content: sizesText)
                    manifestItems = manifestItems.map { item in
                        if let s = sizes[item.relativePath] {
                            return SkunkCraftsFileItem(relativePath: item.relativePath, expectedCRC: item.expectedCRC, expectedSize: s)
                        }
                        return item
                    }
                    if let logHandler {
                        await logHandler("[SkunkCrafts] Applied auxiliary file sizes (\(sizes.count) entries)")
                    }
                }
            }
        }

        return manifestItems
    }

    func checkAddonStatus(
        folderURL: URL,
        config: SkunkCraftsConfig,
        logHandler: @Sendable @escaping @MainActor (String) -> Void = { _ in }
    ) async throws -> (latestVersion: String?, isUpdateAvailable: Bool, statusMessage: String) {
        guard let initialBaseURL = resolveInitialDepotURL(for: config, in: folderURL) else {
            await logHandler("[SkunkCrafts] No valid remote URL configured for \(config.name)")
            throw URLError(.badURL)
        }

        let isNonMain = config.isBetaEnabled || config.activeChannel.lowercased() != "stable"
        let channelLabel = isNonMain ? " (\(config.activeChannel) Channel)" : ""
        await logHandler("[SkunkCrafts] Checking \(config.name)\(channelLabel) from \(initialBaseURL.absoluteString)...")

        var localVersion = config.version
        let standardLocalConfigURL = folderURL.appendingPathComponent("skunkcrafts_updater.cfg")
        if localVersion == nil, let parsed = parseConfig(at: standardLocalConfigURL, defaultName: config.name) {
            localVersion = parsed.version
        }

        // 1. Fetch remote config (with 4.2.3 HTTP 404 fallback to first public channel)
        let (configContent, baseURL, usedFallbackChannel) = try await fetchRemoteConfigWith404Fallback(
            baseURL: initialBaseURL,
            config: config,
            logHandler: logHandler
        )
        let remote = parseRemoteConfigMetadata(from: configContent)

        if remote.isLocked {
            await logHandler("[SkunkCrafts] Remote repository is locked for maintenance.")
            return (remote.version ?? localVersion, false, "Repository locked for maintenance")
        }

        let isProductionDepot = (config.activeChannel.lowercased() == "stable" && usedFallbackChannel == nil)
        let prodNormURL = productionNormalizedURL(in: folderURL, fallbackURL: initialBaseURL, isProductionDepot: isProductionDepot)

        // Sync public channels (§2.6, 4.2.0+) and non-version local cfg metadata (§1.2, §2.7, §5.3)
        syncPublicChannels(remote.publicChannels, in: folderURL, isProductionDepot: isProductionDepot, productionBaseURL: prodNormURL)
        if FileManager.default.fileExists(atPath: standardLocalConfigURL.path) {
            try? updateLocalConfigFile(
                at: standardLocalConfigURL,
                remoteName: remote.name,
                remoteVersion: nil,
                remoteModule: remote.module,
                remoteZone: remote.zone,
                mainName: remote.mainName,
                packKeys: remote.packKeys,
                isStable: isProductionDepot,
                clearMainName: isProductionDepot && remote.mainName == nil,
                changelogPath: remote.changelogPath,
                readmePath: remote.readmePath
            )
        }

        let remoteVersion = remote.version
        let effectiveProtocol = remote.protocolLevel ?? config.protocolLevel
        let effectiveManifestName = remote.manifestFileName ?? config.manifestFileName
        await logHandler("[SkunkCrafts] Remote version: \(remoteVersion ?? "unknown") (protocol \(effectiveProtocol))")

        // 2. Fetch remote manifest/whitelist
        let versionQuery: (key: String, value: String)? = remoteVersion != nil ? ("v", remoteVersion!) : nil
        var manifestItems = await fetchManifestItems(
            from: baseURL,
            protocolLevel: effectiveProtocol,
            manifestName: effectiveManifestName,
            versionQuery: versionQuery,
            includeSizes: true,
            logHandler: logHandler
        )

        // Exclude client files from remote checks
        manifestItems = manifestItems.filter { !isProtectedClientFile($0.relativePath) }

        // 3. Fetch remote blacklist & read local ignore
        var ignoredSet = parseIgnoreFile(in: folderURL)
        var blacklistedPaths: Set<String> = []
        let blacklistURL = baseURL.appendingPathComponent("skunkcrafts_updater_blacklist.txt")
        if let blacklistText = try? await fetchTextContent(from: blacklistURL, queryParam: versionQuery) {
            blacklistedPaths = parseBlacklist(content: blacklistText)
            blacklistedPaths = blacklistedPaths.filter { !isProtectedClientFile($0) }
            ignoredSet.formUnion(blacklistedPaths)
            await logHandler("[SkunkCrafts] Fetched skunkcrafts_updater_blacklist.txt (\(blacklistedPaths.count) entries)")
        }

        // 4. Compare local files against manifest using CRC cache
        var crcCache = loadCRCCache(for: folderURL)
        var modifiedCount = 0
        var count = 0

        for item in manifestItems {
            count += 1
            if count % 50 == 0 {
                await Task.yield()
            }

            if !config.liveriesEnabled && item.relativePath.lowercased().hasPrefix("liveries/") {
                continue
            }

            if isIgnored(relativePath: item.relativePath, ignoredSet: ignoredSet) {
                continue
            }

            let localFileURL: URL
            do {
                localFileURL = try PathSecurity.validateSubpath(relativePath: item.relativePath, within: folderURL)
            } catch {
                await logHandler("[SkunkCrafts] Insecure path rejected in manifest: \(item.relativePath)")
                continue
            }

            guard fileManager.fileExists(atPath: localFileURL.path) else {
                modifiedCount += 1
                continue
            }

            let attrs = try? fileManager.attributesOfItem(atPath: localFileURL.path)
            let fileSize = (attrs?[.size] as? Int64) ?? 0
            let modDate = (attrs?[.modificationDate] as? Date) ?? Date.distantPast
            let mtime = Int64(modDate.timeIntervalSince1970)

            if let expectedCRCStr = item.expectedCRC, let distantCRC = parseCRC32(expectedCRCStr) {
                if distantCRC != 0xFFFFFFFF && distantCRC != 0 {
                    var localCRC: UInt32? = nil
                    if let cached = crcCache[item.relativePath], cached.size == fileSize, cached.mtime == mtime {
                        localCRC = cached.crc
                    } else if let computed = calculateCRC32UInt32(for: localFileURL) {
                        localCRC = computed
                        crcCache[item.relativePath] = SkunkCraftsCRCCacheEntry(size: fileSize, mtime: mtime, crc: computed)
                    }

                    if let localCRC = localCRC {
                        if localCRC != distantCRC {
                            modifiedCount += 1
                        }
                    } else {
                        modifiedCount += 1
                    }
                }
            } else if let expectedSize = item.expectedSize, expectedSize >= 0 {
                if fileSize != expectedSize {
                    modifiedCount += 1
                }
            }
        }

        // 5. Check if any local file is blacklisted
        for blacklisted in blacklistedPaths {
            if isProtectedClientFile(blacklisted) { continue }
            if let localURL = try? PathSecurity.validateSubpath(relativePath: blacklisted, within: folderURL),
               fileManager.fileExists(atPath: localURL.path) {
                modifiedCount += 1
            }
        }

        saveCRCCache(crcCache, for: folderURL)

        let latestVersion = remoteVersion ?? localVersion
        let sameVersion = (localVersion != nil && remoteVersion != nil && localVersion == remoteVersion)

        if modifiedCount == 0 {
            if sameVersion || remoteVersion == nil || localVersion == nil {
                await logHandler("[SkunkCrafts] \(config.name) is up to date.")
                return (latestVersion, false, "Up to date")
            } else {
                await logHandler("[SkunkCrafts] All files match, but version differs (Local: '\(localVersion!)' vs Remote: '\(remoteVersion!)').")
                return (latestVersion, true, "Version mismatch (Local: \(localVersion!), Remote: \(remoteVersion!))")
            }
        } else if sameVersion {
            await logHandler("[SkunkCrafts] \(modifiedCount) file(s) modified/missing on version '\(localVersion!)'. Repair available.")
            return (latestVersion, true, "Repair available (\(modifiedCount) file(s) modified)")
        } else {
            await logHandler("[SkunkCrafts] Update available: \(remoteVersion ?? "new version") (\(modifiedCount) file(s) to update).")
            return (latestVersion, true, "Update available (\(remoteVersion ?? ""))")
        }
    }

    func downloadAndApplyUpdates(
        for addonFolder: URL,
        config: SkunkCraftsConfig,
        logHandler: @Sendable @escaping @MainActor (String) -> Void = { _ in },
        progressHandler: @Sendable @escaping @MainActor (String, Double) -> Void
    ) async throws {
        guard let initialBaseURL = resolveInitialDepotURL(for: config, in: addonFolder) else { return }

        let isNonMain = config.isBetaEnabled || config.activeChannel.lowercased() != "stable"
        let channelLabel = isNonMain ? " (\(config.activeChannel) Channel)" : ""
        await logHandler("[SkunkCrafts] Starting update check for \(config.name)\(channelLabel)...")

        var localVersion = config.version
        let standardLocalConfigURL = addonFolder.appendingPathComponent("skunkcrafts_updater.cfg")
        if localVersion == nil, let parsed = parseConfig(at: standardLocalConfigURL, defaultName: config.name) {
            localVersion = parsed.version
        }

        // 1. Fetch remote config (with 4.2.3 HTTP 404 fallback to first public channel)
        let (configContent, baseURL, usedFallbackChannel) = try await fetchRemoteConfigWith404Fallback(
            baseURL: initialBaseURL,
            config: config,
            logHandler: logHandler
        )
        let remote = parseRemoteConfigMetadata(from: configContent)

        if remote.isLocked {
            await logHandler("[SkunkCrafts] Remote repository is locked for maintenance; skipping download.")
            throw AppError.custom("Repository locked for maintenance")
        }

        let isProductionDepot = (config.activeChannel.lowercased() == "stable" && usedFallbackChannel == nil)
        let prodNormURL = productionNormalizedURL(in: addonFolder, fallbackURL: initialBaseURL, isProductionDepot: isProductionDepot)
        syncPublicChannels(remote.publicChannels, in: addonFolder, isProductionDepot: isProductionDepot, productionBaseURL: prodNormURL)

        let remoteVersion = remote.version
        let effectiveProtocol = remote.protocolLevel ?? config.protocolLevel
        let effectiveManifestName = remote.manifestFileName ?? config.manifestFileName
        let versionQuery: (key: String, value: String)? = remoteVersion != nil ? ("v", remoteVersion!) : nil

        // 2. Fetch remote manifest
        var manifestItems = await fetchManifestItems(
            from: baseURL,
            protocolLevel: effectiveProtocol,
            manifestName: effectiveManifestName,
            versionQuery: versionQuery,
            includeSizes: true
        )

        // Never download or check client files from remote depot
        manifestItems = manifestItems.filter { !isProtectedClientFile($0.relativePath) }

        // 3. Fetch remote blacklist & read local ignore
        var ignoredSet = parseIgnoreFile(in: addonFolder)
        var blacklistedPaths: Set<String> = []
        if let blacklistText = try? await fetchTextContent(from: baseURL.appendingPathComponent("skunkcrafts_updater_blacklist.txt"), queryParam: versionQuery) {
            blacklistedPaths = parseBlacklist(content: blacklistText)
            blacklistedPaths = blacklistedPaths.filter { !isProtectedClientFile($0) }
            ignoredSet.formUnion(blacklistedPaths)
        }

        // 4. Filter files needing download using CRC cache
        var crcCache = loadCRCCache(for: addonFolder)
        var filesToDownload: [SkunkCraftsFileItem] = []
        var checkCount = 0

        for item in manifestItems {
            checkCount += 1
            if checkCount % 50 == 0 {
                await Task.yield()
            }

            if !config.liveriesEnabled && item.relativePath.lowercased().hasPrefix("liveries/") {
                continue
            }

            if isIgnored(relativePath: item.relativePath, ignoredSet: ignoredSet) {
                await logHandler("[SkunkCrafts] Skipping ignored file: \(item.relativePath)")
                continue
            }

            let localFileURL: URL
            do {
                localFileURL = try PathSecurity.validateSubpath(relativePath: item.relativePath, within: addonFolder)
            } catch {
                await logHandler("[SkunkCrafts] Insecure path rejected in manifest: \(item.relativePath)")
                continue
            }

            let fileExists = fileManager.fileExists(atPath: localFileURL.path)
            if !fileExists {
                await logHandler("[SkunkCrafts] Missing file: \(item.relativePath). Queuing for download.")
                filesToDownload.append(item)
            } else {
                let attrs = try? fileManager.attributesOfItem(atPath: localFileURL.path)
                let fileSize = (attrs?[.size] as? Int64) ?? 0
                let modDate = (attrs?[.modificationDate] as? Date) ?? Date.distantPast
                let mtime = Int64(modDate.timeIntervalSince1970)

                if let expectedCRCStr = item.expectedCRC, let distantCRC = parseCRC32(expectedCRCStr) {
                    if distantCRC != 0xFFFFFFFF && distantCRC != 0 {
                        var localCRC: UInt32? = nil
                        if let cached = crcCache[item.relativePath], cached.size == fileSize, cached.mtime == mtime {
                            localCRC = cached.crc
                        } else if let computed = calculateCRC32UInt32(for: localFileURL) {
                            localCRC = computed
                            crcCache[item.relativePath] = SkunkCraftsCRCCacheEntry(size: fileSize, mtime: mtime, crc: computed)
                        }

                        if localCRC != distantCRC {
                            await logHandler("[SkunkCrafts] CRC mismatch for \(item.relativePath). Queuing for download.")
                            filesToDownload.append(item)
                        }
                    }
                } else if let expectedSize = item.expectedSize, expectedSize >= 0 {
                    if fileSize != expectedSize {
                        await logHandler("[SkunkCrafts] Size mismatch for \(item.relativePath). Queuing for download.")
                        filesToDownload.append(item)
                    }
                }
            }
        }

        // 5. Filter blacklisted files needing deletion
        var filesToDelete: [String] = []
        for blacklisted in blacklistedPaths {
            if isProtectedClientFile(blacklisted) { continue }
            if let localURL = try? PathSecurity.validateSubpath(relativePath: blacklisted, within: addonFolder),
               fileManager.fileExists(atPath: localURL.path) {
                filesToDelete.append(blacklisted)
            }
        }

        guard !filesToDownload.isEmpty || !filesToDelete.isEmpty else {
            // If files match but remoteVersion or metadata differs, update local configuration in place
            if (remoteVersion != nil && localVersion != remoteVersion) || FileManager.default.fileExists(atPath: standardLocalConfigURL.path) {
                try? updateLocalConfigFile(
                    at: standardLocalConfigURL,
                    remoteName: remote.name,
                    remoteVersion: remoteVersion,
                    remoteModule: remote.module,
                    remoteZone: remote.zone,
                    mainName: remote.mainName,
                    packKeys: remote.packKeys,
                    isStable: isProductionDepot,
                    clearMainName: isProductionDepot && remote.mainName == nil,
                    changelogPath: remote.changelogPath,
                    readmePath: remote.readmePath
                )
                if let rVer = remoteVersion, localVersion != rVer {
                    await logHandler("[SkunkCrafts] Local configuration version updated to \(rVer).")
                }
            }
            await logHandler("[SkunkCrafts] All files are already up to date.")
            await progressHandler("Up to date", 1.0)
            return
        }

        // 6. Delete blacklisted files first
        for file in filesToDelete {
            if let localURL = try? PathSecurity.validateSubpath(relativePath: file, within: addonFolder) {
                try? fileManager.removeItem(at: localURL)
                crcCache.removeValue(forKey: file)
                await logHandler("[SkunkCrafts] Deleted blacklisted file: \(file)")
            }
        }

        if !filesToDownload.isEmpty {
            await logHandler("[SkunkCrafts] Downloading \(filesToDownload.count) file(s) needing update/repair out of \(manifestItems.count) total files...")
        }

        // 7. Download each file
        let totalFiles = filesToDownload.count
        for (index, item) in filesToDownload.enumerated() {
            let progress = totalFiles > 0 ? Double(index) / Double(totalFiles) : 1.0
            let filename = (item.relativePath as NSString).lastPathComponent
            await progressHandler("Downloading \(filename)...", progress)

            let relativeEncoded = item.relativePath
                .split(separator: "/")
                .map { $0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0) }
                .joined(separator: "/")

            guard let fileURL = URL(string: relativeEncoded, relativeTo: baseURL) else {
                await logHandler("[SkunkCrafts] Invalid download URL for: \(item.relativePath)")
                continue
            }

            let localDestination: URL
            do {
                localDestination = try PathSecurity.validateSubpath(relativePath: item.relativePath, within: addonFolder)
            } catch {
                await logHandler("[SkunkCrafts] Insecure subpath rejected during download: \(item.relativePath)")
                continue
            }

            let parentDir = localDestination.deletingLastPathComponent()
            try fileManager.createDirectory(at: parentDir, withIntermediateDirectories: true)

            await logHandler("[SkunkCrafts] Downloading: \(item.relativePath)...")

            var downloadRequest = URLRequest(url: fileURL)
            downloadRequest.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            downloadRequest.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
            downloadRequest.setValue("no-cache", forHTTPHeaderField: "Pragma")
            URLCache.shared.removeCachedResponse(for: downloadRequest)

            let (tempDownloadedURL, response) = try await session.download(for: downloadRequest)
            guard let httpResponse = response as? HTTPURLResponse, (200...299).contains(httpResponse.statusCode) else {
                await logHandler("[SkunkCrafts] Failed downloading \(item.relativePath): HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)")
                continue
            }

            if fileManager.fileExists(atPath: localDestination.path) {
                try? fileManager.removeItem(at: localDestination)
            }
            try fileManager.moveItem(at: tempDownloadedURL, to: localDestination)

            // Update CRC cache
            if let computedCRC = calculateCRC32UInt32(for: localDestination) {
                let attrs = try? fileManager.attributesOfItem(atPath: localDestination.path)
                let dSize = (attrs?[.size] as? Int64) ?? 0
                let dMod = (attrs?[.modificationDate] as? Date) ?? Date()
                crcCache[item.relativePath] = SkunkCraftsCRCCacheEntry(size: dSize, mtime: Int64(dMod.timeIntervalSince1970), crc: computedCRC)
            }
        }

        // 8. Update local configuration in place (never replace whole file)
        try? updateLocalConfigFile(
            at: standardLocalConfigURL,
            remoteName: remote.name,
            remoteVersion: remoteVersion,
            remoteModule: remote.module,
            remoteZone: remote.zone,
            mainName: remote.mainName,
            packKeys: remote.packKeys,
            isStable: isProductionDepot,
            clearMainName: isProductionDepot && remote.mainName == nil,
            changelogPath: remote.changelogPath,
            readmePath: remote.readmePath
        )

        // 9. Save CRC cache
        saveCRCCache(crcCache, for: addonFolder)

        // 10. Clean up early 4.0-beta leftover files if present
        let legacyBeta4URL = addonFolder.appendingPathComponent("skunkcrafts/updater.cfg")
        if fileManager.fileExists(atPath: legacyBeta4URL.path) {
            try? fileManager.removeItem(at: legacyBeta4URL)
        }
        let legacyIgnoreURL = addonFolder.appendingPathComponent("skunkcrafts/ignore.txt")
        if fileManager.fileExists(atPath: legacyIgnoreURL.path) {
            try? fileManager.removeItem(at: legacyIgnoreURL)
        }

        await logHandler("[SkunkCrafts] Update completed successfully.")
        await progressHandler("Up to date", 1.0)
    }

    private func fetchRemoteDocFile(
        path: String,
        from baseURL: URL,
        versionQuery: (key: String, value: String)?
    ) async -> String? {
        let relativeEncoded = path
            .split(separator: "/")
            .map { $0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0) }
            .joined(separator: "/")
        guard let fileURL = URL(string: relativeEncoded, relativeTo: baseURL),
              let content = try? await fetchTextContent(from: fileURL, queryParam: versionQuery),
              !content.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return content
    }

    private nonisolated func findRootFileCaseInsensitive(_ targetName: String, in folderURL: URL) -> URL? {
        guard let contents = try? FileManager.default.contentsOfDirectory(atPath: folderURL.path) else {
            return nil
        }
        let targetLower = targetName.lowercased()
        if let match = contents.first(where: { $0.lowercased() == targetLower }) {
            return folderURL.appendingPathComponent(match)
        }
        return nil
    }

    func fetchReleaseNotes(
        for addonFolder: URL,
        config: SkunkCraftsConfig,
        logHandler: @Sendable @escaping @MainActor (String) -> Void = { _ in }
    ) async throws -> String? {
        if let initialBaseURL = resolveInitialDepotURL(for: config, in: addonFolder) {
            if let (configContent, baseURL, _) = try? await fetchRemoteConfigWith404Fallback(
                baseURL: initialBaseURL,
                config: config,
                logHandler: logHandler
            ) {
                let remote = parseRemoteConfigMetadata(from: configContent)
                let effectiveProtocol = remote.protocolLevel ?? config.protocolLevel
                let effectiveManifestName = remote.manifestFileName ?? config.manifestFileName
                let ver = remote.version ?? config.version
                let versionQuery: (key: String, value: String)? = ver != nil ? ("v", ver!) : nil

                // 1. Explicit changelog path configured
                let explicitChangelog = remote.changelogPath ?? config.changelogPath
                if let changelog = explicitChangelog, !changelog.isEmpty,
                   let content = await fetchRemoteDocFile(path: changelog, from: baseURL, versionQuery: versionQuery) {
                    return content
                }

                // 2. Discover changelog / readme in remote manifest (4.2.12 case-insensitive root matching)
                await logHandler("[SkunkCrafts] Searching for changelog / release notes in remote manifest for \(config.name)...")
                let candidatePaths = await fetchManifestItems(
                    from: baseURL,
                    protocolLevel: effectiveProtocol,
                    manifestName: effectiveManifestName,
                    versionQuery: versionQuery,
                    includeSizes: false
                ).map(\.relativePath)

                if let rootChangelog = candidatePaths.first(where: { $0.lowercased() == "changelog.txt" }),
                   let content = await fetchRemoteDocFile(path: rootChangelog, from: baseURL, versionQuery: versionQuery) {
                    return content
                }

                if let bestMatch = ChangelogFinder.bestChangelogMatch(in: candidatePaths),
                   let content = await fetchRemoteDocFile(path: bestMatch, from: baseURL, versionQuery: versionQuery) {
                    await logHandler("[SkunkCrafts] Found release notes candidate: \(bestMatch)")
                    return content
                }

                // 3. Explicit readme path configured
                let explicitReadme = remote.readmePath ?? config.readmePath
                if let readme = explicitReadme, !readme.isEmpty,
                   let content = await fetchRemoteDocFile(path: readme, from: baseURL, versionQuery: versionQuery) {
                    return content
                }

                // 4. Case-insensitive root readme.txt from manifest (4.2.12)
                if let rootReadme = candidatePaths.first(where: { $0.lowercased() == "readme.txt" }),
                   let content = await fetchRemoteDocFile(path: rootReadme, from: baseURL, versionQuery: versionQuery) {
                    return content
                }

                // §1.5: A depot that publishes neither file shows none (do not show stale local copy from another channel)
                return nil
            }
        }

        // Offline / pre-first-check fallback: load local changelog or readme installed with the addon (§1.5)
        if let changelog = config.changelogPath, !changelog.isEmpty {
            let localURL = addonFolder.appendingPathComponent(changelog)
            if let content = try? String(contentsOf: localURL, encoding: .utf8),
               !content.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines).isEmpty {
                return content
            }
        }

        if let localRootChangelog = findRootFileCaseInsensitive("changelog.txt", in: addonFolder),
           let content = try? String(contentsOf: localRootChangelog, encoding: .utf8),
           !content.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines).isEmpty {
            await logHandler("[SkunkCrafts] Loaded local release notes from \(localRootChangelog.lastPathComponent)")
            return content
        }

        if let localURL = ChangelogFinder.findLocalChangelog(in: addonFolder),
           let content = try? String(contentsOf: localURL, encoding: .utf8),
           !content.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines).isEmpty {
            await logHandler("[SkunkCrafts] Loaded local release notes from \(localURL.lastPathComponent)")
            return content
        }

        if let readme = config.readmePath, !readme.isEmpty {
            let localURL = addonFolder.appendingPathComponent(readme)
            if let content = try? String(contentsOf: localURL, encoding: .utf8),
               !content.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines).isEmpty {
                return content
            }
        }

        if let localRootReadme = findRootFileCaseInsensitive("readme.txt", in: addonFolder),
           let content = try? String(contentsOf: localRootReadme, encoding: .utf8),
           !content.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines).isEmpty {
            await logHandler("[SkunkCrafts] Loaded local readme from \(localRootReadme.lastPathComponent)")
            return content
        }

        return nil
    }
}

// MARK: - AddonUpdater Conformance

extension SkunkCraftsUpdaterService: AddonUpdater {
    private func resolvedConfig(for addon: UpdateManager.UpdatableAddon) -> SkunkCraftsConfig {
        var config = parseConfig(at: addon.configFileURL, defaultName: addon.name, overrideChannel: addon.activeChannel) ?? SkunkCraftsConfig(
            name: addon.name,
            version: addon.currentVersion,
            remoteManifestURL: addon.remoteManifestURL,
            baseURL: nil,
            configFileName: addon.configFileURL.lastPathComponent,
            isBetaEnabled: addon.isBetaEnabled
        )
        config.activeChannel = addon.activeChannel
        config.isBetaEnabled = addon.isBetaEnabled || (addon.activeChannel.lowercased() == "beta")
        return config
    }

    func checkStatus(
        for addon: UpdateManager.UpdatableAddon,
        logHandler: @Sendable @escaping @MainActor (String) -> Void = { _ in }
    ) async throws -> AddonUpdateCheckResult {
        let config = resolvedConfig(for: addon)
        let result = try await checkAddonStatus(folderURL: addon.folderURL, config: config, logHandler: logHandler)
        return AddonUpdateCheckResult(
            latestVersion: result.latestVersion,
            isUpdateAvailable: result.isUpdateAvailable,
            statusMessage: result.statusMessage
        )
    }

    func applyUpdates(
        for addon: UpdateManager.UpdatableAddon,
        logHandler: @Sendable @escaping @MainActor (String) -> Void = { _ in },
        progressHandler: @Sendable @escaping @MainActor (String, Double) -> Void
    ) async throws {
        let config = resolvedConfig(for: addon)
        try await downloadAndApplyUpdates(
            for: addon.folderURL,
            config: config,
            logHandler: logHandler,
            progressHandler: progressHandler
        )
    }

    func fetchReleaseNotes(
        for addon: UpdateManager.UpdatableAddon,
        logHandler: @Sendable @escaping @MainActor (String) -> Void = { _ in }
    ) async throws -> String? {
        let config = resolvedConfig(for: addon)
        return try await fetchReleaseNotes(for: addon.folderURL, config: config, logHandler: logHandler)
    }
}
