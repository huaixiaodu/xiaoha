# -*- coding: utf-8 -*-
"""batteryInfo.status 权限拒绝(code 100)的参数变体排查：确认是凭据无权限还是参数缺失。"""
import json, ssl, urllib.request

TOKEN   = "aa7174058c6c40ab84e28043f0c93280"
TICKET  = "MTc5NzI0OTk3OA==.WXTJiUYyDQh7tB53/K7Rq/IOlbG1MqPvwgw/6PKMa2c="
BATTERY = "8905088038"
UA = ("Mozilla/5.0 (iPhone; CPU iPhone OS 16_6_1 like Mac OS X) "
      "AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148; app=easybike; "
      "version=7.0.53; webContainer=realm_3.0.0")
CTX = ssl.create_default_context(); CTX.check_hostname = False; CTX.verify_mode = ssl.CERT_NONE

def call(action, body, hdr_sc="63"):
    req = urllib.request.Request(
        "https://switchpowerapi.hellobike.com/api?action=" + action,
        data=json.dumps(body, ensure_ascii=False).encode("utf-8"),
        headers={"User-Agent": UA, "Origin": "https://m.hellobike.com",
                 "Referer": "https://m.hellobike.com/", "systemCode": hdr_sc,
                 "Content-Type": "text/plain;charset=UTF-8"}, method="POST")
    with urllib.request.urlopen(req, timeout=20, context=CTX) as r:
        return json.loads(r.read().decode("utf-8"))

BASE = {"systemCode": "61", "version": "6.40.10", "appVersion": "7.0.53",
        "token": TOKEN, "ticket": TICKET, "chaosChangeBattery": True,
        "os": "iOS", "appName": "AppHelloPowerAliMP"}
ACT = "switchpower.sell.batteryInfo.status"
BN = {"batteries": [{"batteryNo": BATTERY}], "batteryNo": BATTERY}

variants = [
    ("A 原样(batteryNo+batteries)",        {**BASE, "action": ACT, **BN}, "63"),
    ("B +cityCode010/adCode110113",        {**BASE, "action": ACT, **BN, "cityCode": "010", "adCode": "110113"}, "63"),
    ("C +userNewId",                       {**BASE, "action": ACT, **BN, "userNewId": "2786923654"}, "63"),
    ("D +cityCode+userNewId+lng/lat",      {**BASE, "action": ACT, **BN, "cityCode": "010", "adCode": "110113",
                                            "userNewId": "2786923654",
                                            "lng": 116.59534450954861, "lat": 40.03073486328125}, "63"),
    ("E body systemCode=63",               {**{**BASE, "systemCode": "63"}, "action": ACT, **BN}, "63"),
    ("F 无 header systemCode",             {**BASE, "action": ACT, **BN}, ""),
    ("G 换前缀 user.batteryInfo.status",   {**BASE, "action": "switchpower.user.batteryInfo.status", **BN}, "63"),
    ("H 换名 batteryInfo",                 {**BASE, "action": "switchpower.sell.batteryInfo", **BN}, "63"),
    ("I 换名 batteryStatus",               {**BASE, "action": "switchpower.sell.batteryStatus", **BN}, "63"),
    ("J bms.param.config 原样",            {**BASE, "action": "switchpower.sell.bms.param.config", **BN}, "63"),
    ("K bms.info",                         {**BASE, "action": "switchpower.sell.bms.info", **BN}, "63"),
]
for tag, body, hdr in variants:
    try:
        r = call(body["action"], body, hdr)
        data = r.get("data")
        keys = list(data.keys())[:8] if isinstance(data, dict) else type(data).__name__
        print(f"{tag:34s} -> code={r.get('code')} msg={r.get('msg')} data_keys={keys}")
    except Exception as e:
        print(f"{tag:34s} -> EXC {e}")
