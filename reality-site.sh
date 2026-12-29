#!/usr/bin/env bash
# reality-site.sh — REALITY 本机伪装站部署器（Debian/Ubuntu）
# 版本 1.2.7
#
# 用法（交互式，直接运行按提示填写）：
#   sudo bash reality-site.sh
# 用法（非交互，参数一次给全）：
#   sudo bash reality-site.sh --domain blog.example.com [--port 8443] [--email a@b.com] [--yes]
#   sudo bash reality-site.sh --uninstall
#
# 证书走 Caddy 内置 ACME HTTP-01：需公网 80 可达，域名解析到本机且关闭 CDN 代理。
# 80 端口被商家封禁的机器不适用（那种情况 Reality 直接偷微软即可）。
# 面板与 HY2 请用 3X-UI 的 IP 证书，不要与伪装站共用证书。
#
# 只支持 Debian 11/12/13、Ubuntu 20.04/22.04/24.04，x86_64 / aarch64。

set -Eeuo pipefail

VERSION=1.2.7
CONFIG=/etc/caddy/Caddyfile
FRAGMENT=/etc/caddy/conf.d/reality-site.caddy
STATE=/etc/caddy/reality-site.state
WEBROOT=/var/www/reality-site
BACKUP_ROOT=/var/backups/reality-site
CERT_DIR=/etc/ssl/reality-site
CF_CRED=/etc/letsencrypt/cloudflare-reality-site.ini
DOMAIN='' PORT='' EMAIL='' ASSUME_YES=0 UNINSTALL=0

say() { printf '\n%s\n' "$*"; }
die() { printf '\n停止：%s\n' "$*" >&2; exit 1; }
has() { command -v "$1" >/dev/null 2>&1; }

usage() {
  sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'
  exit "${1:-0}"
}

ORIGINAL_ARGC=$#
while (($#)); do
  case "$1" in
    --domain|--port|--email)
      [[ $# -ge 2 ]] || die "参数 $1 缺少值（--help 查看用法）"
      case "$1" in
        --domain) DOMAIN=${2,,} ;;
        --port) PORT=$2 ;;
        --email) EMAIL=$2 ;;
      esac
      shift 2 ;;
    --yes|-y) ASSUME_YES=1; shift ;;
    --uninstall) UNINSTALL=1; shift ;;
    --help|-h) usage 0 ;;
    *) die "未知参数：$1（--help 查看用法）" ;;
  esac
done

[[ $EUID -eq 0 ]] || die '请用 root 运行：sudo bash reality-site.sh ...'
[[ -d /run/systemd/system ]] || die '当前不是运行中的 systemd 系统。'

check_platform() {
  . /etc/os-release
  case "$ID:$VERSION_ID" in
    debian:11|debian:12|debian:13|ubuntu:20.04|ubuntu:22.04|ubuntu:24.04) ;;
    *) die "未适配 $PRETTY_NAME；只支持 Debian 11/12/13、Ubuntu 20.04/22.04/24.04。" ;;
  esac
  case "$(uname -m)" in x86_64|aarch64) ;; *) die "架构不兼容：$(uname -m)" ;; esac
}

# 无参数交互运行时先出菜单（已部署过才显示卸载项）
if ((ORIGINAL_ARGC == 0)) && [[ -t 0 && -f $STATE ]]; then
  say '=== REALITY 本机伪装站 ==='
  echo '检测到已部署的伪装站。'
  echo '  1) 重新部署 / 更新'
  echo '  2) 卸载伪装站'
  while true; do
    read -r -p '请选择 [1]：' choice
    case "${choice:-1}" in
      1) break ;;
      2) UNINSTALL=1; break ;;
      *) echo '请输入 1 或 2。' ;;
    esac
  done
fi

# ---------- 卸载 ----------
if ((UNINSTALL)); then
  check_platform
  [[ -f $STATE ]] || die '没有找到本脚本的部署记录，不做任何删除。'
  if ((!ASSUME_YES)); then
    read -r -p '确认卸载伪装站（删配置/网页/状态，保留 Caddy 软件包）？输入 UNINSTALL：' a
    [[ $a == UNINSTALL ]] || { say '已退出。'; exit 0; }
  fi
  # 只删本站配置片段并 reload，不停整个 Caddy、不动其他站点
  rm -f "$FRAGMENT"
  main_sites=$(grep -cE '^[A-Za-z0-9*].*\{[[:space:]]*$' "$CONFIG" 2>/dev/null || true)
  if grep -q 'reality-site:managed-main' "$CONFIG" 2>/dev/null \
     && [[ $main_sites -le 0 ]] && ! ls /etc/caddy/conf.d/*.caddy >/dev/null 2>&1; then
    rm -f "$CONFIG"
    # 恢复部署前记录的服务状态（旧状态文件没有记录时按停用处理）
    was_active=$(sed -n 's/^caddy_was_active=//p' "$STATE" 2>/dev/null || true)
    was_enabled=$(sed -n 's/^caddy_was_enabled=//p' "$STATE" 2>/dev/null || true)
    if [[ $was_enabled == 1 ]]; then systemctl enable caddy >/dev/null 2>&1 || true
    else systemctl disable caddy >/dev/null 2>&1 || true; fi
    if [[ $was_active == 1 ]]; then
      systemctl restart caddy 2>/dev/null || echo '警告：恢复原 Caddy 服务失败，请人工检查：systemctl status caddy' >&2
    else
      systemctl stop caddy 2>/dev/null || true
    fi
  else
    # 卸载后校验剩余配置并确认 reload 真正生效，不静默忽略失败
    if has caddy && [[ -f $CONFIG ]] \
       && ! caddy validate --config "$CONFIG" --adapter caddyfile >/dev/null 2>&1; then
      echo '警告：卸载后剩余 Caddy 配置校验失败，请人工检查：caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile' >&2
    fi
    if systemctl is-active --quiet caddy; then
      if systemctl reload caddy 2>/dev/null; then
        echo 'Caddy 已 reload，伪装站配置已从运行中移除。'
      else
        echo '警告：Caddy reload 失败，磁盘上的伪装站配置已删除，但运行中的 Caddy 可能仍保留旧配置。请人工处理：systemctl reload caddy 或 systemctl restart caddy' >&2
      fi
    else
      echo '提示：Caddy 当前未运行，无需 reload。'
    fi
    # 恢复部署前的 enabled 状态（部署时脚本 enable 过的要撤销）；
    # 只恢复 enabled 不动 active：其他站点可能正靠当前运行的 Caddy 服务。
    # 旧状态文件没有记录时不猜、不动用户现有设置。
    was_enabled=$(sed -n 's/^caddy_was_enabled=//p' "$STATE" 2>/dev/null || true)
    if [[ $was_enabled == 1 ]]; then systemctl enable caddy >/dev/null 2>&1 || true
    elif [[ $was_enabled == 0 ]]; then systemctl disable caddy >/dev/null 2>&1 || true; fi
  fi
  state_mode=$(sed -n 's/^dns_mode=//p' "$STATE" 2>/dev/null || true)
  rm -f "$STATE"
  rm -rf "$WEBROOT" "$BACKUP_ROOT"
  if [[ $state_mode == cloudflare ]]; then
    rm -rf "$CERT_DIR"
    rm -f "$CF_CRED" /etc/letsencrypt/renewal-hooks/deploy/reality-site.sh
    say '提示：旧版 DNS-01 的 certbot 证书未自动删除，如需清理：certbot delete --cert-name <域名>'
  fi
  say '已卸载。Caddy 软件包保留，如需移除：apt-get remove caddy'
  exit 0
fi

# ---------- 参数校验 ----------
check_platform

# 交互式补全：没给域名的才进交互；给了域名即非交互，port 用默认值
if [[ -z $DOMAIN ]]; then
  [[ -t 0 ]] || die '缺少域名参数且不在交互终端。请用 --domain 指定域名，或在终端里直接运行。'
  say '=== REALITY 本机伪装站部署 ==='
  echo '先确认：域名 A 记录已指向本机 IPv4，且关闭 CDN 代理（Cloudflare 关小黄云）。'
  while [[ -z $DOMAIN ]]; do
    read -r -p '网站域名（如 blog.example.com，只填域名）：' DOMAIN
    DOMAIN=${DOMAIN,,}
    [[ $DOMAIN =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]] \
      || { echo '域名格式不正确，不要带 https://、端口或路径。'; DOMAIN=''; }
  done
  if [[ -z $PORT ]]; then
    read -r -p '本机网站端口 [8443]：' PORT
    PORT=${PORT:-8443}
  fi
  if [[ -z $EMAIL ]]; then
    read -r -p '证书联系邮箱（可留空）：' EMAIL
  fi
fi
PORT=${PORT:-8443}
[[ $DOMAIN =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]] \
  || die '域名格式不正确（只填域名，不要 https://、端口、路径）。用法：--domain node.example.com'
[[ $PORT =~ ^[0-9]{1,5}$ ]] || die '端口需为 1–5 位数字。'
PORT=$((10#$PORT))
((PORT >= 1024 && PORT <= 65535 && PORT != 2019)) \
  || die '端口需为 1024–65535，且不能是 Caddy 管理端口 2019。'
[[ -z $EMAIL || $EMAIL =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]] \
  || die '邮箱格式不正确。'
# 只给这一个子域名签证书：根域名不进证书、不解析到本机，避免入口互相绑定
if [[ $DOMAIN == www.* ]]; then
  echo '提示：不建议用 www。www 暗示主站入口，且容易和根域名绑定；建议改用 blog / notes 等子域名。' >&2
fi

# 本站配置放在独立片段里，不覆盖用户自己的 Caddyfile 站点
if [[ -f $FRAGMENT && ! -f $STATE ]]; then
  die "发现已有 $FRAGMENT 且不是本脚本部署的。为保留原配置已停止，请先人工处理。"
fi
# 端口占用检查（本脚本自己的 Caddy 除外；-p 才能看到进程名）
listeners=$(ss -H -lntp "sport = :$PORT" || true)
if [[ -n $listeners ]] && ! grep -q '"caddy"' <<< "$listeners"; then
  ss -lntp "sport = :$PORT" >&2
  die "TCP $PORT 已被其他服务占用。"
fi
listeners80=$(ss -H -lntp 'sport = :80' || true)
if [[ -n $listeners80 ]] && ! grep -q '"caddy"' <<< "$listeners80"; then
  ss -lntp 'sport = :80' >&2
  die 'TCP 80 已被其他服务占用，HTTP-01 验证会失败。请先停掉占用 80 的服务。'
fi
getent ahosts "$DOMAIN" >/dev/null || die "本机无法解析 $DOMAIN，请先确认 A/AAAA 记录。"
# 解析指向提醒（NAT 等场景可能误报，只警告不拦截）
resolved4=$(getent ahostsv4 "$DOMAIN" | awk '{print $1}' | sort -u)
local4=$(ip -4 -o addr show scope global 2>/dev/null | awk '{split($4,a,"/"); print a[1]}' | sort -u)
if [[ -n $resolved4 ]] && { [[ -z $local4 ]] || ! grep -qxF -f <(printf '%s\n' "$local4") <<< "$resolved4"; }; then
  echo "警告：$DOMAIN 解析到 ${resolved4//$'\n'/ }，与本机公网 IPv4（${local4//$'\n'/ }）不一致。HTTP-01 可能失败，请确认 A 记录指向本机且关闭 CDN 代理。" >&2
fi
resolved6=$(getent ahostsv6 "$DOMAIN" 2>/dev/null | awk '{print $1}' | grep -v '^::ffff:' | sort -u || true)
local6=$(ip -6 -o addr show scope global 2>/dev/null | awk '{split($4,a,"/"); print a[1]}' | sort -u || true)
if [[ -n $resolved6 ]] && { [[ -z $local6 ]] || ! grep -qxF -f <(printf '%s\n' "$local6") <<< "$resolved6"; }; then
  echo "警告：$DOMAIN 有 AAAA 记录（${resolved6//$'\n'/ }）但不指向本机 IPv6。Let's Encrypt 可能走 IPv6 验证导致失败，建议删除错误 AAAA 或改对。" >&2
fi

say '=== 即将部署 ==='
printf '域名：%s\n本机网站：127.0.0.1:%s（仅本机，公网 443 留给 Xray）\n证书：HTTP-01（需公网 80 可达）\n' \
  "$DOMAIN" "$PORT"
if ((!ASSUME_YES)); then
  read -r -p '确认部署请输入 DEPLOY：' a
  [[ $a == DEPLOY ]] || { say '已退出。'; exit 0; }
fi

# ---------- 安装 Caddy（官方源）----------
if ! has caddy; then
  say '安装官方 Caddy 软件包……'
  systemctl mask caddy.service 2>/dev/null || true
  trap 'systemctl unmask caddy.service 2>/dev/null || true' EXIT
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y -qq ca-certificates curl gnupg >/dev/null
  curl -fsSL --connect-timeout 10 --max-time 120 \
    https://dl.cloudsmith.io/public/caddy/stable/gpg.key \
    | gpg --batch --yes --dearmor -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg
  curl -fsSL --connect-timeout 10 --max-time 120 \
    https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt \
    -o /etc/apt/sources.list.d/caddy-stable.list
  apt-get update -qq
  apt-get install -y -qq caddy >/dev/null
  systemctl unmask caddy.service
  trap - EXIT
  systemctl daemon-reload
fi

# ---------- 随机化伪装页（避免所有部署长得一样）----------
install -d -m 755 "$WEBROOT" "$(dirname "$CONFIG")"
if [[ ! -f $WEBROOT/index.html ]]; then
  personas=(
    '山间来信|Letters from the hills|旅行、阅读与日常观察|把途中看到的风景和读过的文字慢慢记下来。|#f5f3ed|#26332b|#66775d'
    'Northlight Notes|Notes on design and code|Design, code and quiet tools|Small essays about building calm software and living with less noise.|#f4f6f8|#1f2a33|#5b7183'
    '慢煮时光|Slow kitchen journal|家常菜与节气饮食|记录一日三餐，也记录日子本身。|#faf6ef|#3a2e22|#8a6d4f'
    'Fieldnotes|Observations from the road|Photography and walking|Frames gathered on foot, one walk at a time.|#f2f2ee|#2b2b26|#6f7263'
    '纸上城市|Notes on urban life|城市观察与旧建筑|在街道和建筑之间，寻找城市的记忆。|#f6f4f1|#2e2a33|#716a7d'
  )
  IFS='|' read -r title sub desc intro bg fg accent <<< "${personas[RANDOM % ${#personas[@]}]}"
  style="body{margin:0;background:$bg;color:$fg;font-family:system-ui,-apple-system,\"Noto Sans CJK SC\",sans-serif;line-height:1.9}main{max-width:880px;margin:auto;padding:56px 28px}header{display:flex;justify-content:space-between;align-items:baseline;border-bottom:1px solid ${accent}33;padding-bottom:18px}header a{color:$fg;text-decoration:none;font-weight:600}nav a{color:$accent;margin-left:18px;font-weight:400}small{letter-spacing:.18em;color:$accent}h1{font-size:clamp(30px,5vw,48px);line-height:1.3;margin:14px 0}h2{font-size:21px;margin:6px 0}article{padding:18px 0 22px;border-bottom:1px solid ${accent}33}article a{color:$fg;text-decoration:none}time{color:$accent;font-size:14px}footer{margin-top:40px;color:$accent;font-size:14px}"
  titles=('近来的记录' '慢慢走，慢慢看' '季节的回信' '一些零碎的想法' '旧照片与新日子' '关于安静这件事')
  bodies=(
    '有些事不用急着想明白，先把眼前的生活照顾好。季节换了颜色，节奏也跟着慢下来。'
    '出门的时候没有带太多东西，只带了水和一本旧书。走走停停，看到什么就记下什么。'
    '整理旧物的时候翻到几年前的票据，时间一下子变得具体起来。原来很多事都还记得。'
    '把日程排得太满，人就容易只剩下赶路。留一点空白，反而能听见自己在想什么。'
    '天气好的时候适合把窗户全部打开，让风把屋子里的闷气带走，心情也跟着轻一点。'
    '安静不是没有声音，而是声音都在该在的位置。这样的日子，适合慢慢过。'
  )
  articles=''
  for i in 0 1 2 3 4 5; do
    d=$(date -d "-$((i * 23 + 5)) days" +%Y-%m-%d)
    articles+="<article><time>$d</time><h2><a href=\"/post-$i.html\">${titles[i]}</a></h2><p>${bodies[i]}</p></article>"
    cat > "$WEBROOT/post-$i.html" <<HTML
<!doctype html>
<html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<link rel="icon" href="/favicon.svg"><title>${titles[i]} · $title</title>
<style>$style</style></head><body><main>
<header><a href="/">$title</a><nav><a href="/">首页</a><a href="/about.html">关于</a></nav></header>
<time>$d</time><h1>${titles[i]}</h1>
<p>${bodies[i]}</p><p>${bodies[(i + 2) % 6]}</p><p>${bodies[(i + 4) % 6]}</p>
<footer>$title</footer></main></body></html>
HTML
  done
  cat > "$WEBROOT/index.html" <<HTML
<!doctype html>
<html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<meta name="description" content="$desc">
<link rel="icon" href="/favicon.svg">
<title>$title</title>
<style>$style</style>
</head><body><main>
<header><a href="/">$title</a><nav><a href="/">首页</a><a href="/about.html">关于</a></nav></header>
<small>${sub^^}</small><h1>$title</h1><p>$intro</p>
$articles
<footer>$title</footer></main></body></html>
HTML
  cat > "$WEBROOT/about.html" <<HTML
<!doctype html>
<html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<link rel="icon" href="/favicon.svg"><title>关于 · $title</title>
<style>$style</style></head><body><main>
<header><a href="/">$title</a><nav><a href="/">首页</a><a href="/about.html">关于</a></nav></header>
<h1>关于这里</h1><p>$intro</p><p>一处安静的个人记录空间，写下旅途、阅读与生活里的小事。不定期更新，谢谢路过。</p>
<footer>$title</footer></main></body></html>
HTML
  printf '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64"><rect width="64" height="64" rx="14" fill="%s"/><circle cx="32" cy="32" r="12" fill="%s"/></svg>\n' \
    "$accent" "$bg" > "$WEBROOT/favicon.svg"
  cat > "$WEBROOT/404.html" <<HTML
<!doctype html><html lang="zh-CN"><head><meta charset="utf-8"><title>404 · $title</title>
<style>body{margin:0;background:$bg;color:$fg;font-family:system-ui,sans-serif}main{max-width:640px;margin:auto;padding:96px 28px}</style>
</head><body><main><h1>页面不存在</h1><p>你要找的内容可能已经移动。<a href="/">回到首页</a></p></main></body></html>
HTML
  printf 'User-agent: *\nAllow: /\n' > "$WEBROOT/robots.txt"
fi
chmod 755 "$WEBROOT"; chmod 644 "$WEBROOT"/* 2>/dev/null || true

# ---------- 备份（只保留最近 3 份）+ 写配置 ----------
BACKUP_FILE='' MAIN_BACKUP='' MAIN_CREATED=0
# 记录部署前 Caddy 服务状态：没有默认 Caddyfile 不代表没有用户自己的 Caddy
# （可能用自定义 systemd 参数跑其他配置），回滚/卸载要恢复原状态而非无条件 disable
CADDY_WAS_ACTIVE=0; systemctl is-active --quiet caddy 2>/dev/null && CADDY_WAS_ACTIVE=1
CADDY_WAS_ENABLED=0; [[ $(systemctl is-enabled caddy 2>/dev/null || true) == enabled ]] && CADDY_WAS_ENABLED=1
install -d -m 755 "$(dirname "$FRAGMENT")"
if [[ -f $FRAGMENT ]]; then
  install -d -m 700 "$BACKUP_ROOT"
  BACKUP_FILE="$BACKUP_ROOT/reality-site.caddy.$(date +%Y%m%d-%H%M%S)-$$"
  cp -p "$FRAGMENT" "$BACKUP_FILE"
  ls -t "$BACKUP_ROOT"/reality-site.caddy.* 2>/dev/null | tail -n +4 | xargs -r rm -f
fi
# 主配置只要已存在就先备份：后面无论是追加 import 还是 caddy fmt --overwrite
# 都会改它，失败回滚时要能恢复到部署前原样（已有 import 时同样如此）
if [[ -f $CONFIG ]]; then
  install -d -m 700 "$BACKUP_ROOT"
  MAIN_BACKUP="$BACKUP_ROOT/Caddyfile.main.$(date +%Y%m%d-%H%M%S)-$$"
  cp -p "$CONFIG" "$MAIN_BACKUP"
  ls -t "$BACKUP_ROOT"/Caddyfile.main.* 2>/dev/null | tail -n +4 | xargs -r rm -f
fi
rollback() {
  if [[ -n $BACKUP_FILE && -f $BACKUP_FILE ]]; then
    cp -p "$BACKUP_FILE" "$FRAGMENT"
  else
    rm -f "$FRAGMENT"
  fi
  if ((MAIN_CREATED)); then
    rm -f "$CONFIG"
  elif [[ -n $MAIN_BACKUP && -f $MAIN_BACKUP ]]; then
    cp -p "$MAIN_BACKUP" "$CONFIG"
  fi
  # 无论主配置是新建还是原有，回滚都恢复部署前记录的服务状态：
  # 原本没在跑就停掉（部署中 enable/start 的不留），原本在跑就 reload/restart 回去
  if ((CADDY_WAS_ENABLED)); then systemctl enable caddy >/dev/null 2>&1 || true
  else systemctl disable caddy >/dev/null 2>&1 || true; fi
  if ((CADDY_WAS_ACTIVE)); then
    systemctl reload caddy 2>/dev/null || systemctl restart caddy 2>/dev/null \
      || echo '警告：恢复原 Caddy 服务失败，请人工检查：systemctl status caddy' >&2
  else
    systemctl stop caddy 2>/dev/null || true
  fi
  echo '已回滚到部署前的 Caddy 配置状态。' >&2
  # 回滚后验证恢复的配置本身是否有效；原配置部署前就坏的话会在这里暴露
  if [[ -f $CONFIG ]] && has caddy; then
    if caddy validate --config "$CONFIG" --adapter caddyfile >/dev/null 2>&1; then
      echo '回滚后配置校验：通过。' >&2
    else
      echo '警告：回滚后配置校验仍失败，说明部署前的原始配置可能本身有问题，请人工检查：caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile' >&2
    fi
  fi
}
# 判断主配置是否只是 Caddy 软件包自带的默认欢迎页（:80 + /usr/share/caddy），
# 可能还带本脚本旧版追加的 import 行。默认欢迎页公网 HTTP 可见，等于自报家门，
# 必须换掉；用户自己的任何站点都会让检测失败，走只加 import 的保守路径。
is_package_default() {
  local lines
  lines=$(grep -vE '^[[:space:]]*(#|$)' "$CONFIG" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//' | LC_ALL=C sort)
  [[ $lines == $':80 {\nfile_server\nroot * /usr/share/caddy\n}' ]] \
    || [[ $lines == $':80 {\nfile_server\nimport /etc/caddy/conf.d/*.caddy\nroot * /usr/share/caddy\n}' ]]
}
write_managed_main() {
  cat > "$CONFIG" <<EOF
# reality-site:managed-main
{
${EMAIL:+    email $EMAIL
}    auto_https disable_redirects
    default_sni $DOMAIN
    servers {
        protocols h1 h2
    }
}
import /etc/caddy/conf.d/*.caddy
EOF
}
# 主配置：不存在则创建（带全局选项+import）；只是软件包默认欢迎页则整体替换
# （原文件已备份，回滚会恢复）；用户自己的配置则只确保有 import 行，不动其站点
if [[ ! -f $CONFIG ]]; then
  MAIN_CREATED=1
  write_managed_main
elif is_package_default; then
  write_managed_main
  echo '提示：检测到 Caddy 软件包默认欢迎页配置，已替换为本脚本的主配置（原文件已备份）。'
elif ! grep -Eq '^[[:space:]]*import[[:space:]]+/etc/caddy/conf\.d/' "$CONFIG"; then
  printf '\nimport /etc/caddy/conf.d/*.caddy\n' >> "$CONFIG"
  echo '提示：已在现有 Caddyfile 末尾添加 conf.d import 行（原文件已备份），未改动你的其他站点。'
fi

cat > "$FRAGMENT" <<EOF
https://$DOMAIN:$PORT, https://:$PORT {
    bind 127.0.0.1
    root * $WEBROOT
    encode gzip
    header {
        X-Content-Type-Options nosniff
        Referrer-Policy no-referrer
        -Server
    }
    handle_errors {
        rewrite * /404.html
        file_server
    }
    file_server
}
EOF
if ! caddy fmt --overwrite "$CONFIG" >/dev/null; then
  rollback; die 'Caddy 配置格式化失败，已回滚。'
fi
if ! caddy validate --config "$CONFIG" --adapter caddyfile >/dev/null; then
  rollback; die 'Caddy 配置校验失败，未启动。'
fi

systemctl enable caddy >/dev/null 2>&1 || true
if systemctl is-active --quiet caddy; then
  systemctl reload caddy || { rollback; die 'Caddy reload 失败，已回滚。看日志：journalctl -u caddy -n 60 --no-pager'; }
else
  systemctl start caddy || { rollback; die 'Caddy 启动失败，已回滚。看日志：journalctl -u caddy -n 60 --no-pager'; }
fi

# ---------- 验证：HTTPS 200 + HTTP/2 + TLS1.3/X25519（Reality Dest 硬要求）----------
say '验证本机 HTTPS（证书签发可能需要几十秒）……'
ok=0
for _ in $(seq 1 30); do
  code=$(curl -s --noproxy '*' --max-time 3 --resolve "$DOMAIN:$PORT:127.0.0.1" \
    -o /dev/null -w '%{http_code}' "https://$DOMAIN:$PORT/" || true)
  [[ $code == 200 ]] && { ok=1; break; }
  sleep 3
done
if ((!ok)); then
  rollback
  die "本机 HTTPS 未返回 200。看日志：journalctl -u caddy -n 60 --no-pager"
fi
# 升级清理：旧版 DNS-01 部署的凭据/钩子/同步证书，本版不再需要。
# 只在旧状态明确记录 cloudflare 时删（证明是本脚本建的）；放在验证通过之后，
# 部署失败回滚时旧站仍能用旧证书。certbot 证书本体不删，提示手动清理。
old_mode=$(sed -n 's/^dns_mode=//p' "$STATE" 2>/dev/null || true)
if [[ $old_mode == cloudflare ]]; then
  rm -rf "$CERT_DIR"
  rm -f "$CF_CRED" /etc/letsencrypt/renewal-hooks/deploy/reality-site.sh
  echo '已清理旧版 DNS-01 的 Cloudflare 凭据、续期钩子和同步证书。'
  echo '提示：certbot 证书本体未自动删除，如需清理：certbot delete --cert-name <旧域名>'
fi
hver=$(curl -s --noproxy '*' --http2 --max-time 5 --resolve "$DOMAIN:$PORT:127.0.0.1" \
  -o /dev/null -w '%{http_version}' "https://$DOMAIN:$PORT/" || true)
HTTP2_OK=0; [[ $hver == 2 ]] && HTTP2_OK=1
((HTTP2_OK)) && echo 'HTTP/2：OK' || echo "警告：未协商到 HTTP/2（实际 $hver）"

if has openssl; then
  tls=$(echo | openssl s_client -connect "127.0.0.1:$PORT" -servername "$DOMAIN" \
    -verify_hostname "$DOMAIN" -tls1_3 -groups X25519 2>/dev/null \
    | grep -E 'Protocol|Negotiated TLS1.3 group|Server Temp Key|Verify return code' || true)
  echo "TLS 检查：${tls:-未取得结果}"
  if grep -qi 'x25519' <<< "$tls" && grep -q 'Verify return code: 0' <<< "$tls"; then
    echo 'TLS 1.3 + X25519 + 证书域名：OK'
    REALITY_OK=1
  else
    echo '警告：未确认 X25519 或证书域名校验未通过，Reality Dest 可能不兼容，请检查。'
  fi
fi

REALITY_OK=${REALITY_OK:-0}
# 全部检查做完才写部署状态，兼容性结果一并记录方便后续诊断
printf 'domain=%s\nlocal_port=%s\ndns_mode=http\nversion=%s\nreality_compatible=%s\nhttp2=%s\ncaddy_was_active=%s\ncaddy_was_enabled=%s\n' \
  "$DOMAIN" "$PORT" "$VERSION" "$REALITY_OK" "$HTTP2_OK" "$CADDY_WAS_ACTIVE" "$CADDY_WAS_ENABLED" > "$STATE"
chmod 600 "$STATE"
if ((REALITY_OK)); then
  say '=== 部署完成，REALITY 兼容性检查通过。3X-UI 里这样填 ==='
else
  say '=== 网站部署完成，但 REALITY 兼容性检查未通过（见上方警告）。3X-UI 里这样填 ==='
fi
printf 'SNI：%s\nTarget/Dest：127.0.0.1:%s\nXver：0\n网页目录：%s\n' "$DOMAIN" "$PORT" "$WEBROOT"
printf '证书由 Caddy 自动续期；80 端口需保持公网可达供续期验证。
'
printf '卸载：sudo bash reality-site.sh --uninstall\n'
