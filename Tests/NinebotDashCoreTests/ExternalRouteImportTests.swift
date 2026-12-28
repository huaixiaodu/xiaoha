// Copyright (c) 2026 Fancy (zyfzsi) <https://github.com/zyfzsi/NinebotDash>
// SPDX-License-Identifier: GPL-3.0-only
// Licensed under the GNU General Public License v3.0 with additional terms under Section 7 (see NOTICE).

import Foundation
import XCTest
@testable import NinebotDashCore

final class ExternalRouteImportTests: XCTestCase {
    private let sampleWbLocation =
        "https://wb.amap.com//?r=31.277856%2C121.513523%2C%25E9%259E%258D%25E5%25B1%25B1%25E4%25B8%2589%25E6%259D%2591%25E4%25BD%258F%25E5%25AE%2585%25E5%25B0%258F%25E5%258C%25BA%2C31.167102864761674%2C121.32995143532753%2C%25E8%2594%259A%25E6%259D%25A5%25E4%25BD%2593%25E9%25AA%258C%25E4%25B8%25AD%25E5%25BF%2583%28%25E4%25B8%258A%25E6%25B5%25B7%25E8%2599%25B9%25E6%25A1%25A5%29%2C%2C12%2C0%2C%2C%2C%2CnVn7qoIPEa5r3I7Sci4U6rNmSBGdDo7Da6X4gQfDnSduuGjoM3bGT1SIWvcxzVYChfCCMCffx1hUkQEiclcA5302dWClqYvFDtlaijJ5ndqDtihW7lP8pTCJehfaB6DF%2C31.296587704099494%7C31.282064%2C121.46394923329355%7C121.4932443201542%2C%25E6%25B5%25B7%25E8%2599%25B9%25E6%25AC%25A3%25E8%258B%2591%257C%25E5%25AF%2586%25E4%25BA%2591%25E5%25B0%258F%25E5%258C%25BA%28%25E5%258C%25971%25E9%2597%25A8%29"

    func testResolveAmapShortLinkWithMultiWaypoints() async throws {
        let loc = sampleWbLocation
        let importer = ExternalRouteImporter(customHopFetcher: { url in
            XCTAssertEqual(url.absoluteString, "https://surl.amap.com/KWnjP86133R")
            return ExternalRouteImporter.HopResponse(statusCode: 302, locationHeader: loc, bodyText: nil)
        })

        let wechatShareText = "我在高德地图规划了路线，快来看看吧 https://surl.amap.com/KWnjP86133R点击查看"
        let plan = try await importer.resolveText(wechatShareText)

        XCTAssertEqual(plan.sourceLabel, "高德分享路线")
        XCTAssertEqual(plan.suggestedTravelMode, .electrobike)
        XCTAssertEqual(plan.origin?.name, "鞍山三村住宅小区")
        XCTAssertEqual(plan.origin?.coordinate.latitude ?? 0, 31.277856, accuracy: 1e-6)
        XCTAssertEqual(plan.origin?.coordinate.longitude ?? 0, 121.513523, accuracy: 1e-6)
        XCTAssertEqual(plan.destination.name, "蔚来体验中心(上海虹桥)")
        XCTAssertEqual(plan.destination.coordinate.latitude, 31.16710286, accuracy: 1e-6)
        XCTAssertEqual(plan.destination.coordinate.longitude, 121.32995143, accuracy: 1e-6)
        XCTAssertEqual(plan.waypoints.count, 2)
        XCTAssertEqual(plan.waypoints[0].name, "海虹欣苑")
        XCTAssertEqual(plan.waypoints[0].coordinate.latitude, 31.2965877, accuracy: 1e-6)
        XCTAssertEqual(plan.waypoints[0].coordinate.longitude, 121.4639492, accuracy: 1e-6)
        XCTAssertEqual(plan.waypoints[1].name, "密云小区(北1门)")
        XCTAssertEqual(plan.waypoints[1].coordinate.latitude, 31.282064, accuracy: 1e-6)
        XCTAssertEqual(plan.waypoints[1].coordinate.longitude, 121.4932443, accuracy: 1e-6)
    }

    func testParseLegacySingleWaypointAndWbPoiAndNestedCallApp() {
        let legacy = ExternalRouteImporter.parseURLString(
            "https://wb.amap.com/?r=39.90,116.40,%E5%A4%A9%E5%AE%89%E9%97%A8,39.99,116.48,%E6%9C%9B%E4%BA%AC,,0,0,39.95,116.44,%E4%B8%89%E9%87%8C%E5%B1%AF"
        )
        XCTAssertNotNil(legacy)
        XCTAssertEqual(legacy?.suggestedTravelMode, .motorcycle)
        XCTAssertEqual(legacy?.waypoints.count, 1)
        XCTAssertEqual(legacy?.waypoints[0].name, "三里屯")
        XCTAssertEqual(legacy?.destination.name, "望京")

        let poi = ExternalRouteImporter.parseURLString(
            "https://wb.amap.com/?p=B0MB91V5CZ,23.026102,113.773182,%E4%B8%9C%E8%8E%9E%E6%9D%BE%E5%B1%B1%E6%B9%96"
        )
        XCTAssertEqual(poi?.sourceLabel, "高德位置链接")
        XCTAssertEqual(poi?.waypoints.count, 0)
        XCTAssertEqual(poi?.destination.name, "东莞松山湖")
        XCTAssertEqual(poi?.destination.coordinate.latitude ?? 0, 23.026102, accuracy: 1e-6)
        XCTAssertEqual(poi?.destination.coordinate.longitude ?? 0, 113.773182, accuracy: 1e-6)

        let callApp = "http://m.amap.com/callAPP?mo=" +
            (sampleWbLocation.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")
        let unwrapped = ExternalRouteImporter.parseURLString(callApp)
        XCTAssertEqual(unwrapped?.waypoints.count, 2)
        XCTAssertEqual(unwrapped?.destination.name, "蔚来体验中心(上海虹桥)")
    }

    func testParseWebDirAndUriNavigationAndNativeSchemeAndDeepLink() {
        let webDir = "https://amap.com/dir?type=car&from[name]=起点A&from[lnglat]=121.50,31.20&to[name]=终点B&to[lnglat]=121.30,31.10&via[1][name]=二号站&via[1][lnglat]=121.35,31.15&via[0][name]=一号站&via[0][lnglat]=121.42,31.18"
        let dirPlan = ExternalRouteImporter.parseURLString(webDir)
        XCTAssertEqual(dirPlan?.waypoints.map(\.name), ["一号站", "二号站"])
        XCTAssertEqual(dirPlan?.destination.name, "终点B")
        XCTAssertEqual(dirPlan?.suggestedTravelMode, .motorcycle)

        let uriWgs = "https://uri.amap.com/navigation?from=116.40,39.90,起&to=116.50,39.98,终&via=116.45,39.94,中转&mode=ride&coordinate=wgs84"
        let uriPlan = ExternalRouteImporter.parseURLString(uriWgs)
        XCTAssertEqual(uriPlan?.waypoints.count, 1)
        XCTAssertEqual(uriPlan?.suggestedTravelMode, .bicycling)
        // WGS-84 must be offset into GCJ-02 inside China
        let rawDest = NavigationGeoPoint(latitude: 39.98, longitude: 116.50)
        XCTAssertGreaterThan(GeoCoordMath.haversineMeters(rawDest, uriPlan!.destination.coordinate), 100.0)

        let scheme = "amapuri://route/plan/?slat=31.20&slon=121.40&sname=S&dlat=31.30&dlon=121.50&dname=D&t=11&dev=0&vialats=31.23|31.27&vialons=121.43|121.47&vianames=W1|W2"
        let schemePlan = ExternalRouteImporter.parseURLString(scheme)
        XCTAssertEqual(schemePlan?.waypoints.map(\.name), ["W1", "W2"])
        XCTAssertEqual(schemePlan?.suggestedTravelMode, .motorcycle)

        let deep = "ninebotdash://import?url=https%3A%2F%2Fsurl.amap.com%2FKWnjP86133R"
        XCTAssertEqual(ExternalRouteImporter.extractSupportedURLString(from: deep), "https://surl.amap.com/KWnjP86133R")
    }

    func testStrictHostAllowlistBlocksSSRF() async {
        XCTAssertTrue(ExternalRouteImporter.isAllowedAmapHost("surl.amap.com"))
        XCTAssertTrue(ExternalRouteImporter.isAllowedAmapHost("wb.amap.com"))
        XCTAssertTrue(ExternalRouteImporter.isAllowedAmapHost("amap.com"))
        XCTAssertTrue(ExternalRouteImporter.isAllowedAmapHost("surl.gaode.com"))
        XCTAssertFalse(ExternalRouteImporter.isAllowedAmapHost("evilamap.com"))
        XCTAssertFalse(ExternalRouteImporter.isAllowedAmapHost("amap.com.evil.org"))
        XCTAssertFalse(ExternalRouteImporter.isAllowedAmapHost("127.0.0.1"))

        var fetchedHosts: [String] = []
        let importer = ExternalRouteImporter(customHopFetcher: { url in
            fetchedHosts.append(url.host ?? "")
            return ExternalRouteImporter.HopResponse(
                statusCode: 302,
                locationHeader: "https://evil.example.com/internal",
                bodyText: nil
            )
        })
        do {
            _ = try await importer.resolveText("https://surl.amap.com/abc123")
            XCTFail("Expected noRouteData when redirected off allowlisted Amap domains")
        } catch let err as ExternalRouteImportError {
            XCTAssertEqual(err, .noRouteData)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(fetchedHosts, ["surl.amap.com"])
    }

    func testGpxAndKmlParsingAndTrackSimplification() throws {
        let gpx = """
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
        """
        let gpxPlan = try ExternalRouteImporter.parseRouteFile(data: Data(gpx.utf8), fileName: "simingshan.gpx")
        XCTAssertEqual(gpxPlan.sourceLabel, "GPX 路线文件")
        XCTAssertEqual(gpxPlan.origin?.name, "宁波出发")
        XCTAssertEqual(gpxPlan.waypoints.map(\.name), ["余姚大岚", "四明山观景台"])
        XCTAssertEqual(gpxPlan.destination.name, "丹山赤水")

        // Dense zig-zag track: RDP selector must pick major corner points and stay <= maxTrackWaypoints
        var trkXml = "<?xml version=\"1.0\"?><gpx><trk><name>盘山路</name><trkseg>"
        for i in 0...60 {
            let lat = 30.0 + Double(i) * 0.005
            let lonOffset = (i == 20) ? 0.04 : ((i == 40) ? -0.04 : 0.0)
            let lon = 120.0 + lonOffset
            trkXml += "<trkpt lat=\"\(lat)\" lon=\"\(lon)\"/>"
        }
        trkXml += "</trkseg></trk></gpx>"
        let trkPlan = try ExternalRouteImporter.parseRouteFile(data: Data(trkXml.utf8), fileName: "mountain.gpx")
        XCTAssertEqual(trkPlan.sourceLabel, "GPX 轨迹文件")
        XCTAssertFalse(trkPlan.waypoints.isEmpty)
        XCTAssertLessThanOrEqual(trkPlan.waypoints.count, ExternalRouteImporter.maxTrackWaypoints)

        let kml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <kml xmlns="http://www.opengis.net/kml/2.2">
          <Document>
            <name><![CDATA[莫干山环线]]></name>
            <Placemark><name>杭州集合点</name><Point><coordinates>120.15,30.28,0</coordinates></Point></Placemark>
            <Placemark><name>筏头驿站</name><Point><coordinates>119.90,30.55,0</coordinates></Point></Placemark>
            <Placemark><name>莫干山庾村</name><Point><coordinates>119.86,30.61,0</coordinates></Point></Placemark>
          </Document>
        </kml>
        """
        let kmlPlan = try ExternalRouteImporter.parseRouteFile(data: Data(kml.utf8), fileName: "moganshan.kml")
        XCTAssertEqual(kmlPlan.sourceLabel, "KML 路线文件")
        XCTAssertEqual(kmlPlan.origin?.name, "杭州集合点")
        XCTAssertEqual(kmlPlan.waypoints.map(\.name), ["筏头驿站"])
        XCTAssertEqual(kmlPlan.destination.name, "莫干山庾村")

        let oversized = Data(repeating: 0x20, count: ExternalRouteImporter.maxImportFileBytes + 1)
        XCTAssertThrowsError(try ExternalRouteImporter.parseRouteFile(data: oversized, fileName: "huge.gpx")) { err in
            XCTAssertEqual(err as? ExternalRouteImportError, .fileTooLarge)
        }
    }

    func testMultiWaypointDirectionRequestAndEbikeLegStitching() async throws {
        let origin = NavigationGeoPoint(latitude: 31.2778, longitude: 121.5135)
        let wp1 = NavigationWaypoint(name: "海虹欣苑", coordinate: NavigationGeoPoint(latitude: 31.2966, longitude: 121.4639))
        let wp2 = NavigationWaypoint(name: "密云小区", coordinate: NavigationGeoPoint(latitude: 31.2821, longitude: 121.4932))
        let dest = NavigationGeoPoint(latitude: 31.1671, longitude: 121.3299)

        let motoReq = AmapWebServiceClient.buildDirectionRequest(
            key: "0123456789abcdef0123456789abcdef",
            originGcj02: origin,
            destinationGcj02: dest,
            mode: .motorcycle,
            avoidHighwayForMotorcycle: true,
            alternativeRouteCount: 3,
            waypointsGcj02: [wp1.coordinate, wp2.coordinate]
        )
        XCTAssertEqual(motoReq.path, "/v5/direction/driving")
        let wpParam = motoReq.params.first(where: { $0.0 == "waypoints" })?.1
        XCTAssertEqual(wpParam, "\(wp1.coordinate.amapLngLatString);\(wp2.coordinate.amapLngLatString)")

        // E-bike mode chains 3 sequential `/v5/direction/electrobike` legs and stitches them seamlessly
        final class Counter: @unchecked Sendable {
            var paths: [String] = []
        }
        let counter = Counter()
        let client = AmapWebServiceClient(customDataLoader: { url in
            counter.paths.append(url.path)
            let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
            let o = comps?.queryItems?.first(where: { $0.name == "origin" })?.value ?? "121.500000,31.200000"
            let d = comps?.queryItems?.first(where: { $0.name == "destination" })?.value ?? "121.400000,31.250000"
            let json = """
            {
              "status": "1",
              "infocode": "10000",
              "route": {
                "origin": "\(o)",
                "destination": "\(d)",
                "paths": [{
                  "distance": "1200",
                  "duration": "240",
                  "cost": { "duration": "240", "traffic_lights": "3" },
                  "steps": [
                    {
                      "instruction": "沿测试路向西骑行",
                      "road_name": "测试路",
                      "step_distance": "1000",
                      "polyline": "\(o);\(d)",
                      "navi": { "action": "直行" }
                    },
                    {
                      "instruction": "到达目的地",
                      "road_name": "终点支路",
                      "step_distance": "200",
                      "polyline": "\(o);\(d)",
                      "navi": { "action": "到达" }
                    }
                  ]
                }]
              }
            }
            """
            return Data(json.utf8)
        })

        let routes = try await client.planRouteOptions(
            key: "0123456789abcdef0123456789abcdef",
            originGcj02: origin,
            destinationGcj02: dest,
            destinationName: "蔚来体验中心",
            mode: .electrobike,
            waypoints: [wp1, wp2]
        )
        XCTAssertEqual(counter.paths, ["/v5/direction/electrobike", "/v5/direction/electrobike", "/v5/direction/electrobike"])
        XCTAssertEqual(routes.count, 1)
        let stitched = routes[0]
        XCTAssertEqual(stitched.waypoints, [wp1, wp2])
        XCTAssertEqual(stitched.totalDistanceMeters, 3600.0, accuracy: 1.0)
        XCTAssertEqual(stitched.totalDurationSeconds, 720.0, accuracy: 1.0)
        XCTAssertEqual(stitched.trafficLightsCount, 9)
        XCTAssertEqual(stitched.steps.count, 6)
        // Intermediate arrival cues must be rewritten to pass-through waypoint instructions
        XCTAssertEqual(stitched.steps[1].maneuver, .straight)
        XCTAssertTrue(stitched.steps[1].instruction.contains("海虹欣苑"))
        XCTAssertEqual(stitched.steps[3].maneuver, .straight)
        XCTAssertTrue(stitched.steps[3].instruction.contains("密云小区"))
        XCTAssertEqual(stitched.steps[5].maneuver, .arrive)
    }

    func testEngineDropsPassedWaypointsForNonBacktrackingReroute() {
        let p0 = NavigationGeoPoint(latitude: 31.2000, longitude: 121.4000)
        let p1 = NavigationGeoPoint(latitude: 31.2050, longitude: 121.4000) // ~556m north (waypoint 1)
        let p2 = NavigationGeoPoint(latitude: 31.2100, longitude: 121.4000) // ~1112m north (waypoint 2)
        let p3 = NavigationGeoPoint(latitude: 31.2150, longitude: 121.4000) // ~1668m north (destination)

        let wp1 = NavigationWaypoint(name: "第一站", coordinate: p1)
        let wp2 = NavigationWaypoint(name: "第二站", coordinate: p2)
        let route = NavigationRoute(
            travelMode: .electrobike,
            origin: p0,
            destination: p3,
            destinationName: "终点站",
            totalDistanceMeters: 1668.0,
            totalDurationSeconds: 300.0,
            steps: [
                NavigationRouteStep(instruction: "北行1", roadName: "一路", orientation: "北", distanceMeters: 556, durationSeconds: 100, maneuver: .straight, rawAction: "直行", polyline: [p0, p1]),
                NavigationRouteStep(instruction: "北行2", roadName: "一路", orientation: "北", distanceMeters: 556, durationSeconds: 100, maneuver: .straight, rawAction: "直行", polyline: [p1, p2]),
                NavigationRouteStep(instruction: "北行3", roadName: "一路", orientation: "北", distanceMeters: 556, durationSeconds: 100, maneuver: .arrive, rawAction: "到达", polyline: [p2, p3])
            ],
            waypoints: [wp1, wp2]
        )

        let engine = CyclingNavigationEngine()
        engine.startRoute(route, at: 1.0)
        XCTAssertEqual(engine.remainingWaypoints, [wp1, wp2])

        // Convert GCJ-02 point just past wp1 into approximate WGS-84 for engine input
        let pastWp1Gcj = NavigationGeoPoint(latitude: 31.2060, longitude: 121.4000)
        let offset = GeoCoordMath.wgs84ToGcj02(pastWp1Gcj)
        let approxWgs = NavigationGeoPoint(
            latitude: pastWp1Gcj.latitude - (offset.latitude - pastWp1Gcj.latitude),
            longitude: pastWp1Gcj.longitude - (offset.longitude - pastWp1Gcj.longitude)
        )
        _ = engine.update(
            wgs84Point: approxWgs,
            gpsAccuracyMeters: 5.0,
            headingDegrees: 0.0,
            speedKmh: 25.0,
            uptime: 10.0,
            fixUptime: 10.0
        )
        XCTAssertEqual(engine.remainingWaypoints, [wp2])
    }
}
