1. 将域名nginx.mkcert添加到hosts
```bash
sudo sh -c 'echo "127.0.0.1 dashboard.traefik.mkcert.learn" >> /etc/hosts'
sudo sh -c 'echo "127.0.0.1 whoami.traefik.mkcert.learn" >> /etc/hosts'
```

2. 生成证书
```bash
cd certs
mkcert -key-file traefik.mkcert.learn-key.pem -cert-file traefik.mkcert.learn.pem "traefik.mkcert.learn" "*.traefik.mkcert.learn"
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