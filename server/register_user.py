#!/usr/bin/env python3
"""把手机上的风信子账号注册到 fan-out 服务。

用法：
  python server/register_user.py --server http://127.0.0.1:8788 \
      --admin-token <token> --classroom-id <课堂ID>

  # 也可以从 JSON 文件读取：{"cookie": "...", "user_id": "...", "name": "..."}
  python server/register_user.py --cookie-file me.json --classroom-id <课堂ID>

Cookie 只发送给本地/自建服务，不会打印。
"""
from __future__ import annotations

import argparse
import json
import os
import pathlib
import re
import shlex
import shutil
import subprocess
import sys
import urllib.request
from html import unescape

ADB = os.environ.get("ADB") or shutil.which("adb") or r"C:\platform-tools\adb.exe"


def read_phone_session(device: str, package: str, prefs: str) -> dict:
    # package/prefs 会拼进 su -c 的命令行：先做白名单校验并 shell 转义，避免命令注入。
    if not re.fullmatch(r"[A-Za-z0-9_.]+", package):
        raise SystemExit("包名不合法")
    if not re.fullmatch(r"[A-Za-z0-9_.]+\.xml", prefs):
        raise SystemExit("首选项文件名不合法")
    path = f"/data/data/{package}/shared_prefs/{prefs}"
    out = subprocess.run(
        [ADB, "-s", device, "exec-out", "su", "-c", f"cat {shlex.quote(path)}"],
        check=True, capture_output=True, timeout=20,
    ).stdout.decode("utf-8", "replace")

    def get(name: str) -> str:
        m = re.search(r'<string name="%s">(.*?)</string>' % re.escape(name), out, re.S)
        return unescape(m.group(1)) if m else ""

    cookie, uid = get("cookie"), get("uid")
    if not cookie or not uid:
        raise SystemExit("手机中没有找到有效会话，请先登录风信子")
    if cookie.startswith("v1.") or cookie.startswith("v1:"):
        raise SystemExit("客户端已改为加密存储（v1 密文），脚本读不到明文 Cookie；请改用 App 内的云端共享")
    return {"cookie": cookie, "user_id": uid, "name": get("name")}


def main() -> int:
    p = argparse.ArgumentParser()
    p.add_argument("--server", default="http://127.0.0.1:8788")
    p.add_argument("--admin-token", default="")
    p.add_argument("--device", default="", help="手机 adb 地址，形如 <手机IP>:<端口>")
    p.add_argument("--package", default="com.hyacinthus.rainclassroom")
    p.add_argument("--prefs", default="session.xml")
    p.add_argument("--cookie-file")
    p.add_argument("--classroom-id", action="append", default=[])
    p.add_argument("--token-out", default="", help="客户端令牌保存路径，默认 server/data/client-<userId>.token")
    args = p.parse_args()

    if args.cookie_file:
        data = json.load(open(args.cookie_file, encoding="utf-8"))
        session = {
            "cookie": data.get("cookie", ""),
            "user_id": data.get("user_id") or data.get("uid", ""),
            "name": data.get("name", ""),
        }
    else:
        if not args.device:
            raise SystemExit("未指定 --device，或改用 --cookie-file 直接读取 JSON")
        session = read_phone_session(args.device, args.package, args.prefs)

    payload = {
        "userId": str(session["user_id"]),
        "name": session.get("name", ""),
        "cookie": session["cookie"],
        "classroomIds": args.classroom_id,
    }
    req = urllib.request.Request(
        args.server.rstrip("/") + "/api/users/register",
        data=json.dumps(payload).encode(),
        headers={"Content-Type": "application/json", "X-Admin-Token": args.admin_token},
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=15) as resp:
            body = json.loads(resp.read(100000))
    except Exception as exc:
        print("注册失败：", exc, file=sys.stderr)
        return 1

    client_token = body.pop("clientToken", "")
    if client_token:
        out = args.token_out or str(
            pathlib.Path(__file__).resolve().parent / "data" / f"client-{payload['userId']}.token")
        pathlib.Path(out).parent.mkdir(parents=True, exist_ok=True)
        pathlib.Path(out).write_text(client_token, encoding="utf-8")
        print(f"客户端令牌已写入 {out}", file=sys.stderr)
    print(json.dumps(body, ensure_ascii=False))
    return 0 if body.get("code") == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
