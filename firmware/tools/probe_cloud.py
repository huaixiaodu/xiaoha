# -*- coding: utf-8 -*-
"""逐字段复现固件 cloudCall 的请求，打印哈啰云端原始响应，验证 voltage/cellMaxVoltage 等字段是否存在。"""
import json, ssl, urllib.request

TOKEN   = "aa7174058c6c40ab84e28043f0c93280"
TICKET  = "MTc5NzI0OTk3OA==.WXTJiUYyDQh7tB53/K7Rq/IOlbG1MqPvwgw/6PKMa2c="
BATTERY = "8905088038"
UA = ("Mozilla/5.0 (iPhone; CPU iPhone OS 16_6_1 like Mac OS X) "
      "AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148; app=easybike; "
      "version=7.0.53; webContainer=realm_3.0.0")

BASE_BODY = {
    "systemCode": "61", "version": "6.40.10", "appVersion": "7.0.53",
    "token": TOKEN, "ticket": TICKET, "chaosChangeBattery": True,
    "os": "iOS", "appName": "AppHelloPowerAliMP",
}
EXTRA_BMS   = {"batteries": [{"batteryNo": BATTERY}], "batteryNo": BATTERY}
EXTRA_LIFE  = {"waitBatteryLifeCmdResultFlag": True, "cityCode": "",
               "batteries": [{"batteryNo": BATTERY}]}
EXTRA_SKU   = {"cityCode": "", "adCode": ""}

CTX = ssl.create_default_context()
CTX.check_hostname = False
CTX.verify_mode = ssl.CERT_NONE

def call(action, extra):
    body = dict(BASE_BODY); body["action"] = action; body.update(extra)
    req = urllib.request.Request(
        "https://switchpowerapi.hellobike.com/api?action=" + action,
        data=json.dumps(body, ensure_ascii=False).encode("utf-8"),
        headers={
            "User-Agent": UA,
            "Origin": "https://m.hellobike.com",
            "Referer": "https://m.hellobike.com/",
            "systemCode": "63",
            "Content-Type": "text/plain;charset=UTF-8",
        }, method="POST")
    with urllib.request.urlopen(req, timeout=20, context=CTX) as r:
        return json.loads(r.read().decode("utf-8"))

def dump(tag, obj):
    print("=" * 70); print("[" + tag + "]"); print(json.dumps(obj, ensure_ascii=False, indent=1)[:4000])

# 1) 电量
life = call("switchpower.user.getBatteryLifeInfo", EXTRA_LIFE)
dump("getBatteryLifeInfo", life)

# 2) BMS 实时（重点：看 data 下有没有 voltage/current/cellMaxVoltage）
st = call("switchpower.sell.batteryInfo.status", EXTRA_BMS)
dump("batteryInfo.status 原始", st)
d = st.get("data") or {}
print("-" * 70)
for k in ("voltage", "current", "cellMaxVoltage", "cellMinVoltage",
          "batteryTemperatureOne", "batteryTemperatureTwo",
          "batteryTemperatureThree", "batteryTemperatureFour",
          "mosTemperature", "envTemperature"):
    print(f"  {k:26s} = {d.get(k, '<字段不存在>')}")

# 3) 规格
sku = call("switchpower.user.getReceiveBatteryInfoV3", EXTRA_SKU)
dump("getReceiveBatteryInfoV3", sku)

# 4) BMS 铭牌
cfg = call("switchpower.sell.bms.param.config", EXTRA_BMS)
dump("bms.param.config", cfg)
