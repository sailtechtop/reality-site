# reality-site

REALITY「偷自己」本机伪装站一键部署脚本（Debian / Ubuntu）。

用 Caddy 在本机 `127.0.0.1:8443` 部署一个带真实证书的静态网站，作为
VLESS + REALITY 的 Dest / Target：探测流量看到的是一个真实存在的 HTTPS
网站，SNI、IP、证书三者一致。公网 443 留给 Xray。

## 用法

先把域名 A 记录指向本机 IPv4（关闭 CDN 代理），然后：

```bash
curl -fL https://raw.githubusercontent.com/sailtechtop/reality-site/main/reality-site.sh -o /root/reality-site.sh
sudo bash /root/reality-site.sh
```

直接运行进入交互式部署，按提示填域名即可。
也可以参数一次给全（非交互）：`sudo bash /root/reality-site.sh --domain blog.example.com --yes`

默认走 HTTP-01 验证（需公网 80 可达），Caddy 自动申请和续期证书。
只给这一个子域名签证书：根域名不进证书、也不要解析到本机，避免两个入口互相绑定。

证书只给伪装站用，不要和 3X-UI 面板、HY2 共用：共用同一张证书，
不同端口、不同服务会被证书指纹关联到同一台机器。面板和 HY2 直接用
3X-UI 的 IP 证书（自动续签），不需要域名。

80 端口被商家封禁的机器不适用本脚本，Reality 直接偷微软即可。

## 3X-UI 里填

- SNI：你的域名（如 `blog.example.com`）
- Target / Dest：`127.0.0.1:8443`
- Xver：`0`

## 其他

- 伪装站从 5 套不同人设中随机生成：首页、6 篇带日期的文章页、关于页，文件在 `/var/www/reality-site/`，可自行修改，重跑脚本不覆盖。
- 部署后自动验证 HTTPS、HTTP/2 和 TLS 1.3 + X25519（REALITY Dest 硬要求）。
- 卸载：`sudo bash reality-site.sh --uninstall`
- 支持 Debian 11/12/13、Ubuntu 20.04/22.04/24.04，x86_64 / aarch64。

子域名建议用 `blog` / `notes` 这类正经网站名，不要用
node / vpn / 商家名等暴露用途的词。也不建议用 `www`：它暗示主站
入口，容易和根域名绑定，根域名以后想另作他用也摘不干净。
