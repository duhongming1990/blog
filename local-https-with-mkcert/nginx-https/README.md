1. 将域名nginx.mkcert添加到hosts
```bash
sudo sh -c 'echo "127.0.0.1 nginx.mkcert.learn" >> /etc/hosts'
```

2. 生成证书
```bash
mkdir certs
cd certs
mkcert -key-file nginx.mkcert.learn-key.pem -cert-file nginx.mkcert.learn.pem "nginx.mkcert.learn" "*.nginx.mkcert.learn"
```

3. 启动容器
```bash
docker compose up -d
```

4. 浏览器打开
https://nginx.mkcert.learn/


![result.png](result.png)
