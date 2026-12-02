# 案例：某 NAS 厂商 the vendor OS 的两个缺陷

> **脱敏说明**：本文所有设备标识、序列号、IP、账号、目录名均已替换。
> 涉及的厂商内部路径保留为占位符，便于理解结构，但不含任何原文代码。
> 完整 diff 见 `patches/` 目录。

**环境**：4 盘位 x86 NAS，Intel N95，32 GB eMMC（MMC32G，2025-03 产），
the vendor OS（厂商闭源 Linux 发行版），内核 6.8.1。

**核心结论**：两个现象**不同源**，但都指向同一个设计习惯 —— 用内部标识符而非
用户可见名称来驱动行为。

---

## Bug #1：每 2 分钟往 eMMC 写 52 MB，年浪费 13 TB

### 现象

- eMMC `life_time` 显示已消耗 **10–20%**
- 设备购入约 11 个月
- 按设备计数器估算，日均写入约 **40 GB**
- 但这台 NAS 几乎不做存储业务，日志量很小 —— **写入量与业务量严重不匹配**

### 排查过程

**第 1 步：确认写入是真的在 eMMC 上**

```bash
awk '{print $7}' /sys/block/mmcblk0/stat     # 扇区数，×512 = 字节
# 30.5 天累计 1219 GB → 40 GB/day
```

**第 2 步：确认不是硬件问题**

```bash
dmesg | grep -i mmc | grep -viE 'EXT4-fs' | grep -icE 'error|timeout|reset|crc'
# → 0
cat /sys/block/mmcblk0/device/pre_eol_info
# → 0x01 (Normal)
```

**第 3 步：按分区拆分**

```
mmcblk0p5  (根文件系统 overlay)      3.2 GB
mmcblk0p6  (应用/系统分区)        1192.4 GB   ← 97.7%
mmcblk0p7  (日志分区)              25.4 GB
```

**第 4 步：ftrace 归因**（见 `emmc-lifetime-and-write-attribution.md`）

块层 trace 显示写入请求集中在 `kworker` 写回线程上，**不是**某个应用进程。
这意味着真正的写入者藏在 page cache 后面。

于是叠加 `writeback_start` 和 `sys_enter_openat` 两层：

```
→ unzip 进程被实时抓到：
  unzip -oq /opt/vendor/samba/sbin/build_samba_4.21.2_0b4d4161_noble.zip
→ 目标目录在 eMMC 的 p6 分区上
```

**第 5 步：确认这个解压产物根本没人用**

```bash
# 运行中的 smbd 实际来自哪
readlink -f /proc/$(pgrep -x smbd)/exe
# → /usr/local/samba4.21.2/sbin/smbd      （在 p5，overlay，不是 p6）

# 300 秒 openat trace
grep sys_enter_openat $T/trace | grep -c 'sbin/samba4.21.2'
# → 0        运行时从不读 p6 上那个 staging 目录
```

**结论**：每 2 分钟把 15 MB 的 zip 解压成 52 MB 写进 eMMC，**而运行中的服务
用的是另一份拷贝 —— 纯浪费。**

### 根因

两层耦合：

**（1）健康检查器被掏空**

```bash
# /opt/vendor/shell/check_smbd.sh
#!/bin/bash
exit 0        # ← 什么都不检查
```

同类文件 `check_extdev.sh` / `check_guester.sh` / `check_tm.sh` 全是 `exit 0`。

**（2）轻量重载与重量重装被捆在一起**

厂商的 `realstart.sh` 里两行性质完全不同的动作：

```bash
reload                       # 第 85 行：smbcontrol reload-config —— 便宜，不断连接
bash install.sh unzip        # 第 102 行：解压 52 MB —— 昂贵，且无意义
```

第 102 行是**无条件执行**的，没有任何"已完成就跳过"的判断。

**（3）调度器每 2 分钟触发一次**

厂商的守护脚本每分钟跑一次，分两组轮换：奇数分钟一组（samba、webdav、nfs、
sftp、minidlna 等 21 项），偶数分钟另一组（51 项）。samba 组里那个空壳健康
检查器没能拦住任何东西，于是 samba 每 2 分钟无条件重跑一遍 `realstart.sh`。

> **病灶在 `realstart.sh`，调度器只是触发器。**

### 修复

给解压加幂等守卫（staging 目录已存在就不重复解压）：

```diff
 if [ "$1" == "unzip" ]; then
     cd ${base_dir}/sbin
-    unzip -oq ${new_smb_zip}
+    # Idempotence guard: the staging tree is only a build artifact; the running
+    # service uses /usr/local/samba4*. Re-extracting it on every health-check
+    # cycle rewrites ~52 MB to the system eMMC for no functional gain.
+    # The real update path (install.sh without args) deletes this directory
+    # itself, so it still gets rebuilt when actually needed.
+    if [ ! -d "samba${new_smb_version}" ]; then
+        unzip -oq ${new_smb_zip}
+    fi
     exit 0
 fi
```

**为什么这样安全**：

- 真正的更新路径（`install.sh` 不带参数）会自己 `rm -rf` 掉 staging 目录再重建，
  所以需要时仍会正常解压
- 运行时根本不读 staging 目录，跳过解压不影响任何功能
- 只改一个 `if`，不触碰进程、不重启服务、不影响现有 SMB 连接

### 验证

```
改前：40.0 GB/day
改后：1.65 GB/day          （-96%）

unzip 进程：60 秒采样内出现 0 次
staging 树 ctime：停在补丁生效时刻，不再前进
SMB 读写：实测正常，现有连接未断
```

年写入量从 **14.3 TB 降到 0.6 TB**。

---

## Bug #2：磁盘共享改名后，Windows 盘符映射失效

### 现象

某台 Windows 机器开机后，映射到 NAS 的 X 盘显示脱网。
Web 管理界面可访问，机械盘上的其他共享也正常，只有这一个共享掉了。

### 排查

**NAS 侧一切正常**

```bash
# 服务进程从未重启
ps -eo pid,lstart,etime,comm | grep smbd
# → pid 10913, 启动于 30 天前，全程未重启

# 共享目录实际存在且可读
smbclient //127.0.0.1/<team-media> -U '<user>' -m SMB3 -c ls
# → 正常列出
```

**客户端侧 TCP 445 拒绝连接**

```
NAS → <client-a>:445   → Connection refused
NAS → <client-a>:5055  → ESTABLISHED   （Web 界面正常）
```

**所以是客户端的 SMB 服务挂了，不是 NAS 侧问题**，也不是网络问题。

### 真正的根因

在 `smbd_audit` 日志里找到了决定性证据：

```
Dec  2 00:02:47  <client-a>  connect  ok  <cam-hall>
Dec  2 00:03:06  <client-b>  connect  ok  sata500g-XXXXXXXXXX
```

**`sata500g` 这个共享名当天凌晨才出现。** 追查下去发现厂商的共享生成器逻辑：

```
共享列表 = 扫描融合层(fuse)目录名 + 追加 include 行
融合层挂载点：/tmp/<fuse-pool>/  →  其下有 sata11、sata12 两个子目录
```

（融合层本身是个合并视图：多个存储池的 `udata/real/` 目录被合并挂载到同一个
FUSE 挂载点下，每个池各占一个以池键命名的子目录。共享生成器就是遍历这个
挂载点，把每个子目录名当作一个池来生成共享。）

而厂商自己的**用户偏好表**里存的是另一套名字：

```json
{"pn":[{"k":"sata12","n":"500GB"},{"k":"sata13","n":"160GB"}]}
```

即：内部池键 `sata12`，用户可见名 `500GB`。

**共享名用的是内部池键，不是用户看到的名字。** 两套命名体系完全脱节。

当天凌晨 00:00 厂商重启了存储池相关服务，00:01 重建了 SMB 配置，
内部池键 `sata13`（一块早已拔掉的 160 GB 盘）被剔除 —— Windows 上指向
`sata13-XXXXXXXXXX` 的映射就此失效。

> **这是两个不同的缺陷，只是都源于"内部标识符驱动一切"这个习惯：**
> - Bug #1：内部流程（解压 staging 树）没有被幂等保护
> - Bug #2：对外暴露的名称用了内部标识符，与用户可见名称脱节

### 修复

在共享生成流程之后追加一步：**按用户设置的容量标签额外发布一个别名共享**。

```bash
add_size_alias_shares() {
    # 从用户偏好表读取池标签
    labels=$(sqlite3 /opt/vendor/db/user.db \
        "select <pref_col> from user where username='${un_tmp}';" 2>/dev/null)
    ...
    # "500GB" -> "sata500g"
    alias="sata$(printf '%s' "${n}" | tr '[:upper:]' '[:lower:]' | sed 's/b$//')"
    ...
    # 池键 -> 挂载点，按位置对齐两个注册表文件
    ln=$(printf '%s\n' "${pool_list}" | grep -n "^${k}$" | head -1 | cut -d: -f1)
    idx=$(printf '%s\n' "${mnt_list}" | sed -n "${ln}p")
    ...
    # 生成别名共享配置文件，指向该池的数据目录
    # 并把 include 行追加到暂存的列表（幂等）
}
```

调用点必须放在**生成器重写暂存列表之后**：

```bash
    ${sbin_smb} -c "${base_dir}/cfg.json" -n true -u "${un_tmp}" -q "${qcName}"

+   # local patch: publish size-based alias shares (e.g. sata500g) after the
+   # generator rewrote the staged include list.
+   add_size_alias_shares "${un_tmp}" "${qcName}"

    local cfg_user="${confpath}/smb.conf.${qcName}"
```

> **踩过的坑**：一开始把调用放在生成器之前，结果 `smb -n true` 重写暂存列表时
> 把追加的 include 行冲掉了 —— 共享配置文件生成了，但没进 include 列表，
> 表现为 `NT_STATUS_BAD_NETWORK_NAME`。必须放在之后。

### 验证

```
删除别名配置文件 → 等待一个调度周期 → 自动重建        ✓
别名进入活跃 include 列表                            ✓
smbclient 读写测试 → 文件确实落在目标存储池           ✓
原有共享（sata11 / sata12 / 4 个外接盘）无回归          ✓
```

---

## 两个缺陷的关系

**不同源，但同源的思想根源。**

| | Bug #1 | Bug #2 |
|---|---|---|
| 直接原因 | 解压无幂等保护 | 共享名依赖内部池键 |
| 深层原因 | 轻量重载与重量重装耦合 | 内部标识符与用户可见名脱节 |
| 触发者 | 守护脚本 2 分钟周期 | 存储池服务重启 |
| 是否相关 | ❌ 修复 #1 不会影响 #2 | ❌ 修复 #2 不会影响 #1 |

**时间线证据**：X 盘掉线发生在当天 00:00–00:01，而对 Bug #1 的任何修改
是在 15:48 之后；且 samba 主进程在掉线前后始终是同一个 PID（未重启）。
反过来，`sata13` 在**全部 6 个 syslog 轮转**里的连接记录是 0 次 ——
说明那个共享从来就不是个能正常工作的共享。

**共同的病根**：厂商系统大量使用不可变的内部标识符驱动行为，
而没有为"用户可见名称"和"内部标识符"之间提供稳定的映射层。

---

## 上游能否修复

**不能靠改本地文件持久化。** 厂商的服务包带 md5 清单
（`filehash.<pkg>.upgrade.json`），OTA 升级会校验并覆盖：

```json
{"service_md5":{"install.sh":"c22540d5...","env.v3.sh":"84548f22..."}}
```

所以任何本地 patch 都是**一次性的**，每次升级后需要重新应用。

本仓库的 patch 附带说明文件记录了厂商原始 md5，方便升级后快速判断是否被覆盖。
