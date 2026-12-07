#!/usr/bin/env bash
#
# Codeg Fork One-Click Linux VPS Installer
# Repository: https://github.com/Wangbaofushuai/codeg
#
# Usage:
#   curl -fsSL https://raw.githubusercontent.com/Wangbaofushuai/codeg/main/scripts/vps-install.sh | bash
#
# Options (via flags or env):
#   --port <PORT>          Listen port (default: 3080)
#   --host <HOST>          Bind address: 0.0.0.0 (public) or 127.0.0.1 (local)
#   --token <TOKEN>        Access password / CODEG_TOKEN (default: random 32-char)
#   --data-dir <PATH>      Data directory (default: /var/lib/codeg)
#   --user <USER>          Linux user for systemd service (default: root)
#   --version <vX.Y.Z>     Install specific release tag (default: latest)
#   --repo <OWNER/REPO>    GitHub repository (default: Wangbaofushuai/codeg)
#   --non-interactive, -y  Accept defaults without interactive prompts
#   --help                 Show usage
#

set -euo pipefail

REPO="${CODEG_REPO:-Wangbaofushuai/codeg}"
INSTALL_DIR="${CODEG_INSTALL_DIR:-/usr/local/bin}"
SHARE_DIR="${CODEG_SHARE_DIR:-/usr/local/share/codeg}"
WEB_DIR="${CODEG_STATIC_DIR:-${SHARE_DIR}/web}"
ENV_DIR="${CODEG_ENV_DIR:-/etc/codeg}"
ENV_FILE="${CODEG_ENV_FILE:-${ENV_DIR}/codeg.env}"
SERVICE_NAME="${CODEG_SERVICE_NAME:-codeg}"
SYSTEMD_UNIT="${CODEG_SYSTEMD_UNIT:-/etc/systemd/system/${SERVICE_NAME}.service}"

PORT="${CODEG_PORT:-}"
HOST="${CODEG_HOST:-}"
TOKEN="${CODEG_TOKEN:-}"
DATA_DIR="${CODEG_DATA_DIR:-}"
SERVICE_USER="${CODEG_SERVICE_USER:-root}"
VERSION="${CODEG_VERSION:-}"
NON_INTERACTIVE=0

# ── ANSI colors ──

if [ -t 1 ] && [ "${NO_COLOR:-}" = "" ]; then
  C_RESET='\033[0m'
  C_BOLD='\033[1m'
  C_RED='\033[31m'
  C_GREEN='\033[32m'
  C_YELLOW='\033[33m'
  C_CYAN='\033[36m'
else
  C_RESET='' C_BOLD='' C_RED='' C_GREEN='' C_YELLOW='' C_CYAN=''
fi

info() { printf "%b[INFO]%b %s\n" "$C_CYAN" "$C_RESET" "$*"; }
ok()   { printf "%b[ OK ]%b %s\n" "$C_GREEN" "$C_RESET" "$*"; }
warn() { printf "%b[WARN]%b %s\n" "$C_YELLOW" "$C_RESET" "$*"; }
err()  { printf "%b[ERR ]%b %s\n" "$C_RED" "$C_RESET" "$*" >&2; }

# ── Parse arguments ──

while [[ $# -gt 0 ]]; do
  case "$1" in
    --port)            PORT="$2"; shift 2 ;;
    --host)            HOST="$2"; shift 2 ;;
    --token)           TOKEN="$2"; shift 2 ;;
    --data-dir)        DATA_DIR="$2"; shift 2 ;;
    --user)            SERVICE_USER="$2"; shift 2 ;;
    --version)         VERSION="$2"; shift 2 ;;
    --repo)            REPO="$2"; shift 2 ;;
    -y|--non-interactive) NON_INTERACTIVE=1; shift ;;
    -h|--help)
      sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *) err "未知参数: $1"; exit 1 ;;
  esac
done

# ── Preflight checks ──

if [ "$(uname -s)" != "Linux" ]; then
  err "本一键脚本仅支持 Linux VPS（检测到: $(uname -s)）。"
  exit 1
fi

ARCH="$(uname -m)"
case "$ARCH" in
  x86_64|amd64)  ARCH_SUFFIX="x64" ;;
  aarch64|arm64) ARCH_SUFFIX="arm64" ;;
  *) err "不支持的 CPU 架构: ${ARCH}"; exit 1 ;;
esac
ARTIFACT="codeg-server-linux-${ARCH_SUFFIX}"

if [ "$(id -u 2>/dev/null || echo 1)" != "0" ]; then
  err "请以 root 权限运行本一键安装脚本（例如: sudo bash 或先执行 sudo -i）。"
  exit 1
fi

for cmd in curl tar; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    err "缺少必需工具: ${cmd}，请先安装后再重试。"
    exit 1
  fi
done

if ! id "$SERVICE_USER" >/dev/null 2>&1; then
  err "指定的运行用户不存在: ${SERVICE_USER}"
  exit 1
fi

# ── Prompt helpers (safe under `curl ... | bash`) ──

can_prompt() {
  [ "$NON_INTERACTIVE" -eq 0 ] && { [ -t 0 ] || (: </dev/tty) 2>/dev/null; }
}

prompt_read() {
  local var_name="$1"
  local prompt_text="$2"
  local default_val="${3:-}"
  local input=""
  if can_prompt; then
    if [ -t 0 ]; then
      printf "%s" "$prompt_text"
      IFS= read -r input || true
    elif (: </dev/tty) 2>/dev/null; then
      printf "%s" "$prompt_text" > /dev/tty
      IFS= read -r input < /dev/tty || true
    else
      printf "%s" "$prompt_text"
      IFS= read -r input || true
    fi
  fi
  input="${input%$'\r'}"
  # Trim leading/trailing spaces to avoid accidental whitespace in port/token
  input="$(printf '%s' "$input" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
  if [ -z "$input" ]; then
    input="$default_val"
  fi
  printf -v "$var_name" '%s' "$input"
}

dir_free_mb() {
  local d="$1"
  while [ -n "$d" ] && [ "$d" != "/" ] && [ ! -d "$d" ]; do
    d="$(dirname "$d")"
  done
  [ -d "$d" ] || return 1
  df -Pm "$d" 2>/dev/null | awk 'NR==2 {print $4}'
}

# Pick a disk-backed temporary base with enough space (avoids small /tmp tmpfs on low-RAM VPS).
pick_tmp_dir() {
  local need_mb="${1:-350}"
  local extra_dir="${2:-}"
  local candidates=()
  [ -n "${TMPDIR:-}" ] && candidates+=("$TMPDIR")
  candidates+=("/var/tmp")
  [ -n "$extra_dir" ] && candidates+=("$extra_dir")
  candidates+=("/var/cache" "/root" "/tmp")

  local cand avail target
  for cand in "${candidates[@]}"; do
    [ -n "$cand" ] || continue
    avail="$(dir_free_mb "$cand" || echo 0)"
    case "$avail" in ''|*[!0-9]*) avail=0 ;; esac
    if [ "$avail" -ge "$need_mb" ]; then
      if [ ! -d "$cand" ]; then
        mkdir -p "$cand" 2>/dev/null || continue
      fi
      if target="$(mktemp -d "${cand%/}/codeg-install.XXXXXX" 2>/dev/null)"; then
        echo "$target"
        return 0
      fi
    fi
  done

  err "没有找到可用空间 >= ${need_mb}MB 的临时解压目录（常见原因: /tmp 内存盘太小或硬盘剩余空间不足）。"
  err "当前磁盘空间概况:"
  df -h / /tmp /var/tmp 2>/dev/null >&2 || true
  return 1
}

generate_token() {
  if command -v openssl >/dev/null 2>&1; then
    openssl rand -hex 16
  elif [ -r /dev/urandom ]; then
    od -An -N16 -tx1 /dev/urandom | tr -d ' \n'
  else
    date +%s%N | sha256sum | cut -c1-32
  fi
}

validate_port() {
  local p="$1"
  case "$p" in
    ''|*[!0-9]*) return 1 ;;
  esac
  [ "$p" -ge 1 ] && [ "$p" -le 65535 ]
}

is_port_in_use() {
  local p="$1"
  if command -v ss >/dev/null 2>&1; then
    ss -tlnH 2>/dev/null | awk '{print $4}' | grep -Eq "(:|\\])${p}\$"
  elif command -v netstat >/dev/null 2>&1; then
    netstat -tln 2>/dev/null | awk '{print $4}' | grep -Eq "(:|\\])${p}\$"
  else
    return 1
  fi
}

get_local_ip() {
  local ip=""
  if command -v hostname >/dev/null 2>&1; then
    ip="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"
  fi
  if [ -z "$ip" ] && command -v ip >/dev/null 2>&1; then
    ip="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i=1;i<=NF;i++) if ($i=="src") {print $(i+1); exit}}' || true)"
  fi
  echo "${ip:-127.0.0.1}"
}

resolve_user_home() {
  local user="$1"
  local home=""
  if command -v getent >/dev/null 2>&1; then
    home="$(getent passwd "$user" 2>/dev/null | cut -d: -f6 || true)"
  fi
  if [ -z "$home" ] && [ -r /etc/passwd ]; then
    home="$(awk -F: -v u="$user" '$1==u {print $6; exit}' /etc/passwd 2>/dev/null || true)"
  fi
  [ -n "$home" ] && [ -d "$home" ] && echo "$home" || echo "/root"
}

detect_firewall() {
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi "Status: active"; then
    echo "ufw"
  elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state 2>/dev/null | grep -qi "running"; then
    echo "firewalld"
  else
    echo "none"
  fi
}

get_public_ip() {
  local ip=""
  for url in "https://api.ipify.org" "https://ifconfig.me/ip" "https://icanhazip.com"; do
    ip=$(curl -fsS --connect-timeout 2 --max-time 3 "$url" 2>/dev/null | tr -d '[:space:]' || true)
    if printf '%s' "$ip" | grep -Eq '^[0-9]{1,3}(\.[0-9]{1,3}){3}$'; then
      echo "$ip"
      return 0
    fi
  done
  echo ""
}

# ── Banner & interactive setup ──

printf "\n"
printf "%b╔══════════════════════════════════════════════════════════╗%b\n" "$C_CYAN" "$C_RESET"
printf "%b║%b        %bCodeg Fork Linux VPS 一键部署安装程序%b              %b║%b\n" "$C_CYAN" "$C_RESET" "$C_BOLD" "$C_RESET" "$C_CYAN" "$C_RESET"
printf "%b╚══════════════════════════════════════════════════════════╝%b\n" "$C_CYAN" "$C_RESET"
printf "  来源仓库: https://github.com/%s\n" "$REPO"
printf "  目标架构: linux-%s\n\n" "$ARCH_SUFFIX"

# Load existing config values as defaults on re-install
if [ -f "$ENV_FILE" ]; then
  info "检测到已有配置 ${ENV_FILE}，将保留原配置作为默认值。"
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    case "$line" in ''|'#'*) continue ;; esac
    k="${line%%=*}"; v="${line#*=}"
    case "$k" in
      CODEG_PORT)     [ -z "$PORT" ]     && PORT="$v" ;;
      CODEG_HOST)     [ -z "$HOST" ]     && HOST="$v" ;;
      CODEG_TOKEN)    [ -z "$TOKEN" ]    && TOKEN="$v" ;;
      CODEG_DATA_DIR) [ -z "$DATA_DIR" ] && DATA_DIR="$v" ;;
    esac
  done < "$ENV_FILE"
fi

if [ -z "$PORT" ]; then
  prompt_read PORT "1. 请输入 Codeg 监听端口 [默认 3080]: " "3080"
fi
if ! validate_port "$PORT"; then
  err "端口号无效: ${PORT}"
  exit 1
fi
if [ ! -f "$ENV_FILE" ] && is_port_in_use "$PORT"; then
  warn "检测到端口 ${PORT} 当前已被其他进程占用！安装后若启动冲突，可用 cg port 修改端口。"
fi

if [ -z "$HOST" ]; then
  pub_ans=""
  prompt_read pub_ans "2. 是否开启公网访问 (0.0.0.0)？[Y/n，默认 Y]: " "Y"
  case "$pub_ans" in
    n|N|no|NO) HOST="127.0.0.1" ;;
    *) HOST="0.0.0.0" ;;
  esac
fi

if [ -z "$TOKEN" ]; then
  prompt_read TOKEN "3. 请设置面板入口密码 CODEG_TOKEN [留空自动生成强密码]: " ""
  if [ -z "$TOKEN" ]; then
    TOKEN="$(generate_token)"
  fi
fi

if [ -z "$DATA_DIR" ]; then
  prompt_read DATA_DIR "4. 请输入数据存储目录 [默认 /var/lib/codeg]: " "/var/lib/codeg"
fi

# ── Resolve latest release version ──

if [ -z "$VERSION" ]; then
  info "正在查询 https://github.com/${REPO} 最新版本..."
  MANIFEST_JSON=$(curl -fsSL --connect-timeout 15 --retry 2 "https://github.com/${REPO}/releases/latest/download/latest.json" 2>/dev/null || true)
  if [ -n "$MANIFEST_JSON" ]; then
    VERSION=$(printf '%s' "$MANIFEST_JSON" | grep -oE '"version"[[:space:]]*:[[:space:]]*"[^"]+"' | head -1 | cut -d'"' -f4)
  fi
  if [ -z "$VERSION" ]; then
    VERSION=$(curl -fsSL --connect-timeout 15 --retry 2 "https://api.github.com/repos/${REPO}/releases/latest" \
      | grep '"tag_name"' | head -1 | cut -d'"' -f4 || true)
  fi
  if [ -z "$VERSION" ]; then
    err "无法获取最新版本，请确认 https://github.com/${REPO}/releases 已发布 Release。"
    exit 1
  fi
fi

TAG="v${VERSION#v}"
BASE_URL="https://github.com/${REPO}/releases/download/${TAG}"
info "准备安装版本: ${TAG} (${ARTIFACT}.tar.gz)"

# ── Download & verify release archive ──

TMP_DIR="$(pick_tmp_dir 350 "$DATA_DIR")" || exit 1
trap 'rm -rf "${TMP_DIR:-}"' EXIT INT TERM
info "使用临时解压目录: ${TMP_DIR}"

info "下载安装包 ${BASE_URL}/${ARTIFACT}.tar.gz ..."
if ! curl -fSL --connect-timeout 15 --retry 2 --progress-bar -o "${TMP_DIR}/${ARTIFACT}.tar.gz" "${BASE_URL}/${ARTIFACT}.tar.gz"; then
  err "下载 ${ARTIFACT}.tar.gz 失败！"
  if [ "$ARCH_SUFFIX" = "arm64" ]; then
    err "提示: 当前 Fork Release 可能仅发布了 linux-x64 产物，请在仓库 Actions 中补充 arm64 构建。"
  fi
  exit 1
fi

if command -v sha256sum >/dev/null 2>&1 \
  && curl -fsSL --connect-timeout 15 --retry 2 -o "${TMP_DIR}/${ARTIFACT}.tar.gz.sha256" "${BASE_URL}/${ARTIFACT}.tar.gz.sha256" 2>/dev/null; then
  EXPECTED_SHA=$(awk '{print $1}' "${TMP_DIR}/${ARTIFACT}.tar.gz.sha256")
  ACTUAL_SHA=$(sha256sum "${TMP_DIR}/${ARTIFACT}.tar.gz" | awk '{print $1}')
  if [ -n "$EXPECTED_SHA" ] && [ "$EXPECTED_SHA" != "$ACTUAL_SHA" ]; then
    err "SHA256 校验不匹配！预期: ${EXPECTED_SHA}，实际: ${ACTUAL_SHA}"
    exit 1
  fi
  ok "安装包 SHA256 校验通过 (${ACTUAL_SHA:0:16}...)"
else
  warn "未检测到 .sha256 校验文件或 sha256sum，继续解压安装。"
fi

info "解压安装包..."
tar -xzf "${TMP_DIR}/${ARTIFACT}.tar.gz" -C "$TMP_DIR"
rm -f "${TMP_DIR}/${ARTIFACT}.tar.gz"
BUNDLE_ROOT="${TMP_DIR}/${ARTIFACT}"
[ -f "${BUNDLE_ROOT}/codeg-server" ] || BUNDLE_ROOT="$TMP_DIR"

if [ ! -f "${BUNDLE_ROOT}/codeg-server" ] || [ ! -f "${BUNDLE_ROOT}/codeg-mcp" ] || [ ! -d "${BUNDLE_ROOT}/web" ]; then
  err "安装包内容不完整（需要 codeg-server、codeg-mcp 与 web/ 目录）。"
  exit 1
fi

# ── Stop running service if upgrading ──

if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
  systemctl stop "$SERVICE_NAME" 2>/dev/null || true
fi

# ── Install binaries, web assets, and cg control CLI (atomic move saves disk peak) ──

mkdir -p "$INSTALL_DIR" "$SHARE_DIR" "$ENV_DIR" "$DATA_DIR"

install_bin_atomic() {
  local src="$1"
  local name="$2"
  local staged="${INSTALL_DIR}/.${name}.new"
  mv -f "$src" "$staged"
  chmod +x "$staged"
  mv -f "$staged" "${INSTALL_DIR}/${name}"
}

install_bin_atomic "${BUNDLE_ROOT}/codeg-server" "codeg-server"
install_bin_atomic "${BUNDLE_ROOT}/codeg-mcp" "codeg-mcp"

for opt_bin in codeg-cli codeg-computer-helper; do
  if [ -f "${BUNDLE_ROOT}/${opt_bin}" ]; then
    install_bin_atomic "${BUNDLE_ROOT}/${opt_bin}" "${opt_bin}"
  fi
done

rm -rf "${WEB_DIR}.new"
mv -f "${BUNDLE_ROOT}/web" "${WEB_DIR}.new"
rm -rf "$WEB_DIR"
mv -f "${WEB_DIR}.new" "$WEB_DIR"

# Install `cg` control terminal (prefer local sibling when executed from repo checkout)
SCRIPT_DIR=""
if [ -n "${BASH_SOURCE[0]:-}" ] && [ -f "${BASH_SOURCE[0]}" ]; then
  SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fi
CG_STAGED="${INSTALL_DIR}/.cg.new"
if [ -n "$SCRIPT_DIR" ] && [ -f "${SCRIPT_DIR}/cg.sh" ]; then
  cp -f "${SCRIPT_DIR}/cg.sh" "$CG_STAGED"
else
  info "安装控制台管理工具 cg..."
  if ! curl -fsSL --connect-timeout 15 --retry 2 -o "$CG_STAGED" "https://raw.githubusercontent.com/${REPO}/main/scripts/cg.sh"; then
    rm -f "$CG_STAGED"
    err "下载 cg 控制脚本失败。"
    exit 1
  fi
fi
if ! head -1 "$CG_STAGED" | grep -q '^#!/usr/bin/env bash'; then
  rm -f "$CG_STAGED"
  err "下载的 cg 脚本内容异常，请稍后重试。"
  exit 1
fi
chmod +x "$CG_STAGED"
mv -f "$CG_STAGED" "${INSTALL_DIR}/cg"
ok "已安装二进制与控制终端: ${INSTALL_DIR}/codeg-server, ${INSTALL_DIR}/codeg-mcp, ${INSTALL_DIR}/cg"

# ── Write configuration (/etc/codeg/codeg.env, chmod 600) ──

SERVICE_HOME="$(resolve_user_home "$SERVICE_USER")"

TMP_ENV="$(mktemp "${ENV_DIR}/.codeg.env.XXXXXX")"
chmod 600 "$TMP_ENV"
cat > "$TMP_ENV" <<EOF
# Codeg Server configuration (managed by cg)
CODEG_REPO=${REPO}
CODEG_HOST=${HOST}
CODEG_PORT=${PORT}
CODEG_TOKEN=${TOKEN}
CODEG_DATA_DIR=${DATA_DIR}
CODEG_STATIC_DIR=${WEB_DIR}
CODEG_INSTALL_DIR=${INSTALL_DIR}
CODEG_SHARE_DIR=${SHARE_DIR}
CODEG_SERVICE_USER=${SERVICE_USER}
CODEG_SERVICE_HOME=${SERVICE_HOME}
EOF
mv -f "$TMP_ENV" "$ENV_FILE"
chmod 600 "$ENV_FILE"
if [ "$SERVICE_USER" != "root" ]; then
  chown "${SERVICE_USER}:${SERVICE_USER}" "$ENV_FILE"
  chown -R "${SERVICE_USER}:${SERVICE_USER}" "$DATA_DIR" "$SHARE_DIR"
fi
ok "已写入受保护配置文件: ${ENV_FILE} (600)"

# ── Configure & start systemd service ──

if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
  cat > "$SYSTEMD_UNIT" <<EOF
[Unit]
Description=Codeg Multi-Agent Coding Workspace Server
Documentation=https://github.com/${REPO}
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${SERVICE_USER}
Environment=CODEG_ENV_FILE=${ENV_FILE}
ExecStart=${INSTALL_DIR}/cg _serve
Restart=on-failure
RestartSec=3
LimitNOFILE=65536
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
EOF

  systemctl daemon-reload
  systemctl enable "$SERVICE_NAME" >/dev/null
  systemctl restart "$SERVICE_NAME"

  info "等待 Codeg 服务就绪..."
  READY=0
  for _ in $(seq 1 25); do
    if systemctl is-failed --quiet "$SERVICE_NAME" 2>/dev/null; then
      break
    fi
    CODE=$(curl -s -o /dev/null -w "%{http_code}" "http://127.0.0.1:${PORT}/" 2>/dev/null || echo "000")
    if [ "$CODE" = "200" ] || [ "$CODE" = "302" ] || [ "$CODE" = "307" ]; then
      READY=1
      break
    fi
    sleep 1
  done
  if [ "$READY" -eq 1 ]; then
    ok "systemd 服务 (${SERVICE_NAME}) 已启动并健康响应！"
  else
    warn "systemd 服务未在 25 秒内就绪，最近 10 行启动日志如下："
    journalctl -u "$SERVICE_NAME" -n 10 --no-pager 2>/dev/null || true
    warn "可用 cg logs 查看完整日志。"
  fi
else
  warn "当前环境未运行 systemd（例如 Docker 容器），已跳过服务注册；可手动执行: cg _serve"
fi

# ── Optional firewall configuration when public access is enabled ──

if [ "$HOST" = "0.0.0.0" ] || [ "$HOST" = "::" ]; then
  FW="$(detect_firewall)"
  if [ "$FW" != "none" ]; then
    fw_ans=""
    prompt_read fw_ans "检测到防火墙 (${FW}) 已启用，是否立即放行端口 ${PORT}/tcp？[Y/n，默认 Y]: " "Y"
    case "$fw_ans" in
      n|N|no|NO) info "已跳过防火墙放行。" ;;
      *)
        if [ "$FW" = "ufw" ]; then
          ufw allow "${PORT}/tcp" comment "Codeg Server" >/dev/null
        elif [ "$FW" = "firewalld" ]; then
          firewall-cmd --permanent --add-port="${PORT}/tcp" >/dev/null
          firewall-cmd --reload >/dev/null
        fi
        ok "已通过 ${FW} 放行 ${PORT}/tcp"
        ;;
    esac
  fi
fi

# ── Print 1Panel-style installation summary ──

PUB_IP="$(get_public_ip)"
LOCAL_IP="$(get_local_ip)"

printf "\n"
printf "%b╔══════════════════════════════════════════════════════════╗%b\n" "$C_GREEN" "$C_RESET"
printf "%b║%b             %bCodeg 安装成功，欢迎使用！%b                    %b║%b\n" "$C_GREEN" "$C_RESET" "$C_BOLD" "$C_RESET" "$C_GREEN" "$C_RESET"
printf "%b╚══════════════════════════════════════════════════════════╝%b\n" "$C_GREEN" "$C_RESET"
if [ "$HOST" = "0.0.0.0" ] || [ "$HOST" = "::" ]; then
  if [ -n "$PUB_IP" ]; then
    printf "  外网访问地址 : %bhttp://%s:%s%b\n" "$C_BOLD$C_CYAN" "$PUB_IP" "$PORT" "$C_RESET"
  else
    printf "  外网访问地址 : %bhttp://<你的VPS公网IP>:%s%b\n" "$C_BOLD$C_CYAN" "$PORT" "$C_RESET"
  fi
  printf "  内网访问地址 : http://%s:%s\n" "$LOCAL_IP" "$PORT"
else
  printf "  本机访问地址 : %bhttp://127.0.0.1:%s%b (公网访问未开启)\n" "$C_BOLD$C_YELLOW" "$PORT" "$C_RESET"
  printf "  SSH 隧道命令 : ssh -L %s:127.0.0.1:%s %s@%s\n" "$PORT" "$PORT" "$SERVICE_USER" "${PUB_IP:-<你的VPS公网IP>}"
  printf "  开启公网命令 : cg public on\n"
fi
printf "  面板入口密码 : %b%s%b\n" "$C_BOLD$C_GREEN" "$TOKEN" "$C_RESET"
printf "  数据存储目录 : %s\n" "$DATA_DIR"
printf "  配置文件路径 : %s\n" "$ENV_FILE"
printf "\n"
printf "  %b控制终端命令 : 输入 %bcg%b 即可随时呼出交互式控制面板%b\n" "$C_BOLD" "$C_CYAN" "$C_RESET$C_BOLD" "$C_RESET"
printf "  常用快捷命令 : cg status | cg restart | cg update | cg public on/off | cg password | cg uninstall\n"
printf "  提示: 如使用云服务器，请确认云厂商安全组已放行 TCP %s 端口。\n\n" "$PORT"
