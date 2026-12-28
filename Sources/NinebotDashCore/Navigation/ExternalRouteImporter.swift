// Copyright (c) 2026 Fancy (zyfzsi) <https://github.com/zyfzsi/NinebotDash>
// SPDX-License-Identifier: GPL-3.0-only
// Licensed under the GNU General Public License v3.0 with additional terms under Section 7 (see NOTICE).

import Foundation

public enum ExternalRouteImportError: LocalizedError, Equatable, Sendable {
    case emptyInput
    case unsupportedLink
    case networkFailed(diagnosticCode: String)
    case noRouteData
    case fileTooLarge
    case invalidFileFormat

    public var errorDescription: String? {
        switch self {
        case .emptyInput:
            return "请先粘贴高德路线链接或选择 GPX / KML 文件"
        case .unsupportedLink:
            return "未识别到有效的高德路线链接，请在高德地图点击「分享 → 复制链接」后粘贴"
        case .networkFailed:
            return "高德短链解析失败，请检查网络连接后重试"
        case .noRouteData:
            return "该链接或文件中未找到可用的目的地与坐标信息"
        case .fileTooLarge:
            return "路线文件超过 4 MB 大小上限，请精简后重试"
        case .invalidFileFormat:
            return "无法解析该路线文件，请确认是标准 GPX 或 KML 文件"
        }
    }

    public var diagnosticCategory: String {
        switch self {
        case .emptyInput: return "empty_input"
        case .unsupportedLink: return "unsupported_link"
        case .networkFailed(let code):
            let clean = code.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }
            return clean.isEmpty ? "network_failed" : clean
        case .noRouteData: return "no_route_data"
        case .fileTooLarge: return "file_too_large"
        case .invalidFileFormat: return "invalid_file_format"
        }
    }
}

/// Pure Foundation external route importer supporting Amap share links (short & long URLs) and GPX/KML files.
/// Zero third-party dependencies; algorithmic twin of Kotlin `ExternalRouteImporter.kt`.
public final class ExternalRouteImporter {
    public struct HopResponse: Sendable {
        public let statusCode: Int
        public let locationHeader: String?
        public let bodyText: String?

        public init(statusCode: Int, locationHeader: String? = nil, bodyText: String? = nil) {
            self.statusCode = statusCode
            self.locationHeader = locationHeader
            self.bodyText = bodyText
        }
    }

    public static let maxImportFileBytes = 4 * 1024 * 1024
    public static let maxRedirectHops = 5
    public static let maxBodyReadBytes = 64 * 1024
    public static let maxTrackWaypoints = 14

    private static let mobileUserAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"

    private let session: URLSession
    private let noRedirectDelegate: NoRedirectDelegate
    private let customHopFetcher: (@Sendable (URL) async throws -> HopResponse)?

    private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            // Stop at each redirect hop so we inspect intermediate `Location` URLs against our allowlist.
            completionHandler(nil)
        }
    }

    public init(
        timeoutSeconds: TimeInterval = 10.0,
        customHopFetcher: (@Sendable (URL) async throws -> HopResponse)? = nil
    ) {
        let delegate = NoRedirectDelegate()
        self.noRedirectDelegate = delegate
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeoutSeconds
        cfg.timeoutIntervalForResource = timeoutSeconds + 4.0
        cfg.waitsForConnectivity = false
        cfg.allowsExpensiveNetworkAccess = true
        cfg.allowsConstrainedNetworkAccess = true
        self.session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
        self.customHopFetcher = customHopFetcher
    }

    deinit {
        session.invalidateAndCancel()
    }

    // MARK: - Host / Link Detection

    /// Strict SSRF allowlist: only official Amap / Gaode domains are ever fetched during short-link resolution.
    public static func isAllowedAmapHost(_ rawHost: String) -> Bool {
        let host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
            .lowercased()
        guard !host.isEmpty else { return false }
        return host == "amap.com"
            || host.hasSuffix(".amap.com")
            || host == "gaode.com"
            || host.hasSuffix(".gaode.com")
    }

    public static func looksLikeExternalRouteLink(_ text: String) -> Bool {
        extractSupportedURLString(from: text) != nil
    }

    /// Extracts the first supported Amap HTTP(S)/URI or `ninebotdash://import` URL string from raw share text.
    public static func extractSupportedURLString(from rawText: String) -> String? {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let pattern = #"(?:https?://|amapuri://|iosamap://|androidamap://|ninebotdash://)[^\s<>\"'\u3000-\u303F\uFF00-\uFFEF]+"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let nsRange = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        let matches = regex.matches(in: trimmed, range: nsRange)
        for match in matches {
            guard let range = Range(match.range, in: trimmed) else { continue }
            var token = String(trimmed[range])
            if !token.contains("?"), let firstNonAscii = token.firstIndex(where: { !$0.isASCII }) {
                token = String(token[..<firstNonAscii])
            }
            while let last = token.last, ".,;:!?)】》」』'\"`".contains(last) {
                if last == ")" {
                    let opens = token.filter { $0 == "(" }.count
                    let closes = token.filter { $0 == ")" }.count
                    if opens >= closes { break }
                }
                token.removeLast()
            }
            let scheme = extractScheme(token)
            if scheme == "ninebotdash" {
                let items = rawQueryItems(from: token)
                if let wrapped = items.first(where: { $0.0 == "url" || $0.0 == "link" || $0.0 == "text" })?.1,
                   let inner = extractSupportedURLString(from: percentDecodeOnce(wrapped)) {
                    return inner
                }
                continue
            }
            if scheme == "amapuri" || scheme == "iosamap" || scheme == "androidamap" {
                return token
            }
            if (scheme == "http" || scheme == "https"),
               isAllowedAmapHost(extractHost(token)) {
                return token
            }
        }
        return nil
    }

    public static func extractSupportedURL(from rawText: String) -> URL? {
        guard let raw = extractSupportedURLString(from: rawText) else { return nil }
        return sanitizedHTTPURL(from: raw)
    }

    // MARK: - Async Link Resolution

    /// Resolves pasted/shared Amap text or link into an `ImportedRoutePlan`, following up to 5 allowlisted redirect hops.
    public func resolveText(_ rawText: String) async throws -> ImportedRoutePlan {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ExternalRouteImportError.emptyInput }
        guard let initialRaw = Self.extractSupportedURLString(from: trimmed) else {
            throw ExternalRouteImportError.unsupportedLink
        }

        if let direct = Self.parseURLString(initialRaw) {
            return direct
        }

        let initialScheme = Self.extractScheme(initialRaw)
        guard (initialScheme == "http" || initialScheme == "https"),
              Self.isAllowedAmapHost(Self.extractHost(initialRaw)),
              let initialURL = Self.sanitizedHTTPURL(from: initialRaw) else {
            throw ExternalRouteImportError.noRouteData
        }

        var currentURL = Self.upgradeToHTTPSIfAllowed(initialURL)
        var visited: Set<String> = []

        for _ in 0..<Self.maxRedirectHops {
            try Task.checkCancellation()
            let key = currentURL.absoluteString
            if visited.contains(key) { break }
            visited.insert(key)

            let hop = try await fetchHop(url: currentURL)
            if (300...399).contains(hop.statusCode),
               let loc = hop.locationHeader?.trimmingCharacters(in: .whitespacesAndNewlines),
               !loc.isEmpty {
                if let parsed = Self.parseURLString(loc) {
                    return parsed
                }
                let nextURL = Self.sanitizedHTTPURL(from: loc, relativeTo: currentURL)
                if let nextURL {
                    if let parsed = Self.parseURLString(nextURL.absoluteString) {
                        return parsed
                    }
                    if let nextScheme = nextURL.scheme?.lowercased(),
                       (nextScheme == "http" || nextScheme == "https"),
                       let nextHost = nextURL.host,
                       Self.isAllowedAmapHost(nextHost) {
                        currentURL = Self.upgradeToHTTPSIfAllowed(nextURL)
                        continue
                    }
                }
                break
            }

            if let body = hop.bodyText, !body.isEmpty,
               let parsedFromBody = Self.parseEmbeddedURLsFromHTML(body) {
                return parsedFromBody
            }
            break
        }

        throw ExternalRouteImportError.noRouteData
    }

    private func fetchHop(url: URL) async throws -> HopResponse {
        if let customHopFetcher {
            return try await customHopFetcher(url)
        }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue(Self.mobileUserAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("text/html,application/xhtml+xml,*/*;q=0.8", forHTTPHeaderField: "Accept")
        do {
            let (data, response) = try await session.data(for: req)
            guard let http = response as? HTTPURLResponse else {
                throw ExternalRouteImportError.networkFailed(diagnosticCode: "non_http")
            }
            let location = http.value(forHTTPHeaderField: "Location")
            let body: String?
            if (300...399).contains(http.statusCode) {
                body = nil
            } else {
                let slice = data.count > Self.maxBodyReadBytes ? data.prefix(Self.maxBodyReadBytes) : data
                body = String(data: slice, encoding: .utf8)
            }
            return HopResponse(statusCode: http.statusCode, locationHeader: location, bodyText: body)
        } catch let cancel as CancellationError {
            throw cancel
        } catch let importErr as ExternalRouteImportError {
            throw importErr
        } catch let urlErr as URLError {
            if urlErr.code == .cancelled { throw CancellationError() }
            throw ExternalRouteImportError.networkFailed(diagnosticCode: "url_\(urlErr.code.rawValue)")
        } catch {
            throw ExternalRouteImportError.networkFailed(diagnosticCode: "transport_error")
        }
    }

    private static func upgradeToHTTPSIfAllowed(_ url: URL) -> URL {
        guard url.scheme?.lowercased() == "http",
              let host = url.host,
              isAllowedAmapHost(host),
              var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url
        }
        comps.scheme = "https"
        return comps.url ?? url
    }

    // MARK: - Pure Offline URL Parsers

    public static func parseURL(_ url: URL) -> ImportedRoutePlan? {
        parseURLString(url.absoluteString)
    }

    public static func parseURLString(_ urlString: String) -> ImportedRoutePlan? {
        parseURLString(urlString, depth: 0)
    }

    private static func parseURLString(_ urlString: String, depth: Int) -> ImportedRoutePlan? {
        guard depth <= 3 else { return nil }
        let scheme = extractScheme(urlString)
        let host = extractHost(urlString)
        let path = extractPath(urlString)
        let rawItems = rawQueryItems(from: urlString)
        let decodedMap = decodedQueryMap(from: rawItems)

        // 0. Unwrap nested `mo=` / `android=` / `ios=` parameters on `m.amap.com/callAPP`
        if let moRaw = decodedMap["mo"], !moRaw.isEmpty,
           let parsed = parseURLString(moRaw, depth: depth + 1) {
            return parsed
        }
        if let androidRaw = decodedMap["android"], !androidRaw.isEmpty {
            let synthetic = androidRaw.contains("://")
                ? androidRaw
                : androidRaw.replacingOccurrences(of: "?", with: "://path?")
            if let parsed = parseURLString(synthetic, depth: depth + 1) {
                return parsed
            }
        }
        if let iosRaw = decodedMap["ios"], !iosRaw.isEmpty {
            let synthetic = iosRaw.contains("://") ? iosRaw : "iosamap://\(iosRaw)"
            if let parsed = parseURLString(synthetic, depth: depth + 1) {
                return parsed
            }
        }

        // 1. `wb.amap.com/?r=...` / `m.amap.com/?r=...` / `androidamap?action=shorturl&r=...`
        if let rRaw = rawItems.first(where: { $0.0 == "r" })?.1, !rRaw.isEmpty {
            let firstDecoded = percentDecodeOnce(rRaw)
            if let plan = parseWbRouteParam(firstDecoded) {
                return plan
            }
        }

        // 2. `wb.amap.com/?p=POIID,lat,lng,name,...` or `?q=lat,lng,name`
        if let pRaw = rawItems.first(where: { $0.0 == "p" })?.1, !pRaw.isEmpty {
            let firstDecoded = percentDecodeOnce(pRaw)
            if let plan = parseWbPointParam(firstDecoded, hasPoiIdPrefix: true) {
                return plan
            }
        }
        if let qRaw = rawItems.first(where: { $0.0 == "q" })?.1, !qRaw.isEmpty {
            let firstDecoded = percentDecodeOnce(qRaw)
            if let plan = parseWbPointParam(firstDecoded, hasPoiIdPrefix: false) {
                return plan
            }
        }

        // 3. `amap.com/dir` / `ditu.amap.com/dir` (`from[lnglat]`, `to[lnglat]`, `via[0][lnglat]`)
        if let plan = parseWebDirParams(decodedMap) {
            return plan
        }

        // 4. `uri.amap.com/navigation` or `uri.amap.com/marker`
        if host.contains("uri.amap.com") || path.contains("/navigation") || path.contains("/marker") {
            if let plan = parseUriAmapParams(decodedMap) {
                return plan
            }
        }

        // 5. `amapuri://`, `iosamap://`, `androidamap://`, `m.amap.com/navi`
        if scheme == "amapuri" || scheme == "iosamap" || scheme == "androidamap"
            || path.contains("/navi") || decodedMap["dlat"] != nil || decodedMap["dest"] != nil {
            if let plan = parseNativeSchemeParams(decodedMap) {
                return plan
            }
        }

        // Fallback: try URI navigation style even on generic amap.com links
        if let plan = parseUriAmapParams(decodedMap) {
            return plan
        }
        return parseNativeSchemeParams(decodedMap)
    }

    public static func parseEmbeddedURLsFromHTML(_ html: String) -> ImportedRoutePlan? {
        let normalized = html
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "\\/", with: "/")
        let pattern = #"(?:https?://(?:wb|m|www|ditu|uri)\.amap\.com/[^\s\"'<>\\]+|(?:amapuri|iosamap|androidamap)://[^\s\"'<>\\]+)"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let nsRange = NSRange(normalized.startIndex..<normalized.endIndex, in: normalized)
        for match in regex.matches(in: normalized, range: nsRange) {
            guard let range = Range(match.range, in: normalized) else { continue }
            let raw = String(normalized[range])
            if let parsed = parseURLString(raw) {
                return parsed
            }
        }
        return nil
    }

    /// Parses Amap `wb.amap.com/?r=...` 16-field comma-separated payload.
    /// Verified field layout:
    /// `[0]=slat, [1]=slon, [2]=sname, [3]=dlat, [4]=dlon, [5]=dname, [6]=m, [7]=t, [8]=dev,`
    /// `[9]=legacyVlat, [10]=legacyVlon, [11]=legacyVname, [12]=token,`
    /// `[13]=vialats (|), [14]=vialons (|), [15]=vianames (|)`
    public static func parseWbRouteParam(_ rValue: String) -> ImportedRoutePlan? {
        let fields = rValue.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        guard fields.count >= 6 else { return nil }
        let isWgs84 = fields.count > 8 && fields[8].trimmingCharacters(in: .whitespacesAndNewlines) == "1"

        guard let destCoord = makeGcjCoordinate(latRaw: fields[3], lngRaw: fields[4], isWgs84: isWgs84) else {
            return nil
        }
        let destName = cleanLabel(percentDecodeMulti(fields[5]), fallback: "高德分享终点")

        var origin: NavigationWaypoint?
        if let originCoord = makeGcjCoordinate(latRaw: fields[0], lngRaw: fields[1], isWgs84: isWgs84) {
            let originName = cleanLabel(percentDecodeMulti(fields[2]), fallback: "分享起点")
            origin = NavigationWaypoint(name: originName, coordinate: originCoord)
        }

        var waypoints: [NavigationWaypoint] = []
        if fields.count >= 15 {
            let latStr = percentDecodeOnce(fields[13])
            let lonStr = percentDecodeOnce(fields[14])
            let nameStr = fields.count >= 16 ? percentDecodeMulti(fields[15]) : ""
            waypoints = parsePipeWaypoints(
                latsRaw: latStr,
                lonsRaw: lonStr,
                namesRaw: nameStr,
                isWgs84: isWgs84
            )
        }
        // Legacy single-waypoint slots [9]=vlat, [10]=vlon, [11]=vname
        if waypoints.isEmpty && fields.count >= 11,
           let wpCoord = makeGcjCoordinate(latRaw: fields[9], lngRaw: fields[10], isWgs84: isWgs84) {
            let wpName = fields.count >= 12 ? cleanLabel(percentDecodeMulti(fields[11]), fallback: "途经点 1") : "途经点 1"
            waypoints.append(NavigationWaypoint(name: wpName, coordinate: wpCoord))
        }

        let modeCode = fields.count > 7 ? fields[7].trimmingCharacters(in: .whitespacesAndNewlines) : ""
        let suggested = mapAmapModeCode(modeCode)
        let deduped = deduplicateWaypoints(waypoints, origin: origin?.coordinate, destination: destCoord)

        return ImportedRoutePlan(
            sourceLabel: "高德分享路线",
            origin: origin,
            waypoints: deduped,
            destination: NavigationWaypoint(name: destName, coordinate: destCoord),
            suggestedTravelMode: suggested
        )
    }

    private static func parseWbPointParam(_ value: String, hasPoiIdPrefix: Bool) -> ImportedRoutePlan? {
        let fields = value.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        let latIdx = hasPoiIdPrefix ? 1 : 0
        let lonIdx = hasPoiIdPrefix ? 2 : 1
        let nameIdx = hasPoiIdPrefix ? 3 : 2
        guard fields.count > lonIdx else { return nil }
        guard let coord = makeGcjCoordinateFlexible(firstRaw: fields[latIdx], secondRaw: fields[lonIdx], expectLatFirst: true, isWgs84: false) else {
            return nil
        }
        let rawName = fields.count > nameIdx ? percentDecodeMulti(fields[nameIdx]) : ""
        let name = cleanLabel(rawName, fallback: "高德分享位置")
        return ImportedRoutePlan(
            sourceLabel: "高德位置链接",
            origin: nil,
            waypoints: [],
            destination: NavigationWaypoint(name: name, coordinate: coord),
            suggestedTravelMode: nil
        )
    }

    private static func parseWebDirParams(_ map: [String: String]) -> ImportedRoutePlan? {
        guard let toLngLat = map["to[lnglat]"],
              let destCoord = parseLngLat(toLngLat, isWgs84: false) else {
            return nil
        }
        let destName = cleanLabel(map["to[name]"] ?? "", fallback: "高德分享终点")

        var origin: NavigationWaypoint?
        if let fromLngLat = map["from[lnglat]"],
           let originCoord = parseLngLat(fromLngLat, isWgs84: false) {
            origin = NavigationWaypoint(
                name: cleanLabel(map["from[name]"] ?? "", fallback: "分享起点"),
                coordinate: originCoord
            )
        }

        var indexed: [(Int, NavigationWaypoint)] = []
        for (k, v) in map {
            guard k.hasPrefix("via["), k.hasSuffix("][lnglat]") else { continue }
            let start = k.index(k.startIndex, offsetBy: 4)
            let end = k.index(k.endIndex, offsetBy: -9)
            guard start < end, let idx = Int(k[start..<end]),
                  let coord = parseLngLat(v, isWgs84: false) else { continue }
            let name = cleanLabel(map["via[\(idx)][name]"] ?? "", fallback: "途经点 \(idx + 1)")
            indexed.append((idx, NavigationWaypoint(name: name, coordinate: coord)))
        }
        indexed.sort { $0.0 < $1.0 }
        let waypoints = deduplicateWaypoints(indexed.map(\.1), origin: origin?.coordinate, destination: destCoord)

        return ImportedRoutePlan(
            sourceLabel: "高德网页路线",
            origin: origin,
            waypoints: waypoints,
            destination: NavigationWaypoint(name: destName, coordinate: destCoord),
            suggestedTravelMode: mapAmapModeString(map["type"] ?? map["mode"] ?? "")
        )
    }

    private static func parseUriAmapParams(_ map: [String: String]) -> ImportedRoutePlan? {
        let isWgs84 = (map["coordinate"]?.lowercased() == "wgs84")
        if let toRaw = map["to"], let dest = parseLngLatNameTuple(toRaw, fallbackName: "高德分享终点", isWgs84: isWgs84) {
            let origin = map["from"].flatMap { parseLngLatNameTuple($0, fallbackName: "分享起点", isWgs84: isWgs84) }
            var wps: [NavigationWaypoint] = []
            if let viaRaw = map["via"], !viaRaw.isEmpty {
                let chunks = viaRaw.split(separator: ";").map(String.init)
                for (idx, chunk) in chunks.enumerated() {
                    if let wp = parseLngLatNameTuple(chunk, fallbackName: "途经点 \(idx + 1)", isWgs84: isWgs84) {
                        wps.append(wp)
                    }
                }
            }
            return ImportedRoutePlan(
                sourceLabel: "高德分享路线",
                origin: origin,
                waypoints: deduplicateWaypoints(wps, origin: origin?.coordinate, destination: dest.coordinate),
                destination: dest,
                suggestedTravelMode: mapAmapModeString(map["mode"] ?? map["type"] ?? "")
            )
        }

        if let posRaw = map["position"], let coord = parseLngLat(posRaw, isWgs84: isWgs84) {
            let name = cleanLabel(map["name"] ?? "", fallback: "高德标记地点")
            return ImportedRoutePlan(
                sourceLabel: "高德位置链接",
                origin: nil,
                waypoints: [],
                destination: NavigationWaypoint(name: name, coordinate: coord),
                suggestedTravelMode: nil
            )
        }
        return nil
    }

    private static func parseNativeSchemeParams(_ map: [String: String]) -> ImportedRoutePlan? {
        let isWgs84 = (map["dev"]?.trimmingCharacters(in: .whitespacesAndNewlines) == "1")
            || (map["coordinate"]?.lowercased() == "wgs84")

        // Route plan with dlat/dlon or dest=lng,lat
        let destCoord: NavigationGeoPoint?
        if let dlat = map["dlat"], let dlon = map["dlon"] {
            destCoord = makeGcjCoordinate(latRaw: dlat, lngRaw: dlon, isWgs84: isWgs84)
        } else if let destRaw = map["dest"] {
            destCoord = parseLngLat(destRaw, isWgs84: isWgs84)
        } else {
            destCoord = nil
        }

        if let destCoord {
            let destName = cleanLabel(
                percentDecodeMulti(map["dname"] ?? map["destName"] ?? ""),
                fallback: "高德分享终点"
            )
            var origin: NavigationWaypoint?
            if let slat = map["slat"], let slon = map["slon"],
               let sCoord = makeGcjCoordinate(latRaw: slat, lngRaw: slon, isWgs84: isWgs84) {
                let sName = cleanLabel(percentDecodeMulti(map["sname"] ?? ""), fallback: "分享起点")
                origin = NavigationWaypoint(name: sName, coordinate: sCoord)
            } else if let startRaw = map["start"], let sCoord = parseLngLat(startRaw, isWgs84: isWgs84) {
                let sName = cleanLabel(percentDecodeMulti(map["startName"] ?? ""), fallback: "分享起点")
                origin = NavigationWaypoint(name: sName, coordinate: sCoord)
            }

            var wps: [NavigationWaypoint] = []
            if let vLats = map["vialats"], let vLons = map["vialons"], !vLats.isEmpty, !vLons.isEmpty {
                wps = parsePipeWaypoints(
                    latsRaw: vLats,
                    lonsRaw: vLons,
                    namesRaw: percentDecodeMulti(map["vianames"] ?? ""),
                    isWgs84: isWgs84
                )
            } else if let vlat = map["vlat"], let vlon = map["vlon"],
                      let vCoord = makeGcjCoordinate(latRaw: vlat, lngRaw: vlon, isWgs84: isWgs84) {
                let vName = cleanLabel(percentDecodeMulti(map["vname"] ?? ""), fallback: "途经点 1")
                wps.append(NavigationWaypoint(name: vName, coordinate: vCoord))
            }

            let mode = mapAmapModeCode(map["t"] ?? "") ?? mapAmapModeString(map["naviBy"] ?? map["mode"] ?? "")
            return ImportedRoutePlan(
                sourceLabel: "高德分享路线",
                origin: origin,
                waypoints: deduplicateWaypoints(wps, origin: origin?.coordinate, destination: destCoord),
                destination: NavigationWaypoint(name: destName, coordinate: destCoord),
                suggestedTravelMode: mode
            )
        }

        // Single POI `viewMap` / `viewReGeo` with `lat` & `lon`
        if let lat = map["lat"], let lon = map["lon"] ?? map["lng"],
           let coord = makeGcjCoordinate(latRaw: lat, lngRaw: lon, isWgs84: isWgs84) {
            let name = cleanLabel(percentDecodeMulti(map["poiname"] ?? map["name"] ?? ""), fallback: "高德分享位置")
            return ImportedRoutePlan(
                sourceLabel: "高德位置链接",
                origin: nil,
                waypoints: [],
                destination: NavigationWaypoint(name: name, coordinate: coord),
                suggestedTravelMode: nil
            )
        }
        return nil
    }

    // MARK: - GPX & KML File Importers

    /// Parses standard GPX or KML route/track XML files (WGS-84 converted to GCJ-02 for Amap routing).
    public static func parseRouteFile(data: Data, fileName: String = "") throws -> ImportedRoutePlan {
        guard !data.isEmpty else { throw ExternalRouteImportError.emptyInput }
        guard data.count <= maxImportFileBytes else { throw ExternalRouteImportError.fileTooLarge }
        guard var text = String(data: data, encoding: .utf8) else {
            throw ExternalRouteImportError.invalidFileFormat
        }
        if text.hasPrefix("\u{FEFF}") {
            text.removeFirst()
        }
        let lowerName = fileName.lowercased()
        let lowerPrefix = text.prefix(2048).lowercased()

        if lowerPrefix.contains("<gpx") || lowerName.hasSuffix(".gpx") {
            return try parseGPX(text, fallbackTitle: fileStem(fileName))
        }
        if lowerPrefix.contains("<kml") || lowerName.hasSuffix(".kml") {
            return try parseKML(text, fallbackTitle: fileStem(fileName))
        }
        throw ExternalRouteImportError.invalidFileFormat
    }

    public static func parseGPX(_ xml: String, fallbackTitle: String = "") throws -> ImportedRoutePlan {
        let routeTitle = firstTagValue(in: xml, tag: "name")
            .map { cleanLabel($0, fallback: fallbackTitle) }
            ?? fallbackTitle

        let rtePts = extractGpxPoints(in: xml, tag: "rtept")
        if rtePts.count >= 2 {
            return buildFilePlan(
                sourceLabel: "GPX 路线文件",
                points: rtePts,
                isDenseTrack: false,
                routeTitle: routeTitle
            )
        }

        let wpts = extractGpxPoints(in: xml, tag: "wpt")
        if wpts.count >= 2 {
            return buildFilePlan(
                sourceLabel: "GPX 路点文件",
                points: wpts,
                isDenseTrack: false,
                routeTitle: routeTitle
            )
        }

        let trkPts = extractGpxPoints(in: xml, tag: "trkpt")
        if trkPts.count >= 2 {
            return buildFilePlan(
                sourceLabel: "GPX 轨迹文件",
                points: trkPts,
                isDenseTrack: true,
                routeTitle: routeTitle
            )
        }

        if let single = wpts.first ?? rtePts.first ?? trkPts.first {
            let destName = single.name.isEmpty
                ? (routeTitle.isEmpty ? "GPX 目的地" : routeTitle)
                : single.name
            return ImportedRoutePlan(
                sourceLabel: "GPX 路点文件",
                origin: nil,
                waypoints: [],
                destination: NavigationWaypoint(name: destName, coordinate: single.coordinate),
                suggestedTravelMode: nil
            )
        }
        throw ExternalRouteImportError.noRouteData
    }

    public static func parseKML(_ xml: String, fallbackTitle: String = "") throws -> ImportedRoutePlan {
        let docTitle = firstTagValue(in: xml, tag: "name")
            .map { cleanLabel($0, fallback: fallbackTitle) }
            ?? fallbackTitle

        var pointPlacemarks: [NavigationWaypoint] = []
        var linePoints: [NavigationWaypoint] = []

        let pmPattern = #"<Placemark\b[^>]*>([\s\S]*?)</Placemark>"#
        if let pmRegex = try? NSRegularExpression(pattern: pmPattern, options: [.caseInsensitive]) {
            let nsRange = NSRange(xml.startIndex..<xml.endIndex, in: xml)
            for match in pmRegex.matches(in: xml, range: nsRange) {
                guard match.numberOfRanges >= 2,
                      let range = Range(match.range(at: 1), in: xml) else { continue }
                let body = String(xml[range])
                let pmName = firstTagValue(in: body, tag: "name").map { cleanLabel($0, fallback: "") } ?? ""

                if let ptCoordsStr = firstNestedTagValue(in: body, outerTag: "Point", innerTag: "coordinates"),
                   let pt = parseKmlCoordinates(ptCoordsStr).first {
                    pointPlacemarks.append(NavigationWaypoint(name: pmName, coordinate: pt))
                } else if let lineCoordsStr = firstNestedTagValue(in: body, outerTag: "LineString", innerTag: "coordinates") {
                    let pts = parseKmlCoordinates(lineCoordsStr)
                    for (idx, pt) in pts.enumerated() {
                        let name = idx == pts.count - 1 ? pmName : ""
                        linePoints.append(NavigationWaypoint(name: name, coordinate: pt))
                    }
                }
            }
        }

        if pointPlacemarks.count >= 2 {
            return buildFilePlan(
                sourceLabel: "KML 路线文件",
                points: pointPlacemarks,
                isDenseTrack: false,
                routeTitle: docTitle
            )
        }
        if linePoints.count >= 2 {
            return buildFilePlan(
                sourceLabel: "KML 轨迹文件",
                points: linePoints,
                isDenseTrack: true,
                routeTitle: docTitle
            )
        }
        if let single = pointPlacemarks.first ?? linePoints.first {
            let destName = single.name.isEmpty
                ? (docTitle.isEmpty ? "KML 目的地" : docTitle)
                : single.name
            return ImportedRoutePlan(
                sourceLabel: "KML 路点文件",
                origin: nil,
                waypoints: [],
                destination: NavigationWaypoint(name: destName, coordinate: single.coordinate),
                suggestedTravelMode: nil
            )
        }
        throw ExternalRouteImportError.noRouteData
    }

    private static func buildFilePlan(
        sourceLabel: String,
        points: [NavigationWaypoint],
        isDenseTrack: Bool,
        routeTitle: String
    ) -> ImportedRoutePlan {
        let first = points.first!
        let last = points.last!
        let origin = NavigationWaypoint(
            name: first.name.isEmpty ? "文件起点" : first.name,
            coordinate: first.coordinate
        )
        let destFallback = routeTitle.isEmpty ? "路线终点" : "\(routeTitle) 终点"
        let destination = NavigationWaypoint(
            name: last.name.isEmpty ? destFallback : last.name,
            coordinate: last.coordinate
        )

        let rawMiddle = points.count > 2 ? Array(points[1..<(points.count - 1)]) : []
        let selected: [NavigationWaypoint]
        if isDenseTrack || rawMiddle.count > AmapWebServiceClient.maxWaypoints {
            let cap = isDenseTrack ? maxTrackWaypoints : AmapWebServiceClient.maxWaypoints
            selected = selectSalientWaypoints(
                origin: origin.coordinate,
                interior: rawMiddle,
                destination: destination.coordinate,
                maxCount: cap,
                minDeviationMeters: isDenseTrack ? 80.0 : 0.0
            )
        } else {
            selected = rawMiddle
        }

        let deduped = deduplicateWaypoints(selected, origin: origin.coordinate, destination: destination.coordinate)
        return ImportedRoutePlan(
            sourceLabel: sourceLabel,
            origin: origin,
            waypoints: deduped,
            destination: destination,
            suggestedTravelMode: nil
        )
    }

    /// Selects up to `maxCount` salient interior waypoints using greedy max-cross-track-deviation RDP insertion,
    /// preserving original route order and major switchbacks/corners on long GPX/KML tracks.
    public static func selectSalientWaypoints(
        origin: NavigationGeoPoint,
        interior: [NavigationWaypoint],
        destination: NavigationGeoPoint,
        maxCount: Int,
        minDeviationMeters: Double = 80.0
    ) -> [NavigationWaypoint] {
        guard maxCount > 0, !interior.isEmpty else { return [] }
        // Uniformly cap candidate search pool to keep mobile runtime strictly linear on huge 10k+ track logs.
        let candidates: [NavigationWaypoint]
        if interior.count > 400 {
            var sampled: [NavigationWaypoint] = []
            sampled.reserveCapacity(400)
            let maxIdx = Double(interior.count - 1)
            for i in 0..<400 {
                let idx = min(interior.count - 1, Int((Double(i) / 399.0 * maxIdx).rounded()))
                sampled.append(interior[idx])
            }
            candidates = sampled
        } else {
            candidates = interior
        }

        // Full chain indices: 0 = origin, 1...candidates.count = candidates, candidates.count+1 = destination
        let coords = [origin] + candidates.map(\.coordinate) + [destination]
        var anchorIndices: [Int] = [0, coords.count - 1]
        let targetAnchors = min(coords.count, maxCount + 2)

        while anchorIndices.count < targetAnchors {
            var bestGlobalIdx: Int?
            var bestDeviation = -1.0

            for seg in 0..<(anchorIndices.count - 1) {
                let lo = anchorIndices[seg]
                let hi = anchorIndices[seg + 1]
                if hi - lo <= 1 { continue }
                let a = coords[lo]
                let b = coords[hi]
                for idx in (lo + 1)..<hi {
                    let pt = coords[idx]
                    // Avoid picking points clustered tightly next to already selected anchors
                    if GeoCoordMath.haversineMeters(pt, a) < 120.0 || GeoCoordMath.haversineMeters(pt, b) < 120.0 {
                        continue
                    }
                    let dev = GeoCoordMath.projectPointToSegment(p: pt, a: a, b: b).crossTrackMeters
                    if dev > bestDeviation {
                        bestDeviation = dev
                        bestGlobalIdx = idx
                    }
                }
            }

            guard let chosen = bestGlobalIdx, bestDeviation >= minDeviationMeters else {
                break
            }
            anchorIndices.append(chosen)
            anchorIndices.sort()
        }

        var result: [NavigationWaypoint] = []
        for idx in anchorIndices where idx > 0 && idx < coords.count - 1 {
            let wp = candidates[idx - 1]
            let label = wp.name.isEmpty ? "途经点 \(result.count + 1)" : wp.name
            result.append(NavigationWaypoint(name: label, coordinate: wp.coordinate))
        }
        return result
    }

    // MARK: - Low-Level Parsing Helpers

    private static func extractGpxPoints(in xml: String, tag: String) -> [NavigationWaypoint] {
        let fullPattern = "<\(tag)\\b([^>]*?)(?:/>|>([\\s\\S]*?)</\(tag)>)"
        guard let regex = try? NSRegularExpression(pattern: fullPattern, options: [.caseInsensitive]) else {
            return []
        }
        let nsRange = NSRange(xml.startIndex..<xml.endIndex, in: xml)
        var out: [NavigationWaypoint] = []
        for match in regex.matches(in: xml, range: nsRange) {
            guard match.numberOfRanges >= 2,
                  let attrRange = Range(match.range(at: 1), in: xml) else { continue }
            let attrs = String(xml[attrRange])
            guard let latRaw = extractXMLAttribute("lat", in: attrs),
                  let lonRaw = extractXMLAttribute("lon", in: attrs),
                  let coord = makeGcjCoordinate(latRaw: latRaw, lngRaw: lonRaw, isWgs84: true) else {
                continue
            }
            var name = ""
            if match.numberOfRanges >= 3, let bodyRange = Range(match.range(at: 2), in: xml) {
                let body = String(xml[bodyRange])
                if let rawName = firstTagValue(in: body, tag: "name") {
                    name = cleanLabel(rawName, fallback: "")
                }
            }
            out.append(NavigationWaypoint(name: name, coordinate: coord))
        }
        return out
    }

    private static func extractXMLAttribute(_ name: String, in attrs: String) -> String? {
        let pattern = "\\b\(name)\\s*=\\s*[\"']([^\"']+)[\"']"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let nsRange = NSRange(attrs.startIndex..<attrs.endIndex, in: attrs)
        guard let match = regex.firstMatch(in: attrs, range: nsRange),
              match.numberOfRanges >= 2,
              let valRange = Range(match.range(at: 1), in: attrs) else {
            return nil
        }
        return String(attrs[valRange]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func firstTagValue(in xml: String, tag: String) -> String? {
        let pattern = "<\(tag)\\b[^>]*>([\\s\\S]*?)</\(tag)>"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let nsRange = NSRange(xml.startIndex..<xml.endIndex, in: xml)
        guard let match = regex.firstMatch(in: xml, range: nsRange),
              match.numberOfRanges >= 2,
              let range = Range(match.range(at: 1), in: xml) else {
            return nil
        }
        return unescapeXML(String(xml[range]))
    }

    private static func firstNestedTagValue(in xml: String, outerTag: String, innerTag: String) -> String? {
        guard let outer = firstTagValueRaw(in: xml, tag: outerTag) else { return nil }
        return firstTagValue(in: outer, tag: innerTag)
    }

    private static func firstTagValueRaw(in xml: String, tag: String) -> String? {
        let pattern = "<\(tag)\\b[^>]*>([\\s\\S]*?)</\(tag)>"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let nsRange = NSRange(xml.startIndex..<xml.endIndex, in: xml)
        guard let match = regex.firstMatch(in: xml, range: nsRange),
              match.numberOfRanges >= 2,
              let range = Range(match.range(at: 1), in: xml) else {
            return nil
        }
        return String(xml[range])
    }

    private static func parseKmlCoordinates(_ raw: String) -> [NavigationGeoPoint] {
        let tokens = raw.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }
        var out: [NavigationGeoPoint] = []
        out.reserveCapacity(tokens.count)
        for token in tokens {
            let parts = token.split(separator: ",")
            guard parts.count >= 2,
                  let coord = makeGcjCoordinate(latRaw: String(parts[1]), lngRaw: String(parts[0]), isWgs84: true) else {
                continue
            }
            out.append(coord)
        }
        return out
    }

    private static func unescapeXML(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("<![CDATA[") && text.hasSuffix("]]>") {
            text = String(text.dropFirst(9).dropLast(3))
        }
        return text
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&#39;", with: "'")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func extractScheme(_ urlString: String) -> String {
        guard let range = urlString.range(of: "://") else { return "" }
        return String(urlString[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func extractHost(_ urlString: String) -> String {
        guard let schemeEnd = urlString.range(of: "://") else { return "" }
        let afterScheme = urlString[schemeEnd.upperBound...]
        let stopIdx = afterScheme.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? afterScheme.endIndex
        let authority = String(afterScheme[..<stopIdx])
        let noUser = authority.split(separator: "@").last.map(String.init) ?? authority
        let hostOnly = noUser.split(separator: ":").first.map(String.init) ?? noUser
        return hostOnly.lowercased()
    }

    private static func extractPath(_ urlString: String) -> String {
        guard let schemeEnd = urlString.range(of: "://") else { return "" }
        let afterScheme = urlString[schemeEnd.upperBound...]
        guard let slashIdx = afterScheme.firstIndex(of: "/") else { return "" }
        let afterSlash = afterScheme[slashIdx...]
        let endIdx = afterSlash.firstIndex(where: { $0 == "?" || $0 == "#" }) ?? afterSlash.endIndex
        return String(afterSlash[..<endIdx]).lowercased()
    }

    private static func sanitizedHTTPURL(from raw: String, relativeTo base: URL? = nil) -> URL? {
        if let direct = URL(string: raw, relativeTo: base)?.absoluteURL {
            return direct
        }
        var allowed = CharacterSet.urlQueryAllowed
        allowed.insert(charactersIn: ":/?#&=+%,.;()@!$'*-_~")
        allowed.remove(charactersIn: "[]|")
        let encoded = raw.addingPercentEncoding(withAllowedCharacters: allowed) ?? raw
        return URL(string: encoded, relativeTo: base)?.absoluteURL
    }

    private static func rawQueryItems(from urlString: String) -> [(String, String)] {
        var queryStrings: [String] = []
        let hashIdx = urlString.firstIndex(of: "#")
        let beforeHash = hashIdx.map { String(urlString[..<$0]) } ?? urlString
        if let qIdx = beforeHash.firstIndex(of: "?") {
            let q = String(beforeHash[beforeHash.index(after: qIdx)...])
            if !q.isEmpty { queryStrings.append(q) }
        }
        if let hashIdx {
            let frag = String(urlString[urlString.index(after: hashIdx)...])
            if let qIdx = frag.firstIndex(of: "?") {
                let q = String(frag[frag.index(after: qIdx)...])
                if !q.isEmpty { queryStrings.append(q) }
            }
        }
        var items: [(String, String)] = []
        for qs in queryStrings {
            for pair in qs.split(separator: "&") {
                if let eq = pair.firstIndex(of: "=") {
                    let k = percentDecodeOnce(String(pair[..<eq]))
                    let v = String(pair[pair.index(after: eq)...])
                    items.append((k, v))
                }
            }
        }
        return items
    }

    private static func decodedQueryMap(from rawItems: [(String, String)]) -> [String: String] {
        var map: [String: String] = [:]
        for (k, v) in rawItems where map[k] == nil {
            map[k] = percentDecodeOnce(v)
        }
        return map
    }

    private static func percentDecodeOnce(_ raw: String) -> String {
        let plusReplaced = raw.replacingOccurrences(of: "+", with: " ")
        return plusReplaced.removingPercentEncoding ?? plusReplaced
    }

    private static func percentDecodeMulti(_ raw: String) -> String {
        var cur = raw
        for _ in 0..<3 {
            let next = percentDecodeOnce(cur)
            if next == cur { break }
            cur = next
        }
        return cur
    }

    private static func parsePipeWaypoints(
        latsRaw: String,
        lonsRaw: String,
        namesRaw: String,
        isWgs84: Bool
    ) -> [NavigationWaypoint] {
        let lats = latsRaw.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        let lons = lonsRaw.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        let names = namesRaw.isEmpty
            ? []
            : namesRaw.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        let count = min(lats.count, lons.count)
        guard count > 0 else { return [] }

        var out: [NavigationWaypoint] = []
        out.reserveCapacity(min(count, AmapWebServiceClient.maxWaypoints))
        for i in 0..<count {
            guard let coord = makeGcjCoordinate(latRaw: lats[i], lngRaw: lons[i], isWgs84: isWgs84) else { continue }
            let rawName = i < names.count ? percentDecodeMulti(names[i]) : ""
            let name = cleanLabel(rawName, fallback: "途经点 \(out.count + 1)")
            out.append(NavigationWaypoint(name: name, coordinate: coord))
        }
        return out
    }

    private static func parseLngLat(_ raw: String, isWgs84: Bool) -> NavigationGeoPoint? {
        let parts = raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard parts.count >= 2 else { return nil }
        return makeGcjCoordinate(latRaw: parts[1], lngRaw: parts[0], isWgs84: isWgs84)
    }

    private static func parseLngLatNameTuple(
        _ raw: String,
        fallbackName: String,
        isWgs84: Bool
    ) -> NavigationWaypoint? {
        let parts = raw.split(separator: ",", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 2,
              let coord = makeGcjCoordinate(latRaw: parts[1], lngRaw: parts[0], isWgs84: isWgs84) else {
            return nil
        }
        let rawName = parts.count >= 3 ? percentDecodeMulti(parts[2]) : ""
        return NavigationWaypoint(name: cleanLabel(rawName, fallback: fallbackName), coordinate: coord)
    }

    private static func makeGcjCoordinate(latRaw: String, lngRaw: String, isWgs84: Bool) -> NavigationGeoPoint? {
        guard let lat = Double(latRaw.trimmingCharacters(in: .whitespacesAndNewlines)),
              let lng = Double(lngRaw.trimmingCharacters(in: .whitespacesAndNewlines)),
              lat.isFinite, lng.isFinite,
              abs(lat) <= 90.0, abs(lng) <= 180.0,
              !(abs(lat) < 1e-5 && abs(lng) < 1e-5) else {
            return nil
        }
        let pt = NavigationGeoPoint(latitude: lat, longitude: lng)
        return isWgs84 ? GeoCoordMath.wgs84ToGcj02(pt) : pt
    }

    private static func makeGcjCoordinateFlexible(
        firstRaw: String,
        secondRaw: String,
        expectLatFirst: Bool,
        isWgs84: Bool
    ) -> NavigationGeoPoint? {
        guard let a = Double(firstRaw.trimmingCharacters(in: .whitespacesAndNewlines)),
              let b = Double(secondRaw.trimmingCharacters(in: .whitespacesAndNewlines)),
              a.isFinite, b.isFinite else {
            return nil
        }
        let lat: Double
        let lng: Double
        if expectLatFirst {
            if abs(a) > 90.0 && abs(b) <= 90.0 {
                lat = b
                lng = a
            } else {
                lat = a
                lng = b
            }
        } else {
            if abs(b) > 90.0 && abs(a) <= 90.0 {
                lat = a
                lng = b
            } else {
                lat = b
                lng = a
            }
        }
        guard abs(lat) <= 90.0, abs(lng) <= 180.0, !(abs(lat) < 1e-5 && abs(lng) < 1e-5) else {
            return nil
        }
        let pt = NavigationGeoPoint(latitude: lat, longitude: lng)
        return isWgs84 ? GeoCoordMath.wgs84ToGcj02(pt) : pt
    }

    private static func deduplicateWaypoints(
        _ raw: [NavigationWaypoint],
        origin: NavigationGeoPoint?,
        destination: NavigationGeoPoint
    ) -> [NavigationWaypoint] {
        var out: [NavigationWaypoint] = []
        out.reserveCapacity(min(raw.count, AmapWebServiceClient.maxWaypoints))
        var prev = origin
        for wp in raw {
            if out.count >= AmapWebServiceClient.maxWaypoints { break }
            if let p = prev, GeoCoordMath.haversineMeters(p, wp.coordinate) < 25.0 { continue }
            if GeoCoordMath.haversineMeters(wp.coordinate, destination) < 25.0 { continue }
            out.append(wp)
            prev = wp.coordinate
        }
        return out
    }

    private static func mapAmapModeCode(_ code: String) -> NavigationTravelMode? {
        switch code.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "12": return .electrobike
        case "3": return .bicycling
        case "0", "11": return .motorcycle
        default: return nil
        }
    }

    private static func mapAmapModeString(_ raw: String) -> NavigationTravelMode? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "ebike", "electrobike", "elebike": return .electrobike
        case "ride", "bike", "bicycle", "bicycling": return .bicycling
        case "car", "drive", "driving", "motor", "motorcycle": return .motorcycle
        default: return nil
        }
    }

    private static func cleanLabel(_ raw: String, fallback: String) -> String {
        let trimmed = raw
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return fallback }
        return String(trimmed.prefix(48))
    }

    private static func fileStem(_ fileName: String) -> String {
        let base = URL(fileURLWithPath: fileName).deletingPathExtension().lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return base.isEmpty ? "" : String(base.prefix(40))
    }
}
