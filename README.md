# warp-wireguard-muse261224

独立的 WireGuard WARP 通道脚本。它注册你自己的 WireGuard WARP 账户，把 WireGuard WARP 出口做成本地 SOCKS5 通道 `127.0.0.1:40005`，再按需接入 sing-box / Xray 节点。

可与 MASQUE 脚本的 `40001`-`40004` 四通道并存：五条通道同时存在，节点接入时任选一条；sing-box 和 Xray 也可以各选各的。同一份流量只走选中的那一条。

## 一键运行

用 root 在 SSH 里运行下面这一条，回车即打开菜单：

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/andrewyang86/warp-wireguard-muse261224/main/warp-wireguard.sh)
```

不要用 `curl ... | bash`，管道会占住键盘输入，菜单没法选。

第一次运行会自动安装快捷命令 `ww`（如果 `ww` 已被别的命令占用则不覆盖）。以后 SSH 里直接输入 `ww` 回车，就能打开菜单并拉取最新版脚本。卸载菜单 5 会删除本脚本安装的 `ww`。

## 通道说明

- `127.0.0.1:40005`：WireGuard WARP 双栈出口，优先 IPv6，无 AAAA 时回落 IPv4。
- 配置里的 `2606:4700:110:` 是账户的隧道内 IPv6 地址，注册后写在 VPS 本地配置里；它不是网站看到的公网出口。
- 域名在通道内经 WARP 的 DoH（1.1.1.1）解析，DNS 与出口对齐，不用 VPS 本地 DNS 解析。
- 网站实际看到的公网 IPv6 出口由 Cloudflare NAT 分配，通常在 `2a09:bac1:` / `2a09:bac5:` 段，**没有被写死**，隧道会话重启后可能变化，也不保证不送中或不被 YouTube 标记。先选菜单 1 安装并看测试结果，干净再接入节点；不干净可以选菜单 6 重新注册换账户，但频繁注册可能被 Cloudflare 限速，也不保证下一个干净。
- 与 MASQUE 的区别主要是协议和账户独立；两者网站看到的公网出口都由 Cloudflare NAT 分配，都不能写死。两条隧道互不影响。

## 菜单

```text
1) 安装/注册 WireGuard WARP + 通道 (只安装,不接入节点;已有账户复用)
2) 逐项接入 sing-box/Xray (只选范围:解锁域名/全部流量)
3) 快捷接入 (sing-box + Xray 全部流量走 WireGuard 通道,自动重启)
4) 测试 WireGuard 通道出口 IP、IPv6 和 Google 是否送中
5) 卸载 (自动先解除本脚本接入,再停 WireGuard 通道)
6) 重新注册 WireGuard 账户
7) 解除本脚本节点接入,恢复直连 (保留 WireGuard 通道)
8) 查看 IPv6 记录 (选项1/4/6/自动变IP未标记 + 我的手动标记,最近 50 条)
9) 标记目前的 IPv6 出口 (询问 y=不送中 / n=送中,并记录)
0) 退出
```

- 菜单 1 只安装通道，不改节点配置；已有账户时复用同一账户，不重新注册。安装前会确认，默认否。
- 菜单 2 逐项接入：自动检测 sing-box / Xray 配置路径、服务名和核心二进制（包括 agsbx 的 `/root/agsbx/sb.json`、`xr.json`），只选范围。接入前先测 `40005`，坏通道默认不接入；改配置前自动备份，改后用核心校验，校验失败自动还原。接入时会清掉节点配置里旧的 `warp-masque-*` 出站和规则，避免旧规则截流，但不动 MASQUE 通道服务本身。
- 菜单 3 快捷接入：双核心全部流量走 `40005` 并自动重启，保留通道自检、备份和校验。
- 菜单 4 测试出口 IP、IPv6 和 Google 是否送中，并把当次 IPv6 以“未标记”记入历史；自动测试结果不写 y/n，标记只由菜单 9 手动完成。
- 菜单 6 重新注册换账户：确认默认否；先备份旧账户/配置，注册或新通道自检失败时自动恢复旧账户并重启通道。
- 菜单 7 只解除本脚本的节点接入，恢复直连，WireGuard 通道保留。

IPv6 记录在 `/etc/warp-wireguard/ip-history.log`，格式为北京时间(UTC+8)、来源、IPv6、未标记/手动标记，菜单 8 看最近 50 条。通道安装后还会启用每分钟自动变 IP 监控：公网 IPv6 出口变化时自动记录旧地址和新地址（未标记），没变不记录；卸载菜单 5 会停掉监控并保留历史记录。

## 凭据与文件位置

- 账户凭据只存在 VPS 本地 `/etc/warp-wireguard/`（目录权限 700，`wgcf-account.toml`、`wgcf-profile.conf`、`router.json` 权限 600），不进 GitHub，脚本输出不显示私钥。
- 注册工具是开源的 [ViRb3/wgcf](https://github.com/ViRb3/wgcf)：脚本按架构下载最新 release，并用官方 `checksums.txt` 校验 sha256 后才运行。
- 通道服务是 `warp-wireguard-router`（systemd），程序在 `/usr/local/lib/warp-wireguard/`。

## 卸载

选菜单 5：脚本自动先解除 sing-box / Xray 里本脚本的接入并重启核心，再停自动变 IP 监控和 WireGuard 通道服务、删除 `ww`。随后会问是否删除本地账户凭据，默认否：

- 选否：凭据保留，以后选菜单 1 可复用同一账户。
- 选是：删除账户、配置和旧账户备份，账户无法恢复；IPv6 历史记录保留。

卸载不影响 MASQUE 脚本的四通道和 `wm` 命令。
