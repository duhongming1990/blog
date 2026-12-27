#!/usr/bin/env bash
# 修改 smartdns.conf 后热重载 SmartDNS 配置（无需重启容器）
set -euo pipefail
docker exec smartdns /bin/sh -c 'kill -HUP 1'
echo "[smart-dns] 配置已重载"
