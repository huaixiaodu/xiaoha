// Copyright (c) 2026 Fancy (zyfzsi) <https://github.com/zyfzsi/NinebotDash>
// SPDX-License-Identifier: GPL-3.0-only
// Licensed under the GNU General Public License v3.0 with additional terms under Section 7 (see NOTICE).

package com.zyfzsi.ninebotdash.core

import com.zyfzsi.ninebotdash.core.navigation.AmapWebServiceClient
import com.zyfzsi.ninebotdash.core.navigation.CyclingNavigationEngine
import com.zyfzsi.ninebotdash.core.navigation.ExternalRouteImportException
import com.zyfzsi.ninebotdash.core.navigation.ExternalRouteImporter
import com.zyfzsi.ninebotdash.core.navigation.GeoCoordMath
import com.zyfzsi.ninebotdash.core.navigation.NavigationGeoPoint
import com.zyfzsi.ninebotdash.core.navigation.NavigationManeuver
import com.zyfzsi.ninebotdash.core.navigation.NavigationRoute
import com.zyfzsi.ninebotdash.core.navigation.NavigationRouteStep
import com.zyfzsi.ninebotdash.core.navigation.NavigationTravelMode
import com.zyfzsi.ninebotdash.core.navigation.NavigationWaypoint
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.net.URLEncoder

class ExternalRouteImportTest {
    private val sampleWbLocation =
        "https://wb.amap.com//?r=31.277856%2C121.513523%2C%25E9%259E%258D%25E5%25B1%25B1%25E4%25B8%2589%25E6%259D%2591%25E4%25BD%258F%25E5%25AE%2585%25E5%25B0%258F%25E5%258C%25BA%2C31.167102864761674%2C121.32995143532753%2C%25E8%2594%259A%25E6%259D%25A5%25E4%25BD%2593%25E9%25AA%258C%25E4%25B8%25AD%25E5%25BF%2583%28%25E4%25B8%258A%25E6%25B5%25B7%25E8%2599%25B9%25E6%25A1%25A5%29%2C%2C12%2C0%2C%2C%2C%2CnVn7qoIPEa5r3I7Sci4U6rNmSBGdDo7Da6X4gQfDnSduuGjoM3bGT1SIWvcxzVYChfCCMCffx1hUkQEiclcA5302dWClqYvFDtlaijJ5ndqDtihW7lP8pTCJehfaB6DF%2C31.296587704099494%7C31.282064%2C121.46394923329355%7C121.4932443201542%2C%25E6%25B5%25B7%25E8%2599%25B9%25E6%25AC%25A3%25E8%258B%2591%257C%25E5%25AF%2586%25E4%25BA%2591%25E5%25B0%258F%25E5%258C%25BA%28%25E5%258C%25971%25E9%2597%25A8%29"

    @Test
    fun resolveAmapShortLinkWithMultiWaypoints() {
        val importer = ExternalRouteImporter(customHopFetcher = { url ->
            assertEquals("https://surl.amap.com/KWnjP86133R", url)
            ExternalRouteImporter.HopResponse(statusCode = 302, locationHeader = sampleWbLocation, bodyText = null)
        })

        val plan = importer.resolveText("我在高德地图规划了路线，快来看看吧 https://surl.amap.com/KWnjP86133R点击查看")
        assertEquals("高德分享路线", plan.sourceLabel)
        assertEquals(NavigationTravelMode.ELECTROBIKE, plan.suggestedTravelMode)
        assertEquals("鞍山三村住宅小区", plan.origin?.name)
        assertEquals(31.277856, plan.origin?.coordinate?.latitude ?: 0.0, 1e-6)
        assertEquals(121.513523, plan.origin?.coordinate?.longitude ?: 0.0, 1e-6)
        assertEquals("蔚来体验中心(上海虹桥)", plan.destination.name)
        assertEquals(31.16710286, plan.destination.coordinate.latitude, 1e-6)
        assertEquals(121.32995143, plan.destination.coordinate.longitude, 1e-6)
        assertEquals(2, plan.waypoints.size)
        assertEquals("海虹欣苑", plan.waypoints[0].name)
        assertEquals(31.2965877, plan.waypoints[0].coordinate.latitude, 1e-6)
        assertEquals(121.4639492, plan.waypoints[0].coordinate.longitude, 1e-6)
        assertEquals("密云小区(北1门)", plan.waypoints[1].name)
        assertEquals(31.282064, plan.waypoints[1].coordinate.latitude, 1e-6)
        assertEquals(121.4932443, plan.waypoints[1].coordinate.longitude, 1e-6)
    }

    @Test
    fun parseLegacySingleWaypointAndWbPoiAndNestedCallApp() {
        val legacy = ExternalRouteImporter.parseUrl(
            "https://wb.amap.com/?r=39.90,116.40,%E5%A4%A9%E5%AE%89%E9%97%A8,39.99,116.48,%E6%9C%9B%E4%BA%AC,,0,0,39.95,116.44,%E4%B8%89%E9%87%8C%E5%B1%AF"
        )
        assertNotNull(legacy)
        assertEquals(NavigationTravelMode.MOTORCYCLE, legacy?.suggestedTravelMode)
        assertEquals(1, legacy?.waypoints?.size)
        assertEquals("三里屯", legacy?.waypoints?.get(0)?.name)
        assertEquals("望京", legacy?.destination?.name)

        val poi = ExternalRouteImporter.parseUrl(
            "https://wb.amap.com/?p=B0MB91V5CZ,23.026102,113.773182,%E4%B8%9C%E8%8E%9E%E6%9D%BE%E5%B1%B1%E6%B9%96"
        )
        assertEquals("高德位置链接", poi?.sourceLabel)
        assertEquals(0, poi?.waypoints?.size)
        assertEquals("东莞松山湖", poi?.destination?.name)
        assertEquals(23.026102, poi?.destination?.coordinate?.latitude ?: 0.0, 1e-6)
        assertEquals(113.773182, poi?.destination?.coordinate?.longitude ?: 0.0, 1e-6)

        val callApp = "http://m.amap.com/callAPP?mo=" + URLEncoder.encode(sampleWbLocation, "UTF-8")
        val unwrapped = ExternalRouteImporter.parseUrl(callApp)
        assertEquals(2, unwrapped?.waypoints?.size)
        assertEquals("蔚来体验中心(上海虹桥)", unwrapped?.destination?.name)
    }

    @Test
    fun parseWebDirAndUriNavigationAndNativeSchemeAndDeepLink() {
        val webDir = "https://amap.com/dir?type=car&from[name]=起点A&from[lnglat]=121.50,31.20&to[name]=终点B&to[lnglat]=121.30,31.10&via[1][name]=二号站&via[1][lnglat]=121.35,31.15&via[0][name]=一号站&via[0][lnglat]=121.42,31.18"
        val dirPlan = ExternalRouteImporter.parseUrl(webDir)
        assertEquals(listOf("一号站", "二号站"), dirPlan?.waypoints?.map { it.name })
        assertEquals("终点B", dirPlan?.destination?.name)
        assertEquals(NavigationTravelMode.MOTORCYCLE, dirPlan?.suggestedTravelMode)

        val uriWgs = "https://uri.amap.com/navigation?from=116.40,39.90,起&to=116.50,39.98,终&via=116.45,39.94,中转&mode=ride&coordinate=wgs84"
        val uriPlan = ExternalRouteImporter.parseUrl(uriWgs)
        assertNotNull(uriPlan)
        assertEquals(1, uriPlan!!.waypoints.size)
        assertEquals(NavigationTravelMode.BICYCLING, uriPlan.suggestedTravelMode)
        val rawDest = NavigationGeoPoint(39.98, 116.50)
        assertTrue(GeoCoordMath.haversineMeters(rawDest, uriPlan.destination.coordinate) > 100.0)

        val scheme = "amapuri://route/plan/?slat=31.20&slon=121.40&sname=S&dlat=31.30&dlon=121.50&dname=D&t=11&dev=0&vialats=31.23|31.27&vialons=121.43|121.47&vianames=W1|W2"
        val schemePlan = ExternalRouteImporter.parseUrl(scheme)
        assertEquals(listOf("W1", "W2"), schemePlan?.waypoints?.map { it.name })
        assertEquals(NavigationTravelMode.MOTORCYCLE, schemePlan?.suggestedTravelMode)

        val deep = "ninebotdash://import?url=https%3A%2F%2Fsurl.amap.com%2FKWnjP86133R"
        assertEquals("https://surl.amap.com/KWnjP86133R", ExternalRouteImporter.extractSupportedUrl(deep))
    }

    @Test
    fun strictHostAllowlistBlocksSsrf() {
        assertTrue(ExternalRouteImporter.isAllowedAmapHost("surl.amap.com"))
        assertTrue(ExternalRouteImporter.isAllowedAmapHost("wb.amap.com"))
        assertTrue(ExternalRouteImporter.isAllowedAmapHost("amap.com"))
        assertTrue(ExternalRouteImporter.isAllowedAmapHost("surl.gaode.com"))
        assertFalse(ExternalRouteImporter.isAllowedAmapHost("evilamap.com"))
        assertFalse(ExternalRouteImporter.isAllowedAmapHost("amap.com.evil.org"))
        assertFalse(ExternalRouteImporter.isAllowedAmapHost("127.0.0.1"))

        val fetchedUrls = ArrayList<String>()
        val importer = ExternalRouteImporter(customHopFetcher = { url ->
            fetchedUrls.add(url)
            ExternalRouteImporter.HopResponse(302, "https://evil.example.com/internal", null)
        })
        try {
            importer.resolveText("https://surl.amap.com/abc123")
            fail("Expected ExternalRouteImportException when redirected off allowlisted Amap domains")
        } catch (ex: ExternalRouteImportException) {
            assertEquals("no_route_data", ex.code)
        }
        assertEquals(listOf("https://surl.amap.com/abc123"), fetchedUrls)
    }

    @Test
    fun gpxAndKmlParsingAndTrackSimplification() {
        val gpx = """
            <?xml version="1.0" encoding="UTF-8"?>
            <gpx version="1.1">
              <rte>
                <name>四明山摩旅</name>
                <rtept lat="29.8700" lon="121.5500"><name>宁波出发</name></rtept>
                <rtept lat="29.7800" lon="121.2600"><name>余姚大岚</name></rtept>
                <rtept lat="29.7200" lon="121.1100"><name>四明山观景台</name></rtept>
                <rtept lat="29.6500" lon="121.0200"><name>丹山赤水</name></rtept>
              </rte>
            </gpx>
        """.trimIndent()
        val gpxPlan = ExternalRouteImporter.parseRouteFile(gpx.toByteArray(), "simingshan.gpx")
        assertEquals("GPX 路线文件", gpxPlan.sourceLabel)
        assertEquals("宁波出发", gpxPlan.origin?.name)
        assertEquals(listOf("余姚大岚", "四明山观景台"), gpxPlan.waypoints.map { it.name })
        assertEquals("丹山赤水", gpxPlan.destination.name)

        val sb = StringBuilder("<?xml version=\"1.0\"?><gpx><trk><name>盘山路</name><trkseg>")
        for (i in 0..60) {
            val lat = 30.0 + i * 0.005
            val lonOffset = when (i) {
                20 -> 0.04
                40 -> -0.04
                else -> 0.0
            }
            sb.append("<trkpt lat=\"$lat\" lon=\"${120.0 + lonOffset}\"/>")
        }
        sb.append("</trkseg></trk></gpx>")
        val trkPlan = ExternalRouteImporter.parseRouteFile(sb.toString().toByteArray(), "mountain.gpx")
        assertEquals("GPX 轨迹文件", trkPlan.sourceLabel)
        assertTrue(trkPlan.waypoints.isNotEmpty())
        assertTrue(trkPlan.waypoints.size <= ExternalRouteImporter.MAX_TRACK_WAYPOINTS)

        val kml = """
            <?xml version="1.0" encoding="UTF-8"?>
            <kml xmlns="http://www.opengis.net/kml/2.2">
              <Document>
                <name><![CDATA[莫干山环线]]></name>
                <Placemark><name>杭州集合点</name><Point><coordinates>120.15,30.28,0</coordinates></Point></Placemark>
                <Placemark><name>筏头驿站</name><Point><coordinates>119.90,30.55,0</coordinates></Point></Placemark>
                <Placemark><name>莫干山庾村</name><Point><coordinates>119.86,30.61,0</coordinates></Point></Placemark>
              </Document>
            </kml>
        """.trimIndent()
        val kmlPlan = ExternalRouteImporter.parseRouteFile(kml.toByteArray(), "moganshan.kml")
        assertEquals("KML 路线文件", kmlPlan.sourceLabel)
        assertEquals("杭州集合点", kmlPlan.origin?.name)
        assertEquals(listOf("筏头驿站"), kmlPlan.waypoints.map { it.name })
        assertEquals("莫干山庾村", kmlPlan.destination.name)

        try {
            ExternalRouteImporter.parseRouteFile(ByteArray(ExternalRouteImporter.MAX_IMPORT_FILE_BYTES + 1), "huge.gpx")
            fail("Expected file_too_large")
        } catch (ex: ExternalRouteImportException) {
            assertEquals("file_too_large", ex.code)
        }
    }

    @Test
    fun multiWaypointDirectionRequestAndEbikeLegStitching() {
        val origin = NavigationGeoPoint(31.2778, 121.5135)
        val wp1 = NavigationWaypoint("海虹欣苑", NavigationGeoPoint(31.2966, 121.4639))
        val wp2 = NavigationWaypoint("密云小区", NavigationGeoPoint(31.2821, 121.4932))
        val dest = NavigationGeoPoint(31.1671, 121.3299)

        val motoReq = AmapWebServiceClient.buildDirectionRequest(
            key = "0123456789abcdef0123456789abcdef",
            originGcj02 = origin,
            destinationGcj02 = dest,
            mode = NavigationTravelMode.MOTORCYCLE,
            avoidHighwayForMotorcycle = true,
            alternativeRouteCount = 3,
            waypointsGcj02 = listOf(wp1.coordinate, wp2.coordinate)
        )
        assertEquals("/v5/direction/driving", motoReq.path)
        assertEquals("${wp1.coordinate.amapLngLatString};${wp2.coordinate.amapLngLatString}", motoReq.params["waypoints"])

        val calledPaths = ArrayList<String>()
        val client = AmapWebServiceClient(customTextLoader = { path, params ->
            calledPaths.add(path)
            val o = params["origin"] ?: "121.500000,31.200000"
            val d = params["destination"] ?: "121.400000,31.250000"
            """
            {
              "status": "1",
              "infocode": "10000",
              "route": {
                "origin": "$o",
                "destination": "$d",
                "paths": [{
                  "distance": "1200",
                  "duration": "240",
                  "cost": { "duration": "240", "traffic_lights": "3" },
                  "steps": [
                    {
                      "instruction": "沿测试路向西骑行",
                      "road_name": "测试路",
                      "step_distance": "1000",
                      "polyline": "$o;$d",
                      "navi": { "action": "直行" }
                    },
                    {
                      "instruction": "到达目的地",
                      "road_name": "终点支路",
                      "step_distance": "200",
                      "polyline": "$o;$d",
                      "navi": { "action": "到达" }
                    }
                  ]
                }]
              }
            }
            """.trimIndent()
        })

        val routes = client.planRouteOptions(
            rawKey = "0123456789abcdef0123456789abcdef",
            originGcj02 = origin,
            destinationGcj02 = dest,
            destinationName = "蔚来体验中心",
            mode = NavigationTravelMode.ELECTROBIKE,
            waypoints = listOf(wp1, wp2)
        )
        assertEquals(listOf("/v5/direction/electrobike", "/v5/direction/electrobike", "/v5/direction/electrobike"), calledPaths)
        assertEquals(1, routes.size)
        val stitched = routes[0]
        assertEquals(listOf(wp1, wp2), stitched.waypoints)
        assertEquals(3600.0, stitched.totalDistanceMeters, 1.0)
        assertEquals(720.0, stitched.totalDurationSeconds, 1.0)
        assertEquals(9, stitched.trafficLightsCount)
        assertEquals(6, stitched.steps.size)
        assertEquals(NavigationManeuver.STRAIGHT, stitched.steps[1].maneuver)
        assertTrue(stitched.steps[1].instruction.contains("海虹欣苑"))
        assertEquals(NavigationManeuver.STRAIGHT, stitched.steps[3].maneuver)
        assertTrue(stitched.steps[3].instruction.contains("密云小区"))
        assertEquals(NavigationManeuver.ARRIVE, stitched.steps[5].maneuver)
    }

    @Test
    fun engineDropsPassedWaypointsForNonBacktrackingReroute() {
        val p0 = NavigationGeoPoint(31.2000, 121.4000)
        val p1 = NavigationGeoPoint(31.2050, 121.4000)
        val p2 = NavigationGeoPoint(31.2100, 121.4000)
        val p3 = NavigationGeoPoint(31.2150, 121.4000)

        val wp1 = NavigationWaypoint("第一站", p1)
        val wp2 = NavigationWaypoint("第二站", p2)
        val route = NavigationRoute(
            travelMode = NavigationTravelMode.ELECTROBIKE,
            origin = p0,
            destination = p3,
            destinationName = "终点站",
            totalDistanceMeters = 1668.0,
            totalDurationSeconds = 300.0,
            steps = listOf(
                NavigationRouteStep("北行1", "一路", "北", 556.0, 100.0, NavigationManeuver.STRAIGHT, "直行", listOf(p0, p1)),
                NavigationRouteStep("北行2", "一路", "北", 556.0, 100.0, NavigationManeuver.STRAIGHT, "直行", listOf(p1, p2)),
                NavigationRouteStep("北行3", "一路", "北", 556.0, 100.0, NavigationManeuver.ARRIVE, "到达", listOf(p2, p3))
            ),
            waypoints = listOf(wp1, wp2)
        )

        val engine = CyclingNavigationEngine()
        engine.startRoute(route, uptime = 1.0)
        assertEquals(listOf(wp1, wp2), engine.remainingWaypoints)

        val pastWp1Gcj = NavigationGeoPoint(31.2060, 121.4000)
        val offset = GeoCoordMath.wgs84ToGcj02(pastWp1Gcj)
        val approxWgs = NavigationGeoPoint(
            latitude = pastWp1Gcj.latitude - (offset.latitude - pastWp1Gcj.latitude),
            longitude = pastWp1Gcj.longitude - (offset.longitude - pastWp1Gcj.longitude)
        )
        engine.update(
            wgs84Point = approxWgs,
            gpsAccuracyMeters = 5.0,
            headingDegrees = 0.0,
            speedKmh = 25.0,
            uptime = 10.0,
            fixUptime = 10.0
        )
        assertEquals(listOf(wp2), engine.remainingWaypoints)
    }
}
