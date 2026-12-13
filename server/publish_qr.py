#!/usr/bin/env python3
"""把实时二维码发布给 fan-out 服务。

两种来源：
  1) 教师端中继：--relay http://<教师PC>:8787/qr
  2) 单次二维码：--qr-content '<url>' 或 --qr-image qr.png

用法：
  python server/publish_qr.py --server http://127.0.0.1:8788 \
      --admin-token <token> --classroom-id 12345678 \
      --relay http://192.0.2.10:8787/qr
"""
from __future__ import annotations

import argparse
import json
import sys
import time
import urllib.request


def post_json(url: str, payload: dict, token: str, header: str = "X-Admin-Token") -> dict:
    req = urllib.request.Request(
        url,
        data=json.dumps(payload).encode(),
        headers={"Content-Type": "application/json", header: token},
        method="POST",
    )
    with urllib.request.urlopen(req, timeout=15) as resp:
        return json.loads(resp.read(200000))


def get_json(url: str, token: str, header: str = "X-Admin-Token") -> dict:
    req = urllib.request.Request(url, headers={header: token})
    with urllib.request.urlopen(req, timeout=15) as resp:
        return json.loads(resp.read(500000))


def fetch_relay(url: str) -> str | None:
    try:
        with urllib.request.urlopen(url, timeout=10) as resp:
            body = json.loads(resp.read(100000))
    except Exception:
        return None
    if body.get("code") != 0:
        return None
    return body.get("qrContent")


def decode_image(path: str) -> str:
    try:
        import cv2  # type: ignore
    except ImportError:
        raise SystemExit("--qr-image 需要安装 opencv-python")
    value, _, _ = cv2.QRCodeDetector().detectAndDecode(cv2.imread(path))
    if not value:
        raise SystemExit("截图中没有识别到二维码")
    return value


def wait_job(server: str, token: str, job_id: str, header: str, timeout: float = 20.0) -> dict:
    deadline = time.time() + timeout
    while time.time() < deadline:
        body = get_json(f"{server}/api/jobs/{job_id}", token, header)
        job = body.get("job") or {}
        if job.get("status") != "running":
            return job
        time.sleep(0.5)
    return {"id": job_id, "status": "timeout"}


def summarize(job: dict) -> dict:
    results = job.get("results") or []
    return {
        "job": job.get("id"),
        "status": job.get("status"),
        "total": job.get("total"),
        "verified": job.get("verified"),
        "ok": job.get("ok"),
        "durationMs": job.get("durationMs"),
        "grant": job.get("grant"),
        "users": [
            {
                "userId": r.get("userId"),
                "name": r.get("name"),
                "ok": r.get("ok"),
                "stage": r.get("stage"),
                "verifyCode": r.get("verifyCode"),
                "checkinCode": r.get("checkinCode"),
            }
            for r in results
        ],
    }


def main() -> int:
    p = argparse.ArgumentParser()
    p.add_argument("--server", default="http://127.0.0.1:8788")
    p.add_argument("--admin-token", default="")
    p.add_argument("--client-token", default="", help="扫码者自己的客户端令牌；带上后这次扫码会给他签发 AI grant")
    p.add_argument("--classroom-id", required=True)
    src = p.add_mutually_exclusive_group(required=True)
    src.add_argument("--relay")
    src.add_argument("--qr-content")
    src.add_argument("--qr-image")
    p.add_argument("--interval", type=float, default=0.8)
    p.add_argument("--once", action="store_true", help="只发布一次后退出")
    args = p.parse_args()

    token = args.client_token or args.admin_token
    header = "X-Client-Token" if args.client_token else "X-Admin-Token"
    if not token:
        raise SystemExit("需要 --admin-token 或 --client-token")

    server = args.server.rstrip("/")
    last = None
    while True:
        if args.relay:
            qr = fetch_relay(args.relay)
            if not qr:
                time.sleep(args.interval)
                continue
        elif args.qr_image:
            qr = decode_image(args.qr_image)
        else:
            qr = args.qr_content

        if qr != last:
            try:
                body = post_json(f"{server}/api/qr", {"classroomId": args.classroom_id, "qrContent": qr}, token, header)
            except Exception as exc:
                print("发布失败：", exc, file=sys.stderr)
                if args.once:
                    return 1
                time.sleep(args.interval)
                continue
            job = wait_job(server, token, body.get("jobId", ""), header)
            print(json.dumps(summarize(job), ensure_ascii=False), flush=True)
            last = qr

        if args.once or not args.relay:
            return 0
        time.sleep(args.interval)


if __name__ == "__main__":
    sys.exit(main())
