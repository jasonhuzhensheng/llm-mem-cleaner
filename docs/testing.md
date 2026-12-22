# 测试说明

> 规则见 `~/.claude/snippets/APP-RULES.md`「测试版和正式版分开」。测试版和正式版只同步代码，不同步内容。

| | 测试 | 正式 |
|---|---|---|
| 程序 | `app-test.sh make memclean` 打的「AI内存测试」 | 「AI内存」 |
| 数据目录 | `~/Library/Application Support/AIAppTest/memclean/home` | `UserDefaults local.llm-mem-cleaner、~/.diskclean/log.jsonl、/Library/Application Support/FreezeGuard/` |
| 端口 / 账号 | 不开端口、不登账号（沙箱挡住钥匙串、网关和正式版的端口） | 正式的端口和账号 |
| 内容 | `test-data/make.py` 单独生成的假数据，`app-test.sh data memclean` 放进测试版 | 真实数据，测试不读不写 |
| 窗口 | 只在 UGREEN 虚拟屏 | 主屏 |

## 样例数据

- 重新生成：`app-test.sh clean memclean`，再 `app-test.sh data memclean`（脚本在 `~/.claude/snippets/`；固定随机种子，可重复运行）
- 内存高峰记录 10 笔（偏好设置，含超长程序名）；自动更新、自动优化都关
- 磁盘清理操作记录 160 条（移废纸篓 / 移外置盘、已撤销、0 字节；目标文件不存在，撤销会报「找不到」）
- `~/测试垃圾/` 120 个假项目和一个空文件夹，扫描用
- 偏好用 `defaults import` 写进测试版自己的域 local.llm-mem-cleaner.test（假家目录里直接放 plist 不生效；`app-test.sh clean` 不会清它）

## 验收办法

1. `app-test.sh cli memclean --mcp` 调 `memory_overview`（recent_peaks 是测试记录）、`recent_actions`（test000159…）、`scan_usage`（只扫到测试家目录）
2. 不要调 `free_memory`、`terminate_process`、`trash_items`：前两个作用在整台电脑上

## 测试版里测不到的

- 界面（norun：会清内存，不启动）
- FreezeGuard 的状态、配置、事件是系统级文件，测试版读到的是本机真实内容，没有造假
- 内存概况和进程排行是本机实时数据
