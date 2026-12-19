// ScriptAudioSource.swift
//
// Adapted from Coda 0.1.7
// `Sources/Coda/Core/Plugins/ScriptAudioSource.swift` (Wow-CaiCai/Coda),
// Copyright (C) the Coda authors, licensed under the GNU Affero
// General Public License v3.0 (AGPL-3.0); see COPYING in the Coda
// repository.
//
// A plugin as a stream source in Cyanic's CodaChain resolver
// (`AudioSource` protocol). Three serving shapes:
//
// - `.platform`: the plugin is a full platform. Its own tracks
//   resolve directly by native id; another platform's track is
//   matched through `search@1.searchSongs` under Cyanic's strict
//   matcher (`AudioSourceTrackMatcher`), cached in the shared
//   `AudioSourceMatchCache`.
// - `.foreign`: a source-only plugin (`foreignSongs: true`) is
//   handed the other platform's song directly as a `ForeignSong`.
// - match-only registration: stage 3 registers only this audio
//   source (no platform pages) for a plugin the user set to
//   「只用于匹配」; resolution behaviour is `.platform`'s.
//
// Encrypted streams: a `qmc` key rides the address fragment via
// `CodaChainEncryptedAudio.carrying`, exactly as Cyanic's QQ chain
// already plays them; `qishui` (spade) streams are refused —
// Cyanic deleted that platform and its decryptor with it.

import Foundation

struct ScriptAudioSource: AudioSource, @unchecked Sendable {
    enum Mode: Sendable { case platform, foreign }

    let runtime: PluginRuntime
    let sourceID: String
    let mode: Mode
    /// True when stage 3 registered this source for matching only
    /// (no platform pages). Resolution is unchanged; the flag is
    /// for the registry's bookkeeping and display.
    var matchOnly: Bool = false
    /// Whether the owning platform holds a signed-in session.
    let sessionProbe: @Sendable () async -> Bool
    private let bridge: PluginModelBridge

    init(
        runtime: PluginRuntime,
        sourceID: String,
        mode: Mode,
        matchOnly: Bool = false,
        sessionProbe: @escaping @Sendable () async -> Bool = { false }
    ) {
        self.runtime = runtime
        self.sourceID = sourceID
        self.mode = mode
        self.matchOnly = matchOnly
        self.sessionProbe = sessionProbe
        bridge = PluginModelBridge(sourceID: sourceID)
    }

    var id: AudioSourceID { AudioSourceID(rawValue: sourceID) }
    private var platformCode: String { bridge.platformCode }

    private var registration: PluginSourceRegistration? {
        runtime.sourceRegistrations[sourceID]
    }

    func isAvailable() async -> Bool {
        guard registration?.has("playback.audio@1", "getAudioSource") == true else { return false }
        guard registration?.hasAvailability == true,
              let value = try? await runtime.invoke(
                  source: sourceID, capability: "", member: "getAvailability", timeout: 5)
        else { return true }
        return value["configured"]?.bool ?? value.bool ?? true
    }

    func isSignedIn() async -> Bool {
        await sessionProbe()
    }

    func resolve(_ query: AudioSourceQuery, quality: AudioQuality) async throws -> AudioSourceStream? {
        // A match miss is a definite refusal, not a silent nil
        // (fix166): the shadow source journals the real reason
        // and remembers it, instead of every nil collapsing
        // into 插件无此曲. Races already read a nil answer as
        // `noMatch`, so the outcome is unchanged.
        guard let song = try await songJSON(for: query) else {
            throw AudioSourceMiss.noMatch
        }
        let value: JSONValue
        do {
            value = try await runtime.invoke(
                source: sourceID, capability: "playback.audio@1",
                member: "getAudioSource",
                [song, .string(PluginModelBridge.pluginQuality(quality))],
                timeout: runtime.streamTimeout(source: sourceID))
        } catch let error as PluginError {
            throw Self.mappedMiss(error)
        }
        guard let url = Self.streamURL(value) else {
            throw AudioSourceMiss.noStream("插件没有返回可播放地址")
        }
        if Self.isQishuiEncrypted(value) {
            throw AudioSourceMiss.noStream("返回的是汽水加密流，当前链路不支持")
        }
        let served = value["quality"]?.string.flatMap(PluginModelBridge.cyanicQuality)
        return AudioSourceStream(
            url: url,
            quality: served,
            qualityToken: value["quality"]?.string,
            bitrate: value["bitrate"]?.int,
            title: value["title"]?.string
                ?? served.map {
                    SourceQualityOption.unifiedTitle(
                        quality: $0, provider: platformCode,
                        bitrate: value["bitrate"]?.int)
                },
            format: value["format"]?.string)
    }

    func qualityOptions(_ query: AudioSourceQuery) async throws -> [SourceQualityOption] {
        guard registration?.has("playback.audio@1", "qualityOptions") == true else {
            let listed = registration?.value("playback.audio@1", "qualities")?.array ?? []
            return listed.compactMap { item -> SourceQualityOption? in
                guard let quality = item.string.flatMap(PluginModelBridge.cyanicQuality) else { return nil }
                return SourceQualityOption(
                    quality: quality,
                    token: item.string ?? PluginModelBridge.pluginQuality(quality),
                    title: SourceQualityOption.unifiedTitle(
                        quality: quality, provider: platformCode),
                    sourceID: id)
            }
        }
        guard let song = try await songJSON(for: query) else { return [] }
        let value: JSONValue
        do {
            value = try await runtime.invoke(
                source: sourceID, capability: "playback.audio@1",
                member: "qualityOptions", [song])
        } catch let error as PluginError {
            throw Self.mappedMiss(error)
        }
        return Self.options(value, sourceID: sourceID, platformCode: platformCode)
    }

    // MARK: - Song hand-off

    /// The song JSON this source asks the plugin to play.
    private func songJSON(for query: AudioSourceQuery) async throws -> JSONValue? {
        switch mode {
        case .foreign:
            return Self.foreignSong(query)
        case .platform:
            if query.originCode == platformCode {
                // The platform's own track (from the plugin or the
                // built-in chain — the id systems agree): hand it
                // over by native id, no search round-trip.
                return bridge.json(query.track)
            }
            guard let match = try await match(query) else { return nil }
            return bridge.json(match)
        }
    }

    /// The same recording on this platform, through the shared
    /// match cache so playback, tier switches and the quality
    /// panel search once.
    private func match(_ query: AudioSourceQuery) async throws -> Track? {
        let runtime = runtime
        let sourceID = sourceID
        let bridge = bridge
        return try await AudioSourceMatchCache.shared.track(
            platformCode: platformCode, query: query
        ) {
            guard let page = try? await runtime.invoke(
                source: sourceID, capability: "search@1",
                member: "searchSongs",
                [.string(query.keyword), .number(10), .number(0)])
            else { return [] }
            return bridge.tracks(page)
        }
    }

    /// The other platform's song, as `ForeignSong` (coda.d.ts).
    static func foreignSong(_ query: AudioSourceQuery) -> JSONValue {
        var object: [String: JSONValue] = [
            "source": .string(PluginModelBridge.pluginSourceID(forPlatformCode: query.originCode)),
            "title": .string(query.title),
            "artists": .array(query.artists.map { .string($0) }),
            "album": .string(query.album),
            "durationMs": .number(Double(query.durationMS)),
        ]
        let track = query.track
        let nativeID = track.sourceMetadata["songmid"]
            ?? track.sourceMetadata["songId"]
            ?? track.sourceMetadata["hash"]
            ?? track.sourceMetadata["copyrightId"]
        if let nativeID {
            object["id"] = .string(nativeID)
            if let numeric = Int(nativeID) { object["songId"] = .number(Double(numeric)) }
        } else if track.id > 0 {
            object["songId"] = .number(Double(track.id))
            object["id"] = .string(String(track.id))
        }
        if let encoded = track.sourceMetadata["plugin_data"],
           let data = encoded.data(using: .utf8),
           let value = try? JSONDecoder().decode(JSONValue.self, from: data) {
            object["data"] = value
        }
        return .object(object)
    }

    // MARK: - Stream reading

    /// The stream address, carrying the QMC decryption key in the
    /// fragment when the plugin declared the file encrypted.
    static func streamURL(_ value: JSONValue) -> URL? {
        guard let address = value["url"]?.string, !address.isEmpty,
              let url = URL(string: address) ?? Self.percentEncodedURL(address)
        else { return nil }
        guard let encryption = value["encryption"],
              let scheme = encryption["scheme"]?.string else { return url }
        switch scheme {
        case "qmc":
            // An empty key still rides the fragment: Cyanic's
            // `keyed(_:)` then finds the key by file name / QQ
            // lookup, as it does for built-in QQ streams.
            return CodaChainEncryptedAudio.carrying(encryption["key"]?.string ?? "", url)
        default:
            return url
        }
    }

    static func isQishuiEncrypted(_ value: JSONValue) -> Bool {
        value["encryption"]?["scheme"]?.string == "qishui"
    }

    private static func percentEncodedURL(_ address: String) -> URL? {
        var allowed = CharacterSet.urlFragmentAllowed
        allowed.insert(charactersIn: ":/?#[]@!$&'()*+,;=%")
        guard let encoded = address.addingPercentEncoding(withAllowedCharacters: allowed) else {
            return nil
        }
        return URL(string: encoded)
    }

    /// Plugin `QualityOption[]` → Cyanic panel rows. The plugin's
    /// tier string stays the row token so a re-ask round-trips.
    static func options(
        _ value: JSONValue, sourceID: String, platformCode: String?
    ) -> [SourceQualityOption] {
        PluginModelBridge.items(value).compactMap { item in
            guard let quality = (item["quality"]?.string ?? item.string)
                .flatMap(PluginModelBridge.cyanicQuality) else { return nil }
            var option = SourceQualityOption(
                quality: quality,
                token: item["quality"]?.string ?? item.string
                    ?? PluginModelBridge.pluginQuality(quality),
                title: item["title"]?.string
                    ?? SourceQualityOption.unifiedTitle(
                        quality: quality, provider: platformCode),
                sourceID: AudioSourceID(rawValue: sourceID))
            option.restriction = item["restriction"]?.string
            if option.restriction != nil {
                option.available = false
                option.unavailableReason = option.restriction
            }
            option.actual = item["actual"]?.string.flatMap(PluginModelBridge.cyanicQuality)
            return option
        }
    }

    /// Plugin stream failures as resolver misses, so races treat
    /// them like any other source's refusal.
    static func mappedMiss(_ error: PluginError) -> Error {
        switch error.code {
        case "not-found":
            return AudioSourceMiss.noMatch
        case "no-stream", "unavailable":
            return AudioSourceMiss.noStream(error.message)
        case "membership-required", "auth-required", "region-blocked":
            return AudioSourceMiss.noPermission(error.message)
        case "timeout":
            return AudioSourceMiss.timedOut(error.message)
        case "cancelled":
            return CancellationError()
        default:
            return error
        }
    }
}
