#!/usr/bin/env python3
"""SCOW 探针：确认天垓100 上到底能跑什么，再决定 AI 后端怎么起。

做三件事：
  1. 提交一个短作业 ykt-probe，作业内收集 GPU / Python / vLLM / 模型目录信息；
  2. 把结果写到 $HOME/ykt-probe/probe.txt，并在 18081 端口用 http.server 暴露；
  3. 本机通过 SCOW 反代轮询取回 probe.txt，打印并保存到 server/data/scow-probe.txt。

用法：
  set SCOW_COOKIE_FILE=<本机 cookie 文件绝对路径>
  python server\\scow-probe.py
  python server\\scow-probe.py --no-submit   # 只取已有 ykt-probe 作业的结果

注意：集群域名通常只在校内网络 / 校园 DNS 下可解析；不在校内时本脚本会直接报解析失败。
"""
from __future__ import annotations

import argparse
import base64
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

JOB_NAME = "ykt-probe"
HOME = f"/data/home/{USER}"
PROBE_PORT = 18081
DATA_DIR = pathlib.Path(__file__).resolve().parent / "data"

PROBE_SH = r"""#!/usr/bin/env bash
module load Anaconda3/2024.10-1 >/dev/null 2>&1
source activate py310 >/dev/null 2>&1
cd "$HOME/ykt-probe" || exit 1
(python -m http.server __PORT__ >/dev/null 2>&1 &)
exec > "$HOME/ykt-probe/probe.txt" 2>&1
echo "=== host ==="
hostname; date; nproc; free -g | head -2
echo "=== gpu ==="
command -v ixsmi >/dev/null && ixsmi -L
command -v ixsmi >/dev/null && ixsmi | head -16
command -v nvidia-smi >/dev/null && nvidia-smi -L
echo "=== modules ==="
module -t avail 2>&1 | grep -Ei 'corex|iluvatar|anaconda|vllm|apptainer|singularity' | head -20
echo "=== python ==="
python -V
python - <<'PY'
from importlib.util import find_spec
import platform
print("python", platform.python_version())
try:
    import torch
    print("torch", torch.__version__, "cuda", torch.version.cuda)
    print("cuda_available", torch.cuda.is_available())
    if torch.cuda.is_available():
        print("device_count", torch.cuda.device_count())
        print("device0", torch.cuda.get_device_name(0))
        free, total = torch.cuda.mem_get_info(0)
        print("mem_gib", round(total / 1024 ** 3, 1))
except Exception as error:
    print("torch_error", type(error).__name__, str(error)[:200])
for name in ("vllm", "transformers", "sentencepiece", "fastapi", "uvicorn", "ixformer", "triton"):
    print(name, bool(find_spec(name)))
try:
    import vllm
    print("vllm_version", getattr(vllm, "__version__", "unknown"))
except Exception as error:
    print("vllm_import_error", type(error).__name__, str(error)[:200])
PY
echo "=== dtype ==="
python - <<'PY'
try:
    import torch
    if not torch.cuda.is_available():
        print("no cuda")
    else:
        for dtype in (torch.float32, torch.float16, torch.bfloat16, torch.int8):
            try:
                a = torch.randn(64, 128).to(dtype).cuda()
                b = torch.randn(128, 64).to(dtype).cuda()
                c = torch.mm(a, b) if dtype != torch.int8 else torch._int_mm(a, b)
                print(dtype, "ok", tuple(c.shape), bool(torch.isfinite(c.float()).all()))
            except Exception as error:
                print(dtype, "UNAVAILABLE", type(error).__name__, str(error)[:120])
except Exception as error:
    print("probe_error", type(error).__name__, str(error)[:200])
PY
echo "=== models ==="
ls -la "$HOME" 2>/dev/null | head -30
find "$HOME" -maxdepth 4 -name config.json -path '*model*' 2>/dev/null | head -20
find "$HOME" -maxdepth 3 -name '*.gguf' -size +100M 2>/dev/null | head -20
find "$HOME" -maxdepth 3 -name '*.safetensors' -size +100M 2>/dev/null | head -20
find "$HOME" -maxdepth 3 -name '*.bin' -size +100M 2>/dev/null | head -20
echo "=== ports ==="
(command -v ss >/dev/null && ss -ltn) || (netstat -ltn 2>/dev/null | head -20)
echo "=== done ==="
sleep 3000
"""


def cookie_header(path: str) -> str:
    text = pathlib.Path(path).read_text(encoding="utf-8")
    try:
        data = json.loads(text)
    except json.JSONDecodeError:
        return text.strip()
    if isinstance(data, dict):
        if "cookie" in data:
            return str(data["cookie"])
        return "; ".join(f"{k}={v}" for k, v in data.items())
    return "; ".join(f"{c['name']}={c['value']}" for c in data if c.get("name"))


def session(cookie: str) -> requests.Session:
    s = requests.Session()
    s.verify = False
    s.headers.update({
        "User-Agent": "Mozilla/5.0",
        "Accept": "application/json",
        "Content-Type": "application/json",
        "Cookie": cookie,
    })
    if HOST_HEADER:
        s.headers["Host"] = HOST_HEADER
    return s


def running_jobs(s: requests.Session) -> list[dict]:
    r = s.get(f"{BASE}/api/job/getRunningJobs?cluster={CLUSTER}&userId={USER}", timeout=25)
    r.raise_for_status()
    return r.json().get("results", [])


def submit(s: requests.Session, command: str) -> int:
    body = {
        "cluster": CLUSTER,
        "command": command,
        "jobName": JOB_NAME,
        "account": ACCOUNT,
        "partition": PARTITION,
        "qos": QOS,
        "coreCount": 4,
        "nodeCount": 1,
        "gpuCount": 1,
        "memory": "16G",
        "maxTime": 1,
        "maxTimeUnit": 2,
        "workingDirectory": HOME,
        "save": False,
        "output": "ykt-probe/probe-%j.log",
        "errorOutput": "ykt-probe/probe-%j.err",
        "scriptOutput": "",
    }
    r = s.post(f"{BASE}/api/job/submitJob", data=json.dumps(body), timeout=30)
    if r.status_code != 201:
        raise SystemExit(f"提交失败 HTTP {r.status_code}: {r.text[:200]}")
    return int(json.loads(r.text)["jobId"])


def fetch_probe(s: requests.Session, node: str) -> str | None:
    url = f"{BASE}/api/proxy/{CLUSTER}/relative/{node}/{PROBE_PORT}/probe.txt"
    try:
        r = s.get(url, timeout=20, headers={"Host": HOST_HEADER} if HOST_HEADER else None)
    except Exception:
        return None
    if r.status_code != 200:
        return None
    return r.text


def default_cookie_file() -> str:
    env = os.environ.get("SCOW_COOKIE_FILE")
    if env:
        return env
    shared = pathlib.Path("/etc/scow/cookie.json")
    if shared.exists():
        return str(shared)
    return str(pathlib.Path.home() / ".scow-cookies.json")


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
    p.add_argument("--cookie-file", default=default_cookie_file())
    p.add_argument("--no-submit", action="store_true")
    p.add_argument("--timeout", type=int, default=600)
    args = p.parse_args()
    require_env()

    try:
        cookie = cookie_header(args.cookie_file)
    except OSError as exc:
        raise SystemExit(f"读不到 Cookie 文件：{exc}")
    s = session(cookie)

    try:
        jobs = running_jobs(s)
    except Exception as exc:
        raise SystemExit(f"SCOW 不可达（{BASE} 通常需要校内网络）：{exc}")

    job = next((j for j in jobs if j.get("name") == JOB_NAME), None)
    job_id = None
    if not args.no_submit:
        script = PROBE_SH.replace("__PORT__", str(PROBE_PORT))
        encoded = base64.b64encode(script.encode()).decode()
        command = (
            f'bash -lc "mkdir -p $HOME/ykt-probe && '
            f'echo {encoded} | base64 -d > $HOME/ykt-probe/probe.sh && '
            f'bash $HOME/ykt-probe/probe.sh"'
        )
        job_id = submit(s, command)
        print(f"已提交 {JOB_NAME} jobId={job_id}", flush=True)
    elif job:
        job_id = job.get("jobId")
        print(f"复用运行中的 jobId={job_id}", flush=True)
    else:
        raise SystemExit("没有运行中的 ykt-probe 作业；去掉 --no-submit 重新提交")

    deadline = time.time() + args.timeout
    node = job.get("nodelist") if job else ""
    while time.time() < deadline:
        time.sleep(5)
        try:
            current = [j for j in running_jobs(s) if str(j.get("jobId")) == str(job_id)]
        except Exception:
            current = []
        if current and current[0].get("nodelist"):
            node = current[0]["nodelist"]
        if node:
            text = fetch_probe(s, node)
            if text and "=== done ===" in text:
                DATA_DIR.mkdir(parents=True, exist_ok=True)
                (DATA_DIR / "scow-probe.txt").write_text(text, encoding="utf-8")
                print(text)
                print(f"已保存 {DATA_DIR / 'scow-probe.txt'}")
                return 0
        print(f"等待作业/反代 node={node or '-'}", flush=True)

    print("超时：作业可能还在排队，或 vLLM/反代端口没起来。用 --no-submit 再取一次。", file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main())
