import AVFoundation
import CryptoKit
import Foundation

/// Resolves an alternate stream only after the account's NetEase playback URL
/// is unavailable or limited to a trial fragment. The provider protocol and
/// matching order are independently implemented from the references listed in
/// THIRD_PARTY_NOTICES.md.
enum UnblockService {
    private enum Source {
        static let bodian = "波点音乐"
    }

    struct Resolved: Sendable {
        let url: URL
        let source: String
    }

    static let automaticRetrySources = [Source.bodian]

    struct Candidate: Sendable {
        let id: String
        let title: String
        let artist: String
        let durationMS: Int
    }

    private static let coverSuffixRegex = try! NSRegularExpression(
        pattern: #"(?:（\s*(?:cover|翻自)[:：\s][^）]+）|\(\s*(?:cover|翻自)[:：\s][^)]+\))"#,
        options: [.caseInsensitive]
    )
    private static let versionMarkers = [
        "live", "remix", "伴奏", "dj", "cover", "翻唱", "instrumental", "karaoke",
    ]

    static func resolve(
        _ track: Track,
        excludingSources: Set<String> = []
    ) async -> Resolved? {
        guard !Task.isCancelled else { return nil }
        if !excludingSources.contains(Source.bodian),
           let url = await bodian(track),
           !Task.isCancelled,
           await validatesStream(url, for: track) {
            return Resolved(url: url, source: Source.bodian)
        }
        return nil
    }

    static func cleanedTitle(_ raw: String) -> String {
        let range = NSRange(raw.startIndex..., in: raw)
        return coverSuffixRegex
            .stringByReplacingMatches(in: raw, range: range, withTemplate: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func preferredMatchIndex(durationsMS: [Int], targetDurationMS: Int) -> Int? {
        guard !durationsMS.isEmpty else { return nil }
        guard targetDurationMS > 0 else { return durationsMS.indices.first }
        return durationsMS.prefix(5).firstIndex {
            $0 > 0 && abs($0 - targetDurationMS) < 5_000
        }
    }

    static func preferredMatchIndex(candidates: [Candidate], for track: Track) -> Int? {
        guard !candidates.isEmpty else { return nil }
        let top = Array(candidates.prefix(5))
        let cleanedTargetTitle = cleanedTitle(track.name)
        let targetTitle = normalized(cleanedTargetTitle)
        let targetArtist = normalized(track.artists.first?.name ?? "")

        let durationMatched = top.indices.filter { index in
            let duration = top[index].durationMS
            if track.durationMS > 0 {
                return duration > 0 && abs(duration - track.durationMS) < 5_000
            }
            return true
        }
        guard !durationMatched.isEmpty else { return nil }

        let versionCompatible = durationMatched.filter { index in
            !hasVersionConflict(original: cleanedTargetTitle, candidate: top[index].title)
        }
        let pool = versionCompatible.isEmpty ? durationMatched : versionCompatible

        // Prefer a candidate whose title and primary artist agree with the track.
        if let exact = pool.first(where: { index in
            let candidateTitle = normalized(cleanedTitle(top[index].title))
            let titleMatches = targetTitle.isEmpty || candidateTitle == targetTitle
            let artistMatches = targetArtist.isEmpty
                || artistNames(in: top[index].artist).contains(targetArtist)
            return titleMatches && artistMatches
        }) {
            return exact
        }
        if let titleOnly = pool.first(where: { index in
            !targetTitle.isEmpty && normalized(cleanedTitle(top[index].title)) == targetTitle
        }) {
            return titleOnly
        }
        return pool.first
    }

    static func streamDurationIsPlausible(_ actual: TimeInterval, target: TimeInterval) -> Bool {
        guard actual.isFinite, actual > 0 else { return false }
        guard target > 0 else { return actual >= 30 }
        return abs(actual - target) <= max(12, target * 0.08)
    }

    private static func validatesStream(_ url: URL, for track: Track) async -> Bool {
        let asset = AVURLAsset(
            url: url,
            options: [
                "AVURLAssetHTTPHeaderFieldsKey": ["User-Agent": "Mozilla/5.0"],
            ]
        )
        let duration: TimeInterval? = await withTaskGroup(of: TimeInterval?.self) { group in
            group.addTask {
                try? await asset.load(.duration).seconds
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(10))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            if first == nil { asset.cancelLoading() }
            return first
        }
        guard let duration else { return false }
        return streamDurationIsPlausible(duration, target: track.duration)
    }

    static func keyword(for track: Track) -> String {
        let title = cleanedTitle(track.name)
        let effectiveTitle = title.isEmpty ? track.name : title
        return "\(effectiveTitle) \(track.artists.first?.name ?? "")"
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func hasVersionConflict(original: String, candidate: String) -> Bool {
        let originalMarkers = Set(versionMarkers.filter { normalized(original).contains($0) })
        let candidateMarkers = Set(versionMarkers.filter { normalized(candidate).contains($0) })
        return originalMarkers != candidateMarkers
    }

    private static func artistNames(in value: String) -> [String] {
        value.split(whereSeparator: { "/&、,，;；".contains($0) })
            .map { normalized(String($0)) }
            .filter { !$0.isEmpty }
    }

    private static func normalized(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
            .unicodeScalars
            .filter(CharacterSet.alphanumerics.contains)
            .map(String.init)
            .joined()
    }

    private static func encoded(_ value: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&+=?#")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
    }

    private static func get(_ urlString: String, userAgent: String = "Mozilla/5.0") async -> Data? {
        await request(urlString, userAgent: userAgent)
    }

    private static func request(
        _ urlString: String,
        method: String = "GET",
        userAgent: String = "Mozilla/5.0",
        headers: [String: String] = [:],
        body: Data? = nil
    ) async -> Data? {
        guard let url = URL(string: urlString) else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        request.httpMethod = method
        request.httpBody = body
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode) else { return nil }
            return data
        } catch {
            return nil
        }
    }

    private static func secureURL(_ raw: String) -> URL? {
        URL(string: raw.replacingOccurrences(of: "http://", with: "https://"))
    }

    // MARK: Bodian

    private static func bodian(_ track: Track) async -> URL? {
        guard !Task.isCancelled else { return nil }
        let query = encoded(keyword(for: track))
        let search = "https://search.kuwo.cn/r.s?correct=1&vipver=1&stype=comprehensive&encoding=utf8"
            + "&rformat=json&mobi=1&show_copyright_off=1&searchapi=6&all=\(query)"
        guard let data = await get(search),
              !Task.isCancelled,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let content = object["content"] as? [[String: Any]], content.count > 1,
              let page = content[1]["musicpage"] as? [String: Any],
              let rawSongs = page["abslist"] as? [[String: Any]], !rawSongs.isEmpty else { return nil }

        let songs: [Candidate] = rawSongs.compactMap { item in
            guard let musicID = item["MUSICRID"] as? String,
                  let id = musicID.components(separatedBy: "_").last,
                  !id.isEmpty else { return nil }
            let seconds = (item["DURATION"] as? NSNumber)?.intValue
                ?? (item["DURATION"] as? String).flatMap(Int.init)
                ?? 0
            let title = (item["SONGNAME"] as? String) ?? ""
            let artist = (item["ARTIST"] as? String) ?? ""
            return Candidate(id: id, title: title, artist: artist, durationMS: seconds * 1_000)
        }
        guard let index = preferredMatchIndex(candidates: songs, for: track) else { return nil }

        let deviceID = String(track.id)
        let headers = [
            "plat": "ar",
            "channel": "aliopen",
            "devid": deviceID,
            "ver": "3.9.0",
            "qimei36": "1e9970cbcdc20a031dee9f37100017e1840e",
            "X-Forwarded-For": "1.0.1.114",
        ]
        let adURL = "https://bd-api.kuwo.cn/api/service/advert/watch"
            + "?uid=-1&token=&timestamp=1724306124436&sign=15a676d66285117ad714e8c8371691da"
        let adBody = Data(#"{"type":5,"subType":5,"musicId":0,"adToken":""}"#.utf8)
        _ = await request(
            adURL,
            method: "POST",
            userAgent: "Dart/2.19 (dart:io)",
            headers: headers.merging(["Content-Type": "application/json; charset=utf-8"]) { current, _ in current },
            body: adBody
        )
        guard !Task.isCancelled else { return nil }

        let rawAudioURL = "https://bd-api.kuwo.cn/api/play/music/v2/audioUrl"
            + "?&br=320kmp3&musicId=\(songs[index].id)"
        let signedURL = bodianSignedURL(rawAudioURL)
        guard let response = await request(
            signedURL,
            userAgent: "Dart/2.19 (dart:io)",
            headers: headers
        ),
              !Task.isCancelled,
              let object = try? JSONSerialization.jsonObject(with: response) as? [String: Any],
              (object["code"] as? NSNumber)?.intValue == 200,
              let body = object["data"] as? [String: Any],
              let rawURL = body["audioUrl"] as? String,
              !rawURL.isEmpty else { return nil }
        return secureURL(rawURL)
    }

    private static func bodianSignedURL(_ rawURL: String) -> String {
        let timestamp = Int(Date().timeIntervalSince1970 * 1_000)
        let timestamped = rawURL + "&timestamp=\(timestamp)"
        guard let url = URL(string: timestamped),
              let query = timestamped.split(separator: "?", maxSplits: 1).last else {
            return timestamped
        }
        let sorted = query.filter { $0.isASCII && ($0.isLetter || $0.isNumber) }.sorted()
        let digest = Insecure.MD5.hash(
            data: Data(("kuwotest" + String(sorted) + url.path).utf8)
        )
        .map { String(format: "%02x", $0) }
        .joined()
        return timestamped + "&sign=\(digest)"
    }

}
