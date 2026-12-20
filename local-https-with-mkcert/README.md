# 本地 HTTPS 实践：mkcert + Nginx/OpenResty/Traefik 本地可信 HTTPS 方案

## TLDR

很多现代 Web 能力、开发工具都强制要求 HTTPS 安全上下文，普通 HTTP 域名会直接禁用相关能力：网页剪贴板读写、OpenClaw 对外访问、VSCode Web 版等。原生 OpenSSL 自签证书访问时浏览器持续告警，还需要手动导入根证书，体验很差。

本文采用 `mkcert` 生成本地可信 CA 和域名证书，配合三种主流反向代理（Nginx / OpenResty / Traefik）做 TLS 终止，后端服务继续保持 HTTP，由网关统一处理 HTTPS 加密解密，满足这类开发工具的安全策略限制。

## 1 为什么这些场景强制 HTTPS

浏览器有 **Secure Context（安全上下文）** 策略，只有 HTTPS 或者 `localhost` 才属于安全上下文，普通 HTTP 自定义域名会被降级限制：

1. **剪贴板 API（Clipboard）**：非安全上下文禁止读写剪贴板，网页无法复制、粘贴；
2. **OpenClaw**：对外访问能力依赖安全上下文，HTTP 环境直接不可用；
3. **VSCode Web 版（code-server）**：官方限制，非 HTTPS 域名无法正常运行；
4. 其他常见：WebRTC、ServiceWorker、PWA、地理位置等。

> 
> 注意：`127.0.0.1 / localhost` 天然属于安全上下文，但如果你使用自定义域名（如 `vscode.local`、openclaw.local）访问，就必须配置 HTTPS。

## 2 方案选型一览

### 2.1 什么是 mkcert

mkcert 是一个简单的本地证书生成工具，它会自动创建本地根 CA，并且自动把根证书安装到操作系统、Chrome、Firefox 等浏览器信任库。用这个 CA 签发的域名证书，本机访问不会弹出安全告警，相比原生 openssl 自签省去大量手动信任操作。

### 2.2 反向代理对比

表格

| 反向代理 | 核心特点 | 适合场景 |
| --- | --- | --- |
| Nginx | 稳定成熟、配置简单、资料极多 | 单机本地开发、简单内网网关，只做 TLS 转发（code-server / OpenClaw 单服务） |
| OpenResty | 基于 Nginx，内置 Lua 扩展能力 | 网关层需要自定义逻辑：动态路由、鉴权、限流、自定义响应 |
| Traefik | 声明式配置、支持服务自动发现、容器友好 | Docker / K3s 容器环境、多服务统一入口（同时托管 vscode、openclaw、多个 web 服务） |

## 3 mkcert 安装与证书签发

### 3.1 安装 mkcert

https://github.com/Filosottile/mkcert#installation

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

### 3.2 签发证书
这里直接一次性签发我们需要的域名：`mkcert.learn`，也可以追加泛域名

```bash
mkcert -key-file mkcert.learn-key.pem -cert-file mkcert.learn.pem "mkcert.learn" "*.mkcert.learn"
```
执行成功后输出两个核心文件：

- `mkcert.learn.pem`：证书文件
- `mkcert.learn-key.pem`：私钥文件

建议统一目录存放，方便网关挂载读取：
```bash
mkdir certs
```

## 4 方案一：Nginx 配置

架构链路：浏览器 → `https://nginx.mkcert.learn` → Nginx 解密 TLS → 后端 `http://127.0.0.1:80`

示例目录：[nginx-https/](nginx-https/)

核心配置：

- `docker-compose.yaml`：使用 `nginx:latest`，`network_mode: host`，挂载 `./conf.d` 和只读证书目录 `./certs`；
- `conf.d/default.conf`：
  - 80 端口将 HTTP 请求 301 跳转到 HTTPS；
  - 443 端口开启 `ssl`，加载 `nginx.mkcert.learn.pem` 和 `nginx.mkcert.learn-key.pem`；
  - 启用 TLSv1.2 / TLSv1.3，配置加密套件；
  - 默认返回 Nginx 欢迎页，注释中给出了反向代理后端服务及 `X-Forwarded-*` 请求头的写法，接入 code-server / OpenClaw 时取消注释即可。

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

> 
> 注意：这里不使用 Traefik ACME 自动证书，而是用 file provider 加载 mkcert 本地证书，适配内网域名，适合同时托管 code-server、openclaw。
>

示例目录：[traefik-https/](traefik-https/)

核心配置：

- `docker-compose.yaml`：
  - 同时启用 Docker provider（`--providers.docker=true`）和文件 provider（`--providers.file.directory=/etc/traefik/dynamic`）；
  - 定义 `web`（80）和 `websecure`（443，开启 TLS）两个入口；
  - 挂载 Docker socket、`./certs:/certs:ro` 和 `./dynamic:/etc/traefik/dynamic:ro`；
  - 通过容器 labels 声明路由：`dashboard.traefik.mkcert.learn` 指向 `api@internal` 仪表盘，`whoami.traefik.mkcert.learn` 指向 `whoami` 服务；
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

修改完成后，浏览器访问上述 HTTPS 域名即可进入安全上下文。实际接入 code-server / OpenClaw 时，把对应域名替换进去即可，剪贴板、OpenClaw 对外访问、VSCode Web 全部正常可用。

## 8 验证证书是否正常

```bash
# 查看证书信息
openssl x509 -in local-https-with-mkcert/nginx-https/certs/nginx.mkcert.learn.pem -text -noout

# curl 测试
curl -v https://nginx.mkcert.learn
```

正常情况不会报 SSL 证书警告。

## 9 常见踩坑汇总

1. **信任范围仅限本机**
mkcert 的根 CA 只在执行 `mkcert -install` 的机器生效。其他手机、电脑访问该域名依然告警；跨内网设备使用，需要分发并手动安装根证书。
2. **证书文件权限问题**
反向代理运行用户必须有证书、私钥文件的可读权限，权限不足会直接启动失败。
3. **泛域名边界**
`*.local` 仅匹配一级子域名，不能匹配 `a.b.local` 这种多级子域名。多级域名需要单独签发。
4. **容器路径混淆**
容器模式下很容易把宿主机路径写进配置文件，导致找不到证书。
5. **缺少 X-Forwarded-Host / X-Forwarded-Proto**
VSCode Web、OpenClaw 很依赖这两个 header，漏配会出现跳转循环、剪贴板依然不可用的诡异问题。
6. **不要上生产**
公网正式域名请使用 Let’s Encrypt、阿里云 / 腾讯云正规证书，mkcert 仅用于本地内网。

## 10 选型总结

- 简单本地开发、单服务（只跑 code-server / OpenClaw）：优先 Nginx
- 需要网关自定义逻辑、Lua 扩展：选择 OpenResty
- Docker / K3s 容器集群、多服务统一网关、自动化管理：优先 Traefik

## 11 结语

剪贴板、OpenClaw、VSCode Web 这类能力依赖浏览器安全上下文。借助 mkcert 生成可信内网证书，再由反向代理统一终止 TLS，后端业务服务继续保持 HTTP，是本地开发满足 HTTPS 安全策略最简单、维护成本最低的一套方案。