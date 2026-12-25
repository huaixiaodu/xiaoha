# -*- coding: utf-8 -*-
"""扫描小哈电池 BLE 广播：打印完整原始广播(manufacturer data / service uuids / txpower)。"""
import asyncio, sys, io
sys.stdout = io.TextIOWrapper(sys.stdout.buffer, encoding="utf-8", errors="replace")
from bleak import BleakScanner

def cb(dev, adv):
    name = dev.name or (adv.local_name or "")
    up = name.upper()
    if "HBB" not in up and not up.startswith("XH"):
        return
    print("=" * 72)
    print(f"name={name!r}  mac={dev.address}  rssi={adv.rssi}  txpower={adv.tx_power}")
    if adv.manufacturer_data:
        for cid, raw in adv.manufacturer_data.items():
            print(f"  mfg cid=0x{cid:04X} len={len(raw)} raw={raw.hex(' ')}")
            print(f"  bytes: {' '.join(f'{b:02X}({b:3d})' for b in raw)}")
    if adv.service_uuids:
        print(f"  service_uuids={adv.service_uuids}")
    if adv.service_data:
        for uid, raw in adv.service_data.items():
            print(f"  svc_data {uid} len={len(raw)} raw={raw.hex(' ')}")

async def main():
    print("扫描 20 秒，过滤 HBB/XH 广播 ...")
    async with BleakScanner(detection_callback=cb) as sc:
        await asyncio.sleep(20)
    print("扫描结束")

asyncio.run(main())
