#!/usr/bin/env bash
#
# Codeg Linux VPS Control Terminal (`cg`)
# Repository: https://github.com/Wangbaofushuai/codeg
#
# Interactive management CLI (similar to 1pctl) for Codeg Server on Linux VPS.
# Supports both interactive menu (`cg`) and direct subcommands (`cg status`,
# `cg start`, `cg stop`, `cg restart`, `cg logs`, `cg info`, `cg update`,
# `cg public on|off`, `cg port <PORT>`, `cg password [TOKEN|--random]`,
# `cg firewall`, `cg uninstall`).
#

set -euo pipefail

# ── Paths & defaults (overridable for sandbox testing) ──

CODEG_ENV_FILE="${CODEG_ENV_FILE:-/etc/codeg/codeg.env}"
CODEG_SERVICE_NAME="${CODEG_SERVICE_NAME:-codeg}"
CODEG_SYSTEMD_UNIT="${CODEG_SYSTEMD_UNIT:-/etc/systemd/system/${CODEG_SERVICE_NAME}.service}"
CODEG_DEFAULT_REPO="Wangbaofushuai/codeg"
CODEG_DEFAULT_INSTALL_DIR="/usr/local/bin"
CODEG_DEFAULT_SHARE_DIR="/usr/local/share/codeg"
CODEG_DEFAULT_DATA_DIR="/var/lib/codeg"

# ── ANSI colors ──

if [ -t 1 ] && [ "${NO_COLOR:-}" = "" ]; then
  C_RESET='\033[0m'
  C_BOLD='\033[1m'
  C_DIM='\033[2m'
  C_RED='\033[31m'
  C_GREEN='\033[32m'
  C_YELLOW='\033[33m'
  C_BLUE='\033[34m'
  C_CYAN='\033[36m'
else
  C_RESET='' C_BOLD='' C_DIM='' C_RED='' C_GREEN='' C_YELLOW='' C_BLUE='' C_CYAN=''
fi

info()  { printf "%b[INFO]%b %s\n"  "$C_CYAN"   "$C_RESET" "$*"; }
ok()    { printf "%b[ OK ]%b %s\n"  "$C_GREEN"  "$C_RESET" "$*"; }
warn()  { printf "%b[WARN]%b %s\n"  "$C_YELLOW" "$C_RESET" "$*"; }
err()   { printf "%b[ERR ]%b %s\n"  "$C_RED"    "$C_RESET" "$*" >&2; }

# ── Privilege helpers ──

IS_ROOT=0
[ "$(id -u 2>/dev/null || echo 1)" = "0" ] && IS_ROOT=1

require_root() {
  if [ "$IS_ROOT" -eq 1 ]; then
    return 0
  fi
  if command -v sudo >/dev/null 2>&1; then
    err "该操作需要 root 权限，请使用: sudo cg $*"
  else
    err "该操作需要 root 权限，请切换到 root 后重试。"
  fi
  exit 1
}

# ── Env config loading & persistence ──

CODEG_REPO="$CODEG_DEFAULT_REPO"
CODEG_HOST="0.0.0.0"
CODEG_PORT="3080"
CODEG_TOKEN=""
CODEG_DATA_DIR="$CODEG_DEFAULT_DATA_DIR"
CODEG_STATIC_DIR="${CODEG_DEFAULT_SHARE_DIR}/web"
CODEG_INSTALL_DIR="$CODEG_DEFAULT_INSTALL_DIR"
CODEG_SHARE_DIR="$CODEG_DEFAULT_SHARE_DIR"
CODEG_SERVICE_USER="root"
CODEG_SERVICE_HOME="/root"

load_config() {
  if [ -f "$CODEG_ENV_FILE" ]; then
    local line key val
    while IFS= read -r line || [ -n "$line" ]; do
      line="${line%$'\r'}"
      case "$line" in
        ''|'#'*) continue ;;
      esac
      key="${line%%=*}"
      val="${line#*=}"
      # Only unwrap matching surrounding quotes (preserves literal quotes in tokens)
      case "$val" in
        \"*\") val="${val#\"}"; val="${val%\"}" ;;
        \'*\') val="${val#\'}"; val="${val%\'}" ;;
      esac
      case "$key" in
        CODEG_REPO)         CODEG_REPO="$val" ;;
        CODEG_HOST)         CODEG_HOST="$val" ;;
        CODEG_PORT)         CODEG_PORT="$val" ;;
        CODEG_TOKEN)        CODEG_TOKEN="$val" ;;
        CODEG_DATA_DIR)     CODEG_DATA_DIR="$val" ;;
        CODEG_STATIC_DIR)   CODEG_STATIC_DIR="$val" ;;
        CODEG_INSTALL_DIR)  CODEG_INSTALL_DIR="$val" ;;
        CODEG_SHARE_DIR)    CODEG_SHARE_DIR="$val" ;;
        CODEG_SERVICE_USER) CODEG_SERVICE_USER="$val" ;;
        CODEG_SERVICE_HOME) CODEG_SERVICE_HOME="$val" ;;
      esac
    done < "$CODEG_ENV_FILE"
  fi
}

save_config() {
  local env_dir tmp_file
  env_dir="$(dirname "$CODEG_ENV_FILE")"
  mkdir -p "$env_dir"
  tmp_file="$(mktemp "${env_dir}/.codeg.env.XXXXXX")"
  chmod 600 "$tmp_file"
  cat > "$tmp_file" <<EOF
# Codeg Server configuration (managed by cg)
CODEG_REPO=${CODEG_REPO}
CODEG_HOST=${CODEG_HOST}
CODEG_PORT=${CODEG_PORT}
CODEG_TOKEN=${CODEG_TOKEN}
CODEG_DATA_DIR=${CODEG_DATA_DIR}
CODEG_STATIC_DIR=${CODEG_STATIC_DIR}
CODEG_INSTALL_DIR=${CODEG_INSTALL_DIR}
CODEG_SHARE_DIR=${CODEG_SHARE_DIR}
CODEG_SERVICE_USER=${CODEG_SERVICE_USER}
CODEG_SERVICE_HOME=${CODEG_SERVICE_HOME}
EOF
  mv -f "$tmp_file" "$CODEG_ENV_FILE"
  chmod 600 "$CODEG_ENV_FILE"
  if [ -n "$CODEG_SERVICE_USER" ] && [ "$CODEG_SERVICE_USER" != "root" ]; then
    chown "${CODEG_SERVICE_USER}:${CODEG_SERVICE_USER}" "$CODEG_ENV_FILE" 2>/dev/null || true
  fi
}

# ── Utility helpers ──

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

has_systemd() {
  command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]
}

get_installed_version() {
  local bin="${CODEG_INSTALL_DIR}/codeg-server"
  if [ ! -x "$bin" ]; then
    echo "未安装"
    return 0
  fi
  local ver=""
  ver=$(timeout 3 "$bin" --version 2>/dev/null | head -1 | awk '{print $NF}' || true)
  if [ -z "$ver" ]; then
    echo "未知"
  else
    echo "$ver"
  fi
}

is_managed_process_running() {
  local target_bin="${CODEG_INSTALL_DIR}/codeg-server"
  local pid exe
  for pid in /proc/[0-9]*; do
    [ -L "${pid}/exe" ] || continue
    exe="$(readlink -f "${pid}/exe" 2>/dev/null || true)"
    case "$exe" in
      "$target_bin"|"${target_bin} (deleted)") return 0 ;;
    esac
  done
  return 1
}

get_service_state() {
  if has_systemd && [ -f "$CODEG_SYSTEMD_UNIT" ]; then
    if systemctl is-active --quiet "$CODEG_SERVICE_NAME" 2>/dev/null; then
      echo "running"
    else
      echo "stopped"
    fi
  elif is_managed_process_running; then
    echo "running (non-systemd)"
  else
    echo "stopped"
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

mask_token() {
  local t="$1"
  local len="${#t}"
  if [ "$len" -le 8 ]; then
    echo "********"
  else
    echo "${t:0:4}****${t: -4}"
  fi
}

prompt_read() {
  local var_name="$1"
  local prompt_text="$2"
  local default_val="${3:-}"
  local input=""
  if [ -t 0 ]; then
    printf "%s" "$prompt_text"
    IFS= read -r input || true
  elif [ "${CODEG_FORCE_STDIN:-0}" != "1" ] && (: </dev/tty) 2>/dev/null; then
    printf "%s" "$prompt_text" > /dev/tty
    IFS= read -r input < /dev/tty || true
  else
    printf "%s" "$prompt_text"
    IFS= read -r input || true
  fi
  input="${input%$'\r'}"
  input="$(printf '%s' "$input" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
  if [ -z "$input" ] && [ -n "$default_val" ]; then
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
      if target="$(mktemp -d "${cand%/}/codeg-update.XXXXXX" 2>/dev/null)"; then
        echo "$target"
        return 0
      fi
    fi
  done

  err "没有找到可用空间 >= ${need_mb}MB 的临时解压目录（/tmp 可能为小容量内存盘或硬盘空间不足）。"
  df -h / /tmp /var/tmp 2>/dev/null >&2 || true
  return 1
}

stop_managed_processes() {
  local target_bin pid exe
  for target_bin in "${CODEG_INSTALL_DIR}/codeg-server" "${CODEG_INSTALL_DIR}/codeg-mcp"; do
    for pid in /proc/[0-9]*; do
      [ -L "${pid}/exe" ] || continue
      exe="$(readlink -f "${pid}/exe" 2>/dev/null || true)"
      case "$exe" in
        "$target_bin"|"${target_bin} (deleted)")
          kill -TERM "${pid#/proc/}" 2>/dev/null || true
          ;;
      esac
    done
  done
}

confirm_yes_no() {
  local question="$1"
  local default_ans="${2:-y}"
  local hint="[Y/n]"
  [ "$default_ans" = "n" ] && hint="[y/N]"
  local ans=""
  prompt_read ans "${question} ${hint}: " "$default_ans"
  case "$ans" in
    y|Y|yes|YES) return 0 ;;
    *) return 1 ;;
  esac
}

detect_arch_artifact() {
  local os arch platform arch_suffix
  os="$(uname -s)"
  arch="$(uname -m)"
  case "$os" in
    Linux) platform="linux" ;;
    *) err "当前仅支持 Linux VPS（检测到: $os）"; return 1 ;;
  esac
  case "$arch" in
    x86_64|amd64)  arch_suffix="x64" ;;
    aarch64|arm64) arch_suffix="arm64" ;;
    *) err "不支持的 CPU 架构: $arch"; return 1 ;;
  esac
  echo "codeg-server-${platform}-${arch_suffix}"
}

# ── Firewall detection & operations (ufw / firewalld) ──

detect_firewall() {
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi "Status: active"; then
    echo "ufw"
  elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state 2>/dev/null | grep -qi "running"; then
    echo "firewalld"
  else
    echo "none"
  fi
}

firewall_open_port() {
  local port="$1"
  local fw
  fw="$(detect_firewall)"
  case "$fw" in
    ufw)
      ufw allow "${port}/tcp" comment "Codeg Server" >/dev/null
      ok "已通过 ufw 放行 ${port}/tcp"
      ;;
    firewalld)
      firewall-cmd --permanent --add-port="${port}/tcp" >/dev/null
      firewall-cmd --reload >/dev/null
      ok "已通过 firewalld 放行 ${port}/tcp"
      ;;
    *)
      info "未检测到已启用的 ufw / firewalld（如使用云厂商安全组，请手动放行 ${port}/tcp）。"
      ;;
  esac
}

firewall_close_port() {
  local port="$1"
  local fw
  fw="$(detect_firewall)"
  case "$fw" in
    ufw)
      ufw delete allow "${port}/tcp" >/dev/null 2>&1 || true
      ok "已从 ufw 移除 ${port}/tcp 规则"
      ;;
    firewalld)
      firewall-cmd --permanent --remove-port="${port}/tcp" >/dev/null 2>&1 || true
      firewall-cmd --reload >/dev/null 2>&1 || true
      ok "已从 firewalld 移除 ${port}/tcp 规则"
      ;;
    *)
      info "未检测到已启用的 ufw / firewalld。"
      ;;
  esac
}

maybe_sync_firewall() {
  local action="$1"  # open | close
  local port="$2"
  local fw
  fw="$(detect_firewall)"
  if [ "$fw" = "none" ]; then
    if [ "$action" = "open" ]; then
      info "未检测到本机 ufw/firewalld 启用；如果 VPS 有云端安全组，请记得放行 ${port}/tcp。"
    fi
    return 0
  fi

  if [ "$action" = "open" ]; then
    if confirm_yes_no "检测到系统防火墙 (${fw}) 已启用，是否自动放行端口 ${port}/tcp?" "y"; then
      firewall_open_port "$port"
    fi
  else
    if confirm_yes_no "检测到系统防火墙 (${fw}) 已启用，是否顺便关闭端口 ${port}/tcp?" "n"; then
      firewall_close_port "$port"
    fi
  fi
}

# ── Runtime launcher helper (invoked by systemd) ──

build_enriched_path() {
  local home_dir="$1"
  local extra=""
  local dirs=(
    "${home_dir}/.local/bin"
    "${home_dir}/.cargo/bin"
    "${home_dir}/.bun/bin"
    "${home_dir}/.deno/bin"
    "${home_dir}/.volta/bin"
    "${home_dir}/.mise/shims"
    "${home_dir}/.local/share/mise/shims"
    "${home_dir}/.asdf/shims"
    "${home_dir}/.npm-global/bin"
    "${home_dir}/.codeg/npm-global/bin"
  )
  # Pick newest nvm Node version if present
  if [ -d "${home_dir}/.nvm/versions/node" ]; then
    local nvm_latest=""
    nvm_latest=$(ls -1 "${home_dir}/.nvm/versions/node" 2>/dev/null | sort -V | tail -n 1 || true)
    if [ -n "$nvm_latest" ] && [ -d "${home_dir}/.nvm/versions/node/${nvm_latest}/bin" ]; then
      dirs=("${home_dir}/.nvm/versions/node/${nvm_latest}/bin" "${dirs[@]}")
    fi
  fi
  local d
  for d in "${dirs[@]}"; do
    if [ -d "$d" ]; then
      extra="${extra:+${extra}:}${d}"
    fi
  done
  if [ -n "$extra" ]; then
    echo "${extra}:${PATH:-/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin}"
  else
    echo "${PATH:-/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin}"
  fi
}

cmd_serve() {
  load_config
  export HOME="${CODEG_SERVICE_HOME:-${HOME:-/root}}"
  export PATH="$(build_enriched_path "$HOME")"
  export CODEG_HOST CODEG_PORT CODEG_TOKEN CODEG_DATA_DIR CODEG_STATIC_DIR
  mkdir -p "$CODEG_DATA_DIR"
  exec "${CODEG_INSTALL_DIR}/codeg-server" --supervise
}

# ── Service lifecycle commands ──

wait_for_health() {
  local port="$1"
  local i code
  for i in $(seq 1 25); do
    if has_systemd && [ -f "$CODEG_SYSTEMD_UNIT" ] && systemctl is-failed --quiet "$CODEG_SERVICE_NAME" 2>/dev/null; then
      return 1
    fi
    code=$(curl -s -o /dev/null -w "%{http_code}" "http://127.0.0.1:${port}/" 2>/dev/null || echo "000")
    if [ "$code" = "200" ] || [ "$code" = "302" ] || [ "$code" = "307" ]; then
      return 0
    fi
    sleep 1
  done
  return 1
}

cmd_start() {
  require_root "start"
  load_config
  if has_systemd && [ -f "$CODEG_SYSTEMD_UNIT" ]; then
    systemctl start "$CODEG_SERVICE_NAME"
    if wait_for_health "$CODEG_PORT"; then
      ok "Codeg 服务已启动 (${CODEG_HOST}:${CODEG_PORT})"
    else
      warn "服务未在 25 秒内通过健康检查，最近 10 行日志："
      journalctl -u "$CODEG_SERVICE_NAME" -n 10 --no-pager 2>/dev/null || true
      warn "可用 cg logs 查看完整日志。"
    fi
  else
    err "未找到 systemd 服务 (${CODEG_SYSTEMD_UNIT})，请先运行 vps-install.sh 安装。"
    return 1
  fi
}

cmd_stop() {
  require_root "stop"
  load_config
  if has_systemd && [ -f "$CODEG_SYSTEMD_UNIT" ]; then
    systemctl stop "$CODEG_SERVICE_NAME"
    ok "Codeg 服务已停止。"
  else
    stop_managed_processes
    ok "已发送停止信号给受管 codeg-server。"
  fi
}

cmd_restart() {
  require_root "restart"
  load_config
  if has_systemd && [ -f "$CODEG_SYSTEMD_UNIT" ]; then
    systemctl restart "$CODEG_SERVICE_NAME"
    if wait_for_health "$CODEG_PORT"; then
      ok "Codeg 服务已重启并就绪 (${CODEG_HOST}:${CODEG_PORT})"
    else
      warn "服务重启后未在 25 秒内就绪，最近 10 行日志："
      journalctl -u "$CODEG_SERVICE_NAME" -n 10 --no-pager 2>/dev/null || true
      warn "请执行 cg logs 排查。"
    fi
  else
    err "未找到 systemd 服务 (${CODEG_SYSTEMD_UNIT})。"
    return 1
  fi
}

cmd_status() {
  load_config
  local state ver fw pub_status
  state="$(get_service_state)"
  ver="$(get_installed_version)"
  fw="$(detect_firewall)"
  if [ "$CODEG_HOST" = "0.0.0.0" ] || [ "$CODEG_HOST" = "::" ]; then
    pub_status="${C_GREEN}已开启 (${CODEG_HOST})${C_RESET}"
  else
    pub_status="${C_YELLOW}仅本机 (${CODEG_HOST})${C_RESET}"
  fi

  printf "\n%b══════ Codeg 服务状态 ══════%b\n" "$C_BOLD$C_CYAN" "$C_RESET"
  printf "  版本信息 : %s\n" "$ver"
  printf "  运行状态 : %s\n" "$state"
  printf "  监听端口 : %s\n" "$CODEG_PORT"
  printf "  公网访问 : %b\n" "$pub_status"
  printf "  数据目录 : %s\n" "$CODEG_DATA_DIR"
  printf "  配置文件 : %s\n" "$CODEG_ENV_FILE"
  printf "  系统防火墙: %s\n" "$fw"
  printf "  更新仓库 : https://github.com/%s\n\n" "$CODEG_REPO"

  if has_systemd && [ -f "$CODEG_SYSTEMD_UNIT" ]; then
    systemctl status "$CODEG_SERVICE_NAME" --no-pager -l 2>/dev/null | head -n 12 || true
  fi
}

cmd_info() {
  load_config
  local show_full="${1:-}"
  local pub_ip local_ip token_display
  pub_ip="$(get_public_ip)"
  local_ip="$(get_local_ip)"
  if [ "$show_full" = "--show-token" ] || [ "$show_full" = "-s" ]; then
    token_display="${CODEG_TOKEN:-<未配置>}"
  else
    token_display="$(mask_token "${CODEG_TOKEN:-}") (查看完整密码: cg info --show-token)"
  fi

  printf "\n%b══════ Codeg 面板访问信息 ══════%b\n" "$C_BOLD$C_CYAN" "$C_RESET"
  if [ "$CODEG_HOST" = "0.0.0.0" ] || [ "$CODEG_HOST" = "::" ]; then
    if [ -n "$pub_ip" ]; then
      printf "  公网地址 : %bhttp://%s:%s%b\n" "$C_GREEN" "$pub_ip" "$CODEG_PORT" "$C_RESET"
    else
      printf "  公网地址 : %bhttp://<你的VPS公网IP>:%s%b\n" "$C_GREEN" "$CODEG_PORT" "$C_RESET"
    fi
    printf "  内网地址 : http://%s:%s\n" "$local_ip" "$CODEG_PORT"
  else
    printf "  访问地址 : %bhttp://127.0.0.1:%s%b (公网访问已关闭，仅本机/SSH隧道可访)\n" "$C_YELLOW" "$CODEG_PORT" "$C_RESET"
    printf "  SSH 隧道 : ssh -L %s:127.0.0.1:%s root@%s\n" "$CODEG_PORT" "$CODEG_PORT" "${pub_ip:-<VPS_IP>}"
  fi
  printf "  入口密码 : %s\n" "$token_display"
  printf "  数据目录 : %s\n" "$CODEG_DATA_DIR"
  printf "  配置文件 : %s\n\n" "$CODEG_ENV_FILE"
}

cmd_logs() {
  local lines="${1:-100}"
  # Keep Ctrl+C inside log viewer from terminating the interactive `cg` menu.
  trap ':' INT
  if has_systemd && [ -f "$CODEG_SYSTEMD_UNIT" ]; then
    info "按 Ctrl+C 退出实时日志..."
    journalctl -u "$CODEG_SERVICE_NAME" -n "$lines" -f || true
  else
    load_config
    if [ -d "${CODEG_DATA_DIR}/logs" ]; then
      info "按 Ctrl+C 退出实时日志..."
      tail -n "$lines" -f "${CODEG_DATA_DIR}"/logs/*.log 2>/dev/null || err "未找到日志文件。"
    else
      err "未检测到 systemd 日志或日志目录。"
    fi
  fi
  trap - INT
}

# ── Configuration commands (public access, port, password, firewall) ──

cmd_public() {
  require_root "public"
  load_config
  local mode="${1:-}"
  if [ -z "$mode" ]; then
    if [ "$CODEG_HOST" = "0.0.0.0" ]; then
      info "当前公网访问状态: 已开启 (CODEG_HOST=0.0.0.0)"
      if confirm_yes_no "是否关闭公网访问（切换为仅本机 127.0.0.1）?" "y"; then
        mode="off"
      else
        return 0
      fi
    else
      info "当前公网访问状态: 已关闭 (CODEG_HOST=${CODEG_HOST})"
      if confirm_yes_no "是否开启公网访问（切换为 0.0.0.0）?" "y"; then
        mode="on"
      else
        return 0
      fi
    fi
  fi

  case "$mode" in
    on|enable|1)
      if [ -z "$CODEG_TOKEN" ]; then
        CODEG_TOKEN="$(generate_token)"
        warn "检测到入口密码为空，为确保公网安全已自动生成强密码: ${CODEG_TOKEN}"
      fi
      CODEG_HOST="0.0.0.0"
      save_config
      ok "已开启公网访问 (CODEG_HOST=0.0.0.0)"
      cmd_restart || true
      maybe_sync_firewall "open" "$CODEG_PORT"
      cmd_info
      ;;
    off|disable|0)
      CODEG_HOST="127.0.0.1"
      save_config
      ok "已关闭公网访问 (CODEG_HOST=127.0.0.1，仅本机与 SSH 隧道可访问)"
      cmd_restart || true
      maybe_sync_firewall "close" "$CODEG_PORT"
      ;;
    *)
      err "用法: cg public [on|off]"
      return 1
      ;;
  esac
}

cmd_port() {
  require_root "port"
  load_config
  local old_port="$CODEG_PORT"
  local new_port="${1:-}"
  if [ -z "$new_port" ]; then
    prompt_read new_port "请输入新的监听端口 (当前 ${old_port}, 范围 1-65535): " ""
  fi
  if ! validate_port "$new_port"; then
    err "无效端口号: ${new_port}"
    return 1
  fi
  if [ "$new_port" = "$old_port" ]; then
    info "端口未变化 (${old_port})。"
    return 0
  fi
  if is_port_in_use "$new_port"; then
    warn "端口 ${new_port} 当前似乎已被其他进程占用！"
    if ! confirm_yes_no "仍要强制使用端口 ${new_port} 吗?" "n"; then
      return 1
    fi
  fi

  CODEG_PORT="$new_port"
  save_config
  ok "端口已从 ${old_port} 修改为 ${new_port}"
  cmd_restart || true
  if [ "$CODEG_HOST" = "0.0.0.0" ] || [ "$CODEG_HOST" = "::" ]; then
    maybe_sync_firewall "open" "$new_port"
    maybe_sync_firewall "close" "$old_port"
  fi
}

cmd_password() {
  require_root "password"
  load_config
  local arg="${1:-}"
  local new_token=""
  if [ "$arg" = "--random" ] || [ "$arg" = "-r" ]; then
    new_token="$(generate_token)"
  elif [ -n "$arg" ]; then
    new_token="$arg"
  else
    info "修改入口访问密码 (CODEG_TOKEN)，直接回车将自动生成 32 位高强度随机密码。"
    prompt_read new_token "请输入新密码 (留空随机生成): " ""
    if [ -z "$new_token" ]; then
      new_token="$(generate_token)"
    fi
  fi

  if [ "${#new_token}" -lt 8 ]; then
    warn "密码长度少于 8 位，存在被爆破风险！"
    if ! confirm_yes_no "确定要使用这个较短密码吗?" "n"; then
      return 1
    fi
  fi

  CODEG_TOKEN="$new_token"
  save_config
  ok "入口密码已更新并写入 ${CODEG_ENV_FILE} (权限 600)"
  cmd_restart || true
  printf "  新入口密码: %b%s%b\n\n" "$C_BOLD$C_GREEN" "$CODEG_TOKEN" "$C_RESET"
}

cmd_firewall() {
  require_root "firewall"
  load_config
  local fw
  fw="$(detect_firewall)"
  if [ "$fw" = "none" ]; then
    info "未检测到已启用的 ufw 或 firewalld。如使用云厂商安全组，请在云控制台放行 TCP ${CODEG_PORT}。"
    return 0
  fi
  info "当前系统防火墙: ${fw}，Codeg 端口: ${CODEG_PORT}/tcp"
  printf "  1) 放行 %s/tcp\n  2) 关闭 %s/tcp\n  0) 返回\n" "$CODEG_PORT" "$CODEG_PORT"
  local choice=""
  prompt_read choice "请选择 [0-2]: " "0"
  case "$choice" in
    1) firewall_open_port "$CODEG_PORT" ;;
    2) firewall_close_port "$CODEG_PORT" ;;
    *) ;;
  esac
}

# ── Update command (downloads & verifies signed Fork Release) ──

_CG_ACTIVE_TMP_DIR=""
cleanup_active_tmp_dir() {
  if [ -n "${_CG_ACTIVE_TMP_DIR:-}" ] && [ -d "$_CG_ACTIVE_TMP_DIR" ]; then
    rm -rf "$_CG_ACTIVE_TMP_DIR"
    _CG_ACTIVE_TMP_DIR=""
  fi
}
trap cleanup_active_tmp_dir EXIT INT TERM

install_bin_atomic() {
  local src="$1"
  local name="$2"
  local staged="${CODEG_INSTALL_DIR}/.${name}.new"
  mv -f "$src" "$staged"
  chmod +x "$staged"
  mv -f "$staged" "${CODEG_INSTALL_DIR}/${name}"
}

cmd_update() {
  require_root "update"
  load_config
  local target_ver="${1:-}"
  local artifact
  artifact="$(detect_arch_artifact)" || return 1

  local current_ver
  current_ver="$(get_installed_version)"
  info "当前已安装版本: ${current_ver}"
  info "正在从 https://github.com/${CODEG_REPO} 检查最新版本..."

  local manifest_url="https://github.com/${CODEG_REPO}/releases/latest/download/latest.json"
  if [ -z "$target_ver" ]; then
    local manifest_json
    if ! manifest_json=$(curl -fsSL --connect-timeout 15 --retry 2 "$manifest_url" 2>/dev/null); then
      err "无法拉取更新清单 (${manifest_url})，请确认仓库已发布 Release 或检查网络连接。"
      return 1
    fi
    target_ver=$(printf '%s' "$manifest_json" | grep -oE '"version"[[:space:]]*:[[:space:]]*"[^"]+"' | head -1 | cut -d'"' -f4)
    if [ -z "$target_ver" ]; then
      err "解析 latest.json 版本号失败。"
      return 1
    fi
  fi

  local tag="v${target_ver#v}"
  local clean_target="${target_ver#v}"
  local clean_current="${current_ver#v}"
  info "目标版本: ${tag} (资产: ${artifact}.tar.gz)"

  if [ "$clean_current" = "$clean_target" ] && [ "${2:-}" != "--force" ]; then
    ok "当前已是最新版本 (${tag})。"
    if ! confirm_yes_no "是否仍要强制重新下载并覆盖安装 ${tag}?" "n"; then
      return 0
    fi
  fi

  local base_url="https://github.com/${CODEG_REPO}/releases/download/${tag}"
  local tmp_dir
  tmp_dir="$(pick_tmp_dir 350 "$CODEG_DATA_DIR")" || return 1
  _CG_ACTIVE_TMP_DIR="$tmp_dir"
  info "使用临时解压目录: ${tmp_dir}"

  info "下载 ${artifact}.tar.gz ..."
  if ! curl -fSL --connect-timeout 15 --retry 2 --progress-bar -o "${tmp_dir}/${artifact}.tar.gz" "${base_url}/${artifact}.tar.gz"; then
    cleanup_active_tmp_dir
    err "下载 ${artifact}.tar.gz 失败（请确认 ${tag} 包含当前架构构建产物）。"
    return 1
  fi

  if command -v sha256sum >/dev/null 2>&1 \
    && curl -fsSL --connect-timeout 15 --retry 2 -o "${tmp_dir}/${artifact}.tar.gz.sha256" "${base_url}/${artifact}.tar.gz.sha256" 2>/dev/null; then
    local expected_sha actual_sha
    expected_sha=$(awk '{print $1}' "${tmp_dir}/${artifact}.tar.gz.sha256")
    actual_sha=$(sha256sum "${tmp_dir}/${artifact}.tar.gz" | awk '{print $1}')
    if [ -n "$expected_sha" ] && [ "$expected_sha" != "$actual_sha" ]; then
      cleanup_active_tmp_dir
      err "SHA256 校验失败！预期: ${expected_sha}，实际: ${actual_sha}"
      return 1
    fi
    ok "SHA256 校验通过 (${actual_sha:0:16}...)"
  else
    warn "未找到 .sha256 校验文件或 sha256sum，跳过校验。"
  fi

  info "解压更新包..."
  tar -xzf "${tmp_dir}/${artifact}.tar.gz" -C "$tmp_dir"
  rm -f "${tmp_dir}/${artifact}.tar.gz"
  local bundle_root="${tmp_dir}/${artifact}"
  if [ ! -f "${bundle_root}/codeg-server" ]; then
    bundle_root="$tmp_dir"
  fi
  if [ ! -f "${bundle_root}/codeg-server" ] || [ ! -f "${bundle_root}/codeg-mcp" ] || [ ! -d "${bundle_root}/web" ]; then
    cleanup_active_tmp_dir
    err "更新包不完整（缺少 codeg-server / codeg-mcp / web）。"
    return 1
  fi

  local was_running=0
  if [ "$(get_service_state)" = "running" ]; then
    was_running=1
    info "停止当前 Codeg 服务以替换文件..."
    systemctl stop "$CODEG_SERVICE_NAME" 2>/dev/null || true
  fi

  mkdir -p "$CODEG_INSTALL_DIR" "$CODEG_SHARE_DIR"
  install_bin_atomic "${bundle_root}/codeg-server" "codeg-server"
  install_bin_atomic "${bundle_root}/codeg-mcp" "codeg-mcp"

  local opt_bin
  for opt_bin in codeg-cli codeg-computer-helper; do
    if [ -f "${bundle_root}/${opt_bin}" ]; then
      install_bin_atomic "${bundle_root}/${opt_bin}" "${opt_bin}"
    fi
  done

  rm -rf "${CODEG_STATIC_DIR}.new"
  mv -f "${bundle_root}/web" "${CODEG_STATIC_DIR}.new"
  rm -rf "$CODEG_STATIC_DIR"
  mv -f "${CODEG_STATIC_DIR}.new" "$CODEG_STATIC_DIR"

  # Atomically refresh `cg` (replaces directory entry with new inode so running bash stays safe)
  if curl -fsSL --connect-timeout 15 --retry 2 -o "${tmp_dir}/cg.sh" "https://raw.githubusercontent.com/${CODEG_REPO}/main/scripts/cg.sh" 2>/dev/null; then
    if head -1 "${tmp_dir}/cg.sh" | grep -q '^#!/usr/bin/env bash'; then
      install_bin_atomic "${tmp_dir}/cg.sh" "cg"
      ok "已同步更新控制终端 cg。"
    fi
  fi

  cleanup_active_tmp_dir

  if [ "$was_running" -eq 1 ] || { has_systemd && [ -f "$CODEG_SYSTEMD_UNIT" ]; }; then
    cmd_restart || true
  fi
  ok "Codeg 已更新至 $(get_installed_version)！"
}

# ── Complete tiered uninstall ──

# Known npm packages installed by Codeg's Agent Manager (src-tauri/src/acp/registry.rs)
CODEG_KNOWN_NPM_AGENTS=(
  "@agentclientprotocol/claude-agent-acp"
  "@zed-industries/claude-agent-acp"
  "@agentclientprotocol/codex-acp"
  "@zed-industries/codex-acp"
  "@google/gemini-cli"
  "openclaw"
  "cline"
  "hermes-agent"
  "@tencent-ai/codebuddy-code"
  "@moonshot-ai/kimi-code"
  "pi-acp"
  "@xai-official/grok"
  "zcode-acp-server"
  "deepseek-acp"
  "@qoder-ai/qodercli"
  "command-code"
  "opencode-ai"
)

# Agent global directories (only purged in Nuclear Mode 2!)
ALL_AGENT_GLOBAL_PATHS=(
  ".agents"
  ".claude"
  ".claude.json"
  ".codex"
  ".opencode"
  ".config/opencode"
  ".local/share/opencode"
  ".grok"
  ".gemini"
  ".kimi"
  ".kiro"
  ".cursor"
  ".cline"
  ".pi"
  ".codebuddy"
  ".codebuddy.json"
  ".qoder"
  ".trae"
  ".zcode"
  ".command-code"
  ".minimax"
  ".hermes"
  ".openclaw"
  ".mcp.json"
  "mcp.json"
)

# Agent skill directories where Codeg creates symlinks pointing into ~/.codeg/skills/
AGENT_SKILL_LINK_DIRS=(
  ".agents/skills"
  ".claude/skills"
  ".codex/skills"
  ".opencode/skills"
  ".opencode/skill"
  ".gemini/skills"
  ".gemini/antigravity/skills"
  ".grok/skills"
  ".kimi/skills"
  ".kiro/skills"
  ".cursor/skills"
  ".pi/skills"
  ".codebuddy/skills"
  ".qoder/skills"
)

remove_codeg_skill_symlinks() {
  local home_dir="$1"
  local codeg_root="${home_dir}/.codeg"
  local rel dir entry target count=0
  for rel in "${AGENT_SKILL_LINK_DIRS[@]}"; do
    dir="${home_dir}/${rel}"
    [ -d "$dir" ] || continue
    for entry in "$dir"/* "$dir"/.*; do
      [ -L "$entry" ] || continue
      target="$(readlink -f "$entry" 2>/dev/null || readlink "$entry" 2>/dev/null || true)"
      case "$target" in
        "${codeg_root}"/*|"${CODEG_DATA_DIR}"/*)
          rm -f "$entry"
          count=$((count + 1))
          ;;
      esac
    done
  done
  if [ "$count" -gt 0 ]; then
    ok "已清理 ${count} 个由 Codeg 关联的 Skill 软链接。"
  fi
}

uninstall_codeg_npm_agents() {
  local home_dir="$1"
  local path_with_node
  path_with_node="$(build_enriched_path "$home_dir")"
  local npm_bin
  npm_bin="$(PATH="$path_with_node" command -v npm 2>/dev/null || true)"
  if [ -z "$npm_bin" ]; then
    info "未检测到全局 npm，跳过全局 npm Agent 包检查。"
    return 0
  fi

  local installed_list
  installed_list="$(PATH="$path_with_node" "$npm_bin" list -g --depth=0 --parseable 2>/dev/null || true)"
  local found=() pkg
  for pkg in "${CODEG_KNOWN_NPM_AGENTS[@]}"; do
    if printf '%s\n' "$installed_list" | grep -Fq "/node_modules/${pkg}"; then
      found+=("$pkg")
    fi
  done

  if [ "${#found[@]}" -eq 0 ]; then
    info "未检测到全局 npm 中由 Codeg 安装的 Agent 包。"
    return 0
  fi

  info "检测到以下可能由 Codeg 安装的全局 npm Agent 包:"
  for pkg in "${found[@]}"; do
    printf "    - %s\n" "$pkg"
  done
  if confirm_yes_no "是否一并卸载这些全局 npm Agent 包?" "y"; then
    PATH="$path_with_node" "$npm_bin" uninstall -g "${found[@]}" || warn "部分 npm 包卸载失败，请手动检查。"
    ok "已完成全局 npm Agent 包清理。"
  fi
}

cmd_uninstall() {
  require_root "uninstall"
  load_config
  local force_mode="${1:-}"
  local home_dir="${CODEG_SERVICE_HOME:-/root}"

  printf "\n%b══════ 彻底卸载 Codeg ══════%b\n" "$C_BOLD$C_RED" "$C_RESET"
  printf "请选择卸载级别:\n"
  printf "  %b1) 标准彻底卸载（推荐）%b\n" "$C_BOLD" "$C_RESET"
  printf "     清理 Codeg 服务与二进制、前端包、配置(/etc/codeg)、数据目录(%s)\n" "$CODEG_DATA_DIR"
  printf "     托管 Agent 二进制与 uv 缓存(acp-binaries/)、~/.codeg/(含技能仓库/MCP备份/npm-global)\n"
  printf "     ~/.local/share/app.codeg、~/.cache/app.codeg、Codeg 软链接的 Skill 及已选 npm Agent 包。\n"
  printf "     %b保留%b宿主机用户自行配置的外部 Agent 目录(~/.claude、~/.gemini 等)。\n\n" "$C_GREEN" "$C_RESET"
  printf "  %b2) 核弹级全清（高风险，需输入 DELETE ALL 确认）%b\n" "$C_RED$C_BOLD" "$C_RESET"
  printf "     执行级别 1 全部清理，%b外加%b删除所有 Agent 全局目录/配置/Skill/MCP\n" "$C_RED" "$C_RESET"
  printf "     (~/.agents、~/.claude、~/.codex、~/.opencode、~/.grok、~/.gemini 等)及指定项目 .mcp.json。\n\n"
  printf "  0) 取消卸载\n\n"

  local mode=""
  case "$force_mode" in
    --standard) mode="1" ;;
    --nuclear)  mode="2" ;;
    *) prompt_read mode "请选择 [0-2]: " "0" ;;
  esac

  case "$mode" in
    1)
      if ! confirm_yes_no "确认执行【标准彻底卸载】？此操作将删除 Codeg 全部数据与配置！" "n"; then
        info "已取消卸载。"
        return 0
      fi
      ;;
    2)
      local existing_ext=() rel p
      for rel in "${ALL_AGENT_GLOBAL_PATHS[@]}"; do
        p="${home_dir}/${rel}"
        [ -e "$p" ] && existing_ext+=("$p")
      done
      warn "【核弹级全清】将永久删除 Codeg 全部文件，以及以下检测到的外部 Agent / Skill / MCP 路径:"
      if [ "${#existing_ext[@]}" -gt 0 ]; then
        for p in "${existing_ext[@]}"; do
          printf "    %b- %s%b\n" "$C_RED" "$p" "$C_RESET"
        done
      else
        printf "    (当前 %s 下未检测到额外外部 Agent 目录)\n" "$home_dir"
      fi
      local phrase=""
      prompt_read phrase "请完整输入 DELETE ALL 以确认核弹全清（其他任意输入将取消）: " ""
      if [ "$phrase" != "DELETE ALL" ]; then
        info "确认口令不匹配，已安全取消卸载。"
        return 0
      fi
      ;;
    *)
      info "已取消卸载。"
      return 0
      ;;
  esac

  # Step 1: Stop & remove systemd service
  if has_systemd && [ -f "$CODEG_SYSTEMD_UNIT" ]; then
    info "停止并移除 systemd 服务 (${CODEG_SERVICE_NAME})..."
    systemctl stop "$CODEG_SERVICE_NAME" 2>/dev/null || true
    systemctl disable "$CODEG_SERVICE_NAME" 2>/dev/null || true
    rm -f "$CODEG_SYSTEMD_UNIT"
    systemctl daemon-reload 2>/dev/null || true
    ok "systemd 服务已清除。"
  fi
  stop_managed_processes

  # Step 2: Clean Codeg-created symlinks in external Agent skill dirs
  remove_codeg_skill_symlinks "$home_dir"

  # Step 3: Optionally uninstall global npm Agent packages
  uninstall_codeg_npm_agents "$home_dir"

  # Step 4: Remove Codeg binaries, web assets, config, data, caches
  info "清理 Codeg 二进制、静态资源、配置与数据目录..."
  local b
  for b in codeg-server codeg-mcp codeg-cli codeg-computer-helper; do
    rm -f "${CODEG_INSTALL_DIR}/${b}" "${CODEG_INSTALL_DIR}/${b}.bak"
  done
  rm -rf "$CODEG_SHARE_DIR" "$CODEG_STATIC_DIR"
  rm -f "$CODEG_ENV_FILE"
  local env_dir
  env_dir="$(dirname "$CODEG_ENV_FILE")"
  if [ "$(basename "$env_dir")" = "codeg" ] && [ "$env_dir" != "/" ] && [ "$env_dir" != "$home_dir" ]; then
    rm -rf "$env_dir"
  fi
  if [ -n "$CODEG_DATA_DIR" ] && [ "$CODEG_DATA_DIR" != "/" ] && [ "$CODEG_DATA_DIR" != "$home_dir" ]; then
    rm -rf "$CODEG_DATA_DIR"
  fi
  rm -rf \
    "${home_dir}/.codeg" \
    "${home_dir}/.local/share/app.codeg" \
    "${home_dir}/.cache/app.codeg" \
    "${home_dir}/.config/codeg" \
    "${home_dir}/.config/app.codeg"
  ok "Codeg 本体、数据、托管 Agent 缓存与 ~/.codeg 已清理完毕。"

  # Step 5: Nuclear extra cleanup (only in Mode 2)
  if [ "$mode" = "2" ]; then
    info "执行核弹级外部 Agent / Skill / MCP 清理..."
    local rel p
    for rel in "${ALL_AGENT_GLOBAL_PATHS[@]}"; do
      p="${home_dir}/${rel}"
      [ -e "$p" ] && rm -rf "$p"
    done
    ok "已清空全部全局 Agent / Skill / MCP 目录。"

    local proj_dirs=""
    prompt_read proj_dirs "如需顺便清理工作区项目内的 .mcp.json 和 .agents/skills，请输入项目根目录（多个用空格分隔，直接回车跳过）: " ""
    if [ -n "$proj_dirs" ]; then
      local dir
      for dir in $proj_dirs; do
        if [ -d "$dir" ]; then
          rm -f "${dir}/.mcp.json"
          rm -rf "${dir}/.agents/skills"
          ok "已清理项目 ${dir} 下的 .mcp.json 与 .agents/skills"
        fi
      done
    fi
  fi

  # Step 6: Optional firewall cleanup
  maybe_sync_firewall "close" "$CODEG_PORT"

  # Step 7: Remove cg itself last
  local self_path="${CODEG_INSTALL_DIR}/cg"
  if [ -f "$self_path" ]; then
    rm -f "$self_path"
  fi

  printf "\n%b✓ Codeg 已彻底卸载完成。%b\n\n" "$C_BOLD$C_GREEN" "$C_RESET"
  exit 0
}

# ── Help & Interactive Menu ──

cmd_help() {
  cat <<'EOF'
Codeg Linux VPS 控制终端 (cg)

用法:
  cg                       打开交互式控制终端菜单
  cg status                查看服务状态、版本与监听信息
  cg info [--show-token]   查看面板访问地址与入口密码
  cg start | stop | restart 启动 / 停止 / 重启服务
  cg logs [N]              实时查看最近 N 行服务日志（默认 100）
  cg update [VERSION]      检查并更新到 Fork 最新（或指定）版本
  cg public [on|off]       开启 / 关闭公网访问（联动防火墙）
  cg port [PORT]           修改监听端口（联动防火墙）
  cg password [PASS|-r]    修改或随机重置入口密码 (CODEG_TOKEN)
  cg firewall              管理本机 ufw / firewalld 端口规则
  cg uninstall             彻底卸载 Codeg（支持标准 / 核弹分级清理）
  cg help                  显示本帮助信息
EOF
}

interactive_menu() {
  while true; do
    load_config
    local state ver state_badge pub_badge
    state="$(get_service_state)"
    ver="$(get_installed_version)"
    if [ "$state" = "running" ] || [ "$state" = "running (non-systemd)" ]; then
      state_badge="${C_GREEN}● 运行中${C_RESET}"
    else
      state_badge="${C_RED}○ 已停止${C_RESET}"
    fi
    if [ "$CODEG_HOST" = "0.0.0.0" ] || [ "$CODEG_HOST" = "::" ]; then
      pub_badge="${C_GREEN}公网已开启${C_RESET} (${CODEG_HOST}:${CODEG_PORT})"
    else
      pub_badge="${C_YELLOW}仅本机访问${C_RESET} (${CODEG_HOST}:${CODEG_PORT})"
    fi

    printf "\n"
    printf "%b╔══════════════════════════════════════════════════════╗%b\n" "$C_CYAN" "$C_RESET"
    printf "%b║%b          %bCodeg VPS 控制终端 (cg)%b                     %b║%b\n" "$C_CYAN" "$C_RESET" "$C_BOLD" "$C_RESET" "$C_CYAN" "$C_RESET"
    printf "%b╚══════════════════════════════════════════════════════╝%b\n" "$C_CYAN" "$C_RESET"
    printf "  状态: %b   版本: %b%s%b\n" "$state_badge" "$C_BOLD" "$ver" "$C_RESET"
    printf "  网络: %b\n" "$pub_badge"
    printf "  仓库: https://github.com/%s\n" "$CODEG_REPO"
    printf "%b────────────────────────────────────────────────────────%b\n" "$C_DIM" "$C_RESET"
    printf "  %b1.%b 查看访问地址与入口密码      %b7.%b 开启 / 关闭公网访问\n" "$C_CYAN" "$C_RESET" "$C_CYAN" "$C_RESET"
    printf "  %b2.%b 启动 Codeg 服务             %b8.%b 修改监听端口\n" "$C_CYAN" "$C_RESET" "$C_CYAN" "$C_RESET"
    printf "  %b3.%b 停止 Codeg 服务             %b9.%b 修改 / 重置入口密码\n" "$C_CYAN" "$C_RESET" "$C_CYAN" "$C_RESET"
    printf "  %b4.%b 重启 Codeg 服务            %b10.%b 防火墙端口管理\n" "$C_CYAN" "$C_RESET" "$C_CYAN" "$C_RESET"
    printf "  %b5.%b 查看实时运行日志           %b11.%b %b彻底卸载 Codeg%b\n" "$C_CYAN" "$C_RESET" "$C_RED" "$C_RESET" "$C_RED" "$C_RESET"
    printf "  %b6.%b 检查并更新到最新版本        %b0.%b 退出控制终端\n" "$C_CYAN" "$C_RESET" "$C_DIM" "$C_RESET"
    printf "%b────────────────────────────────────────────────────────%b\n" "$C_DIM" "$C_RESET"

    local choice=""
    prompt_read choice "请输入操作编号 [0-11]: " "0"
    echo ""
    case "$choice" in
      1)  cmd_info "--show-token" ;;
      2)  cmd_start || true ;;
      3)  cmd_stop || true ;;
      4)  cmd_restart || true ;;
      5)  cmd_logs || true ;;
      6)  cmd_update || true ;;
      7)  cmd_public || true ;;
      8)  cmd_port || true ;;
      9)  cmd_password || true ;;
      10) cmd_firewall || true ;;
      11) cmd_uninstall || true ;;
      0|q|Q|exit) exit 0 ;;
      *) warn "无效选项: ${choice}" ;;
    esac

    local pause=""
    prompt_read pause "按回车键返回主菜单..." ""
  done
}

# ── Entry point ──

main() {
  local sub="${1:-}"
  shift || true
  case "$sub" in
    "")            interactive_menu ;;
    _serve)        cmd_serve ;;
    status)        cmd_status ;;
    info)          cmd_info "$@" ;;
    start)         cmd_start ;;
    stop)          cmd_stop ;;
    restart)       cmd_restart ;;
    logs)          cmd_logs "$@" ;;
    update)        cmd_update "$@" ;;
    public)        cmd_public "$@" ;;
    port)          cmd_port "$@" ;;
    password|pwd|token) cmd_password "$@" ;;
    firewall|fw)   cmd_firewall ;;
    uninstall)     cmd_uninstall "$@" ;;
    help|-h|--help) cmd_help ;;
    *)
      err "未知命令: ${sub}"
      cmd_help
      exit 1
      ;;
  esac
}

main "$@"
