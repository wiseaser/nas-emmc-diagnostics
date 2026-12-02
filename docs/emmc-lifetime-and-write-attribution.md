# eMMC 寿命检测与写入归因方法论

> 本文方法与厂商无关，适用于任何把系统根目录放在 eMMC 上的嵌入式设备
> （NAS、路由器、工控机、车机、IP 摄像头等）。

---

## 1. eMMC 没有 SMART，寿命怎么读

eMMC 没有 ATA SMART。厂商用一个叫 **EXT_CSD** 的只读寄存器块存放寿命信息
（JEDEC JESD84 标准）。Linux 把它导出到 sysfs，所以**不需要装任何工具**：

```bash
cat /sys/block/mmcblk0/device/life_time        # 两个值：TYP_A TYP_B
cat /sys/block/mmcblk0/device/pre_eol_info     # 0x01 正常
cat /sys/block/mmcblk0/device/date             # 芯片生产月份，如 03/2025
cat /sys/block/mmcblk0/device/name             # 芯片型号，如 MMC32G
```

### 字段语义（来自 JEDEC JESD84）

`life_time` 的两个值分别是 `DEVICE_LIFE_TIME_EST_TYP_A`（用户区）和
`DEVICE_LIFE_TIME_EST_TYP_B`（系统/SLC 区）的**已消耗寿命百分比**，每档 10%：

| 值 | 含义 |
|----|------|
| `0x01` | 0% – 10% 已消耗 |
| `0x02` | 10% – 20% 已消耗 |
| `0x03` | 20% – 30% 已消耗 |
| … | … |
| `0x0A` | 90% – 100% 已消耗 |
| `0x0B` | 已超过最大预估寿命 |

`pre_eol_info` 反映的是**预留块（spare blocks）**的消耗情况：

| 值 | 含义 |
|----|------|
| `0x01` | Normal |
| `0x02` | Warning（已消耗 80% 预留块） |
| `0x03` | Urgent |

> **两个字段会不一致，这是正常的。** `life_time` 是 NAND 平均磨损的估算，
> `pre_eol_info` 只看预留块。判断健康度时两个都要看。

### 想看到原始寄存器

如果 sysfs 没导出，用 `mmc-utils`：

```bash
mmc extcsd read /dev/mmcblk0
```

注意：很多 NAS 的 apt 源是空的或只读，这个工具常常装不上 —— sysfs 是更现实的路。

---

## 2. 累计写入量：三个计数器，坑很多

这是最容易出错的部分。**三个计数器的语义完全不同**：

| 计数器 | 路径 | 语义 | 重启后 |
|--------|------|------|--------|
| 块设备已写扇区 | `/sys/block/mmcblk0/stat` 第 7 字段 | 主机视角的写入量 | **归零** |
| ext4 lifetime writes | `dumpe2fs -h /dev/mmcblk0pX` | 文件系统视角，跨重启累计 | 保留 |
| EXT_CSD 寿命百分比 | `life_time` | 芯片内部估算 | 保留 |

```bash
# 块设备：只覆盖本次启动以来的写入
awk '{print $7}' /sys/block/mmcblk0/stat      # 单位：扇区，×512 = 字节

# ext4：跨重启累计，但只统计"经过文件系统"的写入
dumpe2fs -h /dev/mmcblk0p6 | grep "Lifetime writes"
```

### ⚠️ 陷阱 1：ext4 计数器不含所有写入

**绕过文件系统的写入（raw block I/O、某些 FUSE 层、内核页缓存直接刷盘）不会被
ext4 计入。** 实测中曾出现 ext4 计数器 5 分钟纹丝不动、而块设备计数器涨了
116 MB 的情况 —— 因为真正的写入者是内核 `kworker` 写回线程，它刷的是 page cache，
不经过 ext4 的 `lifetime_writes` 累加路径。

### ⚠️ 陷阱 2：ext4 计数器是 u32 千字节

上限约 4.29 PB，超了会回绕。日常量级不会到，但如果看到"负数"或"突然变小"，
先怀疑回绕。

### ⚠️ 陷阱 3：块设备计数器每次重启归零

很多人拿它除以 uptime 得出"日均写入量"，在刚重启的机器上会严重低估。
**正确做法：同时记录 uptime 和首次开机时间（见第 4 节）。**

---

## 3. 写入归因：谁在写盘？

这是整个诊断里最有价值、也最容易做错的部分。

### ❌ 不要用 `/proc/<pid>/io` 的 write_bytes

网上（包括我一开始）常见的做法是采样 `/proc/<pid>/io` 的 `write_bytes` 差值。
**但这个计数器统计的是该进程写给所有块设备的总量，不区分哪块盘。**

踩过的坑：某次分析中两个进程的 `write_bytes` 加起来（195 MB）超过了 eMMC 设备
的总写入量（117 MB）—— 说明它们主要在写机械盘，跟 eMMC 毫无关系。
进程级归因必须按设备过滤。

### ✅ 正确方法：ftrace 块层过滤

内核的 `block_rq_issue` 事件带设备号（`major:minor`）和扇区数：

```bash
T=/sys/kernel/debug/tracing

echo 0 > $T/tracing_on
echo > $T/trace
echo 1 > $T/events/block/block_rq_issue/enable
echo 1 > $T/tracing_on
sleep 120
echo 0 > $T/tracing_on

# 只看 eMMC（179,0 是 mmcblk0 的设备号，用 lsblk / ls -l /dev/mmcblk0 确认）
grep "block_rq_issue" $T/trace | grep "179,0" | \
  awk '{c=$1; sub(/-[0-9]+$/,"",c);
        for(i=1;i<=NF;i++) if($i=="+") {t[c]+=$(i+1); n[c]++}
       }
       END{for(k in t) printf "%-24s req=%-8d MB=%9.2f\n", k, n[k], t[k]*512/1048576}' \
  | sort -k3 -rn
```

### ✅ 区分"应用在写"和"内核写回在写"

**这是关键的一步。** 如果归因结果全是 `kworker/u8:N`，说明真正的写入者是
**内核写回线程**，而不是某个应用进程 —— 因为应用只是把数据写进了 page cache，
真正刷盘的是内核。

这时需要两层 trace 配合：

```bash
# 第一层：谁在发起 I/O（块层）
echo 1 > $T/events/block/block_rq_issue/enable

# 第二层：哪个文件被标脏了（写回层）
echo 1 > $T/events/writeback/writeback_start/enable
# 该事件带 sb_dev / nr_pages / reason / cgroup_ino

# 第三层（可选）：进程在执行什么系统调用
echo 1 > $T/events/syscalls/sys_enter_openat/enable
```

典型场景：`unzip` 进程只露头 2 秒（它很快），但紧接着的 `kworker` 在几十秒后
才把 40 MB 刷到盘上。**只看 unzip 的 PID 会得出"它没写多少"的错误结论。**

### ✅ 确认"写出来的东西有没有人用"

如果怀疑某个目录是死代码（写了但运行时根本不读），可以用 openat trace 验证：

```bash
echo 1 > $T/events/syscalls/sys_enter_openat/enable
sleep 300
grep sys_enter_openat $T/trace | grep -oE '"/path/to/suspect/[^"]*"' | sort | uniq -c
```

**零次打开 = 纯浪费。** 这个结论往往是整篇报告最有说服力的证据。

### ⚠️ 陷阱 4：trace 缓冲区会溢出

`entries-written` 大于 `entries-in-buffer` 就说明丢了事件，归因会漏掉大流量写入者。
解决办法：

- 只 enable 一个事件（别同时开一堆）
- 调大 buffer：`echo 4000000 > $T/buffer_size_kb`
- 缩短采样窗口

---

## 4. 设备年龄：别被文件系统时间戳骗了

厂商镜像里的文件 mtime 可能是**出厂时**的时间，不是你买回来之后的时间。
判断"这台设备到底运行了多久"，要找独立证据源：

```bash
# 1) systemd 在首次启动时创建 /etc/machine-id（只读）
stat -c '%y' /etc/machine-id

# 2) wtmp 第一条记录
last -F | tail -1

# 3) 厂商可能自己写一个首次开机标记
#    (本例是 /<vendor>/system/first_boot，内容是 epoch 时间戳)

# 4) 硬盘 SMART 通电时长（交叉验证）
smartctl -A /dev/sda | grep -E 'Power_On_Hours|Start_Stop_Count'
```

> **磁盘通电时长是最可靠的交叉验证。** 注意区分：随机盘通电 3000 小时 ≠
> 你这台机器运行了 3000 小时 —— 用户后加的旧盘会让这个数字偏大。

### 关于 ext4 里的历史错误

`dmesg` 里可能反复出现：

```
EXT4-fs (mmcblk0p6): error count since last fsck: 1
EXT4-fs (mmcblk0p6): initial error at time 1745201872: ...
```

**每次开机都出现、时间戳却不变、计数恒为 1** —— 这说明错误是**镜像出厂时**
在厂商的母机上产生的，被烤进了 superblock。不是你的设备在报错。

判断依据：把错误时间戳和设备首次开机时间对比。**错误时间早于首次开机 = 出厂遗留。**

---

## 5. 快速检查清单

```bash
# 寿命
cat /sys/block/mmcblk0/device/life_time
cat /sys/block/mmcblk0/device/pre_eol_info

# 块级写入速率（实时）
sw0=$(awk '{print $7}' /sys/block/mmcblk0/stat); sleep 60
sw1=$(awk '{print $7}' /sys/block/mmcblk0/stat)
awk -v a=$sw0 -v b=$sw1 'BEGIN{printf "%.2f MB/min => %.1f GB/day\n",(b-a)*512/60/1048576,(b-a)*512/60/1048576*1440/1024}'

# 分区级分布（哪些分区在吃盘）
for p in /sys/block/mmcblk0/mmcblk0p*; do
  [ -f "$p/stat" ] && printf "%-16s %.1f GB\n" "$(basename $p)" "$(awk '{print $7}' $p/stat | awk '{print $1*512/1073741824}')"
done

# eMMC 硬件错误（排除模块列表误报）
dmesg | grep -i mmc | grep -viE 'EXT4-fs|intel_hid|pmt_class|int3400' \
      | grep -icE 'error|timeout|reset|crc|uncorrect|fail'

# 单秒突发写入（看是不是周期性任务）
while :; do echo "$(date +%s) $(awk '{print $7}' /sys/block/mmcblk0/stat)"; sleep 1; done \
  | awk '{d=($2-p)*512; if(d>5*1024*1024) printf "%d  %.1f MB\n",$1,d/1048576; p=$2}'
```

---

## 参考

- JEDEC JESD84（eMMC 标准），`DEVICE_LIFE_TIME_EST_TYP_A/B`、`PRE_EOL_INFO` 定义
- Linux `mmc` 子系统文档：`Documentation/mmc/`
- `mmc-utils`：`mmc extcsd read /dev/mmcblk0`
- ftrace：`/sys/kernel/debug/tracing/`，事件在 `events/block/`、`events/writeback/`、`events/syscalls/`
