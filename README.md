# aTrust-of-CSU

中南大学 VPN（aTrust）在 Linux 上的三件事：

| 组件 | 作用 |
|---|---|
| `atrust-route-guard.sh` | 连上之后，把主机路由持续指向隧道设备（utun 名字/地址每次会话都会变） |
| `atrust-relogin.sh` | 掉线后自动重登（服务端 30 分钟 noOperation 超时会 `allLoggedOut`） |
| `atrust-keepalive.sh` | 在线时定期刷新门户会话，尽量不触发上面那次超时 |

本仓库不含客户端安装器，也不含 aTrust 二进制、SDK、许可证或凭据。客户端请走学校门户
<https://vpn.csu.edu.cn> 的官方分发。

## 目录

```text
atrust-route-guard.sh            路由保活（常驻）
atrust-route-guard.service       路由保活的 systemd 单元
atrust-tunnel-routes.conf.example 目标清单示例

atrust-relogin.sh                掉线自动重登（一次性）
atrust-login.mjs                 无头 Chrome 走门户登录页 + 打码
atrust-relogin.service/.timer    重登的用户级单元与定时器

atrust-keepalive.sh              门户会话保活（一次性）
atrust-keepalive.service/.timer  保活的用户级单元与定时器

tests/                           纯 bash 测试，外部命令全部 shim
```

---

## 路由保活：atrust-route-guard.sh

### 解决什么问题

CSU 的部分内网地址必须经 aTrust 隧道设备才能到达。但那个 utun 设备：

- 只在 aTrust 持有会话时存在，登出/重连即销毁；
- 重启后名字不固定（今天是 `utun7`，明天可能是 `utun3`）；
- 隧道地址每次会话重新分配（`100.64.0.0/10` 之类，且每次不同）。

所以开机跑一次 `ip route add` 必然失效。路由必须在每一轮重新发现设备名和源地址后重建，
这就是 `atrust-route-guard.sh` 的职责。

### 安装

```bash
sudo install -m 0755 atrust-route-guard.sh /usr/local/sbin/atrust-route-guard
sudo install -m 0644 atrust-route-guard.service /etc/systemd/system/
sudo install -d /etc/atrust-vpn
sudo install -m 0644 atrust-tunnel-routes.conf.example /etc/atrust-vpn/tunnel-routes.conf
sudo systemctl daemon-reload
sudo systemctl enable --now atrust-route-guard
```

`/etc/atrust-vpn/tunnel-routes.conf` 一行一个目标地址，`#` 开头为注释：

```text
# 一行一个目标地址；下面是 TEST-NET 占位值，换成你自己的内网地址
192.0.2.10
192.0.2.11
```

改完清单无需重启：脚本下一轮（默认 5 秒）重新读取。改了脚本或单元才需要
`systemctl restart atrust-route-guard`。

### 用法

```bash
atrust-route-guard.sh           # 常驻，每 5 秒同步一次
atrust-route-guard.sh --once    # 只跑一轮（调试，或给 oneshot 单元用）
```

退出码：`0` 正常；`1` 清单缺失；`2` 用法错误。

### 环境变量

| 变量 | 默认值 | 说明 |
|---|---|---|
| `ATRUST_ROUTE_GUARD_DEVS` | `utun*` | 设备匹配模式，取 `*` 之前的部分作为前缀 |
| `ATRUST_ROUTE_GUARD_DESTS` | `/etc/atrust-vpn/tunnel-routes.conf` | 目标清单 |
| `ATRUST_ROUTE_GUARD_INTERVAL` | `5` | 轮询秒数 |
| `ATRUST_ROUTE_GUARD_NET_DIR` | `/sys/class/net` | 网卡目录 |
| `IP_CMD` | `ip` | ip 命令路径 |

### 行为约定

- **单主设备**：只用第一块有 IPv4 的匹配设备，避免多设备时互相覆盖。
- **幂等**：目标已经在正确设备上就跳过，不重复写路由表。
- **失败不中断**：单条 `ip route replace` 失败记录 `FAILED` 后继续下一条；清单缺失记
  `missing` 并让该轮返回 1。
- **安静待机**：没有匹配设备或设备无地址时什么都不做，退出 0。
- **最小权限**：服务的 `AmbientCapabilities` / `CapabilityBoundingSet` 只有
  `CAP_NET_ADMIN`，`NoNewPrivileges=yes`。

### 验证

```bash
bash tests/test-atrust-route-guard.sh            # 15 个场景
SHUFFLE=1 bash tests/test-atrust-route-guard.sh  # 洗牌顺序
```

测试里的 `ip` 是 PATH 上的 shim，网卡目录指向临时沙箱，**不会对真实系统添加任何路由**。

---

## 掉线自动重登：atrust-relogin.sh

### 为什么需要

服务端的 `accountSecurity.timeoutLogout.noOperation.timeout=30` 挂在门户（browser）
会话上：门户会话空闲 30 分钟就到期，紧接着 `allLoggedOut=true` 把客户端会话一起踢掉。
aTrust 客户端本身不保存密码，掉线后只能重新走一次门户登录。

### 做法

用无头 Chrome 打开门户登录页（`#/login`），填账号密码；页面自己完成密码 RSA 加密、
`/passport/v1/auth/psw`、取 `sidTicket`，再调本地 agent 的 `/v1/service/start` 拉起隧道。
不逆向后端协议，服务端改版后跟着页面走。

服务端风控要求点选验证码时（响应 `graphCheckCodeEnable:1`），把弹窗里的图片交给
[图鉴](https://www.ttshitu.com/)打码接口（`typeid=20`，点选 3 坐标），按返回坐标在图片上
依次点击，登录页自己重新提交。答错后组件会换一张图，脚本会等新图加载完成再识别，
不会拿旧图坐标点新图。

### 凭据

```bash
install -d -m 700 ~/.config/atrust-relogin
printf '%s\n' '你的学号' > ~/.config/atrust-relogin/username
bash -c 'read -rs -p "aTrust 密码: " pw && printf "%s" "$pw" > ~/.config/atrust-relogin/password'
unset pw
chmod 600 ~/.config/atrust-relogin/{username,password}
```

图形验证码用第三方打码，需要先注册并充值 [ttshitu.com](https://www.ttshitu.com/)
（点选类型通常几厘/次），再写凭据（第 1 行账号，第 2 行密码）：

```bash
printf '%s\n' '图鉴账号' > ~/.config/atrust-relogin/ttshitu
bash -c 'read -rs -p "图鉴密码: " tt && printf "%s\n" "$tt" >> ~/.config/atrust-relogin/ttshitu'
unset tt
chmod 600 ~/.config/atrust-relogin/ttshitu
```

### 用法

```bash
./atrust-relogin.sh --check     # 0=online，1=掉线/未知，3=agent 不可达
./atrust-relogin.sh --dry-run   # 只检查凭据与端口，不登录
./atrust-relogin.sh             # 掉线则重登
./atrust-relogin.sh --force     # 清掉失败退避后手动重试
```

### 防锁号

- 连续 **密码被拒** 上限 `ATRUST_RELOGIN_MAX_FAILS`（默认 3）。
- 每次失败后退避 `ATRUST_RELOGIN_COOLDOWN`（默认 1800 秒）。
- 打码失败/验证码未解出只退避，**不计入密码失败**，不会把账号打到锁定。
- 达到上限即停手，修好凭据后 `--force`。

### 安装为用户级服务

克隆到 `~/aTrust-of-CSU`（单元里写的是 `%h/aTrust-of-CSU`；换路径就同步改单元的
`ExecStart`）：

```bash
git clone https://github.com/Ruri-Ichigyo/aTrust-of-CSU.git ~/aTrust-of-CSU
install -m 0644 ~/aTrust-of-CSU/atrust-relogin.service ~/aTrust-of-CSU/atrust-relogin.timer ~/.config/systemd/user/
systemctl --user daemon-reload
systemctl --user enable --now atrust-relogin.timer
journalctl --user -u atrust-relogin.service -f
```

### 验证

```bash
bash tests/test-atrust-relogin.sh               # 12 个场景，curl/bun 全部 shim，不联网
SHUFFLE=1 bash tests/test-atrust-relogin.sh
```

---

## 门户会话保活：atrust-keepalive.sh

在线时每 10 分钟用持久化 Chrome profile 打开一次 `https://vpn.csu.edu.cn/portal/`，
给门户会话一次操作。只要在线，30 分钟 noOperation 计时器就不会到期，
`allLoggedOut` 不会触发。

- **持久化 profile**：登录拿到的 `sid` 存在 `~/.cache/atrust-relogin/chrome`，
  下次保活直接复用；会话真的没了才会重新登录（可能用到打码）。
- **只在在线时跑**：掉线交给 `atrust-relogin.sh`，本脚本看到 `logout` 直接跳过。
- **共用锁**：两个脚本都用 `~/.config/atrust-relogin/.lock`，不会并发启动 Chrome。

### 安装

```bash
install -m 0644 ~/aTrust-of-CSU/atrust-keepalive.service ~/aTrust-of-CSU/atrust-keepalive.timer ~/.config/systemd/user/
systemctl --user daemon-reload
systemctl --user enable --now atrust-keepalive.timer
journalctl --user -u atrust-keepalive.service -f
```

保活与重登是两层：保活减少掉线频率，重登负责真掉了之后自动回来。

### 验证

```bash
bash tests/test-atrust-keepalive.sh             # 4 个场景，curl/bun 全部 shim，不联网
SHUFFLE=1 bash tests/test-atrust-keepalive.sh
```

---

## 运行时依赖

`bash`、`curl`、`python3`、`flock`；自动重登/保活另需
[bun](https://bun.sh/) + `playwright`（`channel: chrome`，用本机 Google Chrome）和
一个图鉴账号。路由保活的单元以 root 运行，验证脚本与 Node 运行时无关。

## 许可

MIT
