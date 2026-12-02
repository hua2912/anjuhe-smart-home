#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
外部人体传感器模拟器（安居鹤 · 方案 4）

它扮演"另买的联网人体传感器"：每 N 秒往服务端 POST 一次 presence，
让传感器保持在线（last_seen_at 刷新），而"有没有活动"由 --mode 决定。

用法：
    # 一直有人走动（每 10 秒报 ON）—— 用来确认链路通、在线状态对
    python ext_pir_sim.py --token <令牌> --mode walk

    # 家里安静，但传感器在线（每 10 秒报 OFF）—— 用来等「长时间无活动」告警
    python ext_pir_sim.py --token <令牌> --mode idle

    # 只报一次
    python ext_pir_sim.py --token <令牌> --mode walk --once

    # 来回切换：走 30 秒、静 5 分钟，循环
    python ext_pir_sim.py --token <令牌> --mode cycle

拿到令牌：家属在 App 里「添加外部传感器」，或调
    POST /api/devices/{deviceId}/sensors/ext   （需要家属 owner 的登录态）
返回体里的 token 只出现这一次。

⚠️ 这个脚本是**演示与联调工具**，不要放进生产环境：它没有重试、没有本地缓存，
   断网期间的事件会直接丢掉（真实设备应当缓存后补报）。
"""

import argparse
import json
import time
import urllib.error
import urllib.request
from datetime import datetime


def post(base: str, token: str, presence: str, timeout: float = 5.0) -> tuple[int, str]:
    url = base.rstrip("/") + "/api/ext/ingest"
    body = json.dumps({"presence": presence}).encode("utf-8")
    req = urllib.request.Request(url, data=body, method="POST")
    req.add_header("Content-Type", "application/json")
    req.add_header("X-Sensor-Token", token)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return resp.status, resp.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode("utf-8", "replace")
    except Exception as e:                      # 网络不通：如实报，不假装成功
        return -1, str(e)


def main() -> None:
    ap = argparse.ArgumentParser(description="安居鹤外部人体传感器模拟器")
    ap.add_argument("--token", required=True, help="登记时返回的 32 位令牌")
    ap.add_argument("--server", default="http://127.0.0.1:8080", help="服务端地址")
    ap.add_argument("--interval", type=float, default=10.0, help="上报间隔（秒）")
    ap.add_argument("--mode", choices=["walk", "idle", "cycle"], default="idle",
                    help="walk=一直报有人 / idle=只报心跳无人 / cycle=走 30 秒静 300 秒循环")
    ap.add_argument("--once", action="store_true", help="只发一次")
    ap.add_argument("--walk-sec", type=float, default=30.0, help="cycle 模式下每轮走多久")
    ap.add_argument("--idle-sec", type=float, default=300.0, help="cycle 模式下每轮静多久")
    args = ap.parse_args()

    started = time.time()
    print(f"上报地址 {args.server}/api/ext/ingest  mode={args.mode}  间隔 {args.interval}s")
    while True:
        if args.mode == "walk":
            presence = "ON"
        elif args.mode == "idle":
            presence = "OFF"
        else:
            elapsed = (time.time() - started) % (args.walk_sec + args.idle_sec)
            presence = "ON" if elapsed < args.walk_sec else "OFF"

        code, text = post(args.server, args.token, presence)
        ts = datetime.now().strftime("%H:%M:%S")
        if code == 200:
            try:
                d = json.loads(text)
                print(f"[{ts}] {presence:3s} -> 200 {d.get('reading')} "
                      f"lastActive={d.get('lastActiveAt')}")
            except Exception:
                print(f"[{ts}] {presence:3s} -> 200 {text}")
        else:
            # 401 = 令牌不对；-1 = 连不上。都要让人一眼看出来，不能静默
            print(f"[{ts}] {presence:3s} -> {code} {text}")

        if args.once:
            return
        time.sleep(args.interval)


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        print("\n已停止")
