# LNMP 一键安装

Linux 下一键自动安装 nginx（含 ACME 自动 HTTPS 模块）、MongoDB、PHP-FPM、Composer、PIE、
PHP 扩展（zip / mongodb）、xqkeji（新齐低代码开发框架扩展）与 ocserv（SSL VPN），并接管服务启停。

支持系统（自动探测，按包管理器分家族，见 `lib/os.sh`）：

| 家族 | 系统 | 包管理器 | nginx / PHP | MongoDB |
|---|---|---|---|---|
| debian | Debian 11/12/13、Ubuntu 20.04/22.04/24.04 及衍生版 | apt | 源码编译（可选 apt 路线） | 官方 tarball（debianXX/ubuntuXX） |
| rhel | RHEL/Rocky/AlmaLinux/CentOS 8/9、Fedora、openEuler 22.03/24.03 | dnf/yum | 源码编译（固定） | 官方 tarball（rhelXX，自动回退） |

- RHEL 家族自动启用 EPEL / CRB 仓库（openEuler 无 EPEL 时仅告警不中断）。
- openEuler 无官方 MongoDB 构建，脚本先试 rhel8、失败自动回退 rhel93（实测可用）。
- 容器等无 systemd 环境同样支持：服务启停自动切换为二进制直启路径。

## 快速开始

```bash
# 1. 按需修改 config.ini（版本号、acme 域名、MongoDB 账号等）
# 2. 全量安装（幂等，可重复执行，已装组件自动跳过）
sudo ./install.sh

# 只体检不安装
sudo ./install.sh --check
```

## 组件与安装路径

| 组件 | 路径 | 端口 | 方式 |
|---|---|---|---|
| nginx | /usr/local/nginx | 80 | 源码编译 + ngx_http_acme_module（动态模块） |
| MongoDB | /usr/local/mongodb | 27017 | 官方预编译 tarball + mongosh 单独下载 |
| PHP-FPM | /usr/local/php | 9000 | 源码编译（gd 编译期启用；opcache PHP 8.5 起内置） |
| Composer / PIE | /usr/local/composer、/usr/local/pie | - | phar |
| PHP 扩展 | - | - | PIE 装 zip、mongodb；xqkeji 为预编译 .so 直接部署 |
| ocserv | /usr/local/sbin | 4443(tcp/udp) | 官网（infradead）源码编译，meson 构建 |

ocserv 是 Cisco AnyConnect 兼容的 SSL VPN：客户端地址段 `10.10.10.0/24`，下发 DNS
`119.29.29.29` / `223.5.5.5`（均可在 config.ini 改）；安装时交互式创建首个账号，
自签服务端证书（certtool 生成），自动开 IPv4 转发。客户端连接地址为
`https://<服务器IP>:4443/`（AnyConnect / OpenConnect）。

## 防火墙收紧（ocserv 装完自动应用）

ocserv 就绪后 `scripts/78-firewall.sh` 自动收紧主机防火墙（firewalld / iptables
双路径自动识别，规则尽力持久化，重启仍生效）：

- 对外只放行 **80 / 443 / 4443**（tcp，VPN 端口含 udp），其余端口（含 MongoDB
  27017、PHP-FPM 9000）一律拒绝。
- **22/SSH 不再接受外部直连**：只放行本机回环与 VPN 段 `10.10.10.0/24`——外部
  工具必须先连上 ocserv 才能 SSH 服务器。已建立的 SSH 会话不受影响。
- 安全闸：ocserv 未安装或未运行时，本次不收紧 22（防止远程失联），其余策略照旧。
- VPN 客户端出网的 MASQUERADE 自动配置（firewalld 或 iptables nat）。
- 两个后端都拿不到时（精简系统里 iptables 装不上）**只告警不中止**：会打印装包
  命令和该手工放行的端口，让安装把 systemd 单元、启动与自检跑完；自检报告此时会
  明确写"防火墙 未收紧"，不会假装一切正常。

```bash
sudo ./scripts/78-firewall.sh        # 手动（重新）应用收紧策略
sudo ./scripts/78-firewall.sh undo   # 应急还原：恢复 SSH 对外访问
```

安装状态记录在 `/usr/local/lnmp/state/`，完整日志在 `/var/log/lnmp-install.log`，
源码包缓存在 `/usr/local/src/lnmp/`。缓存的包会先过一遍校验才复用：pin 了
sha256 按 sha256，没 pin 则按归档完整性（gzip/xz 全量解一遍），所以断流留下的
残包会被丢弃重下，不会拖到 tar 解压时才失败；下载先进同目录的 `<包名>.part`，
同一个 URL 中断后续传，换源时该半成品作废。解压出来的源码目录（nginx-acme、
php-xqkeji）也类似：只有成功取全过一次才留下 `.lnmp-ok` 标记，重跑时凭标记跳过
下载——半截解压留下的目录没有标记，会被重新取，不会拿截断的 `.so`/`Cargo.toml`
去编译加载。

## 服务管理（systemd 与容器通用）

```bash
sudo ./ctrl.sh status              # 查看全部
sudo ./ctrl.sh restart             # 全部重启
sudo ./ctrl.sh stop nginx mongodb  # 只停指定服务（nginx / php-fpm / mongodb / ocserv）
```

mongodb 的 start/restart 走安全启动：自动清理孤儿进程、修正数据目录属主、清陈旧锁，
必要时 `--repair` 兜底。

nginx / php-fpm / mongod / ocserv 安装完成后都会 `systemctl enable` 设置开机自启
（只 enable 实际装了的服务，`99-verify` 会逐项报告状态）；无 systemd 的容器环境改用
`ctrl.sh` 手动管理。

## 数据库备份与导入

`db.sh` 做 MongoDB 的**逻辑备份**（mongodump 整实例 archive，不是拷数据目录），
压缩成单文件，按年-月分目录、按日期时间命名（lnmp 只含 MongoDB，没有 MySQL 组件）：

```bash
sudo ./db.sh backup                # 备份整实例
sudo ./db.sh import /usr/local/lnmp/backup/2026-11/2026-11-20-153012-mongo.archive.gz
```

- 落点：`/usr/local/lnmp/backup/<年-月>/<年-月-日-时分秒>-mongo.archive.gz`。
  文件名带时分秒，同一天多次备份不互相覆盖。
- mongodump/mongorestore 属独立的 database-tools 包（服务器 tarball 与 mongosh
  都不含），**首次执行 db.sh 时自动下载安装**到 `/usr/local/mongodb/bin`，版本由
  config.ini 的 `mongodb_tools` 指定；已装过直接复用。构建名按系统自动挑，官方
  只发 rhel93 构建，el8/openEuler 自动回退 amazon2。
- 压缩由 `mongodump --gzip` 内部完成，不依赖系统 gzip。认证参数自动跟随
  mongod.conf：开了 authorization 就用 config.ini 的 `mongodb_root_user/pass`，
  没开则不带凭据（裸跑实例带凭据反而连不上）。
- 导入按**文件名**识别（`*-mongo.archive.gz`，也认未压缩的 `.archive`），指定一个
  文件即可。整库还原带 `--drop`：先删备份中涉及的同名集合再写入，导入前请确认文件。
  MySQL 的备份文件（`.sql`/`.sql.gz`）会被明确拦下——本环境没有 MySQL。
- 需要 mongod 在运行，否则提示先 `sudo ./ctrl.sh start mongodb`。

## 上传目录备份

`upload-backup.sh` 备份站点上传目录里的**用户数据**，与 `db.sh` 的数据库逻辑备份互补。
它**自动扫描**站点根下所有项目的 `upload`/`asset` 目录（典型结构
`www/<项目>/www/upload`），不写死 edu / crm 等项目名——新增项目无需改脚本。

```bash
sudo ./upload-backup.sh backup                                        # 扫描并打包所有项目
sudo ./upload-backup.sh list                                          # 列出本地上传归档
sudo ./upload-backup.sh list crm                                      # 只看 crm 项目
sudo ./upload-backup.sh restore /usr/local/lnmp/backup/2026-11/...-upload-crm_upload.tar.gz
sudo ./upload-backup.sh restore <归档> --force                        # 确认后覆盖回站点
sudo ./upload-backup.sh restore <归档> --force /tmp/somewhere         # 覆盖到指定目录
```

- 扫描起点：`config.ini` 的 `www_dir`，留空为 `<仓库根>/www`；目录名取
  `upload_backup_dirs`，留空则沿用 `upload_dirs`（默认 `upload asset`）。自动排除
  `vendor/`、`node_modules/`、`.git/`、`.upgrade-backup/`，空目录跳过。
- 落点：`/usr/local/lnmp/backup/<年-月>/<时间戳>-upload-<项目>_<目录>.tar.gz`，例如
  `2026-11-30-094900-upload-crm_upload.tar.gz`；嵌套项目 `default/crm` 记为
  `default_crm_upload`。归档内保留相对站点根的路径，恢复时原样放回。
- **恢复默认只预览**：不加 `--force` 会解到 `backup/.upload-restore/` 并列出条目，
  不改动站点；加 `--force` 才解回站点根，且只覆盖归档内同名文件，不会删除当前
  已有的其它文件。归档内含绝对路径或 `..` 时直接拒绝恢复。
- 上传目录是持续写入的数据，打包时若某个文件正被写入可能被跳过，脚本会告警但保留
  其余归档；对一致性要求高时建议在业务低峰执行。
- 与异地备份：`backup-push` 会把本轮数据库归档与上传归档**一并**加密推送；从远端
  取回解密后用本脚本 `restore` 恢复，`remote-backup.sh restore` 只走数据库导入。

## 异地备份（rclone）

本地备份由 `db.sh`（数据库）与 `upload-backup.sh`（上传目录）完成；`remote-backup.sh`
在此基础上做**异地备份**：用开源工具
[rclone](https://rclone.org/)（MIT 许可）把备份**加密后**传到远端，防止本机磁盘损坏、
勒索病毒、机房故障导致本地备份一起丢失。默认对**文件内容与文件名都加密**（rclone crypt），
远端即使被读取也看不到明文。

**准备**：① rclone **无需预装**——脚本首次运行会按 `config.ini` 的 `rclone` 版本（当前 v1.76.0）
从官网下载 zip、按官方 `SHA256SUMS` 校验后放到 `bin/rclone`，以后直接复用该本地二进制
（绝对路径，cron 的 PATH 不含 rclone 也不受影响）；也可手动把 `rclone` 放到 `bin/` 或让脚本
退回系统 PATH 里已装的版本。② 用 `rclone config` 配好一个底层远端（SFTP / 阿里云 OSS / S3 /
WebDAV 等）并记住其名称。`bin/rclone` 已被 `.gitignore` 忽略、不入库；rclone 为 MIT 许可，
见 `RCLONE-LICENSE.txt`。

```bash
sudo ./remote-backup.sh init                   # 一次性向导：选底层远端、设目录、生成 crypt 密码、测试连通
sudo ./remote-backup.sh backup-push            # 本地备份 -> 加密上传 -> sha256 校验 -> 按策略保留
sudo ./remote-backup.sh list                   # 列出远端备份
sudo ./remote-backup.sh verify                 # 校验配置与连通性
sudo ./remote-backup.sh prune                  # 手动清理过期备份
sudo ./remote-backup.sh restore 2026-11/xxx    # 从远端取回解密并导入（整库覆盖，谨慎）
```

- **向导交互只此一次**：`init` 会让你选底层远端、填远端备份目录、保留天数与文件名前缀，
  随机生成 crypt 密码并向远端写一个测试目录。其余命令全程非交互，可安全挂 cron。
- **凭据隔离**：配置与密码写在 `/usr/local/lnmp/etc/remote-backup/`（权限 600），
  该目录不在仓库内，不会被 git 跟踪；**crypt 密码只存本机**，丢失将无法解密远端备份，
  请把该目录单独备份到安全处。
- **校验**：上传后比对字节数与 sha256（下载回来算），一致才算成功；失败保留本地备份不删。
- **保留**：按 `init` 设定的天数（默认 90）删除远端与本地旧备份，`keep_count>0` 时额外保留最近 N 个。
- **一次推送全部**：`backup-push` 会把本轮新产生的归档一并推送——`db.sh` 的 MongoDB
  (`*-mongo.archive.gz`) 与 `upload-backup.sh` 产出的各项目上传归档 (`*-upload-*.tar.gz`)。
  数据库恢复仍走 `restore`，上传目录恢复走 `upload-backup.sh restore`。
- **定时任务**：例如每天 03:30 执行（写入 `/etc/cron.d/lnmp-remote-backup`）：

  ```cron
  30 3 * * * root /usr/local/lnmp/lnmp/remote-backup.sh backup-push >> /var/log/lnmp-install.log 2>&1
  ```

  注意脚本需以 root 运行（要读 MongoDB 凭据）。rclone 用脚本自带 `bin/rclone` 的绝对路径，
  cron 的 PATH 不含它也能跑；若你改用系统 PATH 里的 rclone，再在 crontab 顶部补
  `PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin`。首次部署先手动跑一次
  `sudo ./remote-backup.sh verify`，让脚本完成 rclone 下载与远端连通校验后再挂 cron。

## 选装与单步执行

```bash
sudo ./install.sh --list                 # 列出可单独安装的组件
sudo ./install.sh nginx php              # 只装指定组件（自动补对应系统依赖）
sudo ./install.sh --download-only        # 先把源码包下齐（校验 sha256），之后离线再装
sudo ./scripts/30-php.sh                 # 每个 scripts/*.sh 都可绕开主入口单独执行
sudo ./scripts/00-deps.sh php            # 只装 PHP 的编译依赖
```

## 配置（config.ini）

所有版本号与开关集中在 `config.ini`，改完直接重跑 `install.sh` 即可，要点：

- `nginx_install`：`src`（默认，全系统通用）/ `apt`（nginx.org 官方 deb 包 + 预编译
  acme 模块，**仅 Debian/Ubuntu**，RHEL 家族填 apt 会在预检报错中止）。
  两条路线互斥，切换时自动清理已装的另一路线。
- `nginx_acme` / `acme_domains`：ACME 自动 HTTPS（仅 HTTP-01），域名空格分隔；
  src 路线编译 acme 模块需 Rust ≥1.81，脚本自动经 rsproxy.cn 安装。
- `upload_dirs`：站点里"只放文件、不该执行代码"的目录名（空格分隔，只要目录名不要
  路径），默认只封 `upload asset` 两类——`asset` 是对外发布的静态资源、`upload`
  是用户可写目录，都不该有代码被执行；框架若还有别的可写目录名，加进这一行即可。
  按目录段精确匹配，填 `asset` 不会连带封住 `assets`，两种拼写都存在就都写上。
  据此生成 `snippets/lnmp-upload-guard.conf`：任意层级的同名目录下
  `.php/.phtml/.phar/.cgi/.pl/.py/.sh` 一律 404，上传的 webshell 落地也执行不了；
  PHP 转发段同时带 `try_files $uri =404`，堵住 `/upload/shell.jpg/x.php` 这类
  path info。新建站点自带这两段 include；已存在的站点由 `80-nginx-conf.sh` 按
  server 块自动补 guard include（原文件留 `.bak-lnmp` 备份，注入前后各跑一次
  `nginx -t`，通不过就回滚）。改了本项重跑 `sudo ./scripts/80-nginx-conf.sh` 覆盖
  片段文件，再 `sudo ./ctrl.sh restart nginx` 生效——站点里的 include 路径不变，
  不用逐个站点改配置。
- `mongodb_distro=auto`：按系统自动挑官方构建名，首选不可用自动回退重试；
  跨构建回退时 `mongodb_sha256` 不要 pin 死。
- `mongodb_root_user/pass`：安装后初始化的管理员账号，留空则跳过（裸跑无认证）。
- `mongodb_tools`：`db.sh` 备份/导入用的 database-tools 版本（mongodump/mongorestore，
  服务器 tarball 与 mongosh 都不含），首次执行 `db.sh` 时自动下载安装；留空用脚本
  内置默认版本。详见「数据库备份与导入」。
- `php` 与 `xqkeji` 必须配对（当前 8.5.12 + v1.1.6-php8.5），否则 .so 加载失败。
  xqkeji 以 gitcode 归档为首选源，但 gitcode 的反爬按出口 IP 判，云主机即使带浏览
  器 UA 也会 418；此时脚本改用 gitcode 的 `git clone`（不经那条 WAF，排在 GitHub
  代理之前），仍失败才依次回退 GitHub 代理/直连，最后可填 `xqkeji_url` 指定镜像，
  或手动把包放到 `/usr/local/src/lnmp/`。
- `pie_extensions`：用 packagist 包名（`pecl/zip`、`mongodb/mongodb-extension`），
  gd 是核心 bundled 扩展 PIE 装不了，已由 PHP 编译期 `--enable-gd` 打开。
- `ocserv_port` / `ocserv_network` / `ocserv_netmask` / `ocserv_dns`：VPN 监听端口、
  客户端地址段与下发 DNS；`ocserv_user/pass` 留空则安装时交互式建号（非交互环境留空
  即跳过，之后用 `ocpasswd -c /etc/ocserv/ocpasswd <用户名>` 添加）。
  `/etc/ocserv/ocpasswd` 里**已有账号就不再建号**：升级/重跑不会重复追问，也不会用
  config.ini 里的密码顶掉你手工改过的密码；只有点名一个文件里没有的用户名才当新增。
  官网只提供 ftp:// 下载，国内不通时可填 `ocserv_url` 镜像整段 URL。

- `local_tls_names`：本地测试 HTTPS 的域名名单（空格分隔），默认
  `localhost 127.0.0.1 *.xqkeji.dev`，**留空即关闭**这个功能。详见下面「本地测试 HTTPS」。

## 本地测试 HTTPS（localhost / 127.0.0.1 / *.xqkeji.dev）

`local_tls_names` 非空时，`80-nginx-conf.sh` 会准备一份自签 CA 加一张由它签发的站点证书，
并生成 `conf.d/local-tls.conf`（443 + 上面这份名单）：

- CA：`/usr/local/lnmp/tls/lnmp-local-ca.crt`（私钥同目录，有效期 10 年）
- 站点证书：`lnmp-local-server.crt`（825 天，SAN = 名单；天数照 mkcert 取值，超过 825 天
  macOS/iOS 直接拒绝）

为什么不直接自签一张站点证书：`.dev` / `.app` 在浏览器 HSTS 预加载名单里，证书不受信时连
"继续访问"按钮都没有，只能把 CA 导进设备信任库。导入的是 CA，之后证书到期或改名单只管重签
（重跑 `sudo ./scripts/80-nginx-conf.sh`），设备不用再导第二次。CA 同时会装进服务器自己的
信任库，本机 `curl https://localhost` 也不报错。

重签条件：SAN 名单变了、证书链不通到当前 CA、或剩余有效期不足 30 天，三者都不满足就复用现有
文件。`conf.d/local-tls.conf` 已存在则保留，改了名单要自己同步里面的 `server_name`。

设备侧导入 CA（先把 `lnmp-local-ca.crt` 从服务器拷到本机）：

| 设备 | 导入 | 撤销 |
| --- | --- | --- |
| Windows | `certutil -addstore -f ROOT lnmp-local-ca.crt` | `certutil -delstore ROOT "lnmp Local Testing CA"` |
| macOS | `sudo security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain lnmp-local-ca.crt` | 钥匙串访问里删除该证书 |
| Linux（Debian/Ubuntu） | `sudo cp lnmp-local-ca.crt /usr/local/share/ca-certificates/ && sudo update-ca-certificates` | 删掉该文件后 `sudo update-ca-certificates --fresh` |
| Linux（RHEL 家族） | `sudo cp lnmp-local-ca.crt /etc/pki/ca-trust/source/anchors/ && sudo update-ca-trust` | 删掉该文件后 `sudo update-ca-trust extract` |
| Firefox | 设置 → 隐私与安全 → 证书 → 导入（Firefox 用自己的库，不跟系统） | 同处删除 |
| Android | 设置 → 安全 → 加密与凭据 → 安装证书 → CA 证书 | 同处删除 |
| iOS | 隔空投送/下载 .crt → 描述文件安装 → 设置 → 通用 → 关于本机 → 信任证书 | 删除描述文件 |

两个坑：

- `*.xqkeji.dev` 只覆盖**一层**标签，且不含主域本身：`a.xqkeji.dev` 命中，`xqkeji.dev` 和
  `a.b.xqkeji.dev` 都不命中。需要就往名单里加，重跑脚本会重签。
- 用 IP 访问（`https://127.0.0.1/`）时客户端不发 SNI，nginx 只能按"该端口的默认服务器"选
  证书。`local-tls.conf` 在 `conf.d` 里排序靠前，默认就是它；这份文件刻意不写
  `default_server`，避免和你自己站点里的声明撞成 `nginx -t` 报错——若你的站点已声明
  `default_server`，无 SNI 的请求归那个站点，本地证书不会被选中。

## 新增站点（本地 / 公网域名）

`bin/add-site.sh` 一条命令登记一个站点，不必重跑 `install.sh`：

```bash
sudo ./bin/add-site.sh crm                     # 项目目录默认 www/crm
sudo ./bin/add-site.sh crm /path/to/project    # 也可显式指定（原生安装无挂载限制，任意位置均可）
```

项目结构参照 dnmmp：站点入口是 `<项目目录>/www`，**必须已存在**，否则报错且不写任何配置。默认项目目录在本仓库根的 `www/` 下（已加入 `.gitignore`，用户项目不进 git）。

命令会**交互询问站点域名**：

- **回车用默认 `<name>.xqkeji.dev`** → 按 `config.ini` 的 `local_tls_names` 实际名单判定：精确命中或一级通配命中（`*.xqkeji.dev` 不含主域本身）走本地路径——复用 80-nginx-conf.sh 生成的本地测试证书（**无需重签**），并在 `/etc/hosts` 追加 `127.0.0.1 <域名>`。
- **输入其它域名（如 `crm.example.com`）** → 公网站点：ngx_http_acme_module 自动签发并续期 Let's Encrypt 证书，复用已有的 `conf.d/acme.conf`，不写 hosts。
- 非交互环境（管道、钩子）不提问，直接用默认域名；环境变量 `ADD_SITE_DOMAIN=<域名>` 可显式指定（供脚本化使用）。

生成的 `conf.d/<name>.conf`：80 端口 301 跳转 https（ACME 站点豁免 `/.well-known/acme-challenge/` 供模块响应验证），443 ssl + `server_name <域名>` + `root <项目目录>/www`，并 include `snippets/lnmp-upload-guard.conf` 与 `snippets/lnmp-php.conf` 两段公共片段（上传目录禁执行 + PHP 转发，与默认站点同款防护）。

**公网域名的前提**（脚本会逐项预检，不满足直接报错并给出修复命令）：

- `config.ini` 的 `nginx_acme` 非空（ACME 已启用），且 80-nginx-conf.sh 已跑过（`load_module` 已注入、`conf.d/acme.conf` 已生成）；
- 域名 DNS A 记录已指向本机公网 IP；80 端口公网可达（防火墙收紧策略已放行 80/443，HTTP-01 验证走 80）；
- ACME 模块仅支持 HTTP-01，**签不了泛域名证书**，每个站点各签一张。签发是异步的（首次需几秒到几十秒），进度与失败原因见 `/var/log/nginx/error.log`。

本地路径的前提：`local_tls_names` 非空且本地测试证书已生成。`xqkeji.dev` 是本地测试占位域名，名单关闭或不含它时脚本会拦下默认域名，不会让它悄悄走 ACME。

**幂等**：`<name>.conf` 已存在不覆盖；域名已被其它配置的 `server_name` 占用就跳过（按完整 token 比对，`othercrm.xqkeji.dev` 不算占用 `crm.xqkeji.dev`；通配符覆盖不算占用，精确 `server_name` 优先于通配）；hosts 里已有该域名（大小写不同、与其它域名同行都算已有）就跳过追加。`nginx -t` 不通过时删掉刚生成的配置再报错，原有站点不受影响；找不到可执行的 nginx 时只告警，配置留给下次启动。

新站点不声明 `default_server`（lnmp 现有约定）：`https://127.0.0.1/` 这类无 SNI 的 IP 访问归 `conf.d` 字母序最前的 443 站点，请始终用域名访问。

fast-admin 用 `composer create-project` 建项目时会自动向上找到并执行 `bin/add-site.sh`（与 dnmmp / wnmmp 同一约定路径，项目建在本仓库 `www/` 下即可被找到）。登记需要 root：composer 以普通用户运行时脚本会提示改用 `sudo ./bin/add-site.sh <name> "项目目录"` 手动补登记，项目创建本身不受影响。

## 代码结构

```
install.sh          主入口（只编排，活都在 scripts/ 下）
config.ini          所有版本号与开关
ctrl.sh             服务管理 start/stop/restart/status
db.sh               数据库备份与导入（MongoDB，压缩单文件，见「数据库备份与导入」）
bin/add-site.sh     登记站点（交互选域名：本地测试证书+hosts / ACME 自动签发，见「新增站点」）
lib/common.sh       常量、日志、下载、幂等状态
lib/os.sh           系统抽象层入口（按家族 source lib/os/*.sh）
lib/os/common.sh      发行版探测 + 契约分发 + 幂等安装包装（不含包名）
lib/os/debian.sh      apt 家族：包管理实现 + 依赖组包名表
lib/os/rhel.sh        dnf/yum 家族：包管理实现 + EPEL/CRB + 依赖组包名表
lib/config.sh       读 config.ini（键名白名单，不 eval）
lib/preflight.sh    环境预检（root、系统家族、架构、端口、磁盘）
lib/service.sh      服务启停（systemd / 无 systemd 双路径）
scripts/00-deps.sh  依赖分组入口（装哪一组、为什么装；包名表在 lib/os/ 下）
scripts/10-nginx.sh       nginx（src / apt 双路线）
scripts/20-mongodb.sh     MongoDB + mongosh + 账号初始化
scripts/30-php.sh         PHP 编译
scripts/40~60-*.sh        Composer / PIE / PHP 扩展
scripts/70-xqkeji.sh      xqkeji 扩展
scripts/75-ocserv.sh      ocserv SSL VPN（源码编译 + 配置 + 账号 + 证书）
scripts/78-firewall.sh    防火墙收紧（仅放行 80/443/VPN 端口，SSH 限本机+VPN 段；含 undo）
scripts/80-nginx-conf.sh  nginx 配置骨架 + snippets 公共片段 + 默认站点（含上传目录禁执行注入、本地测试 HTTPS 证书）
scripts/90-systemd.sh     systemd 单元 + 开机自启（SELinux/防火墙检测告警）
scripts/99-verify.sh      安装结果自检
```

## 设计约定

1. **幂等**：已装版本记在 `state/<名>.version`，重复执行自动跳过。
2. **不 eval 配置**：ini 键名走白名单，值只做赋值。
3. **sha256 有则校验**，留空跳过；下载支持多镜像/多构建候选自动回退。
4. **国内源优先**：gitcode/gitee 镜像、TUNA nginx apt 仓库、rsproxy Rust 工具链，均可在
   config.ini 换回官方源。

## 许可证

本项目以 **AGPL-3.0-only** 发布，条款全文见 [LICENSE](LICENSE)。
