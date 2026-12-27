#!/usr/bin/env bash
# 一键启动（Linux）：自动识别当前默认路由网卡的网段/网关/网卡名，
# 创建 macvlan 网络，按网段计算容器静态 IP，渲染配置并 docker compose up。
#
# 用法：
#   ./scripts/start.sh adguard-home
#   ./scripts/start.sh smart-dns
#   ./scripts/start.sh power-dns
#   ./scripts/start.sh all              # 同一台 Docker 主机上拉起全部三个服务
#   ./scripts/start.sh power-dns --force-render   # 重新渲染模板配置（会覆盖已生成文件）
set -euo pipefail

log()  { printf '[lan-https] %s\n' "$*"; }
warn() { printf '[lan-https] WARN: %s\n' "$*" >&2; }
die()  { printf '[lan-https] ERROR: %s\n' "$*" >&2; exit 1; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
FORCE_RENDER="${FORCE_RENDER:-0}"

usage() {
  cat <<USAGE
用法: $0 <adguard-home|smart-dns|power-dns|all> [--force-render]

  adguard-home   启动 AdGuardHome（局域网 DNS 入口 + 广告过滤）
  smart-dns      启动 SmartDNS（国内外分流 + 私有域转发）
  power-dns      启动 PowerDNS + MariaDB + PowerDNS-Admin + phpMyAdmin
  all            在同一台主机上依次启动以上全部服务

选项:
  --force-render 强制用 *.tmpl 重新生成配置文件（默认仅当配置文件不存在时生成）
  -h, --help     显示帮助

可选覆盖：在仓库根目录创建 .env（见 .env.example），或直接传环境变量，例如：
  ADGUARD_IP=192.168.1.250 ./scripts/start.sh adguard-home
USAGE
}

load_env_file() {
  local file="$1" line key val
  [ -f "$file" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    case "$line" in ''|'#'*) continue ;; esac
    [[ "$line" == *=* ]] || continue
    key="${line%%=*}"
    val="${line#*=}"
    key="${key//[[:space:]]/}"
    val="${val#"${val%%[![:space:]]*}"}"
    val="${val%"${val##*[![:space:]]}"}"
    val="${val%\"}"; val="${val#\"}"
    val="${val%\'}"; val="${val#\'}"
    [ -n "$key" ] || continue
    if [ -z "${!key+x}" ]; then
      export "$key=$val"
    fi
  done < "$file"
}

ip_to_int() {
  local ip="$1"
  [[ "$ip" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
  local a b c d
  a=$((10#${BASH_REMATCH[1]})); b=$((10#${BASH_REMATCH[2]}))
  c=$((10#${BASH_REMATCH[3]})); d=$((10#${BASH_REMATCH[4]}))
  for o in "$a" "$b" "$c" "$d"; do [ "$o" -le 255 ] || return 1; done
  echo $(( (a << 24) | (b << 16) | (c << 8) | d ))
}

int_to_ip() {
  local v="$1"
  echo "$(( (v >> 24) & 255 )).$(( (v >> 16) & 255 )).$(( (v >> 8) & 255 )).$(( v & 255 ))"
}

detect_network() {
  command -v docker >/dev/null 2>&1 || die "未找到 docker 命令，请先安装 Docker Engine + Compose v2"
  docker compose version >/dev/null 2>&1 || die "未找到 docker compose（需要 Compose v2）"
  command -v ip >/dev/null 2>&1 || die "未找到 ip 命令（请安装 iproute2）"

  local def dev via addr cidr host_ip host_prefix auto_subnet
  def="$(ip -4 route show default 2>/dev/null | head -n1 || true)"
  dev="$(awk '{for (i = 1; i <= NF; i++) if ($i == "dev") { print $(i+1); exit }}' <<<"$def")"
  via="$(awk '{for (i = 1; i <= NF; i++) if ($i == "via") { print $(i+1); exit }}' <<<"$def")"

  MACVLAN_PARENT="${MACVLAN_PARENT:-$dev}"
  [ -n "$MACVLAN_PARENT" ] || die "未找到 IPv4 默认路由，无法识别上联网卡；请在根目录 .env 中设置 MACVLAN_PARENT"

  addr="$(ip -4 -o addr show dev "$MACVLAN_PARENT" scope global 2>/dev/null | head -n1 || true)"
  [ -n "$addr" ] || die "网卡 $MACVLAN_PARENT 上没有可用的 IPv4 地址，请检查 MACVLAN_PARENT"
  cidr="$(awk '{print $4}' <<<"$addr")"
  host_ip="${cidr%/*}"
  host_prefix="${cidr#*/}"

  local mask net_int
  mask=$(( (0xFFFFFFFF << (32 - host_prefix)) & 0xFFFFFFFF ))
  net_int=$(( $(ip_to_int "$host_ip") & mask ))
  auto_subnet="$(int_to_ip "$net_int")/$host_prefix"

  MACVLAN_SUBNET="${MACVLAN_SUBNET:-$auto_subnet}"
  [[ "$MACVLAN_SUBNET" == */* ]] || die "MACVLAN_SUBNET 格式应为 CIDR（如 192.168.1.0/24），当前值：$MACVLAN_SUBNET"
  local sub_ip sub_prefix
  sub_ip="${MACVLAN_SUBNET%/*}"
  sub_prefix="${MACVLAN_SUBNET#*/}"
  [[ "$sub_prefix" =~ ^[0-9]{1,2}$ ]] && [ "$sub_prefix" -ge 8 ] && [ "$sub_prefix" -le 30 ] \
    || die "MACVLAN_SUBNET 前缀长度不合法：$MACVLAN_SUBNET"
  ip_to_int "$sub_ip" >/dev/null || die "MACVLAN_SUBNET 中的 IP 不合法：$MACVLAN_SUBNET"

  mask=$(( (0xFFFFFFFF << (32 - sub_prefix)) & 0xFFFFFFFF ))
  SUBNET_NET=$(( $(ip_to_int "$sub_ip") & mask ))
  SUBNET_BCAST=$(( SUBNET_NET | (~mask & 0xFFFFFFFF) ))
  SUBNET_PREFIX="$sub_prefix"
  MACVLAN_SUBNET="$(int_to_ip "$SUBNET_NET")/$sub_prefix"

  MACVLAN_GATEWAY="${MACVLAN_GATEWAY:-${via:-$(int_to_ip $((SUBNET_NET + 1)))}}"
  local gw_int
  gw_int="$(ip_to_int "$MACVLAN_GATEWAY")" || die "MACVLAN_GATEWAY 不合法：$MACVLAN_GATEWAY"
  if [ "$gw_int" -le "$SUBNET_NET" ] || [ "$gw_int" -ge "$SUBNET_BCAST" ]; then
    die "网关 $MACVLAN_GATEWAY 不在网段 $MACVLAN_SUBNET 内；请在 .env 中修正 MACVLAN_GATEWAY"
  fi
  MACVLAN_NETWORK="${MACVLAN_NETWORK:-lan-macvlan}"

  log "识别到网卡 $MACVLAN_PARENT：主机 $host_ip/$host_prefix → 网段 $MACVLAN_SUBNET，网关 $MACVLAN_GATEWAY"
}

assign_ips() {
  # 默认分配策略：
  #   /24 及以上（前缀 <= 24）：取网段内第一个 /24 的 .250 ~ .254
  #   /25 及以下（前缀 > 24）：取广播地址前的最后 5 个可用地址
  local a s p ad ph
  if [ "$SUBNET_PREFIX" -le 24 ]; then
    a=$((SUBNET_NET + 250)); s=$((SUBNET_NET + 251)); p=$((SUBNET_NET + 252))
    ad=$((SUBNET_NET + 253)); ph=$((SUBNET_NET + 254))
  else
    a=$((SUBNET_BCAST - 5)); s=$((SUBNET_BCAST - 4)); p=$((SUBNET_BCAST - 3))
    ad=$((SUBNET_BCAST - 2)); ph=$((SUBNET_BCAST - 1))
  fi
  ADGUARD_IP="${ADGUARD_IP:-$(int_to_ip "$a")}"
  SMARTDNS_IP="${SMARTDNS_IP:-$(int_to_ip "$s")}"
  PDNS_IP="${PDNS_IP:-$(int_to_ip "$p")}"
  PDNS_ADMIN_IP="${PDNS_ADMIN_IP:-$(int_to_ip "$ad")}"
  PHPMYADMIN_IP="${PHPMYADMIN_IP:-$(int_to_ip "$ph")}"

  local name ip v
  for pair in "ADGUARD_IP:$ADGUARD_IP" "SMARTDNS_IP:$SMARTDNS_IP" "PDNS_IP:$PDNS_IP" \
              "PDNS_ADMIN_IP:$PDNS_ADMIN_IP" "PHPMYADMIN_IP:$PHPMYADMIN_IP"; do
    name="${pair%%:*}"; ip="${pair#*:}"
    v="$(ip_to_int "$ip")" || die "$name 不是合法 IPv4：$ip"
    if [ "$v" -le "$SUBNET_NET" ] || [ "$v" -ge "$SUBNET_BCAST" ]; then
      die "$name=$ip 不在网段 $MACVLAN_SUBNET 内，请修改根目录 .env 或对应环境变量"
    fi
    [ "$ip" != "$MACVLAN_GATEWAY" ] || die "$name=$ip 与网关冲突，请修改根目录 .env 或对应环境变量"
  done
  log "容器静态地址：AdGuardHome=$ADGUARD_IP SmartDNS=$SMARTDNS_IP PowerDNS=$PDNS_IP PDNS-Admin=$PDNS_ADMIN_IP phpMyAdmin=$PHPMYADMIN_IP"
}

ensure_network() {
  local cur_driver cur_subnet cur_gw cur_parent
  if docker network inspect "$MACVLAN_NETWORK" >/dev/null 2>&1; then
    cur_driver="$(docker network inspect "$MACVLAN_NETWORK" --format '{{.Driver}}')"
    cur_subnet="$(docker network inspect "$MACVLAN_NETWORK" --format '{{range .IPAM.Config}}{{.Subnet}}{{end}}')"
    cur_gw="$(docker network inspect "$MACVLAN_NETWORK" --format '{{range .IPAM.Config}}{{.Gateway}}{{end}}')"
    cur_parent="$(docker network inspect "$MACVLAN_NETWORK" --format '{{index .Options "parent"}}')"
    if [ "$cur_driver" != "macvlan" ] || [ "$cur_subnet" != "$MACVLAN_SUBNET" ] \
       || [ "$cur_gw" != "$MACVLAN_GATEWAY" ] || [ "$cur_parent" != "$MACVLAN_PARENT" ]; then
      die "已存在的网络 $MACVLAN_NETWORK 与当前识别结果不一致（driver=$cur_driver subnet=$cur_subnet gateway=$cur_gw parent=$cur_parent）。
       如确认没有容器在使用该网络，可先执行 docker network rm $MACVLAN_NETWORK 后重试；
       或在根目录 .env 中显式指定 MACVLAN_PARENT / MACVLAN_SUBNET / MACVLAN_GATEWAY 保持一致。"
    fi
    log "复用已有 macvlan 网络 $MACVLAN_NETWORK"
  else
    log "创建 macvlan 网络 $MACVLAN_NETWORK（parent=$MACVLAN_PARENT subnet=$MACVLAN_SUBNET gateway=$MACVLAN_GATEWAY）"
    docker network create -d macvlan \
      --subnet "$MACVLAN_SUBNET" --gateway "$MACVLAN_GATEWAY" \
      --opt "parent=$MACVLAN_PARENT" "$MACVLAN_NETWORK" >/dev/null \
      || die "创建 macvlan 网络失败：请确认网卡 $MACVLAN_PARENT 存在、当前用户有 docker 权限，且网段不与现有 docker 网络冲突"
  fi
}

sed_escape() {
  printf '%s' "$1" | sed -e 's/[\\&|]/\\&/g'
}

sql_escape() {
  printf '%s' "$1" | sed "s/'/''/g"
}

render_template() {
  local tmpl="$1" target="$2"
  [ -f "$tmpl" ] || die "模板不存在：$tmpl"
  if [ -f "$target" ] && [ "$FORCE_RENDER" != "1" ]; then
    log "配置已存在，跳过渲染：${target#"$ROOT_DIR"/}（需要重新生成请加 --force-render）"
    return 0
  fi
  sed \
    -e "s|__SMARTDNS_IP__|${SMARTDNS_IP}|g" \
    -e "s|__PDNS_IP__|${PDNS_IP}|g" \
    -e "s|__ADGUARD_IP__|${ADGUARD_IP}|g" \
    -e "s|__LAN_SUBNET__|${MACVLAN_SUBNET}|g" \
    -e "s|__SMARTDNS_UI_USER__|$(sed_escape "$SMARTDNS_UI_USER")|g" \
    -e "s|__SMARTDNS_UI_PASSWORD__|$(sed_escape "$SMARTDNS_UI_PASSWORD")|g" \
    "$tmpl" > "${target}.tmp"
  mv "${target}.tmp" "$target"
  log "已生成配置：${target#"$ROOT_DIR"/}"
}

compose_up() {
  local dir="$1" svc="$2"
  shift 2
  log "启动 $svc ..."
  ( cd "$dir" && docker compose --env-file .env up -d "$@" ) \
    || die "$svc 启动失败；可执行 docker compose --env-file .env logs 查看日志"
}

start_adguard_home() {
  local dir="$ROOT_DIR/adguard-home" tz
  tz="${TZ:-Asia/Shanghai}"
  mkdir -p "$dir/conf" "$dir/work"
  render_template "$dir/conf/AdGuardHome.yaml.tmpl" "$dir/conf/AdGuardHome.yaml"
  cat > "$dir/.env" <<ENV
# 由 scripts/start.sh 自动生成，请勿提交到 Git
MACVLAN_NETWORK=$MACVLAN_NETWORK
ADGUARD_IP=$ADGUARD_IP
TZ=$tz
ENV
  compose_up "$dir" "adguard-home"
}

start_smart_dns() {
  local dir="$ROOT_DIR/smart-dns" tz
  tz="${TZ:-CST-8}"
  mkdir -p "$dir/data/etc/smartdns" "$dir/data/var/lib/smartdns" "$dir/data/var/log/smartdns"
  render_template "$dir/data/etc/smartdns/smartdns.conf.tmpl" "$dir/data/etc/smartdns/smartdns.conf"
  cat > "$dir/.env" <<ENV
# 由 scripts/start.sh 自动生成，请勿提交到 Git
MACVLAN_NETWORK=$MACVLAN_NETWORK
SMARTDNS_IP=$SMARTDNS_IP
TZ=$tz
ENV
  compose_up "$dir" "smart-dns"
}

# 新版本 PowerDNS-Admin 强制要求 SECRET_KEY（>=32 字符）和 SALT（bcrypt salt），
# 缺失时自动生成并追加到根目录 .env，保证之后每次启动一致。
ensure_pdns_admin_secrets() {
  local changed=0 chars
  if [ -z "${PDNS_ADMIN_SECRET_KEY:-}" ]; then
    PDNS_ADMIN_SECRET_KEY="$(od -An -tx1 -N32 /dev/urandom 2>/dev/null | tr -d ' \n' || true)"
    [ -n "$PDNS_ADMIN_SECRET_KEY" ] || PDNS_ADMIN_SECRET_KEY="$(openssl rand -hex 32 2>/dev/null || true)"
    [ "${#PDNS_ADMIN_SECRET_KEY}" -ge 32 ] || die "无法生成 PDNS_ADMIN_SECRET_KEY，请在根目录 .env 中手动设置（至少 32 个字符）"
    changed=1
  fi
  if [ -z "${PDNS_ADMIN_SALT:-}" ]; then
    chars="$( (LC_ALL=C tr -dc 'A-Za-z0-9./' < /dev/urandom | head -c 22) 2>/dev/null || true )"
    [ "${#chars}" -eq 22 ] || die "无法生成 PDNS_ADMIN_SALT，请在根目录 .env 中手动设置（\$2b\$12\$ + 22 位字符）"
    PDNS_ADMIN_SALT="\$2b\$12\$$chars"
    changed=1
  fi
  if [ "$changed" = "1" ]; then
    {
      printf '\n# 由 scripts/start.sh 自动生成：PowerDNS-Admin SECRET_KEY / SALT\n'
      printf 'PDNS_ADMIN_SECRET_KEY=%s\n' "$PDNS_ADMIN_SECRET_KEY"
      printf "PDNS_ADMIN_SALT='%s'\n" "$PDNS_ADMIN_SALT"
    } >> "$ROOT_DIR/.env"
    export PDNS_ADMIN_SECRET_KEY PDNS_ADMIN_SALT
  fi
}

start_power_dns() {
  local dir="$ROOT_DIR/power-dns"
  ensure_pdns_admin_secrets
  cat > "$dir/.env" <<ENV
# 由 scripts/start.sh 自动生成，请勿提交到 Git
MACVLAN_NETWORK=$MACVLAN_NETWORK
PDNS_IP=$PDNS_IP
PDNS_ADMIN_IP=$PDNS_ADMIN_IP
PHPMYADMIN_IP=$PHPMYADMIN_IP
LAN_SUBNET=$MACVLAN_SUBNET
PDNS_WEBSERVER_ALLOW_FROM=$MACVLAN_SUBNET,172.6.0.0/16
MYSQL_ROOT_PASSWORD=${MYSQL_ROOT_PASSWORD:-my-secret-pw}
PDNS_ADMIN_SQLA_DB_PASSWORD=${PDNS_ADMIN_SQLA_DB_PASSWORD:-my-secret-pw}
PDNS_ADMIN_SECRET_KEY=$PDNS_ADMIN_SECRET_KEY
PDNS_ADMIN_SALT='$PDNS_ADMIN_SALT'
PDNS_API_KEY=${PDNS_API_KEY:-secret}
ENV
  compose_up "$dir" "power-dns"
  seed_home_zone "$dir"
  seed_pdns_admin "$dir"
}

# 确保 PowerDNS 中存在 home 域，并写入/更新内网 DNS 组件记录：
#   adguard-home.home / smart-dns.home / power-dns.home → 对应 macvlan 容器 IP
seed_home_zone() {
  local dir="$1" i ready=0 zones pair name ip
  for i in $(seq 1 30); do
    if zones="$( cd "$dir" && docker compose --env-file .env exec -T pdns-mysql-master pdnsutil list-all-zones 2>/dev/null )"; then
      ready=1
      break
    fi
    sleep 2
  done
  if [ "$ready" != "1" ]; then
    warn "PowerDNS 尚未就绪，跳过 home 域记录初始化"
    return 0
  fi
  if ! printf '%s\n' "$zones" | tr -d '\r' | grep -qx 'home'; then
    if ( cd "$dir" && docker compose --env-file .env exec -T pdns-mysql-master pdnsutil zone create home ns1.example.com >/dev/null 2>&1 ); then
      log "已创建 PowerDNS home 域"
    else
      warn "创建 PowerDNS home 域失败，请查看 pdns-mysql-master 日志"
      return 0
    fi
  fi
  for pair in "adguard-home:$ADGUARD_IP" "smart-dns:$SMARTDNS_IP" "power-dns:$PDNS_IP"; do
    name="${pair%%:*}"; ip="${pair#*:}"
    if ( cd "$dir" && docker compose --env-file .env exec -T pdns-mysql-master \
         pdnsutil rrset replace home "$name.home" A 60 "$ip" >/dev/null 2>&1 ); then
      log "PowerDNS 记录：$name.home A $ip"
    else
      warn "写入 PowerDNS 记录 $name.home A $ip 失败，请访问 PowerDNS-Admin 手动添加"
    fi
  done
  ( cd "$dir" && docker compose --env-file .env exec -T pdns-mysql-master pdns_control rediscover >/dev/null 2>&1 ) || true
}

# 在 powerdnsadmin 数据库中确保存在一个本地 Administrator 账号
# （只用 bcrypt 哈希写入，明文密码来自根目录 .env / 环境变量）
seed_pdns_admin() {
  local dir="$1" i ready=0 hash sql
  log "初始化 PowerDNS-Admin 本地管理员账号 $PDNS_ADMIN_USER ..."
  for i in $(seq 1 30); do
    if ( cd "$dir" && docker compose --env-file .env exec -T mariadb \
         sh -c 'mariadb -uroot -p"$MYSQL_ROOT_PASSWORD" powerdnsadmin -e "SELECT 1 FROM user LIMIT 1;"' >/dev/null 2>&1 ); then
      ready=1
      break
    fi
    sleep 2
  done
  if [ "$ready" != "1" ]; then
    warn "PowerDNS-Admin 数据库尚未就绪，跳过创建默认管理员账号"
    return 0
  fi

  hash="$( cd "$dir" && docker compose --env-file .env exec -T pdns-admin-mysql \
    python3 -c 'import bcrypt,sys; print(bcrypt.hashpw(sys.argv[1].encode(), bcrypt.gensalt()).decode())' "$PDNS_ADMIN_PASSWORD" 2>/dev/null | tr -d '\r' )" || hash=""
  if [[ "$hash" != \$2* ]]; then
    warn "生成 PowerDNS-Admin 默认管理员密码哈希失败，请访问 Web 界面手动注册或创建账号"
    return 0
  fi

  sql="INSERT INTO user (username, password, firstname, lastname, email, role_id, confirmed)
SELECT '$(sql_escape "$PDNS_ADMIN_USER")', '$(sql_escape "$hash")', 'Admin', 'User', '$(sql_escape "$PDNS_ADMIN_EMAIL")', r.id, 1
FROM role r
WHERE r.name = 'Administrator'
  AND NOT EXISTS (SELECT 1 FROM user u WHERE u.username = '$(sql_escape "$PDNS_ADMIN_USER")');"
  if printf '%s\n' "$sql" | ( cd "$dir" && docker compose --env-file .env exec -T mariadb \
       sh -c 'mariadb -uroot -p"$MYSQL_ROOT_PASSWORD" powerdnsadmin' ) >/dev/null 2>&1; then
    log "PowerDNS-Admin 管理员账号已就绪（若已存在同名用户则保持不变）"
  else
    warn "创建 PowerDNS-Admin 默认管理员账号失败，请访问 Web 界面手动注册或排查日志"
  fi
}

print_endpoints() {
  cat <<INFO

==================== 部署信息 ====================
网卡        : $MACVLAN_PARENT
网段        : $MACVLAN_SUBNET
网关        : $MACVLAN_GATEWAY
macvlan 网络: $MACVLAN_NETWORK

容器静态地址与默认登录凭据：
  AdGuardHome  $ADGUARD_IP    DNS :53   Web http://$ADGUARD_IP        admin / changeme
  SmartDNS     $SMARTDNS_IP    DNS :53   Web http://$SMARTDNS_IP        $SMARTDNS_UI_USER / $SMARTDNS_UI_PASSWORD
  PowerDNS     $PDNS_IP    DNS :53   API http://$PDNS_IP        API Key: $PDNS_API_KEY_VALUE
  PDNS-Admin   $PDNS_ADMIN_IP    Web http://$PDNS_ADMIN_IP        $PDNS_ADMIN_USER / $PDNS_ADMIN_PASSWORD
  phpMyAdmin   $PHPMYADMIN_IP    Web http://$PHPMYADMIN_IP        root / $MYSQL_ROOT_PASSWORD

提示：
  * macvlan 容器无法从本机访问其容器 IP，请从局域网其他设备测试。
  * 局域网客户端 DNS 请指向 AdGuardHome：$ADGUARD_IP
  * 以上默认账号密码首次登录后请立即修改；可在根目录 .env 中覆盖后重新运行本脚本。
  * 如与局域网已有设备 IP 冲突，在根目录 .env 中覆盖 *_IP 后重新运行本脚本。
==================================================
INFO
}

main() {
  local service=""
  for arg in "$@"; do
    case "$arg" in
      adguard-home|smart-dns|power-dns|all) service="$arg" ;;
      --force-render) FORCE_RENDER=1 ;;
      -h|--help) usage; exit 0 ;;
      *) die "未知参数：$arg（使用 --help 查看用法）" ;;
    esac
  done
  [ -n "$service" ] || { usage; exit 1; }

  load_env_file "$ROOT_DIR/.env"
  SMARTDNS_UI_USER="${SMARTDNS_UI_USER:-admin}"
  SMARTDNS_UI_PASSWORD="${SMARTDNS_UI_PASSWORD:-changeme}"
  PDNS_ADMIN_USER="${PDNS_ADMIN_USER:-admin}"
  PDNS_ADMIN_PASSWORD="${PDNS_ADMIN_PASSWORD:-changeme}"
  PDNS_ADMIN_EMAIL="${PDNS_ADMIN_EMAIL:-admin@example.com}"
  PDNS_API_KEY_VALUE="${PDNS_API_KEY:-secret}"
  MYSQL_ROOT_PASSWORD="${MYSQL_ROOT_PASSWORD:-my-secret-pw}"
  detect_network
  assign_ips
  ensure_network

  case "$service" in
    adguard-home) start_adguard_home ;;
    smart-dns)    start_smart_dns ;;
    power-dns)    start_power_dns ;;
    all)          start_power_dns; start_smart_dns; start_adguard_home ;;
  esac
  print_endpoints
}

main "$@"
