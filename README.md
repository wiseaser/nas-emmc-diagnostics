# NAS eMMC 诊断与两个缺陷的修复

对一台 4 盘位 NAS 做的一次完整 eMMC 寿命体检，顺带定位并修复了两个厂商缺陷。

**这台设备的 eMMC 健康度完全正常**（`life_time` 已耗 10–20%，`pre_eol_info` 为
Normal，0 条硬件错误）。真正的问题不是"盘快坏了"，而是**厂商的软件每天在
白白磨损它** —— 以及一个让 Windows 盘符映射莫名失效的命名缺陷。

---

## 目录结构

```
├── README.md                                   ← 你在这里
├── docs/
│   ├── emmc-lifetime-and-write-attribution.md  ← 通用方法论（与厂商无关，可独立复用）
│   └── case-study-two-bugs.md                  ← 本次案例：两个缺陷的完整排查与修复
├── patches/
│   ├── 0001-samba-staging-tree-idempotence.patch
│   ├── 0002-samba-size-based-share-alias.patch
│   └── README.md                               ← 应用/回滚说明
└── tools/
    └── emmc_health_check.sh                    ← 一键体检脚本
```

---

## 三个核心结论

### 1. eMMC 没有 SMART，但有标准读法

`life_time` / `pre_eol_info` 是 JEDEC JESD84 标准字段，内核直接导出到 sysfs，
不需要装任何工具。字段语义和三个常见陷阱见
[方法论文档](docs/emmc-lifetime-and-write-attribution.md)。

### 2. 写入归因必须按设备过滤

`/proc/<pid>/io` 的 `write_bytes` 统计的是**所有块设备**，不区分 eMMC 和机械盘 ——
用它做归因会得出完全错误的结论。正确做法是 ftrace 块层过滤：

```bash
grep "block_rq_issue" /sys/kernel/debug/tracing/trace | grep "179,0"
```

而且要区分"应用在写"和"内核写回在写" —— 大量场景下真正的写入者是
`kworker` 写回线程，应用只是把数据写进了 page cache。

### 3. 90% 的 eMMC 写入是厂商软件白送的

| | 日均写入 |
|---|---|
| 修复前 | **40 GB/day**（年 14.3 TB） |
| 修复后 | **1.65 GB/day**（年 0.6 TB） |

根因：厂商守护脚本每 2 分钟重跑一次 SMB 服务，而该服务的启动脚本里把
"重载配置"和"重新解压 52 MB 安装包"捆在了一起，且解压产物**运行时从不读取**。

---

## 两个缺陷速览

| | Bug #1 | Bug #2 |
|---|---|---|
| 现象 | eMMC 年损耗 14 TB | Windows 盘符映射失效 |
| 根因 | 解压 staging 树无幂等保护 | 共享名用内部池键，与用户可见名脱节 |
| 修复 | 加 `if [ ! -d ... ]` 守卫 | 按容量标签额外发布别名共享 |
| 效果 | 40 → 1.65 GB/day | 映射不再因池键变化而断 |

**两者不同源**，但都源于同一个设计习惯：用不可变的内部标识符驱动行为。
完整时间线证据见[案例文档](docs/case-study-two-bugs.md)。

---

## 快速上手

```bash
# 一键体检（只读，不修改任何东西）
sudo ./tools/emmc_health_check.sh
```

输出包含：寿命读数、累计写入量、分区级分布、每秒写入速率、
硬件错误计数、设备年龄交叉验证。

---

## 适用性说明

- **方法论文档**（`docs/emmc-lifetime-and-write-attribution.md`）与厂商无关，
  适用于任何把系统根目录放在 eMMC 上的嵌入式设备
- **patch** 针对特定 the vendor OS 版本（服务包版本 `V3.0.2026082601`），
  依赖厂商内部实现，**升级后大概率需要重新适配**。详见 `patches/README.md`

---

## 脱敏

本仓库所有设备标识、序列号、MAC、IP、账号密码、目录名、主机名均已替换为
占位符。厂商内部路径保留为结构说明用（`/opt/vendor/...`），
不含任何厂商原始代码 —— patch 以 unified diff 形式提供，仅含变更的 hunk。
