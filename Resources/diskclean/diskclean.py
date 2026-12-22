#!/usr/bin/env python3
"""AI 磁盘清理：扫描大文件和垃圾目录，经 AI网关（只用自己机器上的模型，不通时用本机 Ollama）判断「删除 / 移到外置盘 / 保留」。

只用 Python 标准库。运行：python3 diskclean.py ，然后浏览器打开 http://127.0.0.1:8765
- 删除 = 移到废纸篓（可在 Finder 里「放回原处」），不会直接抹掉。
- 移动 = 复制到外置盘「磁盘清理归档/」下、核对大小后再删原件，可在「操作记录」里撤销。
"""
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request
import uuid
import webbrowser
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

HOME = Path.home()
APP_DIR = HOME / ".diskclean"
LOG_FILE = APP_DIR / "log.jsonl"
UI_FILE = Path(__file__).with_name("ui.html")
ARCHIVE_DIR_NAME = "磁盘清理归档"
OLLAMA = os.environ.get("OLLAMA_HOST", "http://127.0.0.1:11434").rstrip("/")
PORT = int(os.environ.get("DISKCLEAN_PORT", "8765"))



def report_error(kind, e, where):
    """窗口里点了之后在后台线程跑的扫描 / 分析 / 清理出的错：界面上只有一行提示，这里写日志并报给 AI网关的统一错误队列
    （~/.claude/snippets/MCP-SPEC.md 第 11 节）。经 MCP 调用（diskclean_mcp，DEADLINE 不为 0）的错会直接返回给调用方，不报。
    文件路径不带：只留错误类型和去掉路径的说明。"""
    try:
        msg = re.sub(r"(?:~|/)[^\s'\"：:，,]+", "<路径>", str(e).replace(str(HOME), "~"))
        if isinstance(e, OSError) and e.strerror:  # 系统错误的说明后面跟着文件名：只留错误号和说明
            msg = f"[Errno {e.errno}] {e.strerror}"
        text = f"{type(e).__name__}: {msg}"[:500]
        print(f"⚠️ {kind}出错（{where}）：{text}", file=sys.stderr, flush=True)
        if DEADLINE or os.environ.get("PYTEST_CURRENT_TEST") or isinstance(e, (PermissionError, KeyboardInterrupt)):
            return
        import mcp_gateway as gw  # 同目录，snippets 的拷贝，只用 report_error
        transient = isinstance(e, (TimeoutError, ConnectionError, urllib.error.URLError))
        gw.report_error(kind, text, transient=transient, app="memclean",
                        context=f"AI内存 的「磁盘清理」窗口（Sources/LLMMemCleaner/DiskClean.swift 启动的 Python 后台）里，{where} 出错。"
                                "代码：Resources/diskclean/diskclean.py；操作记录 ~/.diskclean/log.jsonl；"
                                "单独运行：python3 Resources/diskclean/diskclean.py（界面 http://127.0.0.1:8765）。")
    except Exception:  # 上报本身不能出错
        pass


# 整个跳过、不深入扫描的目录（相对家目录）
SKIP_UNDER_HOME = {"Library", ".Trash"}
# 「包」形式的目录：当成一个整体，不进去找文件
BUNDLE_SUFFIXES = (".app", ".photoslibrary", ".musiclibrary", ".fcpbundle", ".imovielibrary",
                   ".tvlibrary", ".bundle", ".framework", ".xcarchive", ".logicx")
# 可再生成的垃圾目录名：遇到就整体计算大小，作为一项候选
JUNK_DIR_NAMES = {
    "node_modules": "依赖缓存",
    "__pycache__": "依赖缓存",
    ".pytest_cache": "依赖缓存",
    ".mypy_cache": "依赖缓存",
    ".next": "构建产物",
    ".gradle": "构建产物",
    "DerivedData": "构建产物",
    ".turbo": "构建产物",
}
# 家目录下固定位置的缓存
FIXED_JUNK = [
    ("Library/Caches", "应用缓存", True),          # True = 每个子目录单独一项
    ("Library/Logs", "日志", True),
    ("Library/Developer/Xcode/DerivedData", "构建产物", False),
    ("Library/Developer/Xcode/Archives", "构建产物", False),
    ("Library/Developer/Xcode/iOS DeviceSupport", "开发工具", True),
    ("Library/Developer/CoreSimulator/Caches", "开发工具", False),
    ("Library/Application Support/MobileSync/Backup", "设备备份", True),
    (".npm/_cacache", "依赖缓存", False),
    (".cache/pip", "依赖缓存", False),
    (".cache/uv", "依赖缓存", False),
    ("Library/Caches/Homebrew", "依赖缓存", False),
]
# 模型权重：由各个 App / 模型库管理，挪走会让程序找不到，所以只提示、不建议直接搬
MODEL_DIRS = [".ollama/models", ".cache/huggingface", "Library/Caches/huggingface", ".lmstudio/models", "Library/Application Support/LM Studio"]
MODEL_EXTS = {".gguf", ".safetensors", ".ckpt", ".pt", ".pth", ".bin", ".mlmodel", ".onnx"}

EXT_KIND = {
    "视频": {".mp4", ".mov", ".mkv", ".avi", ".m4v", ".wmv", ".flv", ".webm"},
    "安装包": {".dmg", ".pkg", ".iso", ".exe", ".msi", ".xip", ".ipa", ".apk"},
    "压缩包": {".zip", ".rar", ".7z", ".tar", ".gz", ".tgz", ".bz2", ".xz"},
    "图片": {".jpg", ".jpeg", ".png", ".heic", ".raw", ".cr2", ".nef", ".arw", ".dng", ".psd", ".tif", ".tiff"},
    "音频": {".mp3", ".wav", ".flac", ".aac", ".m4a", ".aiff"},
    "文档": {".pdf", ".doc", ".docx", ".ppt", ".pptx", ".xls", ".xlsx", ".key", ".pages", ".numbers"},
    "虚拟机/镜像": {".vmdk", ".vdi", ".qcow2", ".img", ".utm", ".pvm", ".sparseimage", ".sparsebundle"},
    "AI 模型": MODEL_EXTS,
}

state = {"scanning": False, "progress": "", "scanned_files": 0, "items": {}, "analyzing": False,
         "ai_progress": "", "busy": False, "action_progress": "", "error": ""}
lock = threading.Lock()


# ---------------------------------------------------------------- 扫描

def dir_size(path):
    total = 0
    for root, dirs, files in os.walk(path, onerror=lambda e: None):
        for f in files:
            try:
                st = os.lstat(os.path.join(root, f))
                total += st.st_blocks * 512
            except OSError:
                pass
    return total


def kind_of(path):
    ext = Path(path).suffix.lower()
    for kind, exts in EXT_KIND.items():
        if ext in exts:
            return kind
    return "其他"


def in_model_dir(path):
    s = str(path)
    return any(s.startswith(str(HOME / d)) for d in MODEL_DIRS)


def add_item(path, size, category, is_dir):
    try:
        st = os.stat(path)
    except OSError:
        return
    item = {
        "id": uuid.uuid5(uuid.NAMESPACE_URL, str(path)).hex[:12],
        "path": str(path),
        "name": Path(path).name,
        "size": size,
        "is_dir": is_dir,
        "category": category,
        "mtime": st.st_mtime,
        "atime": st.st_atime,
        "hint": "",
        "ai": None,   # {"action","confidence","reason"}
    }
    item["hint"] = rule_hint(item)
    with lock:
        state["items"][item["id"]] = item


def scan(roots, min_bytes, include_junk):
    with lock:
        state.update(scanning=True, items={}, scanned_files=0, progress="开始扫描…", error="")
    try:
        if include_junk:
            for rel, cat, per_child in FIXED_JUNK:
                base = HOME / rel
                if not base.is_dir():
                    continue
                state["progress"] = f"计算缓存：{base}"
                try:
                    targets = [p for p in base.iterdir() if p.is_dir() and not p.is_symlink()] if per_child else [base]
                except OSError:
                    continue  # 受「完全磁盘访问」保护的目录，跳过
                for p in targets:
                    size = dir_size(p)
                    if size >= 50 * 1024 * 1024:
                        add_item(p, size, cat, True)
            for d in MODEL_DIRS:
                p = HOME / d
                if p.is_dir():
                    state["progress"] = f"统计模型目录：{p}"
                    size = dir_size(p)
                    if size >= min_bytes:
                        add_item(p, size, "AI 模型", True)

        size_groups = {}
        for root in roots:
            root = Path(root).expanduser()
            walk_root(root, min_bytes, include_junk, size_groups)

        state["progress"] = "检查重复文件…"
        mark_duplicates(size_groups)
        state["progress"] = f"扫描完成，共 {len(state['items'])} 项候选"
    except Exception as e:  # 让界面看得到错误
        state["error"] = f"扫描出错：{e}"
        report_error("磁盘扫描", e, "scan（后台线程扫描大文件和垃圾目录）")
    finally:
        state["scanning"] = False


DEADLINE = 0  # MCP 模式下的扫描时间上限（time.time() 时间点），0 = 不限


def walk_root(root, min_bytes, include_junk, size_groups):
    stack = [root]
    while stack:
        if DEADLINE and time.time() > DEADLINE:
            state["truncated"] = True
            return
        d = stack.pop()
        try:
            entries = list(os.scandir(d))
        except OSError:
            continue
        for e in entries:
            try:
                if e.is_symlink():
                    continue
                p = Path(e.path)
                if e.is_dir():
                    if p.parent == HOME and e.name in SKIP_UNDER_HOME:
                        continue
                    if in_model_dir(p):
                        continue  # 模型目录已整体统计
                    if include_junk and e.name in JUNK_DIR_NAMES:
                        size = dir_size(p)
                        if size >= 50 * 1024 * 1024:
                            add_item(p, size, JUNK_DIR_NAMES[e.name], True)
                        continue
                    if e.name.endswith(BUNDLE_SUFFIXES):
                        if e.name.endswith((".app", ".bundle", ".framework")):
                            continue
                        size = dir_size(p)
                        if size >= min_bytes:
                            add_item(p, size, kind_of(p) if kind_of(p) != "其他" else "资料库", True)
                        continue
                    stack.append(p)
                elif e.is_file():
                    state["scanned_files"] += 1
                    if state["scanned_files"] % 5000 == 0:
                        state["progress"] = f"已扫描 {state['scanned_files']:,} 个文件：{d}"
                    st = e.stat()
                    size = st.st_blocks * 512
                    if size >= min_bytes:
                        add_item(p, size, kind_of(p), False)
                        size_groups.setdefault(st.st_size, []).append(str(p))
            except OSError:
                continue


def quick_hash(path):
    h = hashlib.blake2b(digest_size=16)
    with open(path, "rb") as f:
        h.update(f.read(4 << 20))
        try:
            f.seek(-(4 << 20), os.SEEK_END)
        except OSError:
            pass
        h.update(f.read(4 << 20))
    return h.hexdigest()


def full_hash(path):
    h = hashlib.blake2b(digest_size=16)
    with open(path, "rb") as f:
        while chunk := f.read(4 << 20):
            h.update(chunk)
    return h.hexdigest()


def mark_duplicates(size_groups):
    by_path = {it["path"]: it for it in state["items"].values()}
    for size, paths in size_groups.items():
        if len(paths) < 2:
            continue
        hashes, inodes = {}, set()
        for p in paths:
            if p not in by_path:
                continue
            try:
                st = os.stat(p)
                if (st.st_dev, st.st_ino) in inodes:  # 硬链接是同一份数据，删一个腾不出空间
                    continue
                inodes.add((st.st_dev, st.st_ino))
                hashes.setdefault(quick_hash(p), []).append(p)
            except OSError:
                pass
        # 首尾相同只是候选（中间可能不一样），整个文件内容一致才标成重复
        confirmed = {}
        for quick, group in hashes.items():
            if len(group) < 2:
                continue
            for p in group:
                state["progress"] = f"核对重复：{p}"
                try:
                    confirmed.setdefault((quick, full_hash(p)), []).append(p)
                except OSError:
                    pass
        for group in confirmed.values():
            if len(group) < 2:
                continue
            # 修改时间最早的当「原件」，其余标成重复
            group.sort(key=lambda p: by_path[p]["mtime"])
            for p in group[1:]:
                it = by_path[p]
                it["duplicate_of"] = group[0]
                it["hint"] = f"与 {group[0]} 内容相同（疑似重复）；" + it["hint"]


def rule_hint(it):
    """规则先给一个初步判断，AI 在此基础上细化；没有 AI 时也能用。"""
    days = (time.time() - max(it["mtime"], it["atime"])) / 86400
    p, cat = it["path"], it["category"]
    if cat == "AI 模型" or in_model_dir(p) or Path(p).suffix.lower() in MODEL_EXTS:
        return "模型权重，由 Ollama/LM Studio/模型库管理；直接搬走会让程序找不到，应在模型库里迁移"
    if cat in ("应用缓存", "依赖缓存", "构建产物", "日志"):
        return "可再生成的缓存/构建产物，删除后程序会按需重建"
    if cat == "设备备份":
        return "iPhone/iPad 本地备份，旧备份可移到外置盘"
    if cat == "安装包" and "/Downloads/" in p:
        return f"下载目录里的安装包，{int(days)} 天未使用，装好后通常可删"
    if cat in ("视频", "图片", "音频", "资料库", "虚拟机/镜像") and days > 90:
        return f"个人媒体/资料，{int(days)} 天未使用，适合归档到外置盘"
    return f"{int(days)} 天未使用"


# ---------------------------------------------------------------- AI 分析

AI_PROMPT = """你是 macOS 磁盘清理助手。下面是用户磁盘上的大文件/目录（JSON），每项有路径、大小、类别、多少天没用、规则提示。
请对每一项给出建议：
- "delete"：确定没用、可再生成或明显多余（缓存、构建产物、日志、装过的安装包、重复文件、临时下载）。
- "move"：有保留价值但不常用（旧视频照片、项目归档、旧备份、虚拟机镜像），适合移到外置盘。
- "keep"：正在使用、系统/程序依赖、个人重要文件、模型权重（由模型库管理），或你不确定。
原则：宁可保守。拿不准就 keep。不要因为文件大就建议删除个人文件。
reason 用一句简短中文说明理由（不超过 30 字）。confidence 为 0~1。
只输出 JSON：{"results":[{"id":"...","action":"delete|move|keep","confidence":0.8,"reason":"..."}]}

文件列表：
"""

AI_SCHEMA = {
    "type": "object",
    "properties": {"results": {"type": "array", "items": {
        "type": "object",
        "properties": {"id": {"type": "string"}, "action": {"type": "string", "enum": ["delete", "move", "keep"]},
                       "confidence": {"type": "number"}, "reason": {"type": "string"}},
        "required": ["id", "action", "confidence", "reason"]}}},
    "required": ["results"],
}


def ollama_models():
    try:
        with urllib.request.urlopen(f"{OLLAMA}/api/tags", timeout=2) as r:
            return [m["name"] for m in json.load(r).get("models", []) if "embed" not in m["name"]]
    except Exception:
        return []


GATEWAY = "gateway"  # 界面里「AI网关」这个选项的值


def ai_gateway(content):
    """经 AI网关的「文字分析」。路径是私密内容，private=True：只交给自己机器上的模型，不出云端。"""
    import mcp_gateway as gw
    gw.CALLER = gw.CALLER or "memclean"
    r = gw.call_capability("文字分析", {"prompt": content}, timeout=600, private=True)
    if not r.ok:
        raise ConnectionError(r.error or "AI网关没有返回结果")
    text = re.sub(r"<think>.*?</think>", "", r.text, flags=re.S)
    a, b = text.find("{"), text.rfind("}")
    if a < 0 or b <= a:
        raise ValueError("AI 返回的不是 JSON")
    return text[a:b + 1]


def ai_batch(model, batch):
    now = time.time()
    payload = [{
        "id": it["id"],
        "path": it["path"].replace(str(HOME), "~", 1),
        "size": human(it["size"]),
        "type": "目录" if it["is_dir"] else "文件",
        "category": it["category"],
        "days_unused": int((now - max(it["mtime"], it["atime"])) / 86400),
        "hint": it["hint"],
    } for it in batch]
    prompt = AI_PROMPT + json.dumps(payload, ensure_ascii=False, indent=1)
    if model == GATEWAY:
        try:
            return clean_results(json.loads(ai_gateway(prompt)))
        except Exception as e:
            local = ollama_models()
            if not local:
                raise
            print(f"AI网关这次没成（{type(e).__name__}），改用本机 Ollama 的 {local[0]}", file=sys.stderr, flush=True)
            model = local[0]
    body = {
        "model": model, "stream": False, "think": False, "format": AI_SCHEMA,
        "options": {"temperature": 0},
        "messages": [{"role": "user", "content": prompt}],
    }
    req = urllib.request.Request(f"{OLLAMA}/api/chat", data=json.dumps(body).encode(),
                                 headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=600) as r:
        content = json.load(r)["message"]["content"]
    return clean_results(json.loads(content))


def clean_results(data):
    """只留格式对的：动作认得、理由和把握齐全；其余的那几项由规则补。"""
    out = []
    for r in (data.get("results") if isinstance(data, dict) else None) or []:
        try:
            if r["action"] in ("delete", "move", "keep"):
                out.append({"id": str(r["id"]), "action": r["action"], "reason": str(r.get("reason") or "")[:60],
                            "confidence": min(1.0, max(0.0, float(r.get("confidence") or 0.5)))})
        except (KeyError, TypeError, ValueError):
            continue
    return out


def rule_fallback(it):
    h = it["hint"]
    if "模型权重" in h:
        return {"action": "keep", "confidence": 0.9, "reason": "模型权重，请用模型库迁移"}
    if it.get("duplicate_of"):
        return {"action": "delete", "confidence": 0.7, "reason": "疑似重复文件"}
    if "缓存" in h:
        return {"action": "delete", "confidence": 0.8, "reason": "可再生成的缓存"}
    if "安装包" in h:
        return {"action": "delete", "confidence": 0.6, "reason": "已下载的安装包"}
    if "归档" in h or "备份" in h:
        return {"action": "move", "confidence": 0.6, "reason": "不常用，适合归档"}
    return {"action": "keep", "confidence": 0.5, "reason": "无法判断，先保留"}


def analyze(ids, model):
    with lock:
        state.update(analyzing=True, error="")
        items = [state["items"][i] for i in ids if i in state["items"]]
    try:
        batch_size = 15
        for n in range(0, len(items), batch_size):
            batch = items[n:n + batch_size]
            state["ai_progress"] = f"AI 分析中 {n}/{len(items)}（{'AI网关' if model == GATEWAY else model or '规则'}）"
            results = {}
            if model:
                try:
                    results = {r["id"]: r for r in ai_batch(model, batch)}
                except Exception as e:
                    state["error"] = f"AI 调用失败，已改用规则判断：{e}"
                    # Ollama 没开 / 连不上不算代码问题；返回的格式对不上、解析不了才报
                    if not isinstance(e, (OSError, TimeoutError)):
                        report_error("磁盘清理 AI 分析", e, "analyze → ai_batch（AI网关「文字分析」或本机 Ollama 返回的结果解析或取字段失败，已改用规则判断）")
            for it in batch:
                r = results.get(it["id"])
                it["ai"] = ({"action": r["action"], "confidence": float(r["confidence"]), "reason": r["reason"],
                             "by": "ai"} if r else {**rule_fallback(it), "by": "rule"})
                # 安全兜底：模型权重永远不建议删除
                if "模型权重" in it["hint"] and it["ai"]["action"] == "delete":
                    it["ai"] = {**rule_fallback(it), "by": "rule"}
        state["ai_progress"] = f"分析完成，共 {len(items)} 项"
    finally:
        state["analyzing"] = False


# ---------------------------------------------------------------- 操作

def external_disks():
    out = []
    internal = shutil.disk_usage("/").total
    for p in Path("/Volumes").iterdir():
        try:
            if p.name.startswith(".") or p.is_symlink() or not p.is_dir() or os.path.realpath(p) == "/":
                continue
            u = shutil.disk_usage(p)
            # 跳过和内置盘同一容器的卷（Recovery 等）、只读或很小的磁盘映像
            if u.total == internal or u.total < 8 << 30 or not os.access(p, os.W_OK):
                continue
            out.append({"name": p.name, "path": str(p), "free": u.free, "total": u.total})
        except OSError:
            pass
    return out


def log_action(entry):
    APP_DIR.mkdir(exist_ok=True)
    with open(LOG_FILE, "a", encoding="utf-8") as f:
        f.write(json.dumps(entry, ensure_ascii=False) + "\n")


def read_log():
    if not LOG_FILE.exists():
        return []
    rows = [json.loads(l) for l in LOG_FILE.read_text(encoding="utf-8").splitlines() if l.strip()]
    return rows[::-1][:300]


def protected_reason(path):
    """App 数据、钥匙串、邮件、iCloud 云盘、照片图库这些删了找不回或让软件丢数据：不清理也不搬走。
    返回原因；可以动返回 None。大小写不敏感（本机文件系统默认不分大小写）。"""
    real = Path(path) if os.path.islink(path) else Path(os.path.realpath(path))
    if not real.is_relative_to(HOME):
        return None
    rel = [x.casefold() for x in real.relative_to(HOME).parts]
    if not rel:
        return "家目录本身不能清理"
    if any(x.endswith(".photoslibrary") for x in rel):
        return "照片图库里的东西请在「照片」里删"
    if rel[0] in (".ssh", ".gnupg", ".claude", ".diskclean"):
        return "密钥、配置和清理记录不在这里删"
    if rel[0] != "library" or len(rel) < 2:
        return None
    top, depth = rel[1], len(rel)
    if top in ("keychains", "mail", "messages", "preferences", "cookies", "safari"):
        return "钥匙串、邮件、信息、偏好设置这类数据不能清理"
    if top == "mobile documents" and depth <= 4:
        return "iCloud 云盘和各 App 的 iCloud 数据不能整个清理（删了所有设备上都没了）"
    if top == "application support" and depth <= 3:
        return "一个 App 的全部数据不能整个清理，请指定到具体子目录"
    if top in ("containers", "group containers") and not any(x in ("caches", "logs", "tmp") for x in rel[3:]):
        return "App 的沙盒数据不能清理（只能清里面的缓存、日志）"
    return None


def drop_nested(paths):
    """同一路径给了两次、或给了父目录又给里面的东西时，只留最外层一个（按真实路径比）。返回要留下的下标。"""
    def key(p):
        head, name = os.path.split(os.path.abspath(p))
        full = os.path.join(os.path.realpath(head), name) if os.path.islink(p) else os.path.realpath(p)
        return full.casefold()
    keys = [key(p) for p in paths]
    kept = []
    for i in sorted(range(len(paths)), key=lambda i: len(keys[i])):
        if not any(keys[i] == keys[j] or keys[i].startswith(keys[j] + os.sep) for j in kept):
            kept.append(i)
    return sorted(kept)


def to_trash(path):
    # 由 AI内存 启动时（窗口和 MCP 都是）：交给它用系统接口移到废纸篓（可「放回原处」，不弹 Finder 授权框）
    exe = os.environ.get("DISKCLEAN_EXE")
    if exe and os.access(exe, os.X_OK):
        r = subprocess.run([exe, "--trash", path], capture_output=True, text=True, timeout=120)
        if r.returncode == 0 and r.stdout.strip():
            return r.stdout.strip().splitlines()[-1]
        raise IOError(r.stderr.strip() or "移到废纸篓失败")
    script = f'tell application "Finder" to delete (POSIX file {json.dumps(path)} as alias)'
    r = subprocess.run(["osascript", "-e", script], capture_output=True, text=True)
    if r.returncode == 0:
        return str(HOME / ".Trash" / Path(path).name)
    # Finder 没授权时退回：直接挪进废纸篓目录
    dest = HOME / ".Trash" / Path(path).name
    if dest.exists():
        dest = dest.with_name(f"{dest.stem} {time.strftime('%H.%M.%S')}{dest.suffix}")
    shutil.move(path, dest)
    return str(dest)


def move_verified(src, dest):
    """复制 → 核对大小 → 删原件。跨盘时比直接 shutil.move 更稳。"""
    src, dest = Path(src), Path(dest)
    dest.parent.mkdir(parents=True, exist_ok=True)
    if dest.exists():
        dest = dest.with_name(f"{dest.stem} ({time.strftime('%Y%m%d-%H%M%S')}){dest.suffix}")
    if src.is_dir():
        shutil.copytree(src, dest, symlinks=True)
        ok = logical_size(src) == logical_size(dest)
    else:
        shutil.copy2(src, dest)
        ok = src.stat().st_size == dest.stat().st_size
    if not ok:
        shutil.rmtree(dest) if dest.is_dir() else dest.unlink()
        raise IOError("复制后大小不一致，已保留原件")
    shutil.rmtree(src) if src.is_dir() else src.unlink()
    return str(dest)


def logical_size(p):
    total = 0
    for root, _, files in os.walk(p):
        for f in files:
            try:
                total += os.lstat(os.path.join(root, f)).st_size
            except OSError:
                pass
    return total


def archive_path(disk, src):
    src = Path(src)
    rel = src.relative_to(HOME) if src.is_relative_to(HOME) else Path(*src.parts[1:])
    return Path(disk) / ARCHIVE_DIR_NAME / rel


def do_actions(ids, action, disk):
    with lock:
        state.update(busy=True, error="")
        items = [state["items"][i] for i in ids if i in state["items"]]
    items = [items[i] for i in drop_nested([it["path"] for it in items])]
    done, failed = 0, []
    try:
        if action == "move":
            need = sum(it["size"] for it in items)
            if not disk or not Path(disk).is_dir():
                raise IOError("没找到外置盘")
            if shutil.disk_usage(disk).free < need * 1.05:
                raise IOError(f"外置盘空间不足：需要 {human(need)}")
        for n, it in enumerate(items, 1):
            state["action_progress"] = f"{'移动' if action == 'move' else '移到废纸篓'} {n}/{len(items)}：{it['name']}"
            try:
                if not os.path.lexists(it["path"]):
                    raise FileNotFoundError("文件已不存在")
                why = protected_reason(it["path"])
                if why:
                    raise PermissionError(why)
                if action == "move":
                    dest = move_verified(it["path"], archive_path(disk, it["path"]))
                else:
                    dest = to_trash(it["path"])
                log_action({"id": uuid.uuid4().hex[:10], "time": time.time(), "action": action, "src": it["path"],
                            "dest": dest, "size": it["size"], "undone": False})
                with lock:
                    state["items"].pop(it["id"], None)
                done += 1
            except Exception as e:
                failed.append(f"{it['name']}：{e}")
        state["action_progress"] = f"完成 {done} 项" + (f"，失败 {len(failed)} 项" if failed else "")
        if failed:
            state["error"] = "；".join(failed[:5])
    except Exception as e:
        state["error"] = str(e)
        report_error("磁盘清理", e, "do_actions（移到废纸篓 / 移到外置盘）")
    finally:
        state["busy"] = False


def undo(log_id):
    rows = [json.loads(l) for l in LOG_FILE.read_text(encoding="utf-8").splitlines() if l.strip()]
    for r in rows:
        if r["id"] == log_id and not r["undone"]:
            if os.path.lexists(r["src"]):
                raise IOError("原位置已有同名文件")
            if not os.path.lexists(r["dest"]):
                raise IOError("找不到移走的文件（外置盘没插？或已清空废纸篓）")
            if r["action"] == "move":
                move_verified(r["dest"], r["src"])
            else:
                shutil.move(r["dest"], r["src"])
            r["undone"] = True
            LOG_FILE.write_text("".join(json.dumps(x, ensure_ascii=False) + "\n" for x in rows), encoding="utf-8")
            return
    raise IOError("找不到这条记录或已撤销")


# ---------------------------------------------------------------- HTTP

def human(n):
    for unit in ("B", "KB", "MB", "GB", "TB"):
        if n < 1024 or unit == "TB":
            return f"{n:.1f} {unit}" if unit != "B" else f"{n} B"
        n /= 1024


def disk_info():
    data = "/System/Volumes/Data" if os.path.isdir("/System/Volumes/Data") else "/"
    u = shutil.disk_usage(data)
    return {"total": u.total, "used": u.used, "free": u.free}


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def send(self, obj, code=200, ctype="application/json; charset=utf-8"):
        body = obj if isinstance(obj, bytes) else json.dumps(obj, ensure_ascii=False).encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def body(self):
        n = int(self.headers.get("Content-Length") or 0)
        return json.loads(self.rfile.read(n) or b"{}")

    def local_host(self):
        """只认用本机地址访问的请求：别的网站把域名解析到 127.0.0.1（DNS 重绑定）时 Host 是它自己的域名。"""
        if self.headers.get("Host", "") in (f"127.0.0.1:{PORT}", f"localhost:{PORT}"):
            return True
        self.send({"error": "forbidden"}, 403)
        return False

    def do_GET(self):
        if not self.local_host():
            return
        if self.path in ("/", "/index.html"):
            return self.send(UI_FILE.read_bytes(), ctype="text/html; charset=utf-8")
        if self.path == "/api/info":
            return self.send({"home": str(HOME), "disk": disk_info(), "external": external_disks(),
                              "models": ollama_models()})
        if self.path == "/api/status":
            with lock:
                items = sorted(state["items"].values(), key=lambda x: -x["size"])
                s = {k: v for k, v in state.items() if k != "items"}
            return self.send({**s, "items": items, "disk": disk_info()})
        if self.path == "/api/log":
            return self.send(read_log())
        self.send({"error": "not found"}, 404)

    def do_POST(self):
        if not self.local_host():
            return
        # 只接受本页发来的请求，防止别的网页借浏览器调本机接口
        origin = self.headers.get("Origin", "")
        if origin and origin not in (f"http://127.0.0.1:{PORT}", f"http://localhost:{PORT}"):
            return self.send({"error": "forbidden"}, 403)
        b = self.body()
        busy = state["scanning"] or state["analyzing"] or state["busy"]
        if self.path == "/api/scan":
            if busy:
                return self.send({"error": "正在忙，请稍候"}, 409)
            roots = b.get("roots") or [str(HOME)]
            threading.Thread(target=scan, args=(roots, int(b.get("min_mb", 200)) << 20, b.get("junk", True)),
                             daemon=True).start()
            return self.send({"ok": True})
        if self.path == "/api/analyze":
            if busy:
                return self.send({"error": "正在忙，请稍候"}, 409)
            threading.Thread(target=analyze, args=(b.get("ids", []), b.get("model")), daemon=True).start()
            return self.send({"ok": True})
        if self.path == "/api/action":
            if busy:
                return self.send({"error": "正在忙，请稍候"}, 409)
            if b.get("action") not in ("move", "trash"):
                return self.send({"error": "未知操作"}, 400)
            threading.Thread(target=do_actions, args=(b.get("ids", []), b["action"], b.get("disk")),
                             daemon=True).start()
            return self.send({"ok": True})
        if self.path == "/api/reveal":
            it = state["items"].get(b.get("id"))
            if it:
                subprocess.run(["open", "-R", it["path"]])
            return self.send({"ok": bool(it)})
        if self.path == "/api/undo":
            try:
                undo(b.get("id"))
                return self.send({"ok": True})
            except Exception as e:
                return self.send({"error": str(e)}, 400)
        self.send({"error": "not found"}, 404)


def ensure_ollama():
    """Ollama 装了但没开时，在后台把它启动起来。"""
    if ollama_models():
        return
    if Path("/Applications/Ollama.app").exists():
        subprocess.run(["open", "-g", "-a", "Ollama"])
    elif shutil.which("ollama"):
        subprocess.Popen(["ollama", "serve"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def exit_with_parent():
    """AI内存 退出（或被强制结束、自动更新重开）后，后台跟着退；正在移文件或扫描就等做完再退。"""
    parent = os.getppid()
    while True:
        time.sleep(2)
        if os.getppid() != parent and not (state["scanning"] or state["analyzing"] or state["busy"]):
            os._exit(0)


def main():
    global PORT
    if "--exit-with-parent" in sys.argv:
        threading.Thread(target=exit_with_parent, daemon=True).start()
    threading.Thread(target=ensure_ollama, daemon=True).start()
    srv = ThreadingHTTPServer(("127.0.0.1", PORT), Handler)
    PORT = srv.server_address[1]  # DISKCLEAN_PORT=0 时由系统分配空闲端口
    url = f"http://127.0.0.1:{PORT}"
    print(f"PORT={PORT}", flush=True)  # Mac App 外壳读这一行
    print(f"AI 磁盘清理已启动：{url}  （Ctrl+C 退出）", flush=True)
    if "--no-browser" not in sys.argv:
        threading.Timer(0.5, lambda: webbrowser.open(url)).start()
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    if len(sys.argv) > 2 and sys.argv[1] == "--tool":
        import diskclean_mcp  # 同目录：MCP 工具实现
        diskclean_mcp.run(sys.argv[2])
    else:
        main()
