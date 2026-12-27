# 局域网内 HTTPS 实战：AdGuardHome + SmartDNS 分域解析 + PowerDNS + mkcert 根证书分发

> LAN HTTPS Practice: AdGuardHome + SmartDNS Split DNS + PowerDNS + mkcert CA Deployment

## 1 背景介绍

在自建家庭、实验室局域网中，我们经常部署 NAS、媒体服务、监控面板、开发测试服务等大量自托管 Web 应用。如果直接使用 IP 访问，记忆困难、不方便维护；使用公网域名则需要处理解析、证书，还存在端口暴露、安全风险。

一套更优雅的方案：搭建私有 DNS 体系 + 内网可信 HTTPS。选用私有域 `*.home`（适合内网的私有后缀；RFC 8375 标准预留的是 `home.arpa`，本文沿用更易书写的 `.home`）统一管理所有内网服务：

- 内网终端访问 `service.home` 直接解析到内网 IP，流量不出公网；
- 公网域名按国内、海外分流解析，兼顾访问速度与可用性；
- 自建本地 CA 签发内网证书，终端信任根证书后，内网 HTTPS 不再弹出不安全告警；
- 同时具备广告、跟踪域名拦截能力。

组件职责划分思路：

- **PowerDNS**：权威 DNS，托管 `home` 域，统一维护内网 A/AAAA、CNAME 记录；
- **SmartDNS**：分流解析层，实现 Split DNS，国内 / 境外域名走不同上游，私有域转发给 PowerDNS；
- **AdGuardHome**：局域网统一 DNS 入口，负责广告过滤、日志、客户端管控；
- **mkcert**：本地根 CA，签发 `*.home` 通配证书，供给反向代理对外提供 HTTPS。

整体架构分层清晰：**接入层（AdGuardHome）→ 分流层（SmartDNS）→ 私有权威层（PowerDNS）**，职责解耦，方便后续扩容与故障排查。

![局域网 DNS + HTTPS 整体架构](assets/architecture.svg)



## 2 组件简介

### 2.1 PowerDNS

PowerDNS 是开源 DNS 套件，包含 `pdns-server`（权威服务）、`pdns-recursor`（递归解析器）。本文使用 `pdns-server` 作为权威 DNS，托管 `home.` 域，内网主机、服务记录存入数据库（本文部署使用 MariaDB，后端也支持 PostgreSQL 等），方便批量管理域名。

### 2.2 SmartDNS

轻量跨平台 DNS 分流工具，核心能力为按域名规则分组，不同域名匹配不同上游；支持 TCP、DoH、DoT，非常适合做 Split DNS：公网域名分流，私有域名转发至 PowerDNS。

### 2.3 AdGuardHome

面向家庭局域网的 DNS 网关，支持广告与跟踪拦截、DNS 重写、访问日志、客户端区分。局域网所有设备 DNS 指向 AdGuardHome，AdGuardHome 的上游统一指向 SmartDNS，分流逻辑下沉到 SmartDNS，职责干净。

## 3 安装与配置

本节给出可直接运行的部署套件：三个组件分别放在 `adguard-home/`、`smart-dns/`、`power-dns/` 目录，统一改为 **macvlan** 网络，并提供 Linux（Bash）与 Windows（PowerShell）一键启动脚本。脚本会根据当前主机网络自动识别网卡、网段与网关，计算各容器在局域网中的静态 IP，渲染配置后执行 `docker compose up -d`。

### 3.1 目录结构

```text
lan-https-with-mkcert/
├── README.md
├── .env.example                      # 可选的网络 / IP / 凭据覆盖示例
├── assets/                           # SVG 示意图、验证截图与微信公众号封面（wechat-cover-*）
├── scripts/
│   ├── start.sh                      # Linux 一键启动（自动识别网段）
│   └── start.ps1                     # Windows 一键启动（自动识别网段）
├── adguard-home/
│   ├── docker-compose.yml
│   └── conf/
│       └── AdGuardHome.yaml.tmpl     # 配置模板，上游指向 __SMARTDNS_IP__
├── smart-dns/
│   ├── docker-compose.yml
│   ├── reload.sh                     # 热重载 SmartDNS 配置
│   └── data/etc/smartdns/
│       └── smartdns.conf.tmpl        # 配置模板，私有域上游指向 __PDNS_IP__
└── power-dns/
    ├── docker-compose.yml            # PowerDNS + MariaDB + Admin + phpMyAdmin
    └── Caddyfile.tpl                 # PowerDNS-Admin 内置 Caddy 配置（HTTP 80）
```

三个 `docker-compose.yml` 与原生产环境相比的改造点：

- **AdGuardHome**：原先是 `docker run --network host` 加一堆 `-p` 端口映射，现改为 external macvlan 网络并分配独立局域网 IP；配置里的 `upstream_dns` 由模板渲染为 SmartDNS 容器 IP。
- **SmartDNS**：原先是 `network_mode: host`，现改为 macvlan；`bind` 与 Web UI 监听改为 `0.0.0.0`；生产配置中的 `server 192.168.192.30` 改为模板占位符 `__PDNS_IP__`。仅保留配置骨架，不包含 500MB 的 `smartdns.db` 缓存库（首次启动自动生成）。
- **PowerDNS**：仅把对外提供服务的 `pdns-mysql-master`（53 / 80）、`pdns-admin-mysql`（80）、`phpmyadmin`（80）挂到 macvlan；`mariadb`、`pdns-mysql-slave`、`pdns-recursor-mysql` 仍留在内部 bridge `172.6.0.0/16`，数据库不直接暴露到局域网。原先的 host 端口映射全部去掉；`PDNS_webserver_allow_from` 由脚本自动填入识别到的局域网网段；Compose 顶层固定 `name: pdns`，沿用旧部署的容器名、网络名（`pdns_pdns-mysql`）和数据卷名（`pdns_mariadb`），迁移时数据库不丢。PowerDNS-Admin 直接使用官方镜像 `pschiffe/pdns-admin`，不引入 OIDC 登录与任何本地镜像构建。
- **安全项**：随仓库分发的 AdGuardHome 模板不再包含生产密码哈希，默认账号 `admin`、密码 `changeme`，首次登录后必须立即修改；PowerDNS/MariaDB 的默认口令与原部署保持一致（`my-secret-pw`、`secret`），全新部署前建议通过 `.env` 覆盖。

### 3.2 macvlan 网络与地址规划

使用 macvlan 后，每个容器在局域网里都是一台独立主机：有自己的 MAC 与 IP，不需要把 53/80 等端口映射到宿主机，减少端口冲突；代价是 **宿主机本身无法直接访问自己创建的 macvlan 容器 IP**（Linux macvlan 的固有特性），测试请从局域网其他设备发起。

![macvlan 网络与测试环境地址规划](assets/macvlan-network.svg)



脚本的自动识别逻辑：

1. 找到 IPv4 默认路由对应的网卡与网关（Linux：`ip -4 route show default`；Windows：`Get-NetRoute -DestinationPrefix 0.0.0.0/0`，自动跳过 WSL/vEthernet/Docker/VPN 等虚拟网卡）；
2. 读取该网卡的 IPv4 地址与掩码前缀，算出网段 CIDR 与广播地址；
3. 创建（或复用）名为 `lan-macvlan` 的外部 macvlan 网络，`parent` 为上一步识别到的网卡；
4. 按固定规则分配容器 IP，保证同一局域网内三台主机各自运行脚本时得到一致地址：
   - 前缀长度 `<= 24`（网段不小于 `/24`）：取网段内第一个 `/24` 的 `.250 ~ .254`；
   - 前缀长度 `> 24`（网段小于 `/24`）：取广播地址前的最后 5 个可用地址。

以本实战环境为例：三台主机的网卡地址分别为 `192.168.192.10/17`、`192.168.192.20/17`、`192.168.192.30/17`（线上正在使用，测试不要占用），识别到网段均为 `192.168.128.0/17`、网关 `192.168.128.1`。不覆盖时自动分配为 `192.168.128.250 ~ .254`；本仓库根目录的测试用 `.env`（已被 Git 忽略）将其覆盖为 `192.168.193.x`，当前测试环境配置如下：

| 容器 | 测试 IP | 监听端口 | 用途 |
| --- | --- | --- | --- |
| AdGuardHome | `192.168.193.10` | 53/udp,tcp、80/tcp | 局域网 DNS 入口、广告过滤、Web 管理 |
| SmartDNS | `192.168.193.20` | 53/udp,tcp、80/tcp | 国内外分流、私有域转发、Web UI |
| PowerDNS（master） | `192.168.193.30` | 53/udp,tcp、80/tcp | `home` 权威域、HTTP API |
| PowerDNS-Admin | `192.168.193.31` | 80/tcp | PowerDNS Web 管理（容器内 Caddy） |
| phpMyAdmin | `192.168.193.32` | 80/tcp | 数据库 Web 管理 |

渲染规则：

- AdGuardHome 的 `upstream_dns` → `SMARTDNS_IP`；
- SmartDNS 的 `server __PDNS_IP__ -group power-dns -exclude-default-group` → `PDNS_IP`；
- PowerDNS 的 `PDNS_webserver_allow_from` → `检测到的网段,172.6.0.0/16`。

![Split DNS 解析流程](assets/dns-resolution-flow.svg)



如果自动分配的地址与局域网里已有设备冲突，或默认路由网卡不是要使用的网卡，可在仓库根目录创建 `.env`（已被 Git 忽略）覆盖；测试环境（避开线上 `192.168.192.10/.20/.30`）可使用如下配置：

```bash
cp .env.example .env
# 编辑 .env，例如：
# MACVLAN_PARENT=eth0
# MACVLAN_SUBNET=192.168.128.0/17
# MACVLAN_GATEWAY=192.168.128.1
# ADGUARD_IP=192.168.193.10
# SMARTDNS_IP=192.168.193.20
# PDNS_IP=192.168.193.30
# PDNS_ADMIN_IP=192.168.193.31
# PHPMYADMIN_IP=192.168.193.32
```

也可以在命令行临时覆盖，例如 `ADGUARD_IP=192.168.193.10 sudo ./scripts/start.sh adguard-home`。三台主机必须处于同一二层网段（相同 subnet / prefix），否则跨主机的 `AdGuardHome → SmartDNS → PowerDNS` 链路无法互通。

### 3.3 前置条件

- **Linux**：Docker Engine 20.10+ 与 Docker Compose v2（`docker compose version` 可用）；以 root 或 `docker` 组用户执行；内核支持 macvlan（主流发行版默认支持）。宿主机接入 **有线网络** 最稳妥，部分 Wi-Fi AP 开启客户端隔离后会丢弃 macvlan 的二层帧。
- **Windows**：PowerShell 5.1+ 与 Docker CLI（Compose v2）。**重要限制**：macvlan 要求 Docker 守护进程能够直接看到局域网物理网卡，而 Docker Desktop 默认的 NAT 模式运行在 LinuxKit 虚拟机中，看不到物理网卡，因此无法直接用 macvlan 接入局域网。推荐做法是 Windows 11 22H2+ 开启 WSL2 镜像网络（`.wslconfig` 中 `networkingMode=mirrored`）并在 WSL 内安装原生 Docker Engine，然后使用 Linux 版 `scripts/start.sh`；若你的 Docker 守护进程确实能看到物理网卡（如 Linux 主机 / 桥接网卡的虚拟机），则可直接运行 `scripts/start.ps1`。脚本会对 Windows 默认路由网卡做物理网卡筛选并跳过虚拟网卡。
- **局域网防火墙 / 路由器**：放行 53/udp、53/tcp 及管理端口（80）到上述容器 IP；不要在路由器上开启“AP 隔离 / 客户端隔离”。
- 三台主机上的 Docker 需能拉取 `adguard/adguardhome`、`pymumu/smartdns`、`pschiffe/*`、`mariadb`、`phpmyadmin` 等镜像（国内环境可先配置镜像加速）。

### 3.4 Linux 一键启动

把整个 `lan-https-with-mkcert` 目录复制到三台主机（或在每台主机上克隆本仓库）：

```bash
cd lan-https-with-mkcert
chmod +x scripts/start.sh

# 在 adguard-home 主机执行
sudo ./scripts/start.sh adguard-home

# 在 smart-dns 主机执行
sudo ./scripts/start.sh smart-dns

# 在 power-dns 主机执行
sudo ./scripts/start.sh power-dns

# 如果三台服务跑在同一台 Docker 主机上，可一次全部启动
sudo ./scripts/start.sh all
```

脚本依次完成：识别网络 → 创建 `lan-macvlan` → 渲染 `*.tmpl` 为实际配置（目标文件已存在时跳过，保留界面里做过的修改）→ 写入各服务目录的 `.env` → `docker compose up -d` → 初始化 PowerDNS `home` 域记录与 PowerDNS-Admin 管理员账号 → 打印访问地址和默认凭据。常用附加操作：

```bash
# 修改了模板、或检测到的网段变化，需要重新生成配置（会覆盖已有配置）
sudo ./scripts/start.sh adguard-home --force-render

# 停止某个服务（外部 macvlan 网络与数据卷会保留）
cd power-dns && docker compose --env-file .env down

# 删除 macvlan 网络（确认没有容器在使用后）
docker network rm lan-macvlan
```

脚本输出示例：

```text
[lan-https] 识别到网卡 eth0：主机 192.168.192.10/17 → 网段 192.168.128.0/17，网关 192.168.128.1
[lan-https] 容器静态地址：AdGuardHome=192.168.193.10 SmartDNS=192.168.193.20 PowerDNS=192.168.193.30 PDNS-Admin=192.168.193.31 phpMyAdmin=192.168.193.32
[lan-https] 创建 macvlan 网络 lan-macvlan（parent=eth0 subnet=192.168.128.0/17 gateway=192.168.128.1）
[lan-https] 启动 adguard-home ...
```

如果 `lan-macvlan` 已存在但网段/网关/网卡与当前识别结果不一致，脚本会报错并提示删除重建或在 `.env` 中显式指定 `MACVLAN_*` 保持一致，避免误复用错误网络。

### 3.5 Windows 一键启动

在 `lan-https-with-mkcert` 目录打开 PowerShell：

```powershell
# 以管理员或 docker 用户可用的 PowerShell 执行
powershell -ExecutionPolicy Bypass -File .\scripts\start.ps1 adguard-home
powershell -ExecutionPolicy Bypass -File .\scripts\start.ps1 smart-dns
powershell -ExecutionPolicy Bypass -File .\scripts\start.ps1 power-dns
powershell -ExecutionPolicy Bypass -File .\scripts\start.ps1 all
```

重新渲染模板配置时加 `-ForceRender`；临时覆盖地址示例：

```powershell
$env:ADGUARD_IP = '192.168.193.10'
.\scripts\start.ps1 adguard-home
```

Windows 脚本与 Linux 脚本的检测、地址分配、配置渲染规则完全一致。若在 Docker Desktop 默认 NAT 模式下运行，创建 macvlan 网络或启动容器时会出现找不到 `parent` 网卡 / 网络不可达的错误，此时请按 3.3 节改用 WSL2 镜像网络 + WSL 内 Docker Engine（执行 `./scripts/start.sh`），或把部署放到能桥接到局域网的 Linux 主机 / 虚拟机。

### 3.6 各组件配置说明

#### 3.6.1 AdGuardHome

- 入口：`http://<ADGUARD_IP>`，DNS：`<ADGUARD_IP>:53`；
- 首次登录：模板内置账号 `admin` / `changeme`，登录后立即在【设置 → 常规设置】修改密码；
- 配置实际路径：`adguard-home/conf/AdGuardHome.yaml`（由 `AdGuardHome.yaml.tmpl` 渲染）；工作目录 `adguard-home/work/` 保存过滤规则、查询日志与统计；
- `upstream_dns` 已指向 SmartDNS 容器 IP；广告过滤规则与自定义规则沿用原生产配置，可按需在 Web 界面调整。注意：在 Web 界面修改后的配置不会回写模板，若再次执行 `--force-render` 会恢复模板内容，重要修改建议同步更新 `AdGuardHome.yaml.tmpl`。

#### 3.6.2 SmartDNS

- 入口：`http://<SMARTDNS_IP>`（Web UI），DNS：`<SMARTDNS_IP>:53`；
- 配置实际路径：`smart-dns/data/etc/smartdns/smartdns.conf`（由模板渲染）。模板中已设置：
  - `bind 0.0.0.0:53`、`smartdns-ui.ip http://0.0.0.0:80`，适配 macvlan 的 IPv4 地址；
  - `server <PDNS_IP> -group power-dns -exclude-default-group` 与 `nameserver /home/power-dns`：`home` 私有域转发给 PowerDNS；
  - 公网上游 `223.6.6.6`、`8.8.8.8`、`114.114.114.114` 以及 `duhongming.top` 相关分流规则，可按自己的域名调整；
- 登录凭据：模板已写入 `smartdns-ui.user` / `smartdns-ui.password`，默认账号 `admin` / `changeme`（可在根目录 `.env` 中用 `SMARTDNS_UI_USER` / `SMARTDNS_UI_PASSWORD` 覆盖），首次登录后请修改；
- 修改配置后热重载：`./smart-dns/reload.sh`（等价于 `docker exec smartdns /bin/sh -c 'kill -HUP 1'`）；
- 数据目录 `smart-dns/data/var/`（缓存库、审计日志）首次运行自动生成，不随仓库分发。

#### 3.6.3 PowerDNS / PowerDNS-Admin / phpMyAdmin

- 服务与地址：权威 DNS `53` 与 Web API `80` 在 `<PDNS_IP>`；PowerDNS-Admin 在 `http://<PDNS_ADMIN_IP>`；phpMyAdmin 在 `http://<PHPMYADMIN_IP>`；
- 内部网络：`mariadb`、`pdns-mysql-slave`、`pdns-recursor-mysql` 仅在 `172.6.0.0/16` 内部 bridge 通信；PowerDNS 主从同步的 AXFR 仍走内部地址 `172.6.0.20` / `172.6.0.21`；
- 数据卷：`pdns_mariadb` 保存 PowerDNS 与 PowerDNS-Admin 数据库。沿用旧主机数据时无需迁移数据卷（项目名固定为 `pdns`）；启动脚本会自动创建/补齐 `home` 域以及 `adguard-home.home`、`smart-dns.home`、`power-dns.home` 三条 A 记录（指向当前 `ADGUARD_IP` / `SMARTDNS_IP` / `PDNS_IP`）；其余 `home` 记录可在 PowerDNS-Admin 中维护；
- 登录方式：PowerDNS-Admin 使用官方镜像 `pschiffe/pdns-admin`，不启用 OIDC，直接在 Web 界面使用本地账号登录。启动脚本会在 `powerdnsadmin` 数据库中确保存在本地 Administrator 账号，默认 `admin` / `changeme`（邮箱 `admin@example.com`，可通过根目录 `.env` 的 `PDNS_ADMIN_USER` / `PDNS_ADMIN_PASSWORD` / `PDNS_ADMIN_EMAIL` 覆盖；若已存在同名用户则保持不变），首次登录后请立即修改；
- 会话密钥：新版 PowerDNS-Admin（`pschiffe/pdns-admin` 最新镜像）启动时强制要求 `PDNS_ADMIN_SECRET_KEY`（至少 32 字符）和 `PDNS_ADMIN_SALT`（29 字符 bcrypt salt）；启动脚本检测到缺失会自动随机生成并追加到根目录 `.env`，之后每次启动复用同一组值；
- phpMyAdmin 登录：使用 MariaDB 账号 `root` / `<MYSQL_ROOT_PASSWORD>`（默认为 `my-secret-pw`，可在根目录 `.env` 覆盖）；
- 默认凭据（MariaDB root / PowerDNS API Key）与原部署一致，全新部署建议在根目录 `.env` 中覆盖 `MYSQL_ROOT_PASSWORD`、`PDNS_ADMIN_SQLA_DB_PASSWORD`、`PDNS_API_KEY` 后首次启动；已有数据卷继续使用原值。

#### 3.6.4 签发 `*.home` 通配证书

DNS 链路就绪后，在一台已安装 mkcert 的机器上为反向代理签发证书（根证书分发见第 4 节）：

```bash
mkcert -install                                   # 安装本地根 CA
mkdir -p certs
mkcert -cert-file certs/home.pem -key-file certs/home-key.pem '*.home' home
mkcert -CAROOT                                    # 查看 rootCA.pem 所在目录
```

把 `certs/home.pem` 与 `certs/home-key.pem` 挂载到 Nginx / OpenResty / Traefik 等反向代理即可。

### 3.7 从旧部署迁移与验证

若三台主机上已有 `docker run` / `docker-compose` 旧部署，按下面顺序切换（数据不丢）：

1. **备份**：分别备份 `/root/adguardhome`、`/root/smartdns`、`/root/pdns`，以及 `pdns_mariadb` 数据卷（`docker run --rm -v pdns_mariadb:/data -v "$PWD":/backup alpine tar czf /backup/pdns_mariadb.tgz -C /data .`）；
2. **拷贝需要保留的运行时数据**（可选）：
   - AdGuardHome：`/root/adguardhome/work/` → `lan-https-with-mkcert/adguard-home/work/`；若想完全沿用旧配置，把旧 `AdGuardHome.yaml` 复制为 `adguard-home/conf/AdGuardHome.yaml` 并把 `upstream_dns` 改为新的 SmartDNS IP（否则直接使用模板即可）；
   - SmartDNS：`/root/smartdns/data/var/` → `lan-https-with-mkcert/smart-dns/data/var/`；
   - PowerDNS：数据库在同一台主机的 `pdns_mariadb` 卷中，保持卷名即可自动复用；
3. **停掉旧容器**（保留数据卷）：

   ```bash
   # adguard-home 主机
   docker rm -f adguardhome
   # smart-dns 主机
   cd /root/smartdns && docker compose down
   # power-dns 主机
   cd /root/pdns && docker compose down
   ```

4. **启动新部署**：在三台主机分别执行 3.4 节对应命令；
5. **切换客户端 DNS**：把路由器 DHCP 下发的 DNS、各主机静态配置的 DNS 从旧地址（如 `192.168.192.10`）改为新的 `<ADGUARD_IP>`（测试环境为 `192.168.193.10`）；启动脚本已自动把 `adguard-home.home`、`smart-dns.home`、`power-dns.home` 三条记录更新为新地址，其余 `*.home` 记录可在 PowerDNS-Admin 中按需更新；
6. **验证链路**（**从局域网其他设备执行**，不要在被测容器所在宿主机上测）：

   ```bash
   # 公网域名：AdGuard → SmartDNS → 公网上游
   dig @192.168.193.10 www.baidu.com +short

   # 私有域（home 域）：启动脚本已自动写入以下三条记录
   #   adguard-home.home -> 192.168.193.10
   #   smart-dns.home    -> 192.168.193.20
   #   power-dns.home    -> 192.168.193.30
   dig @192.168.193.10 adguard-home.home +short   # 期望 192.168.193.10
   dig @192.168.193.10 smart-dns.home +short      # 期望 192.168.193.20
   dig @192.168.193.10 power-dns.home +short      # 期望 192.168.193.30

   # 逐级排查：SmartDNS → PowerDNS
   dig @192.168.193.20 adguard-home.home +short
   dig @192.168.193.30 adguard-home.home +short

   curl -I http://192.168.193.31                 # PowerDNS-Admin
   ```

   Windows 可用 `Resolve-DnsName adguard-home.home -Server 192.168.193.10`。

#### 3.7.1 验证结果截图

1. **AdGuardHome 查询日志**：`adguard-home.home`、`smart-dns.home`、`power-dns.home` 与公网域名 `www.baidu.com` 均正常处理，内网入口工作正常。

   ![AdGuardHome 查询日志](assets/adguardhome-query-log.png)

2. **SmartDNS 查询日志**：私有域 `*.home` 命中 `power-dns` 分组（转发给 PowerDNS），`www.baidu.com` 走 `Default` 分组（公网上游），分流规则生效。

   ![SmartDNS 查询日志](assets/smartdns-query-log.png)

3. **PowerDNS-Admin `home` 域记录**：`adguard-home`、`smart-dns`、`power-dns` 三条 A 记录分别指向 `192.168.193.10`、`192.168.193.20`、`192.168.193.30`，即 macvlan 容器的测试地址。

   ![PowerDNS-Admin home 域记录](assets/powerdns-home-zone.png)

macvlan 常见问题：宿主机 ping 不通本机容器 IP 属于正常现象；容器网络不通先确认 `parent` 网卡正确、交换机/路由器未开启端口或客户端隔离、无线网卡是否被 AP 隔离；IP 冲突时在根目录 `.env` 覆盖 `*_IP` 后重新执行脚本；修改网段或模板后用 `--force-render` 重新生成配置。

## 4 内网其他电脑 / 移动设备安装 mkcert CA 公钥

> 安全前置：只分发 `rootCA.pem`（公钥证书）；`rootCA-key.pem` 根私钥严禁分发，一旦泄露内网信任体系完全失效。该 CA 仅用于 `*.home` 内网私有域名，不可用于公网域名。证书建议放在内网静态网页、Samba 提供下载，禁止暴露到公网。

### 4.1 Windows

图形向导（推荐，全局信任）

1. 下载 `rootCA.pem`，重命名为 `rootCA.crt`；
2. 双击证书 →【安装证书】→ 存储位置选择 **本地计算机**（管理员权限）→ 下一步；
3. 勾选【将所有证书放入下列存储】→ 浏览，选择 **受信任的根证书颁发机构**；
4. 确认导入；
5. 验证：`certutil -verify rootCA.crt`，重启浏览器访问 `https://xxx.home`。Chrome、Edge 默认跟随系统证书库。

PowerShell（管理员）

```
Import-Certificate -FilePath "C:\path\rootCA.crt" -CertStoreLocation "Cert:\LocalMachine\Root"
```

### 4.2 Linux

Debian / Ubuntu

```
sudo cp rootCA.pem /usr/local/share/ca-certificates/mkcert-root.crt
sudo update-ca-certificates
```

Rocky / CentOS / RHEL / Fedora

```
sudo cp rootCA.pem /etc/pki/ca-trust/source/anchors/mkcert-root.crt
sudo update-ca-trust extract
```

补充说明：

- curl、wget 默认读取系统 CA；
- Java 需要单独导入到 JDK `cacerts`；
- Node.js 可使用环境变量：`NODE_EXTRA_CA_CERTS=/path/rootCA.pem`；
- 证书链校验：`openssl s_client -connect service.home:443`。

### 4.3 macOS

图形界面

1. 双击 `rootCA.pem`，唤起钥匙串访问，存储选择 **系统（System）**，输入管理员密码；
2. 在钥匙串找到 `mkcert development CA` → 显示简介 → 信任：使用此证书时 → **始终信任**；
3. 保存配置。

命令行

```
sudo security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain rootCA.pem
```

### 4.4 Android

1. 内网下载 `rootCA.pem`；路径：设置 → 安全与隐私 → 更多安全设置 → 加密与凭据 → 安装证书 → CA 证书，选中文件，命名后安装为**用户证书**；
2. 限制：Android 11+，用户证书默认不被 Chrome 用于 HTTPS 校验；全局生效需要 root，将证书按哈希命名放入 `/system/etc/security/cacerts/`；
3. 非 root 备选：Firefox 支持独立导入证书：设置 → 隐私与安全 → 安全 → 证书 → 查看证书 → 证书颁发机构 → 导入。

### 4.5 iOS / iPadOS

1. 内网网页下载证书，系统识别为配置描述文件；
2. 设置 → 已下载描述文件，完成证书安装；
3. 必须手动开启信任：设置 → 通用 → 关于本机 → 证书信任设置，打开 mkcert CA 的信任开关；
4. Safari 正常信任；第三方 App 受 ATS 策略约束，部分 App 不读取系统证书库。

### 4.6 OpenWrt / 树莓派 等嵌入式设备

```
opkg install ca-certificates
cp rootCA.pem /etc/ssl/certs/
update-ca-certificates
```

老旧 IoT 设备大多不支持自定义根证书，只能看对应应用是否支持单独指定 CA。

## 5 常见问题排查清单（PowerDNS + *.home 场景）

1. **证书导入成功，浏览器仍然告警**
   - 确认证书 SAN 包含 `xxx.home` / `*.home`；`nslookup xxx.home` 确认解析结果来自 PowerDNS；
   - 确认证书导入到【受信任的根证书颁发机构】，不是中级证书；
   - 完全关闭浏览器进程，清除证书缓存重试。
2. **域名解析异常**
   - 逐级验证 AdGuardHome → SmartDNS → PowerDNS 链路；
   - 确认客户端搜索域已配置为 `home`（例如 `/etc/resolv.conf` 中的 `search home`），裸主机名可以自动补全。
3. **证书有效期**

   mkcert 根证书自带有效期，到期后所有终端需要重新导入新根证书。长期维护内网服务，可以考虑切换 localca 等替代方案。

4. **批量分发建议**

   Linux / macOS 服务器：Ansible 批量推送；企业终端：MDM 下发证书；普通局域网终端：内网静态页面统一下载。

## 6 收尾

DNS 链路稳定跑通、根证书在各终端信任完成后，在 Nginx / OpenResty / Traefik 反向代理配置 HTTPS，加载 mkcert 签发的 `*.home` 证书，即可实现内网所有 `*.home` 服务 HTTPS 访问无安全警告。