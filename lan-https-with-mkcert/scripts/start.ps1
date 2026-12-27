<#
.SYNOPSIS
    Windows 一键启动脚本：自动识别当前网络（默认路由网卡的网段/网关/网卡名），
    计算容器静态 IP，创建 macvlan 网络，渲染配置并 docker compose up。

.DESCRIPTION
    用法：
      powershell -ExecutionPolicy Bypass -File .\scripts\start.ps1 adguard-home
      powershell -ExecutionPolicy Bypass -File .\scripts\start.ps1 smart-dns
      powershell -ExecutionPolicy Bypass -File .\scripts\start.ps1 power-dns
      powershell -ExecutionPolicy Bypass -File .\scripts\start.ps1 all

    注意：macvlan 需要 Docker 守护进程能直接看到局域网物理网卡。
    Docker Desktop 默认 NAT 模式不支持 macvlan；请在支持 macvlan 的环境运行
    （Windows 11 22H2+ 的 WSL2 镜像网络 + WSL 内原生 Docker Engine，或 Linux 主机/虚拟机，
    详见 README 第 3 节「安装与配置」）。

.NOTES
    可选覆盖：在仓库根目录创建 .env（见 .env.example），或使用环境变量，
    例如：$env:ADGUARD_IP='192.168.1.250'; .\scripts\start.ps1 adguard-home
#>

[CmdletBinding()]
param(
    [Parameter(Position = 0, Mandatory = $true)]
    [ValidateSet('adguard-home', 'smart-dns', 'power-dns', 'all')]
    [string]$Service,

    [switch]$ForceRender
)

$script:RootDir = Split-Path -Parent $PSScriptRoot
$script:ForceRender = [bool]$ForceRender

function Write-Log {
    param([string]$Message)
    Write-Host "[lan-https] $Message"
}

function Fail {
    param([string]$Message)
    throw "[lan-https] ERROR: $Message"
}

function Import-DotEnv {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return }
    foreach ($raw in [System.IO.File]::ReadAllLines($Path)) {
        $line = $raw.Trim()
        if ($line.Length -eq 0 -or $line.StartsWith('#')) { continue }
        $idx = $line.IndexOf('=')
        if ($idx -lt 1) { continue }
        $key = $line.Substring(0, $idx).Trim()
        $val = $line.Substring($idx + 1).Trim()
        if ($val.Length -ge 2) {
            if (($val.StartsWith('"') -and $val.EndsWith('"')) -or ($val.StartsWith("'") -and $val.EndsWith("'"))) {
                $val = $val.Substring(1, $val.Length - 2)
            }
        }
        if ([string]::IsNullOrEmpty([Environment]::GetEnvironmentVariable($key))) {
            [Environment]::SetEnvironmentVariable($key, $val, 'Process')
        }
    }
}

function Get-EnvOrDefault {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][string]$Default
    )
    $value = [Environment]::GetEnvironmentVariable($Name)
    if ([string]::IsNullOrEmpty($value)) { return $Default }
    return $value
}

function Assert-Docker {
    if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
        Fail '未找到 docker 命令，请先安装 Docker Desktop 或 Docker Engine。'
    }
    & docker compose version *> $null
    if ($LASTEXITCODE -ne 0) {
        Fail '未找到 docker compose（需要 Compose v2）。'
    }
}

function Convert-IpToUInt32 {
    param([Parameter(Mandatory = $true)][string]$Ip)
    $parsed = $null
    if (-not [System.Net.IPAddress]::TryParse($Ip, [ref]$parsed) -or
        $parsed.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetwork) {
        throw "不是合法的 IPv4 地址：$Ip"
    }
    $bytes = $parsed.GetAddressBytes()
    [Array]::Reverse($bytes)
    return [BitConverter]::ToUInt32($bytes, 0)
}

function Convert-UInt32ToIp {
    param([Parameter(Mandatory = $true)][uint64]$Value)
    $v = [uint32]($Value -band [uint64]4294967295)
    $bytes = [BitConverter]::GetBytes($v)
    [Array]::Reverse($bytes)
    return ([System.Net.IPAddress]::new([byte[]]$bytes)).ToString()
}

function Get-MaskBits {
    param([Parameter(Mandatory = $true)][int]$PrefixLength)
    if ($PrefixLength -eq 0) { return [uint64]0 }
    $shift = 32 - $PrefixLength
    return [uint64](([uint64]4294967295 -shl $shift) -band [uint64]4294967295)
}

function Get-LanNetworkInfo {
    $routes = @(Get-NetRoute -AddressFamily IPv4 -DestinationPrefix '0.0.0.0/0' -ErrorAction Stop)
    if ($routes.Count -eq 0) {
        Fail '未找到 IPv4 默认路由，无法识别上联网卡；请在根目录 .env 中设置 MACVLAN_PARENT / MACVLAN_SUBNET / MACVLAN_GATEWAY'
    }
    $candidates = @()
    foreach ($r in $routes) {
        $adapter = Get-NetAdapter -InterfaceIndex $r.ifIndex -ErrorAction SilentlyContinue
        $ipif = Get-NetIPInterface -InterfaceIndex $r.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue
        if (-not $adapter -or -not $ipif) { continue }
        $isVirtual = (-not $adapter.HardwareInterface) -or
            ($adapter.Name -match 'vEthernet|WSL|Docker|Loopback|Tailscale|ZeroTier|WireGuard|VPN|Meta|TAP|Bluetooth')
        $metric = [int]$r.RouteMetric + [int]$ipif.InterfaceMetric
        $candidates += [pscustomobject]@{
            InterfaceIndex = [int]$r.ifIndex
            Alias          = [string]$adapter.Name
            NextHop        = [string]$r.NextHop
            Metric         = $metric
            IsVirtual      = $isVirtual
        }
    }
    if ($candidates.Count -eq 0) {
        Fail '未能获取默认路由对应的网卡信息，请检查 Get-NetRoute / Get-NetAdapter 是否可用'
    }
    $pick = $candidates | Where-Object { -not $_.IsVirtual } | Sort-Object Metric | Select-Object -First 1
    if (-not $pick) {
        $pick = $candidates | Sort-Object Metric | Select-Object -First 1
    }
    $ip = Get-NetIPAddress -InterfaceIndex $pick.InterfaceIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object { $_.IPAddress -notlike '169.254.*' } | Select-Object -First 1
    if (-not $ip) {
        Fail "网卡 $($pick.Alias) 上没有可用的 IPv4 地址"
    }
    return [pscustomobject]@{
        Parent       = $pick.Alias
        Gateway      = $pick.NextHop
        HostIp       = [string]$ip.IPAddress
        PrefixLength = [int]$ip.PrefixLength
    }
}

function Get-NetworkPlan {
    $info = Get-LanNetworkInfo

    $parent = $env:MACVLAN_PARENT
    if ([string]::IsNullOrEmpty($parent)) { $parent = $info.Parent }

    # 手动指定了网卡但未指定网段时，按该网卡的地址重新计算网段
    if ($parent -ne $info.Parent -and [string]::IsNullOrEmpty($env:MACVLAN_SUBNET)) {
        $altIp = Get-NetIPAddress -InterfaceAlias $parent -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Where-Object { $_.IPAddress -notlike '169.254.*' } | Select-Object -First 1
        if (-not $altIp) {
            Fail "网卡 $parent 上没有可用的 IPv4 地址"
        }
        $info.HostIp = [string]$altIp.IPAddress
        $info.PrefixLength = [int]$altIp.PrefixLength
    }

    $networkName = $env:MACVLAN_NETWORK
    if ([string]::IsNullOrEmpty($networkName)) { $networkName = 'lan-macvlan' }

    $fullMask = [uint64]4294967295
    $mask = [uint64]0
    $prefix = 0
    $netInt = [uint64]0

    $subnetInput = $env:MACVLAN_SUBNET
    if ([string]::IsNullOrEmpty($subnetInput)) {
        $prefix = [int]$info.PrefixLength
        if ($prefix -lt 8 -or $prefix -gt 30) {
            Fail "识别到的网段前缀长度不合法：/$prefix"
        }
        $mask = Get-MaskBits -PrefixLength $prefix
        $netInt = ([uint64](Convert-IpToUInt32 -Ip $info.HostIp)) -band $mask
    }
    else {
        $parts = $subnetInput.Split('/')
        if ($parts.Count -ne 2) {
            Fail "MACVLAN_SUBNET 格式应为 CIDR（如 192.168.1.0/24），当前值：$subnetInput"
        }
        $parsedPrefix = 0
        if (-not [int]::TryParse($parts[1].Trim(), [ref]$parsedPrefix) -or $parsedPrefix -lt 8 -or $parsedPrefix -gt 30) {
            Fail "MACVLAN_SUBNET 前缀长度不合法：$subnetInput"
        }
        $prefix = $parsedPrefix
        $mask = Get-MaskBits -PrefixLength $prefix
        try {
            $subnetIpInt = [uint64](Convert-IpToUInt32 -Ip $parts[0].Trim())
        }
        catch {
            Fail "MACVLAN_SUBNET 中的 IP 不合法：$subnetInput"
        }
        $netInt = $subnetIpInt -band $mask
    }

    $bcastInt = $netInt -bor ($fullMask -bxor $mask)
    $subnetCidr = (Convert-UInt32ToIp -Value $netInt) + '/' + $prefix
    $hostIp = $info.HostIp

    $gateway = $env:MACVLAN_GATEWAY
    if ([string]::IsNullOrEmpty($gateway)) {
        if (-not [string]::IsNullOrEmpty($info.Gateway)) { $gateway = $info.Gateway }
        else { $gateway = Convert-UInt32ToIp -Value ($netInt + 1) }
    }
    $gwInt = [uint64](Convert-IpToUInt32 -Ip $gateway)
    if ($gwInt -le $netInt -or $gwInt -ge $bcastInt) {
        Fail "网关 $gateway 不在网段 $subnetCidr 内；请在根目录 .env 中修正 MACVLAN_GATEWAY"
    }

    Write-Log "识别到网卡 $parent：主机 $hostIp/$($info.PrefixLength) → 网段 $subnetCidr，网关 $gateway"

    # 默认分配策略：
    #   /24 及以上（前缀 <= 24）：取网段内第一个 /24 的 .250 ~ .254
    #   /25 及以下（前缀 > 24）：取广播地址前的最后 5 个可用地址
    if ($prefix -le 24) {
        $a = $netInt + 250
        $s = $netInt + 251
        $p = $netInt + 252
        $ad = $netInt + 253
        $ph = $netInt + 254
    }
    else {
        $a = $bcastInt - 5
        $s = $bcastInt - 4
        $p = $bcastInt - 3
        $ad = $bcastInt - 2
        $ph = $bcastInt - 1
    }

    $adguard = $env:ADGUARD_IP
    if ([string]::IsNullOrEmpty($adguard)) { $adguard = Convert-UInt32ToIp -Value $a }
    $smartdns = $env:SMARTDNS_IP
    if ([string]::IsNullOrEmpty($smartdns)) { $smartdns = Convert-UInt32ToIp -Value $s }
    $pdns = $env:PDNS_IP
    if ([string]::IsNullOrEmpty($pdns)) { $pdns = Convert-UInt32ToIp -Value $p }
    $pdnsAdmin = $env:PDNS_ADMIN_IP
    if ([string]::IsNullOrEmpty($pdnsAdmin)) { $pdnsAdmin = Convert-UInt32ToIp -Value $ad }
    $phpMyAdmin = $env:PHPMYADMIN_IP
    if ([string]::IsNullOrEmpty($phpMyAdmin)) { $phpMyAdmin = Convert-UInt32ToIp -Value $ph }

    $checks = @(
        [pscustomobject]@{ Name = 'ADGUARD_IP'; Ip = $adguard },
        [pscustomobject]@{ Name = 'SMARTDNS_IP'; Ip = $smartdns },
        [pscustomobject]@{ Name = 'PDNS_IP'; Ip = $pdns },
        [pscustomobject]@{ Name = 'PDNS_ADMIN_IP'; Ip = $pdnsAdmin },
        [pscustomobject]@{ Name = 'PHPMYADMIN_IP'; Ip = $phpMyAdmin }
    )
    foreach ($item in $checks) {
        try {
            $v = [uint64](Convert-IpToUInt32 -Ip $item.Ip)
        }
        catch {
            Fail "$($item.Name) 不是合法 IPv4：$($item.Ip)"
        }
        if ($v -le $netInt -or $v -ge $bcastInt) {
            Fail "$($item.Name)=$($item.Ip) 不在网段 $subnetCidr 内，请修改根目录 .env 或对应环境变量"
        }
        if ($item.Ip -eq $gateway) {
            Fail "$($item.Name)=$($item.Ip) 与网关冲突，请修改根目录 .env 或对应环境变量"
        }
    }

    Write-Log "容器静态地址：AdGuardHome=$adguard SmartDNS=$smartdns PowerDNS=$pdns PDNS-Admin=$pdnsAdmin phpMyAdmin=$phpMyAdmin"

    return [pscustomobject]@{
        Parent       = $parent
        Subnet       = $subnetCidr
        Gateway      = $gateway
        NetworkName  = $networkName
        HostIp       = $hostIp
        AdGuard      = $adguard
        SmartDns     = $smartdns
        Pdns         = $pdns
        PdnsAdmin    = $pdnsAdmin
        PhpMyAdmin   = $phpMyAdmin
    }
}

function Ensure-MacvlanNetwork {
    param([Parameter(Mandatory = $true)]$Plan)
    & docker network inspect $Plan.NetworkName *> $null
    if ($LASTEXITCODE -eq 0) {
        $curDriver = (& docker network inspect $Plan.NetworkName --format '{{.Driver}}' | Out-String).Trim()
        $curSubnet = (& docker network inspect $Plan.NetworkName --format '{{range .IPAM.Config}}{{.Subnet}}{{end}}' | Out-String).Trim()
        $curGw = (& docker network inspect $Plan.NetworkName --format '{{range .IPAM.Config}}{{.Gateway}}{{end}}' | Out-String).Trim()
        $curParent = (& docker network inspect $Plan.NetworkName --format '{{index .Options "parent"}}' | Out-String).Trim()
        if ($curDriver -ne 'macvlan' -or $curSubnet -ne $Plan.Subnet -or $curGw -ne $Plan.Gateway -or $curParent -ne $Plan.Parent) {
            Fail "已存在的网络 $($Plan.NetworkName) 与当前识别结果不一致（driver=$curDriver subnet=$curSubnet gateway=$curGw parent=$curParent）。如确认没有容器在使用该网络，可先执行 docker network rm $($Plan.NetworkName) 后重试；或在根目录 .env 中显式指定 MACVLAN_* 保持一致。"
        }
        Write-Log "复用已有 macvlan 网络 $($Plan.NetworkName)"
    }
    else {
        Write-Log "创建 macvlan 网络 $($Plan.NetworkName)（parent=$($Plan.Parent) subnet=$($Plan.Subnet) gateway=$($Plan.Gateway)）"
        & docker network create -d macvlan --subnet $Plan.Subnet --gateway $Plan.Gateway --opt "parent=$($Plan.Parent)" $Plan.NetworkName *> $null
        if ($LASTEXITCODE -ne 0) {
            Fail "创建 macvlan 网络失败：请确认 Docker 守护进程能看到网卡 $($Plan.Parent)（Docker Desktop 默认 NAT 模式不支持 macvlan，详见 README 第 3.5 节 Windows 说明），且网段不与现有 docker 网络冲突。"
        }
    }
}

function Render-ConfigTemplate {
    param(
        [Parameter(Mandatory = $true)][string]$Template,
        [Parameter(Mandatory = $true)][string]$Target,
        [Parameter(Mandatory = $true)][hashtable]$Replacements
    )
    if (-not (Test-Path -LiteralPath $Template)) {
        Fail "模板不存在：$Template"
    }
    $relative = $Target
    if ($Target.StartsWith($script:RootDir)) {
        $relative = $Target.Substring($script:RootDir.Length).TrimStart([char[]]@('\', '/'))
    }
    if ((Test-Path -LiteralPath $Target) -and -not $script:ForceRender) {
        Write-Log "配置已存在，跳过渲染：$relative（-ForceRender 可重新生成）"
        return
    }
    $content = [System.IO.File]::ReadAllText($Template)
    foreach ($key in $Replacements.Keys) {
        $content = $content.Replace($key, [string]$Replacements[$key])
    }
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Target, $content, $utf8NoBom)
    Write-Log "已生成配置：$relative"
}

function Write-EnvFile {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string[]]$Lines
    )
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $text = "# 由 scripts/start.ps1 自动生成，请勿提交到 Git`n" + (($Lines -join "`n") + "`n")
    [System.IO.File]::WriteAllText($Path, $text, $utf8NoBom)
}

function Start-Compose {
    param(
        [Parameter(Mandatory = $true)][string]$Dir,
        [Parameter(Mandatory = $true)][string]$Name
    )
    Write-Log "启动 $Name ..."
    Push-Location -LiteralPath $Dir
    try {
        $composeArgs = @('compose', '--env-file', '.env', 'up', '-d')
        & docker @composeArgs
        if ($LASTEXITCODE -ne 0) {
            Fail "$Name 启动失败；可执行 docker compose --env-file .env logs 查看日志"
        }
    }
    finally {
        Pop-Location
    }
}

function Start-AdGuardHome {
    param($Plan)
    $dir = Join-Path $script:RootDir 'adguard-home'
    $confDir = Join-Path $dir 'conf'
    New-Item -ItemType Directory -Force -Path $confDir, (Join-Path $dir 'work') | Out-Null
    Render-ConfigTemplate `
        -Template (Join-Path $confDir 'AdGuardHome.yaml.tmpl') `
        -Target (Join-Path $confDir 'AdGuardHome.yaml') `
        -Replacements @{ '__SMARTDNS_IP__' = $Plan.SmartDns }
    $tz = $env:TZ
    if ([string]::IsNullOrEmpty($tz)) { $tz = 'Asia/Shanghai' }
    Write-EnvFile -Path (Join-Path $dir '.env') -Lines @(
        "MACVLAN_NETWORK=$($Plan.NetworkName)",
        "ADGUARD_IP=$($Plan.AdGuard)",
        "TZ=$tz"
    )
    Start-Compose -Dir $dir -Name 'adguard-home'
}

function Start-SmartDns {
    param($Plan)
    $dir = Join-Path $script:RootDir 'smart-dns'
    $etcDir = Join-Path (Join-Path (Join-Path $dir 'data') 'etc') 'smartdns'
    New-Item -ItemType Directory -Force -Path $etcDir, `
        (Join-Path (Join-Path (Join-Path $dir 'data') 'var') 'lib\smartdns'), `
        (Join-Path (Join-Path (Join-Path $dir 'data') 'var') 'log\smartdns') | Out-Null
    Render-ConfigTemplate `
        -Template (Join-Path $etcDir 'smartdns.conf.tmpl') `
        -Target (Join-Path $etcDir 'smartdns.conf') `
        -Replacements @{
            '__PDNS_IP__' = $Plan.Pdns
            '__SMARTDNS_UI_USER__' = $script:SmartDnsUiUser
            '__SMARTDNS_UI_PASSWORD__' = $script:SmartDnsUiPassword
        }
    $tz = $env:TZ
    if ([string]::IsNullOrEmpty($tz)) { $tz = 'CST-8' }
    Write-EnvFile -Path (Join-Path $dir '.env') -Lines @(
        "MACVLAN_NETWORK=$($Plan.NetworkName)",
        "SMARTDNS_IP=$($Plan.SmartDns)",
        "TZ=$tz"
    )
    Start-Compose -Dir $dir -Name 'smart-dns'
}

# 新版本 PowerDNS-Admin 强制要求 SECRET_KEY（>=32 字符）和 SALT（bcrypt salt），
# 缺失时自动生成并追加到根目录 .env，保证之后每次启动一致。
function Initialize-PdnsAdminSecrets {
    $changed = $false
    if ([string]::IsNullOrEmpty($env:PDNS_ADMIN_SECRET_KEY)) {
        $bytes = New-Object byte[] 32
        $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
        $rng.GetBytes($bytes)
        $env:PDNS_ADMIN_SECRET_KEY = (($bytes | ForEach-Object { $_.ToString('x2') }) -join '')
        $changed = $true
    }
    if ([string]::IsNullOrEmpty($env:PDNS_ADMIN_SALT)) {
        $alphabet = './ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789'
        $bytes = New-Object byte[] 22
        $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
        $rng.GetBytes($bytes)
        $chars = -join ($bytes | ForEach-Object { $alphabet[$_ % $alphabet.Length] })
        $env:PDNS_ADMIN_SALT = '$2b$12$' + $chars
        $changed = $true
    }
    if ($changed) {
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        $append = "`n# 由 scripts/start.ps1 自动生成：PowerDNS-Admin SECRET_KEY / SALT`nPDNS_ADMIN_SECRET_KEY=$($env:PDNS_ADMIN_SECRET_KEY)`nPDNS_ADMIN_SALT='$($env:PDNS_ADMIN_SALT)'`n"
        [System.IO.File]::AppendAllText((Join-Path $script:RootDir '.env'), $append, $utf8NoBom)
    }
}

function Start-PowerDns {
    param($Plan)
    $dir = Join-Path $script:RootDir 'power-dns'
    Initialize-PdnsAdminSecrets
    $mysqlPw = $env:MYSQL_ROOT_PASSWORD
    if ([string]::IsNullOrEmpty($mysqlPw)) { $mysqlPw = 'my-secret-pw' }
    $adminPw = $env:PDNS_ADMIN_SQLA_DB_PASSWORD
    if ([string]::IsNullOrEmpty($adminPw)) { $adminPw = 'my-secret-pw' }
    $apiKey = $env:PDNS_API_KEY
    if ([string]::IsNullOrEmpty($apiKey)) { $apiKey = 'secret' }
    Write-EnvFile -Path (Join-Path $dir '.env') -Lines @(
        "MACVLAN_NETWORK=$($Plan.NetworkName)",
        "PDNS_IP=$($Plan.Pdns)",
        "PDNS_ADMIN_IP=$($Plan.PdnsAdmin)",
        "PHPMYADMIN_IP=$($Plan.PhpMyAdmin)",
        "LAN_SUBNET=$($Plan.Subnet)",
        "PDNS_WEBSERVER_ALLOW_FROM=$($Plan.Subnet),172.6.0.0/16",
        "MYSQL_ROOT_PASSWORD=$mysqlPw",
        "PDNS_ADMIN_SQLA_DB_PASSWORD=$adminPw",
        "PDNS_ADMIN_SECRET_KEY=$($env:PDNS_ADMIN_SECRET_KEY)",
        "PDNS_ADMIN_SALT='$($env:PDNS_ADMIN_SALT)'",
        "PDNS_API_KEY=$apiKey"
    )
    Start-Compose -Dir $dir -Name 'power-dns'
    Initialize-HomeZone -Plan $Plan -Dir $dir
    Initialize-PdnsAdminUser -Dir $dir
}

# 确保 PowerDNS 中存在 home 域，并写入/更新内网 DNS 组件记录：
#   adguard-home.home / smart-dns.home / power-dns.home → 对应 macvlan 容器 IP
function Initialize-HomeZone {
    param(
        [Parameter(Mandatory = $true)]$Plan,
        [Parameter(Mandatory = $true)][string]$Dir
    )
    Push-Location -LiteralPath $Dir
    try {
        $ready = $false
        $zones = ''
        for ($i = 0; $i -lt 30; $i++) {
            $zones = (& docker compose --env-file .env exec -T pdns-mysql-master pdnsutil list-all-zones 2>$null | Out-String)
            if ($LASTEXITCODE -eq 0) { $ready = $true; break }
            Start-Sleep -Seconds 2
        }
        if (-not $ready) {
            Write-Warning '[lan-https] PowerDNS 尚未就绪，跳过 home 域记录初始化'
            return
        }
        $zoneExists = (($zones -split "`r?`n") -contains 'home')
        if (-not $zoneExists) {
            & docker compose --env-file .env exec -T pdns-mysql-master pdnsutil zone create home ns1.example.com *> $null
            if ($LASTEXITCODE -ne 0) {
                Write-Warning '[lan-https] 创建 PowerDNS home 域失败，请查看 pdns-mysql-master 日志'
                return
            }
            Write-Log '已创建 PowerDNS home 域'
        }
        $records = @(
            [pscustomobject]@{ Name = 'adguard-home.home'; Ip = $Plan.AdGuard },
            [pscustomobject]@{ Name = 'smart-dns.home'; Ip = $Plan.SmartDns },
            [pscustomobject]@{ Name = 'power-dns.home'; Ip = $Plan.Pdns }
        )
        foreach ($r in $records) {
            & docker compose --env-file .env exec -T pdns-mysql-master pdnsutil rrset replace home $r.Name A 60 $r.Ip *> $null
            if ($LASTEXITCODE -eq 0) {
                Write-Log "PowerDNS 记录：$($r.Name) A $($r.Ip)"
            }
            else {
                Write-Warning "[lan-https] 写入 PowerDNS 记录 $($r.Name) A $($r.Ip) 失败，请访问 PowerDNS-Admin 手动添加"
            }
        }
        & docker compose --env-file .env exec -T pdns-mysql-master pdns_control rediscover *> $null
    }
    finally {
        Pop-Location
    }
}

# 在 powerdnsadmin 数据库中确保存在一个本地 Administrator 账号
# （只用 bcrypt 哈希写入，明文密码来自根目录 .env / 环境变量）
function Initialize-PdnsAdminUser {
    param([Parameter(Mandatory = $true)][string]$Dir)
    Write-Log "初始化 PowerDNS-Admin 本地管理员账号 $($script:PdnsAdminUser) ..."
    Push-Location -LiteralPath $Dir
    try {
        $ready = $false
        for ($i = 0; $i -lt 30; $i++) {
            & docker compose --env-file .env exec -T mariadb sh -c 'mariadb -uroot -p"$MYSQL_ROOT_PASSWORD" powerdnsadmin -e "SELECT 1 FROM user LIMIT 1;"' *> $null
            if ($LASTEXITCODE -eq 0) { $ready = $true; break }
            Start-Sleep -Seconds 2
        }
        if (-not $ready) {
            Write-Warning '[lan-https] PowerDNS-Admin 数据库尚未就绪，跳过创建默认管理员账号'
            return
        }

        $hash = (& docker compose --env-file .env exec -T pdns-admin-mysql python3 -c 'import bcrypt,sys; print(bcrypt.hashpw(sys.argv[1].encode(), bcrypt.gensalt()).decode())' $script:PdnsAdminPassword 2>$null | Out-String).Trim()
        if ($LASTEXITCODE -ne 0 -or -not $hash.StartsWith('$2')) {
            Write-Warning '[lan-https] 生成 PowerDNS-Admin 默认管理员密码哈希失败，请访问 Web 界面手动注册或创建账号'
            return
        }

        $userSql = $script:PdnsAdminUser.Replace("'", "''")
        $emailSql = $script:PdnsAdminEmail.Replace("'", "''")
        $hashSql = $hash.Replace("'", "''")
        $sql = "INSERT INTO user (username, password, firstname, lastname, email, role_id, confirmed) SELECT '$userSql', '$hashSql', 'Admin', 'User', '$emailSql', r.id, 1 FROM role r WHERE r.name = 'Administrator' AND NOT EXISTS (SELECT 1 FROM user u WHERE u.username = '$userSql');"
        $sql | & docker compose --env-file .env exec -T mariadb sh -c 'mariadb -uroot -p"$MYSQL_ROOT_PASSWORD" powerdnsadmin' *> $null
        if ($LASTEXITCODE -ne 0) {
            Write-Warning '[lan-https] 创建 PowerDNS-Admin 默认管理员账号失败，请访问 Web 界面手动注册或排查日志'
        }
        else {
            Write-Log 'PowerDNS-Admin 管理员账号已就绪（若已存在同名用户则保持不变）'
        }
    }
    finally {
        Pop-Location
    }
}

function Show-Endpoints {
    param($Plan)
    Write-Host ''
    Write-Host '==================== 部署信息 ===================='
    Write-Host "网卡        : $($Plan.Parent)"
    Write-Host "网段        : $($Plan.Subnet)"
    Write-Host "网关        : $($Plan.Gateway)"
    Write-Host "macvlan 网络: $($Plan.NetworkName)"
    Write-Host ''
    Write-Host '容器静态地址与默认登录凭据：'
    Write-Host "  AdGuardHome  DNS :53   Web http://$($Plan.AdGuard)        admin / changeme"
    Write-Host "  SmartDNS     DNS :53   Web http://$($Plan.SmartDns)        $($script:SmartDnsUiUser) / $($script:SmartDnsUiPassword)"
    Write-Host "  PowerDNS     DNS :53   API http://$($Plan.Pdns)        API Key: $($script:PdnsApiKey)"
    Write-Host "  PDNS-Admin   Web http://$($Plan.PdnsAdmin)        $($script:PdnsAdminUser) / $($script:PdnsAdminPassword)"
    Write-Host "  phpMyAdmin   Web http://$($Plan.PhpMyAdmin)        root / $($script:MysqlRootPassword)"
    Write-Host ''
    Write-Host '提示：'
    Write-Host '  * macvlan 容器无法从本机访问其容器 IP，请从局域网其他设备测试。'
    Write-Host "  * 局域网客户端 DNS 请指向 AdGuardHome：$($Plan.AdGuard)"
    Write-Host '  * 以上默认账号密码首次登录后请立即修改；可在根目录 .env 中覆盖后重新运行本脚本。'
    Write-Host '  * 如与局域网已有设备 IP 冲突，在根目录 .env 中覆盖 *_IP 后重新运行本脚本。'
    Write-Host '=================================================='
}

Import-DotEnv -Path (Join-Path $script:RootDir '.env')
Assert-Docker
$script:SmartDnsUiUser = Get-EnvOrDefault 'SMARTDNS_UI_USER' 'admin'
$script:SmartDnsUiPassword = Get-EnvOrDefault 'SMARTDNS_UI_PASSWORD' 'changeme'
$script:PdnsAdminUser = Get-EnvOrDefault 'PDNS_ADMIN_USER' 'admin'
$script:PdnsAdminPassword = Get-EnvOrDefault 'PDNS_ADMIN_PASSWORD' 'changeme'
$script:PdnsAdminEmail = Get-EnvOrDefault 'PDNS_ADMIN_EMAIL' 'admin@example.com'
$script:PdnsApiKey = Get-EnvOrDefault 'PDNS_API_KEY' 'secret'
$script:MysqlRootPassword = Get-EnvOrDefault 'MYSQL_ROOT_PASSWORD' 'my-secret-pw'
$plan = Get-NetworkPlan
Ensure-MacvlanNetwork -Plan $plan

switch ($Service) {
    'adguard-home' { Start-AdGuardHome -Plan $plan }
    'smart-dns' { Start-SmartDns -Plan $plan }
    'power-dns' { Start-PowerDns -Plan $plan }
    'all' {
        Start-PowerDns -Plan $plan
        Start-SmartDns -Plan $plan
        Start-AdGuardHome -Plan $plan
    }
}

Show-Endpoints -Plan $plan
