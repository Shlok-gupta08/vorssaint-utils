// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import Foundation

/// Clean, self-contained synced lyrics engine built from scratch.
///
/// Strategy for every track:
/// 1. Normalize messy metadata (YouTube titles, "(feat. ...)", "(Official Video)",
///    " - Topic", "- Single", etc.).
/// 2. Fetch synced LRC lyrics via LRCLIB `/api/get` followed by ranked fuzzy
///    `/api/search` queries (never rejecting valid lyrics over minor album or
///    duration differences).
/// 3. In parallel / fallback, read embedded lyrics directly from Apple Music
///    (`lyrics of current track`) or `lyrics.ovh` for regional/catalog tracks
///    missing from LRCLIB.
/// 4. Cache results per-track in a bounded in-memory LRU cache so switching
///    between the island and lock screen lyrics is instant.
enum NotchLyricsEngine {
    struct CleanedMetadata: Equatable {
        let title: String
        let artist: String
        let album: String
        let duration: Double
    }

    struct Candidate: Equatable {
        let trackName: String
        let artistName: String
        let duration: Double
        let syncedLyrics: String
        let plainLyrics: String
        let instrumental: Bool
    }

    private static let cacheLock = NSLock()
    private static var cache: [NotchMusicIdentity: NotchLyrics] = [:]
    private static var cacheOrder: [NotchMusicIdentity] = []
    private static let maxCachedTracks = 32

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 12
        config.httpAdditionalHeaders = [
            "User-Agent": "Vorssaint/2.0 (macOS)",
            "Accept": "application/json",
        ]
        return URLSession(configuration: config)
    }()

    static func cached(for track: NotchMusicIdentity) -> NotchLyrics? {
        cacheLock.withLock { cache[track] }
    }

    static func store(_ lyrics: NotchLyrics, for track: NotchMusicIdentity) {
        cacheLock.withLock {
            cache[track] = lyrics
            cacheOrder.removeAll { $0 == track }
            cacheOrder.append(track)
            while cacheOrder.count > maxCachedTracks {
                let evicted = cacheOrder.removeFirst()
                cache.removeValue(forKey: evicted)
            }
        }
    }

    static func clearCache() {
        cacheLock.withLock {
            cache.removeAll()
            cacheOrder.removeAll()
        }
    }

    // MARK: - Metadata Normalization

    static func cleanMetadata(for track: NotchMusicIdentity) -> CleanedMetadata {
        var rawTitle = track.title.trimmingCharacters(in: .whitespacesAndNewlines)
        var rawArtist = track.artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawAlbum = NotchLyricsSupport.catalogAlbum(track.album)

        // Strip YouTube / Vevo suffixes from channel names.
        for suffix in [" - Topic", " - topic", "VEVO", "Vevo", " Official", " Music"] {
            if rawArtist.hasSuffix(suffix), rawArtist.count > suffix.count + 1 {
                rawArtist = String(rawArtist.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        // Split "Artist - Title" when playing YouTube videos with missing/channel artist.
        if rawArtist.isEmpty, let dash = rawTitle.range(of: " - ") {
            let left = String(rawTitle[..<dash.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            let right = String(rawTitle[dash.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !left.isEmpty, !right.isEmpty {
                rawArtist = left
                rawTitle = right
            }
        }

        // Strip common parenthetical / bracketed noise from title.
        let cleanedTitle = stripNoise(from: rawTitle)
        let cleanedArtist = primaryArtist(from: rawArtist)
        return CleanedMetadata(
            title: cleanedTitle.isEmpty ? rawTitle : cleanedTitle,
            artist: cleanedArtist.isEmpty ? rawArtist : cleanedArtist,
            album: rawAlbum,
            duration: track.duration
        )
    }

    private static let noiseRegexes: [NSRegularExpression] = {
        let patterns = [
            #"\s*[\(\[](?:official\s*(?:music\s*)?(?:video|audio|lyric(?:s)?\s*video|visualizer)|lyric(?:s)?\s*video|audio|lyrics|hd|4k|hq|explicit|clean|remaster(?:ed)?(?:\s*\d{4})?|deluxe(?:\s*edition)?|radio\s*edit|single\s*version|album\s*version|live(?:\s*at\s*[^\)\]]+)?|from\s+["']?[^\)\]]+)[\)\]]"#,
            #"\s*[\(\[](?:feat\.?|ft\.?|featuring|with)\s+[^\)\]]+[\)\]]"#,
            #"\s+(?:feat\.?|ft\.?|featuring)\s+.*$"#,
        ]
        return patterns.compactMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }
    }()

    static func stripNoise(from value: String) -> String {
        var result = value
        for regex in noiseRegexes {
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            result = regex.stringByReplacingMatches(in: result, options: [], range: range, withTemplate: "")
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func primaryArtist(from value: String) -> String {
        // Keep the full artist for exact matching, only trim trailing collaboration clutter.
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        for sep in [" feat. ", " ft. ", " featuring "] {
            if let range = trimmed.range(of: sep, options: .caseInsensitive) {
                let head = String(trimmed[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !head.isEmpty { return head }
            }
        }
        return trimmed
    }

    private static func normalizedTokens(_ value: String) -> [String] {
        let folded = value.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        return folded.split { !$0.isLetter && !$0.isNumber }.map(String.init).filter { !$0.isEmpty }
    }

    // MARK: - Candidate Ranking

    static func score(_ candidate: Candidate, against meta: CleanedMetadata) -> Int {
        let targetTitleTokens = Set(normalizedTokens(meta.title))
        let candTitleTokens = Set(normalizedTokens(stripNoise(from: candidate.trackName)))
        guard !targetTitleTokens.isEmpty, !candTitleTokens.isEmpty else { return -1000 }

        var score = 0
        let cleanTargetTitle = targetTitleTokens.sorted().joined(separator: " ")
        let cleanCandTitle = candTitleTokens.sorted().joined(separator: " ")
        if cleanTargetTitle == cleanCandTitle {
            score += 60
        } else {
            let overlap = targetTitleTokens.intersection(candTitleTokens).count
            let ratio = Double(overlap) / Double(max(targetTitleTokens.count, candTitleTokens.count))
            if ratio >= 0.6 { score += Int(ratio * 45) }
            else if overlap == 0 { return -1000 }
            else { score += Int(ratio * 20) }
        }

        let targetArtistTokens = Set(normalizedTokens(meta.artist))
        let candArtistTokens = Set(normalizedTokens(candidate.artistName))
        if !targetArtistTokens.isEmpty, !candArtistTokens.isEmpty {
            let overlap = targetArtistTokens.intersection(candArtistTokens).count
            if targetArtistTokens == candArtistTokens {
                score += 45
            } else if overlap > 0 {
                let ratio = Double(overlap) / Double(min(targetArtistTokens.count, candArtistTokens.count))
                score += Int(ratio * 35)
            } else {
                score -= 35
            }
        }

        if meta.duration > 0, candidate.duration > 0 {
            let diff = abs(candidate.duration - meta.duration)
            if diff <= 3 { score += 25 }
            else if diff <= 8 { score += 16 }
            else if diff <= 16 { score += 6 }
            else if diff > 35 { score -= 30 }
        }

        if !candidate.syncedLyrics.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            score += 35
        } else if !candidate.plainLyrics.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            score += 10
        } else if candidate.instrumental {
            score += 5
        } else {
            return -1000
        }

        return score
    }

    static func decodeCandidate(_ object: [String: Any]) -> Candidate? {
        guard let trackName = object["trackName"] as? String,
              let artistName = object["artistName"] as? String else { return nil }
        let duration = (object["duration"] as? NSNumber)?.doubleValue ?? 0
        let synced = (object["syncedLyrics"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let plain = (object["plainLyrics"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let instrumental = object["instrumental"] as? Bool == true
        guard instrumental || !synced.isEmpty || !plain.isEmpty else { return nil }
        return Candidate(trackName: trackName, artistName: artistName, duration: duration,
                         syncedLyrics: synced, plainLyrics: plain, instrumental: instrumental)
    }

    private static let inlineTimestampRegex = try? NSRegularExpression(pattern: #"<\d{1,3}:\d{2}(?:\.\d{1,3})?>\s*"#, options: [])

    static func stripInlineTimestamps(_ lrc: String) -> String {
        guard let regex = inlineTimestampRegex, lrc.contains("<") else { return lrc }
        let range = NSRange(lrc.startIndex..<lrc.endIndex, in: lrc)
        return regex.stringByReplacingMatches(in: lrc, options: [], range: range, withTemplate: "")
    }

    static func toLyrics(_ candidate: Candidate, duration: Double) -> NotchLyrics? {
        if candidate.instrumental {
            return NotchLyrics(lines: [], plain: "", instrumental: true)
        }
        let effectiveDuration = max(duration, candidate.duration, 3600)
        let cleanedSynced = stripInlineTimestamps(candidate.syncedLyrics)
        let lines = NotchLyricsSupport.parse(cleanedSynced, duration: effectiveDuration)
        guard !lines.isEmpty || !candidate.plainLyrics.isEmpty else { return nil }
        return NotchLyrics(lines: lines, plain: candidate.plainLyrics, instrumental: false)
    }

    static func pickBest(from candidates: [Candidate], for meta: CleanedMetadata) -> NotchLyrics? {
        var best: (candidate: Candidate, score: Int)?
        for candidate in candidates {
            let s = score(candidate, against: meta)
            guard s >= 45 else { continue }
            if best == nil || s > best!.score {
                best = (candidate, s)
            }
        }
        guard let winner = best?.candidate else { return nil }
        return toLyrics(winner, duration: meta.duration)
    }

    // MARK: - Async Fetch Pipeline

    static func fetch(for track: NotchMusicIdentity) async -> NotchLyrics? {
        if let hit = cached(for: track) { return hit }
        let meta = cleanMetadata(for: track)
        guard !meta.title.isEmpty else { return nil }

        // 1. Try direct LRCLIB exact match (fast path, synced priority).
        if let exact = await fetchLRCLIBGet(meta: meta), !exact.lines.isEmpty || exact.instrumental {
            store(exact, for: track)
            return exact
        }

        // 2. Try ranked LRCLIB search (handles remasters, singles, featuring credits, duration drift).
        var bestPlain: NotchLyrics? = nil
        if let searched = await fetchLRCLIBSearch(meta: meta) {
            if !searched.lines.isEmpty || searched.instrumental {
                store(searched, for: track)
                return searched
            }
            bestPlain = searched
        }

        // 3. Try embedded lyrics directly from Apple Music if playing from Music.app.
        if track.bundle == "com.apple.Music",
           let embedded = readAppleMusicEmbeddedLyrics() {
            store(embedded, for: track)
            return embedded
        }

        if let bestPlain {
            store(bestPlain, for: track)
            return bestPlain
        }

        // 4. Fallback to lyrics.ovh for tracks absent from LRCLIB.
        if !meta.artist.isEmpty, let ovh = await fetchLyricsOVH(meta: meta) {
            store(ovh, for: track)
            return ovh
        }

        return nil
    }

    private static func fetchLRCLIBGet(meta: CleanedMetadata) async -> NotchLyrics? {
        guard !meta.artist.isEmpty else { return nil }
        var components = URLComponents(string: "https://lrclib.net/api/get")!
        var items = [
            URLQueryItem(name: "track_name", value: meta.title),
            URLQueryItem(name: "artist_name", value: meta.artist),
        ]
        if meta.duration.isFinite, meta.duration > 1 {
            items.append(URLQueryItem(name: "duration", value: String(Int(meta.duration.rounded()))))
        }
        components.queryItems = items
        guard let url = components.url,
              let data = await loadData(from: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let candidate = decodeCandidate(object) else { return nil }
        return toLyrics(candidate, duration: meta.duration)
    }

    private static func fetchLRCLIBSearch(meta: CleanedMetadata) async -> NotchLyrics? {
        var queries: [[URLQueryItem]] = []
        if !meta.artist.isEmpty {
            queries.append([
                URLQueryItem(name: "track_name", value: meta.title),
                URLQueryItem(name: "artist_name", value: meta.artist),
            ])
            queries.append([
                URLQueryItem(name: "q", value: "\(meta.title) \(meta.artist)"),
            ])
        }
        queries.append([
            URLQueryItem(name: "q", value: meta.title),
        ])

        var fallbackPlain: NotchLyrics? = nil
        for queryItems in queries {
            if Task.isCancelled { return nil }
            var components = URLComponents(string: "https://lrclib.net/api/search")!
            components.queryItems = queryItems
            guard let url = components.url,
                  let data = await loadData(from: url),
                  let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { continue }
            let candidates = array.compactMap(decodeCandidate)
            if let picked = pickBest(from: candidates, for: meta) {
                if !picked.lines.isEmpty || picked.instrumental { return picked }
                if fallbackPlain == nil { fallbackPlain = picked }
            }
        }
        return fallbackPlain
    }

    private static func fetchLyricsOVH(meta: CleanedMetadata) async -> NotchLyrics? {
        let allowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))
        guard let artist = meta.artist.addingPercentEncoding(withAllowedCharacters: allowed),
              let title = meta.title.addingPercentEncoding(withAllowedCharacters: allowed),
              let url = URL(string: "https://api.lyrics.ovh/v1/\(artist)/\(title)"),
              let data = await loadData(from: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = object["lyrics"] as? String else { return nil }
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        return NotchLyrics(lines: [], plain: cleaned, instrumental: false)
    }

    private static func readAppleMusicEmbeddedLyrics() -> NotchLyrics? {
        guard NotchMusicTrackState.automationStatus(bundleID: "com.apple.Music") == .granted else { return nil }
        let script = """
        tell application id "com.apple.Music"
            if not running then return ""
            if player state is stopped then return ""
            try
                return lyrics of current track
            on error
                return ""
            end try
        end tell
        """
        guard let raw = NotchMusicTrackState.runOsascript(script, timeout: 1.5),
              !raw.isEmpty else { return nil }
        let lines = NotchLyricsSupport.parse(raw, duration: 3600)
        return NotchLyrics(lines: lines, plain: lines.isEmpty ? raw : "", instrumental: false)
    }

    private static func loadData(from url: URL) async -> Data? {
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
                  data.count <= 512 * 1024 else { return nil }
            return data
        } catch {
            return nil
        }
    }
}

/// Brand-new, self-contained observable lyrics store used by both the lock
/// screen lyrics panel and the island music view. Bypasses the legacy opt-in
/// gate and strict album-matching rejections so synced lyrics fetch reliably
/// for Apple Music, Spotify, YouTube Music, and any playing app.
final class NotchLyricsStore: ObservableObject {
    static let shared = NotchLyricsStore()

    enum LoadState: Equatable {
        case idle, loading, ready, unavailable
    }

    @Published private(set) var state: LoadState = .idle
    @Published private(set) var lyrics: NotchLyrics? = nil
    @Published private(set) var offset: Double = 0
    private var currentTrack: NotchMusicIdentity?
    private var fetchTask: Task<Void, Never>?
    private var visible = false

    private init() {}

    func update(playback: NotchPlayback?, visible: Bool) {
        self.visible = visible
        guard visible, let playback else {
            fetchTask?.cancel()
            fetchTask = nil
            if playback == nil {
                currentTrack = nil
                lyrics = nil
                offset = 0
                state = .idle
            }
            return
        }
        let identity = NotchMusicIdentity(playback)
        if identity == currentTrack {
            if lyrics != nil {
                state = .ready
                return
            }
            if state == .loading { return }
        } else {
            currentTrack = identity
            lyrics = nil
            offset = 0
        }
        startFetch(for: identity)
    }

    /// Silently prefetches lyrics into cache (e.g. when expanding lock screen
    /// artwork) so toggling lyrics open renders immediately with zero wait.
    func prefetch(for playback: NotchPlayback?) {
        guard let playback else { return }
        let identity = NotchMusicIdentity(playback)
        guard NotchLyricsEngine.cached(for: identity) == nil else { return }
        Task.detached(priority: .utility) {
            _ = await NotchLyricsEngine.fetch(for: identity)
        }
    }

    func retry() {
        guard visible, let track = currentTrack else { return }
        startFetch(for: track, bypassCache: true)
    }

    func hide() {
        visible = false
        fetchTask?.cancel()
        fetchTask = nil
        if lyrics == nil { state = .idle }
    }

    func adjustOffset(by delta: Double) {
        guard delta.isFinite else { return }
        offset = min(10, max(-10, ((offset + delta) * 4).rounded() / 4))
    }

    func resetOffset() {
        offset = 0
    }

    func applyImported(_ imported: NotchLyrics, for playback: NotchPlayback) {
        let identity = NotchMusicIdentity(playback)
        fetchTask?.cancel()
        fetchTask = nil
        currentTrack = identity
        lyrics = imported
        offset = 0
        state = .ready
        NotchLyricsEngine.store(imported, for: identity)
    }

    private func startFetch(for track: NotchMusicIdentity, bypassCache: Bool = false) {
        fetchTask?.cancel()
        if !bypassCache, let cached = NotchLyricsEngine.cached(for: track) {
            lyrics = cached
            state = .ready
            return
        }
        state = .loading
        fetchTask = Task.detached(priority: .userInitiated) {
            let fetched = await NotchLyricsEngine.fetch(for: track)
            guard !Task.isCancelled else { return }
            DispatchQueue.main.async {
                let store = NotchLyricsStore.shared
                guard store.currentTrack == track, store.visible else { return }
                store.fetchTask = nil
                if let fetched {
                    store.lyrics = fetched
                    store.state = .ready
                } else {
                    store.lyrics = nil
                    store.state = .unavailable
                }
            }
        }
    }
}
