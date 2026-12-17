# luci-app-device-key

[![release](https://img.shields.io/github/v/release/yimgruui/luci-app-device-key?label=release)](https://github.com/yimgruui/luci-app-device-key/releases)
[![license](https://img.shields.io/github/license/yimgruui/luci-app-device-key)](https://github.com/yimgruui/luci-app-device-key/blob/main/LICENSE)

给每台路由器一把**自己的** SSH 密钥：密钥对在设备上生成，私钥只在 LuCI 页面显示一次，
设备长期只保留公钥。不再把同一把私钥复制到所有机器，也不用把私钥提前塞进固件。

```
生成（设备本地） → 私钥暂存 tmpfs → 页面领取一次 → 私钥从设备删除
                              └→ 公钥写入 /etc/dropbear/authorized_keys
```

## 特性

- 密钥对由设备上的 `ssh-keygen` 生成，私钥不经过构建机、不写闪存；
- 私钥只存在 `/tmp/device-key`（tmpfs），领取后立即删除，之后无法再次导出；
- LuCI 页面上的生成 / 领取 / 吊销 / 保存公钥都要重新输入 root 密码（CLI 供 root shell 使用，不再二次确认）；
- 只清理 `authorized_keys` 中带 `device-key@` 注释的行，手动粘贴的公钥不受影响；
- 状态可见：`fresh` / `pending` / `claimed` / `active`；
- SSH 端口按 dropbear 的 UCI 配置显示，不写死 22；
- 中英文界面，跟随 LuCI 语言。

## 状态

| 状态 | 含义 |
|---|---|
| `fresh` | 还没有本机生成的密钥 |
| `pending` | 已生成，私钥还在 tmpfs，等待领取 |
| `claimed` | 私钥已领取并从设备删除；设备保留公钥和元数据 |
| `active` | 元数据丢了，但 `authorized_keys` 里仍有 `device-key@` 行，密钥仍可用 |

```
fresh ──生成──▶ pending ──领取──▶ claimed
  ▲                │                  │
  └──── 吊销 ◀─────┴──────────────────┘
```

`pending` 期间重启或掉电，tmpfs 被清空，私钥就丢了，只能重新生成（会替换上一把）。

## 兼容性

| 项 | 要求 |
|---|---|
| 系统 | OpenWrt / ImmortalWrt 24.10（ipk）与 25.12（apk）；更老版本未测试 |
| SSH | dropbear（读 `/etc/dropbear/authorized_keys`） |
| 依赖 | `luci-compat`、`dropbear`、`openssh-keygen`、`openssl-util` |
| 架构 | `all` |

## 安装

```sh
# OpenWrt 24.10 / opkg
opkg install luci-app-device-key_*.ipk luci-i18n-device-key-zh-cn_*.ipk

# OpenWrt 25.12 / apk
apk add --allow-untrusted luci-app-device-key-*.apk luci-i18n-device-key-zh-cn-*.apk
```

装好后刷新 LuCI，菜单在 **系统 → 管理权 → 设备 SSH 密钥**。

## 使用

### 0. 先设置 root 密码

所有写操作都会校验 root 密码。**空 root 密码不会放行**，请先设置强密码再使用本插件。
密码校验支持 shadow 中的 `$1$`、`$5$`、`$6$` 格式（SHA-256/512 rounds 参数也支持）；系统使用其他哈希格式时，写操作会拒绝，避免误把校验失败当成认证成功。

### 1. 生成

点「生成新密钥对」，输入 root 密码。设备本地执行：

```sh
ssh-keygen -t ed25519 -N '' -C "device-key@<hostname>"
```

- 会替换本机上一把由本插件生成的密钥；
- 旧的 `device-key@` 行会从 `authorized_keys` 删除，**手动添加的公钥保留**；
- 新公钥立即写入 `authorized_keys`，私钥留在 `/tmp/device-key`。

### 2. 领取

点「显示一次私钥」，再输一次 root 密码。页面显示私钥和登录命令，同时设备上的私钥被删除。

保存到本地：

```sh
# 把页面内容保存为 id_ed25519，然后
chmod 600 id_ed25519

# 端口以页面显示为准（固件可能不是 22）
ssh -i id_ed25519 -p <port> root@<router-ip>
```

**只显示这一次**。关掉页面或刷新后无法再次导出；丢了只能重新生成。

### 3. 验证后再关密码登录

先用新私钥成功登录一次，再关闭 dropbear 密码登录：

```sh
uci set dropbear.@dropbear[0].PasswordAuth='off'
uci set dropbear.@dropbear[0].RootPasswordAuth='off'
uci commit dropbear
/etc/init.d/dropbear restart
```

顺序很重要：先确认密钥能登录，再关密码，避免把自己锁在门外。

### 4. 吊销

点「吊销本机密钥」并输入 root 密码：

- 删除本插件写入的所有 `device-key@` 行；
- 删除 `/etc/device-key` 与 tmpfs 里的残留；
- 手动粘贴的其他公钥不动。

如果这是你唯一的登录方式，先加一把备用公钥或确认密码登录可用，再吊销。

### 5. 管理公钥列表

页面可以查看并编辑完整的 `authorized_keys`。注意：

> 「保存公钥」会用文本框内容**整体覆盖** `authorized_keys`。
> 如果要保留手动维护的其他公钥，保存前确认它们仍在文本框里。

## 安全模型

| 项 | 做法 |
|---|---|
| 私钥存储 | 只写 `/tmp/device-key`（tmpfs），领取即删，不写闪存 |
| 私钥传输 | 只在 LuCI 响应里出现一次；helper 不写日志、不调用外部服务 |
| 操作确认 | 生成/领取/吊销/保存公钥都重新校验 root 密码 |
| 密码处理 | 使用排他创建的 0600 临时文件，helper 读完立即删除；密码不进入命令行 |
| 公钥隔离 | 只删除带 `device-key@` 注释的行，手动公钥保留 |
| 文件更新 | 临时文件校验成功后原子替换 `authorized_keys`，避免写入中断造成半文件 |
| 登录端口 | 读 dropbear 的 `Port`，默认 22，不硬编码 |

边界：

- 能拿到 root 的人可以在 `pending` 阶段直接读走私钥；这个插件防的是「私钥被复制、被预置、被长期留在设备上」，不是防已经失陷的 root；
- 页面通过 HTTPS 访问更安全；如果 LuCI 还是 HTTP，密码和私钥会以明文经过网络；
- 浏览器、终端历史、剪贴板都可能留下私钥，领取后注意清理；
- `authorized_keys` 是 dropbear 的全局文件，本插件不区分用户（dropbear 只有 root）。

## 与固件的关系

- 固件可以**不预置任何公钥**，首次开机用密码登录，再现场生成；
- 固件若把 dropbear 端口改成 2222，页面会自动显示 2222；
- 保留配置升级时，`/etc/dropbear/authorized_keys` 与 `/etc/device-key` 是否保留取决于
  `/etc/sysupgrade.conf`；本插件自己不写保留清单；
- 只保留 `authorized_keys`、丢了 `/etc/device-key` 时，状态显示 `active`，密钥仍能登录。

## 命令行

```sh
device-key gen            # 生成新密钥对（替换上一把）
device-key status         # KEY=VALUE 状态
device-key claim          # 打印私钥并从设备删除
device-key revoke         # 删除本机公钥与元数据
device-key getkeys        # 查看 authorized_keys
device-key setkeys        # 从 stdin 覆盖 authorized_keys
device-key checkpw <file> # 校验 root 密码（内部使用）
device-key fingerprint    # 本机公钥指纹
```

## 文件

```
/etc/device-key/pub                 本机公钥
/etc/device-key/meta                创建时间、指纹
/tmp/device-key/id_ed25519          待领取私钥（tmpfs，重启即失）
/etc/dropbear/authorized_keys       dropbear 公钥列表
```

## 故障排查

| 现象 | 处理 |
|---|---|
| 页面提示密码错误 | 输的是 **root 登录密码**，不是 LuCI 会话；确认 root 密码已设置 |
| 密码正确但仍提示错误 | 检查 `/etc/shadow` 是否使用 `$1$`、`$5$` 或 `$6$` 哈希；其他格式当前不支持 |
| 生成失败 | 确认 `openssh-keygen` 已安装、`/tmp` 可写、磁盘没满 |
| 领取提示 `no pending key` | 私钥已领取或设备重启过；重新生成 |
| 新私钥登录被拒 | 确认 `authorized_keys` 含新公钥、权限 600、dropbear 已 reload、端口正确 |
| 状态是 `active` | `/etc/device-key` 丢了但公钥还在，密钥仍可用；重新生成可恢复元数据 |
| 吊销后还能登录 | 还有手动公钥或密码登录；检查 `authorized_keys` 与 dropbear 配置 |
| 保存公钥后其他 key 没了 | 保存是整体覆盖；从备份恢复，或只保留需要的行 |
| 关密码后进不去 | 用另一把可用密钥/串口；或进 recovery 重新开启密码登录 |

## 限制

- 只支持 dropbear，不管理 OpenSSH 的 `authorized_keys`；
- 只管理 root 的密钥；
- 不导入外部私钥（设计如此：私钥应在设备上生成）；
- 不提供密钥过期、轮换提醒；
- 私钥领取是一次性的，没有二次下载。

## 构建

```sh
# 在 OpenWrt SDK 根目录
ln -s /path/to/luci-app-device-key package/luci-app-device-key
make package/luci-app-device-key/compile V=s
```

或推 `v*` tag，由 GitHub Actions 同时构建 ipk（24.10.8）与 apk（25.12.6）。

## 测试

在 Linux 主机上运行 helper 回归测试（需要 POSIX shell、`openssl passwd` 和常见基础命令）：

```sh
sh tests/test-device-key.sh
```

测试使用临时目录替换设备路径，不会读写主机的 `/etc/shadow`、`/etc/dropbear` 或 `/tmp/device-key`。

## 许可

MIT
