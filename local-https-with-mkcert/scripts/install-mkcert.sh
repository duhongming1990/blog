#!/usr/bin/env bash
# One-click mkcert installer for Linux and macOS.
# - installs mkcert if missing
# - installs NSS certutil (needed to trust the local CA in Firefox)
# - runs `mkcert -install`
set -euo pipefail

log()  { printf '[mkcert-install] %s\n' "$*"; }
warn() { printf '[mkcert-install] WARN: %s\n' "$*" >&2; }
die()  { printf '[mkcert-install] ERROR: %s\n' "$*" >&2; exit 1; }

OS="$(uname -s)"
case "$OS" in
  Linux|Darwin) ;;
  *) die "仅支持 Linux 和 macOS，当前系统：$OS。Windows 请使用 scripts/install-mkcert.ps1" ;;
esac

run_as_root() {
  if [ "$(id -u)" -eq 0 ]; then
    "$@"
  elif command -v sudo >/dev/null 2>&1; then
    sudo "$@"
  else
    die "需要 root 权限执行：$*"
  fi
}

detect_arch() {
  case "$(uname -m)" in
    x86_64|amd64)  echo "amd64" ;;
    aarch64|arm64) echo "arm64" ;;
    armv7l|armv7)  echo "armv7" ;;
    i386|i686)     echo "386" ;;
    *) die "不支持的 CPU 架构：$(uname -m)" ;;
  esac
}

# ---------- Linux ----------
install_certutil_linux() {
  if command -v certutil >/dev/null 2>&1; then
    log "certutil 已安装，跳过 NSS 依赖安装"
    return
  fi

  if command -v apt-get >/dev/null 2>&1; then
    log "使用 apt 安装 libnss3-tools（certutil）..."
    run_as_root apt-get update
    run_as_root apt-get install -y libnss3-tools ca-certificates curl
  elif command -v dnf >/dev/null 2>&1; then
    log "使用 dnf 安装 nss-tools（certutil）..."
    run_as_root dnf install -y nss-tools ca-certificates curl
  elif command -v yum >/dev/null 2>&1; then
    log "使用 yum 安装 nss-tools（certutil）..."
    run_as_root yum install -y nss-tools ca-certificates curl
  elif command -v pacman >/dev/null 2>&1; then
    log "使用 pacman 安装 nss（certutil）..."
    run_as_root pacman -Sy --noconfirm nss ca-certificates curl
  elif command -v zypper >/dev/null 2>&1; then
    log "使用 zypper 安装 mozilla-nss-tools（certutil）..."
    run_as_root zypper --non-interactive install mozilla-nss-tools ca-certificates curl
  elif command -v apk >/dev/null 2>&1; then
    log "使用 apk 安装 nss-tools（certutil）..."
    run_as_root apk add --no-cache nss-tools ca-certificates curl
  else
    warn "未识别的包管理器，无法自动安装 certutil。Firefox 若要信任本地 CA，请手动安装 NSS 的 certutil 工具。"
  fi
}

try_install_mkcert_linux_pkg() {
  if command -v apt-get >/dev/null 2>&1 && apt-cache show mkcert >/dev/null 2>&1; then
    log "通过 apt 安装 mkcert..."
    run_as_root apt-get install -y mkcert
    return 0
  fi
  if command -v dnf >/dev/null 2>&1 && dnf list --available mkcert >/dev/null 2>&1; then
    log "通过 dnf 安装 mkcert..."
    run_as_root dnf install -y mkcert
    return 0
  fi
  if command -v pacman >/dev/null 2>&1 && pacman -Si mkcert >/dev/null 2>&1; then
    log "通过 pacman 安装 mkcert..."
    run_as_root pacman -S --noconfirm mkcert
    return 0
  fi
  return 1
}

# ---------- mkcert binary fallback ----------
download_mkcert_binary() {
  local os_name arch version url tmp
  case "$OS" in
    Linux)  os_name="linux" ;;
    Darwin) os_name="darwin" ;;
  esac
  arch="$(detect_arch)"

  command -v curl >/dev/null 2>&1 || die "未找到 curl，无法下载 mkcert"

  log "查询 mkcert 最新版本..."
  version="$(curl -fsSL https://api.github.com/repos/FiloSottile/mkcert/releases/latest \
    | sed -n 's/.*"tag_name": *"v\([^"]*\)".*/\1/p' | head -n 1)"
  [ -n "$version" ] || die "查询 mkcert 版本失败，请检查网络或手动安装：https://github.com/FiloSottile/mkcert#installation"

  url="https://github.com/FiloSottile/mkcert/releases/download/v${version}/mkcert-v${version}-${os_name}-${arch}"
  tmp="$(mktemp)"
  trap 'rm -f "$tmp"' RETURN

  log "下载 mkcert v${version} (${os_name}-${arch})..."
  curl -fsSL -o "$tmp" "$url"
  chmod +x "$tmp"
  run_as_root install -m 0755 "$tmp" /usr/local/bin/mkcert
  log "已安装 mkcert 到 /usr/local/bin/mkcert"
}

install_mkcert() {
  if command -v mkcert >/dev/null 2>&1; then
    log "mkcert 已安装：$(command -v mkcert)"
    return
  fi

  if [ "$OS" = "Darwin" ]; then
    if command -v brew >/dev/null 2>&1; then
      log "使用 Homebrew 安装 mkcert..."
      brew install mkcert
    else
      warn "未检测到 Homebrew，将直接下载 mkcert 二进制"
      download_mkcert_binary
    fi
  else
    if try_install_mkcert_linux_pkg; then
      :
    else
      log "包管理器中没有 mkcert，改为下载官方二进制..."
      download_mkcert_binary
    fi
  fi
}

install_nss_macos() {
  if ! command -v brew >/dev/null 2>&1; then
    warn "未检测到 Homebrew，无法自动安装 nss。Firefox 信任本地 CA 需要执行：brew install nss"
    return
  fi
  if [ -d "$(brew --prefix nss 2>/dev/null || true)" ] && command -v certutil >/dev/null 2>&1; then
    log "nss（certutil）已安装，跳过"
    return
  fi
  log "使用 Homebrew 安装 nss（为 Firefox 提供 certutil）..."
  brew install nss
}

main() {
  log "系统：$OS ($(uname -m))"

  if [ "$OS" = "Linux" ]; then
    install_certutil_linux
  else
    install_nss_macos
  fi

  install_mkcert
  command -v mkcert >/dev/null 2>&1 || die "mkcert 安装后仍未找到，请重新打开终端或检查 PATH"

  log "执行 mkcert -install 安装本地根 CA..."
  if ! mkcert -install; then
    die "mkcert -install 失败。请检查错误信息；如权限不足，请确认当前用户可写入用户信任库并重新运行。"
  fi

  log "完成。CA 根证书目录：$(mkcert -CAROOT)"
  log "提示：修改系统信任库后请重启浏览器。"
}

main "$@"
