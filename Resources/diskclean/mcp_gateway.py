"""mcp_gateway.py — Python 项目调别的 App：先走 AI网关，网关不通再直连（规范第 9 节）。只用标准库。

    import mcp_gateway as gw
    gw.CALLER = "novel2drama"                                   # 自己的 MCP 名
    r = gw.call_app("aizuotu", "generate_image", {"prompt": "…", "wait_seconds": 0})
    r = gw.call_cli("modelshelf", ["find", "qwen", "--json"])
    r.ok / r.text / r.result / r.route（"gateway" 或 "direct"）/ r.job_id / r.json()

按能力调用（规范第 10 节，推荐）：不写死找谁，由网关按首选顺序挑一家，r.provider 是实际做的 App。
    r = gw.call_capability("出图", {"prompt": "…", "out_path": "/…/a.png", "confirm": True})
    r = gw.call_capability("文字分析", {"system": "…", "prompt": "…"}, fallback=自己直连的函数)
网关不通时：有 fallback 就用它（fallback(args) 返回 CallResult，要填 provider / provider_tool）；
没有就按本机缓存的注册表 registry.json 找一家直连。都会记下来，网关起来后补报。

网关（127.0.0.1:47840）开着：经网关调用，自动带上调用方和方式，长任务在网关里排队，可暂停 / 调顺序。
网关不通：直接调（MCP 按网关清单 apps.json 里登记的命令启动对方的 --mcp，没有再看 Claude 配置；CLI 直接跑），
同时在后台把网关拉起来，并把这次调用记到 ~/Library/Application Support/MCPGateway/spool/<caller>.jsonl，网关起来后自动补报。
需要一直开着对方 MCP 的（比如轮询任务），自己保留直连客户端，用 report_direct() 补记。
"""
from __future__ import annotations

import json
import os
import socket
import subprocess
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
from dataclasses import dataclass, field
from pathlib import Path

CALLER = ""
PORT = 47840
GATEWAY = f"http://127.0.0.1:{PORT}"
BUNDLE_ID = "local.jason.mcpgateway"
SPOOL = Path.home() / "Library/Application Support/MCPGateway/spool"
REGISTRY = Path.home() / "Library/Application Support/MCPGateway/registry.json"


@dataclass
class CallResult:
    ok: bool
    text: str = ""
    result: dict = field(default_factory=dict)
    route: str = "gateway"
    transport: str = "mcp"
    job_id: str = ""
    exit_code: int = 0
    stderr: str = ""
    error: str = ""
    provider: str = ""          # 按能力调用时：实际做事的 App
    provider_tool: str = ""
    task_url: str = ""          # 点一下跳到被调用 App 里这个任务（MCP-SPEC 10f）
    handoff: str = ""           # 一行标记：「出图 · 交给 ChatGPT · 完成」

    def json(self):
        try:
            return json.loads(self.text)
        except Exception:
            return None


def _me() -> str:
    return CALLER or "unknown-app"


def first_text(r: dict) -> str:
    return "\n".join(c.get("text", "") for c in (r or {}).get("content", []) if isinstance(c, dict) and "text" in c)


_gateway_off_until = 0.0


def gateway_ready() -> bool:
    """真要调用别的 App 之前用这个。App 之间一律走网关: 网关忙就再等等, 没开就拉起来等它 (最多约 15 秒);
    确实起不来才返回 False, 调用方直连并补报, 60 秒内不再这样等。"""
    global _gateway_off_until
    if gateway_up() or gateway_up(5):
        return True
    if time.time() < _gateway_off_until:
        return False
    launch_gateway()
    end = time.time() + 12
    while time.time() < end:
        time.sleep(0.5)
        if gateway_up():
            return True
    _gateway_off_until = time.time() + 60
    return False


def gateway_up(timeout: float = 1.5) -> bool:
    try:
        with urllib.request.urlopen(f"http://127.0.0.1:{PORT}/health", timeout=timeout) as r:
            return r.status == 200
    except Exception:
        return False


TOKEN_FILE = Path.home() / "Library/Application Support/MCPGateway/token"


def _headers() -> dict:
    """本机口令：网关每次启动生成，写操作和调用类接口要带（文件权限 600）。每次现读，网关重启换了也跟得上。"""
    h = {"Content-Type": "application/json"}
    try:
        t = TOKEN_FILE.read_text().strip()
        if t:
            h["Authorization"] = "Bearer " + t
    except Exception:
        pass
    return h


def _post(path: str, body: dict, timeout: float):
    """返回 (JSON 或 None, 是否网络错误)。超时不算网络错误（任务已经交给网关，不再重复直连）。"""
    req = urllib.request.Request(f"http://127.0.0.1:{PORT}{path}", data=json.dumps(body).encode(),
                                 headers=_headers())
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return json.loads(r.read() or b"{}"), False
    except urllib.error.HTTPError as e:
        try:
            return json.loads(e.read() or b"{}"), False
        except Exception:
            return None, False
    except (TimeoutError, socket.timeout):   # 系统自带的 3.9 里 socket.timeout 还不是 TimeoutError，漏掉会把超时的任务再直连跑一遍
        return None, False
    except urllib.error.URLError as e:
        return None, not isinstance(e.reason, (TimeoutError, socket.timeout))
    except Exception:
        return None, True


def launch_gateway():
    try:
        subprocess.Popen(["/usr/bin/open", "-g", "-b", BUNDLE_ID, "--args", "--background"],
                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    except Exception:
        pass


def report_direct(server: str, tool: str, args: dict | None = None, ok: bool = True, ms: float = 0,
                  result: str = "", error: str = "", transport: str = "mcp"):
    """记一条直接调用，等网关起来补报。"""
    rec = {"id": str(uuid.uuid4()), "ts": time.time(), "caller": _me(), "server": server, "tool": tool,
           "transport": transport, "route": "direct", "args": args or {}, "ok": ok, "ms": ms,
           "result": (result or "")[:600], "error": (error or "")[:300]}
    try:
        SPOOL.mkdir(parents=True, exist_ok=True)
        with open(SPOOL / f"{_me()}.jsonl", "a", encoding="utf-8") as f:
            f.write(json.dumps(rec, ensure_ascii=False) + "\n")
    except Exception:
        pass


def _servers() -> dict:
    """有哪些 App、怎么启动：先读网关自己的清单 apps.json（网关没开也能读），再补上两份 Claude 配置里还有的。"""
    out = {}
    try:
        for k, v in json.loads((Path.home() / "Library/Application Support/MCPGateway/apps.json").read_text()).items():
            if v.get("command") or v.get("url"):
                x = dict(v)
                if not x.get("args") and not x.get("url"):
                    x["args"] = ["--mcp"]
                out[k] = x
    except Exception:
        pass
    for p in [Path.home() / ".claude.json", Path.home() / "Library/Application Support/Claude/claude_desktop_config.json"]:
        try:
            for k, v in (json.loads(p.read_text()).get("mcpServers") or {}).items():
                out.setdefault(k, v)
        except Exception:
            pass
    return out


def direct_mcp(server: str, tool: str, args: dict, timeout: float = 900, cfg: dict | None = None) -> dict:
    """不经网关：按 Claude 配置（或注册表）里登记的命令启动对方的 MCP，调一次就关。"""
    cfg = cfg or _servers().get(server)
    if not cfg or not cfg.get("command"):
        raise RuntimeError(f"网关不通，Claude 配置里也没有 {server} 的启动命令")
    env = {**os.environ, **(cfg.get("env") or {})}
    env["PATH"] = f"{Path.home()}/.local/bin:/opt/homebrew/bin:/usr/local/bin:" + env.get("PATH", "")
    p = subprocess.Popen([cfg["command"], *(cfg.get("args") or [])], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                         stderr=subprocess.DEVNULL, env=env, text=True, bufsize=1)
    lines: list[str] = []
    cv = threading.Condition()

    def reader():
        for ln in p.stdout:
            with cv:
                lines.append(ln)
                cv.notify_all()
        with cv:
            lines.append("")
            cv.notify_all()

    threading.Thread(target=reader, daemon=True).start()
    deadline = time.time() + timeout

    def send(o):
        p.stdin.write(json.dumps(o, ensure_ascii=False) + "\n")
        p.stdin.flush()

    def wait(mid):
        while True:
            with cv:
                while not lines:
                    left = deadline - time.time()
                    if left <= 0 or not cv.wait(left):
                        raise TimeoutError(f"{server} 没有回应（{int(timeout)} 秒）")
                ln = lines.pop(0)
            if ln == "":
                raise RuntimeError(f"{server} 的 MCP 进程退出了")
            try:
                o = json.loads(ln)
            except Exception:
                continue
            if o.get("id") == mid:
                if "error" in o:
                    raise RuntimeError(o["error"].get("message", "出错"))
                return o.get("result") or {}

    try:
        send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {
            "protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": _me(), "version": "1"}}})
        wait(1)
        send({"jsonrpc": "2.0", "method": "notifications/initialized"})
        send({"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": tool, "arguments": args}})
        return wait(2)
    finally:
        try:
            p.stdin.close()
            p.terminate()
        except Exception:
            pass


def call_app(server: str, tool: str, args: dict | None = None, timeout: float = 900,
             ref: str = "", return_url: str = "", private: bool | None = None) -> CallResult:
    """调别的 App 的 MCP 工具：先网关，网关不通直连并记下补报。
    ref / return_url 同 call_capability（MCP-SPEC 10f）；结果的 task_url 点了跳到对方这个任务，handoff 是一行标记。
    private 同 call_capability：None = 按网关里这个 App 的设置；False 只给确实公开的内容用（例如公开博客的译文），True = 不给云端。"""
    args = args or {}
    t0 = time.time()
    if gateway_ready():
        body = {"caller": _me(), "server": server, "tool": tool, "args": args, "timeout": timeout}
        if private is not None:
            body["private"] = bool(private)
        if ref:
            body["ref"] = ref
        if return_url:
            body["returnUrl"] = return_url
        o, net_err = _post("/api/call", body, timeout + 30)
        if o is not None:
            r = o.get("result") or {}
            return CallResult(ok=bool(o.get("ok")), text=first_text(r), result=r, route="gateway", transport="mcp",
                              job_id=o.get("jobId", ""), error=o.get("error", ""),
                              task_url=o.get("taskUrl", ""), handoff=o.get("handoff", ""))
        if not net_err:
            return CallResult(ok=False, error="网关超时")
    launch_gateway()
    try:
        r = direct_mcp(server, tool, args, timeout)
        out = CallResult(ok=not r.get("isError"), text=first_text(r), result=r, route="direct", transport="mcp")
    except Exception as e:
        out = CallResult(ok=False, route="direct", transport="mcp", error=str(e))
    report_direct(server, tool, args, out.ok, (time.time() - t0) * 1000, out.text, out.error)
    return out


def call_cli(command: str, argv: list[str], timeout: float = 120) -> CallResult:
    """调别的 App 的命令行（~/.local/bin/<command>）：先网关，网关不通直接跑并记下补报。"""
    t0 = time.time()
    if gateway_ready():
        o, net_err = _post("/api/call", {"caller": _me(), "transport": "cli", "command": command, "argv": argv,
                                         "timeout": timeout}, timeout + 30)
        if o is not None and "exitCode" in o:
            return CallResult(ok=bool(o.get("ok")), text=o.get("stdout", ""), route="gateway", transport="cli",
                              job_id=o.get("jobId", ""), exit_code=int(o.get("exitCode", -1)), stderr=o.get("stderr", ""))
        if o is None and not net_err:
            return CallResult(ok=False, transport="cli", error="网关超时")
    launch_gateway()
    exe = str(Path.home() / ".local/bin" / command)
    try:
        p = subprocess.run([exe, *argv], capture_output=True, text=True, timeout=timeout)
        out = CallResult(ok=p.returncode == 0, text=p.stdout, route="direct", transport="cli", exit_code=p.returncode,
                         stderr=p.stderr, error="" if p.returncode == 0 else p.stderr[:300])
    except Exception as e:
        out = CallResult(ok=False, route="direct", transport="cli", exit_code=-1, error=str(e))
    report_direct(command, " ".join([command, *argv[:1]]), {"argv": argv}, out.ok, (time.time() - t0) * 1000,
                  out.text, out.error, transport="cli")
    return out


def _registry() -> dict:
    try:
        return json.loads(REGISTRY.read_text())
    except Exception:
        return {}


def registry_order(capability: str) -> list[str]:
    """网关不通时：按本机缓存的注册表，这个调用方做这件事的顺序（["app.tool", …]）。"""
    cap = (_registry().get("capabilities") or {}).get(capability) or {}
    return (cap.get("callers") or {}).get(_me()) or cap.get("order") or []


def call_capability(capability: str, args: dict | None = None, timeout: float = 900, fallback=None,
                    ref: str = "", return_url: str = "", wait: bool = True, private: bool | None = None) -> CallResult:
    """按能力调用（规范第 10 节）：先网关（网关按首选挑一家）；网关不通用 fallback 或注册表直连，并记下补报。

    MCP-SPEC 10f：ref 是你自己这边的任务编号，return_url 是跳回你这边这个任务的地址（被调用的 App 显示「来自 你」）。
    结果里 task_url 点了跳到对方这个任务，handoff 是一行标记「出图 · 交给 ChatGPT · 完成」。
    wait=False：马上返回（带 job_id / task_url），之后用 job_status(ref=...) 看「进行中 40%」。
    private=True：私密任务，只交给本机的提供者，云端的跳过，本机做不了就报错（10.5）；None = 按网关里这个 App 的设置 / 默认。
    """
    args = args or {}
    t0 = time.time()
    if gateway_ready():
        body = {"caller": _me(), "capability": capability, "args": args, "timeout": timeout}
        if ref:
            body["ref"] = ref
        if return_url:
            body["returnUrl"] = return_url
        if not wait:
            body["async"] = True
        if private is not None:
            body["private"] = bool(private)
        o, net_err = _post("/api/call", body, timeout + 60)
        if o is not None:
            r = o.get("result") or {}
            return CallResult(ok=bool(o.get("ok")), text=first_text(r), result=r, route="gateway", job_id=o.get("jobId", ""),
                              error=o.get("error", ""), provider=o.get("provider", ""), provider_tool=o.get("providerTool", ""),
                              task_url=o.get("taskUrl", ""), handoff=o.get("handoff", ""))
        if not net_err:
            return CallResult(ok=False, error="网关超时")
    launch_gateway()
    out = CallResult(ok=False, route="direct", error=f"网关不通，也找不到能「{capability}」的 App")
    if fallback is not None:
        try:
            out = fallback(args)
        except Exception as e:
            out = CallResult(ok=False, error=str(e))
        out.route = "direct"
        server, tool = out.provider, out.provider_tool
        if not server:
            # 兜底没说是谁做的：按本机缓存的注册表取首选提供者补报，查不到写「没人能做」，不写 unknown
            first = next((k for k in registry_order(capability) if k.partition(".")[0] != _me()), "")
            server, tool = (first.partition(".")[0], first.partition(".")[2]) if first else (f"没人能做：{capability}", capability)
        report_direct(server, tool or capability, args, out.ok, (time.time() - t0) * 1000, out.text, out.error)
        return out
    apps = _registry().get("apps") or {}
    order = registry_order(capability)
    # 私密：网关不通时也只直连本机的提供者，云端的跳过
    if private if private is not None else (apps.get(_me()) or {}).get("private"):
        provs = ((_registry().get("capabilities") or {}).get(capability) or {}).get("providers") or []
        cloud = {p.get("key") for p in provs if p.get("where") == "云端"}
        order = [k for k in order if k not in cloud and (apps.get(k.partition(".")[0]) or {}).get("where") != "云端"]
        if not order:
            return CallResult(ok=False, route="direct", error=f"这是私密任务，本机没有能「{capability}」的")
    for key in order:
        server, _, tool = key.partition(".")
        a = apps.get(server) or {}
        cfg = {"command": a["command"], "args": a.get("args") or []} if a.get("command") else None
        t1 = time.time()
        try:
            r = direct_mcp(server, tool, args, timeout, cfg=cfg)
            out = CallResult(ok=not r.get("isError"), text=first_text(r), result=r, route="direct", provider=server, provider_tool=tool)
        except Exception as e:
            out = CallResult(ok=False, route="direct", error=str(e), provider=server, provider_tool=tool)
        report_direct(server, tool, args, out.ok, (time.time() - t1) * 1000, out.text, out.error)
        if out.ok:
            break
    return out


def job_status(job_id: str = "", ref: str = "") -> dict | None:
    """看一个交出去的任务现在怎样（MCP-SPEC 10f）：status、progress、handoff（「出图 · 交给 ChatGPT · 进行中 40%」）、taskUrl。
    按能力调用换了一家时，用 ref（你自己的编号）也跟得上。网关不通返回 None。"""
    import urllib.parse
    q = {"id": job_id} if job_id else {"caller": _me(), "ref": ref}
    try:
        with urllib.request.urlopen(f"{GATEWAY}/api/job?" + urllib.parse.urlencode(q), timeout=3) as r:
            o = json.loads(r.read())
        return o.get("job") if o.get("ok") else None
    except Exception:
        return None


def open_task(url: str) -> None:
    """点「交给 XX」「来自 XX」：用系统打开（App 自己的 xxx://task/编号，或网关面板）。"""
    import subprocess
    if url:
        subprocess.Popen(["open", url])


def register(name: str, title: str = "", version: str = "", capabilities: list[str] | None = None,
             uses: list[str] | None = None, command: str | None = None, args: list[str] | None = None,
             bundle_id: str | None = None, url_scheme: str | None = None, notify: list[dict] | None = None) -> list[str]:
    """App 的 --mcp 启动时向网关登记自己（MCP-SPEC 10b）。返回网关的提示（例如某个能力已经有别人在做）。网关没开就算了。
    notify：别人做完某件事后通知我（10g 第 5 条），例如
        [{"on": "下载模型", "tool": "model_downloaded", "args": {"repo": "{{args.repo}}", "path": "{{result.local_path}}"}}]"""
    import sys
    body = {"name": name, "title": title, "version": version, "capabilities": capabilities or [], "uses": uses or [],
            "command": command or sys.executable, "args": args if args is not None else sys.argv[1:]}
    if bundle_id:
        body["bundleID"] = bundle_id
    if url_scheme:
        body["urlScheme"] = url_scheme
    if notify:
        body["notify"] = notify
    try:
        req = urllib.request.Request(f"{GATEWAY}/api/register", data=json.dumps(body).encode(),
                                     headers=_headers(), method="POST")
        with urllib.request.urlopen(req, timeout=2) as r:
            return json.loads(r.read()).get("hints") or []
    except Exception:
        return []


def registry() -> dict:
    """查注册表（MCP-SPEC 10c）：网关开着问网关，没开读本机缓存的 registry.json。"""
    try:
        with urllib.request.urlopen(f"{GATEWAY}/api/registry?full=1", timeout=3) as r:
            return json.loads(r.read())
    except Exception:
        return _registry()


# ---- 统一错误队列（MCP-SPEC 11）----
# 后台任务出的错（不是别人经网关调我时出的错，那种网关自己会记）报给网关的统一错误队列：
#   gw.report_error("同步行情", "HTTPStatusError: 503 …", transient=True, context="请求地址、日志行（不要带 Key）")
# 网关按「App + kind + 错误」归成一条记次数；第一时间交给 Claude（能力「修代码」）在本 App 的源码仓库
# 另开 autofix/ 分支修，编译 / 测试通过才提交，不动 master、不安装。kind 写「哪类事」，地址、编号不要放进去。
# 在后台线程里发，不等结果、不抛错；网关没开就算了。同一条错 10 秒内只报一次。

_last_report: dict[str, float] = {}
_report_lock = threading.Lock()


def _repo_root() -> str | None:
    # 文稿、桌面、下载、iCloud、外接盘受系统保护，去看一眼就弹授权框（Jason 2026-12-20 定：只用自己的文件夹），
    # 那些地方只按路径推算、不碰磁盘：~/Documents/AI project/<项目> 就是仓库；其余返回 None，由网关按 App 名对仓库。
    p = Path(__file__).resolve().parent
    home = str(Path.home())
    ws = home + "/Documents/AI project/"
    s = str(p) + "/"
    if s.startswith(ws):
        first = s[len(ws):].split("/")[0]
        return ws + first if first else None
    guarded = [home + x for x in ("/Documents/", "/Desktop/", "/Downloads/", "/Library/Mobile Documents/", "/Library/CloudStorage/")]
    if s.startswith("/Volumes/") or any(s.startswith(g) for g in guarded):
        return None
    for d in [p, *p.parents]:
        if (d / ".git").exists():
            return str(d)
    return None


def report_error(kind: str, error: str, transient: bool | None = None, context: str | None = None,
                 sample: str | None = None, app: str | None = None) -> None:
    me = app or CALLER
    if not me or not kind or not error:
        return
    key = f"{me}|{kind}|{error[:80]}"
    with _report_lock:
        now = time.time()
        if now - _last_report.get(key, 0) < 10:
            return
        _last_report[key] = now
        if len(_last_report) > 500:
            _last_report.clear()
    body: dict = {"app": me, "kind": kind, "error": error[:2000]}
    if transient is not None:
        body["transient"] = transient
    if context:
        body["context"] = context[-4000:]
    if sample:
        body["sample"] = sample
    repo = _repo_root()
    if repo:
        body["repo"] = repo
    threading.Thread(target=lambda: _post("/api/errors", body, 3), daemon=True).start()


def my_errors(app: str | None = None) -> dict | None:
    """看统一错误队列里我的错（网关没开返回 None）。"""
    try:
        q = urllib.parse.urlencode({"app": app or CALLER})
        with urllib.request.urlopen(f"{GATEWAY}/api/errors?{q}", timeout=3) as r:
            return json.loads(r.read() or b"{}")
    except Exception:
        return None


def sync_errors(version: str | None = None, app: str | None = None) -> list | None:
    """让网关马上刷新错误队列：我的「待合并」里分支已并入主线的改成「已合并」，记下提交号；带 version 记成「装在哪个版本」。
    打包安装脚本收尾、错误页打开时调。返回这次改了的条目；网关没开、旧版网关、出错都返回 None，不抛错。"""
    try:
        me = app or CALLER
        if not me:
            return None
        body: dict = {"action": "sync", "app": me}
        if version:
            body["version"] = str(version)
        r, _ = _post("/api/errors/action", body, 20)
        if isinstance(r, dict) and r.get("ok"):
            return r.get("changed") or []
    except Exception:
        pass
    return None
