<#
.SYNOPSIS
    Windows 一键安装 mkcert 并安装本地根 CA。

.DESCRIPTION
    - 通过 winget / scoop / choco 安装 mkcert
    - 执行 mkcert -install 将本地根 CA 加入信任库
    Windows 自带 certutil，无需额外安装 NSS 依赖。

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\scripts\install-mkcert.ps1

.EXAMPLE
    irm https://raw.githubusercontent.com/duhongming1990/blog/refs/heads/main/local-https-with-mkcert/scripts/install-mkcert.ps1 | iex

.NOTES
    兼容直接运行脚本与通过 irm | iex 远程执行。
#>

& {
$ErrorActionPreference = 'Stop'

function Write-Log {
    param([string]$Message)
    Write-Host "[mkcert-install] $Message"
}

function Write-Warn {
    param([string]$Message)
    Write-Warning "[mkcert-install] $Message"
}

function Fail {
    param([string]$Message)
    $msg = "[mkcert-install] ERROR: $Message"
    Write-Host $msg -ForegroundColor Red
    throw $msg
}

function Test-CommandExists {
    param([string]$Name)
    return $null -ne (Get-Command $Name -ErrorAction SilentlyContinue)
}

function Update-SessionPath {
    $machinePath = [Environment]::GetEnvironmentVariable('Path', 'Machine')
    $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
    $env:Path = (@($machinePath, $userPath) | Where-Object { $_ }) -join ';'
}

function Find-MkcertInCommonLocations {
    $candidates = @(
        (Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Links\mkcert.exe'),
        (Join-Path $env:USERPROFILE 'scoop\shims\mkcert.exe'),
        'C:\ProgramData\chocolatey\bin\mkcert.exe'
    )
    foreach ($candidate in $candidates) {
        if (Test-Path -LiteralPath $candidate) {
            $dir = Split-Path -Parent $candidate
            if ($env:Path -notlike "*$dir*") {
                $env:Path = "$dir;$env:Path"
            }
            return $true
        }
    }
    return $false
}

function Install-Mkcert {
    if (Test-CommandExists 'mkcert') {
        Write-Log "mkcert 已安装：$((Get-Command 'mkcert').Source)"
        return
    }

    $exitCode = $null
    if (Test-CommandExists 'winget') {
        Write-Log '使用 winget 安装 mkcert...'
        & winget install --id FiloSottile.mkcert --exact --source winget --accept-package-agreements --accept-source-agreements
        $exitCode = $LASTEXITCODE
    }
    elseif (Test-CommandExists 'scoop') {
        Write-Log '使用 scoop 安装 mkcert...'
        & scoop bucket add extras 2>$null
        & scoop install mkcert
        $exitCode = $LASTEXITCODE
    }
    elseif (Test-CommandExists 'choco') {
        Write-Log '使用 choco 安装 mkcert...'
        & choco install mkcert -y
        $exitCode = $LASTEXITCODE
    }
    else {
        Fail '未检测到 winget / scoop / choco。请先安装任一包管理器，或手动安装 mkcert：https://github.com/FiloSottile/mkcert#installation'
    }

    Update-SessionPath
    if (-not (Test-CommandExists 'mkcert')) {
        [void](Find-MkcertInCommonLocations)
    }

    if (-not (Test-CommandExists 'mkcert')) {
        Fail "mkcert 安装后仍未找到（包管理器退出码：$exitCode）。请重新打开 PowerShell，或检查 mkcert 是否在 PATH 中。"
    }

    Write-Log "mkcert 安装成功：$((Get-Command 'mkcert').Source)"
}

function Test-Certutil {
    if (Test-CommandExists 'certutil') {
        Write-Log 'certutil 可用（Windows 自带），无需额外安装 NSS 依赖'
    }
    else {
        Write-Warn '未找到 certutil（通常位于 C:\Windows\System32\certutil.exe），Firefox 信任本地 CA 可能受影响'
    }
}

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator
)
if (-not $isAdmin) {
    Write-Warn '当前不是管理员 PowerShell；scoop 通常可在用户权限下安装，winget / choco 可能需要管理员权限或 UAC 确认。'
}

Write-Log "系统：Windows $([Environment]::OSVersion.VersionString) ($env:PROCESSOR_ARCHITECTURE)"
Test-Certutil
Install-Mkcert

Write-Log '执行 mkcert -install 安装本地根 CA...'
& mkcert -install
if ($LASTEXITCODE -ne 0) {
    Fail "mkcert -install 失败（退出码：$LASTEXITCODE）。请检查错误信息，必要时以管理员身份重试。"
}

$caRoot = (& mkcert -CAROOT | Out-String).Trim()
Write-Log "完成。CA 根证书目录：$caRoot"
Write-Log '提示：修改系统信任库后请重启浏览器。'
}
