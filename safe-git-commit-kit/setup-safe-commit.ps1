# AICommits + Gitleaks 全链路提交防护（对应 README 第 3、4 章）
$ErrorActionPreference = "Stop"
$GitleaksRev = if ($env:GITLEAKS_REV) { $env:GITLEAKS_REV } else { "v8.30.1" }

function Info($msg) { Write-Host "==> $msg" -ForegroundColor Cyan }
function Warn($msg) { Write-Host "  ! $msg" -ForegroundColor Yellow }
function Die($msg)  { Write-Host "  x $msg" -ForegroundColor Red; exit 1 }
function Has($cmd)  { return [bool](Get-Command $cmd -ErrorAction SilentlyContinue) }

# 无 BOM 写文件（PS 5.1 的 Set-Content -Encoding UTF8 会带 BOM，影响 .gitleaks.toml）
function Write-Utf8($path, $content) {
    $full = if ([IO.Path]::IsPathRooted($path)) { $path } else { Join-Path (Get-Location).Path $path }
    [System.IO.File]::WriteAllText($full, $content, (New-Object System.Text.UTF8Encoding($false)))
}

function Add-Path($dir) {
    if ($dir -and (Test-Path $dir) -and ($env:Path -notlike "*$dir*")) { $env:Path = "$dir;$env:Path" }
}

Info "0. 环境检查"
if (-not (Has git)) { Die "缺少 Git" }
# PS 5.1 下把原生命令 stderr 重定向到 $null 会触发 NativeCommandError，这里临时放开 Stop
$ErrorActionPreference = "Continue"
$inside = git rev-parse --is-inside-work-tree 2>$null
$repoOk = ($LASTEXITCODE -eq 0) -and ("$inside".Trim() -eq "true")
$ErrorActionPreference = "Stop"
if (-not $repoOk) { Die "请在 Git 仓库内运行" }
Set-Location ((git rev-parse --show-toplevel).Trim())

if (-not (Has node)) { Die "缺少 Node.js，请先安装 Node.js >= 22" }
$nodeVersion = (node -p "process.versions.node").Trim()
if ([int]($nodeVersion.Split(".")[0]) -lt 22) { Die "aicommits 需要 Node.js >= 22，当前 $(node --version)" }

Info "1. 安装 aicommits"
if (Has aicommits) {
    Write-Host "  已存在: $(aicommits --version)"
} else {
    if (-not (Has npm)) { Die "缺少 npm，无法安装 aicommits" }
    npm install -g aicommits
    if ($LASTEXITCODE -ne 0) { Die "npm install -g aicommits 失败" }
}

# 钩子 id 是 gitleaks-system（language: system），提交时直接用系统里这一份
Info "2. 安装 gitleaks（钩子依赖系统命令，必须装）"
if (Has gitleaks) {
    gitleaks version
} else {
    if (Has winget) {
        winget install --id Gitleaks.Gitleaks -e --accept-source-agreements --accept-package-agreements
        Add-Path (Join-Path $env:LOCALAPPDATA "Microsoft\WinGet\Links")
    } elseif (Has choco) {
        choco install gitleaks -y
        Add-Path "C:\ProgramData\chocolatey\bin"
    } elseif (Has scoop) {
        scoop install gitleaks
        Add-Path (Join-Path $HOME "scoop\shims")
    } else {
        $ver = $GitleaksRev.TrimStart("v")
        $arch = if ($env:PROCESSOR_ARCHITECTURE -eq "ARM64") { "arm64" } else { "x64" }
        $zip = "gitleaks_${ver}_windows_${arch}.zip"
        $url = "https://github.com/gitleaks/gitleaks/releases/download/$GitleaksRev/$zip"
        $dir = Join-Path $env:LOCALAPPDATA "gitleaks"
        $tmp = Join-Path ([IO.Path]::GetTempPath()) $zip
        Write-Host "  下载 $zip"
        try {
            Invoke-WebRequest -Uri $url -OutFile $tmp -UseBasicParsing
            Expand-Archive -Path $tmp -DestinationPath $dir -Force
            Remove-Item $tmp -Force
        } catch {
            Die "下载/解压失败，请手动从 GitHub Releases 安装 gitleaks"
        }
        Add-Path $dir
        Warn "已解压到 $dir，如需长期生效请把该目录加入 PATH"
    }
}
if (-not (Has gitleaks)) { Die "gitleaks 未安装成功，请手动安装后重开终端重跑" }

Info "3. 安装 pre-commit"
if (Has pre-commit) {
    Write-Host "  已存在"
} elseif (Has uv) {
    uv tool install pre-commit
} elseif (Has python) {
    python -m pip install --user pre-commit
} elseif (Has py) {
    py -m pip install --user pre-commit
} else {
    Die "缺少 uv/Python，无法安装 pre-commit"
}

# 补 PATH：uv tool / pip --user 的落点不同
if (Has python) {
    $userScripts = python -c "import sysconfig; print(sysconfig.get_path('scripts', 'nt_user'))"
    if ($userScripts) { Add-Path $userScripts.Trim() }
}
Add-Path (Join-Path $HOME ".local\bin")
if (-not (Has pre-commit)) { Die "pre-commit 已安装但不在 PATH，请手动把其 Scripts 目录加入 PATH 后重跑" }

Info "4. 写入 .pre-commit-config.yaml（已存在则备份）"
if (Test-Path ".pre-commit-config.yaml") {
    $backup = ".pre-commit-config.yaml.bak.$(Get-Date -Format yyyyMMddHHmmss)"
    Copy-Item ".pre-commit-config.yaml" $backup
    Write-Host "  已备份: $backup"
}

$pcConfig = @"
repos:
  - repo: https://github.com/gitleaks/gitleaks
    rev: $GitleaksRev              # 锁 tag，别用 master
    hooks:
      - id: gitleaks-system
        pass_filenames: false # ←←← 关键，少这一行钩子等于没装
        # --staged：仅扫描暂存区，极速；--redact：脱敏输出；--verbose：详细日志
        args: [--staged, --redact, --verbose]
"@
Write-Utf8 ".pre-commit-config.yaml" $pcConfig

Info "5. 写入 .gitleaks.toml（已存在则保留自定义规则）"
if ((Test-Path ".gitleaks.toml") -and ((Get-Item ".gitleaks.toml").Length -gt 0)) {
    Write-Host "  已存在，跳过"
} else {
    $gitleaksToml = @'
title = "safe-commit-kit config"
[extend]
useDefault = true
'@
    Write-Utf8 ".gitleaks.toml" $gitleaksToml
}

Info "6. 安装 pre-commit 钩子"
pre-commit install --install-hooks
if ($LASTEXITCODE -ne 0) { Die "钩子环境没建起来。检查网络后重跑" }

$hooksPath = git config --get core.hooksPath
if ($LASTEXITCODE -eq 0 -and $hooksPath) {
    Warn "检测到 core.hooksPath=$hooksPath，请确认该目录里的钩子会调用 pre-commit"
}

Info "7. 写入基础 .gitignore（已存在规则则跳过）"
$gitignoreAdd = @"

# local secrets
.env
.env.*
!.env.example
*.pem
*.key
"@
if (Test-Path ".gitignore") {
    $existing = Get-Content ".gitignore" -Raw
    if ($existing -notmatch "# local secrets") {
        Add-Content ".gitignore" $gitignoreAdd
    } else {
        Write-Host "  已有 local secrets 规则，跳过"
    }
} else {
    Write-Utf8 ".gitignore" $gitignoreAdd
}

Info "8. 首次配置 aicommits（交互式，只执行一次）"
$aiConfigs = @((Join-Path $HOME ".aicommits"), (Join-Path $HOME ".config\aicommits\config.json"))
if (@($aiConfigs | Where-Object { Test-Path $_ }).Count -eq 0) {
    aicommits setup
    if ($LASTEXITCODE -ne 0) { Warn "setup 未完成，可稍后手动执行: aicommits setup" }
} else {
    Write-Host "  检测到已有 aicommits 配置，跳过 setup"
}

# README 4.4：pre-commit 负责扫描，aicommits hook 负责生成日志，两者并存
Info "9. 安装 aicommits hook（之后 git commit 自动生成提交日志）"
aicommits hook install
if ($LASTEXITCODE -ne 0) { Warn "aicommits hook 安装失败，可稍后手动执行: aicommits hook install" }

Write-Host ""
Write-Host "==> 完成。日常高频提交（README 4.5）："
Write-Host "  git add <files>   # 建议精准暂存，扫描更快"
Write-Host "  git commit        # 先跑 gitleaks 暂存区扫描，再自动生成规范日志"
Write-Host ""
Write-Host "手动验证（先把测试文件 git add 上）："
Write-Host "  pre-commit run gitleaks-system"
Write-Host "  该钩子只看暂存区，--all-files 对它无效"
Write-Host '  gitleaks dir . --redact                    # 扫工作区'
Write-Host '  gitleaks git --redact --log-opts="--all"   # 扫全量历史'
Write-Host ""
Write-Host "误报（测试密钥）：代码行加 // gitleaks:allow，或在 .gitleaks.toml 的 allowlist 放行"
Write-Host "真实泄露：禁止 git commit --no-verify；已推送远程的密钥立即轮换"
Write-Host "升级版本：pre-commit autoupdate"
