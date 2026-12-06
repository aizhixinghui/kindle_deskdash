# Kindle DeskDash

把越狱后的 Kindle（KOReader）横屏变成一张桌面看板：时钟、日历、天气、六条待办、电量和主机连接状态，点一下待办就能在电脑上同步勾选结果。

## 它怎么工作

```
Kindle (KOReader Lua 插件)
├─ 时钟 / 日历 / 天气：设备端直接绘制，天气直连 Open-Meteo
└─ 六条待办：局域网 HTTP 轮询 Mac 上的小服务（默认 8787）
        ↑
Mac (Python 标准库 HTTP 服务)
├─ /api/state   读取待办
├─ /api/todos   保存待办（支持整批或单条 id/done）
└─ /            浏览器编辑页
```

- 电脑休眠或不在同一 Wi-Fi 时，Kindle 用本地缓存继续显示，恢复后自动同步；底部会显示「● 已连接 / ○ 断连」。
- 天气与待办分走两条链路：天气不经过电脑，所以电脑关机时天气仍会刷新。
- 电量为设备本地读取，不依赖电脑和网络。

## 目录结构

```
kindle-plugin/
  deskdash.koplugin/main.lua      KOReader 插件本体
  deskdash_config.example.json   配置示例（复制为 deskdash_config.json 后使用）
mac-service/
  server.py                      本地 HTTP 服务 + Web 编辑页
  deploy_to_kindle.py            挂载 Kindle 后部署（默认 dry-run）
  verify_kindle.py               独立只读校验
  install-autostart.sh           安装 launchd 开机自启
  com.kindle.deskdash.plist      launchd 模板（__PROJECT__ 占位）
data/                            运行时数据，已 gitignore
```

## 在 Mac 上准备服务

```bash
# 前台运行（调试用）
python3 mac-service/server.py

# 或设成登录后自启（会生成带本机绝对路径的 plist）
bash mac-service/install-autostart.sh
```

打开 <http://127.0.0.1:8787/> 编辑六条待办。

## 在 Kindle 上安装插件

1. 把 `kindle-plugin/deskdash.koplugin/` 拷到 Kindle 的 `koreader/plugins/`。
2. 复制 `kindle-plugin/deskdash_config.example.json` 为 `koreader/settings/deskdash_config.json`，把 `service_base` 改成 Mac 的局域网 IP，例如 `http://192.168.1.23:8787`。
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
| `service_base` | Mac 服务的局域网地址 | `http://YOUR_MAC_LAN_IP:8787` |
| `weather_lat` / `weather_lon` | Open-Meteo 查询坐标 | 上海 31.2304 / 121.4737 |
| `weather_url` | 天气接口 | Open-Meteo forecast |
| `boot_dashboard` | 启动 KOReader 时自动弹看板 | `true` |
| `state_interval` | 待办轮询间隔（秒） | `120` |
| `weather_interval` | 天气刷新间隔（秒） | `1800` |

> 换 Wi-Fi 后 Mac 的局域网 IP 可能变化，届时只需更新 `service_base` 并重新拷贝配置到 Kindle；天气不受影响。

## 注意事项

- 看板显示且主机可连时通过 `lipc-set-prop com.lab126.powerd preventScreenSaver 1` 阻止屏保；与主机断连或退出看板时会自动释放、允许进入屏保省电。若 KOReader 被强杀，该属性可能残留为 1。
- 本仓库不包含任何个人待办、运行时数据、书籍或设备配置快照；`data/`、`备份/` 均已在 `.gitignore` 中排除。

## License

MIT，见 [LICENSE](LICENSE)。
