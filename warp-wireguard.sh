#!/usr/bin/env bash
# warp-wireguard.sh
# 独立的 WireGuard WARP 通道脚本
#
# 它做三件事:
#   1. 用 wgcf 注册你自己的 WireGuard WARP 账户,隧道 IPv6 写在本地配置里
#   2. 用一个独立的 sing-box 小服务提供 WireGuard 出口通道:
#        127.0.0.1:40005  WireGuard WARP 双栈出口 (优先 IPv6,无 AAAA 时回落 IPv4)
#   3. 可选:自动把你的 sing-box / Xray 节点配置接上 40005
#      (改前自动备份,改后自动校验,校验失败自动还原)
#
# 可与 MASQUE 脚本的 40001-40004 四通道并存,节点接入时任选一条。
# 适用: Debian / Ubuntu, root 运行, x86_64 / arm64 / armv7
# 一键运行: bash <(curl -fsSL https://raw.githubusercontent.com/andrewyang86/warp-wireguard-muse261224/main/warp-wireguard.sh)
set -uo pipefail

FIXED_PORT=40005
STATE_DIR="${WARP_WIREGUARD_STATE_DIR:-/etc/warp-wireguard}"
SHARED_STATE_DIR="${WARP_SHARED_STATE_DIR:-/etc/warp-shared}" # 与另一个 WARP 脚本共用:防两个脚本同时刷 IP 抢节点
ROUTER_BIN_DIR="${WARP_WIREGUARD_BIN_DIR:-/usr/local/lib/warp-wireguard}"
SYSTEMD_DIR="${WARP_WIREGUARD_SYSTEMD_DIR:-/etc/systemd/system}"
ROUTER_CONFIG="$STATE_DIR/router.json"
ACCOUNT_FILE="$STATE_DIR/wgcf-account.toml"
PROFILE_FILE="$STATE_DIR/wgcf-profile.conf"
WGCF_BIN="$ROUTER_BIN_DIR/wgcf"
ROUTER_BIN="$ROUTER_BIN_DIR/sing-box"
IP_HISTORY_FILE="${WARP_WIREGUARD_IP_HISTORY_FILE:-$STATE_DIR/ip-history.log}"
ROUTER_SERVICE=warp-wireguard-router
IP_MONITOR_SCRIPT="$ROUTER_BIN_DIR/ip-monitor.sh"
IP_MONITOR_SERVICE=warp-wireguard-ip-monitor
UNLOCK_DOMAINS="google.com googleapis.com gstatic.com youtube.com googlevideo.com ytimg.com chatgpt.com openai.com oaistatic.com oaiusercontent.com netflix.com nflxvideo.net nflximg.net disneyplus.com"
SCRIPT_URL="https://raw.githubusercontent.com/andrewyang86/warp-wireguard-muse261224/main/warp-wireguard.sh"
SHORTCUT_PATH="${WARP_WIREGUARD_SHORTCUT_PATH:-/usr/local/bin/ww}"
TEST_IPV6=""

red()   { printf '\033[31m%s\033[0m\n' "$*"; }
green() { printf '\033[32m%s\033[0m\n' "$*"; }
yellow(){ printf '\033[33m%s\033[0m\n' "$*"; }
info()  { printf '%s\n' "$*"; }

ask() { # ask "提示" "默认值" -> 输出用户输入
  local prompt="$1" def="${2:-}" ans=""
  if [ -n "$def" ]; then
    read -r -p "$prompt [$def]: " ans || true
    printf '%s' "${ans:-$def}"
  else
    read -r -p "$prompt: " ans || true
    printf '%s' "$ans"
  fi
}

confirm() { # confirm "提示" -> 0=yes
  local ans
  ans="$(ask "$1 (y/n)" "y")"
  case "$ans" in y|Y|yes|YES) return 0;; *) return 1;; esac
}

confirm_no() { # confirm_no "提示" -> 默认否,0=yes
  local ans
  ans="$(ask "$1 (y/n)" "n")"
  case "$ans" in y|Y|yes|YES) return 0;; *) return 1;; esac
}

install_shortcut() { # 安装快捷命令 ww:以后 SSH 里输 ww 就打开本脚本菜单(每次拉最新版)
  [ "$(id -u)" = "0" ] || return 0
  local existing=""
  existing="$(command -v ww 2>/dev/null || true)"
  if [ -n "$existing" ] && [ "$existing" != "$SHORTCUT_PATH" ]; then
    yellow "快捷命令 ww 已被占用 ($existing),不覆盖;继续用一键命令运行本脚本。"
    return 0
  fi
  if [ -f "$SHORTCUT_PATH" ] && ! grep -q "warp-wireguard shortcut" "$SHORTCUT_PATH" 2>/dev/null; then
    yellow "$SHORTCUT_PATH 已存在且不是本脚本的启动器,不覆盖。"
    return 0
  fi
  local is_new=1
  [ -f "$SHORTCUT_PATH" ] && is_new=0
  mkdir -p "$(dirname "$SHORTCUT_PATH")" || return 0
  cat > "$SHORTCUT_PATH" <<EOF
#!/usr/bin/env bash
# warp-wireguard shortcut: 打开 warp-wireguard 脚本菜单(每次从 GitHub 拉最新版)
exec bash <(curl -fsSL --retry 3 --retry-delay 2 --retry-all-errors $SCRIPT_URL) "\$@"
EOF
  chmod +x "$SHORTCUT_PATH"
  [ "$is_new" = "1" ] && green "快捷命令已安装:以后在 SSH 里直接输入 ww 回车,就能打开本脚本菜单。"
  return 0
}

remove_shortcut() { # 卸载时删掉本脚本的快捷命令(只删自己装的)
  if [ -f "$SHORTCUT_PATH" ] && grep -q "warp-wireguard shortcut" "$SHORTCUT_PATH" 2>/dev/null; then
    rm -f "$SHORTCUT_PATH"
    green "快捷命令 ww 已删除。"
  fi
}

require_root_debian() {
  if [ "$(id -u)" != "0" ]; then
    red "错误: 请用 root 运行本脚本。"
    return 1
  fi
  if [ ! -r /etc/os-release ]; then
    red "错误: 无法识别系统,本脚本只支持 Debian/Ubuntu。"
    return 1
  fi
  # shellcheck disable=SC1091
  . /etc/os-release
  case "${ID:-}" in
    debian|ubuntu) : ;;
    *) red "错误: 本脚本只支持 Debian/Ubuntu,当前系统: ${ID:-未知}"; return 1 ;;
  esac
  command -v systemctl >/dev/null 2>&1 || { red "错误: 未找到 systemd,无法继续。"; return 1; }
  local pkgs=()
  command -v curl >/dev/null 2>&1 || pkgs+=(curl ca-certificates)
  command -v ss >/dev/null 2>&1 || pkgs+=(iproute2)
  command -v python3 >/dev/null 2>&1 || pkgs+=(python3)
  command -v tar >/dev/null 2>&1 || pkgs+=(tar)
  command -v sha256sum >/dev/null 2>&1 || pkgs+=(coreutils)
  if [ "${#pkgs[@]}" -gt 0 ]; then
    info "正在安装缺少的基础工具: ${pkgs[*]}"
    apt-get update && apt-get install -y "${pkgs[@]}" \
      || { red "错误: 安装基础工具失败: ${pkgs[*]}"; return 1; }
  fi
}

ensure_state_dirs() {
  mkdir -p "$STATE_DIR" "$ROUTER_BIN_DIR" || return 1
  chmod 700 "$STATE_DIR" || return 1
  chmod 755 "$ROUTER_BIN_DIR" || return 1
}

secure_credential_files() {
  local f
  for f in "$ACCOUNT_FILE" "$PROFILE_FILE" "$ROUTER_CONFIG" "$IP_HISTORY_FILE"; do
    [ -f "$f" ] && chmod 600 "$f"
  done
  return 0
}

port_owner() { # 输出占用端口的进程名(可能为空)
  ss -lntp 2>/dev/null | awk -v p=":$1" '$4 ~ p"$" {print}' | sed -n 's/.*users:((\"\([^\"]*\)\".*/\1/p' | head -n1
}

check_port() {
  local owner
  owner="$(port_owner "$FIXED_PORT")"
  [ -z "$owner" ] && return 0
  if systemctl is-active --quiet "$ROUTER_SERVICE" 2>/dev/null; then
    return 0
  fi
  red "错误: 端口 $FIXED_PORT 已被进程 $owner 占用,请先停掉它再运行本脚本。"
  return 1
}

wgcf_arch() {
  case "$(uname -m)" in
    x86_64) printf '%s' "amd64" ;;
    aarch64|arm64) printf '%s' "arm64" ;;
    armv7l|armv7|armhf) printf '%s' "armv7" ;;
    *) return 1 ;;
  esac
}

singbox_arch() {
  case "$(uname -m)" in
    x86_64) printf '%s' "amd64" ;;
    aarch64|arm64) printf '%s' "arm64" ;;
    armv7l|armv7|armhf) printf '%s' "armv7" ;;
    *) return 1 ;;
  esac
}

download_wgcf() { # 下载 ViRb3/wgcf 最新 release 并用 checksums.txt 校验
  ensure_state_dirs || return 1
  local arch tag ver asset base tmp expected actual
  arch="$(wgcf_arch)" || { red "错误: 不支持的架构: $(uname -m)"; return 1; }
  tag="$(curl -fsSL https://api.github.com/repos/ViRb3/wgcf/releases/latest \
        | grep -m1 '"tag_name"' | cut -d'"' -f4)"
  [ -n "$tag" ] || { red "错误: 获取 wgcf 最新版本失败。"; return 1; }
  ver="${tag#v}"
  asset="wgcf_${ver}_linux_${arch}"
  base="https://github.com/ViRb3/wgcf/releases/download/$tag"
  tmp="$(mktemp -d)" || return 1
  if ! curl -fsSL "$base/$asset" -o "$tmp/$asset" \
       || ! curl -fsSL "$base/checksums.txt" -o "$tmp/checksums.txt"; then
    red "错误: 下载 wgcf $tag 失败。"
    rm -rf "$tmp"
    return 1
  fi
  expected="$(awk -v a="$asset" '$2 == a {print $1; exit}' "$tmp/checksums.txt")"
  actual="$(sha256sum "$tmp/$asset" | awk '{print $1}')"
  if [ -z "$expected" ] || [ "$expected" != "$actual" ]; then
    red "错误: wgcf $tag 的 sha256 校验失败,已放弃安装。"
    rm -rf "$tmp"
    return 1
  fi
  if ! install -m 0755 "$tmp/$asset" "$WGCF_BIN"; then
    red "错误: 安装 wgcf 到 $WGCF_BIN 失败。"
    rm -rf "$tmp"
    return 1
  fi
  rm -rf "$tmp"
  green "已下载并校验 wgcf $tag ($asset)。"
}

generate_profile() {
  ensure_state_dirs || return 1
  ( cd "$STATE_DIR" && "$WGCF_BIN" generate --keepalive=25 >/dev/null ) \
    || { red "错误: wgcf generate 失败。"; return 1; }
  [ -f "$PROFILE_FILE" ] || { red "错误: wgcf 未生成 $PROFILE_FILE。"; return 1; }
  secure_credential_files
}

register_new_account() { # 调用前须保证 account/profile 不存在;不输出私钥
  ensure_state_dirs || return 1
  info "正在注册你自己的 WireGuard WARP 账户..."
  ( cd "$STATE_DIR" && "$WGCF_BIN" register --accept-tos >/dev/null ) \
    || { red "错误: wgcf register 失败(可能被 Cloudflare 限速),稍等几分钟再试。"; return 1; }
  [ -f "$ACCOUNT_FILE" ] || { red "错误: wgcf 未生成 $ACCOUNT_FILE。"; return 1; }
  secure_credential_files
  generate_profile || return 1
  green "WireGuard WARP 账户已注册,凭据只保存在 $STATE_DIR。"
}

ensure_account() { # 已有账户复用,不换账户
  ensure_state_dirs || return 1
  if [ -f "$ACCOUNT_FILE" ] && [ -f "$PROFILE_FILE" ]; then
    secure_credential_files
    info "检测到已有 WireGuard WARP 账户,复用现有账户,不重新注册。"
    return 0
  fi
  if [ -f "$ACCOUNT_FILE" ] && [ ! -f "$PROFILE_FILE" ]; then
    info "检测到已有账户文件,正在重新生成 WireGuard 配置..."
    download_wgcf || return 1
    generate_profile || return 1
    return 0
  fi
  if [ ! -f "$ACCOUNT_FILE" ] && [ -f "$PROFILE_FILE" ]; then
    red "错误: 只有 $PROFILE_FILE,没有 $ACCOUNT_FILE,无法取得 client_id;请选菜单 6 重新注册。"
    return 1
  fi
  download_wgcf || return 1
  register_new_account || return 1
}

singbox_version_ok() { # $1 = binary
  local v major minor
  v="$("$1" version 2>/dev/null | head -n1 | grep -oE '[0-9]+\.[0-9]+' | head -n1)"
  [ -n "$v" ] || return 1
  major="${v%%.*}"; minor="${v##*.}"
  [ "$major" -gt 1 ] || { [ "$major" = "1" ] && [ "$minor" -ge 11 ]; }
}

ensure_router_binary() {
  ensure_state_dirs || return 1
  if [ -x "$ROUTER_BIN" ] && singbox_version_ok "$ROUTER_BIN"; then
    return 0
  fi
  if command -v sing-box >/dev/null 2>&1 && singbox_version_ok "$(command -v sing-box)"; then
    cp "$(command -v sing-box)" "$ROUTER_BIN" || return 1
    chmod +x "$ROUTER_BIN"
    return 0
  fi
  info "未找到可用的 sing-box,正在下载官方最新版(只用于 WireGuard 出口通道,不影响你的节点)..."
  local arch tag ver url tmp
  arch="$(singbox_arch)" || { red "错误: 不支持的架构: $(uname -m)"; return 1; }
  tag="$(curl -fsSL https://api.github.com/repos/SagerNet/sing-box/releases/latest \
        | grep -m1 '"tag_name"' | cut -d'"' -f4)"
  [ -n "$tag" ] || { red "错误: 获取 sing-box 最新版本失败。"; return 1; }
  ver="${tag#v}"
  url="https://github.com/SagerNet/sing-box/releases/download/$tag/sing-box-$ver-linux-$arch.tar.gz"
  tmp="$(mktemp -d)" || return 1
  if ! curl -fsSL "$url" -o "$tmp/sb.tar.gz" \
       || ! tar -xzf "$tmp/sb.tar.gz" -C "$tmp" \
       || ! install -m 0755 "$tmp/sing-box-$ver-linux-$arch/sing-box" "$ROUTER_BIN"; then
    red "错误: 下载或安装 sing-box 失败: $url"
    rm -rf "$tmp"
    return 1
  fi
  rm -rf "$tmp"
  green "已安装 sing-box $tag 到 $ROUTER_BIN。"
}

write_router_config() { # 解析 wgcf 文件生成 router 配置;含私钥,权限 600;不输出私钥
  ensure_state_dirs || return 1
  local tmp_config="$STATE_DIR/.router.json.tmp.$$"
  rm -f "$tmp_config"
  if ! PROFILE_FILE="$PROFILE_FILE" ACCOUNT_FILE="$ACCOUNT_FILE" \
       ROUTER_CONFIG_TMP="$tmp_config" FIXED_PORT="$FIXED_PORT" python3 - <<'PYEOF'
import base64, ipaddress, json, os, re, ssl, sys, urllib.request

profile_path = os.environ["PROFILE_FILE"]
account_path = os.environ["ACCOUNT_FILE"]
out_path = os.environ["ROUTER_CONFIG_TMP"]
fixed_port = int(os.environ["FIXED_PORT"])

try:
    profile_text = open(profile_path, encoding="utf-8").read()
    account_text = open(account_path, encoding="utf-8").read()
except Exception as e:
    print(f"读取 wgcf 账户/配置文件失败: {e}", file=sys.stderr)
    sys.exit(1)

section = ""
values = {}
addresses = []
for raw in profile_text.splitlines():
    line = raw.strip()
    if not line or line.startswith(("#", ";")):
        continue
    if line.startswith("[") and line.endswith("]"):
        section = line[1:-1].strip().lower()
        continue
    if "=" not in line:
        continue
    key, value = [part.strip() for part in line.split("=", 1)]
    key = key.lower()
    if section == "interface" and key == "address":
        addresses.extend(part.strip() for part in value.split(",") if part.strip())
    else:
        values[(section, key)] = value

private_key = values.get(("interface", "privatekey"), "")
peer_public_key = values.get(("peer", "publickey"), "")
if not private_key or not peer_public_key:
    print("wgcf-profile.conf 缺少 PrivateKey 或 Peer PublicKey", file=sys.stderr)
    sys.exit(1)

try:
    if len(base64.b64decode(private_key, validate=True)) != 32:
        raise ValueError("private key length")
    if len(base64.b64decode(peer_public_key, validate=True)) != 32:
        raise ValueError("public key length")
    parsed_addresses = [ipaddress.ip_interface(addr) for addr in addresses]
except Exception:
    print("wgcf-profile.conf 的密钥或 Address 格式不正确", file=sys.stderr)
    sys.exit(1)

v4 = [str(addr) for addr in parsed_addresses if addr.version == 4]
v6 = [str(addr) for addr in parsed_addresses if addr.version == 6]
if len(v4) != 1 or len(v6) != 1:
    print("wgcf-profile.conf 必须包含一个 IPv4 Address 和一个 IPv6 Address", file=sys.stderr)
    sys.exit(1)

def account_value(name):
    found = re.search(
        r'(?m)^\s*' + re.escape(name) + r'\s*=\s*["\']([^"\']+)["\']',
        account_text,
    )
    return found.group(1) if found else ""

client_id = account_value("client_id")
if not client_id:
    # wgcf 只把 device_id/access_token 等写入 account 文件,不写 client_id;
    # 用已注册账户向 Cloudflare 查询 config.client_id,再缓存回本地文件。
    device_id = account_value("device_id")
    access_token = account_value("access_token")
    if not device_id or not access_token:
        print("wgcf-account.toml 缺少 device_id/access_token,无法查询 client_id", file=sys.stderr)
        sys.exit(1)
    request = urllib.request.Request(
        f"https://api.cloudflareclient.com/v0a5641/reg/{device_id}",
        headers={
            "Authorization": f"Bearer {access_token}",
            "User-Agent": "1.1.1.1/6.38.9-5641 (Android 16.0.0)",
            "CF-Client-Version": "a-6.38.9-5641",
            "Connection": "Keep-Alive",
        },
    )
    context = ssl.create_default_context()
    context.minimum_version = ssl.TLSVersion.TLSv1_2
    context.maximum_version = ssl.TLSVersion.TLSv1_2
    try:
        with urllib.request.urlopen(request, timeout=15, context=context) as response:
            device = json.load(response)
        client_id = device["config"]["client_id"]
    except Exception as e:
        print(f"向 Cloudflare 查询 client_id 失败: {e}", file=sys.stderr)
        sys.exit(1)
    try:
        with open(account_path, "a", encoding="utf-8") as account_file:
            if account_text and not account_text.endswith("\n"):
                account_file.write("\n")
            account_file.write(f"client_id = '{client_id}'\n")
        os.chmod(account_path, 0o600)
    except Exception as e:
        print(f"缓存 client_id 到 wgcf-account.toml 失败: {e}", file=sys.stderr)
        sys.exit(1)

try:
    reserved = list(base64.b64decode(client_id, validate=True))
except Exception:
    print("client_id 不是有效 base64", file=sys.stderr)
    sys.exit(1)
if len(reserved) != 3:
    print("client_id 解码后不是 3 字节", file=sys.stderr)
    sys.exit(1)

config = {
    "log": {"level": "warn"},
    "dns": {
        "servers": [
            {"type": "https", "tag": "dns-warp", "server": "1.1.1.1", "detour": "warp-wg"}
        ]
    },
    "inbounds": [
        {"type": "socks", "tag": "in-fixed", "listen": "127.0.0.1", "listen_port": fixed_port}
    ],
    "endpoints": [
        {
            "type": "wireguard",
            "tag": "warp-wg",
            "mtu": 1280,
            "address": [v4[0], v6[0]],
            "private_key": private_key,
            "peers": [
                {
                    "address": "162.159.192.1",
                    "port": 2408,
                    "public_key": peer_public_key,
                    "allowed_ips": ["0.0.0.0/0", "::/0"],
                    "persistent_keepalive_interval": 25,
                    "reserved": reserved,
                }
            ],
        }
    ],
    "outbounds": [
        {"type": "block", "tag": "block"}
    ],
    "route": {
        "rules": [
            {"inbound": "in-fixed", "action": "resolve", "server": "dns-warp", "strategy": "prefer_ipv6"},
            {"inbound": "in-fixed", "outbound": "warp-wg"},
        ],
        "final": "block",
    },
}

fd = os.open(out_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
with os.fdopen(fd, "w", encoding="utf-8") as f:
    json.dump(config, f, ensure_ascii=False, indent=2)
    f.write("\n")
os.chmod(out_path, 0o600)
PYEOF
  then
    rm -f "$tmp_config"
    red "错误: 生成 WireGuard 通道配置失败,原配置未改动。"
    return 1
  fi
  chmod 600 "$tmp_config" || { rm -f "$tmp_config"; return 1; }
  if [ -x "$ROUTER_BIN" ]; then
    if ! "$ROUTER_BIN" check -c "$tmp_config"; then
      rm -f "$tmp_config"
      red "错误: WireGuard 通道配置校验失败,原配置未改动。"
      return 1
    fi
  else
    yellow "未找到 router sing-box 二进制,WireGuard 通道配置未经校验。"
  fi
  mv "$tmp_config" "$ROUTER_CONFIG" || { rm -f "$tmp_config"; return 1; }
  chmod 600 "$ROUTER_CONFIG"
  secure_credential_files
}

install_router_service() {
  mkdir -p "$SYSTEMD_DIR" || return 1
  cat > "$SYSTEMD_DIR/$ROUTER_SERVICE.service" <<EOF
[Unit]
Description=WARP WireGuard channel router (127.0.0.1:$FIXED_PORT)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=$ROUTER_BIN run -c $ROUTER_CONFIG
Restart=on-failure
RestartSec=3
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload || return 1
  systemctl enable "$ROUTER_SERVICE" >/dev/null 2>&1 || return 1
  systemctl restart "$ROUTER_SERVICE" \
    || { red "错误: 启动 WireGuard 通道服务失败: journalctl -u $ROUTER_SERVICE -n 50"; return 1; }
  sleep 2
  systemctl is-active --quiet "$ROUTER_SERVICE" \
    || { red "错误: WireGuard 通道服务未运行: journalctl -u $ROUTER_SERVICE -n 50"; return 1; }
  green "WireGuard 出口通道已就绪: socks5://127.0.0.1:$FIXED_PORT"
}

ensure_router_running() {
  if systemctl is-active --quiet "$ROUTER_SERVICE" 2>/dev/null; then
    return 0
  fi
  if [ -f "$ACCOUNT_FILE" ] && [ -f "$PROFILE_FILE" ] && [ -x "$ROUTER_BIN" ] \
     && [ -f "$SYSTEMD_DIR/$ROUTER_SERVICE.service" ]; then
    write_router_config || return 1
    install_router_service || return 1
    return 0
  fi
  red "错误: WireGuard 通道尚未安装,请先选菜单 1。"
  return 1
}

record_ip_history() { # record_ip_history <来源> <IPv6> <标记>
  mkdir -p "$(dirname "$IP_HISTORY_FILE")" 2>/dev/null || return 0
  [ "$(dirname "$IP_HISTORY_FILE")" = "$STATE_DIR" ] && chmod 700 "$STATE_DIR" 2>/dev/null || true
  printf '%s\t%s\t%s\t%s\n' "${2:-获取失败}" "$1" "$3" "$(TZ=Asia/Shanghai date '+%Y-%m-%d %H:%M:%S 北京时间(UTC+8)')" \
    >> "$IP_HISTORY_FILE" 2>/dev/null || true
  [ -f "$IP_HISTORY_FILE" ] && chmod 600 "$IP_HISTORY_FILE" 2>/dev/null || true
}

show_ip_history() {
  if [ -s "$IP_HISTORY_FILE" ]; then
    info "最近 50 条 IPv6 出口记录 ($IP_HISTORY_FILE):"
    tail -n 50 "$IP_HISTORY_FILE"
  else
    yellow "还没有 IPv6 出口记录。选 1、4 或 6 后会自动记录当次 IPv6 和检测备注(通过/风险)。"
  fi
}

fetch_current_ipv6() {
  curl -s --max-time 10 --socks5-hostname "127.0.0.1:$FIXED_PORT" https://api6.ipify.org 2>/dev/null || true
}

sync_last_ipv6() { # 同步后台监测的旧地址,不写选项8记录:选项1/6/刷IP换的地址不算自动跳IP
  mkdir -p "$STATE_DIR" 2>/dev/null || return 0
  local v6
  v6="$(fetch_current_ipv6)"
  [ -n "$v6" ] && printf '%s\n' "$v6" > "$STATE_DIR/last-ipv6.txt" 2>/dev/null || true
}
update_last_result() { # 只更新通过/风险状态,不写选项8记录
  mkdir -p "$STATE_DIR" 2>/dev/null || return 0
  sync_last_ipv6
  printf '%s\n' "$(( $(date +%s) + 480 + RANDOM % 361 ))" > "$STATE_DIR/last-yt-due.txt" 2>/dev/null || true
  if [ "${TEST_FAIL:-1}" = "0" ]; then echo pass > "$STATE_DIR/last-result.txt"
  elif [ "${AUTO_REROLLING:-0}" != "1" ]; then echo risk > "$STATE_DIR/last-result.txt"; fi
}
record_current_ipv6_unmarked() { # $1 = 来源;只记录地址,不做 y/n 标记
  local v6="${2:-}"
  [ -n "$v6" ] || v6="$(fetch_current_ipv6)"
  local remark="检测通过"; [ "${TEST_FAIL:-1}" = "0" ] || remark="检测风险"
  record_ip_history "$1" "$v6" "$remark"
  [ -n "$v6" ] && printf '%s\n' "$v6" > "$STATE_DIR/last-ipv6.txt" 2>/dev/null || true
  if [ "$remark" = "检测通过" ]; then printf 'pass\n' > "$STATE_DIR/last-result.txt" 2>/dev/null || true
  elif [ "${AUTO_REROLLING:-0}" != "1" ]; then printf 'risk\n' > "$STATE_DIR/last-result.txt" 2>/dev/null || true; fi
  printf '%s\n' "$(( $(date +%s) + 480 + RANDOM % 361 ))" > "$STATE_DIR/last-yt-due.txt" 2>/dev/null || true
  info "已记录本次 IPv6 出口($remark): ${v6:-获取失败}。"
}


install_ip_monitor() { # 后台每分钟检查 IPv6 出口,发现自动跳 IP 就全测并记录检测备注
  [ "$(id -u)" = "0" ] || return 0
  command -v systemctl >/dev/null 2>&1 || return 0
  [ -f "$SYSTEMD_DIR/$ROUTER_SERVICE.service" ] || return 0
  mkdir -p "$ROUTER_BIN_DIR" "$STATE_DIR" 2>/dev/null || return 0
  cat > "$IP_MONITOR_SCRIPT" <<'EOS'
#!/usr/bin/env bash
# warp-wireguard IPv6 自动跳 IP 监测:每分钟由 systemd timer 调用一次
set -uo pipefail
STATE_DIR=/etc/warp-wireguard
HISTORY_FILE="$STATE_DIR/ip-history.log"
LAST_FILE="$STATE_DIR/last-ipv6.txt"
mkdir -p "$STATE_DIR" 2>/dev/null || exit 0
[ -f "$STATE_DIR/paused" ] && exit 0
# 自动刷 IP 进行中时不监测:刷的过程换的地址不算自动跳IP,刷完脚本会同步旧地址
flock -n "$STATE_DIR/reroll.lock" true 2>/dev/null || exit 0
# 另一个 WARP 脚本刷 IP 时也不监测:同机两条隧道可能共用同一 NAT 出口,重复探针/记录没意义
mkdir -p /etc/warp-shared 2>/dev/null || exit 0
flock -n /etc/warp-shared/reroll.lock true 2>/dev/null || exit 0

check_all() { # 跳 IP 后静默测 YouTube
  local port="$1" result code page parsed status reason stream_url stream_result stream_code stream_size
  page="$(curl -s --compressed --max-time 15 -H 'Content-Type: application/json' -H 'User-Agent: com.google.android.youtube/20.10.38 (Linux; U; Android 14) gzip' -H 'X-YouTube-Client-Name: 3' -H 'X-YouTube-Client-Version: 20.10.38' --data '{"context":{"client":{"clientName":"ANDROID","clientVersion":"20.10.38","androidSdkVersion":34,"hl":"en","gl":"US"}},"videoId":"aqz-KE-bpKQ"}' -x "socks5h://127.0.0.1:$port" 'https://www.youtube.com/youtubei/v1/player?prettyPrint=false' 2>/dev/null || true)"
  [ -n "$page" ] || return 1
  parsed="$(printf '%s' "$page" | python3 -c '
import json, sys
try: d=json.load(sys.stdin)
except Exception: print(""); print(""); print(""); raise SystemExit
p=d.get("playabilityStatus") or {}
formats=(d.get("streamingData") or {}).get("adaptiveFormats") or []
url=next((f.get("url","") for f in formats if f.get("url")),"")
print(p.get("status","")); print((p.get("reason","") or "").replace(chr(10)," ")); print(url)
' 2>/dev/null || true)"
  status="$(printf '%s\n' "$parsed" | sed -n '1p')"; reason="$(printf '%s\n' "$parsed" | sed -n '2p')"; stream_url="$(printf '%s\n' "$parsed" | sed -n '3p')"
  printf '%s' "$reason" | grep -qi 'not a bot' && return 1
  [ "$status" = "OK" ] && [ -n "$stream_url" ] || return 1
  stream_result="$(curl -sL -o /dev/null -w '%{http_code} %{size_download}' --max-time 15 -H 'User-Agent: com.google.android.youtube/20.10.38 (Linux; U; Android 14) gzip' -r "0-$((65536 + RANDOM % 65536))" -x "socks5h://127.0.0.1:$port" "$stream_url" 2>/dev/null || true)"
  stream_code="${stream_result%% *}"; stream_size="${stream_result##* }"
  { [ "$stream_code" = "200" ] || [ "$stream_code" = "206" ]; } && [ "${stream_size:-0}" -gt 0 ] 2>/dev/null || return 1
  return 0
}
v6="$(curl -s --max-time 10 --socks5-hostname 127.0.0.1:40005 https://api6.ipify.org 2>/dev/null || true)"
[ -n "$v6" ] || exit 0
last=""
[ -f "$LAST_FILE" ] && last="$(cat "$LAST_FILE" 2>/dev/null || true)"
if [ -z "$last" ]; then
  printf '%s\n' "$v6" > "$LAST_FILE"
  exit 0
fi
now="$(date +%s)"; yt_due=0
[ -f "$STATE_DIR/last-yt-due.txt" ] && yt_due="$(cat "$STATE_DIR/last-yt-due.txt" 2>/dev/null || echo 0)"
case "$yt_due" in ''|*[!0-9]*) yt_due=0 ;; esac
if [ "$v6" = "$last" ] && [ "$now" -ge "$yt_due" ]; then
  # IP 没跳也约每 8-14 分钟随机测一次 YouTube:同一 IP 后来被标记也能发现,间隔不整齐
  printf '%s\n' "$(( now + 480 + RANDOM % 361 ))" > "$STATE_DIR/last-yt-due.txt" 2>/dev/null || true
  remark="检测风险"; check_all 40005 && remark="检测通过"
  prev=""; [ -f "$STATE_DIR/last-result.txt" ] && prev="$(cat "$STATE_DIR/last-result.txt" 2>/dev/null || true)"
  if [ "$remark" = "检测通过" ]; then
    printf 'pass\n' > "$STATE_DIR/last-result.txt" 2>/dev/null || true
  elif [ "$prev" != "risk-exhausted" ]; then
    printf '%s\t%s\t%s\t%s\n' "$v6" "定时检测风险" "$remark" "$(TZ=Asia/Shanghai date '+%Y-%m-%d %H:%M:%S 北京时间(UTC+8)')" >> "$HISTORY_FILE" 2>/dev/null || true
    tmp_script="$(mktemp /tmp/warp-wireguard-reroll.XXXXXX.sh)"
    if curl -fsSL --retry 3 --retry-delay 2 --retry-all-errors --max-time 60 https://raw.githubusercontent.com/andrewyang86/warp-wireguard-muse261224/main/warp-wireguard.sh -o "$tmp_script"; then
      WARP_AUTO_REROLL=1 bash "$tmp_script" || true
    fi
    rm -f "$tmp_script"
  else
    printf 'risk\n' > "$STATE_DIR/last-result.txt" 2>/dev/null || true
  fi
fi
if [ "$v6" != "$last" ]; then
  printf '%s\n' "$(( $(date +%s) + 480 + RANDOM % 361 ))" > "$STATE_DIR/last-yt-due.txt" 2>/dev/null || true
  remark="检测风险"; check_all 40005 && remark="检测通过"
  printf '%s\t%s\tfrom %s\t%s\t%s\n' "$v6" "自动检测IP变化" "$last" "$remark" \
    "$(TZ=Asia/Shanghai date '+%Y-%m-%d %H:%M:%S 北京时间(UTC+8)')" >> "$HISTORY_FILE" 2>/dev/null || true
  printf '%s\n' "$v6" > "$LAST_FILE"
  prev=""; [ -f "$STATE_DIR/last-result.txt" ] && prev="$(cat "$STATE_DIR/last-result.txt" 2>/dev/null || true)"
  if [ "$remark" = "检测通过" ]; then
    printf 'pass\n' > "$STATE_DIR/last-result.txt" 2>/dev/null || true
  elif [ "$prev" != "risk-exhausted" ]; then
    tmp_script="$(mktemp /tmp/warp-wireguard-reroll.XXXXXX.sh)"
    if curl -fsSL --retry 3 --retry-delay 2 --retry-all-errors --max-time 60 https://raw.githubusercontent.com/andrewyang86/warp-wireguard-muse261224/main/warp-wireguard.sh -o "$tmp_script"; then
      WARP_AUTO_REROLL=1 bash "$tmp_script" || true
    fi
    rm -f "$tmp_script"
  else
    printf 'risk\n' > "$STATE_DIR/last-result.txt" 2>/dev/null || true
  fi
fi
EOS
  chmod +x "$IP_MONITOR_SCRIPT"
  cat > "$SYSTEMD_DIR/$IP_MONITOR_SERVICE.service" <<EOF
[Unit]
Description=warp-wireguard IPv6 egress change monitor
After=network-online.target $ROUTER_SERVICE.service

[Service]
Type=oneshot
ExecStart=$IP_MONITOR_SCRIPT
TimeoutStartSec=7200
EOF
  cat > "$SYSTEMD_DIR/$IP_MONITOR_SERVICE.timer" <<EOF
[Unit]
Description=Run warp-wireguard IPv6 monitor every minute

[Timer]
OnBootSec=1min
OnUnitActiveSec=1min
AccuracySec=10s
Unit=$IP_MONITOR_SERVICE.service

[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload >/dev/null 2>&1 || true
  systemctl enable --now "$IP_MONITOR_SERVICE.timer" >/dev/null 2>&1 || true
}

remove_ip_monitor() { # 卸载时停掉自动跳 IP 监测;历史记录保留
  systemctl disable --now "$IP_MONITOR_SERVICE.timer" >/dev/null 2>&1 || true
  rm -f "$SYSTEMD_DIR/$IP_MONITOR_SERVICE.service" \
        "$SYSTEMD_DIR/$IP_MONITOR_SERVICE.timer" \
        "$IP_MONITOR_SCRIPT" "$STATE_DIR/last-ipv6.txt"
  systemctl daemon-reload >/dev/null 2>&1 || true
}

youtube_test() { # youtube_test <port> <label>;安卓客户端未登录播放+视频流检测
  local port="$1" label="$2" page parsed status reason stream_url stream_result stream_code stream_size
  page="$(curl -s --compressed --max-time 15 \
    -H 'Content-Type: application/json' \
    -H 'User-Agent: com.google.android.youtube/20.10.38 (Linux; U; Android 14) gzip' \
    -H 'X-YouTube-Client-Name: 3' \
    -H 'X-YouTube-Client-Version: 20.10.38' \
    --data '{"context":{"client":{"clientName":"ANDROID","clientVersion":"20.10.38","androidSdkVersion":34,"hl":"en","gl":"US"}},"videoId":"aqz-KE-bpKQ"}' \
    -x "socks5h://127.0.0.1:$port" \
    'https://www.youtube.com/youtubei/v1/player?prettyPrint=false' 2>/dev/null || true)"
  if [ -z "$page" ]; then
    TEST_FAIL=1; yellow "[$label] YouTube安卓端: 无响应,不能判断是否被标记"
    return 0
  fi
  parsed="$(printf '%s' "$page" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    print(""); print(""); print(""); raise SystemExit
p = d.get("playabilityStatus") or {}
formats = (d.get("streamingData") or {}).get("adaptiveFormats") or []
url = next((f.get("url", "") for f in formats if f.get("url")), "")
print(p.get("status", ""))
print((p.get("reason", "") or "").replace(chr(10), " "))
print(url)
' 2>/dev/null || true)"
  status="$(printf '%s
' "$parsed" | sed -n '1p')"
  reason="$(printf '%s
' "$parsed" | sed -n '2p')"
  stream_url="$(printf '%s
' "$parsed" | sed -n '3p')"
  if printf '%s' "$reason" | grep -qi 'not a bot'; then
    TEST_FAIL=1; yellow "[$label] YouTube安卓端: 被要求登录确认不是机器人,此出口被标记"
    return 0
  fi
  if [ "$status" != "OK" ]; then
    if [ -n "$status" ]; then
      TEST_FAIL=1; yellow "[$label] YouTube安卓端: 播放状态 $status,不能确认可正常播放"
    else
      TEST_FAIL=1; yellow "[$label] YouTube安卓端: 未拿到播放状态,不能判断是否被标记"
    fi
    return 0
  fi
  if [ -z "$stream_url" ]; then
    TEST_FAIL=1; yellow "[$label] YouTube安卓端: 播放状态 OK,但未拿到视频流地址,不能确认可播放"
    return 0
  fi
  stream_result="$(curl -sL -o /dev/null -w '%{http_code} %{size_download}' --max-time 15 \
    -H 'User-Agent: com.google.android.youtube/20.10.38 (Linux; U; Android 14) gzip' \
    -r "0-$((65536 + RANDOM % 65536))" -x "socks5h://127.0.0.1:$port" "$stream_url" 2>/dev/null || true)"
  stream_code="${stream_result%% *}"
  stream_size="${stream_result##* }"
  if { [ "$stream_code" = "200" ] || [ "$stream_code" = "206" ]; } && [ "${stream_size:-0}" -gt 0 ] 2>/dev/null; then
    green "[$label] YouTube安卓端: 可正常播放 (未登录,已取到 ${stream_size} 字节视频流)"
  else
    TEST_FAIL=1; yellow "[$label] YouTube安卓端: 播放状态 OK,但视频流获取失败 (HTTP ${stream_code:-无响应})"
  fi
}



test_egress() { # 只测 YouTube 安卓端
  TEST_FAIL=0
  TEST_IPV6="$(fetch_current_ipv6)"
  info "[WireGuard通道] IPv6出口: ${TEST_IPV6:-获取失败}"
  youtube_test "$FIXED_PORT" "WireGuard通道"
  [ -n "$TEST_IPV6" ]
}

check_fixed_channel() { # 接入/重新注册后自检:双栈都应拿到出口
  local ip v6 try
  for try in 1 2; do
    ip="$(curl -s --max-time 8 --socks5-hostname "127.0.0.1:$FIXED_PORT" https://api64.ipify.org 2>/dev/null || true)"
    v6="$(fetch_current_ipv6)"
    [ -n "$ip" ] && [ -n "$v6" ] && { TEST_IPV6="$v6"; return 0; }
    sleep 2
  done
  return 1
}

# ---------- 配置自动接入 ----------
validate_core_config() { # $1=singbox|xray $2=配置文件;返回 0 通过/跳过,1 校验失败
  local core="$1" cfg="$2" bin=""
  bin="$(detect_running_binary "$core" "$cfg" || true)"
  if [ "$core" = "singbox" ]; then
    [ -z "$bin" ] && command -v sing-box >/dev/null 2>&1 && bin="$(command -v sing-box)"
    [ -z "$bin" ] && [ -x "$ROUTER_BIN" ] && bin="$ROUTER_BIN"
    if [ -n "$bin" ]; then
      "$bin" check -c "$cfg" || return 1
      green "配置校验通过: $cfg"
    else
      yellow "配置已写入(未经核心校验): $cfg"
    fi
  else
    [ -z "$bin" ] && command -v xray >/dev/null 2>&1 && bin="$(command -v xray)"
    if [ -n "$bin" ]; then
      "$bin" run -test -config "$cfg" >/dev/null 2>&1 || "$bin" -test -config "$cfg" >/dev/null 2>&1 \
        || return 1
      green "配置校验通过: $cfg"
    else
      yellow "配置已写入(未经核心校验): $cfg"
    fi
  fi
  return 0
}

# patch_config <singbox|xray> <config_path> <domains|all>
patch_config() {
  local core="$1" cfg="$2" scope="$3"
  [ -f "$cfg" ] || { red "配置文件不存在: $cfg"; return 1; }
  local backup="$cfg.bak-warp-wireguard-$(date +%Y%m%d%H%M%S)-$$"
  cp -a "$cfg" "$backup" || { red "备份失败: $cfg"; return 1; }
  info "已备份: $backup"

  if ! CORE="$core" CFG="$cfg" SCOPE="$scope" FIXED_PORT="$FIXED_PORT" \
       DOMAINS="$UNLOCK_DOMAINS" python3 - <<'PYEOF'
import json, os, sys

core = os.environ["CORE"]; cfg_path = os.environ["CFG"]
scope = os.environ["SCOPE"]; fixed_port = int(os.environ["FIXED_PORT"])
domains = os.environ["DOMAINS"].split()
FIXED_TAG = "warp-wireguard-fixed"
OLD_TAGS = ("warp-masque-v4", "warp-masque-dual", "warp-masque-v6", "warp-masque-family")
REMOVE_TAGS = OLD_TAGS + (FIXED_TAG,)

try:
    with open(cfg_path, encoding="utf-8") as f:
        cfg = json.load(f)
except Exception as e:
    print(f"配置不是标准 JSON(可能带注释),脚本不敢自动改: {e}", file=sys.stderr)
    sys.exit(2)

if core == "singbox":
    outbounds = cfg.setdefault("outbounds", [])
    # 清掉旧 MASQUE 出站和本脚本旧出站,避免旧规则截流;不动 MASQUE 通道服务本身
    outbounds[:] = [o for o in outbounds if o.get("tag") not in REMOVE_TAGS]
    if not any(o.get("tag") == "direct" for o in outbounds):
        outbounds.append({"type": "direct", "tag": "direct"})
    outbounds.append({"type": "socks", "tag": FIXED_TAG,
                      "server": "127.0.0.1", "server_port": fixed_port, "version": "5"})
    route = cfg.setdefault("route", {})
    rules = route.setdefault("rules", [])
    rules[:] = [r for r in rules if r.get("outbound") not in REMOVE_TAGS]
    rules[:] = [r for r in rules if r not in (
        {"ip_version": 4, "outbound": "direct"},
        {"domain_suffix": domains, "ip_version": 4, "outbound": "direct"},
        {"network": "udp", "port": [53], "outbound": "direct"},
        {"action": "resolve", "strategy": "prefer_ipv6"})]
    idx = 0
    while idx < len(rules) and rules[idx].get("action") in ("sniff", "hijack-dns", "resolve"):
        idx += 1
    if scope == "all":
        # final 只是兜底:排在前面的 direct / agsbx 自带 warp-out 等旧规则会先截流,
        # 让流量绕过 40005(直连露 VPS 原 IP,或走共享 warp-out),必须清掉。
        # 只保留前置动作、私网直连和无 outbound 的动作规则。
        def keep_rule(r):
            if r.get("action") in ("sniff", "hijack-dns", "resolve", "reject"):
                return True
            if r.get("ip_is_private") is True and r.get("outbound") == "direct":
                return True
            return "outbound" not in r
        rules[:] = [r for r in rules if keep_rule(r)]
        if not any(r.get("ip_is_private") is True and r.get("outbound") == "direct" for r in rules):
            rules.insert(idx, {"ip_is_private": True, "outbound": "direct"})
        route["final"] = FIXED_TAG
    else:
        if route.get("final") in REMOVE_TAGS:
            route["final"] = "direct"
        rules.insert(idx, {"domain_suffix": domains, "outbound": FIXED_TAG})
else:  # xray
    outbounds = cfg.setdefault("outbounds", [])
    outbounds[:] = [o for o in outbounds if o.get("tag") not in REMOVE_TAGS]
    if not any(o.get("tag") == "direct" for o in outbounds):
        outbounds.append({"tag": "direct", "protocol": "freedom"})
    outbounds.append({"tag": FIXED_TAG, "protocol": "socks",
                      "settings": {"servers": [{"address": "127.0.0.1", "port": fixed_port}]}})
    routing = cfg.setdefault("routing", {})
    rules = routing.setdefault("rules", [])
    rules[:] = [r for r in rules if r.get("outboundTag") not in REMOVE_TAGS]
    rules[:] = [r for r in rules if r not in (
        {"type": "field", "ip": ["0.0.0.0/0"], "outboundTag": "direct"},
        {"type": "field", "domain": ["domain:" + d for d in domains],
         "ip": ["0.0.0.0/0"], "outboundTag": "direct"},
        {"type": "field", "network": "udp", "port": "53", "outboundTag": "direct"})]
    idx = 0
    while idx < len(rules) and (rules[idx].get("outboundTag") == "api"
                                or "api" in (rules[idx].get("inboundTag") or [])):
        idx += 1
    if routing.get("domainStrategy") == "IPOnDemand":
        routing["domainStrategy"] = "AsIs"
    if scope == "all":
        private_rule = {"type": "field",
                        "ip": ["127.0.0.0/8", "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "::1/128"],
                        "outboundTag": "direct"}
        if private_rule in rules:
            rules.remove(private_rule)
        rules.insert(idx, private_rule)
        rules.insert(idx + 1, {"type": "field", "network": "tcp,udp", "outboundTag": FIXED_TAG})
    else:
        rules.insert(idx, {"type": "field",
                           "domain": ["domain:" + d for d in domains],
                           "outboundTag": FIXED_TAG})

with open(cfg_path, "w", encoding="utf-8") as f:
    json.dump(cfg, f, ensure_ascii=False, indent=2)
    f.write("\n")
print("配置已写入")
PYEOF
  then
    red "写入配置失败,已还原备份"
    cp -a "$backup" "$cfg"
    return 1
  fi

  if ! validate_core_config "$core" "$cfg"; then
    red "配置校验失败,已自动还原备份: $backup"
    cp -a "$backup" "$cfg"
    return 1
  fi
  return 0
}

core_exe_match() { # $1=singbox|xray $2=进程名(basename)
  if [ "$1" = "singbox" ]; then
    case "$2" in sing-box*) return 0 ;; *) return 1 ;; esac
  else
    case "$2" in xray*|v2ray*) return 0 ;; *) return 1 ;; esac
  fi
}

is_router_exe() {
  case "$1" in */warp-wireguard/*|*/warp-masque/*) return 0 ;; *) return 1 ;; esac
}

detect_running_config() { # $1=singbox|xray,从正在运行的进程命令行里找配置
  local core="$1" d exe base cfg dir cwd a i
  local -a args=()
  for d in /proc/[0-9]*; do
    [ -r "$d/cmdline" ] || continue
    args=()
    mapfile -d '' -t args < "$d/cmdline" 2>/dev/null || continue
    [ "${#args[@]}" -gt 0 ] || continue
    exe="${args[0]}"; base="${exe##*/}"
    core_exe_match "$core" "$base" || continue
    is_router_exe "$exe" && continue
    cfg=""; dir=""
    for ((i=1; i<${#args[@]}; i++)); do
      a="${args[$i]}"
      case "$a" in
        -c|-config|--config) cfg="${args[$((i+1))]:-}" ;;
        -c=*|-config=*|--config=*) cfg="${a#*=}" ;;
        -C|--config-dir) dir="${args[$((i+1))]:-}" ;;
        -C=*|--config-dir=*) dir="${a#*=}" ;;
      esac
    done
    cwd="$(readlink "$d/cwd" 2>/dev/null || true)"
    if [ -n "$cfg" ]; then
      case "$cfg" in /*) ;; *) [ -n "$cwd" ] && cfg="$cwd/$cfg" ;; esac
      case "$cfg" in */warp-wireguard/*|*/warp-masque/*) continue ;; esac
      [ -f "$cfg" ] && { printf '%s' "$cfg"; return 0; }
    fi
    if [ -n "$dir" ]; then
      case "$dir" in /*) ;; *) [ -n "$cwd" ] && dir="$cwd/$dir" ;; esac
      local name
      for name in config.json sb.json xray.json; do
        [ -f "$dir/$name" ] && { printf '%s' "$dir/$name"; return 0; }
      done
    fi
  done
  return 1
}

detect_running_binary() { # $1=singbox|xray $2=配置文件路径
  local core="$1" cfg="${2:-}" d exe base a hit real
  local -a args=()
  for d in /proc/[0-9]*; do
    [ -r "$d/cmdline" ] || continue
    args=()
    mapfile -d '' -t args < "$d/cmdline" 2>/dev/null || continue
    [ "${#args[@]}" -gt 0 ] || continue
    exe="${args[0]}"; base="${exe##*/}"
    is_router_exe "$exe" && continue
    hit=0
    if [ -n "$cfg" ]; then
      for a in "${args[@]}"; do [ "$a" = "$cfg" ] && { hit=1; break; }; done
    fi
    [ "$hit" = "1" ] || core_exe_match "$core" "$base" || continue
    real="$(readlink "$d/exe" 2>/dev/null || true)"
    [ -n "$real" ] && [ -x "$real" ] && { printf '%s' "$real"; return 0; }
    [ -x "$exe" ] && { printf '%s' "$exe"; return 0; }
  done
  return 1
}

detect_running_service() { # $1=singbox|xray,从运行进程的 cgroup 里找 systemd 服务名
  local core="$1" d exe base svc
  local -a args=()
  for d in /proc/[0-9]*; do
    [ -r "$d/cmdline" ] && [ -r "$d/cgroup" ] || continue
    args=()
    mapfile -d '' -t args < "$d/cmdline" 2>/dev/null || continue
    [ "${#args[@]}" -gt 0 ] || continue
    exe="${args[0]}"; base="${exe##*/}"
    core_exe_match "$core" "$base" || continue
    is_router_exe "$exe" && continue
    svc="$(grep -oE '[A-Za-z0-9_.@-]+\.service' "$d/cgroup" 2>/dev/null \
      | grep -vE '^(warp-wireguard-router|warp-masque-router)\.service$' | head -n 1)"
    [ -n "$svc" ] && { printf '%s' "${svc%.service}"; return 0; }
  done
  return 1
}

detect_config() { # $1=singbox|xray,先查运行进程,再查常见路径
  local found
  found="$(detect_running_config "$1" || true)"
  [ -n "$found" ] && { printf '%s' "$found"; return 0; }
  local candidates=()
  if [ "$1" = "singbox" ]; then
    candidates=(/etc/sing-box/config.json /usr/local/etc/sing-box/config.json \
                "$HOME/sing-box/config.json" /etc/s-box/sb.json \
                /root/agsbx/sb.json "$HOME/agsbx/sb.json")
  else
    candidates=(/usr/local/etc/xray/config.json /etc/xray/config.json \
                /usr/local/x-ui/bin/config.json /etc/v2ray/config.json \
                /root/agsbx/xr.json "$HOME/agsbx/xr.json")
  fi
  local c
  for c in "${candidates[@]}"; do
    [ -f "$c" ] && { printf '%s' "$c"; return 0; }
  done
  return 1
}

restart_core_service() { # $1=singbox|xray $2=auto 时不询问直接重启
  local svc=""
  svc="$(detect_running_service "$1" || true)"
  if [ -n "$svc" ]; then
    :
  elif [ "$1" = "singbox" ]; then
    systemctl list-unit-files 2>/dev/null | grep -q '^sing-box\.service' && svc=sing-box
  else
    if systemctl list-unit-files 2>/dev/null | grep -q '^xray\.service'; then svc=xray
    elif systemctl list-unit-files 2>/dev/null | grep -q '^v2ray\.service'; then svc=v2ray; fi
  fi
  if [ -n "$svc" ]; then
    if [ "${2:-}" = "auto" ] || confirm "重启 $svc 服务使配置生效?"; then
      systemctl restart "$svc" && green "$svc 已重启" || red "$svc 重启失败: journalctl -u $svc -n 50"
    fi
  else
    yellow "未检测到对应的 systemd 服务,请手动重启你的节点核心"
  fi
}

check_channel_before_patch() { # 接入前先测 WireGuard 通道,坏通道默认不接入
  if check_fixed_channel; then
    green "WireGuard 通道 127.0.0.1:$FIXED_PORT 测试通过,IPv6 出口: $TEST_IPV6"
    return 0
  fi
  red "WireGuard 通道 127.0.0.1:$FIXED_PORT 测试失败:拿不到完整双栈出口,先不接入,节点配置保持原样。"
  yellow "可先选菜单 4 测试 WireGuard 通道,或选菜单 1 重新安装/注册通道。"
  confirm_no "仍要把节点接入这个通道吗?"
}

patch_flow() { # $1=singbox|xray $2=quick 时快捷接入:全部流量+自动重启
  local core="$1" label cfg scope
  [ "$core" = "singbox" ] && label="sing-box" || label="Xray"

  if [ "$core" = "xray" ] && systemctl is-active --quiet x-ui 2>/dev/null; then
    yellow "检测到 3x-ui 面板正在运行:面板会覆盖手动改的 config.json。"
    yellow "请改在面板里操作:Xray 设置 -> 出站规则添加 socks 出站 127.0.0.1:$FIXED_PORT,再在路由规则里指向它。"
    confirm "仍然要脚本直接改配置文件吗?" || return 0
  fi

  cfg="$(detect_config "$core" || true)"
  if [ -n "$cfg" ]; then
    green "已自动检测到 $label 配置: $cfg"
  else
    yellow "未自动检测到 $label 配置(进程未运行或路径不常见)"
    cfg="$(ask "请输入 $label 配置文件路径" "")"
  fi
  [ -n "$cfg" ] || { red "未提供配置文件路径,跳过"; return 1; }

  if [ "${2:-}" = "quick" ]; then
    scope=all
    info "$label 快捷接入:WireGuard 出口 (127.0.0.1:$FIXED_PORT) + 全部流量"
  else
    info "选择套 WireGuard WARP 的范围:"
    info "  1) 只套解锁域名 (Google/ChatGPT/Netflix 等)"
    info "  2) 全部流量都套 WireGuard WARP"
    case "$(ask "请输入序号" "1")" in
      2) scope=all ;;
      *) scope=domains ;;
    esac
  fi

  ensure_router_running || { yellow "已跳过 $label 接入,配置未改动。"; return 1; }
  check_channel_before_patch || { yellow "已跳过 $label 接入,配置未改动。"; return 1; }
  if [ "${2:-}" = "quick" ]; then
    patch_config "$core" "$cfg" "$scope" && restart_core_service "$core" auto
  else
    patch_config "$core" "$cfg" "$scope" && restart_core_service "$core"
  fi
}

unpatch_config() { # $1=singbox|xray $2=配置文件路径:只删本脚本接入,恢复直连
  local core="$1" cfg="$2"
  [ -f "$cfg" ] || { red "配置文件不存在: $cfg"; return 1; }
  local backup="$cfg.bak-unwarp-wireguard-$(date +%Y%m%d%H%M%S)-$$"
  cp -a "$cfg" "$backup" && green "已备份: $backup" || { red "备份失败: $cfg"; return 1; }
  if ! CORE="$core" CFG="$cfg" python3 - <<'PYEOF'
import json, os, sys
core, cfg_path = os.environ["CORE"], os.environ["CFG"]
FIXED_TAG = "warp-wireguard-fixed"
try:
    with open(cfg_path, encoding="utf-8") as f:
        cfg = json.load(f)
except Exception as e:
    print(f"配置不是标准 JSON(可能带注释),脚本无法自动修改: {e}", file=sys.stderr)
    sys.exit(1)

cfg["outbounds"] = [o for o in cfg.get("outbounds", []) if o.get("tag") != FIXED_TAG]
if core == "singbox":
    route = cfg.setdefault("route", {})
    route["rules"] = [r for r in route.get("rules", []) if r.get("outbound") != FIXED_TAG]
    if route.get("final") == FIXED_TAG:
        route["final"] = "direct"
else:
    routing = cfg.setdefault("routing", {})
    routing["rules"] = [r for r in routing.get("rules", []) if r.get("outboundTag") != FIXED_TAG]

with open(cfg_path, "w", encoding="utf-8") as f:
    json.dump(cfg, f, ensure_ascii=False, indent=2)
    f.write("\n")
print("本脚本 WARP 接入已移除,恢复直连")
PYEOF
  then
    red "修改配置失败,已还原备份"
    cp -a "$backup" "$cfg"
    return 1
  fi

  if ! validate_core_config "$core" "$cfg"; then
    red "配置校验失败,已自动还原备份: $backup"
    cp -a "$backup" "$cfg"
    return 1
  fi
  green "已恢复 VPS 原出口: $cfg"
  return 0
}

unpatch_flow() { # $1=singbox|xray $2=auto 时自动重启
  local core="$1" label cfg
  [ "$core" = "singbox" ] && label="sing-box" || label="Xray"
  cfg="$(detect_config "$core" || true)"
  if [ -n "$cfg" ]; then
    green "已自动检测到 $label 配置: $cfg"
  else
    yellow "未自动检测到 $label 配置(进程未运行或路径不常见)"
    cfg="$(ask "请输入 $label 配置文件路径" "")"
  fi
  [ -n "$cfg" ] || { red "未提供配置文件路径,跳过"; return 1; }
  if unpatch_config "$core" "$cfg"; then
    restart_core_service "$core" "${2:-}"
  else
    return 1
  fi
}

install_all() {
  confirm_no "开始安装/注册 WireGuard WARP + 通道 127.0.0.1:$FIXED_PORT 吗? (已有账户会复用,不换账户;只安装,不接入节点)" \
    || { info "已取消安装,回到菜单"; return 0; }
  require_root_debian || return 1
  check_port || return 1
  ensure_state_dirs || return 1
  ensure_router_binary || return 1
  ensure_account || return 1
  write_router_config || return 1
  install_router_service || return 1
  install_ip_monitor
  test_egress || yellow "WireGuard 通道服务已启动,但本次出口测试未拿到完整结果,请选菜单 4 复测。"
  record_current_ipv6_unmarked "选项1安装/注册" "$TEST_IPV6"
  maybe_auto_reroll_or_finish
  echo
  green "安装完毕。节点尚未接入 WireGuard 通道,已回到菜单:选 2 逐项接入,或选 3 快捷接入;选 0 退出。"
}

restore_reregister_backup() { # $1=备份目录 $2=是否有旧账户 $3=原先是否有 router unit
  local backup_dir="$1" had_old="$2" had_unit="$3"
  rm -f "$ACCOUNT_FILE" "$PROFILE_FILE" "$ROUTER_CONFIG"
  if [ "$had_old" = "1" ]; then
    [ -f "$backup_dir/wgcf-account.toml" ] && { cp -a "$backup_dir/wgcf-account.toml" "$ACCOUNT_FILE" || return 1; }
    [ -f "$backup_dir/wgcf-profile.conf" ] && { cp -a "$backup_dir/wgcf-profile.conf" "$PROFILE_FILE" || return 1; }
    if [ -f "$backup_dir/router.json" ]; then
      cp -a "$backup_dir/router.json" "$ROUTER_CONFIG" || return 1
    elif [ -f "$ACCOUNT_FILE" ] && [ -f "$PROFILE_FILE" ]; then
      write_router_config || return 1
    fi
    secure_credential_files
    if [ "$had_unit" = "1" ]; then
      install_router_service || return 1
    fi
  else
    systemctl disable --now "$ROUTER_SERVICE" >/dev/null 2>&1 || true
    rm -f "$SYSTEMD_DIR/$ROUTER_SERVICE.service"
    systemctl daemon-reload >/dev/null 2>&1 || true
  fi
}

reregister_warp() {
  require_root_debian || return 1
  yellow "重新注册会换一个新的 WireGuard 账户和隧道 IPv6 地址,新地址不保证干净。"
  yellow "如果当前出口可用,不建议重新注册;频繁注册可能被 Cloudflare 限速。"
  confirm_no "确定要重新注册 WireGuard WARP 账户换账户吗?" \
    || { info "已取消,当前账户保持不变"; return 0; }
  check_port || return 1
  ensure_state_dirs || return 1
  ensure_router_binary || return 1
  download_wgcf || return 1

  local backup_dir had_old=0 had_unit=0
  backup_dir="$STATE_DIR/backup-$(date +%Y%m%d%H%M%S)"
  mkdir -p "$backup_dir" || return 1
  chmod 700 "$backup_dir"
  [ -f "$ACCOUNT_FILE" ] && cp -a "$ACCOUNT_FILE" "$backup_dir/wgcf-account.toml"
  [ -f "$PROFILE_FILE" ] && cp -a "$PROFILE_FILE" "$backup_dir/wgcf-profile.conf"
  [ -f "$ROUTER_CONFIG" ] && cp -a "$ROUTER_CONFIG" "$backup_dir/router.json"
  { [ -f "$ACCOUNT_FILE" ] || [ -f "$PROFILE_FILE" ] || [ -f "$ROUTER_CONFIG" ]; } && had_old=1
  [ -f "$SYSTEMD_DIR/$ROUTER_SERVICE.service" ] && had_unit=1
  chmod 600 "$backup_dir"/* 2>/dev/null || true
  info "旧账户/配置已备份到 $backup_dir。"

  rm -f "$ACCOUNT_FILE" "$PROFILE_FILE"
  if ! register_new_account || ! write_router_config || ! install_router_service || ! check_fixed_channel; then
    red "重新注册或新通道自检失败,正在恢复旧账户..."
    if restore_reregister_backup "$backup_dir" "$had_old" "$had_unit"; then
      if [ "$had_old" = "1" ]; then
        yellow "已恢复旧账户并重启 WireGuard 通道,旧账户继续使用。"
      else
        yellow "原先没有旧账户,已清理失败的新账户和通道服务。"
      fi
    else
      red "恢复旧账户失败,请检查 $backup_dir 和 journalctl -u $ROUTER_SERVICE -n 50。"
    fi
    return 1
  fi

  install_ip_monitor
  test_egress || yellow "新 WireGuard 通道已通过双栈自检,但 YouTube/出口测试未拿到完整结果,请选菜单 4 复测。"
  record_current_ipv6_unmarked "选项6重新注册" "$TEST_IPV6"
  maybe_auto_reroll_or_finish
  green "重新注册完成。节点配置不用改,通道端口不变;旧账户备份保留在 $backup_dir。"
}

auto_reroll_reconnect() { # 选项1等效:同账户重启隧道换 IP
  systemctl restart "$ROUTER_SERVICE" >/dev/null 2>&1 || return 1
  sleep 2
  systemctl is-active --quiet "$ROUTER_SERVICE" 2>/dev/null
}
auto_reroll_reregister() { # 选项6等效:备份旧账户后注册新账户(无确认),失败恢复旧账户
  check_port >/dev/null 2>&1 || true
  ensure_state_dirs || return 1
  ensure_router_binary >/dev/null 2>&1 || return 1
  download_wgcf >/dev/null 2>&1 || return 1
  local backup_dir had_old=0 had_unit=0
  backup_dir="$STATE_DIR/backup-$(date +%Y%m%d%H%M%S)-reroll"
  mkdir -p "$backup_dir" || return 1
  chmod 700 "$backup_dir"
  [ -f "$ACCOUNT_FILE" ] && cp -a "$ACCOUNT_FILE" "$backup_dir/wgcf-account.toml"
  [ -f "$PROFILE_FILE" ] && cp -a "$PROFILE_FILE" "$backup_dir/wgcf-profile.conf"
  [ -f "$ROUTER_CONFIG" ] && cp -a "$ROUTER_CONFIG" "$backup_dir/router.json"
  { [ -f "$ACCOUNT_FILE" ] || [ -f "$PROFILE_FILE" ] || [ -f "$ROUTER_CONFIG" ]; } && had_old=1
  [ -f "$SYSTEMD_DIR/$ROUTER_SERVICE.service" ] && had_unit=1
  chmod 600 "$backup_dir"/* 2>/dev/null || true
  rm -f "$ACCOUNT_FILE" "$PROFILE_FILE"
  if ! register_new_account >/dev/null 2>&1 || ! write_router_config >/dev/null 2>&1 \
     || ! install_router_service >/dev/null 2>&1 || ! check_fixed_channel; then
    restore_reregister_backup "$backup_dir" "$had_old" "$had_unit" >/dev/null 2>&1 || true
    return 1
  fi
  return 0
}
auto_reroll_locked() { # 检测风险后自动刷:每账户重连最多30次,共3个账户90次;通过即停
  [ "${AUTO_REROLLING:-0}" = "1" ] && return 0
  require_root_debian || return 0
  mkdir -p "$STATE_DIR" "$SHARED_STATE_DIR" 2>/dev/null || return 0
  # 跨脚本锁:同机 MASQUE 与 WireGuard 可能共用同一 NAT 出口,两个脚本同时刷会互相抢 IP 和节点,只让一个刷
  if command -v flock >/dev/null 2>&1; then
    exec 8>"$SHARED_STATE_DIR/reroll.lock" 2>/dev/null || return 0
    if ! flock -n 8 2>/dev/null; then
      yellow "另一个 WARP 脚本正在刷 IP,本次不重复刷,也不抢节点。"
      return 0
    fi
  fi
  SHARED_REROLL_LOCK_HELD=1
  exec 9>"$STATE_DIR/reroll.lock" 2>/dev/null || return 0
  flock 9 2>/dev/null || true
  # 后台触发时先复测:另一个脚本可能刚刷到通过的 IP,别把干净 IP 又刷走
  if [ "${WARP_AUTO_REROLL:-0}" = "1" ]; then
    test_egress; update_last_result
    if [ "${TEST_FAIL:-1}" = "0" ]; then
      green "复测已通过(可能另一个脚本刚刷好),不重复刷 IP。"
      return 0
    fi
  fi
  AUTO_REROLLING=1
  local round attempt total=0
  yellow "检测风险,开始自动刷 IP:每账户重连最多 30 次,共 3 个账户最多 90 次,检测通过即停。"
  for round in 1 2 3; do
    if [ "$round" -gt 1 ]; then
      info "自动刷 IP:第 $round 个账户,重新注册..."
      if auto_reroll_reregister; then
        test_egress; update_last_result
        if [ "${TEST_FAIL:-1}" = "0" ]; then
          green "自动刷 IP 成功,新出口检测通过,停止刷 IP。"
          AUTO_REROLLING=0; record_current_ipv6_unmarked "刷IP完成" "${TEST_IPV6:-}"; reroll_finish; return 0
        fi
      else
        yellow "自动刷 IP:重新注册失败(可能被限速),已恢复旧账户,继续尝试重连。"
      fi
    fi
    for attempt in $(seq 1 30); do
      total=$((total+1))
      info "自动刷 IP:第 $total/90 次重连(账户 $round,第 $attempt/30 次)..."
      auto_reroll_reconnect || yellow "本次重连失败,继续下一次。"
      sleep 3
      test_egress; update_last_result
      if [ "${TEST_FAIL:-1}" = "0" ]; then
        green "自动刷 IP 成功,新出口检测通过,停止刷 IP。"
        AUTO_REROLLING=0; record_current_ipv6_unmarked "刷IP完成" "${TEST_IPV6:-}"; reroll_finish; return 0
      fi
    done
  done
  printf 'risk-exhausted\n' > "$STATE_DIR/last-result.txt" 2>/dev/null || true
  yellow "自动刷 IP 90 次仍未检测通过,放弃,保留现有 IP。下次从检测通过变检测风险时再自动刷。"
  AUTO_REROLLING=0; record_current_ipv6_unmarked "刷IP完成" "${TEST_IPV6:-}"; reroll_finish
  return 0
}
auto_reroll() { ( auto_reroll_locked ); } # 子 shell 执行,刷完自动释放跨脚本锁和本脚本锁
reroll_finish_locked() { # 刷 IP 结束(成功或放弃)后直接执行选项3:双核心全部流量接入本通道并重启
  sync_last_ipv6
  info "自动刷 IP 结束,执行选项 3 快捷接入(sing-box + Xray 全部流量)..."
  patch_flow singbox quick </dev/null || true
  patch_flow xray quick </dev/null || true
}
reroll_finish() { # 另一个脚本刷 IP 时不抢节点;自己刷 IP 时已持有跨脚本锁,直接执行
  if [ "${SHARED_REROLL_LOCK_HELD:-0}" = "1" ]; then reroll_finish_locked; return 0; fi
  (
    mkdir -p "$SHARED_STATE_DIR" 2>/dev/null || exit 0
    if command -v flock >/dev/null 2>&1; then
      exec 8>"$SHARED_STATE_DIR/reroll.lock" 2>/dev/null || exit 0
      if ! flock -n 8 2>/dev/null; then
        yellow "另一个 WARP 脚本正在刷 IP,本次不执行选项 3 抢节点。"
        exit 0
      fi
    fi
    reroll_finish_locked
  )
}
toggle_pause() { # 菜单9:暂停/恢复本脚本后台监测+自动刷IP(通道本身不停)
  require_root_debian || return 0
  mkdir -p "$STATE_DIR" 2>/dev/null || return 0
  if [ -f "$STATE_DIR/paused" ]; then
    rm -f "$STATE_DIR/paused"
    green "已恢复:后台监测和自动刷 IP 重新工作。"
  else
    : > "$STATE_DIR/paused"
    yellow "已暂停休息:后台不再监测跳 IP、不再自动刷 IP、不抢节点。通道本身保持运行,手动选 1/4/6 仍可测,选菜单 4 开始刷。"
  fi
}
maybe_auto_reroll_or_finish() { # 选项1/6:通过直接执行选项3,风险自动刷(暂停时都不做)
  [ -f "$STATE_DIR/paused" ] && { yellow "本脚本已暂停(休息中),不自动刷 IP、不执行选项 3。选菜单 4 开始刷。"; return 0; }
  if [ "${TEST_FAIL:-1}" = "0" ]; then reroll_finish; else auto_reroll; fi
}
maybe_auto_reroll() {
  [ -f "$STATE_DIR/paused" ] && { yellow "本脚本已暂停(休息中),不自动刷 IP。选菜单 4 开始刷。"; return 0; }
  [ "${TEST_FAIL:-1}" = "0" ] && return 0
  [ "${AUTO_REROLLING:-0}" = "1" ] && return 0
  auto_reroll
}

uninstall_all() {
  require_root_debian || return 1
  local core label cfg
  for core in singbox xray; do
    [ "$core" = "singbox" ] && label="sing-box" || label="Xray"
    cfg="$(detect_config "$core" || true)"
    if [ -n "$cfg" ] && [ -f "$cfg" ] && grep -q "warp-wireguard-fixed" "$cfg"; then
      info "检测到 $label 配置接了本脚本 WireGuard 通道 ($cfg),先解除接入..."
      if unpatch_config "$core" "$cfg"; then
        restart_core_service "$core" auto
      else
        yellow "$label 配置解除失败,已保留原配置;卸载后请用备份文件还原并重启核心"
      fi
    fi
  done
  remove_ip_monitor
  systemctl disable --now "$ROUTER_SERVICE" >/dev/null 2>&1 || true
  rm -f "$SYSTEMD_DIR/$ROUTER_SERVICE.service"
  systemctl daemon-reload >/dev/null 2>&1 || true
  remove_shortcut
  green "已停掉 WireGuard 通道服务,节点已恢复 VPS 原出口;MASQUE 通道未受影响。"
  if confirm_no "同时删除本地 WireGuard 账户凭据吗? (删除后账户无法恢复;历史记录保留)"; then
    rm -f "$ACCOUNT_FILE" "$PROFILE_FILE" "$ROUTER_CONFIG"
    rm -rf "$STATE_DIR"/backup-*
    green "本地账户凭据已删除,IPv6 历史记录保留在 $IP_HISTORY_FILE。"
  else
    secure_credential_files
    info "本地账户凭据保留在 $STATE_DIR,以后选菜单 1 可复用同一账户。"
  fi
}

main_menu() {
  install_shortcut
  install_ip_monitor
  while true; do
  echo "==============================================="
  echo "  WireGuard WARP 通道脚本"
  echo "  WireGuard 通道: 127.0.0.1:$FIXED_PORT (双栈,优先 IPv6)"
  echo "  可与 MASQUE 40001-40004 并存,节点接入时任选"
  echo "==============================================="
  echo "  1) 安装/注册 WireGuard WARP + 通道 (只安装,不接入节点;已有账户复用)"
  echo "  2) 逐项接入 sing-box/Xray (只选范围:解锁域名/全部流量)"
  echo "  3) 快捷接入 (sing-box + Xray 全部流量走 WireGuard 通道,自动重启)"
  if [ -f "$STATE_DIR/paused" ]; then echo "  4) 开始刷 (当前:已暂停)"; else echo "  4) 暂停刷 (当前:刷 IP 工作中)"; fi
  echo "  5) 卸载 (自动先解除本脚本接入,再停 WireGuard 通道)"
  echo "  6) 重新注册 WireGuard 账户"
  echo "  7) 解除本脚本节点接入,恢复直连 (保留 WireGuard 通道)"
  echo "  8) 查看 IPv6 记录 (先测 YouTube 并记录,风险自动刷;最近 50 条)"
  echo "  0) 退出"
  case "$(ask "请输入序号" "1")" in
    1) install_all ;;
    2)
      require_root_debian && {
        confirm "接入 sing-box 配置吗?" && patch_flow singbox
        confirm "接入 Xray 配置吗?" && patch_flow xray
      }
      ;;
    3)
      require_root_debian && {
        patch_flow singbox quick
        patch_flow xray quick
      }
      ;;
    4) toggle_pause ;;
    5) uninstall_all ;;
    6) reregister_warp ;;
    7)
      require_root_debian && {
        confirm "解除 sing-box 的本脚本接入吗?" && unpatch_flow singbox
        confirm "解除 Xray 的本脚本接入吗?" && unpatch_flow xray
      }
      ;;
    8) test_egress; record_current_ipv6_unmarked "选项8查看记录" "$TEST_IPV6"; maybe_auto_reroll; show_ip_history ;;
    0) info "已退出"; break ;;
    *) yellow "无效序号,请重新选择" ;;
  esac
  echo
  done
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  if [ "${WARP_AUTO_REROLL:-0}" = "1" ]; then
    auto_reroll
  else
    main_menu
  fi
fi
