# 本地 HTTPS 实践：mkcert + Nginx/OpenResty/Traefik 本地可信 HTTPS 方案

## TLDR

很多现代 Web 能力、开发工具都强制要求 HTTPS 安全上下文，普通 HTTP 域名会直接禁用相关能力：网页剪贴板读写、deepseek-harness 对外访问、VSCode Web 版等。原生 OpenSSL 自签证书访问时浏览器持续告警，还需要手动导入根证书，体验很差。

本文采用 `mkcert` 生成本地可信 CA 和域名证书，配合三种主流反向代理（Nginx / OpenResty / Traefik）做 TLS 终止，后端服务继续保持 HTTP，由网关统一处理 HTTPS 加密解密，满足这类开发工具的安全策略限制。

## 1 为什么这些场景强制 HTTPS

浏览器有 **Secure Context（安全上下文）** 策略，只有 HTTPS 或者 `localhost` 才属于安全上下文，普通 HTTP 自定义域名会被降级限制：

1. **剪贴板 API（Clipboard）**：非安全上下文禁止读写剪贴板，网页无法复制、粘贴；
2. **deepseek-harness**：对外访问能力依赖安全上下文，HTTP 环境直接不可用；
3. **VSCode Web 版（code-server）**：官方限制，非 HTTPS 域名无法正常运行；
4. 其他常见：WebRTC、ServiceWorker、PWA、地理位置等。

> 注意：`127.0.0.1 / localhost` 天然属于安全上下文，但如果你使用自定义域名（如 `vscode.local`、`deepseek-harness.local`）访问，就必须配置 HTTPS。

## 2 方案选型一览

### 2.1 什么是 mkcert

mkcert 是一个简单的本地证书生成工具，它会自动创建本地根 CA，并且自动把根证书安装到操作系统、Chrome、Firefox 等浏览器信任库。用这个 CA 签发的域名证书，本机访问不会弹出安全告警，相比原生 openssl 自签省去大量手动信任操作。

### 2.2 反向代理对比

| 反向代理 | 核心特点 | 适合场景 |
| --- | --- | --- |
| Nginx | 稳定成熟、配置简单、资料极多 | 单机本地开发、简单内网网关，只做 TLS 转发（code-server / deepseek-harness 单服务） |
| OpenResty | 基于 Nginx，内置 Lua 扩展能力 | 网关层需要自定义逻辑：动态路由、鉴权、限流、自定义响应 |
| Traefik | 声明式配置、支持服务自动发现、容器友好 | Docker / K3s 容器环境、多服务统一入口（同时托管 vscode、deepseek-harness、多个 web 服务） |

## 3 mkcert 安装与证书签发

### 3.1 安装 mkcert

https://github.com/FiloSottile/mkcert#installation

- macOS

```bash
brew install mkcert

# 安装本地根 CA，自动加入系统信任库
mkcert -install
```

- Ubuntu / Debian

```bash
sudo apt install mkcert

# 安装本地根 CA，自动加入系统信任库
mkcert -install
```

- Windows（PowerShell，choco, scoop）

```bash
scoop bucket add extras
scoop install mkcert
# or
choco install mkcert

# 安装本地根 CA，自动加入系统信任库
mkcert -install
```

- 查看 CA 根证书目录，后续跨设备信任需要用到：

```bash
mkcert -CAROOT
```

#### 一键安装脚本

手动安装比较繁琐，尤其 Debian / Ubuntu 还需要额外安装 `libnss3-tools`，否则缺少 `certutil` 会导致 `mkcert -install` 无法让 Firefox 信任本地 CA。仓库提供了自动脚本：会检测并安装 mkcert、补齐 NSS 的 `certutil`（Linux 按发行版安装 `libnss3-tools` / `nss-tools` 等，macOS 通过 Homebrew 安装 `nss`），最后执行 `mkcert -install`。

- Linux / macOS：

```bash
# GitHub
curl -fsSL https://raw.githubusercontent.com/duhongming1990/blog/refs/heads/main/local-https-with-mkcert/scripts/install-mkcert.sh | bash

# Gitee（国内推荐）
curl -fsSL https://raw.giteeusercontent.com/duhongming/blog/raw/main/local-https-with-mkcert/scripts/install-mkcert.sh | bash
```

- Windows（PowerShell，使用 winget / scoop / choco 安装 mkcert，Windows 自带 `certutil`）：

```powershell
# GitHub
irm https://raw.githubusercontent.com/duhongming1990/blog/refs/heads/main/local-https-with-mkcert/scripts/install-mkcert.ps1 | iex

# Gitee（国内推荐）
irm https://raw.giteeusercontent.com/duhongming/blog/raw/main/local-https-with-mkcert/scripts/install-mkcert.ps1 | iex
```

也可以克隆仓库后，在 `local-https-with-mkcert` 目录下直接执行：

```bash
bash scripts/install-mkcert.sh
```

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\install-mkcert.ps1
```

脚本可重复执行：已安装的 mkcert / certutil 会自动跳过；执行过程需要访问包管理器源或 GitHub（用于查询版本和下载 mkcert 官方二进制）。

### 3.2 签发证书

这里以 `mkcert.learn` 为例，一次性签发主域名和泛域名：

```bash
mkcert -key-file mkcert.learn-key.pem -cert-file mkcert.learn.pem "mkcert.learn" "*.mkcert.learn"
```

执行成功后输出两个核心文件：

- `mkcert.learn.pem`：证书文件
- `mkcert.learn-key.pem`：私钥文件

建议统一放入 `certs` 目录，方便网关挂载读取。下文各方案 demo 会在各自目录下按自己的域名单独签发证书，证书私钥不要提交到 Git 仓库。

> 注意：本文的 Docker demo 针对 **Linux** 环境（Nginx / OpenResty 使用 `network_mode: host`，Traefik 直接占用宿主机 80 / 443 端口）。虽然上文给出了 macOS / Windows 的 mkcert 安装方式，但 Docker Desktop 的 host 网络模式与 Linux 行为不同，直接照搬 demo 可能无法访问；macOS / Windows 建议使用 WSL2 或 Linux 虚拟机运行 demo，或自行改为端口映射方式。

## 4 方案一：Nginx 配置

架构链路：浏览器 → `https://nginx.mkcert.learn` → Nginx 解密 TLS → 后端 HTTP 服务（示例 demo 默认返回 Nginx 欢迎页，配置注释中给出了反向代理写法。注意 `network_mode: host` 下 Nginx 已占用 80 端口，后端服务需监听其他端口，如 `http://127.0.0.1:8080`）

示例目录：[nginx-https/](nginx-https/)

核心配置：

- `docker-compose.yaml`：使用 `nginx:latest`，`network_mode: host`，挂载 `./conf.d` 和只读证书目录 `./certs`；
- `conf.d/default.conf`：
  - 80 端口将 HTTP 请求 301 跳转到 HTTPS；
  - 443 端口开启 `ssl`，加载 `nginx.mkcert.learn.pem` 和 `nginx.mkcert.learn-key.pem`；
  - 启用 TLSv1.2 / TLSv1.3，配置加密套件；
  - 默认返回 Nginx 欢迎页，注释中给出了反向代理后端服务及 `X-Forwarded-*` 请求头的写法，接入 code-server / deepseek-harness 时取消注释即可。

使用步骤：

```bash
# 1. 添加 hosts
sudo sh -c 'echo "127.0.0.1 nginx.mkcert.learn" >> /etc/hosts'

# 2. 生成证书
mkdir certs && cd certs
mkcert -key-file nginx.mkcert.learn-key.pem -cert-file nginx.mkcert.learn.pem "nginx.mkcert.learn" "*.nginx.mkcert.learn"
cd ..

# 3. 启动容器
docker compose up -d
```

浏览器验证：`https://nginx.mkcert.learn/`，证书受信任、无告警。

![Nginx 测试结果](nginx-https/result.png)

## 5 方案二：OpenResty 配置

OpenResty 底层兼容 Nginx，HTTPS、反向代理基础配置和 Nginx 完全一致，优势是可以在网关层嵌入 Lua 实现自定义逻辑。

示例目录：[openresty-https/](openresty-https/)

与 Nginx 方案的差异：

- 镜像使用 `openresty/openresty:latest`；
- 默认站点根目录为 `/usr/local/openresty/nginx/html`；
- 证书域名为 `openresty.mkcert.learn` / `*.openresty.mkcert.learn`。

使用步骤：

```bash
# 1. 添加 hosts
sudo sh -c 'echo "127.0.0.1 openresty.mkcert.learn" >> /etc/hosts'

# 2. 生成证书
mkdir certs && cd certs
mkcert -key-file openresty.mkcert.learn-key.pem -cert-file openresty.mkcert.learn.pem "openresty.mkcert.learn" "*.openresty.mkcert.learn"
cd ..

# 3. 启动容器
docker compose up -d
```

浏览器验证：`https://openresty.mkcert.learn/`。

![OpenResty 测试结果](openresty-https/result.png)

## 6 方案三：Traefik 配置（文件证书模式，容器优先）

> 注意：这里不使用 Traefik ACME 自动证书，而是用 file provider 加载 mkcert 本地证书，适配内网域名，适合同时托管 code-server、deepseek-harness。

示例目录：[traefik-https/](traefik-https/)

核心配置：

- `docker-compose.yaml`：
  - 同时启用 Docker provider（`--providers.docker=true`）和文件 provider（`--providers.file.directory=/etc/traefik/dynamic`）；
  - 定义 `web`（80）和 `websecure`（443，开启 TLS）两个入口，仅映射 80 / 443 端口；
  - 挂载 Docker socket、`./certs:/certs:ro` 和 `./dynamic:/etc/traefik/dynamic:ro`；
  - 通过容器 labels 声明路由：`dashboard.traefik.mkcert.learn` 指向 `api@internal` 仪表盘，`whoami.traefik.mkcert.learn` 指向 `whoami` 服务；
  - 配置 `redirect-to-https` 中间件，将 `web`（80）入口的 HTTP 请求永久重定向到 HTTPS；
- `dynamic/tls.yml`：声明 `/certs/traefik.mkcert.learn.pem` 与对应私钥，供 file provider 加载。

使用步骤：

```bash
# 1. 添加 hosts
sudo sh -c 'echo "127.0.0.1 dashboard.traefik.mkcert.learn" >> /etc/hosts'
sudo sh -c 'echo "127.0.0.1 whoami.traefik.mkcert.learn" >> /etc/hosts'

# 2. 生成证书
mkdir -p certs && cd certs
mkcert -key-file traefik.mkcert.learn-key.pem -cert-file traefik.mkcert.learn.pem "traefik.mkcert.learn" "*.traefik.mkcert.learn"
cd ..

# 3. 启动容器
docker compose up -d
```

浏览器验证：

- Dashboard：`https://dashboard.traefik.mkcert.learn/`

![Traefik Dashboard 测试结果](traefik-https/dashboard.png)

- Whoami：`https://whoami.traefik.mkcert.learn/`

![Traefik Whoami 测试结果](traefik-https/whoami.png)

## 7 本地 Hosts 解析（必做）

修改 hosts，将示例域名指向本机 127.0.0.1：

```
127.0.0.1 nginx.mkcert.learn
127.0.0.1 openresty.mkcert.learn
127.0.0.1 dashboard.traefik.mkcert.learn
127.0.0.1 whoami.traefik.mkcert.learn
```

- Windows：`C:\Windows\System32\drivers\etc\hosts`
- macOS / Linux：`/etc/hosts`

macOS / Linux 可以执行下面这段脚本，先检查再追加，重复执行不会产生重复记录：

```bash
add_host() {
  local host="$1"
  if grep -qE "^[[:space:]]*127\.0\.0\.1[[:space:]]+${host//./\\.}([[:space:]#]|$)" /etc/hosts; then
    echo "已存在：$host"
  else
    echo "127.0.0.1 $host" | sudo tee -a /etc/hosts >/dev/null
    echo "已添加：$host"
  fi
}

add_host nginx.mkcert.learn
add_host openresty.mkcert.learn
add_host dashboard.traefik.mkcert.learn
add_host whoami.traefik.mkcert.learn
```

修改完成后，浏览器访问上述 HTTPS 域名即可进入安全上下文。实际接入 code-server / deepseek-harness 时，把对应域名替换进去即可，剪贴板、deepseek-harness 对外访问、VSCode Web 全部正常可用。

## 8 验证证书是否正常

在 `local-https-with-mkcert/nginx-https` 目录执行：

```bash
# 查看证书信息
openssl x509 -in certs/nginx.mkcert.learn.pem -text -noout

# curl 测试
curl -Iv https://nginx.mkcert.learn
```

正常情况不会报 SSL 证书警告。

## 9 常见踩坑汇总

1. **信任范围仅限本机**
mkcert 的根 CA 只在执行 `mkcert -install` 的机器生效。其他手机、电脑访问该域名依然告警；跨内网设备使用，需要分发并手动安装根证书。另外在 Linux 上让 Firefox 信任本地 CA 需要 `certutil`，Debian / Ubuntu 可先安装 `libnss3-tools`，否则 `mkcert -install` 可能失败；也可以直接使用上文的一键安装脚本自动处理。
2. **证书文件权限问题**
反向代理运行用户必须有证书、私钥文件的可读权限，权限不足会直接启动失败。
3. **泛域名边界**
`*.mkcert.learn` 仅匹配一级子域名，不能匹配 `a.b.mkcert.learn` 这种多级子域名。多级域名需要单独签发，或在签发时显式列出。
4. **容器路径混淆**
容器模式下很容易把宿主机路径写进配置文件，导致找不到证书。
5. **缺少 X-Forwarded-Host / X-Forwarded-Proto**
VSCode Web、deepseek-harness 很依赖这两个 header，漏配会出现跳转循环、重定向地址或协议错误等诡异问题。
6. **不要上生产**
公网正式域名请使用 Let’s Encrypt、阿里云 / 腾讯云正规证书，mkcert 仅用于本地内网。

## 10 选型总结

- 简单本地开发、单服务（只跑 code-server / deepseek-harness）：优先 Nginx
- 需要网关自定义逻辑、Lua 扩展：选择 OpenResty
- Docker / K3s 容器集群、多服务统一网关、自动化管理：优先 Traefik

## 11 结语

剪贴板、deepseek-harness、VSCode Web 这类能力依赖浏览器安全上下文。借助 mkcert 生成可信内网证书，再由反向代理统一终止 TLS，后端业务服务继续保持 HTTP，是本地开发满足 HTTPS 安全策略最简单、维护成本最低的一套方案。

## References

- mkcert：[https://github.com/FiloSottile/mkcert](https://github.com/FiloSottile/mkcert)
- mkcert 安装说明：[https://github.com/FiloSottile/mkcert#installation](https://github.com/FiloSottile/mkcert#installation)
- MDN Secure Contexts：[https://developer.mozilla.org/en-US/docs/Web/Security/Secure_Contexts](https://developer.mozilla.org/en-US/docs/Web/Security/Secure_Contexts)
- Nginx HTTPS 配置：[https://nginx.org/en/docs/http/configuring_https_servers.html](https://nginx.org/en/docs/http/configuring_https_servers.html)
- OpenResty 官方文档：[https://openresty.org/en/](https://openresty.org/en/)
- Traefik 官方文档：[https://doc.traefik.io/traefik/](https://doc.traefik.io/traefik/)
- Traefik Docker 基础示例：[https://doc.traefik.io/traefik/expose/docker/basic/](https://doc.traefik.io/traefik/expose/docker/basic/)
- code-server：[https://github.com/coder/code-server](https://github.com/coder/code-server)
