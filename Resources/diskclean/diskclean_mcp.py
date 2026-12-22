"""AI 磁盘清理的 MCP 工具实现。

由 App 外壳（AIDiskClean --mcp，协议部分用 McpKit）调用：
    python3 diskclean.py --tool <工具名>   参数 JSON 从 stdin 读，结果 JSON {"text":..., "error":bool} 写到 stdout。
只用标准库。清理只移到废纸篓，并写进「操作记录」（App 界面里可撤销）。
"""
import json
import os
import sys
import time
from pathlib import Path

import diskclean as dc

LAST_SCAN = dc.APP_DIR / "mcp_last_scan.json"
H = dc.human


def short(p):
    s = str(p)
    return "~" + s[len(str(dc.HOME)):] if s.startswith(str(dc.HOME)) else s


def days_unused(mtime, atime):
    return int((time.time() - max(mtime, atime)) / 86400)


# ---------------------------------------------------------------- 工具

def disk_overview(a):
    d = dc.disk_info()
    lines = [f"内置盘：共 {H(d['total'])}，已用 {H(d['used'])}，剩余 {H(d['free'])}（已用 {d['used'] * 100 // d['total']}%）"]
    ext = dc.external_disks()
    if ext:
        lines.append("外置盘：")
        lines += [f"  {e['name']}（{e['path']}）：剩余 {H(e['free'])} / 共 {H(e['total'])}" for e in ext]
    else:
        lines.append("外置盘：没有插可写的外置盘")
    if LAST_SCAN.exists():
        try:
            last = json.loads(LAST_SCAN.read_text(encoding="utf-8"))
            lines.append(f"上次 list_cleanable：{time.strftime('%m-%d %H:%M', time.localtime(last['time']))}，"
                         f"{len(last['items'])} 项，共 {H(sum(i['size'] for i in last['items']))}")
        except Exception:
            pass
    return "\n".join(lines)


def scan_usage(a):
    root = Path(os.path.expanduser(a.get("path") or str(dc.HOME))).resolve()
    if not root.is_dir():
        raise ValueError(f"不是目录：{root}")
    top = max(1, min(int(a.get("top") or 20), 100))
    budget = max(5, min(int(a.get("max_seconds") or 90), 600))
    deadline = time.time() + budget
    root_dev = root.stat().st_dev

    children, kinds, big_files = {}, {}, []
    files = 0
    truncated = False
    loose = 0  # 直接放在 root 下的文件
    try:
        first = list(os.scandir(root))
    except OSError as e:
        raise ValueError(f"读不了这个目录：{e}")
    for e in first:
        try:
            if e.is_symlink():
                continue
            if e.is_file():
                st = e.stat()
                sz = st.st_blocks * 512
                loose += sz
                k = dc.kind_of(e.path)
                kinds[k] = kinds.get(k, 0) + sz
                big_files.append((sz, e.path))
                files += 1
            elif e.is_dir():
                children[e.name] = 0
        except OSError:
            pass

    status = {}  # 子目录 -> "done" / "partial" / 不在里面 = 没来得及统计

    def walk_child(name):
        size, n, kinds_c, big = 0, 0, {}, []
        stack = [root / name]
        while stack:
            if time.time() > deadline:
                return name, size, n, kinds_c, big, "partial"
            d = stack.pop()
            try:
                if d.stat().st_dev != root_dev:
                    continue  # 不跨到别的磁盘
                entries = list(os.scandir(d))
            except OSError:
                continue
            for e in entries:
                try:
                    if e.is_symlink():
                        continue
                    if e.is_dir():
                        stack.append(Path(e.path))
                    elif e.is_file():
                        sz = e.stat().st_blocks * 512
                        size += sz
                        n += 1
                        k = dc.kind_of(e.path)
                        kinds_c[k] = kinds_c.get(k, 0) + sz
                        if sz >= 100 << 20:
                            big.append((sz, e.path))
                except OSError:
                    continue
        return name, size, n, kinds_c, big, "done"

    from concurrent.futures import ThreadPoolExecutor
    with ThreadPoolExecutor(max_workers=8) as pool:
        for name, size, n, kinds_c, big, st in pool.map(walk_child, sorted(children)):
            children[name] = size
            files += n
            for k, v in kinds_c.items():
                kinds[k] = kinds.get(k, 0) + v
            big_files += big
            status[name] = st
    truncated = any(v != "done" for v in status.values())

    total = sum(children.values()) + loose
    lines = [f"{short(root)}：共 {H(total)}，{files:,} 个文件"
             + (f"（到 {budget} 秒上限停止，数字偏小，可调大 max_seconds 或缩小 path）" if truncated else "")]
    lines.append("\n按目录：")
    rows = sorted(children.items(), key=lambda x: -x[1])
    for n, sz in rows[:top]:
        mark = "" if status.get(n) == "done" else "（没统计完，实际更大）"
        lines.append(f"  {H(sz):>10}  {short(root / n)}/{mark}")
    if loose:
        lines.append(f"  {H(loose):>10}  （直接放在这里的文件）")
    if len(rows) > top:
        lines.append(f"  … 另有 {len(rows) - top} 个目录，共 {H(sum(s for _, s in rows[top:]))}")
    lines.append("\n按类型：")
    for k, sz in sorted(kinds.items(), key=lambda x: -x[1]):
        if sz:
            lines.append(f"  {H(sz):>10}  {k}")
    big_files.sort(reverse=True)
    if big_files:
        lines.append("\n最大的文件：")
        for sz, p in big_files[:min(top, 15)]:
            lines.append(f"  {H(sz):>10}  {short(p)}")
    return "\n".join(lines)


def list_cleanable(a):
    roots = a.get("roots") or [str(dc.HOME)]
    min_mb = max(1, int(a.get("min_mb") or 200))
    junk = a.get("include_junk", True) is not False
    limit = max(1, min(int(a.get("limit") or 40), 300))
    budget = max(10, min(int(a.get("max_seconds") or 180), 900))
    dc.DEADLINE = time.time() + budget
    dc.scan([str(Path(os.path.expanduser(r))) for r in roots], min_mb << 20, junk)
    if dc.state.get("error"):
        raise RuntimeError(dc.state["error"])
    items = sorted(dc.state["items"].values(), key=lambda x: -x["size"])
    use_ai = a.get("ai") is True
    if use_ai and items:
        dc.analyze([it["id"] for it in items[:limit]], dc.GATEWAY)
    out = []
    for it in items:
        sug = it.get("ai") or dc.rule_fallback(it)
        out.append({"id": it["id"], "path": it["path"], "size": it["size"], "category": it["category"],
                    "is_dir": it["is_dir"], "days_unused": days_unused(it["mtime"], it["atime"]),
                    "suggest": sug["action"], "reason": sug["reason"], "by": sug.get("by", "rule"), "hint": it["hint"],
                    "duplicate_of": it.get("duplicate_of")})
    dc.APP_DIR.mkdir(exist_ok=True)
    LAST_SCAN.write_text(json.dumps({"time": time.time(), "items": out}, ensure_ascii=False), encoding="utf-8")

    word = {"delete": "建议删", "move": "建议归档", "keep": "建议保留"}
    sums = {}
    for o in out:
        sums.setdefault(o["suggest"], [0, 0])
        sums[o["suggest"]][0] += 1
        sums[o["suggest"]][1] += o["size"]
    lines = [f"找到 {len(out)} 项（≥{min_mb} MB 的大文件" + ("，以及缓存/构建产物/日志" if junk else "") + "），"
             f"共 {H(sum(o['size'] for o in out))}"
             + ("。扫描到时间上限提前停止，结果不完整" if dc.state.get("truncated") else "") + "。"]
    lines.append("；".join(f"{word[k]} {n} 项 {H(s)}" for k, (n, s) in sums.items()))
    if use_ai:
        n_ai = sum(1 for o in out if o["by"] == "ai")
        lines.append(f"AI 给了 {n_ai} 项建议，其余按规则。" + (dc.state.get("error") or ""))
    lines.append("\n[id] 大小 | 类别 | 建议 | 路径 | 说明")
    for o in out[:limit]:
        lines.append(f"[{o['id']}] {H(o['size'])} | {o['category']} | {word[o['suggest']]} | {short(o['path'])}"
                     f"{'/' if o['is_dir'] else ''} | {'AI：' + o['reason'] if o['by'] == 'ai' else o['hint']}")
    if len(out) > limit:
        lines.append(f"… 另有 {len(out) - limit} 项未列出（调大 limit 可看全）")
    lines.append("\n要清理：把 id 或路径传给 trash_items（先预览，带 confirm: true 才移到废纸篓）。")
    return "\n".join(lines)


def _last_items():
    try:
        return {i["id"]: i for i in json.loads(LAST_SCAN.read_text(encoding="utf-8"))["items"]}
    except Exception:
        return {}


def _check(path):
    """返回不能清理的原因；可以清理返回 None。"""
    p = Path(path)
    if not p.is_absolute():
        return "需要绝对路径"
    if not os.path.lexists(p):
        return "不存在"
    real = Path(os.path.realpath(p)) if not p.is_symlink() else p
    home = dc.HOME
    if not real.is_relative_to(home):
        return "只清理家目录里的东西"
    rel = real.relative_to(home).parts
    if len(rel) < 2:
        return "家目录本身或第一层目录（如 ~/Downloads）不能整个清理"
    if rel[0] == ".Trash":
        return "已经在废纸篓里"
    if rel[0] == "Library" and len(rel) < 3:
        return "~/Library 下的整个分类目录不能清理，请指定到具体子目录"
    if dc.in_model_dir(real) or real.suffix.lower() in dc.MODEL_EXTS:
        return "模型权重由模型库管理，请用模型库迁移，不在这里删"
    return dc.protected_reason(p)


def trash_items(a):
    targets = a.get("targets") or []
    if isinstance(targets, str):
        targets = [targets]
    if not targets:
        raise ValueError("targets 为空：传 list_cleanable 给出的 id，或绝对路径")
    known = _last_items()
    by_path = {i["path"]: i for i in known.values()}
    ok, bad = [], []
    for t in targets:
        it = known.get(t) or by_path.get(os.path.expanduser(t))
        path = it["path"] if it else os.path.abspath(os.path.expanduser(t)) if t.startswith(("/", "~")) else None
        if not path:
            bad.append((t, "不是已知的 id（先运行 list_cleanable），也不是路径"))
            continue
        why = _check(path)
        if why:
            bad.append((path, why))
            continue
        size = it["size"] if it else (dc.dir_size(path) if os.path.isdir(path) else os.lstat(path).st_blocks * 512)
        ok.append({"path": path, "size": size, "category": it["category"] if it else ""})
    ok = [ok[i] for i in dc.drop_nested([o["path"] for o in ok])]  # 重复给的、父子套着的只算一次

    total = sum(o["size"] for o in ok)
    lines = []
    if not a.get("confirm"):
        lines.append(f"预览（还没动任何文件）：将把 {len(ok)} 项、共 {H(total)} 移到废纸篓")
        lines += [f"  {H(o['size']):>10}  {short(o['path'])}" for o in ok]
        if bad:
            lines.append(f"不会处理的 {len(bad)} 项：")
            lines += [f"  {short(p)}：{w}" for p, w in bad]
        if ok:
            lines.append("确认后用同样的 targets 加 confirm: true 再调一次。可在 Finder 废纸篓里「放回原处」，"
                         "或用 undo_action 撤销。")
        return "\n".join(lines)

    done, failed, freed = [], [], 0
    for o in ok:
        try:
            dest = dc.to_trash(o["path"])
            log_id = os.urandom(5).hex()
            dc.log_action({"id": log_id, "time": time.time(), "action": "trash", "src": o["path"],
                           "dest": dest, "size": o["size"], "undone": False, "via": "mcp"})
            done.append((o, log_id))
            freed += o["size"]
        except Exception as e:
            failed.append((o["path"], str(e)))
    lines.append(f"已移到废纸篓 {len(done)} 项，共 {H(freed)}（清空废纸篓后才真正释放空间）")
    lines += [f"  [{lid}] {H(o['size']):>10}  {short(o['path'])}" for o, lid in done]
    if failed:
        lines.append(f"失败 {len(failed)} 项：")
        lines += [f"  {short(p)}：{w}" for p, w in failed]
    if bad:
        lines.append(f"跳过 {len(bad)} 项：")
        lines += [f"  {short(p)}：{w}" for p, w in bad]
    lines.append("撤销：undo_action 传上面方括号里的记录 id。")
    return "\n".join(lines)


ACT = {"trash": "移到废纸篓", "move": "移到外置盘"}


def recent_actions(a):
    limit = max(1, min(int(a.get("limit") or 20), 300))
    rows = dc.read_log()[:limit]
    if not rows:
        return "还没有清理记录。"
    lines = ["最近的清理记录（新的在前）："]
    for r in rows:
        lines.append(f"[{r['id']}] {time.strftime('%m-%d %H:%M', time.localtime(r['time']))} "
                     f"{ACT.get(r['action'], r['action'])} {H(r['size'])} {short(r['src'])}"
                     + ("（已撤销）" if r.get("undone") else ""))
    return "\n".join(lines)


def undo_action(a):
    log_id = a.get("id") or ""
    row = next((r for r in dc.read_log() if r["id"] == log_id), None)
    if not row:
        raise ValueError("找不到这条记录（用 recent_actions 查 id）")
    if row.get("undone"):
        return "这条记录已经撤销过了。"
    desc = f"{ACT.get(row['action'], row['action'])}的 {short(row['src'])}（{H(row['size'])}），从 {short(row['dest'])} 放回原处"
    if not a.get("confirm"):
        problems = []
        if os.path.lexists(row["src"]):
            problems.append("原位置已有同名文件")
        if not os.path.lexists(row["dest"]):
            problems.append("找不到移走的文件（废纸篓已清空或外置盘没插）")
        return f"预览：将把{desc}。" + ("\n现在做不了：" + "；".join(problems) if problems else "\n确认请加 confirm: true 再调一次。")
    dc.undo(log_id)
    return f"已撤销：{desc}。"


TOOLS = {f.__name__: f for f in (disk_overview, scan_usage, list_cleanable, trash_items, recent_actions, undo_action)}


def run(name):
    real_stdout = sys.stdout
    sys.stdout = sys.stderr  # 工具执行期间的任何 print 都不能进协议通道
    try:
        args = json.loads(sys.stdin.read() or "{}")
        if name not in TOOLS:
            raise ValueError(f"未知工具 {name}")
        res = {"text": TOOLS[name](args), "error": False}
    except Exception as e:
        res = {"text": f"出错：{e}", "error": True}
    real_stdout.write(json.dumps(res, ensure_ascii=False) + "\n")
    real_stdout.flush()
