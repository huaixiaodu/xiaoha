/**
 * XiaohaMon ESP32-C3 固件
 * ========================
 * 把 iOS 版「小哈电量」的数据链路移植到 ESP32-C3：
 *
 *   1) BLE 扫描：过滤小哈换电电池广播（设备名 HBB...SOCxxx），解析电量百分比
 *      —— 与 iOS XiaohaAdvertisementParser.swift 同一协议
 *   2) 哈啰云端兜底：HTTPS 调 switchpowerapi.hellobike.com 4 个接口，
 *      拿 SOC/电压/电流/单体/温度/容量 —— 与 iOS HellobikeCloudClient.swift 同一协议
 *   3) 兜底仲裁：BLE 广播 vs 云端比龄期（云端比广播新 90s 以上才接管）
 *      —— 与 iOS CloudFallbackArbiter.apply 同一规则
 *   4) Web 仪表盘：手机/电脑浏览器打开板子 IP 看实时数据，/setup 改配置
 *   5) 配网：无 Wi-Fi 配置时开热点 XiaohaMon-Setup（密码 xiaohamon），
 *      连上后自动弹 192.168.4.1 配置页；配置存 NVS 掉电不丢
 *
 * 硬件：ESP32-C3（内置 USB-Serial/JTAG），日志走 USB CDC 115200
 */

#include <Arduino.h>
#include <WiFi.h>
#include <WiFiClientSecure.h>
#include <HTTPClient.h>
#include <WebServer.h>
#include <DNSServer.h>
#include <ESPmDNS.h>
#include <Preferences.h>
#include <ArduinoOTA.h>
#include <ArduinoJson.h>
#include <NimBLEDevice.h>
#include <NimBLEClient.h>
#include <NimBLERemoteService.h>
#include <NimBLERemoteCharacteristic.h>
#include <nvs_flash.h>
#include <time.h>
#include <vector>
#include <Arduino_GFX_Library.h>  // ST7789 屏幕驱动
#include "xiaoha_fonts.h"         // 迷你中文字库（tools/gen_fonts.py 生成）

// ==================== 屏幕（ST7789 1.3寸 240x240 SPI） ====================
// 用户接线：SCL=4  SDA(MOSI)=6  RES=3  DC=2  BLK=10，CS 悬空（模块内置接地）
#define TFT_SCLK   4
#define TFT_MOSI   6
#define TFT_DC     2
#define TFT_RST    3
#define TFT_CS     GFX_NOT_DEFINED   // 未接 CS
#define TFT_BL     10
#define TFT_BL_ON  HIGH              // 背光高电平亮；若不亮改成 LOW 再烧一次

// 卡片式 UI 配色（黑底）
#define RGB565_HEX(r, g, b) ((uint16_t)(((r) & 0xF8) << 8 | ((g) & 0xFC) << 3 | ((b) >> 3)))
#define C_TEXT     RGB565_HEX(0xF2,0xF4,0xF8)   // 主文字
#define C_MUTED    RGB565_HEX(0x8A,0x93,0xA6)   // 次要文字
#define C_GREEN    RGB565_HEX(0x34,0xD3,0x99)   // 正常/高电量
#define C_CYAN     RGB565_HEX(0x38,0xBD,0xF8)   // 云端来源
#define C_AMBER    RGB565_HEX(0xFB,0xBF,0x24)   // 警示
#define C_RED      RGB565_HEX(0xF8,0x71,0x71)   // 低电量/错误
#define C_CARD     RGB565_HEX(0x12,0x15,0x1B)   // 卡片底色
#define C_CARDLN   RGB565_HEX(0x22,0x27,0x2F)   // 卡片描边
#define C_LINE     RGB565_HEX(0x1D,0x21,0x29)   // 分隔线
#define C_BADGE_GN RGB565_HEX(0x0E,0x2B,0x21)   // 绿徽章底
#define C_BADGE_CN RGB565_HEX(0x0C,0x27,0x33)   // 青徽章底
#define C_BADGE_GY RGB565_HEX(0x16,0x18,0x1D)   // 灰徽章底

static Arduino_DataBus* g_bus = nullptr;
static Arduino_GFX*     g_gfx = nullptr;
static uint32_t g_lastDrawMs = 0;

// ==================== 编译期默认配置（NVS 里可覆盖，网页 /setup 可改） ====================
#define FW_DEFAULT_WIFI_SSID     ""     // 留空则首次开机进入 AP 配网
#define FW_DEFAULT_WIFI_PASS     ""
#define FW_DEFAULT_TOKEN         "aa7174058c6c40ab84e28043f0c93280"
#define FW_DEFAULT_TICKET        "MTc5NzI0OTk3OA==.WXTJiUYyDQh7tB53/K7Rq/IOlbG1MqPvwgw/6PKMa2c="
#define FW_DEFAULT_BATTERY_NO    "8905088038"
#define FW_DEFAULT_CITY_CODE     ""
#define FW_DEFAULT_AD_CODE       ""
#define FW_DEFAULT_STALE_MIN     10     // 云端数据超过 X 分钟视为过期
#define FW_DEFAULT_CLOUD_EN      1      // 云端兜底开关
#define FW_DEFAULT_BLE_EN        1      // BLE 扫描开关

// ==================== 运行节拍 ====================
static const uint32_t BLE_SCAN_WINDOW_S   = 4;    // 单次扫描窗
static const uint32_t BLE_SCAN_PERIOD_MS  = 15*1000; // 扫描周期（窗+休息）
static const uint32_t CLOUD_INTERVAL_MS   = 60*1000; // 云端拉取周期
static const uint32_t CLOUD_RETRY_MS      = 20*1000; // 失败后重试
static const uint32_t WIFI_RETRY_MS       = 15*1000; // Wi-Fi 重连周期
static const uint32_t AP_INACTIVITY_MS    = 0;    // AP 常开（配网期间）

// ==================== 配置（NVS 持久化） ====================
struct Config {
    String wifiSsid, wifiPass;
    String token       = FW_DEFAULT_TOKEN;
    String ticket      = FW_DEFAULT_TICKET;
    String batteryNo   = FW_DEFAULT_BATTERY_NO;
    String cityCode    = FW_DEFAULT_CITY_CODE;
    String adCode      = FW_DEFAULT_AD_CODE;
    int    staleMinutes = FW_DEFAULT_STALE_MIN;
    bool   cloudEnabled = FW_DEFAULT_CLOUD_EN;
    bool   bleEnabled   = FW_DEFAULT_BLE_EN;
    String boundMac;      // 自动绑定的电池 MAC（空 = 未绑定，绑定到下一个见到的）
    String boundPrefix;   // 广播名前缀绑定（可选）
};

static Config g_cfg;
static Preferences g_prefs;

static void configLoad() {
    // 读写模式打开；失败则手动初始化 NVS（未格式化的分区）后重试
    if (!g_prefs.begin("xiaohamon", false)) {
        Serial.println("[NVS] open failed, try init/erase");
        esp_err_t e1 = nvs_flash_erase_partition("nvs");
        esp_err_t e2 = nvs_flash_init_partition("nvs");
        Serial.printf("[NVS] erase_part=0x%x init_part=0x%x\n", e1, e2);
        // 顺手确认运行时能否枚举到 nvs 分区
        const esp_partition_t* p = esp_partition_find_first(ESP_PARTITION_TYPE_DATA, ESP_PARTITION_SUBTYPE_DATA_NVS, "nvs");
        Serial.printf("[NVS] partition_find=%s\n", p ? "FOUND" : "NOT FOUND");
        if (!g_prefs.begin("xiaohamon", false)) {
            Serial.println("[NVS] open failed again, use compile defaults");
            return;
        }
    }
    g_cfg.wifiSsid    = g_prefs.getString("ssid", FW_DEFAULT_WIFI_SSID);
    g_cfg.wifiPass    = g_prefs.getString("pass", FW_DEFAULT_WIFI_PASS);
    g_cfg.token       = g_prefs.getString("token", FW_DEFAULT_TOKEN);
    g_cfg.ticket      = g_prefs.getString("ticket", FW_DEFAULT_TICKET);
    g_cfg.batteryNo   = g_prefs.getString("bno", FW_DEFAULT_BATTERY_NO);
    g_cfg.cityCode    = g_prefs.getString("city", FW_DEFAULT_CITY_CODE);
    g_cfg.adCode      = g_prefs.getString("adcode", FW_DEFAULT_AD_CODE);
    g_cfg.staleMinutes= g_prefs.getInt("stale", FW_DEFAULT_STALE_MIN);
    g_cfg.cloudEnabled= g_prefs.getBool("cloudEn", FW_DEFAULT_CLOUD_EN);
    g_cfg.bleEnabled  = g_prefs.getBool("bleEn", FW_DEFAULT_BLE_EN);
    g_cfg.boundMac    = g_prefs.getString("bmac", "");
    g_cfg.boundPrefix = g_prefs.getString("bpre", "");
    g_prefs.end();
}

static void configSave() {
    g_prefs.begin("xiaohamon", false);
    g_prefs.putString("ssid",  g_cfg.wifiSsid);
    g_prefs.putString("pass",  g_cfg.wifiPass);
    g_prefs.putString("token", g_cfg.token);
    g_prefs.putString("ticket",g_cfg.ticket);
    g_prefs.putString("bno",   g_cfg.batteryNo);
    g_prefs.putString("city",  g_cfg.cityCode);
    g_prefs.putString("adcode",g_cfg.adCode);
    g_prefs.putInt("stale",    g_cfg.staleMinutes);
    g_prefs.putBool("cloudEn", g_cfg.cloudEnabled);
    g_prefs.putBool("bleEn",   g_cfg.bleEnabled);
    g_prefs.putString("bmac",  g_cfg.boundMac);
    g_prefs.putString("bpre",  g_cfg.boundPrefix);
    g_prefs.end();
}

// ==================== BLE 广播读数 ====================
struct BleReading {
    bool     valid = false;
    int      percent = -1;
    String   prefix;        // SOC 之前的名字部分（如 HBB1000000001）
    String   rawName;
    String   mac;
    int      rssi = -200;
    uint32_t lastSeenMs = 0;   // millis 时间戳
    NimBLEAddress addr;        // 含地址类型，GATT 连接用
};
static BleReading g_ble;
static SemaphoreHandle_t g_bleMux;

// BLE 探测：原始广播捕获（网页 /api/bleprobe?mode=adv 查看）
static String   g_advCaptures;                 // 多行文本：RSSI/MAC/原始hex
static uint32_t g_advCaptureLastMs = 0;        // 同一设备限流
static String   g_advCaptureMac;

/// 与 XiaohaAdvertisementParser.parse 等价的 C++ 实现：
/// 名字 >= 8 字符、HBB 前缀、倒序找 SOC、其后 2~3 位数字 0-100
/// 与 XiaohaAdvertisementParser.parse 等价的 C++ 实现：
/// 名字 >= 8 字符、HBB 前缀、倒序找 SOC、其后 2~3 位数字 0-100
static bool parseXiaohaName(const String& rawNameIn, int& outPct, String& outPrefix) {
    String name = rawNameIn;
    name.trim();
    if (name.length() < 8) return false;
    String upper = name; upper.toUpperCase();
    if (!upper.startsWith("HBB")) return false;

    int socIdx = upper.lastIndexOf("SOC");
    if (socIdx < 3) return false;             // SOC 之前至少要有 HBB

    String digits = upper.substring(socIdx + 3);
    if (digits.length() != 2 && digits.length() != 3) return false;
    for (unsigned i = 0; i < digits.length(); i++)
        if (!isDigit((unsigned char)digits[i])) return false;
    long pct = digits.toInt();
    if (pct < 0 || pct > 100) return false;

    String prefix = upper.substring(0, socIdx);
    while (prefix.length() && (prefix.endsWith("-") || prefix.endsWith("_") || prefix.endsWith(" ")))
        prefix.remove(prefix.length() - 1);
    if (!prefix.startsWith("HBB")) return false;

    outPct = (int)pct;
    outPrefix = prefix;
    return true;
}

// 附近发现的小哈电池（供网页扫描/绑定展示）
struct BleDiscovered {
    char     name[24];
    char     mac[18];
    char     prefix[20];
    int8_t   rssi;
    int      soc;
    uint32_t lastMs;
};
static std::vector<BleDiscovered> g_discovered;   // g_bleMux 保护
static volatile bool g_bleKick = false;           // 网页请求立即重扫

// NimBLE 2.x 扫描回调（在 NimBLE 线程，只做轻拷贝）
class XiaohaScanCallbacks : public NimBLEScanCallbacks {
    void onResult(const NimBLEAdvertisedDevice* dev) override {
        std::string n = dev->getName();
        if (n.empty()) return;
        String name(n.c_str());
        int pct; String prefix;
        if (!parseXiaohaName(name, pct, prefix)) return;

        String mac(dev->getAddress().toString().c_str());
        int rssi = dev->getRSSI();
        if (xSemaphoreTake(g_bleMux, pdMS_TO_TICKS(50))) {
            // 发现列表 upsert（绑定过滤之前，供网页扫描/绑定展示）
            bool found = false;
            for (auto& d : g_discovered) {
                if (mac.equalsIgnoreCase(d.mac)) {
                    found = true;
                    d.rssi = (int8_t)rssi; d.soc = pct; d.lastMs = millis();
                    strncpy(d.name, name.c_str(), sizeof(d.name) - 1);
                    break;
                }
            }
            if (!found && g_discovered.size() < 12) {
                BleDiscovered nd = {};
                strncpy(nd.name, name.c_str(), sizeof(nd.name) - 1);
                strncpy(nd.mac, mac.c_str(), sizeof(nd.mac) - 1);
                strncpy(nd.prefix, prefix.c_str(), sizeof(nd.prefix) - 1);
                nd.rssi = (int8_t)rssi; nd.soc = pct; nd.lastMs = millis();
                g_discovered.push_back(nd);
            }
            // 绑定过滤：已绑 MAC 时只收绑定的；未绑定时自动绑定第一个见到的
            if (g_cfg.boundPrefix.length() || g_cfg.boundMac.length()) {
                bool ok = false;
                if (g_cfg.boundMac.length() && mac.equalsIgnoreCase(g_cfg.boundMac)) ok = true;
                if (!ok && g_cfg.boundPrefix.length() && prefix.equalsIgnoreCase(g_cfg.boundPrefix)) ok = true;
                if (!ok) { xSemaphoreGive(g_bleMux); return; }
            }
            if (!g_ble.valid || g_cfg.boundMac.isEmpty()) {
                // 未绑定状态：记住这台
                g_cfg.boundMac = mac;
                g_cfg.boundPrefix = prefix;
                g_prefs.begin("xiaohamon", false);
                g_prefs.putString("bmac", mac);
                g_prefs.putString("bpre", prefix);
                g_prefs.end();
            }
            g_ble.valid     = true;
            g_ble.percent   = pct;
            g_ble.prefix    = prefix;
            g_ble.rawName   = name;
            g_ble.mac       = mac;
            g_ble.addr      = dev->getAddress();
            // RSSI 指数平滑
            g_ble.rssi = (g_ble.rssi <= -200) ? rssi : (g_ble.rssi * 3 + rssi) / 4;
            g_ble.lastSeenMs = millis();

            // 原始广播捕获（探测用）：同一设备 3 秒一条，环形文本最多 ~2400 字节
            if (millis() - g_advCaptureLastMs > 3000 || !mac.equalsIgnoreCase(g_advCaptureMac)) {
                g_advCaptureLastMs = millis();
                g_advCaptureMac = mac;
                std::string pl;
                for (uint8_t b : dev->getPayload()) { pl.push_back((char)b); }
                String hex; hex.reserve(pl.length() * 2 + 1);
                for (unsigned char b : pl) {
                    char hb[4]; snprintf(hb, sizeof(hb), "%02X", b); hex += hb;
                }
                String line = "RSSI " + String(rssi) + "dBm  " + mac + "  len=" + String((int)pl.length()) + "\n  " + hex + "\n";
                String head = "[" + String(millis() / 1000) + "s] " + line;
                g_advCaptures = head + g_advCaptures;
                if (g_advCaptures.length() > 2400) g_advCaptures = g_advCaptures.substring(0, 2400);
            }
            xSemaphoreGive(g_bleMux);
        }
    }
};
static XiaohaScanCallbacks g_scanCb;

/// BLE 探测：主动连接绑定电池，枚举全部 GATT 服务/特征并读值（hex）。
/// 返回报告文本；耗时约 5~15 秒（同步执行，调用方为 HTTP handler）。
static String bleProbeGatt() {
    if (!g_ble.valid || g_ble.mac.isEmpty())
        return String("尚未发现电池广播（先扫描绑定）");
    String report;
    report.reserve(8192);
    NimBLEScan* scan = NimBLEDevice::getScan();
    if (scan->isScanning()) scan->stop();          // 连接前停扫避免干扰
    NimBLEClient* cli = NimBLEDevice::createClient();
    cli->setConnectTimeout(6);
    if (!cli->connect(g_ble.addr, true, false, true)) {
        NimBLEDevice::deleteClient(cli);
        g_bleKick = true;
        return String("连接失败：电池可能休眠/不在范围（不广播时无法直连）");
    }
    report += "已连接 " + g_ble.mac + "  MTU=" + String(cli->getMTU()) + "\n";
    if (!cli->discoverAttributes()) {
        cli->disconnect();
        NimBLEDevice::deleteClient(cli);
        g_bleKick = true;
        return String("服务发现失败");
    }
    for (NimBLERemoteService* svc : cli->getServices()) {
        char buf[96];
        snprintf(buf, sizeof(buf), "\nSVC %s\n", svc->getUUID().toString().c_str());
        report += buf;
        for (NimBLERemoteCharacteristic* ch : svc->getCharacteristics()) {
            char hb[5];
            String props;
            if (ch->canRead())      props += "R";
            if (ch->canWrite())     props += "W";
            if (ch->canNotify())    props += "N";
            if (ch->canIndicate())  props += "I";
            snprintf(buf, sizeof(buf), "  CHR %s h=%u [%s]",
                     ch->getUUID().toString().c_str(), ch->getHandle(), props.c_str());
            report += buf;
            if (ch->canRead()) {
                NimBLEAttValue v = ch->readValue();
                report += "  read[" + String((unsigned)v.length()) + "] ";
                const uint8_t* d = (const uint8_t*)v.data();
                for (size_t i = 0; i < v.length() && report.length() < 11000; i++) {
                    snprintf(hb, sizeof(hb), "%02X", d[i]);
                    report += hb;
                    if ((i & 15) == 15) report += " ";
                }
            }
            report += "\n";
            if (report.length() > 11000) { report += "...(截断)\n"; break; }
        }
        if (report.length() > 11000) break;
    }
    cli->disconnect();
    NimBLEDevice::deleteClient(cli);
    g_bleKick = true;                               // 探测完恢复扫描
    return report;
}

// ==================== 云端状态 ====================
struct CloudState {
    bool     valid = false;
    int      percent = -1;
    double   voltageV = NAN, currentA = NAN;
    double   cellMaxV = NAN, cellMinV = NAN;
    double   temps[4] = {NAN,NAN,NAN,NAN};
    int      tempCount = 0;
    double   mosTempC = NAN, envTempC = NAN;
    double   skuVolt = NAN, skuAh = NAN, nameplateAh = NAN, capacityAh = NAN, remainAh = NAN;
    String   nameplateModel;
    int      healthLevel = -1;
    long long reportTimeMs = 0;       // 电池上报时间（epoch ms，0=未知；必须int64，32位long会溢出）
    uint32_t fetchedMs = 0;           // 本地拉取时刻 millis
    long     reportAgeAtFetch = -1;   // 拉取时刻的上报龄期（秒，NTP 可用才有意义）
    String   lastError;
};
static CloudState g_cloud;

static bool ntpSynced() {
    time_t now = time(nullptr);
    return now > 1700000000;   // 2023-11 之后视为已同步
}

/// 云端数据龄期（秒）：优先 reportTime（对齐 iOS dataAge），NTP 未同步退回本地拉取时长
static double cloudAgeSec(uint32_t nowMs) {
    if (!g_cloud.valid) return NAN;
    double local = (double)(nowMs - g_cloud.fetchedMs) / 1000.0;
    if (ntpSynced() && g_cloud.reportTimeMs > 0) {
        long long reported = (long long)time(nullptr) - g_cloud.reportTimeMs / 1000;
        if (reported < 0) reported = 0;
        // 上报龄期 = 拉取时龄期 + 拉取后经过
        if (g_cloud.reportAgeAtFetch >= 0) return (double)g_cloud.reportAgeAtFetch + local;
        return (double)reported;
    }
    return local;
}

// ==================== 哈啰云端客户端（对齐 HellobikeCloudClient.swift） ====================
static const char* CLOUD_HOST = "switchpowerapi.hellobike.com";
static const char* CLOUD_UA =
    "Mozilla/5.0 (iPhone; CPU iPhone OS 16_6_1 like Mac OS X) "
    "AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148; app=easybike; "
    "version=7.0.53; webContainer=realm_3.0.0";

// 字段在字符串/数字间漂移 → 宽松取数（对齐 num/numLoose）
static double jsonNum(JsonVariantConst v) {
    if (v.isNull()) return NAN;
    if (v.is<double>())  return v.as<double>();
    if (v.is<long>())    return (double)v.as<long>();
    if (v.is<const char*>()) {
        String s = v.as<const char*>(); s.trim();
        if (!s.length()) return NAN;
        return s.toDouble();
    }
    return NAN;
}
static double jsonNumLoose(JsonVariantConst v) {
    if (v.isNull()) return NAN;
    if (v.is<const char*>()) {
        // "3.654/V" → 3.654（前缀数字）
        String s = v.as<const char*>();
        String digits;
        for (unsigned i = 0; i < s.length(); i++) {
            char c = s[i];
            if (isDigit((unsigned char)c) || c == '.') digits += c; else break;
        }
        return digits.length() ? digits.toDouble() : NAN;
    }
    return jsonNum(v);
}

/// "48V/50Ah" → (48, 50)；大小写不敏感、容忍空格
static bool parseSkuSpec(const String& type, double& outV, double& outAh) {
    int vIdx = -1, slashIdx = -1, ahIdx = -1;
    for (unsigned i = 0; i < type.length(); i++) {
        char c = toupper((unsigned char)type[i]);
        if (c == 'V' && vIdx < 0) vIdx = i;
        else if (c == '/' && vIdx >= 0 && slashIdx < 0) slashIdx = i;
        else if (c == 'A' && slashIdx >= 0) {
            if (i + 1 < type.length() && toupper((unsigned char)type[i+1]) == 'H') { ahIdx = i; break; }
        }
    }
    if (vIdx < 1 || slashIdx != vIdx + 1 || ahIdx < 0) return false;
    String sv = type.substring(0, vIdx);       sv.trim();
    String sa = type.substring(slashIdx + 1, ahIdx); sa.trim();
    if (!sv.length() || !sa.length()) return false;
    outV  = sv.toDouble();
    outAh = sa.toDouble();
    return outV > 0 && outAh > 0;
}

/// 单个云端接口调用：POST /api?action=xxx，body 为 JSON 明文
static bool cloudCall(const char* action, const String& extraJson,
                      DynamicJsonDocument& outDoc, String& errMsg) {
    WiFiClientSecure tls;
    tls.setInsecure();               // 与 iOS 版一致：直连不验证书
    tls.setTimeout(15000);
    HTTPClient http;
    String url = String("https://") + CLOUD_HOST + "/api?action=" + action;

    // body 基础字段 + extra
    DynamicJsonDocument body(1536);
    body["systemCode"] = "61";
    body["version"] = "6.40.10";
    body["appVersion"] = "7.0.53";
    body["action"] = action;
    body["token"] = g_cfg.token;
    body["ticket"] = g_cfg.ticket;
    body["chaosChangeBattery"] = true;
    body["os"] = "iOS";
    body["appName"] = "AppHelloPowerAliMP";
    if (extraJson.length()) {
        DynamicJsonDocument extra(1024);
        if (deserializeJson(extra, extraJson) == DeserializationError::Ok)
            for (JsonPair kv : extra.as<JsonObject>()) body[kv.key()] = kv.value();
    }
    String payload;
    serializeJson(body, payload);

    if (!http.begin(tls, url)) { errMsg = "TLS 连接建立失败"; return false; }
    http.addHeader("User-Agent", CLOUD_UA);
    http.addHeader("Origin", "https://m.hellobike.com");
    http.addHeader("Referer", "https://m.hellobike.com/");
    http.addHeader("systemCode", "63");
    http.addHeader("Content-Type", "text/plain;charset=UTF-8");
    int code = http.POST(payload);
    if (code != 200) { errMsg = String("HTTP ") + code; http.end(); return false; }
    String resp = http.getString();
    http.end();

    if (deserializeJson(outDoc, resp) != DeserializationError::Ok) { errMsg = "响应非 JSON"; return false; }
    long apiCode = jsonNum(outDoc["code"]) != NAN ? (long)jsonNum(outDoc["code"]) : -1;
    if (apiCode == 103) { errMsg = "凭据失效(code 103)：重新抓包哈啰 App 更新 token/ticket"; return false; }
    if (apiCode != 0)   { errMsg = String("云端 code=") + apiCode + " " + (outDoc["msg"] | String("")); return false; }
    return true;
}

/// 一次完整云端拉取（4 接口；getBatteryLifeInfo 失败则整体失败）
static bool cloudFetch() {
    if (!g_cfg.cloudEnabled || g_cfg.token.isEmpty() || g_cfg.ticket.isEmpty() || g_cfg.batteryNo.isEmpty())
        return false;

    DynamicJsonDocument doc(6144);
    String err;
    String bn = g_cfg.batteryNo;

    // 1) 电量 + 上报时间（必须成功）
    String extraLife = String("{\"waitBatteryLifeCmdResultFlag\":true,\"cityCode\":\"") +
                       g_cfg.cityCode + "\",\"batteries\":[{\"batteryNo\":\"" + bn + "\"}]}";
    if (!cloudCall("switchpower.user.getBatteryLifeInfo", extraLife, doc, err)) {
        g_cloud.valid = false;
        g_cloud.lastError = err;
        return false;
    }
    JsonObject bind = doc["data"]["bindBatteries"][0] | JsonObject();
    double pct = jsonNum(bind["hidedBatteryLife"]);
    if (isnan(pct)) pct = jsonNum(bind["batteryLife"]);
    if (isnan(pct)) { g_cloud.valid = false; g_cloud.lastError = "云端响应解析失败"; return false; }
    g_cloud.percent = (int)constrain(pct, 0, 100);
    double ms = jsonNum(bind["reportTime"]);
    g_cloud.reportTimeMs = (ms > 0) ? (long long)ms : 0;
    double lv = jsonNum(bind["level"]);
    g_cloud.healthLevel = isnan(lv) ? -1 : (int)lv;

    uint32_t nowMs = millis();
    g_cloud.fetchedMs = nowMs;
    g_cloud.reportAgeAtFetch = -1;
    if (ntpSynced() && g_cloud.reportTimeMs > 0)
        g_cloud.reportAgeAtFetch = (long long)max(0LL, (long long)time(nullptr) - g_cloud.reportTimeMs / 1000);

    // 2) BMS 实时镜像（失败不影响兜底）
    String extraBms = String("{\"batteries\":[{\"batteryNo\":\"") + bn + "\"}],\"batteryNo\":\"" + bn + "\"}";
    if (cloudCall("switchpower.sell.batteryInfo.status", extraBms, doc, err)) {
        JsonObject d = doc["data"] | JsonObject();
        g_cloud.voltageV = jsonNum(d["voltage"]);
        g_cloud.currentA = jsonNum(d["current"]);
        g_cloud.cellMaxV = jsonNumLoose(d["cellMaxVoltage"]);
        g_cloud.cellMinV = jsonNumLoose(d["cellMinVoltage"]);
        const char* tkeys[4] = {"batteryTemperatureOne","batteryTemperatureTwo",
                                "batteryTemperatureThree","batteryTemperatureFour"};
        int n = 0;
        for (int i = 0; i < 4; i++) {
            double t = jsonNum(d[tkeys[i]]);
            if (!isnan(t)) g_cloud.temps[n++] = t;
        }
        g_cloud.tempCount = n;
        g_cloud.mosTempC  = jsonNum(d["mosTemperature"]);
        g_cloud.envTempC  = jsonNum(d["envTemperature"]);
    }
    // 3) 租赁规格 "48V/50Ah"
    String extraSku = String("{\"cityCode\":\"") + g_cfg.cityCode + "\",\"adCode\":\"" + g_cfg.adCode + "\"}";
    if (cloudCall("switchpower.user.getReceiveBatteryInfoV3", extraSku, doc, err)) {
        JsonArray list = doc["data"]["batteryList"] | JsonArray();
        for (JsonObject it : list) {
            String no = (it["batteryNo"] | String(""));
            if (no != bn) continue;
            String type = (it["batteryType"] | String(""));
            double v, ah;
            if (parseSkuSpec(type, v, ah)) { g_cloud.skuVolt = v; g_cloud.skuAh = ah; }
            break;
        }
    }
    // 4) BMS 铭牌（标称容量 / 电池型号）
    if (cloudCall("switchpower.sell.bms.param.config", extraBms, doc, err)) {
        JsonArray plist = doc["data"]["parameterList"] | JsonArray();
        for (JsonObject p : plist) {
            String pname = (p["parameteryName"] | String(""));
            String pval  = (p["parameteryValue"] | String(""));
            if (pname.indexOf("标称容量") >= 0) {
                String digits;
                for (unsigned i = 0; i < pval.length(); i++)
                    if (isDigit((unsigned char)pval[i]) || pval[i] == '.') digits += pval[i];
                double v = digits.toDouble();
                if (v > 0) g_cloud.nameplateAh = v;
            } else if (pname.indexOf("电池型号") >= 0) {
                g_cloud.nameplateModel = pval;
            }
        }
    }
    // 容量口径：租赁规格优先，铭牌兜底；剩余容量 = pct × cap
    g_cloud.capacityAh = !isnan(g_cloud.skuAh) ? g_cloud.skuAh : g_cloud.nameplateAh;
    g_cloud.remainAh = (!isnan(g_cloud.capacityAh) && g_cloud.percent >= 0)
        ? round(g_cloud.percent / 100.0 * g_cloud.capacityAh * 10) / 10.0 : NAN;
    g_cloud.valid = true;
    g_cloud.lastError = "";
    return true;
}

// ==================== 兜底仲裁（对齐 CloudFallbackArbiter） ====================
struct Resolved {
    int      percent = -1;
    String   sourceTag;        // 蓝牙广播 / 哈啰云端 / 无数据
    double   voltageV = NAN, currentA = NAN, powerW = NAN;
    double   cellMaxV = NAN, cellMinV = NAN; int deltaMv = -1;
    double   temps[4]; int tempCount = 0; double mosTemp = NAN;
    double   capacityAh = NAN, remainAh = NAN, skuVolt = NAN;
    int      health = -1; String model;
    double   ageSec = NAN;      // 数据龄期
    String   deviceName;
    String   lastError;
};
static Resolved g_res;

static void resolve() {
    Resolved r;
    uint32_t nowMs = millis();
    bool bleFresh = g_ble.valid && (nowMs - g_ble.lastSeenMs) < 180*1000; // 对齐 xiaohaStaleTimeoutSec=180
    double cAge = cloudAgeSec(nowMs);
    bool cloudFresh = g_cloud.valid && g_cfg.cloudEnabled &&
                      !isnan(cAge) && cAge <= g_cfg.staleMinutes * 60.0;

    if (bleFresh) {
        r.percent = g_ble.percent;
        r.sourceTag = "蓝牙广播";
        r.ageSec = (double)(nowMs - g_ble.lastSeenMs) / 1000.0;
        r.deviceName = g_ble.rawName;
        // 广播只有 SOC；若云端新鲜且比广播"新 90s 以上"，用云端补电压/电流（不抢 SOC）
        if (cloudFresh && !isnan(cAge)) {
            double bAge = r.ageSec;
            if (cAge + 90.0 < bAge) {
                r.sourceTag = "哈啰云端";
                r.percent = g_cloud.percent;
                r.ageSec = cAge;
                r.deviceName = "电池 " + g_cfg.batteryNo;
            } else {
                r.voltageV = g_cloud.voltageV;
                r.currentA = g_cloud.currentA;
            }
        }
    } else if (cloudFresh) {
        r.percent = g_cloud.percent;
        r.sourceTag = "哈啰云端";
        r.ageSec = cAge;
        r.deviceName = "电池 " + g_cfg.batteryNo;
    } else if (g_cloud.valid && g_cloud.percent >= 0) {
        // 云端读数已过期（电池休眠长时间未上报）：仍显示，明确标注旧数据
        r.percent = g_cloud.percent;
        r.sourceTag = "云端(旧)";
        r.ageSec = cAge;
        r.deviceName = "电池 " + g_cfg.batteryNo;
    } else {
        r.sourceTag = g_cloud.valid ? (g_cloud.lastError.isEmpty() ? "无数据" : g_cloud.lastError) : "无数据";
        r.lastError = g_cloud.lastError;
    }

    // 云端镜像细节（无论当前来源，有就展示）
    if (g_cloud.valid) {
        if (isnan(r.voltageV)) r.voltageV = g_cloud.voltageV;
        if (isnan(r.currentA)) r.currentA = g_cloud.currentA;
        r.cellMaxV = g_cloud.cellMaxV;
        r.cellMinV = g_cloud.cellMinV;
        if (!isnan(r.cellMaxV) && !isnan(r.cellMinV))
            r.deltaMv = (int)round((r.cellMaxV - r.cellMinV) * 1000.0);
        for (int i = 0; i < g_cloud.tempCount; i++) r.temps[i] = g_cloud.temps[i];
        r.tempCount = g_cloud.tempCount;
        r.mosTemp = g_cloud.mosTempC;
        r.capacityAh = g_cloud.capacityAh;
        r.remainAh = g_cloud.remainAh;
        r.skuVolt = g_cloud.skuVolt;
        r.health = g_cloud.healthLevel;
        r.model = g_cloud.nameplateModel;
    }
    if (!isnan(r.voltageV) && !isnan(r.currentA)) r.powerW = r.voltageV * r.currentA;
    g_res = r;
}

// ==================== Web 服务器 ====================
static WebServer g_server(80);
static DNSServer g_dns;
static bool g_apActive = false;
static bool g_wifiConnected = false;
static uint32_t g_lastCloudMs = 0;
static uint32_t g_lastWifiTryMs = 0;

static String htmlEsc(const String& s) {
    String o; o.reserve(s.length() + 16);
    for (unsigned i = 0; i < s.length(); i++) {
        char c = s[i];
        if (c == '<') o += "&lt;"; else if (c == '>') o += "&gt;";
        else if (c == '&') o += "&amp;"; else if (c == '"') o += "&quot;";
        else o += c;
    }
    return o;
}

static String fmtAge(double sec) {
    if (isnan(sec)) return "--";
    if (sec < 90) return String((int)sec) + " 秒前";
    if (sec < 5400) return String((int)(sec / 60)) + " 分钟前";
    return String((int)(sec / 3600)) + " 小时前";
}
static String fmtNum(double v, int digits, const char* unit) {
    if (isnan(v)) return String("--") + unit;
    return String(v, digits) + unit;
}

static String apiJson() {
    resolve();
    JsonDocument d;
    d["percent"] = g_res.percent >= 0 ? g_res.percent : -1;
    d["source"] = g_res.sourceTag;
    d["device"] = g_res.deviceName;
    d["ageSec"] = isnan(g_res.ageSec) ? -1 : (int)g_res.ageSec;
    d["ageText"] = fmtAge(g_res.ageSec);
    if (!isnan(g_res.voltageV)) d["voltage"] = g_res.voltageV;
    if (!isnan(g_res.currentA)) d["current"] = g_res.currentA;
    if (!isnan(g_res.powerW))   d["power"] = g_res.powerW;
    if (!isnan(g_res.cellMaxV)) d["cellMax"] = g_res.cellMaxV;
    if (!isnan(g_res.cellMinV)) d["cellMin"] = g_res.cellMinV;
    if (g_res.deltaMv >= 0)     d["deltaMv"] = g_res.deltaMv;
    JsonArray t = d["temps"].to<JsonArray>();
    for (int i = 0; i < g_res.tempCount; i++) t.add(g_res.temps[i]);
    if (!isnan(g_res.mosTemp)) d["mosTemp"] = g_res.mosTemp;
    if (!isnan(g_res.remainAh)) d["remainAh"] = g_res.remainAh;
    if (!isnan(g_res.capacityAh)) d["capacityAh"] = g_res.capacityAh;
    if (!isnan(g_res.skuVolt)) d["skuVolt"] = g_res.skuVolt;
    if (g_res.health >= 0) d["health"] = g_res.health;
    if (g_res.model.length()) d["model"] = g_res.model;
    if (g_res.lastError.length()) d["error"] = g_res.lastError;

    JsonObject sys = d["sys"].to<JsonObject>();
    sys["rssi"] = WiFi.RSSI();
    sys["ip"] = WiFi.localIP().toString();
    sys["heap"] = (uint32_t)ESP.getFreeHeap();
    sys["upSec"] = (uint32_t)(millis() / 1000);
    sys["bleEn"] = g_cfg.bleEnabled;
    sys["cloudEn"] = g_cfg.cloudEnabled;
    sys["bleMac"] = g_ble.valid ? g_ble.mac : "";
    sys["blePct"] = g_ble.valid ? g_ble.percent : -1;
    sys["bleAge"] = g_ble.valid ? (int)((millis() - g_ble.lastSeenMs) / 1000) : -1;
    sys["timeSync"] = ntpSynced();

    String out; serializeJson(d, out); return out;
}

static const char DASHBOARD_HTML[] PROGMEM = R"html(<!DOCTYPE html>
<html lang="zh"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>小哈电量</title><style>
:root{color-scheme:light dark}
body{font-family:-apple-system,system-ui,sans-serif;margin:0;background:#0f1115;color:#e8eaed;
display:flex;justify-content:center;min-height:100vh}
main{width:100%;max-width:430px;padding:18px 16px 40px}
h1{font-size:17px;margin:6px 0 14px;color:#9aa0a6;font-weight:600}
.big{text-align:center;margin:8px 0 4px}
.big .pct{font-size:92px;font-weight:800;line-height:1;
font-variant-numeric:tabular-nums;background:linear-gradient(180deg,#4ade80,#16a34a);
-webkit-background-clip:text;background-clip:text;color:transparent}
.big .unit{font-size:22px;font-weight:700;color:#16a34a;vertical-align:18px}
.src{text-align:center;font-size:13px;color:#9aa0a6;margin-bottom:14px}
.src b{color:#67e8f9;font-weight:600}
.grid{display:grid;grid-template-columns:1fr 1fr;gap:10px}
.card{background:#1a1d23;border-radius:14px;padding:12px 14px}
.card .k{font-size:12px;color:#9aa0a6;margin-bottom:4px}
.card .v{font-size:20px;font-weight:700;font-variant-numeric:tabular-nums}
.card .v small{font-size:12px;color:#9aa0a6;font-weight:400}
.card .v.warn{color:#fbbf24}
.bar{background:#1a1d23;border-radius:14px;padding:14px;margin-top:10px}
.bar .track{height:10px;border-radius:5px;background:#2a2e36;overflow:hidden;margin-top:8px}
.bar .fill{height:100%;border-radius:5px;background:linear-gradient(90deg,#16a34a,#4ade80);transition:width .6s}
.err{color:#f87171;font-size:13px;margin-top:10px;text-align:center;min-height:18px}
.foot{text-align:center;font-size:11px;color:#5f6368;margin-top:18px}
a.cfg{display:block;text-align:center;color:#6b7280;font-size:12px;margin-top:10px}
.ble{background:#1a1d23;border-radius:14px;padding:12px 14px;margin-top:12px}
.ble .k{font-size:12px;color:#9aa0a6;margin-bottom:4px}
.ble .bm{font-size:12px;color:#9aa0a6;margin:6px 0}
.ble .bm a{color:#6b7280;text-decoration:none}
.sbtn{width:100%;margin-top:8px;background:#0c2a3d;color:#7dd3fc;border:1px solid #155e75;border-radius:10px;padding:9px;font-size:14px}
.dev{display:flex;align-items:center;gap:8px;background:#14171c;border-radius:10px;padding:8px 10px;margin-top:8px;font-size:13px}
.dev .n{flex:1;min-width:0}
.dev .r{color:#9aa0a6;font-size:11px}
.dev button{width:auto;margin:0;background:#16a34a;color:#fff;border:0;border-radius:8px;padding:6px 12px;font-size:12px;font-weight:600}
.dev button.cur{background:#374151}
</style></head><body><main>
<h1>🔋 小哈电量 · XiaohaMon</h1>
<div class="big"><span class="pct" id="pct">--</span><span class="unit">%</span></div>
<div class="src">来源 <b id="src">--</b> · <span id="age">--</span></div>
<div class="bar"><div class="track"><div class="fill" id="bar" style="width:0%"></div></div></div>
<div class="grid" style="margin-top:12px">
<div class="card"><div class="k">电压</div><div class="v" id="volt">--</div></div>
<div class="card"><div class="k">电流</div><div class="v" id="cur">--</div></div>
<div class="card"><div class="k">功率</div><div class="v" id="pow">--</div></div>
<div class="card"><div class="k">剩余容量</div><div class="v" id="rem">--</div></div>
<div class="card"><div class="k">单体 最高 / 最低</div><div class="v" id="cell">--</div></div>
<div class="card"><div class="k">单体压差</div><div class="v" id="delta">--</div></div>
<div class="card"><div class="k">温度</div><div class="v" id="temp" style="font-size:15px">--</div></div>
<div class="card"><div class="k">健康度 / 型号</div><div class="v" id="health" style="font-size:15px">--</div></div>
</div>
<div class="ble">
<div class="k">蓝牙绑定</div>
<div class="bm" id="bm">加载中…</div>
<button class="sbtn" id="scanBtn" onclick="scanBle()">📡 扫描附近电池</button>
<div id="devlist"></div>
<div style="margin-top:10px">
<button class="sbtn" id="advBtn" onclick="probeAdv()">🔍 抓广播原始包</button>
<button class="sbtn" id="gattBtn" onclick="probeGatt()">🔌 GATT 枚举</button>
</div>
<pre id="probe" style="white-space:pre-wrap;word-break:break-all;font-size:11px;color:#9aa0a6;background:#0b0e13;border:1px solid #232830;border-radius:8px;padding:8px;margin-top:8px;max-height:260px;overflow:auto"></pre>
</div>
<div class="err" id="err"></div>
<div class="foot" id="foot"></div>
<a class="cfg" href="/setup">⚙️ 设置（Wi-Fi / 凭据 / 重新绑定电池）</a>
<script>
function f1(n){return n==null?'--':Number(n).toFixed(1)}
async function tick(){
 try{
  const r=await fetch('/api');const d=await r.json();
  const p=d.percent;
  document.getElementById('pct').textContent = (p>=0?p:'--');
  document.getElementById('bar').style.width = (p>=0?p:0)+'%';
  document.getElementById('src').textContent = d.source||'--';
  document.getElementById('age').textContent = d.ageText||'';
  document.getElementById('volt').textContent = d.voltage!=null?f1(d.voltage)+' V':'--';
  document.getElementById('cur').textContent = d.current!=null?f1(d.current)+' A':'--';
  document.getElementById('pow').textContent = d.power!=null?f1(d.power)+' W':'--';
  document.getElementById('rem').innerHTML = d.remainAh!=null?f1(d.remainAh)+'<small> / '+f1(d.capacityAh)+'Ah</small>':'--';
  document.getElementById('cell').textContent = d.cellMax!=null?(f1(d.cellMax)+' / '+f1(d.cellMin)+' V'):'--';
  document.getElementById('delta').textContent = d.deltaMv!=null?d.deltaMv+' mV':'--';
  let t='--';
  if(d.temps&&d.temps.length)t=d.temps.map(x=>Math.round(x)+'℃').join(' ');
  if(d.mosTemp!=null)t+=(t=='--'?'':' · ')+'MOS '+Math.round(d.mosTemp)+'℃';
  document.getElementById('temp').textContent=t;
  let h=(d.health!=null?('健康 '+d.health):'--');
  if(d.model)h+=' · '+d.model;
  document.getElementById('health').textContent=h;
  document.getElementById('err').textContent=d.error||'';
  document.getElementById('foot').textContent='Wi-Fi '+d.sys.rssi+'dBm · '+d.sys.ip+' · 运行 '+Math.floor(d.sys.upSec/60)+' 分钟 · 可用内存 '+(d.sys.heap/1024).toFixed(0)+'KB';
 }catch(e){}
}
tick();setInterval(tick,2000);
async function refreshBound(){
 try{
  const d=await (await fetch('/api/scan')).json();
  document.getElementById('bm').innerHTML=(d.bound?('当前绑定：<b style="color:#67e8f9">'+d.bound+'</b>'):'当前绑定：自动（下一个发现的）')+' · <a href="#" onclick="unbind();return false;">解除绑定</a>';
 }catch(e){}
}
async function doBind(mac,pre){
 await fetch('/bind',{method:'POST',headers:{'Content-Type':'application/x-www-form-urlencoded'},body:'mac='+encodeURIComponent(mac)+'&prefix='+encodeURIComponent(pre||'')});
 scanBle();
}
async function unbind(){
 await fetch('/bind',{method:'POST',headers:{'Content-Type':'application/x-www-form-urlencoded'},body:'mac=none'});
 scanBle();
}
async function scanBle(){
 const b=document.getElementById('scanBtn');
 b.textContent='扫描中…（约 5 秒）';b.disabled=true;
 try{
  await fetch('/api/scan?kick=1');
  await new Promise(r=>setTimeout(r,5000));
  const d=await (await fetch('/api/scan')).json();
  const el=document.getElementById('devlist'); el.innerHTML='';
  if(!d.devices.length){
   el.innerHTML='<div style="color:#9aa0a6;font-size:12px;margin-top:8px">未发现小哈电池。电池休眠时不发蓝牙广播——把电池装上电动车（或轻晃唤醒）再扫描。</div>';
  }
  d.devices.forEach(v=>{
   const row=document.createElement('div');row.className='dev';
   row.innerHTML='<div class="n"><b>'+v.name+'</b><br><span class="r">'+v.mac+' · '+v.rssi+'dBm</span></div><span class="r">SOC '+v.soc+'%</span>';
   const btn=document.createElement('button');
   const isCur=(v.mac.toUpperCase()==d.bound.toUpperCase());
   btn.textContent=isCur?'当前绑定':'绑定';
   if(isCur)btn.className='cur';
   btn.onclick=()=>doBind(v.mac,v.prefix);
   row.appendChild(btn);el.appendChild(row);
  });
  document.getElementById('bm').innerHTML=(d.bound?('当前绑定：<b style="color:#67e8f9">'+d.bound+'</b>'):'当前绑定：自动（下一个发现的）')+' · <a href="#" onclick="unbind();return false;">解除绑定</a>';
 }catch(e){}
 b.textContent='📡 扫描附近电池';b.disabled=false;
}
async function probeAdv(){
 const el=document.getElementById('probe');
 el.textContent='抓取中…';
 try{ el.textContent=await (await fetch('/api/bleprobe?mode=adv')).text(); }catch(e){ el.textContent='请求失败'; }
}
async function probeGatt(ev){
 const b=document.getElementById('gattBtn'),el=document.getElementById('probe');
 b.textContent='枚举中…（约10秒）';b.disabled=true;el.textContent='连接电池中…';
 try{ el.textContent=await (await fetch('/api/bleprobe?mode=gatt')).text(); }catch(e){ el.textContent='请求失败'; }
 b.textContent='🔌 GATT 枚举';b.disabled=false;
}
refreshBound();
</script></main></body></html>)html";

static const char SETUP_HTML[] PROGMEM = R"html(<!DOCTYPE html>
<html lang="zh"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>设置 · 小哈电量</title><style>
body{font-family:-apple-system,system-ui,sans-serif;background:#0f1115;color:#e8eaed;margin:0;
display:flex;justify-content:center}main{width:100%;max-width:430px;padding:18px 16px 40px}
h1{font-size:17px;color:#9aa0a6;margin:6px 0 14px}
label{display:block;font-size:12px;color:#9aa0a6;margin:12px 0 4px}
input{width:100%;box-sizing:border-box;background:#1a1d23;border:1px solid #2a2e36;border-radius:10px;
color:#e8eaed;padding:10px 12px;font-size:15px}
button{width:100%;margin-top:18px;background:#16a34a;color:#fff;border:0;border-radius:10px;
padding:12px;font-size:16px;font-weight:700}
.b2{background:#374151;margin-top:8px}
.msg{color:#4ade80;font-size:13px;margin-top:10px;text-align:center}
</style></head><body><main>
<h1>⚙️ 设置</h1>
<form method="POST" action="/setup">
<label>Wi-Fi 名称（留空=跳过Wi-Fi，仅BLE+串口）</label><input name="ssid" value="__SSID__">
<label>Wi-Fi 密码</label><input name="pass" type="password" value="__PASS__">
<label>哈啰 Token</label><input name="token" value="__TOKEN__">
<label>哈啰 Ticket</label><input name="ticket" value="__TICKET__">
<label>电池编号 batteryNo</label><input name="bno" value="__BNO__">
<label>城市代码（可空）</label><input name="city" value="__CITY__">
<label>区域代码 adCode（可空）</label><input name="adcode" value="__AD__">
<label>云端过期阈值（分钟）</label><input name="stale" value="__STALE__">
<label>云端兜底开关（1开/0关）</label><input name="cloudEn" value="__CLOUDEN__">
<label>BLE 扫描开关（1开/0关）</label><input name="bleEn" value="__BLEEN__">
<label>绑定 MAC（清空=重新自动绑定下一个广播）</label><input name="bmac" value="__BMAC__">
<label>绑定名称前缀（可空）</label><input name="bpre" value="__BPRE__">
<button type="submit">保存并重启</button>
</form>
<div class="msg" id="msg"></div>
<button class="b2" onclick="fetch('/rebind').then(r=>location.reload())">清空绑定并重启</button>
<button class="b2" onclick="if(confirm('确定恢复出厂?'))fetch('/factory').then(()=>setTimeout(()=>location.reload(),1500))">恢复出厂设置</button>
</main></body></html>)html";

static void sendSetupPage() {
    String p = SETUP_HTML;
    p.replace("__SSID__", htmlEsc(g_cfg.wifiSsid));
    p.replace("__PASS__", g_cfg.wifiPass.length() ? "********" : "");
    p.replace("__TOKEN__", htmlEsc(g_cfg.token));
    p.replace("__TICKET__", htmlEsc(g_cfg.ticket));
    p.replace("__BNO__", htmlEsc(g_cfg.batteryNo));
    p.replace("__CITY__", htmlEsc(g_cfg.cityCode));
    p.replace("__AD__", htmlEsc(g_cfg.adCode));
    p.replace("__STALE__", String(g_cfg.staleMinutes));
    p.replace("__CLOUDEN__", g_cfg.cloudEnabled ? "1" : "0");
    p.replace("__BLEEN__", g_cfg.bleEnabled ? "1" : "0");
    p.replace("__BMAC__", htmlEsc(g_cfg.boundMac));
    p.replace("__BPRE__", htmlEsc(g_cfg.boundPrefix));
    g_server.send(200, "text/html", p);
}

static String scanJson() {
    String s = "{\"devices\":[";
    if (xSemaphoreTake(g_bleMux, pdMS_TO_TICKS(100))) {
        uint32_t now = millis();
        bool first = true;
        for (auto& d : g_discovered) {
            if (now - d.lastMs > 600000) continue;   // 10 分钟内见过的才列出
            if (!first) s += ",";
            first = false;
            s += "{\"name\":\"" + String(d.name) + "\",\"mac\":\"" + String(d.mac) +
                 "\",\"prefix\":\"" + String(d.prefix) + "\",\"rssi\":" + String((int)d.rssi) +
                 ",\"soc\":" + String(d.soc) + "}";
        }
        xSemaphoreGive(g_bleMux);
    }
    s += "],\"bound\":\"" + g_cfg.boundMac + "\",\"boundPrefix\":\"" + g_cfg.boundPrefix + "\"}";
    return s;
}

static void setupRoutes() {
    g_server.on("/", HTTP_GET, [] { g_server.send_P(200, "text/html", DASHBOARD_HTML); });
    g_server.on("/api", HTTP_GET, [] { g_server.send(200, "application/json", apiJson()); });
    g_server.on("/api/scan", HTTP_GET, [] {
        if (g_server.arg("kick") == "1") g_bleKick = true;   // 触发立即重扫一轮
        g_server.send(200, "application/json", scanJson());
    });
    g_server.on("/api/bleprobe", HTTP_GET, [] {
        String mode = g_server.arg("mode");
        if (mode == "gatt") {
            // 同步枚举 5~15 秒，期间该请求阻塞返回
            g_server.send(200, "text/plain; charset=utf-8", bleProbeGatt());
        } else {
            // 默认 mode=adv：最近捕获的原始广播
            String out;
            if (xSemaphoreTake(g_bleMux, pdMS_TO_TICKS(200))) {
                out = g_advCaptures;
                xSemaphoreGive(g_bleMux);
            }
            g_server.send(200, "text/plain; charset=utf-8",
                          out.length() ? out : String("暂无捕获——等电池广播一轮（~3 秒）再刷新"));
        }
    });
    g_server.on("/bind", HTTP_POST, [] {
        String mac = g_server.arg("mac"); mac.trim(); mac.toUpperCase();
        String pre = g_server.arg("prefix"); pre.trim(); pre.toUpperCase();
        if (mac.isEmpty() || mac == "NONE") {
            // 解除绑定：回到自动绑定模式
            g_cfg.boundMac = ""; g_cfg.boundPrefix = "";
            g_ble.valid = false;
            configSave();
            Serial.println("[BLE] binding cleared (web), auto-bind mode");
            g_server.send(200, "application/json", "{\"ok\":true,\"bound\":\"\"}");
            return;
        }
        if (mac.length() != 17 || mac[2] != ':') {
            g_server.send(400, "application/json", "{\"ok\":false,\"error\":\"bad mac\"}");
            return;
        }
        g_cfg.boundMac = mac; g_cfg.boundPrefix = pre;
        configSave();
        Serial.printf("[BLE] bound via web: %s (prefix %s)\n", mac.c_str(), pre.c_str());
        g_server.send(200, "application/json", "{\"ok\":true,\"bound\":\"" + mac + "\"}");
    });
    g_server.on("/setup", HTTP_GET, [] { sendSetupPage(); });
    g_server.on("/setup", HTTP_POST, [] {
        if (g_server.hasArg("ssid"))    g_cfg.wifiSsid  = g_server.arg("ssid");
        // 密码占位符不改原值
        if (g_server.hasArg("pass") && g_server.arg("pass") != "********")
            g_cfg.wifiPass = g_server.arg("pass");
        if (g_server.hasArg("token"))   g_cfg.token     = g_server.arg("token");
        if (g_server.hasArg("ticket"))  g_cfg.ticket    = g_server.arg("ticket");
        if (g_server.hasArg("bno"))     g_cfg.batteryNo = g_server.arg("bno");
        if (g_server.hasArg("city"))    g_cfg.cityCode  = g_server.arg("city");
        if (g_server.hasArg("adcode"))  g_cfg.adCode    = g_server.arg("adcode");
        if (g_server.hasArg("stale"))   g_cfg.staleMinutes = g_server.arg("stale").toInt();
        if (g_server.hasArg("cloudEn")) g_cfg.cloudEnabled = g_server.arg("cloudEn").toInt() != 0;
        if (g_server.hasArg("bleEn"))   g_cfg.bleEnabled   = g_server.arg("bleEn").toInt() != 0;
        if (g_server.hasArg("bmac"))    g_cfg.boundMac  = g_server.arg("bmac");
        if (g_server.hasArg("bpre"))    g_cfg.boundPrefix = g_server.arg("bpre");
        configSave();
        g_server.send(200, "text/html", "<meta charset='utf-8'><body style='background:#0f1115;color:#4ade80;font-family:sans-serif;text-align:center;padding-top:40vh'>已保存，重启中…</body>");
        delay(800);
        ESP.restart();
    });
    g_server.on("/rebind", HTTP_GET, [] {
        g_cfg.boundMac = ""; g_cfg.boundPrefix = "";
        g_ble.valid = false;
        configSave();
        g_server.send(200, "text/html", "<meta charset='utf-8'><body style='background:#0f1115;color:#4ade80;font-family:sans-serif;text-align:center;padding-top:40vh'>绑定已清空，重启中…</body>");
        delay(600);
        ESP.restart();
    });
    g_server.on("/factory", HTTP_GET, [] {
        g_prefs.clear();
        g_server.send(200, "text/html", "<meta charset='utf-8'><body style='background:#0f1115;color:#f87171;font-family:sans-serif;text-align:center;padding-top:40vh'>已恢复出厂，重启中…</body>");
        delay(800);
        ESP.restart();
    });
    // Captive portal：所有未知域名跳到设置页
    g_server.onNotFound([] {
        g_server.sendHeader("Location", "http://" + WiFi.softAPIP().toString() + "/setup", true);
        g_server.send(302, "text/plain", "");
    });
}

// ==================== 屏幕绘制（ASCII 界面，内置字体无法画中文） ====================
static String fmtAgeEn(double sec) {
    if (isnan(sec)) return "--";
    if (sec < 90)   return String((int)sec) + "s ago";
    if (sec < 5400) return String((int)(sec / 60)) + "m ago";
    return String((int)(sec / 3600)) + "h ago";
}

static void fmtAgeShort(char* out, size_t n, double sec) {
    if (isnan(sec)) { snprintf(out, n, "--"); return; }
    if (sec < 90)         snprintf(out, n, "%d秒前", (int)sec);
    else if (sec < 5400)  snprintf(out, n, "%d分前", (int)(sec / 60));
    else if (sec < 86400) snprintf(out, n, "%d时前", (int)(sec / 3600));
    else                  snprintf(out, n, "%d天前", (int)(sec / 86400));
}

static void drawScreen() {
    if (!g_gfx) return;
    resolve();                       // 保证拿到最新仲裁结果
    Arduino_GFX* g = g_gfx;
    g->fillScreen(RGB565_BLACK);
    char buf[64];

    // ===== SOC 标签 =====
    drawCn16Centered(g, 120, 74, "电池电量", C_MUTED);

    // ===== SOC 大数字 =====
    if (g_res.percent >= 0) {
        uint16_t socColor = g_res.percent >= 80 ? C_GREEN : (g_res.percent >= 20 ? C_TEXT : C_RED);
        char socNum[8];
        snprintf(socNum, sizeof(socNum), "%d", g_res.percent);
        int16_t wNum = widthNum64(socNum);
        int16_t x0 = 120 - (wNum + 4 + widthCn16("%")) / 2;
        drawNum64(g, x0, 140, socNum, socColor);
        drawCn16(g, x0 + wNum + 4, 140, "%", C_GREEN);
    } else {
        drawNum64Centered(g, 120, 140, "--", C_MUTED);
    }

    // ===== 来源徽章（药丸） =====
    bool cloud = g_res.sourceTag.indexOf("云端") >= 0;
    bool ble   = g_res.sourceTag.indexOf("广播") >= 0;
    bool stale = g_res.sourceTag.indexOf("旧") >= 0;
    uint16_t badgeFg, badgeBg;
    char ageTxt[24];
    if (ble) {
        fmtAgeShort(ageTxt, sizeof(ageTxt), g_res.ageSec);
        snprintf(buf, sizeof(buf), "蓝牙 · %s", ageTxt);
        badgeFg = C_GREEN; badgeBg = C_BADGE_GN;
    } else if (cloud) {
        fmtAgeShort(ageTxt, sizeof(ageTxt), g_res.ageSec);
        snprintf(buf, sizeof(buf), "%s · %s", stale ? "云端旧" : "哈啰云端", ageTxt);
        badgeFg = stale ? C_AMBER : C_CYAN;
        badgeBg = stale ? C_BADGE_GY : C_BADGE_CN;
    } else {
        snprintf(buf, sizeof(buf), "等待数据");
        badgeFg = C_MUTED; badgeBg = C_BADGE_GY;
    }
    int16_t bw = widthCn16(buf) + 20;
    g->fillRoundRect(120 - bw / 2, 160, bw, 22, 11, badgeBg);
    drawCn16Centered(g, 120, 176, buf, badgeFg);
}

// ==================== Wi-Fi / AP ====================
static void apStart() {
    WiFi.mode(WIFI_AP_STA);
    WiFi.softAP("XiaohaMon-Setup", "xiaohamon");
    g_apActive = true;
    g_dns.start(53, "*", WiFi.softAPIP());
    Serial.printf("[AP] XiaohaMon-Setup up, IP %s, pass: xiaohamon\n", WiFi.softAPIP().toString().c_str());
}

static void wifiSetup() {
    if (g_cfg.wifiSsid.isEmpty()) { apStart(); return; }
    WiFi.mode(WIFI_STA);
    WiFi.setSleep(false);            // BLE/Wi-Fi 共存下减少 Wi-Fi 掉线
    WiFi.begin(g_cfg.wifiSsid.c_str(), g_cfg.wifiPass.c_str());
    Serial.printf("[WiFi] connecting %s ", g_cfg.wifiSsid.c_str());
    uint32_t t0 = millis();
    while (WiFi.status() != WL_CONNECTED && millis() - t0 < 20000) { delay(250); Serial.print('.'); }
    if (WiFi.status() == WL_CONNECTED) {
        g_wifiConnected = true;
        Serial.printf(" OK，IP %s\n", WiFi.localIP().toString().c_str());
        if (MDNS.begin("xiaohamon")) Serial.println("[mDNS] http://xiaohamon.local");
    } else {
        Serial.println(" FAILED -> AP mode");
        apStart();
    }
    // NTP（云龄期计算需要）
    configTime(8 * 3600, 0, "ntp.aliyun.com", "ntp1.aliyun.com");
}

// ==================== 主流程 ====================
void setup() {
    Serial.begin(115200);
    delay(300);
    Serial.println("\n=== XiaohaMon ESP32-C3 ===");
    // 运行时分区表全量打印（诊断 NVS NOT_FOUND）
    esp_partition_iterator_t it = esp_partition_find(ESP_PARTITION_TYPE_ANY, ESP_PARTITION_SUBTYPE_ANY, nullptr);
    while (it) {
        const esp_partition_t* p = esp_partition_get(it);
        Serial.printf("[PT] %-10s type=%d sub=%d @0x%06x\n", p->label, p->type, p->subtype, p->address);
        it = esp_partition_next(it);
    }
    esp_partition_iterator_release(it);

    // ST7789 屏幕初始化
    g_bus = new Arduino_ESP32SPI(TFT_DC, TFT_CS, TFT_SCLK, TFT_MOSI, GFX_NOT_DEFINED /*MISO*/);
    g_gfx = new Arduino_ST7789(g_bus, TFT_RST, 0 /*rotation*/, true /*IPS 反色修复：黑底*/, 240, 240);
    if (g_gfx->begin(40000000L)) {
        pinMode(TFT_BL, OUTPUT);
        digitalWrite(TFT_BL, TFT_BL_ON);
        g_gfx->fillScreen(RGB565_BLACK);
        g_gfx->setTextColor(RGB565_GREEN); g_gfx->setTextSize(2);
        g_gfx->setCursor(20, 110); g_gfx->print("XiaohaMon boot...");
        Serial.println("[TFT] ST7789 init OK");
    } else {
        Serial.println("[TFT] init FAILED");
        delete g_gfx; g_gfx = nullptr;
    }

    configLoad();
    g_bleMux = xSemaphoreCreateMutex();

    if (g_cfg.bleEnabled) {
        NimBLEDevice::init("XiaohaMon");
        // 注意：不要在 init 后立即 setPower —— C3 控制器未完全就绪时
        // esp_ble_tx_power_set 会访问空队列导致 panic（实测崩溃点）。
        NimBLEScan* scan = NimBLEDevice::getScan();
        scan->setScanCallbacks(&g_scanCb, false);        // false = 不管理回调生命周期
        scan->setActiveScan(true);
        scan->setInterval(80);                           // 80ms 间隔 40ms 窗，兼顾共存
        scan->setWindow(40);
        scan->start(BLE_SCAN_WINDOW_S, false);           // 异步，onScanEnd 后重启
        Serial.println("[BLE] scan started (filter HBB...SOCxxx)");
    } else {
        Serial.println("[BLE] disabled (enable in /setup)");
    }

    wifiSetup();
    if (g_wifiConnected) {
        ArduinoOTA.setHostname("xiaohamon");
        ArduinoOTA.begin();
        Serial.println("[OTA] ArduinoOTA 已就绪");
    }
    setupRoutes();
    g_server.begin();
    if (g_lastCloudMs == 0) g_lastCloudMs = millis() - CLOUD_INTERVAL_MS + 3000; // 启动 3s 后首拉
}

static void wifiMaintain(uint32_t nowMs) {
    if (g_cfg.wifiSsid.isEmpty()) return;
    if (WiFi.status() == WL_CONNECTED) {
        if (!g_wifiConnected) { g_wifiConnected = true; Serial.printf("[WiFi] 已重连，IP %s\n", WiFi.localIP().toString().c_str()); }
        return;
    }
    g_wifiConnected = false;
    if (nowMs - g_lastWifiTryMs > WIFI_RETRY_MS) {
        g_lastWifiTryMs = nowMs;
        Serial.println("[WiFi] lost, reconnecting...");
        WiFi.disconnect();
        WiFi.begin(g_cfg.wifiSsid.c_str(), g_cfg.wifiPass.c_str());
        if (!g_apActive) apStart();   // 长期掉线也开 AP 保证可配置
    }
}

static void cloudMaintain(uint32_t nowMs) {
    if (!g_wifiConnected || !g_cfg.cloudEnabled) return;
    uint32_t interval = g_cloud.valid ? CLOUD_INTERVAL_MS : CLOUD_RETRY_MS;
    if (nowMs - g_lastCloudMs < interval) return;
    g_lastCloudMs = nowMs;
    Serial.println("[Cloud] fetching hellobike...");
    bool ok = cloudFetch();
    Serial.printf("[Cloud] %s %s\n", ok ? "OK" : "FAIL",
                  ok ? "" : ("· " + g_cloud.lastError).c_str());
    resolve();
}

static void bleMaintain(uint32_t nowMs) {
    if (!g_cfg.bleEnabled) return;
    NimBLEScan* scan = NimBLEDevice::getScan();
    if (g_bleKick) {
        // 网页点了扫描：本轮循环结束后立即重开一轮扫描窗
        if (!scan->isScanning()) {
            g_bleKick = false;
            scan->start(BLE_SCAN_WINDOW_S, false);
        }
        return;
    }
    if (!scan->isScanning() && nowMs - g_ble.lastSeenMs > BLE_SCAN_PERIOD_MS - BLE_SCAN_WINDOW_S * 1000) {
        scan->start(BLE_SCAN_WINDOW_S, false);   // onScanEnd 由回调自动结束，这里兜底重启
    }
}

void loop() {
    uint32_t nowMs = millis();
    if (g_apActive) g_dns.processNextRequest();
    g_server.handleClient();
    if (g_wifiConnected) ArduinoOTA.handle();
    wifiMaintain(nowMs);
    cloudMaintain(nowMs);
    bleMaintain(nowMs);
    if (g_gfx && nowMs - g_lastDrawMs > 1000) { g_lastDrawMs = nowMs; drawScreen(); }
    static uint32_t g_lastDiagMs = 0;
    if (nowMs - g_lastDiagMs > 30000) {
        g_lastDiagMs = nowMs;
        resolve();
        Serial.printf("[DISP] soc=%d%% src=%s age=%.0fs V=%.2f I=%.2f W=%.1f cellMax=%.3f capAh=%.1f temps=%d err=%s\n",
                      g_res.percent, g_res.sourceTag.c_str(), g_res.ageSec,
                      g_res.voltageV, g_res.currentA, g_res.powerW,
                      g_res.cellMaxV, g_res.capacityAh, g_res.tempCount,
                      g_res.lastError.length() ? g_res.lastError.c_str() : "-");
    }
    delay(2);
}
