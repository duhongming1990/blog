在对应 demo 目录（即本目录）中执行以下命令。

1. 将域名 `dashboard.traefik.mkcert.learn` 和 `whoami.traefik.mkcert.learn` 添加到 hosts（已存在时不会重复追加）

```bash
for host in dashboard.traefik.mkcert.learn whoami.traefik.mkcert.learn; do
  grep -qE "^[[:space:]]*127\.0\.0\.1[[:space:]]+${host//./\\.}([[:space:]#]|$)" /etc/hosts \
    || echo "127.0.0.1 $host" | sudo tee -a /etc/hosts >/dev/null
done
```

2. 生成证书

```bash
mkdir -p certs && cd certs
mkcert -key-file traefik.mkcert.learn-key.pem -cert-file traefik.mkcert.learn.pem "traefik.mkcert.learn" "*.traefik.mkcert.learn"
cd ..
```

3. 启动容器

```bash
docker compose up -d
```

4. 浏览器打开

https://dashboard.traefik.mkcert.learn/

![dashboard.png](dashboard.png)

https://whoami.traefik.mkcert.learn/

![whoami.png](whoami.png)
