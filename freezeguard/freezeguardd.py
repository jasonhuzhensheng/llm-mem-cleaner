#!/usr/bin/python3
# -*- coding: utf-8 -*-
"""
FreezeGuard 防卡死守护进程（以 root 身份由 launchd 常驻运行）

做三件事：
1. 黑匣子：每 10 秒把内存压力、交换区、GPU 占用、占内存/CPU 最多的进程写进日志并落盘，
   就算再次强制关机，也能看出关机前是谁在吃资源。
2. 卡死检测：内存压力危急、单个进程吃掉绝大部分内存、或者屏幕（WindowServer）失去响应时，
   找出罪魁进程，先 SIGTERM 再 SIGKILL。
3. 报错：杀掉后弹窗 + 通知，写明是哪个软件、占了多少、为什么杀。
   开机时如果发现上次是长按电源键强制关机，会把关机前黑匣子里的嫌疑进程弹窗告诉你。
"""
import glob
import json
import os
import re
import signal
import subprocess
import sys
import time
import traceback

APP_DIR = "/Library/Application Support/FreezeGuard"
CONFIG_PATH = os.path.join(APP_DIR, "config.json")
STATE_PATH = os.path.join(APP_DIR, "state.json")
LOG_DIR = "/Library/Logs/FreezeGuard"
BLACKBOX = os.path.join(LOG_DIR, "blackbox.log")
EVENTS = os.path.join(LOG_DIR, "events.log")
RUN_DIR = "/private/var/tmp/freezeguard"
HEARTBEAT = os.path.join(RUN_DIR, "heartbeat.json")

DEFAULTS = {
    "dry_run": False,                    # true：只报警不杀进程
    "interval_sec": 2,
    "blackbox_every_sec": 10,
    "blackbox_max_mb": 30,
    # 内存规则
    "critical_pressure_hold_sec": 6,     # 内存压力「危急」持续多久就杀
    "low_free_percent": 8,               # 系统可用内存百分比低于此值……
    "low_free_hold_sec": 10,             # ……持续多久就杀
    "single_hog_percent": 80,            # 单个进程占物理内存超过此比例……
    "single_hog_hold_sec": 30,           # ……且内存压力≥警告，持续多久就杀
    "min_kill_footprint_gb": 2,          # 内存规则下，罪魁至少要占这么多才杀
    # 屏幕卡死规则（需要用户会话里的心跳探针）
    "ui_stall_sec": 8,                   # WindowServer 多久没响应算卡死
    "ui_min_cpu_percent": 60,            # 按 CPU 选罪魁时的最低占用
    "restart_windowserver_after_sec": 120,  # 杀完还卡这么久，重启 WindowServer（会注销，0=关闭）
    "cooldown_sec": 25,                  # 两次动作之间至少间隔
    "allow_kill_root_thirdparty": False, # 是否允许杀 root 身份的第三方进程
    "never_kill": ["FreezeGuardProbe", "loginwindow", "WindowServer", "kernel_task",
                   "launchd", "Finder", "Dock", "SystemUIServer", "ControlCenter"],
}

PROTECTED_PREFIXES = ("/System/", "/usr/", "/sbin/", "/bin/", "/Library/Apple/",
                      "/private/var/db/", "/Library/Application Support/FreezeGuard/")


# ---------------------------------------------------------------- 基础工具

def now():
    return time.time()


def ts(t=None):
    return time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(t or now()))


def run(cmd, timeout=8):
    try:
        return subprocess.run(cmd, capture_output=True, text=True, timeout=timeout,
                              errors="replace").stdout
    except Exception:
        return ""


def sysctl(name):
    out = run(["/usr/sbin/sysctl", "-n", name], timeout=3).strip()
    return out


def load_json(path, default):
    try:
        with open(path) as f:
            return json.load(f)
    except Exception:
        return default


def save_json(path, data):
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        json.dump(data, f, ensure_ascii=False, indent=2)
    os.replace(tmp, path)


def append_synced(path, line):
    with open(path, "a", encoding="utf-8") as f:
        f.write(line.rstrip("\n") + "\n")
        f.flush()
        os.fsync(f.fileno())


def rotate(path, max_mb):
    try:
        if os.path.getsize(path) > max_mb * 1024 * 1024:
            os.replace(path, path + ".1")
    except FileNotFoundError:
        pass


def human(nbytes):
    gb = nbytes / 1024 ** 3
    return f"{gb:.1f} GB" if gb >= 1 else f"{nbytes / 1024 ** 2:.0f} MB"


# ---------------------------------------------------------------- 采样

RAM = int(sysctl("hw.memsize") or 0)


def memory_state():
    pressure = int(sysctl("kern.memorystatus_vm_pressure_level") or 1)  # 1 正常 2 警告 4 危急
    free_pct = int(sysctl("kern.memorystatus_level") or 100)
    swap = sysctl("vm.swapusage")
    m = re.search(r"used = ([\d.]+)M", swap)
    swap_used = float(m.group(1)) * 1024 ** 2 if m else 0
    return pressure, free_pct, swap_used


def gpu_util():
    out = run(["/usr/sbin/ioreg", "-r", "-d", "1", "-c", "IOAccelerator"], timeout=4)
    m = re.findall(r'"Device Utilization %"=(\d+)', out)
    return max(map(int, m)) if m else -1


_UNIT = {"B": 1, "K": 1024, "M": 1024 ** 2, "G": 1024 ** 3, "T": 1024 ** 4}


def parse_size(s):
    m = re.match(r"([\d.]+)([BKMGT])", s.rstrip("+-"))
    return int(float(m.group(1)) * _UNIT[m.group(2)]) if m else 0


def top_memory(n=8):
    """返回 [(pid, footprint_bytes)]，按实际内存占用（含压缩/交换）排序。"""
    out = run(["/usr/bin/top", "-l", "1", "-o", "mem", "-n", str(n), "-stats", "pid,mem"], timeout=10)
    rows, started = [], False
    for line in out.splitlines():
        if line.startswith("PID"):
            started = True
            continue
        if started:
            parts = line.split()
            if len(parts) >= 2 and parts[0].isdigit():
                rows.append((int(parts[0]), parse_size(parts[1])))
    return rows


def process_table():
    """pid -> dict(ppid, uid, cpu, rss, comm)"""
    out = run(["/bin/ps", "-axo", "pid=,ppid=,uid=,%cpu=,rss=,comm="], timeout=6)
    table = {}
    for line in out.splitlines():
        parts = line.split(None, 5)
        if len(parts) < 6:
            continue
        try:
            table[int(parts[0])] = {"ppid": int(parts[1]), "uid": int(parts[2]),
                                    "cpu": float(parts[3]), "rss": int(parts[4]) * 1024,
                                    "comm": parts[5]}
        except ValueError:
            pass
    return table


def top_gpu():
    """用 powermetrics（需要 root）取每个进程的 GPU 时间，返回 [(pid, gpu_ms_per_s)]。"""
    out = run(["/usr/bin/powermetrics", "--samplers", "tasks", "--show-process-gpu",
               "-n", "1", "-i", "1000"], timeout=8)
    rows, cols = [], None
    for line in out.splitlines():
        if "GPU ms/s" in line and "ID" in line:
            cols = re.split(r"\s{2,}", line.strip())
            continue
        if cols:
            if not line.strip():
                if rows:
                    break
                continue
            parts = re.split(r"\s{2,}", line.strip())
            if len(parts) != len(cols):
                continue
            try:
                pid = int(parts[cols.index("ID")])
                g = float(parts[cols.index("GPU ms/s")])
                rows.append((pid, g))
            except (ValueError, IndexError):
                pass
    rows.sort(key=lambda r: -r[1])
    return rows


def full_command(pid):
    return run(["/bin/ps", "-o", "command=", "-p", str(pid)], timeout=3).strip()


import ctypes
_libc = ctypes.CDLL(None)
try:
    _resp = _libc.responsibility_get_pid_responsible_for_pid
    _resp.argtypes = [ctypes.c_int]; _resp.restype = ctypes.c_int
except AttributeError:
    _resp = None

KNOWN = [("WindowServer", "系统·屏幕显示"), ("kernel_task", "系统内核"), ("mds", "系统·聚焦索引"),
         ("mdworker", "系统·聚焦索引"), ("corespotlightd", "系统·聚焦索引"), ("duetexpertd", "系统·Siri建议"),
         ("mediaanalysisd", "系统·照片分析"), ("photoanalysisd", "系统·照片分析"),
         ("TGOnDeviceInferenceProviderService", "系统·Apple智能"), ("fileproviderd", "系统·iCloud同步"),
         ("cloudd", "系统·iCloud同步"), ("kavd", "卡巴斯基杀毒"), ("com.kaspersky", "卡巴斯基杀毒"),
         ("llama-server", "llama.cpp本地大模型"), ("ollama", "Ollama")]


def _app_from_path(path):
    outer = re.findall(r"([^/]+)\.app(?:/|$)", path)
    return outer[0] if outer else None


def app_of(pid, table):
    """找到所属的软件：先问系统「谁负责这个进程」，再沿父进程链找 .app，最后查已知表。"""
    if "kaspersky" in table.get(pid, {}).get("comm", "").lower():
        return "卡巴斯基杀毒"
    if _resp:
        try:
            r = _resp(pid)
            if r > 0 and r in table:
                a = _app_from_path(table[r]["comm"])
                if a:
                    return a
        except Exception:
            pass
    comm = table.get(pid, {}).get("comm", "")
    name = os.path.basename(comm)
    for k, v in KNOWN:
        if name.startswith(k) or ("/" + k) in comm:
            return v
    chain, p, seen = [], pid, set()
    while p and p > 1 and p not in seen and p in table:
        seen.add(p)
        chain.append(table[p]["comm"])
        p = table[p]["ppid"]
    for comm in chain:
        m = re.search(r"([^/]+)\.app/", comm)
        if m:
            # 取最外层 .app
            outer = re.findall(r"([^/]+)\.app/", comm)
            return outer[0]
    return os.path.basename(table.get(pid, {}).get("comm", "?"))


def describe(pid, table):
    info = table.get(pid, {})
    comm = info.get("comm", "?")
    name = os.path.basename(comm)
    app = app_of(pid, table)
    cmd = full_command(pid)
    script = ""
    for m in re.finditer(r"(?:^|\s)(\S*?)([^\s/]+\.(?:py|js|mjs|sh|rb))(?=\s|$)", cmd):
        if not (m.group(1) + m.group(2)).startswith("-"):
            script = m.group(2)
            break
    label = app if app == name else f"{app}（进程 {name}{' ' + script if script else ''}）"
    return {"pid": pid, "name": name, "app": app, "label": label, "path": comm,
            "command": cmd[:500], "uid": info.get("uid")}


def user_session():
    """当前登录图形界面的用户 (uid, name)。"""
    try:
        st = os.stat("/dev/console")
        uid = st.st_uid
        if uid == 0:
            return None
        import pwd
        return uid, pwd.getpwuid(uid).pw_name
    except Exception:
        return None


# ---------------------------------------------------------------- 判断能不能杀

def killable(pid, table, cfg):
    info = table.get(pid)
    if not info or pid <= 1 or pid == os.getpid():
        return False
    name = os.path.basename(info["comm"])
    if name in cfg["never_kill"]:
        return False
    if info["comm"].startswith(PROTECTED_PREFIXES):
        return False
    if info["uid"] < 500:
        if not (info["uid"] == 0 and cfg["allow_kill_root_thirdparty"]):
            return False
    return True


def kill(pid, cfg):
    if cfg["dry_run"]:
        return "dry_run"
    try:
        os.kill(pid, signal.SIGTERM)
    except ProcessLookupError:
        return "gone"
    for _ in range(30):
        time.sleep(0.1)
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return "SIGTERM"
    try:
        os.kill(pid, signal.SIGKILL)
        return "SIGKILL"
    except ProcessLookupError:
        return "SIGTERM"


# ---------------------------------------------------------------- 报警

def notify_user(title, message, alert=True):
    sess = user_session()
    if not sess:
        return
    uid, name = sess
    esc = lambda s: s.replace("\\", "\\\\").replace('"', '\\"')
    base = ["/bin/launchctl", "asuser", str(uid), "/usr/bin/sudo", "-u", name, "/usr/bin/osascript", "-e"]
    subprocess.Popen(base + [f'display notification "{esc(message[:200])}" with title "{esc(title)}" sound name "Basso"'],
                     stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    if alert:
        script = (f'display alert "{esc(title)}" message "{esc(message)}" as critical '
                  f'buttons {{"打开日志", "知道了"}} default button "知道了" giving up after 3600')
        cmd = base + [script]
        # 选「打开日志」就打开事件日志
        wrapper = ("out=$(" + " ".join(_q(c) for c in cmd) + "); "
                   "case \"$out\" in *打开日志*) /bin/launchctl asuser " + str(uid) +
                   " /usr/bin/sudo -u " + _q(name) + " /usr/bin/open -a Console " + _q(EVENTS) + ";; esac")
        subprocess.Popen(["/bin/sh", "-c", wrapper], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def _q(s):
    return "'" + str(s).replace("'", "'\\''") + "'"


def record_event(kind, detail):
    detail = dict(detail, time=ts(), kind=kind)
    append_synced(EVENTS, json.dumps(detail, ensure_ascii=False))


# ---------------------------------------------------------------- 主循环

class Guard:
    def __init__(self):
        self.cfg = dict(DEFAULTS)
        self.cfg.update(load_json(CONFIG_PATH, {}))
        self.state = load_json(STATE_PATH, {})
        self.since = {}           # 条件名 -> 首次满足时间
        self.last_action = 0
        self.last_blackbox = 0
        self.last_loop = now()
        self.last_wall, self.last_mono = now(), time.monotonic()
        self.woke_at = now()      # 守护刚启动（开机）之前的空档也不算卡死
        self.ui_stuck_since = None
        self.killed_during_stall = False

    def hold(self, key, cond, need):
        """条件持续满足 need 秒才返回 True。"""
        if not cond:
            self.since.pop(key, None)
            return False
        start = self.since.setdefault(key, now())
        return now() - start >= need

    def check_sleep(self):
        """墙上时间比 monotonic（macOS 睡眠时不走）多走的那段就是睡眠：睡着的时间不算屏幕卡死。"""
        t, mono = now(), time.monotonic()
        if (t - self.last_wall) - (mono - self.last_mono) > 1:
            self.woke_at = t
            self.since.clear()
            self.ui_stuck_since = None
        self.last_wall, self.last_mono = t, mono

    # -- 心跳
    def ui_stall_seconds(self):
        self.check_sleep()
        hb = load_json(HEARTBEAT, None)
        if not hb:
            return 0
        t = now()
        # 探针本身 5 分钟没写过心跳 = 探针没在跑（没登录或被关），不判断
        if t - hb.get("written_at", 0) > 300:
            return 0
        if t - hb.get("written_at", 0) > 15:
            # 写心跳的线程也停了：整个用户会话卡住
            return max(0, t - max(hb.get("last_ok", t), self.woke_at))
        started = hb.get("probe_started", 0)
        if hb.get("in_flight") and started:
            return max(0, t - max(started, self.woke_at))
        return 0

    # -- 黑匣子
    def blackbox(self, pressure, free_pct, swap_used, gpu, stall, table, mem_rows):
        rotate(BLACKBOX, self.cfg["blackbox_max_mb"])
        def tag(p):
            n = os.path.basename(table.get(p, {}).get("comm", str(p)))
            a = app_of(p, table) if p in table else n
            return f"{n}[{p}]" + ("" if a == n else "{" + a.replace(",", " ").replace("=", " ") + "}")
        mem = [f"{tag(p)}={human(b)}（{b * 100 / RAM:.0f}%）" if RAM else f"{tag(p)}={human(b)}"
               for p, b in mem_rows[:6]]
        cpu_rows = sorted(table.items(), key=lambda kv: -kv[1]["cpu"])[:5]
        cpu = [f"{tag(p)}={v['cpu']:.0f}%" for p, v in cpu_rows]
        pname = {1: "正常", 2: "警告", 4: "危急"}.get(pressure, str(pressure))
        line = (f"{ts()} | 内存压力={pname} 可用={free_pct}% 交换={human(swap_used)} GPU={gpu}% "
                f"屏幕无响应={stall:.0f}s | 内存: {', '.join(mem)} | CPU: {', '.join(cpu)}")
        append_synced(BLACKBOX, line)

    # -- 动作
    def act(self, pid, reason, table, extra=""):
        d = describe(pid, table)
        mem_rows = dict(top_memory(15))
        foot = mem_rows.get(pid, table.get(pid, {}).get("rss", 0))
        how = kill(pid, self.cfg)
        self.last_action = now()
        record_event("kill", {"reason": reason, "result": how, "footprint": human(foot),
                              "cpu": table.get(pid, {}).get("cpu"), **d})
        verb = "（演习模式，未真正杀掉）" if how == "dry_run" else "已被强制结束"
        msg = (f"出问题的软件：{d['label']}\n"
               f"进程：{d['name']}（PID {pid}）\n"
               f"占用内存：{human(foot)}（总内存的 {foot * 100 / RAM:.0f}%）　CPU：{table.get(pid, {}).get('cpu', 0):.0f}%\n"
               f"原因：{reason}{extra}\n\n"
               f"它{verb}。记录在 {EVENTS}")
        notify_user(f"FreezeGuard：{d['app']} 让电脑快卡死了", msg)

    def pick_memory_culprit(self, table):
        for pid, b in top_memory(15):
            if b < self.cfg["min_kill_footprint_gb"] * 1024 ** 3:
                break
            if killable(pid, table, self.cfg):
                return pid, b
        return None, 0

    def pick_ui_culprit(self, table, pressure, gpu):
        if pressure >= 2:
            pid, b = self.pick_memory_culprit(table)
            if pid:
                return pid, f"屏幕卡死，同时内存紧张（占用 {human(b)}，全机最多）"
        if gpu >= 90:
            for pid, g in top_gpu():
                if g < 100:
                    break
                if killable(pid, table, self.cfg):
                    return pid, f"屏幕卡死，GPU 被占满（它每秒占用 GPU {g:.0f} 毫秒，全机最多）"
        for pid, info in sorted(table.items(), key=lambda kv: -kv[1]["cpu"]):
            if info["cpu"] < self.cfg["ui_min_cpu_percent"]:
                break
            if killable(pid, table, self.cfg):
                return pid, f"屏幕卡死，CPU 占用 {info['cpu']:.0f}%（全机最高）"
        return None, ""

    def restart_windowserver(self, stall):
        record_event("restart_windowserver", {"stall_sec": round(stall)})
        append_synced(BLACKBOX, f"{ts()} | 屏幕卡死 {stall:.0f}s，杀进程无效，重启 WindowServer")
        if not self.cfg["dry_run"]:
            run(["/usr/bin/killall", "-9", "WindowServer"], timeout=5)
        self.state["pending_ws_notice"] = {"time": ts(), "stall": round(stall)}
        save_json(STATE_PATH, self.state)
        self.last_action = now()

    def tick(self):
        cfg = self.cfg
        t = now()
        if t - self.last_loop > 20:          # 刚从睡眠醒来，清掉计时
            self.since.clear()
            self.ui_stuck_since = None
        self.check_sleep()
        self.last_loop = t

        pressure, free_pct, swap_used = memory_state()
        stall = self.ui_stall_seconds()
        need_blackbox = t - self.last_blackbox >= cfg["blackbox_every_sec"]
        alarm = pressure >= 2 or free_pct <= cfg["low_free_percent"] + 5 or stall >= 3

        table = mem_rows = None
        gpu = -1
        if need_blackbox or alarm:
            table = process_table()
            mem_rows = top_memory(8)
            gpu = gpu_util()
        if need_blackbox or (alarm and t - self.last_blackbox >= 2):
            self.blackbox(pressure, free_pct, swap_used, gpu, stall, table, mem_rows)
            self.last_blackbox = t

        if not alarm:
            self.since.clear()
            self.ui_stuck_since = None
            self.killed_during_stall = False
            return

        cooling = t - self.last_action < cfg["cooldown_sec"]

        # 规则 1：内存压力危急 / 可用内存过低
        crit = self.hold("critical", pressure >= 4, cfg["critical_pressure_hold_sec"])
        low = self.hold("lowfree", free_pct <= cfg["low_free_percent"], cfg["low_free_hold_sec"])
        if (crit or low) and not cooling:
            pid, b = self.pick_memory_culprit(table)
            if pid:
                why = "内存压力达到「危急」" if crit else f"系统可用内存只剩 {free_pct}%"
                self.act(pid, f"{why}，它占内存最多（{human(b)}）", table)
                self.since.clear()
                return

        # 规则 2：单个进程吃掉绝大部分内存
        hog = None
        if mem_rows and RAM:
            p0, b0 = mem_rows[0]
            if b0 >= RAM * cfg["single_hog_percent"] / 100 and killable(p0, table, cfg):
                hog = (p0, b0)
        if self.hold("hog", bool(hog) and pressure >= 2, cfg["single_hog_hold_sec"]) and not cooling:
            p0, b0 = hog
            self.act(p0, f"单个进程占用 {human(b0)}，超过物理内存 {RAM * cfg['single_hog_percent'] // 100 // 1024 ** 3} GB 上限，且内存压力已是「警告」", table)
            self.since.clear()
            return

        # 规则 3：屏幕卡死
        if stall >= cfg["ui_stall_sec"]:
            if self.ui_stuck_since is None:
                self.ui_stuck_since = t - stall
            if not cooling:
                pid, why = self.pick_ui_culprit(table, pressure, gpu)
                if pid:
                    self.act(pid, why, table, extra=f"（屏幕已 {stall:.0f} 秒无响应）")
                    self.killed_during_stall = True
                    return
                if not self.since.get("stall_logged"):
                    self.since["stall_logged"] = t
                    record_event("ui_stall_no_culprit", {"stall_sec": round(stall), "pressure": pressure,
                                                         "gpu": gpu, "free_pct": free_pct})
            limit = cfg["restart_windowserver_after_sec"]
            if limit and stall >= limit and not cooling:
                self.restart_windowserver(stall)
        else:
            self.ui_stuck_since = None
            self.killed_during_stall = False

    # -- 开机检查：上次是不是强制关机
    def boot_check(self):
        resets = sorted(glob.glob("/Library/Logs/DiagnosticReports/ResetCounter-*.diag"), key=os.path.getmtime)
        last_seen = self.state.get("last_reset_seen", 0)
        news = [p for p in resets if os.path.getmtime(p) > last_seen]
        if resets:
            self.state["last_reset_seen"] = os.path.getmtime(resets[-1])
        pending_ws = self.state.pop("pending_ws_notice", None)
        save_json(STATE_PATH, self.state)
        if pending_ws:
            self.deferred.append(("FreezeGuard：屏幕卡死后已重启 WindowServer",
                                  f"{pending_ws['time']} 屏幕连续 {pending_ws['stall']} 秒没有响应，杀掉可疑进程后仍然卡住，"
                                  f"所以重启了图形界面（会注销）。卡死前的资源占用见 {BLACKBOX}"))
        if not last_seen:   # 第一次运行只记基线
            return
        for p in news:
            txt = open(p, errors="replace").read()
            if "force_off" not in txt and "btn_rst" not in txt:
                continue
            boot_time = os.path.getmtime(p)
            lines = []
            try:
                for line in open(BLACKBOX, encoding="utf-8", errors="replace"):
                    lines.append(line)
            except FileNotFoundError:
                pass
            # 取开机前最后几条记录
            before = [l for l in lines if _line_time(l) and _line_time(l) < boot_time - 30][-4:]
            if not before:
                continue
            last = before[-1]
            suspects = re.search(r"内存: ([^|]*)", last)
            msg = ("检测到上次是长按电源键强制关机。\n\n关机前最后的记录：\n" +
                   last.split(" | ")[0] + "\n" + last.split(" | ")[1] + "\n\n"
                   "占内存最多的进程：\n" + (suspects.group(1).replace(", ", "\n") if suspects else "?") +
                   f"\n\n完整记录在 {BLACKBOX}")
            record_event("forced_shutdown_detected", {"last_blackbox": last.strip()})
            self.deferred.append(("FreezeGuard：上次死机前的嫌疑进程", msg))

    def main(self):
        os.makedirs(LOG_DIR, exist_ok=True)
        os.makedirs(RUN_DIR, exist_ok=True)
        os.chmod(RUN_DIR, 0o1777)
        self.deferred = []
        try:
            self.boot_check()
        except Exception:
            append_synced(EVENTS, json.dumps({"time": ts(), "kind": "error", "trace": traceback.format_exc()}))
        record_event("start", {"pid": os.getpid(), "dry_run": self.cfg["dry_run"]})
        while True:
            try:
                if self.deferred and user_session():
                    # 等用户登录桌面后再弹
                    time.sleep(20)
                    for title, msg in self.deferred:
                        notify_user(title, msg)
                    self.deferred = []
                self.tick()
            except Exception:
                append_synced(EVENTS, json.dumps({"time": ts(), "kind": "error", "trace": traceback.format_exc()}))
            time.sleep(self.cfg["interval_sec"])


def _line_time(line):
    try:
        return time.mktime(time.strptime(line[:19], "%Y-%m-%d %H:%M:%S"))
    except Exception:
        return None


if __name__ == "__main__":
    if os.geteuid() != 0:
        print("需要 root 运行（由 launchd 启动）", file=sys.stderr)
    Guard().main()
