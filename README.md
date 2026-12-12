# Hermes Desktop · 飞牛 fnOS 原生版

把 [Nous Research 开源的 Hermes Agent](https://github.com/NousResearch/hermes-agent) 打包成飞牛 fnOS 的**原生第三方应用**（非 Docker）。

- 服务端跑在 NAS 上，飞牛桌面图标 → 统一网关 → **Hermes Desktop 浏览器工作区**（会话、群聊、技能、插件、终端、文件树、定时任务）
- 会话、技能与工作区数据都保存在 NAS 上，手机 / 平板 / 电脑共用一份
- **非 Docker**：安装包内自带源码、uv/python/node/ripgrep、裁剪版 ffmpeg 与预置 Python 环境，安装过程基本不联网
- 端口：**9221** = desktop 工作区（`service_port`，始终监听，默认只绑回环，仅经统一网关访问）；**9220** = 旧 Dashboard（官方已弃用，默认不启动、不监听、不占端口）
- 内置「Hey Hermes」本地唤醒词识别，音频不离开设备；模型服务与语音转写需用户自备 API
- 跟随上游正式版：当前 **v1.0.2**

> 本仓库只做 NAS 侧的移植与打包，不改上游业务代码。上游：[NousResearch/hermes-agent](https://github.com/NousResearch/hermes-agent)（MIT）。

## 与商店里其他 Hermes 包的关系

商店里的 `trim.hermes` 是**第三方包**（维护者 DavidChen），与本仓库没有隶属关系；本包同样是第三方应用，独立注册 `appname = hermes-desktop`：

| 维度 | 本包 |
|---|---|
| 安装目录 | `/vol1/@appcenter/hermes-desktop` |
| 数据目录 | `/vol1/@appdata/hermes-desktop` |
| 共享目录 | `hermes-desktop`、`hermes-desktop/workspace` |
| 网关前缀 | `/app/hermes-desktop`（socket `hermes-desktop.sock`） |
| 端口 | 9221 desktop（service_port）；9220 旧 Dashboard，默认不启动 |
| 运行时 | 跟随上游 `pm/lock.json`，包内自带一份（当前 CPython 3.14.9） |
| 网关适配 | 自研 Python 层 `gateway-proxy.py`（1165 行 asyncio，剥前缀 + `X-Forwarded-Prefix` + WS 隧道） |
| 安装形态 | cn 档预置源码 + 工具闭包 + venv + slim ffmpeg，约 200 MB，装机零下载 |
| 跟随上游 | v1.0.2；`.git` 为安装期可选项，勾选后才可用 `hermes update` |

appname、端口、网关前缀、共享目录全不同 → 两个包可同时安装、各自升级，数据互不互通。

## 安装包：两个档位

| 档位 | 体积（v1.0.2 实测） | 安装时还要下载 | 用途 |
|---|---|---|---|
| `cn`（商店版） | **200.1 MiB** / 209,862,696 B | 无 | 提交应用商店、无外网/无代理安装 |
| `online` | 24.2 MB | 源码 + 依赖（约 900 MB） | 网络好、想少占 NAS 空间 |

`cn` 档包里带的东西：

```
runtime/src.tar.xz            24.6 MB   上游 v1.0.2 源码（剔除 tests/website/node_modules）
runtime/tools/python.tar.xz   18.3 MB   CPython 3.14.9（去调试段后重压）
runtime/tools/{uv,node,npm,pnpm,ripgrep}.tar.*  工具闭包，digest 与 pm 安装一致
runtime/venv.tar.xz           70.1 MB   已建好的 113 个 Python 依赖环境
runtime/tools/ffmpeg.tar.xz    8.7 MB   自建静态 slim ffmpeg + ffprobe
runtime/webapp_dist.tar.xz             预构建前端（NAS 上不需要 node）
```

安装期只做解包 + 路径改写，**不 clone、不装依赖、不联网**；实测冷装（卸载后重装）约 2–3 分钟，其中 Pre-compiled 字节码让首启不再现编译。

其它档位（`online` / `wheel` / `src` / `src+ffmpeg` / `wheel+src` / `full` / `offline`）保留在 `build.sh` 里用于对照与排障，日常不再发布。

## 访问方式

| 方式 | 地址 | 说明 |
|---|---|---|
| 飞牛桌面图标 | `/app/hermes-desktop` | 经统一网关，复用飞牛登录态 |
| desktop 直连 | `http://<NAS>:9221` | 需在向导/设置里开启；开启后强制账号密码登录 |
| 旧 Dashboard | `http://<NAS>:9220` | 官方已弃用，默认不启动，仅排障时开启 |

- `9221` 是 `service_port`，**始终监听**；默认只绑 `127.0.0.1`，只有飞牛网关能访问
- 设置页「访问方式」里的 `WEBAPP_PORT_ACCESS`：开 → 绑 `0.0.0.0:9221`；关 → 只绑回环
- `9220` 由 `DASH_PORT_ACCESS` 控制：关（默认）时**连进程都不起**，不是"绑回环"；本包不做 9220→9221 转发
- 直连是明文 HTTP，密码在登录时以明文过网，建议仅在可信内网开启

登录密码在**安装向导第 2 页**设置（必填，≥8 位），保存在 `<数据目录>/.env`（600 权限）。这是应用自己的密码，与飞牛账号无关。

## 网关适配层（自研）

```
飞牛桌面 iframe
   │  /app/hermes-desktop/**（网关校验飞牛登录态后转发，带 X-Trim-* 身份头）
   ▼
hermes-desktop.sock（Unix Socket，gateway-proxy.py 监听）
   │  剥掉 /app/hermes-desktop 前缀 + 加 X-Forwarded-Prefix
   ▼
127.0.0.1:9221（desktop 工作区，gateway 进程的 webapp 监听器）
```

- **不改写响应体**：上游 `mount_spa` 依据 `X-Forwarded-Prefix` 注入 `window.__HERMES_BASE_PATH__`；而 desktop 的 CSP 会对内联脚本算 `sha256-`，任何 HTML 改写都会让 hash 失配 → 白屏
- **入口补尾斜杠**：`./assets/` 是相对路径，`/app/hermes-desktop`（无尾斜杠）会被当成文件名 → 302 到 `/app/hermes-desktop/`
- **鉴权**：socket 0666（网关进程与应用用户可能不同 uid）；`HERMES_GATEWAY_REQUIRE_TRIM=1` 时要求 `X-Trim-*` 身份头，否则 403
- 这一层是本仓库唯一的自研运行时组件，端口/前缀语义改动必须与 `cmd/main` 一起回归

## 数据与目录

```
/vol1/@appcenter/hermes-desktop/          安装目录（网关 socket 也在这里）
/vol1/@appdata/hermes-desktop/            数据目录
├── config.yaml / .env                    配置与密钥（600）
├── sessions/ skills/ plugins/ cron/
├── installs/<key>/environments/<gen>/venv    PM 管理的真实 venv
├── log/install-runtime.log                安装期日志
└── info.log                               运行期日志（supervisor / gateway）
共享目录（由 fnOS 按应用名创建，文件管理器可见；挂载点见 $TRIM_DATA_SHARE_PATHS）
├── hermes-desktop/                        应用对外的资料目录
└── hermes-desktop/workspace/              工作区文件
```

卸载时按向导选择「保留数据」或「删除数据」。升级覆盖安装会保留数据目录；但**覆盖升级不重建 venv**，若上游依赖变了，启动期 PM 会自动 repair（此时需要联网）。

## 在应用内更新（可选）

`.git` 默认**不拉取**（体积大、且只服务 `hermes update`）。需要时：

- 安装向导第 5 页勾选「拉取 .git」（约 40 MB，需要能访问 GitHub）
- 或装完后在 SSH 里执行 `<数据目录>/scripts/fetch-git.sh`（读 `.env` 里的代理）

之后 `hermes update --check` / `hermes update` 即可跟随上游；应用中心登记的版本号不变，需要严格版控时请重装新包。

## 构建

```bash
# 商店版（cn）
bash packaging/fnOS/scripts/build.sh --preset cn

# 在线版
bash packaging/fnOS/scripts/build.sh --preset online

# 验收（第二参数是档位名）
bash packaging/fnOS/scripts/verify-fpk.sh packaging/fnOS/dist/hermes-desktop-1.0.2-preset.fpk cn
```

本机没有 gcc/binutils 也能构建：`strip-elf.py` 用纯 Python 删调试段，slim ffmpeg 用 zig cc 静态编译（`scripts/build-slim-ffmpeg.sh`，能力回归 24 项全过）。

### CI（.github/workflows/build.yml）

- `push main` / `tag v*` / 手动 `workflow_dispatch`
- 手动触发时 `preset` 留空 = **online + cn 两档**；也可单选 `online` / `cn`
- 勾选 `publish_release` 或推 `v*` tag 才发 GitHub Release；Release 资产为 `hermes-desktop-<ver>-cn.fpk`（主）与 `hermes-desktop-<ver>-online.fpk`
- 签名证书来自仓库的 Actions secrets（开发者私钥与证书的 base64），未配置时产物是 `--nosign`，只能本地装、不能上架

## 仓库结构

```
packaging/fnOS/
├── manifest                # 应用元信息（appname/version/service_port=9221/网关声明）
├── cmd/                    # 生命周期脚本（main / install / upgrade / uninstall / config）
├── config/                 # privilege(run-as: package) 与 resource（共享目录 + bin 链接）
├── wizard/                 # 安装向导（5 页）、应用设置（5 页）、卸载（1 页）
├── ui/                     # 桌面入口 config + images
├── ICON.PNG, ICON_256.PNG  # 64 / 256 图标
└── scripts/
    ├── build.sh                # 构建（档位、预置、签名）
    ├── install-runtime.sh      # 安装期：解工具、铺 venv、登记 facts、必要时补装
    ├── verify-fpk.sh           # 产物验收（按档位断言）
    ├── gateway-proxy.py        # 自研网关适配层
    ├── build-slim-ffmpeg.sh    # 自建静态 ffmpeg
    ├── verify-slim-ffmpeg.sh   # ffmpeg 能力回归（24 项）
    └── strip-elf.py            # 纯 Python 去调试段
fnos.version                    # 打包修订号（同上游版本重打包时递增 -1/-2）
upstream.version                # 钉住的上游正式 tag
```

## 已验证（v1.0.2 / cn 档）

| 项 | 结果 |
|---|---|
| 包体 | 200.1 MiB / 209,862,696 B |
| 签名 | `META-INF/{signature.json,checksums.json,developer.crt}` 齐全，18/18 校验和匹配 |
| 端口 | `9221` 监听、`9220` 不监听（默认） |
| 网关入口 | 桌面图标 → `/app/hermes-desktop` → 9221 正常 |
| 安装 | 卸载重装（冷装）2–3 分钟；数据保留安装秒级 |
| 语音 | slim ffmpeg 24 项能力回归全过（解码 SNR ≥40 dB、编码可被官方版解回） |
| 唤醒词 | pyopen-wakeword + numpy 随 venv 预置，离线可用 |
| 已知缺口 | cn 档不含 `ffprobe` 之外的完整 ffmpeg 能力；`.git` 默认不拉 |

## 已知限制

1. **平台**：`platform = x86`（x86_64）。arm 构建存在但未在 ARM 实机验证。
2. **模型与转写**：应用不自带模型与额度，需配置自己的 API/代理；语音转写同样走外部接口，本地只内置唤醒词。
3. **覆盖升级**：只替换包内文件，不解 `venv.tar.xz`；依赖变化时靠启动期 PM repair（需联网）。
4. **ffprobe**：cn 档保留 `ffmpeg`+`ffprobe`（slim 版），但不含官方全量编解码器；缺 `libass`，字幕烧录不可用。
5. **`/usr/local/bin/hermes` 是共享名**：与 `trim.hermes` 谁后装谁赢；卸载本包时该链接会被删除，另一个应用不会自动恢复。
6. **9220 Dashboard**：官方已弃用，仅排障时开启。

## 许可

- Hermes Agent：[MIT](https://github.com/NousResearch/hermes-agent/blob/main/LICENSE)（© Nous Research）
- 本仓库的移植与打包脚本：MIT
- 图标来自 Hermes 官方资源，版权归 Nous Research 所有
