# Patches

> **状态（2026-12-05）**：厂商服务包 `V3.0.2026111201` 已**官方修复**补丁 1
> 针对的问题（unzip 分支自带 cksum + 标记文件幂等检查），补丁 2 的插入点也
> 随共享生成逻辑挪进二进制而消失。**以下内容仅适用于旧版 `V3.0.2026082601`**，
> 保留作历史参考；新版设备上请勿再应用。

两个补丁都针对厂商 SMB 服务包（版本 `V3.0.2026082601`），
**属于本地修改 —— OTA 升级会覆盖它们**。

## ⚠️ 先读这一段

厂商的服务包带 md5 清单（`filehash.<pkg>.upgrade.json`），升级时会校验并
恢复官方版本。**每次系统升级后，请重新检查并重新应用补丁。**

厂商原始 md5（用于判断是否已被覆盖）：

| 文件 | 厂商 md5 |
|------|----------|
| `install.sh` | `c22540d5a02d1b0c07d0fef094113a2d` |
| `env.v3.sh`  | `84548f225d672890f505dc5ef889ee34` |

```bash
# 检查是否已被升级覆盖
md5sum /opt/vendor/smb/install.sh /opt/vendor/smb/env.v3.sh
```

> **路径说明**：本目录中的 `/opt/vendor/...`、`/tmp/vendor-...` 等均为**脱敏
> 后的占位符**。请替换成你设备上的实际路径后再应用。

---

## 补丁 1：staging 树解压幂等化

**形式**：标准 unified diff，直接 `patch -p1` 即可。

```bash
cd /opt/vendor/smb

# 1. 备份（必做）
cp -p install.sh install.sh.bak-$(date +%Y%m%d-%H%M%S)

# 2. 试打 + 正式打
patch -p1 --dry-run < /path/to/0001-samba-staging-tree-idempotence.patch
patch -p1          < /path/to/0001-samba-staging-tree-idempotence.patch

# 3. 语法检查
bash -n install.sh && echo "install.sh OK"
```

**安全性**：不改进程、不重启服务、不影响现有 SMB 连接。

---

## 补丁 2：按容量发布别名共享

**形式**：自包含 helper 脚本 + 明确的插入点说明（不是 context diff）——
因为厂商内部变量名在不同版本间会变，写死路径的 diff 反而容易误应用。

### 应用步骤

```bash
# STEP 1: 创建 helper（补丁文件里有完整的 heredoc，直接提取）
sed -n '/^cat > \/usr\/local\/sbin\/smb-size-alias.sh <<.HELPER.$/,/^HELPER$/p' \
    /path/to/0002-samba-size-based-share-alias.patch | sed '1d;$d' \
    > /usr/local/sbin/smb-size-alias.sh
chmod +x /usr/local/sbin/smb-size-alias.sh
bash -n /usr/local/sbin/smb-size-alias.sh && echo "helper OK"

# STEP 2: 找到生成器调用点并插入两行
grep -n 'cfg.json" -n true' env.v3.sh
# 在该行之后插入：
#     . /usr/local/sbin/smb-size-alias.sh
#     add_size_alias_shares "${un_tmp}" "${qcName}"

# STEP 3: 配置路径（补丁文件 STEP 3 段有说明）
```

### ⚠️ 最关键的一点

插入位置**必须在生成器调用之后**：

```bash
    ${sbin_smb} -c "${base_dir}/cfg.json" -n true -u "${un_tmp}" -q "${qcName}"

    # ↓↓↓ 这里插入 ↓↓↓
    . /usr/local/sbin/smb-size-alias.sh
    add_size_alias_shares "${un_tmp}" "${qcName}"
```

生成器会**重写**暂存的 include 列表。放在它前面调用，追加的 include 行会被
冲掉 —— 表现为共享配置文件生成了但没被包含，客户端报
`NT_STATUS_BAD_NETWORK_NAME`。这个坑我踩过一次。

---

## 回滚

```bash
cd /opt/vendor/smb
cp -p install.sh.bak-<timestamp> install.sh
cp -p env.v3.sh.bak-<timestamp>  env.v3.sh
rm -f /usr/local/sbin/smb-size-alias.sh
```

---

## 验证

### 补丁 1（eMMC 写入）

```bash
# 写速率应从 ~40 GB/day 降到 ~1.6 GB/day
sw0=$(awk '{print $7}' /sys/block/mmcblk0/stat); sleep 120
sw1=$(awk '{print $7}' /sys/block/mmcblk0/stat)
awk -v a=$sw0 -v b=$sw1 'BEGIN{printf "%.2f GB/day\n",(b-a)*512/120/1048576*86400/1024}'

# 确认解压不再反复执行
pgrep -x unzip && echo "unzip still running" || echo "no unzip (good)"

# staging 树的 ctime 应不再前进
stat -c '%z' /opt/vendor/smb/sbin/samba<ver>/bin/<somefile>
```

### 补丁 2（共享别名）

```bash
# 别名共享文件应自动生成并进入 include 列表
grep -E 'sata[0-9]+g-' /opt/vendor/smb/smb.conf.d/smb.conf.<user>

# 实际连通性
smbclient //127.0.0.1/sata500g-XXXXXXXXXX -U '<user>' -m SMB3 -c ls
```

---

## 两个补丁的独立性

- 补丁 1 只影响 eMMC 写入速率，**不改变任何共享行为**
- 补丁 2 只增加一个额外的共享，**不改变存储池注册表、不动用户数据**
- 两者可以独立应用或回滚
