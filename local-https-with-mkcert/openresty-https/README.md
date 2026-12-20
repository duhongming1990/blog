在对应 demo 目录（即本目录）中执行以下命令。

1. 将域名 `openresty.mkcert.learn` 添加到 hosts（已存在时不会重复追加）

```bash
grep -qE '^[[:space:]]*127\.0\.0\.1[[:space:]]+openresty\.mkcert\.learn([[:space:]#]|$)' /etc/hosts \
  || echo "127.0.0.1 openresty.mkcert.learn" | sudo tee -a /etc/hosts >/dev/null
```

2. 生成证书

```bash
mkdir -p certs && cd certs
mkcert -key-file openresty.mkcert.learn-key.pem -cert-file openresty.mkcert.learn.pem "openresty.mkcert.learn" "*.openresty.mkcert.learn"
cd ..
```

3. 启动容器

```bash
docker compose up -d
```

4. 浏览器打开：https://openresty.mkcert.learn/

![result.png](result.png)
