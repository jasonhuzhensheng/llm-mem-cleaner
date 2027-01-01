"""睡眠不算卡死。用法：/usr/bin/python3 test_sleep.py [要测的文件]。假时钟，不结束任何程序。"""
import importlib.util, os, sys, tempfile
f = sys.argv[1] if len(sys.argv) > 1 else os.path.join(os.path.dirname(os.path.abspath(__file__)), "freezeguardd.py")
from importlib.machinery import SourceFileLoader
L = SourceFileLoader("fg", f); m = importlib.util.module_from_spec(importlib.util.spec_from_loader("fg", L)); L.exec_module(m)
d = tempfile.mkdtemp()
W = [1e9]; M = [5e4]; HB = [None]
class T:
    def __getattr__(s, k): return getattr(__import__("time"), k)
    def time(s): return W[0]
    def monotonic(s): return M[0]
m.time = T(); m.BLACKBOX = d + "/b"; m.EVENTS = d + "/e"; m.STATE_PATH = d + "/s"; m.CONFIG_PATH = d + "/c"
m.kill = lambda *a: "假的"; m.notify_user = lambda *a: None; m.run = lambda *a, **k: None
m.load_json = lambda p, x: HB[0] if p == m.HEARTBEAT else x
m.memory_state = lambda: (1, 73, 0); m.gpu_util = lambda: 8; m.top_memory = lambda n: []
m.killable = lambda *a: True
m.process_table = lambda: {33014: {"cpu": 65.0, "rss": 1, "comm": "x"}}
bad = 0
def case(name, slept, stuck, want, culprit=True, inflight=True, midtick=False, boot=0):
    global bad
    g = m.Guard(); did = []
    g.act = lambda *a, **k: did.append("杀"); g.restart_windowserver = lambda s: did.append("重启界面")
    g.blackbox = lambda *a: None
    if not culprit: g.pick_ui_culprit = lambda *a: (None, "")
    def beat(ok=True): HB[0] = {"written_at": W[0], "last_ok": W[0], "in_flight": inflight, "probe_started": W[0]}
    beat()
    if boot: HB[0].update(last_ok=W[0]-boot, probe_started=W[0]-boot)
    g.tick()
    if midtick:
        ms = m.memory_state
        def sl(): W[0] += slept; return ms()
        m.memory_state = sl; g.tick(); m.memory_state = ms
    else: W[0] += slept
    for _ in range(stuck // 2): W[0] += 2; M[0] += 2; g.tick()
    if not stuck: g.tick()
    beat(); W[0] += 1; M[0] += 1; g.tick()
    ok = (did[:1] == want[:1]) if want else not did
    bad += not ok; print("✓" if ok else "✗", name, did[:3])
case("睡 74 秒，醒来 2 秒内恢复：不杀", 74, 2, [])
case("睡 74 秒，写心跳的线程停着：不杀", 74, 2, [], inflight=False)
case("睡 15 秒：不杀", 15, 2, [])
case("睡 200 秒，没有可杀的：不重启界面", 200, 2, [], culprit=False)
case("检查到一半时睡着：不杀", 74, 2, [], midtick=True)
case("开机时探针已等 74 秒：不杀", 0, 2, [], boot=74)
case("真卡死 12 秒：照样杀", 0, 12, ["杀"])
case("睡醒后真卡死 12 秒：照样杀", 74, 12, ["杀"])
case("真卡死 130 秒，没有可杀的：照样重启界面", 0, 130, ["重启界面"], culprit=False)
print("通过" if not bad else "没通过"); sys.exit(bool(bad))
