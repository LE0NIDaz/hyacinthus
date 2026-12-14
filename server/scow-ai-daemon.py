#!/usr/bin/env python3
"""SCOW AI 服务守护：在天垓100 上跑一个 OpenAI 兼容后端，并把地址回写给 AI Gateway。

职责：
  - Cookie 失效只报警，不覆盖本地文件；
  - 没有 ykt-ai-srv 作业就提交，作业内起 vLLM（或自定义命令）；
  - 通过 SCOW 反代探活 /v1/models，成功后写 server/data/ai-backend.json；
  - 105 分钟提前提下一棒（作业上限 2 小时，Slurm 不能续时限）。

用法：
  set SCOW_COOKIE_FILE=<本机 cookie 文件绝对路径>
  set SCOW_MODEL_DIR=/data/home/<学号>/models/<模型目录>
  python server\\scow-ai-daemon.py --interval 120 --renew 6300

自定义启动命令（SCOW_SERVER_CMD，可用 {model_dir} {model_name} {port}）：
  set SCOW_SERVER_CMD=bash -lc "cd ~/ai && python -u serve.py --port {port}"

AI Gateway 侧对应环境变量：
  AI_PROVIDER=openai
  AI_HOST_HEADER=<集群反代域名>
  AI_INSECURE=1
  # AI_BASE_URL 不用设，守护会写 data/ai-backend.json
"""
from __future__ import annotations

import argparse
import json
import os
import pathlib
import sys
import time

import requests
import urllib3

urllib3.disable_warnings()

BASE = os.environ.get("SCOW_BASE", "").rstrip("/")
HOST_HEADER = os.environ.get("SCOW_HOST_HEADER", "")
CLUSTER = os.environ.get("SCOW_CLUSTER", "")
USER = os.environ.get("SCOW_USER_ID", "")
ACCOUNT = os.environ.get("SCOW_ACCOUNT", "")
PARTITION = os.environ.get("SCOW_PARTITION", "TRAIN")
QOS = os.environ.get("SCOW_QOS", "high")
HOME = os.environ.get("SCOW_HOME", f"/data/home/{USER}")
JOB_NAME = os.environ.get("SCOW_JOB_NAME", "ykt-ai-srv")
PORT = int(os.environ.get("SCOW_PORT", "18080"))
MODEL_DIR = os.environ.get("SCOW_MODEL_DIR", "")
MODEL_NAME = os.environ.get("SCOW_MODEL_NAME", "ykt-ai")
DTYPE = os.environ.get("SCOW_DTYPE", "float16")
MAX_LEN = os.environ.get("SCOW_MAX_MODEL_LEN", "8192")
GPU_COUNT = os.environ.get("SCOW_GPU_COUNT", "1")
CORES = os.environ.get("SCOW_CORES", "13")
MEMORY = os.environ.get("SCOW_MEMORY", "58084M")
ENV_ACTIVATE = os.environ.get("SCOW_ENV", "py310")
COOKIE_FILE = os.environ.get("SCOW_COOKIE_FILE") or (
    "/etc/scow/cookie.json" if pathlib.Path("/etc/scow/cookie.json").exists()
    else str(pathlib.Path.home() / ".scow-cookies.json")
)

ROOT = pathlib.Path(__file__).resolve().parent
DATA_DIR = ROOT / "data"
STATE_FILE = DATA_DIR / "scow-ai-state.json"
BACKEND_FILE = DATA_DIR / "ai-backend.json"
LOG_FILE = DATA_DIR / "scow-ai-daemon.log"

DEFAULT_CMD = (
    "bash -lc \"module load Anaconda3/2024.10-1 && source activate " + ENV_ACTIVATE + " && "
    "python -m vllm.entrypoints.openai.api_server "
    "--model {model_dir} --served-model-name {model_name} "
    "--host 0.0.0.0 --port {port} --dtype " + DTYPE + " "
    "--max-model-len " + MAX_LEN + " --trust-remote-code\""
)


def log(msg: str) -> None:
    line = f"[{time.strftime('%m-%d %H:%M:%S')}] {msg}"
    print(line, flush=True)
    DATA_DIR.mkdir(parents=True, exist_ok=True)
    with LOG_FILE.open("a", encoding="utf-8") as fh:
        fh.write(line + "\n")


def cookie_header() -> str:
    text = pathlib.Path(COOKIE_FILE).read_text(encoding="utf-8")
    try:
        data = json.loads(text)
    except json.JSONDecodeError:
        return text.strip()
    if isinstance(data, dict):
        if "cookie" in data:
            return str(data["cookie"])
        return "; ".join(f"{k}={v}" for k, v in data.items())
    return "; ".join(f"{c['name']}={c['value']}" for c in data if c.get("name"))


def sess() -> requests.Session:
    s = requests.Session()
    s.verify = False
    s.headers.update({
        "User-Agent": "Mozilla/5.0",
        "Accept": "application/json",
        "Content-Type": "application/json",
        "Cookie": cookie_header(),
    })
    if HOST_HEADER:
        s.headers["Host"] = HOST_HEADER
    return s


def load_state() -> dict:
    if STATE_FILE.exists():
        try:
            return json.loads(STATE_FILE.read_text(encoding="utf-8"))
        except json.JSONDecodeError:
            return {}
    return {}


def save_state(state: dict) -> None:
    DATA_DIR.mkdir(parents=True, exist_ok=True)
    STATE_FILE.write_text(json.dumps(state, ensure_ascii=False, indent=1), encoding="utf-8")


def running_jobs(s: requests.Session) -> list[dict]:
    r = s.get(f"{BASE}/api/job/getRunningJobs?cluster={CLUSTER}&userId={USER}", timeout=25)
    r.raise_for_status()
    return r.json().get("results", [])


def server_cmd() -> str:
    template = os.environ.get("SCOW_SERVER_CMD") or DEFAULT_CMD
    if "{model_dir}" in template and not MODEL_DIR:
        raise SystemExit("需要设置 SCOW_MODEL_DIR（或改用 SCOW_SERVER_CMD）")
    return template.format(model_dir=MODEL_DIR, model_name=MODEL_NAME, port=PORT)


def submit(s: requests.Session) -> int | None:
    body = {
        "cluster": CLUSTER,
        "command": server_cmd(),
        "jobName": JOB_NAME,
        "account": ACCOUNT,
        "partition": PARTITION,
        "qos": QOS,
        "coreCount": int(CORES),
        "nodeCount": 1,
        "gpuCount": int(GPU_COUNT),
        "memory": MEMORY,
        "maxTime": 2,
        "maxTimeUnit": 2,
        "workingDirectory": HOME,
        "save": False,
        "output": "ykt-ai/srv-%j.log",
        "errorOutput": "ykt-ai/srv-%j.err",
        "scriptOutput": "",
    }
    r = s.post(f"{BASE}/api/job/submitJob", data=json.dumps(body), timeout=30)
    if r.status_code != 201:
        log(f"提交失败 HTTP {r.status_code} {r.text[:160]}")
        return None
    job_id = json.loads(r.text)["jobId"]
    log(f"提交作业 {JOB_NAME} jobId={job_id}")
    return int(job_id)


def health(s: requests.Session, node: str) -> dict | None:
    if not node:
        return None
    url = f"{BASE}/api/proxy/{CLUSTER}/relative/{node}/{PORT}/v1/models"
    try:
        r = s.get(url, timeout=15, headers={"Host": HOST_HEADER} if HOST_HEADER else None)
    except Exception:
        return None
    if r.status_code != 200:
        return None
    try:
        return r.json()
    except json.JSONDecodeError:
        return None


def write_backend(node: str, job_id: int | None) -> None:
    DATA_DIR.mkdir(parents=True, exist_ok=True)
    backend = {
        "baseUrl": f"{BASE}/api/proxy/{CLUSTER}/relative/{node}/{PORT}/v1",
        "node": node,
        "model": MODEL_NAME,
        "jobId": job_id,
        "updatedAt": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
    }
    tmp = BACKEND_FILE.with_suffix(".tmp")
    tmp.write_text(json.dumps(backend, ensure_ascii=False, indent=1), encoding="utf-8")
    tmp.replace(BACKEND_FILE)
    log(f"后端就绪 node={node} job={job_id}")


def require_env() -> None:
    # 集群地址/集群名/学号/账号不随仓库分发，必须由使用者通过环境变量提供
    missing = [
        name for name, value in (
            ("SCOW_BASE", BASE), ("SCOW_CLUSTER", CLUSTER),
            ("SCOW_USER_ID", USER), ("SCOW_ACCOUNT", ACCOUNT),
        ) if not value
    ]
    if missing:
        raise SystemExit("请先设置环境变量：" + "、".join(missing))


def main() -> int:
    p = argparse.ArgumentParser()
    p.add_argument("--interval", type=int, default=120)
    p.add_argument("--renew", type=int, default=6300, help="作业运行多少秒后提前提下一棒")
    p.add_argument("--dry-run", action="store_true", help="只打印提交命令")
    args = p.parse_args()
    require_env()

    if args.dry_run:
        print(server_cmd())
        return 0

    state = load_state()
    state.setdefault("job_started", time.time())
    save_state(state)

    while True:
        try:
            cookie_header()
        except OSError as exc:
            log(f"读不到 Cookie 文件：{exc}")
            time.sleep(args.interval)
            continue

        s = sess()
        try:
            jobs = running_jobs(s)
        except Exception as exc:
            log(f"Cookie 失效或 SCOW 不可达：{exc}；请重新登录后重试")
            time.sleep(args.interval)
            continue

        mine = [j for j in jobs if j.get("name") == JOB_NAME]
        if not mine:
            job_id = submit(s)
            if job_id:
                state.update({"job_id": job_id, "job_started": time.time(), "node": None})
                save_state(state)
            time.sleep(args.interval)
            continue

        job = mine[0]
        node = str(job.get("nodelist") or "").strip()
        if not node:
            log(f"作业 {job.get('jobId')} 还在排队")
            time.sleep(args.interval)
            continue

        info = health(s, node)
        if info:
            if state.get("backend_node") != node or state.get("job_id") != job.get("jobId"):
                write_backend(node, job.get("jobId"))
                state.update({"backend_node": node, "job_id": job.get("jobId"), "node": node})
                save_state(state)
            age = time.time() - state.get("job_started", time.time())
            if age > args.renew:
                log(f"作业已运行 {int(age / 60)} 分钟，提交下一棒")
                job_id = submit(s)
                if job_id:
                    state.update({"job_id": job_id, "job_started": time.time(), "node": None})
                    save_state(state)
            else:
                models = [m.get("id") for m in (info.get("data") or [])]
                log(f"OK node={node} models={models}")
        else:
            log(f"作业 {job.get('jobId')} 在 {node}，等 /v1/models 就绪")
        time.sleep(args.interval)

    return 0


if __name__ == "__main__":
    sys.exit(main())
