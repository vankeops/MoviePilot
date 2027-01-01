# MoviePilot 群晖套件（SPK）—— 原生打包

不依赖 Docker，把 MoviePilot 的完整原生运行环境打进套件：内置 Python 3.14 运行时、
Node 运行时、前端发布包、站点资源与 CJK 检索扩展，安装后零联网即可启动。

## 为什么是原生

MoviePilot 后端要求 `Python >= 3.14`（`pyproject.toml`），DSM 自带环境没有该解释器，
因此运行时必须随包分发。构建时使用 `uv` 拉取的 **python-build-standalone** 版本
（glibc 2.17 基线），避免 Debian trixie 构建出的二进制在 DSM 上出现
`GLIBC_x.yy not found`。

前端不是静态文件直出，而是官方发布包（`dist` + `service.js` + `node_modules`）在 3000
端口提供页面并反代 `/api` 到后端 3001。因此包里同时包含 Node 20.12.1 运行时。

## 目录布局

```
/var/packages/moviepilot/target/        # 套件主体（package.tgz 解包内容）
├── app/                                # 后端源码
├── app/application/site/*.so           # 站点资源（resources.v3，cp314）
├── public/                             # 前端（dist + node_modules + service.js）
├── venv/                               # Python 3.14 虚拟环境（与 local_setup 默认目录一致）
├── .runtime/python/                    # python-build-standalone 解释器
├── .runtime/node/                      # Node 20.12.1
└── scripts/                            # 官方 CLI 与安装脚本

/var/packages/moviepilot/var/config/    # 运行期数据（升级、卸载默认保留）
├── user.db                             # 数据库
├── app.env                             # 运行配置
├── logs/                               # 日志
└── cache/  temp/
```

## 构建

必须在 **最终安装路径** 下构建——venv 的 shebang 与 `pyvenv.cfg` 写死绝对路径，
换路径后整体失效。

```bash
# 需要 root 或免密 sudo；uv、rsync 必装
cd /path/to/MoviePilot
RESOURCES_DIR=/path/to/MoviePilot-Resources \
ARCH=x86_64 \
./spk/build-spk.sh
# 产物：out/moviepilot_x86_64_v<version>.spk
```

CI 方式见 `.github/workflows/spk.yml`：`workflow_dispatch`（需工作流先存在于默认分支）
或向 `dev` 推送命中 `spk/**` 等路径的改动自动触发，也可推 `v*` tag。

## 版本约定

- SPK 版本号唯一来源是 `version.py` 的 `APP_VERSION`，前端版本取 `FRONTEND_VERSION`
- 升版本时不要手改 `spk/INFO`，`build-spk.sh` 负责替换 `@VERSION@` / `@ARCH@`
- 产物命名 `moviepilot_<arch>_v<version>.spk`，与套件源索引一同刷新

## 安装与验证清单

1. 套件中心 → 设置 → 套件来源 添加你的源地址，安装 `moviepilot_<arch>_v<version>.spk`
2. 安装完成后先看 `/var/packages/moviepilot/var/config/logs/` 是否有 `moviepilot.log`
3. `http://<NAS_IP>:3000` 应出现 V3 初始化页面，创建管理员账号并保存 API Key
4. 登录后检查「设置 → 系统」里 Python 版本显示 3.14、前端版本与 `FRONTEND_VERSION` 一致
5. 站点功能：搜索任一站点，确认资源包已加载（缺失会提示站点不可用）
6. 启停验证：套件中心停止后再启动，进程应正常收尾与重建

## 已知限制（原生包与 Docker 镜像的差异）

| 能力 | 原生 SPK | 说明 |
|---|---|---|
| 浏览器仿真 / 部分签到插件 | 不可用 | 未内置 Chromium 内核，依赖 cloakbrowser 的功能会失败 |
| 本地媒体库视频直通（fMP4） | 不可用 | 未内置 FFmpeg |
| Rclone 相关插件 | 不可用 | 未内置 Rclone |
| 其余核心功能（订阅、搜索、下载、整理、刮削、刷库、通知、插件、工作流、Agent） | 可用 | 与镜像一致 |

需要上述能力时，仍建议用 Docker 镜像部署；两种方式可共存（端口错开即可）。

## 故障排查

- **套件能装不能启**：先看 `var/config/logs/package-start.log` 与 `moviepilot.log`；
  `start-stop-status` 已把日志尾部输出到 stderr，套件中心会直接显示
- **`GLIBC_x.yy not found`**：说明解释器不是 python-build-standalone 构建，检查
  `build-spk.sh` 的 `uv python install` 步骤是否被替换成系统 python
- **页面白屏 / 3000 无响应**：确认 `public/dist/version.txt` 存在且 `service.js` 可执行，
  以及 `.runtime/node` 下 node 能运行
- **权限错误**：`postinst` 会把 `var` 目录 chown 给 `moviepilot`，手工改过权限后需重做
