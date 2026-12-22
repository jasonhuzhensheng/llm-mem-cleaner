#!/usr/bin/python3
"""「AI内存」测试版专用假数据。只写 TEST_HOME 里面。"""
import json, os, plistlib, random, sys, time, subprocess

home = os.environ.get("TEST_HOME", "").rstrip("/")
if not home.endswith("/Library/Application Support/AIAppTest/memclean/home"):
    sys.exit("TEST_HOME 不是 memclean 的测试家目录，退出")
random.seed(20261222)
LONG = "测试超长文字，用来看换行和截断。" * 40


def write(rel, data):
    p = os.path.join(home, rel)
    os.makedirs(os.path.dirname(p), exist_ok=True)
    with open(p, "wb") as f:
        f.write(data if isinstance(data, bytes) else data.encode("utf-8"))


def dump(rel, obj):
    write(rel, json.dumps(obj, ensure_ascii=False, indent=2))


# 只造：内存高峰记录（偏好设置）、磁盘清理的操作记录和几个可扫描的测试文件。
# FreezeGuard 的配置和日志在 /Library、/private/var/tmp（系统级，正式数据），这里不碰。
REF = 978307200  # JSONEncoder 默认的 Date：从 2001-01-01 起的秒数
now = time.time()
names = ["测试大模型引擎", "测试浏览器", "测试虚拟机", "测试超长名字的程序-" + LONG[:80], "测试编辑器"]
peaks = [{"at": now - REF - i * 3600, "name": names[i % 5], "detail": "假进程 test%d.py（example.com）" % i,
          "bytes": random.randint(1, 60) * 1024 ** 3} for i in range(10)]
def set_prefs(domain, values):
    # 偏好设置由 cfprefsd 管，写进假家目录的 plist 它不读；要用 defaults 写进测试版自己的域（和正式版不是同一个）
    assert domain.endswith(".test")
    subprocess.run(["/usr/bin/defaults", "import", domain, "-"], input=plistlib.dumps(values), check=True)


set_prefs("local.llm-mem-cleaner.test", {"memoryPeaks": json.dumps(peaks, ensure_ascii=False).encode(),
                                        "memoryPeakThreshold": 0.8, "autoUpdate": False, "autoOptimize": False})

rows = []
for i in range(160):
    act = "move" if i % 3 == 0 else "trash"
    name = "测试旧文件%03d.bin" % i if i % 20 else "测试" + LONG[:60] + str(i)
    src = os.path.join(home, "测试垃圾", name)
    dest = ("/Volumes/测试假硬盘/归档/" if act == "move" else os.path.join(home, ".Trash/")) + name  # dest 不存在：撤销会报「找不到」
    rows.append({"id": "test%06d" % i, "time": now - (160 - i) * 1800, "action": act, "src": src, "dest": dest,
                 "size": random.randint(0, 5 * 10 ** 9) if i % 17 else 0, "undone": i % 7 == 0})
write(".diskclean/log.jsonl", "".join(json.dumps(r, ensure_ascii=False) + "\n" for r in rows))
for i in range(120):
    write("测试垃圾/项目%03d/node_modules/测试依赖.js" % i, "// 测试\n" * random.randint(1, 200))
os.makedirs(os.path.join(home, "测试垃圾/空文件夹"), exist_ok=True)
print("memclean：高峰 %d 笔，操作记录 %d 条，测试项目 120 个" % (len(peaks), len(rows)))
