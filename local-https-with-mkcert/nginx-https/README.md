在对应 demo 目录（即本目录）中执行以下命令。

1. 将域名 `nginx.mkcert.learn` 添加到 hosts（已存在时不会重复追加）

```bash
grep -qE '^[[:space:]]*127\.0\.0\.1[[:space:]]+nginx\.mkcert\.learn([[:space:]#]|$)' /etc/hosts \
  || echo "127.0.0.1 nginx.mkcert.learn" | sudo tee -a /etc/hosts >/dev/null
```

2. 生成证书

```bash
mkdir -p certs && cd certs
mkcert -key-file nginx.mkcert.learn-key.pem -cert-file nginx.mkcert.learn.pem "nginx.mkcert.learn" "*.nginx.mkcert.learn"
cd ..
```

3. 启动容器

```bash
docker compose up -d
```

4. 浏览器打开：https://nginx.mkcert.learn/

![result.png](result.png)
