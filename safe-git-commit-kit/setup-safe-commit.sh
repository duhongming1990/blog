#!/usr/bin/env bash
# AICommits + Gitleaks 全链路提交防护（对应 README 第 3、4 章）
set -euo pipefail

GITLEAKS_REV="${GITLEAKS_REV:-v8.30.1}"   # 锁 tag，别用 master

info() { printf '\033[36m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[33m  ! %s\033[0m\n' "$*" >&2; }
die()  { printf '\033[31m  x %s\033[0m\n' "$*" >&2; exit 1; }

# 从 GitHub Releases 装 gitleaks（没有 brew 的 Linux 兜底）
install_gitleaks_release() {
  local ver="${GITLEAKS_REV#v}" os arch asset tmp
  case "$(uname -s)" in
    Linux)  os=linux ;;
    Darwin) os=darwin ;;
    *) die "未知系统 $(uname -s)，请手动安装 gitleaks" ;;
  esac
  case "$(uname -m)" in
    x86_64|amd64)  arch=x64 ;;
    arm64|aarch64) arch=arm64 ;;
    *) die "未知架构 $(uname -m)，请手动安装 gitleaks" ;;
  esac
  asset="gitleaks_${ver}_${os}_${arch}.tar.gz"
  tmp=$(mktemp -d)
  echo "  下载 $asset"
  curl -fsSL --retry 3 -o "$tmp/$asset" \
    "https://github.com/gitleaks/gitleaks/releases/download/${GITLEAKS_REV}/${asset}" \
    || { rm -rf "$tmp"; die "下载失败，请手动安装 gitleaks"; }
  tar -xzf "$tmp/$asset" -C "$tmp" gitleaks || { rm -rf "$tmp"; die "解压失败"; }
  mkdir -p "$HOME/.local/bin"
  cp "$tmp/gitleaks" "$HOME/.local/bin/gitleaks"
  chmod +x "$HOME/.local/bin/gitleaks"
  rm -rf "$tmp"
  export PATH="$HOME/.local/bin:$PATH"
}

info "0. 环境检查"
command -v git >/dev/null || die "缺少 git"
git rev-parse --is-inside-work-tree >/dev/null 2>&1 || die "请在 Git 仓库内运行"
REPO_ROOT=$(git rev-parse --show-toplevel)
cd "$REPO_ROOT"

# Node.js >= 22（新版 aicommits 要求）
command -v node >/dev/null || die "缺少 Node.js，请先安装 Node.js >= 22"
NODE_MAJOR=$(node -p "process.versions.node.split('.')[0]")
if [ "$NODE_MAJOR" -lt 22 ]; then
  die "aicommits 需要 Node.js >= 22，当前: $(node --version)"
fi

info "1. 安装 aicommits"
if command -v aicommits >/dev/null; then
  echo "  已存在: $(aicommits --version 2>/dev/null || echo unknown)"
else
  command -v npm >/dev/null || die "缺少 npm，无法安装 aicommits"
  npm install -g aicommits
fi

# 钩子 id 是 gitleaks-system（language: system），提交时直接用系统里这一份
info "2. 安装 gitleaks（钩子依赖系统命令，必须装）"
if command -v gitleaks >/dev/null; then
  echo "  已存在: $(gitleaks version 2>/dev/null || echo unknown)"
elif command -v brew >/dev/null; then
  brew install gitleaks
elif command -v curl >/dev/null && command -v tar >/dev/null; then
  install_gitleaks_release
else
  die "无法自动安装 gitleaks：请用 brew 安装或从 GitHub Releases 下载后放入 PATH"
fi
command -v gitleaks >/dev/null || die "gitleaks 装好了但不在 PATH，请把安装目录加入 PATH 后重跑"

info "3. 安装 pre-commit"
if command -v pre-commit >/dev/null; then
  echo "  已存在: $(pre-commit --version)"
elif command -v uv >/dev/null; then
  uv tool install pre-commit
elif command -v brew >/dev/null; then
  brew install pre-commit
elif command -v pip3 >/dev/null; then
  pip3 install --user pre-commit
elif command -v python3 >/dev/null; then
  python3 -m pip install --user pre-commit
else
  die "缺少 uv/brew/python3，无法安装 pre-commit"
fi

# 补 PATH：uv tool / pip --user 的落点不同
if command -v python3 >/dev/null; then
  USER_SCRIPTS=$(python3 -c "import sysconfig; print(sysconfig.get_path('scripts', 'posix_user'))" 2>/dev/null || true)
  if [ -n "$USER_SCRIPTS" ]; then
    export PATH="$USER_SCRIPTS:$PATH"
  fi
fi
export PATH="$HOME/.local/bin:$HOME/.cargo/bin:$PATH"
command -v pre-commit >/dev/null || die "pre-commit 已安装但不在 PATH，请手动把其 bin 目录加入 PATH 后重跑"

info "4. 写入 .pre-commit-config.yaml（已存在则备份）"
if [ -f .pre-commit-config.yaml ]; then
  backup=".pre-commit-config.yaml.bak.$(date +%s)"
  cp .pre-commit-config.yaml "$backup"
  echo "  已备份: $backup"
fi

cat > .pre-commit-config.yaml <<YAML
repos:
  - repo: https://github.com/gitleaks/gitleaks
    rev: ${GITLEAKS_REV}              # 锁 tag，别用 master
    hooks:
      - id: gitleaks-system
        pass_filenames: false # ←←← 关键，少这一行钩子等于没装
        # --staged：仅扫描暂存区，极速；--redact：脱敏输出；--verbose：详细日志
        args: [--staged, --redact, --verbose]
YAML

info "5. 写入 .gitleaks.toml（已存在则保留自定义规则）"
if [ -s .gitleaks.toml ]; then
  echo "  已存在，跳过"
else
  cat > .gitleaks.toml <<'TOML'
title = "safe-commit-kit config"
[extend]
useDefault = true
TOML
fi

info "6. 安装 pre-commit 钩子"
pre-commit install --install-hooks || {
  echo "钩子环境没建起来。检查网络后重跑；也可先手动提交一次让它自己建"
  exit 1
}

HOOKS_PATH=$(git config --get core.hooksPath || true)
if [ -n "$HOOKS_PATH" ]; then
  warn "检测到 core.hooksPath=$HOOKS_PATH，请确认该目录里的钩子会调用 pre-commit"
fi

info "7. 写入基础 .gitignore（已存在规则则跳过）"
if [ -f .gitignore ] && grep -q "# local secrets" .gitignore; then
  echo "已有 local secrets 规则，跳过"
else
  cat >> .gitignore <<'EOF'

# local secrets
.env
.env.*
!.env.example
*.pem
*.key
EOF
fi

info "8. 首次配置 aicommits（交互式，只执行一次）"
ai_configured=0
for f in "$HOME/.aicommits" "$HOME/.config/aicommits/config.json"; do
  if [ -f "$f" ]; then ai_configured=1; fi
done
if [ "$ai_configured" -eq 0 ]; then
  aicommits setup || warn "setup 未完成，可稍后手动执行: aicommits setup"
else
  echo "  检测到已有 aicommits 配置，跳过 setup"
fi

# README 4.4：pre-commit 负责扫描，aicommits hook 负责生成日志，两者并存
info "9. 安装 aicommits hook（之后 git commit 自动生成提交日志）"
if ! aicommits hook install; then
  warn "aicommits hook 安装失败，可稍后手动执行: aicommits hook install"
fi

echo
echo "==> 完成。日常高频提交（README 4.5）："
echo "  git add <files>   # 建议精准暂存，扫描更快"
echo "  git commit        # 先跑 gitleaks 暂存区扫描，再自动生成规范日志"
echo
echo "手动验证（先把测试文件 git add 上）："
echo "  pre-commit run gitleaks-system"
echo "  该钩子只看暂存区，--all-files 对它无效"
echo "  gitleaks dir . --redact                    # 扫工作区"
echo "  gitleaks git --redact --log-opts=\"--all\"   # 扫全量历史"
echo
echo "误报（测试密钥）：代码行加 // gitleaks:allow，或在 .gitleaks.toml 的 allowlist 放行"
echo "真实泄露：禁止 git commit --no-verify；已推送远程的密钥立即轮换"
echo "升级版本：pre-commit autoupdate"
