1. 将域名openresty.mkcert.learn 添加到hosts
```bash
sudo sh -c 'echo "127.0.0.1 openresty.mkcert.learn" >> /etc/hosts'
```

2. 生成证书
```bash
mkdir certs
cd certs
mkcert -key-file openresty.mkcert.learn-key.pem -cert-file openresty.mkcert.learn.pem "openresty.mkcert.learn" "*.openresty.mkcert.learn"
```

3. 启动容器
```bash
docker compose up -d
```

4. 浏览器打开

https://openresty.mkcert.learn/

![result.png](result.png)
