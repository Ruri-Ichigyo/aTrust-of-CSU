# aTrust-of-CSU

中南大学 VPN（aTrust）在 Linux 上**连上之后**的隧道路由保活。

本仓库不含客户端安装器，也不含 aTrust 二进制、SDK、许可证或凭据。客户端请走学校门户
<https://vpn.csu.edu.cn> 的官方分发。

## 解决什么问题

CSU 的部分内网地址必须经 aTrust 隧道设备才能到达。但那个 utun 设备：

- 只在 aTrust 持有会话时存在，登出/重连即销毁；
- 重启后名字不固定（今天是 `utun7`，明天可能是 `utun3`）；
- 隧道地址每次会话重新分配（`100.64.0.0/10` 之类，且每次不同）。

所以开机跑一次 `ip route add` 必然失效。路由必须在每一轮重新发现设备名和源地址后重建，
这就是 `atrust-route-guard.sh` 的职责。

## 安装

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

## 用法

```bash
atrust-route-guard.sh           # 常驻，每 5 秒同步一次
atrust-route-guard.sh --once    # 只跑一轮（调试，或给 oneshot 单元用）
```

退出码：`0` 正常；`1` 清单缺失；`2` 用法错误。

每一个成功的安装都会在服务日志里留一行：

```text
2026-12-08 11:45:07 installed 192.0.2.10/32 dev utun7 src 100.64.0.2
```

查看：

```bash
journalctl -u atrust-route-guard -f
```

## 环境变量

| 变量 | 默认值 | 说明 |
|---|---|---|
| `ATRUST_ROUTE_GUARD_DEVS` | `utun*` | 设备匹配模式，取 `*` 之前的部分作为前缀 |
| `ATRUST_ROUTE_GUARD_DESTS` | `/etc/atrust-vpn/tunnel-routes.conf` | 目标清单 |
| `ATRUST_ROUTE_GUARD_INTERVAL` | `5` | 轮询秒数 |
| `ATRUST_ROUTE_GUARD_NET_DIR` | `/sys/class/net` | 网卡目录 |
| `IP_CMD` | `ip` | ip 命令路径 |

## 行为约定

- **单主设备**：只用第一块有 IPv4 的匹配设备，避免多设备时互相覆盖。
- **幂等**：目标已经在正确设备上就跳过，不重复写路由表。
- **失败不中断**：单条 `ip route replace` 失败记录 `FAILED` 后继续下一条；清单缺失记
  `missing` 并让该轮返回 1。
- **安静待机**：没有匹配设备或设备无地址时什么都不做，退出 0。
- **最小权限**：服务的 `AmbientCapabilities` / `CapabilityBoundingSet` 只有
  `CAP_NET_ADMIN`，`NoNewPrivileges=yes`。

## 验证

```bash
bash tests/test-atrust-route-guard.sh            # 15 个场景
SHUFFLE=1 bash tests/test-atrust-route-guard.sh  # 洗牌顺序
```

测试里的 `ip` 是 PATH 上的 shim，网卡目录指向临时沙箱，**不会对真实系统添加任何路由**。

## 许可

MIT
