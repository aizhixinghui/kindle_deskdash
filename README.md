# Kindle DeskDash

把越狱后的 Kindle（KOReader）横屏变成一张桌面看板：时钟、日历、天气、六条待办、电量和主机连接状态，点一下待办就能在网页上同步勾选结果。

服务端是一个零依赖的 Python 标准库 HTTP 服务，可跑在你的 Mac 上（局域网），也可部署到云服务器（公网 HTTPS）。

## 它怎么工作

```
Kindle (KOReader Lua 插件)
├─ 时钟 / 日历 / 天气 / 电量：设备端绘制，天气直连 Open-Meteo
└─ 六条待办：轮询服务端（HTTPS 优先，失败降级 HTTP）
        ↑
服务端 (Python 标准库 HTTP 服务, 8787)
├─ /api/state   读取待办
├─ /api/todos   保存待办（支持整批或单条 id/done）
└─ /            浏览器编辑页

云端部署时前面再挂一层 Nginx： terminates TLS + Basic Auth → 反代到 127.0.0.1:8787
```

- 主机休眠或不可达时，Kindle 用本地缓存继续显示，底部显示「○ 断连」并允许设备进入屏保省电；恢复后自动同步、重新点亮常亮。
- 天气与待办分走两条链路：天气不经过服务端，服务端关机时天气仍会刷新。
- 电量为设备本地读取，不依赖网络。

## 目录结构

```
kindle-plugin/
  deskdash.koplugin/main.lua      KOReader 插件本体
  deskdash_config.example.json   配置示例（复制为 deskdash_config.json 后使用）
mac-service/
  server.py                      零依赖 HTTP 服务 + Web 编辑页
  status.py / status_hook.py     已移除的 WorkBuddy 状态（仅本地占位，不入库）
  deploy_to_kindle.py            挂载 Kindle 后部署（默认 dry-run）
  verify_kindle.py               独立只读校验
  install-autostart.sh           [Mac] launchd 开机自启
  com.kindle.deskdash.plist      [Mac] launchd 模板（__PROJECT__ 占位）
deploy/
  setup-ecs.sh                   [云端] Ubuntu ECS 一键初始化
  deskdash.service               [云端] systemd unit
  nginx-deskdash.conf            [云端] Nginx 反代 + Basic Auth 片段
data/                            运行时数据，已 gitignore
```

## 方案一：部署到云服务器（推荐）

前提：一台 Ubuntu ECS、一个已配好 HTTPS 证书的域名（证书由你现有的 Nginx 配置管理）。链路是 Kindle → 你的 HTTPS 域名 → Nginx（Basic Auth）→ 127.0.0.1:8787。

**1. 初始化服务端**

把仓库拷到 ECS，执行一键脚本（建 `deskdash` 系统用户、装 nginx/htpasswd、生成登录账号、装 systemd 服务）：

```bash
sudo bash deploy/setup-ecs.sh
```

脚本会提示输入登录用户名并设置密码，这个账号供 Kindle 和浏览器访问编辑页时使用。

**2. 接反代到你的 HTTPS 站点**

把 `deploy/nginx-deskdash.conf` 的内容粘到你已有的 `server { listen 443 ssl; ... }` 块里，然后：

```bash
sudo nginx -t && sudo systemctl reload nginx
```

默认挂在域名根目录；若想挂在子路径（如 `/deskdash/`），按文件内注释同时改 `location` 和 Kindle 端的 `service_base`。

**3. 迁移待办数据**（可选）

```bash
scp data/todos.json <user>@<ecs-ip>:/opt/deskdash/data/
sudo systemctl restart deskdash
```

**4. 配置 Kindle**

按下方「在 Kindle 上安装插件」，把 `service_base` 设为 `https://YOUR_DOMAIN`（或带子路径），并填入 `auth_user` / `auth_password`。

服务运维：`systemctl status deskdash`、`journalctl -u deskdash -f`。防火墙/安全组只需放行 443（和你的 SSH 端口），**不要**对外开放 8787。

## 方案二：跑在 Mac 上（局域网）

```bash
# 前台运行（调试用）
python3 mac-service/server.py

# 或设成登录后自启（会生成带本机绝对路径的 plist）
bash mac-service/install-autostart.sh
```

注意：迁移到云端后 `server.py` 默认只监听 `127.0.0.1`（由 Nginx 反代）。若要在 Mac 上直连，先把 `HOST` 改回 `"0.0.0.0"`。打开 <http://127.0.0.1:8787/> 编辑六条待办。

## 在 Kindle 上安装插件

1. 把 `kindle-plugin/deskdash.koplugin/` 拷到 Kindle 的 `koreader/plugins/`。
2. 复制 `kindle-plugin/deskdash_config.example.json` 为 `koreader/settings/deskdash_config.json`，按你的部署方式设置：
   - 云端：`service_base` = `https://YOUR_DOMAIN`（或 `https://YOUR_DOMAIN/deskdash/`），填 `auth_user` / `auth_password`。
   - 局域网：`service_base` = `http://192.168.1.23:8787`，`auth_*` 留空。
3. 退出 KOReader，重新挂载 Kindle 为磁盘，用仓库自带的部署脚本（默认只预演，加 `--apply` 才写入）：

```bash
python3 mac-service/deploy_to_kindle.py            # dry-run
python3 mac-service/deploy_to_kindle.py --apply    # 备份 → 写入 → 校验
```

脚本会自动备份设备上的 `settings/*.lua` 与 `documents/MiuRead`，再用独立的 `verify_kindle.py` 做只读验收。FAT 卷上如出现 `._main.lua` AppleDouble 残留，可在终端执行：

```bash
dot_clean -m /Volumes/Kindle/koreader/plugins/deskdash.koplugin
```

## 配置说明

`deskdash_config.json` 关键字段：

| 字段 | 含义 | 默认值 |
| --- | --- | --- |
| `service_base` | 服务端地址（http 或 https，可带子路径） | `https://YOUR_DOMAIN/deskdash` |
| `auth_user` / `auth_password` | HTTP Basic Auth 凭据，留空表示无鉴权 | 空 |
| `allow_http_fallback` | HTTPS 失败时是否降级 HTTP（老 Kindle CA 兼容） | `true` |
| `weather_lat` / `weather_lon` | Open-Meteo 查询坐标 | 上海 31.2304 / 121.4737 |
| `weather_url` | 天气接口 | Open-Meteo forecast |
| `boot_dashboard` | 启动 KOReader 时自动弹看板 | `true` |
| `state_interval` | 待办轮询间隔（秒） | `120` |
| `weather_interval` | 天气刷新间隔（秒） | `1800` |

> 老 Kindle 固件可能不信任新证书链。`allow_http_fallback` 开启时，TLS 失败会自动改用 HTTP 重试——此时 Basic Auth 凭据是明文传输的，请只在可信网络下使用；如果设备能正常验证证书，建议设为 `false`。天气链路不受此字段影响。

## 注意事项

- 看板显示且主机可连时通过 `lipc-set-prop com.lab126.powerd preventScreenSaver 1` 阻止屏保；与主机断连或退出看板时会自动释放、允许进入屏保省电。若 KOReader 被强杀，该属性可能残留为 1。
- 本仓库不包含任何个人待办、运行时数据、书籍或设备配置快照；`data/`、`备份/` 均已在 `.gitignore` 中排除。
- 公网部署务必开启 Basic Auth 并只经 HTTPS 访问，避免待办被陌生人读写。

## License

MIT，见 [LICENSE](LICENSE)。
