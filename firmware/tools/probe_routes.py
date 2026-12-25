# -*- coding: utf-8 -*-
"""哈啰换电 action 路由探测：区分 code 0(有数据)/100(路由在但无权限)/104(路由不存在)。"""
import json, ssl, time, urllib.request

TOKEN   = "aa7174058c6c40ab84e28043f0c93280"
TICKET  = "MTc5NzI0OTk3OA==.WXTJiUYyDQh7tB53/K7Rq/IOlbG1MqPvwgw/6PKMa2c="
BATTERY = "8905088038"
UA = ("Mozilla/5.0 (iPhone; CPU iPhone OS 16_6_1 like Mac OS X) "
      "AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148; app=easybike; "
      "version=7.0.53; webContainer=realm_3.0.0")
CTX = ssl.create_default_context(); CTX.check_hostname = False; CTX.verify_mode = ssl.CERT_NONE
BN = {"batteries": [{"batteryNo": BATTERY}], "batteryNo": BATTERY}
EXTRA = dict(BN, cityCode="010", adCode="110113", userNewId="2786923654")

def call(action):
    body = {"systemCode": "61", "version": "6.40.10", "appVersion": "7.0.53",
            "action": action, "token": TOKEN, "ticket": TICKET,
            "chaosChangeBattery": True, "os": "iOS", "appName": "AppHelloPowerAliMP", **EXTRA}
    req = urllib.request.Request(
        "https://switchpowerapi.hellobike.com/api?action=" + action,
        data=json.dumps(body, ensure_ascii=False).encode("utf-8"),
        headers={"User-Agent": UA, "Origin": "https://m.hellobike.com",
                 "Referer": "https://m.hellobike.com/", "systemCode": "63",
                 "Content-Type": "text/plain;charset=UTF-8"}, method="POST")
    with urllib.request.urlopen(req, timeout=15, context=CTX) as r:
        return json.loads(r.read().decode("utf-8"))

CANDIDATES = [
    "switchpower.user.getBatteryDetail",  "switchpower.user.batteryDetail",
    "switchpower.user.getBatteryStatus",  "switchpower.user.getBatteryInfo",
    "switchpower.user.batteryInfo",       "switchpower.user.getBmsStatus",
    "switchpower.user.bmsStatus",         "switchpower.user.getBatteryRealtimeInfo",
    "switchpower.user.getRealtimeStatus", "switchpower.user.batteryMonitorInfo",
    "switchpower.user.queryBatteryStatus","switchpower.user.getBatteryMonitorInfo",
    "switchpower.user.batteryRealtimeInfo","switchpower.user.getBatteryVoltage",
    "switchpower.sell.getBatteryDetail",  "switchpower.sell.batteryDetail",
    "switchpower.sell.getBatteryStatus",  "switchpower.sell.batteryRealtime",
    "switchpower.sell.batteryMonitorInfo","switchpower.sell.realtimeInfo",
    "switchpower.swap.getBatteryStatus",  "switchpower.battery.status",
    "switchpower.battery.detail",         "switchpower.user.batteryData",
    "switchpower.user.getBmsInfo",        "switchpower.user.bmsInfo",
]

hits, exists = [], []
for act in CANDIDATES:
    try:
        r = call(act)
        c, m = r.get("code"), r.get("msg", "")
        if c == 0:
            hits.append((act, r))
            print(f"[HIT code=0 ] {act}  msg={m}")
            print(json.dumps(r, ensure_ascii=False)[:1200])
        elif c == 100:
            exists.append(act)
            print(f"[EXIST c=100] {act}  msg={m}")
        else:
            print(f"[  -  c={c}] {act}  msg={m}")
    except Exception as e:
        print(f"[EXC       ] {act}  {e}")
    time.sleep(0.3)

print("\n=== 路由存在(100 无权限) ==="); [print(" ", a) for a in exists]
print("=== 有数据(code 0) ==="); [print(" ", a) for a, _ in hits]
