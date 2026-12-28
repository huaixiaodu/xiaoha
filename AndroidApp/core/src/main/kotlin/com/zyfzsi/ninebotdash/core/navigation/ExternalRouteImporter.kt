// Copyright (c) 2026 Fancy (zyfzsi) <https://github.com/zyfzsi/NinebotDash>
// SPDX-License-Identifier: GPL-3.0-only
// Licensed under the GNU General Public License v3.0 with additional terms under Section 7 (see NOTICE).

package com.zyfzsi.ninebotdash.core.navigation

import java.io.ByteArrayOutputStream
import java.io.IOException
import java.net.HttpURLConnection
import java.net.SocketTimeoutException
import java.net.URI
import java.net.URL
import java.net.URLDecoder
import java.nio.charset.StandardCharsets
import kotlin.math.abs
import kotlin.math.min
import kotlin.math.roundToInt

class ExternalRouteImportException(
    val code: String,
    override val message: String
) : Exception(message) {
    val diagnosticCategory: String
        get() = code.filter { it in 'a'..'z' || it in 'A'..'Z' || it in '0'..'9' || it == '_' }
            .ifEmpty { "import_error" }
}

/**
 * Pure Kotlin JVM external route importer supporting Amap share links (short & long URLs) and GPX/KML files.
 * Zero third-party dependencies; algorithmic twin of Swift `ExternalRouteImporter.swift`.
 */
class ExternalRouteImporter(
    private val timeoutMs: Int = 10_000,
    private val customHopFetcher: ((String) -> HopResponse)? = null
) {
    data class HopResponse(
        val statusCode: Int,
        val locationHeader: String? = null,
        val bodyText: String? = null
    )

    companion object {
        const val MAX_IMPORT_FILE_BYTES = 4 * 1024 * 1024
        const val MAX_REDIRECT_HOPS = 5
        const val MAX_BODY_READ_BYTES = 64 * 1024
        const val MAX_TRACK_WAYPOINTS = 14

        private const val MOBILE_USER_AGENT =
            "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"

        private val URL_EXTRACT_REGEX = Regex(
            """(?:https?://|amapuri://|iosamap://|androidamap://|ninebotdash://)[^\s<>"'\u3000-\u303F\uFF00-\uFFEF]+""",
            RegexOption.IGNORE_CASE
        )

        private val HTML_AMAP_URL_REGEX = Regex(
            """(?:https?://(?:wb|m|www|ditu|uri)\.amap\.com/[^\s"'<>\\]+|(?:amapuri|iosamap|androidamap)://[^\s"'<>\\]+)""",
            RegexOption.IGNORE_CASE
        )

        private val PLACEMARK_REGEX = Regex(
            """<Placemark\b[^>]*>([\s\S]*?)</Placemark>""",
            RegexOption.IGNORE_CASE
        )

        /** Strict SSRF allowlist: only official Amap / Gaode domains are ever fetched during short-link resolution. */
        fun isAllowedAmapHost(rawHost: String?): Boolean {
            val host = rawHost?.trim()?.trimEnd('.')?.lowercase().orEmpty()
            if (host.isEmpty()) return false
            return host == "amap.com" ||
                host.endsWith(".amap.com") ||
                host == "gaode.com" ||
                host.endsWith(".gaode.com")
        }

        fun looksLikeExternalRouteLink(text: String): Boolean = extractSupportedUrl(text) != null

        /** Extracts the first supported Amap HTTP(S)/URI or `ninebotdash://import` URL from raw share text. */
        fun extractSupportedUrl(rawText: String): String? {
            val trimmed = rawText.trim()
            if (trimmed.isEmpty()) return null
            for (match in URL_EXTRACT_REGEX.findAll(trimmed)) {
                var token = match.value
                if (!token.contains('?')) {
                    val firstNonAscii = token.indexOfFirst { it.code > 0x7F }
                    if (firstNonAscii > 0) token = token.substring(0, firstNonAscii)
                }
                while (token.isNotEmpty() && token.last() in ".,;:!?)】》」』'\"`") {
                    if (token.last() == ')') {
                        val opens = token.count { it == '(' }
                        val closes = token.count { it == ')' }
                        if (opens >= closes) break
                    }
                    token = token.dropLast(1)
                }
                val scheme = extractScheme(token)
                if (scheme == "ninebotdash") {
                    val items = rawQueryItems(token)
                    val wrapped = items.firstOrNull { it.first == "url" || it.first == "link" || it.first == "text" }?.second
                    if (!wrapped.isNullOrEmpty()) {
                        extractSupportedUrl(percentDecodeOnce(wrapped))?.let { return it }
                    }
                    continue
                }
                if (scheme == "amapuri" || scheme == "iosamap" || scheme == "androidamap") {
                    return token
                }
                if ((scheme == "http" || scheme == "https") && isAllowedAmapHost(extractHost(token))) {
                    return token
                }
            }
            return null
        }

        // MARK: - Pure Offline URL Parsers

        fun parseUrl(urlString: String): ImportedRoutePlan? = parseUrlInternal(urlString, 0)

        private fun parseUrlInternal(urlString: String, depth: Int): ImportedRoutePlan? {
            if (depth > 3) return null
            val scheme = extractScheme(urlString)
            val host = extractHost(urlString)
            val path = extractPath(urlString)
            val rawItems = rawQueryItems(urlString)
            val decodedMap = decodedQueryMap(rawItems)

            // 0. Unwrap nested `mo=` / `android=` / `ios=` parameters on `m.amap.com/callAPP`
            decodedMap["mo"]?.takeIf { it.isNotEmpty() }?.let { moRaw ->
                parseUrlInternal(moRaw, depth + 1)?.let { return it }
            }
            decodedMap["android"]?.takeIf { it.isNotEmpty() }?.let { androidRaw ->
                val synthetic = if (androidRaw.contains("://")) {
                    androidRaw
                } else {
                    androidRaw.replaceFirst("?", "://path?")
                }
                parseUrlInternal(synthetic, depth + 1)?.let { return it }
            }
            decodedMap["ios"]?.takeIf { it.isNotEmpty() }?.let { iosRaw ->
                val synthetic = if (iosRaw.contains("://")) iosRaw else "iosamap://$iosRaw"
                parseUrlInternal(synthetic, depth + 1)?.let { return it }
            }

            // 1. `wb.amap.com/?r=...` / `m.amap.com/?r=...`
            rawItems.firstOrNull { it.first == "r" }?.second?.takeIf { it.isNotEmpty() }?.let { rRaw ->
                parseWbRouteParam(percentDecodeOnce(rRaw))?.let { return it }
            }

            // 2. `wb.amap.com/?p=POIID,lat,lng,name,...` or `?q=lat,lng,name`
            rawItems.firstOrNull { it.first == "p" }?.second?.takeIf { it.isNotEmpty() }?.let { pRaw ->
                parseWbPointParam(percentDecodeOnce(pRaw), hasPoiIdPrefix = true)?.let { return it }
            }
            rawItems.firstOrNull { it.first == "q" }?.second?.takeIf { it.isNotEmpty() }?.let { qRaw ->
                parseWbPointParam(percentDecodeOnce(qRaw), hasPoiIdPrefix = false)?.let { return it }
            }

            // 3. `amap.com/dir` / `ditu.amap.com/dir`
            parseWebDirParams(decodedMap)?.let { return it }

            // 4. `uri.amap.com/navigation` or `uri.amap.com/marker`
            if (host.contains("uri.amap.com") || path.contains("/navigation") || path.contains("/marker")) {
                parseUriAmapParams(decodedMap)?.let { return it }
            }

            // 5. `amapuri://`, `iosamap://`, `androidamap://`, `m.amap.com/navi`
            if (scheme == "amapuri" || scheme == "iosamap" || scheme == "androidamap" ||
                path.contains("/navi") || decodedMap.containsKey("dlat") || decodedMap.containsKey("dest")
            ) {
                parseNativeSchemeParams(decodedMap)?.let { return it }
            }

            return parseUriAmapParams(decodedMap) ?: parseNativeSchemeParams(decodedMap)
        }

        fun parseEmbeddedUrlsFromHtml(html: String): ImportedRoutePlan? {
            val normalized = html.replace("&amp;", "&").replace("\\/", "/")
            for (match in HTML_AMAP_URL_REGEX.findAll(normalized)) {
                parseUrl(match.value)?.let { return it }
            }
            return null
        }

        /**
         * Parses Amap `wb.amap.com/?r=...` 16-field comma-separated payload.
         * Verified field layout:
         * `[0]=slat, [1]=slon, [2]=sname, [3]=dlat, [4]=dlon, [5]=dname, [6]=m, [7]=t, [8]=dev,`
         * `[9]=legacyVlat, [10]=legacyVlon, [11]=legacyVname, [12]=token,`
         * `[13]=vialats (|), [14]=vialons (|), [15]=vianames (|)`
         */
        fun parseWbRouteParam(rValue: String): ImportedRoutePlan? {
            val fields = rValue.split(',')
            if (fields.size < 6) return null
            val isWgs84 = fields.size > 8 && fields[8].trim() == "1"

            val destCoord = makeGcjCoordinate(fields[3], fields[4], isWgs84) ?: return null
            val destName = cleanLabel(percentDecodeMulti(fields[5]), "高德分享终点")

            val origin = makeGcjCoordinate(fields[0], fields[1], isWgs84)?.let { coord ->
                NavigationWaypoint(cleanLabel(percentDecodeMulti(fields[2]), "分享起点"), coord)
            }

            var waypoints = emptyList<NavigationWaypoint>()
            if (fields.size >= 15) {
                val latStr = percentDecodeOnce(fields[13])
                val lonStr = percentDecodeOnce(fields[14])
                val nameStr = if (fields.size >= 16) percentDecodeMulti(fields[15]) else ""
                waypoints = parsePipeWaypoints(latStr, lonStr, nameStr, isWgs84)
            }
            if (waypoints.isEmpty() && fields.size >= 11) {
                makeGcjCoordinate(fields[9], fields[10], isWgs84)?.let { coord ->
                    val wpName = if (fields.size >= 12) cleanLabel(percentDecodeMulti(fields[11]), "途经点 1") else "途经点 1"
                    waypoints = listOf(NavigationWaypoint(wpName, coord))
                }
            }

            val modeCode = if (fields.size > 7) fields[7].trim() else ""
            val suggested = mapAmapModeCode(modeCode)
            val deduped = deduplicateWaypoints(waypoints, origin?.coordinate, destCoord)

            return ImportedRoutePlan(
                sourceLabel = "高德分享路线",
                origin = origin,
                waypoints = deduped,
                destination = NavigationWaypoint(destName, destCoord),
                suggestedTravelMode = suggested
            )
        }

        private fun parseWbPointParam(value: String, hasPoiIdPrefix: Boolean): ImportedRoutePlan? {
            val fields = value.split(',')
            val latIdx = if (hasPoiIdPrefix) 1 else 0
            val lonIdx = if (hasPoiIdPrefix) 2 else 1
            val nameIdx = if (hasPoiIdPrefix) 3 else 2
            if (fields.size <= lonIdx) return null
            val coord = makeGcjCoordinateFlexible(fields[latIdx], fields[lonIdx], expectLatFirst = true, isWgs84 = false)
                ?: return null
            val rawName = if (fields.size > nameIdx) percentDecodeMulti(fields[nameIdx]) else ""
            return ImportedRoutePlan(
                sourceLabel = "高德位置链接",
                origin = null,
                waypoints = emptyList(),
                destination = NavigationWaypoint(cleanLabel(rawName, "高德分享位置"), coord),
                suggestedTravelMode = null
            )
        }

        private fun parseWebDirParams(map: Map<String, String>): ImportedRoutePlan? {
            val toLngLat = map["to[lnglat]"] ?: return null
            val destCoord = parseLngLat(toLngLat, isWgs84 = false) ?: return null
            val destName = cleanLabel(map["to[name]"].orEmpty(), "高德分享终点")

            val origin = map["from[lnglat]"]?.let { parseLngLat(it, isWgs84 = false) }?.let { coord ->
                NavigationWaypoint(cleanLabel(map["from[name]"].orEmpty(), "分享起点"), coord)
            }

            val indexed = ArrayList<Pair<Int, NavigationWaypoint>>()
            for ((k, v) in map) {
                if (!k.startsWith("via[") || !k.endsWith("][lnglat]")) continue
                val idxStr = k.substring(4, k.length - 9)
                val idx = idxStr.toIntOrNull() ?: continue
                val coord = parseLngLat(v, isWgs84 = false) ?: continue
                val name = cleanLabel(map["via[$idx][name]"].orEmpty(), "途经点 ${idx + 1}")
                indexed.add(idx to NavigationWaypoint(name, coord))
            }
            indexed.sortBy { it.first }
            val waypoints = deduplicateWaypoints(indexed.map { it.second }, origin?.coordinate, destCoord)

            return ImportedRoutePlan(
                sourceLabel = "高德网页路线",
                origin = origin,
                waypoints = waypoints,
                destination = NavigationWaypoint(destName, destCoord),
                suggestedTravelMode = mapAmapModeString(map["type"] ?: map["mode"] ?: "")
            )
        }

        private fun parseUriAmapParams(map: Map<String, String>): ImportedRoutePlan? {
            val isWgs84 = map["coordinate"]?.lowercase() == "wgs84"
            val toRaw = map["to"]
            if (toRaw != null) {
                val dest = parseLngLatNameTuple(toRaw, "高德分享终点", isWgs84) ?: return null
                val origin = map["from"]?.let { parseLngLatNameTuple(it, "分享起点", isWgs84) }
                val wps = ArrayList<NavigationWaypoint>()
                map["via"]?.takeIf { it.isNotEmpty() }?.split(';')?.forEachIndexed { idx, chunk ->
                    parseLngLatNameTuple(chunk, "途经点 ${idx + 1}", isWgs84)?.let { wps.add(it) }
                }
                return ImportedRoutePlan(
                    sourceLabel = "高德分享路线",
                    origin = origin,
                    waypoints = deduplicateWaypoints(wps, origin?.coordinate, dest.coordinate),
                    destination = dest,
                    suggestedTravelMode = mapAmapModeString(map["mode"] ?: map["type"] ?: "")
                )
            }

            val posRaw = map["position"]
            if (posRaw != null) {
                val coord = parseLngLat(posRaw, isWgs84) ?: return null
                return ImportedRoutePlan(
                    sourceLabel = "高德位置链接",
                    origin = null,
                    waypoints = emptyList(),
                    destination = NavigationWaypoint(cleanLabel(map["name"].orEmpty(), "高德标记地点"), coord),
                    suggestedTravelMode = null
                )
            }
            return null
        }

        private fun parseNativeSchemeParams(map: Map<String, String>): ImportedRoutePlan? {
            val isWgs84 = map["dev"]?.trim() == "1" || map["coordinate"]?.lowercase() == "wgs84"

            val destCoord = when {
                map["dlat"] != null && map["dlon"] != null ->
                    makeGcjCoordinate(map["dlat"]!!, map["dlon"]!!, isWgs84)
                map["dest"] != null ->
                    parseLngLat(map["dest"]!!, isWgs84)
                else -> null
            }

            if (destCoord != null) {
                val destName = cleanLabel(
                    percentDecodeMulti(map["dname"] ?: map["destName"] ?: ""),
                    "高德分享终点"
                )
                val origin = when {
                    map["slat"] != null && map["slon"] != null ->
                        makeGcjCoordinate(map["slat"]!!, map["slon"]!!, isWgs84)?.let { coord ->
                            NavigationWaypoint(cleanLabel(percentDecodeMulti(map["sname"].orEmpty()), "分享起点"), coord)
                        }
                    map["start"] != null ->
                        parseLngLat(map["start"]!!, isWgs84)?.let { coord ->
                            NavigationWaypoint(cleanLabel(percentDecodeMulti(map["startName"].orEmpty()), "分享起点"), coord)
                        }
                    else -> null
                }

                val wps = when {
                    !map["vialats"].isNullOrEmpty() && !map["vialons"].isNullOrEmpty() ->
                        parsePipeWaypoints(
                            map["vialats"]!!,
                            map["vialons"]!!,
                            percentDecodeMulti(map["vianames"].orEmpty()),
                            isWgs84
                        )
                    map["vlat"] != null && map["vlon"] != null ->
                        makeGcjCoordinate(map["vlat"]!!, map["vlon"]!!, isWgs84)?.let { coord ->
                            listOf(NavigationWaypoint(cleanLabel(percentDecodeMulti(map["vname"].orEmpty()), "途经点 1"), coord))
                        } ?: emptyList()
                    else -> emptyList()
                }

                val mode = mapAmapModeCode(map["t"].orEmpty()) ?: mapAmapModeString(map["naviBy"] ?: map["mode"] ?: "")
                return ImportedRoutePlan(
                    sourceLabel = "高德分享路线",
                    origin = origin,
                    waypoints = deduplicateWaypoints(wps, origin?.coordinate, destCoord),
                    destination = NavigationWaypoint(destName, destCoord),
                    suggestedTravelMode = mode
                )
            }

            val lat = map["lat"]
            val lon = map["lon"] ?: map["lng"]
            if (lat != null && lon != null) {
                val coord = makeGcjCoordinate(lat, lon, isWgs84) ?: return null
                val name = cleanLabel(percentDecodeMulti(map["poiname"] ?: map["name"] ?: ""), "高德分享位置")
                return ImportedRoutePlan(
                    sourceLabel = "高德位置链接",
                    origin = null,
                    waypoints = emptyList(),
                    destination = NavigationWaypoint(name, coord),
                    suggestedTravelMode = null
                )
            }
            return null
        }

        // MARK: - GPX & KML File Importers

        fun parseRouteFile(data: ByteArray, fileName: String = ""): ImportedRoutePlan {
            if (data.isEmpty()) {
                throw ExternalRouteImportException("empty_input", "请先粘贴高德路线链接或选择 GPX / KML 文件")
            }
            if (data.size > MAX_IMPORT_FILE_BYTES) {
                throw ExternalRouteImportException("file_too_large", "路线文件超过 4 MB 大小上限，请精简后重试")
            }
            var text = String(data, StandardCharsets.UTF_8)
            if (text.startsWith("\uFEFF")) {
                text = text.substring(1)
            }
            val lowerName = fileName.lowercase()
            val lowerPrefix = text.take(2048).lowercase()
            return when {
                lowerPrefix.contains("<gpx") || lowerName.endsWith(".gpx") -> parseGpx(text, fileStem(fileName))
                lowerPrefix.contains("<kml") || lowerName.endsWith(".kml") -> parseKml(text, fileStem(fileName))
                else -> throw ExternalRouteImportException("invalid_file_format", "无法解析该路线文件，请确认是标准 GPX 或 KML 文件")
            }
        }

        fun parseGpx(xml: String, fallbackTitle: String = ""): ImportedRoutePlan {
            val routeTitle = firstTagValue(xml, "name")?.let { cleanLabel(it, fallbackTitle) } ?: fallbackTitle

            val rtePts = extractGpxPoints(xml, "rtept")
            if (rtePts.size >= 2) {
                return buildFilePlan("GPX 路线文件", rtePts, isDenseTrack = false, routeTitle = routeTitle)
            }

            val wpts = extractGpxPoints(xml, "wpt")
            if (wpts.size >= 2) {
                return buildFilePlan("GPX 路点文件", wpts, isDenseTrack = false, routeTitle = routeTitle)
            }

            val trkPts = extractGpxPoints(xml, "trkpt")
            if (trkPts.size >= 2) {
                return buildFilePlan("GPX 轨迹文件", trkPts, isDenseTrack = true, routeTitle = routeTitle)
            }

            val single = wpts.firstOrNull() ?: rtePts.firstOrNull() ?: trkPts.firstOrNull()
                ?: throw ExternalRouteImportException("no_route_data", "该链接或文件中未找到可用的目的地与坐标信息")
            val destName = single.name.ifEmpty { routeTitle.ifEmpty { "GPX 目的地" } }
            return ImportedRoutePlan(
                sourceLabel = "GPX 路点文件",
                origin = null,
                waypoints = emptyList(),
                destination = NavigationWaypoint(destName, single.coordinate),
                suggestedTravelMode = null
            )
        }

        fun parseKml(xml: String, fallbackTitle: String = ""): ImportedRoutePlan {
            val docTitle = firstTagValue(xml, "name")?.let { cleanLabel(it, fallbackTitle) } ?: fallbackTitle
            val pointPlacemarks = ArrayList<NavigationWaypoint>()
            val linePoints = ArrayList<NavigationWaypoint>()

            for (match in PLACEMARK_REGEX.findAll(xml)) {
                val body = match.groupValues[1]
                val pmName = firstTagValue(body, "name")?.let { cleanLabel(it, "") } ?: ""
                val ptCoordsStr = firstNestedTagValue(body, "Point", "coordinates")
                if (ptCoordsStr != null) {
                    val pt = parseKmlCoordinates(ptCoordsStr).firstOrNull()
                    if (pt != null) {
                        pointPlacemarks.add(NavigationWaypoint(pmName, pt))
                        continue
                    }
                }
                val lineCoordsStr = firstNestedTagValue(body, "LineString", "coordinates")
                if (lineCoordsStr != null) {
                    val pts = parseKmlCoordinates(lineCoordsStr)
                    pts.forEachIndexed { idx, pt ->
                        linePoints.add(NavigationWaypoint(if (idx == pts.lastIndex) pmName else "", pt))
                    }
                }
            }

            if (pointPlacemarks.size >= 2) {
                return buildFilePlan("KML 路线文件", pointPlacemarks, isDenseTrack = false, routeTitle = docTitle)
            }
            if (linePoints.size >= 2) {
                return buildFilePlan("KML 轨迹文件", linePoints, isDenseTrack = true, routeTitle = docTitle)
            }
            val single = pointPlacemarks.firstOrNull() ?: linePoints.firstOrNull()
                ?: throw ExternalRouteImportException("no_route_data", "该链接或文件中未找到可用的目的地与坐标信息")
            val destName = single.name.ifEmpty { docTitle.ifEmpty { "KML 目的地" } }
            return ImportedRoutePlan(
                sourceLabel = "KML 路点文件",
                origin = null,
                waypoints = emptyList(),
                destination = NavigationWaypoint(destName, single.coordinate),
                suggestedTravelMode = null
            )
        }

        private fun buildFilePlan(
            sourceLabel: String,
            points: List<NavigationWaypoint>,
            isDenseTrack: Boolean,
            routeTitle: String
        ): ImportedRoutePlan {
            val first = points.first()
            val last = points.last()
            val origin = NavigationWaypoint(first.name.ifEmpty { "文件起点" }, first.coordinate)
            val destFallback = if (routeTitle.isEmpty()) "路线终点" else "$routeTitle 终点"
            val destination = NavigationWaypoint(last.name.ifEmpty { destFallback }, last.coordinate)

            val rawMiddle = if (points.size > 2) points.subList(1, points.lastIndex) else emptyList()
            val selected = if (isDenseTrack || rawMiddle.size > AmapWebServiceClient.MAX_WAYPOINTS) {
                val cap = if (isDenseTrack) MAX_TRACK_WAYPOINTS else AmapWebServiceClient.MAX_WAYPOINTS
                selectSalientWaypoints(
                    origin = origin.coordinate,
                    interior = rawMiddle,
                    destination = destination.coordinate,
                    maxCount = cap,
                    minDeviationMeters = if (isDenseTrack) 80.0 else 0.0
                )
            } else {
                rawMiddle
            }

            return ImportedRoutePlan(
                sourceLabel = sourceLabel,
                origin = origin,
                waypoints = deduplicateWaypoints(selected, origin.coordinate, destination.coordinate),
                destination = destination,
                suggestedTravelMode = null
            )
        }

        /**
         * Selects up to `maxCount` salient interior waypoints using greedy max-cross-track-deviation RDP insertion,
         * preserving original route order and major switchbacks/corners on long GPX/KML tracks.
         */
        fun selectSalientWaypoints(
            origin: NavigationGeoPoint,
            interior: List<NavigationWaypoint>,
            destination: NavigationGeoPoint,
            maxCount: Int,
            minDeviationMeters: Double = 80.0
        ): List<NavigationWaypoint> {
            if (maxCount <= 0 || interior.isEmpty()) return emptyList()
            val candidates = if (interior.size > 400) {
                val sampled = ArrayList<NavigationWaypoint>(400)
                val maxIdx = (interior.size - 1).toDouble()
                for (i in 0 until 400) {
                    val idx = min(interior.lastIndex, (i / 399.0 * maxIdx).roundToInt())
                    sampled.add(interior[idx])
                }
                sampled
            } else {
                interior
            }

            val coords = ArrayList<NavigationGeoPoint>(candidates.size + 2)
            coords.add(origin)
            for (wp in candidates) coords.add(wp.coordinate)
            coords.add(destination)

            val anchorIndices = ArrayList<Int>(min(coords.size, maxCount + 2))
            anchorIndices.add(0)
            anchorIndices.add(coords.lastIndex)
            val targetAnchors = min(coords.size, maxCount + 2)

            while (anchorIndices.size < targetAnchors) {
                var bestGlobalIdx: Int? = null
                var bestDeviation = -1.0

                for (seg in 0 until anchorIndices.size - 1) {
                    val lo = anchorIndices[seg]
                    val hi = anchorIndices[seg + 1]
                    if (hi - lo <= 1) continue
                    val a = coords[lo]
                    val b = coords[hi]
                    for (idx in (lo + 1) until hi) {
                        val pt = coords[idx]
                        if (GeoCoordMath.haversineMeters(pt, a) < 120.0 ||
                            GeoCoordMath.haversineMeters(pt, b) < 120.0
                        ) {
                            continue
                        }
                        val dev = GeoCoordMath.projectPointToSegment(pt, a, b).crossTrackMeters
                        if (dev > bestDeviation) {
                            bestDeviation = dev
                            bestGlobalIdx = idx
                        }
                    }
                }

                val chosen = bestGlobalIdx
                if (chosen == null || bestDeviation < minDeviationMeters) break
                anchorIndices.add(chosen)
                anchorIndices.sort()
            }

            val result = ArrayList<NavigationWaypoint>()
            for (idx in anchorIndices) {
                if (idx <= 0 || idx >= coords.lastIndex) continue
                val wp = candidates[idx - 1]
                val label = wp.name.ifEmpty { "途经点 ${result.size + 1}" }
                result.add(NavigationWaypoint(label, wp.coordinate))
            }
            return result
        }

        // MARK: - Helpers

        private fun extractGpxPoints(xml: String, tag: String): List<NavigationWaypoint> {
            val regex = Regex("""<$tag\b([^>]*?)(?:/>|>([\s\S]*?)</$tag>)""", RegexOption.IGNORE_CASE)
            val out = ArrayList<NavigationWaypoint>()
            for (match in regex.findAll(xml)) {
                val attrs = match.groupValues[1]
                val latRaw = extractXmlAttribute("lat", attrs) ?: continue
                val lonRaw = extractXmlAttribute("lon", attrs) ?: continue
                val coord = makeGcjCoordinate(latRaw, lonRaw, isWgs84 = true) ?: continue
                val body = match.groupValues.getOrNull(2).orEmpty()
                val name = firstTagValue(body, "name")?.let { cleanLabel(it, "") } ?: ""
                out.add(NavigationWaypoint(name, coord))
            }
            return out
        }

        private fun extractXmlAttribute(name: String, attrs: String): String? {
            val regex = Regex("""\b$name\s*=\s*["']([^"']+)["']""", RegexOption.IGNORE_CASE)
            return regex.find(attrs)?.groupValues?.getOrNull(1)?.trim()
        }

        private fun firstTagValue(xml: String, tag: String): String? {
            val regex = Regex("""<$tag\b[^>]*>([\s\S]*?)</$tag>""", RegexOption.IGNORE_CASE)
            val raw = regex.find(xml)?.groupValues?.getOrNull(1) ?: return null
            return unescapeXml(raw)
        }

        private fun firstNestedTagValue(xml: String, outerTag: String, innerTag: String): String? {
            val outerRegex = Regex("""<$outerTag\b[^>]*>([\s\S]*?)</$outerTag>""", RegexOption.IGNORE_CASE)
            val outer = outerRegex.find(xml)?.groupValues?.getOrNull(1) ?: return null
            return firstTagValue(outer, innerTag)
        }

        private fun parseKmlCoordinates(raw: String): List<NavigationGeoPoint> {
            val tokens = raw.trim().split(Regex("\\s+")).filter { it.isNotEmpty() }
            val out = ArrayList<NavigationGeoPoint>(tokens.size)
            for (token in tokens) {
                val parts = token.split(',')
                if (parts.size < 2) continue
                makeGcjCoordinate(parts[1], parts[0], isWgs84 = true)?.let { out.add(it) }
            }
            return out
        }

        private fun unescapeXml(raw: String): String {
            var text = raw.trim()
            if (text.startsWith("<![CDATA[") && text.endsWith("]]>")) {
                text = text.substring(9, text.length - 3)
            }
            return text
                .replace("&amp;", "&")
                .replace("&lt;", "<")
                .replace("&gt;", ">")
                .replace("&quot;", "\"")
                .replace("&apos;", "'")
                .replace("&#39;", "'")
                .trim()
        }

        private fun extractScheme(url: String): String {
            val idx = url.indexOf("://")
            return if (idx > 0) url.substring(0, idx).trim().lowercase() else ""
        }

        private fun extractHost(url: String): String {
            val schemeIdx = url.indexOf("://")
            if (schemeIdx < 0) return ""
            val start = schemeIdx + 3
            var end = url.length
            for (i in start until url.length) {
                val c = url[i]
                if (c == '/' || c == '?' || c == '#') {
                    end = i
                    break
                }
            }
            val authority = url.substring(start, end)
            val noUser = authority.substringAfterLast('@')
            return noUser.substringBefore(':').lowercase()
        }

        private fun extractPath(url: String): String {
            val schemeIdx = url.indexOf("://")
            if (schemeIdx < 0) return ""
            val slashIdx = url.indexOf('/', schemeIdx + 3)
            if (slashIdx < 0) return ""
            var end = url.length
            for (i in slashIdx until url.length) {
                val c = url[i]
                if (c == '?' || c == '#') {
                    end = i
                    break
                }
            }
            return url.substring(slashIdx, end).lowercase()
        }

        private fun sanitizeForHttpRequest(url: String): String =
            url.replace("[", "%5B").replace("]", "%5D").replace("|", "%7C").replace(" ", "%20")

        private fun rawQueryItems(url: String): List<Pair<String, String>> {
            val queryStrings = ArrayList<String>(2)
            val hashIdx = url.indexOf('#')
            val beforeHash = if (hashIdx >= 0) url.substring(0, hashIdx) else url
            val qIdx = beforeHash.indexOf('?')
            if (qIdx >= 0 && qIdx + 1 < beforeHash.length) {
                queryStrings.add(beforeHash.substring(qIdx + 1))
            }
            if (hashIdx >= 0 && hashIdx + 1 < url.length) {
                val frag = url.substring(hashIdx + 1)
                val fqIdx = frag.indexOf('?')
                if (fqIdx >= 0 && fqIdx + 1 < frag.length) {
                    queryStrings.add(frag.substring(fqIdx + 1))
                }
            }
            val items = ArrayList<Pair<String, String>>()
            for (qs in queryStrings) {
                for (pair in qs.split('&')) {
                    val eq = pair.indexOf('=')
                    if (eq > 0) {
                        val k = percentDecodeOnce(pair.substring(0, eq))
                        val v = pair.substring(eq + 1)
                        items.add(k to v)
                    }
                }
            }
            return items
        }

        private fun decodedQueryMap(rawItems: List<Pair<String, String>>): Map<String, String> {
            val map = LinkedHashMap<String, String>(rawItems.size)
            for ((k, v) in rawItems) {
                if (!map.containsKey(k)) {
                    map[k] = percentDecodeOnce(v)
                }
            }
            return map
        }

        private fun percentDecodeOnce(raw: String): String =
            runCatching { URLDecoder.decode(raw, "UTF-8") }.getOrElse { raw }

        private fun percentDecodeMulti(raw: String): String {
            var cur = raw
            for (i in 0 until 3) {
                val next = percentDecodeOnce(cur)
                if (next == cur) break
                cur = next
            }
            return cur
        }

        private fun parsePipeWaypoints(
            latsRaw: String,
            lonsRaw: String,
            namesRaw: String,
            isWgs84: Boolean
        ): List<NavigationWaypoint> {
            val lats = latsRaw.split('|')
            val lons = lonsRaw.split('|')
            val names = if (namesRaw.isEmpty()) emptyList() else namesRaw.split('|')
            val count = min(lats.size, lons.size)
            if (count <= 0) return emptyList()
            val out = ArrayList<NavigationWaypoint>(min(count, AmapWebServiceClient.MAX_WAYPOINTS))
            for (i in 0 until count) {
                val coord = makeGcjCoordinate(lats[i], lons[i], isWgs84) ?: continue
                val rawName = if (i < names.size) percentDecodeMulti(names[i]) else ""
                out.add(NavigationWaypoint(cleanLabel(rawName, "途经点 ${out.size + 1}"), coord))
            }
            return out
        }

        private fun parseLngLat(raw: String, isWgs84: Boolean): NavigationGeoPoint? {
            val parts = raw.split(',').map { it.trim() }
            if (parts.size < 2) return null
            return makeGcjCoordinate(parts[1], parts[0], isWgs84)
        }

        private fun parseLngLatNameTuple(raw: String, fallbackName: String, isWgs84: Boolean): NavigationWaypoint? {
            val parts = raw.split(',', limit = 3)
            if (parts.size < 2) return null
            val coord = makeGcjCoordinate(parts[1], parts[0], isWgs84) ?: return null
            val rawName = if (parts.size >= 3) percentDecodeMulti(parts[2]) else ""
            return NavigationWaypoint(cleanLabel(rawName, fallbackName), coord)
        }

        private fun makeGcjCoordinate(latRaw: String, lngRaw: String, isWgs84: Boolean): NavigationGeoPoint? {
            val lat = latRaw.trim().toDoubleOrNull() ?: return null
            val lng = lngRaw.trim().toDoubleOrNull() ?: return null
            if (!lat.isFinite() || !lng.isFinite() || abs(lat) > 90.0 || abs(lng) > 180.0) return null
            if (abs(lat) < 1e-5 && abs(lng) < 1e-5) return null
            val pt = NavigationGeoPoint(lat, lng)
            return if (isWgs84) GeoCoordMath.wgs84ToGcj02(pt) else pt
        }

        private fun makeGcjCoordinateFlexible(
            firstRaw: String,
            secondRaw: String,
            expectLatFirst: Boolean,
            isWgs84: Boolean
        ): NavigationGeoPoint? {
            val a = firstRaw.trim().toDoubleOrNull() ?: return null
            val b = secondRaw.trim().toDoubleOrNull() ?: return null
            if (!a.isFinite() || !b.isFinite()) return null
            val lat: Double
            val lng: Double
            if (expectLatFirst) {
                if (abs(a) > 90.0 && abs(b) <= 90.0) {
                    lat = b; lng = a
                } else {
                    lat = a; lng = b
                }
            } else {
                if (abs(b) > 90.0 && abs(a) <= 90.0) {
                    lat = a; lng = b
                } else {
                    lat = b; lng = a
                }
            }
            if (abs(lat) > 90.0 || abs(lng) > 180.0 || (abs(lat) < 1e-5 && abs(lng) < 1e-5)) return null
            val pt = NavigationGeoPoint(lat, lng)
            return if (isWgs84) GeoCoordMath.wgs84ToGcj02(pt) else pt
        }

        private fun deduplicateWaypoints(
            raw: List<NavigationWaypoint>,
            origin: NavigationGeoPoint?,
            destination: NavigationGeoPoint
        ): List<NavigationWaypoint> {
            val out = ArrayList<NavigationWaypoint>(min(raw.size, AmapWebServiceClient.MAX_WAYPOINTS))
            var prev = origin
            for (wp in raw) {
                if (out.size >= AmapWebServiceClient.MAX_WAYPOINTS) break
                if (prev != null && GeoCoordMath.haversineMeters(prev, wp.coordinate) < 25.0) continue
                if (GeoCoordMath.haversineMeters(wp.coordinate, destination) < 25.0) continue
                out.add(wp)
                prev = wp.coordinate
            }
            return out
        }

        private fun mapAmapModeCode(code: String): NavigationTravelMode? = when (code.trim()) {
            "12" -> NavigationTravelMode.ELECTROBIKE
            "3" -> NavigationTravelMode.BICYCLING
            "0", "11" -> NavigationTravelMode.MOTORCYCLE
            else -> null
        }

        private fun mapAmapModeString(raw: String): NavigationTravelMode? = when (raw.trim().lowercase()) {
            "ebike", "electrobike", "elebike" -> NavigationTravelMode.ELECTROBIKE
            "ride", "bike", "bicycle", "bicycling" -> NavigationTravelMode.BICYCLING
            "car", "drive", "driving", "motor", "motorcycle" -> NavigationTravelMode.MOTORCYCLE
            else -> null
        }

        private fun cleanLabel(raw: String, fallback: String): String {
            val trimmed = raw.replace('\r', ' ').replace('\n', ' ').trim()
            return if (trimmed.isEmpty()) fallback else trimmed.take(48)
        }

        private fun fileStem(fileName: String): String {
            val leaf = fileName.substringAfterLast('/').substringAfterLast('\\')
            val stem = leaf.substringBeforeLast('.').trim()
            return if (stem.isEmpty()) "" else stem.take(40)
        }

        private fun upgradeToHttpsIfAllowed(urlString: String): String {
            val scheme = extractScheme(urlString)
            if (scheme == "http" && isAllowedAmapHost(extractHost(urlString))) {
                return "https://" + urlString.substring(7)
            }
            return urlString
        }
    }

    // MARK: - Synchronous Link Resolution (call off main thread)

    fun resolveText(rawText: String): ImportedRoutePlan {
        val trimmed = rawText.trim()
        if (trimmed.isEmpty()) {
            throw ExternalRouteImportException("empty_input", "请先粘贴高德路线链接或选择 GPX / KML 文件")
        }
        val initialUrl = extractSupportedUrl(trimmed)
            ?: throw ExternalRouteImportException("unsupported_link", "未识别到有效的高德路线链接，请在高德地图点击「分享 → 复制链接」后粘贴")

        parseUrl(initialUrl)?.let { return it }

        val scheme = extractScheme(initialUrl)
        if ((scheme != "http" && scheme != "https") || !isAllowedAmapHost(extractHost(initialUrl))) {
            throw ExternalRouteImportException("no_route_data", "该链接或文件中未找到可用的目的地与坐标信息")
        }

        var currentUrl = upgradeToHttpsIfAllowed(initialUrl)
        val visited = HashSet<String>()

        for (hopIdx in 0 until MAX_REDIRECT_HOPS) {
            if (Thread.currentThread().isInterrupted) throw InterruptedException()
            if (!visited.add(currentUrl)) break

            val hop = fetchHop(currentUrl)
            if (hop.statusCode in 300..399 && !hop.locationHeader.isNullOrBlank()) {
                val loc = hop.locationHeader.trim()
                parseUrl(loc)?.let { return it }
                val nextUrl = runCatching { URI(sanitizeForHttpRequest(currentUrl)).resolve(sanitizeForHttpRequest(loc)).toString() }
                    .getOrElse { loc }
                parseUrl(nextUrl)?.let { return it }
                val nextScheme = extractScheme(nextUrl)
                if ((nextScheme == "http" || nextScheme == "https") && isAllowedAmapHost(extractHost(nextUrl))) {
                    currentUrl = upgradeToHttpsIfAllowed(nextUrl)
                    continue
                }
                break
            }

            if (!hop.bodyText.isNullOrEmpty()) {
                parseEmbeddedUrlsFromHtml(hop.bodyText)?.let { return it }
            }
            break
        }

        throw ExternalRouteImportException("no_route_data", "该链接或文件中未找到可用的目的地与坐标信息")
    }

    private fun fetchHop(urlString: String): HopResponse {
        customHopFetcher?.let { return it(urlString) }
        val conn = (URL(sanitizeForHttpRequest(urlString)).openConnection() as HttpURLConnection).apply {
            requestMethod = "GET"
            instanceFollowRedirects = false
            connectTimeout = timeoutMs
            readTimeout = timeoutMs
            setRequestProperty("User-Agent", MOBILE_USER_AGENT)
            setRequestProperty("Accept", "text/html,application/xhtml+xml,*/*;q=0.8")
        }
        return try {
            val status = conn.responseCode
            val location = conn.getHeaderField("Location")
            val body = if (status in 300..399) {
                null
            } else {
                val stream = if (status in 200..299) conn.inputStream else conn.errorStream
                stream?.use { input ->
                    val out = ByteArrayOutputStream()
                    val buf = ByteArray(4096)
                    var total = 0
                    while (total < MAX_BODY_READ_BYTES) {
                        val n = input.read(buf, 0, min(buf.size, MAX_BODY_READ_BYTES - total))
                        if (n <= 0) break
                        out.write(buf, 0, n)
                        total += n
                    }
                    out.toString(StandardCharsets.UTF_8.name())
                }
            }
            HopResponse(statusCode = status, locationHeader = location, bodyText = body)
        } catch (ex: SocketTimeoutException) {
            throw ExternalRouteImportException("timeout", "高德短链解析失败，请检查网络连接后重试")
        } catch (ex: IOException) {
            throw ExternalRouteImportException("io_error", "高德短链解析失败，请检查网络连接后重试")
        } finally {
            conn.disconnect()
        }
    }
}
