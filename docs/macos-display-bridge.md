# Sunshine macOS 虚拟显示器版

这是基于 [Sunshine v2026.914.233613](https://github.com/SunshineStream/Sunshine/tree/63d35f702ee9e362e43263742981836ec0710384) 的非官方 fork，沿用仓库的 GPL-3.0 许可。目标平台为 Apple Silicon、macOS 15 或更高版本。需要登录图形桌面。

## 构建与安装

准备 Xcode 及命令行工具、Git、CMake 3.24+、Ninja、pkg-config、Node.js 22 和 npm。脚本通过 Homebrew 查找 ICU 78、OpenSSL 3 和 Opus，也可分别指定 `ICU_ROOT`、`OPENSSL_ROOT_DIR` 和 `Opus_ROOT_DIR`。

```sh
git clone --branch macos-display-bridge --recurse-submodules --shallow-submodules https://github.com/atsrxL/sunshine-mac-bridge.git
cd sunshine-mac-bridge
scripts/build-macos-mod.sh
codesign --verify --deep --strict cmake-build-mod/dist/Sunshine.app
```

首次构建需要联网下载依赖。脚本核对 Boost、FFmpeg 和 miniupnpc 归档的 SHA-256，Web UI 使用仓库的 npm 锁文件。CMake 选项 `SUNSHINE_MACOS_BRIDGE=ON` 会编入 Swift 静态库和原生菜单，并关闭 Qt 托盘。后续运行同一脚本即可增量构建。构建缓存和应用位于 `cmake-build-mod/`。删除这个目录前请先将成品复制到其他位置。

退出已有 Sunshine 和独立显示管理程序，先恢复原有屏幕。用 Finder 将新生成的 `Sunshine.app` 拖到「应用程序」。若已有同名应用，请先另行保存。只需打开这一份应用。包标识为 `local.sunshine.DisplayBridge.Host`，使用本机 ad hoc 签名，未经 Apple 公证。重新构建可能需要再次授权。

## 首次连接

1. 在「系统设置 → 隐私与安全性 → 屏幕与系统音频录制」中允许安装后的 Sunshine。需要键鼠控制时也允许「辅助功能」。授权后退出应用再重新打开。
2. 从菜单栏点「打开 Sunshine」，也可在应用运行时再次打开应用图标。新配置默认使用 [本机管理页](https://127.0.0.1:47990/)，首次访问设置管理员账号。网页使用主机自签证书，管理端口仅监听 IPv4 回环地址。若自定义基础端口，管理端口为该值加一。
3. 在 Moonlight 兼容客户端添加主机，在菜单的「配对设备」页面输入 PIN。默认基础端口为 47989。已有桥接版沿用原端口、配对和应用配置。选择 Desktop 或已配置的应用。
4. 选择 60 FPS、SDR 和偶数宽高。默认使用请求的分辨率，尺寸缺失时使用 3040 × 1904 像素，逻辑尺寸为 1520 × 952。可按已认证的配对名在「客户端显示设置」中覆盖下一次连接的显示尺寸。首次配置默认 VideoToolbox 硬编码，码率上限为 10000 kbps。60 Hz 是显示模式，客户端实际帧率取决于内容、网络和设备。
5. 开始连接前只保留一块在线、活动且未镜像的显示器。远程桌面软件建立的镜像或额外屏幕会阻止创建虚拟屏。请先确保有其他可用的本机操作方式。

## 虚拟显示器设置

从菜单栏点「虚拟显示器设置…」，或在本机 Web 管理页的配置中打开 Virtual Display。默认跟随客户端分辨率，使用 2× HiDPI 和 60 Hz。关闭 HiDPI 可使用 1×。120 Hz 为实验模式，显示器刷新率不代表实际收到的视频帧率。配对名对应的尺寸优先于全局尺寸。修改显示模式后，等所有客户端断开再重新连接。关闭虚拟显示器会暂停接入，避免意外串流实体桌面。

「断开物理显示器」默认关闭。开启后，程序先核对双屏布局、虚拟主屏、颜色配置和独立守护进程，记录恢复信息，再尝试通过 macOS 私有接口临时停用物理输出。若不支持且能确认原布局安全，继续保留左侧物理屏。菜单栏显示当前结果。此功能不会关闭显示器电源。

最后一路串流结束时，程序先重新启用并核对原物理屏，再恢复排列并释放虚拟屏。守护进程在宿主异常退出时接管恢复。如果显示管理队列连续 10 秒没有心跳，守护进程会尝试重新启用记录中的物理屏。首次测试请保留独立远程管理通道。若软断开后系统暂时查不到 UUID，仅在同一登录会话内尝试重新启用当时记录且未被其他屏幕占用的离线 ID。释放虚拟屏前仍须核对物理屏 UUID。

如果 BetterDisplay 等程序自动接回物理屏，菜单会提示物理屏已重新启用。布局仍为已验证的左侧副屏时，Sunshine 会继续串流。需要持续断开时，请退出冲突的显示管理程序。

## 会话与恢复

Sunshine 主程序内的 Swift 模块负责菜单、虚拟屏、显示布局和恢复。启动时仍执行上游编码能力探测。收到有效的启动或继续请求后，程序先创建 sRGB 虚拟主屏，将物理屏移到左侧，再按配置尝试断开物理屏。程序核对模式及显示身份后再探测并捕获。目标失效时停止捕获，避免误播其他屏幕。虚拟屏使用运行时检查的私有 CGVirtualDisplay API，系统更新可能使其失效。

切换主屏后，Sunshine 在第一个客户端开始串流前重新绑定键鼠，继续使用原有的 HiDPI 坐标换算。桥接期间由内置模块独占屏幕配置，Sunshine 的显示设备模式和恢复设置不会另行改动实体屏。

多个客户端共享同一显示器和捕获画面。后加入的客户端需使用相同的编码分辨率和 SDR，帧率不能超过虚拟屏刷新率。显示尺寸覆盖只对首个连接生效。画面采用 Rec. 709 视频范围。加入失败不会撤掉已有客户端的屏幕。

应用准备结束后才开始计算 RTSP 握手超时。最后一个视频会话结束、握手超时或启动失败时会释放相应引用。恢复时核对显示器身份和布局，外部已改变的排列会被保留。显示事务使用当前用户的私有套接字，只有宿主进程可以发起会话准备和确认。活动监视器中还会出现同一可执行文件的 `--bridge-watch` 子进程，负责主程序意外退出后的恢复。无需另装或启动 Bridge。

- 「暂停并恢复」会拒绝后续请求并恢复原屏，暂停状态会保留到下次启动。用「继续接受请求」解除。
- 「单次恢复原布局」允许客户端再次连接。正常退出用菜单中的「退出 Sunshine」。
- 「登录时启动」由 macOS 登录项管理，首次开启可能需要在系统设置中确认。

```sh
host=/Applications/Sunshine.app/Contents/MacOS/Sunshine
"$host" --bridge-status
"$host" --bridge-inspect
"$host" --bridge-pause
"$host" --bridge-unpause
"$host" --bridge-recover
```

以上为各自独立的命令。主程序退出后仍可用 `--bridge-recover` 重试恢复。诊断结果含本机显示信息，公开前请检查内容。

## 配置与卸载

- `~/.sunshine-display-bridge/host/.config/sunshine/` 保存 Sunshine 配置、配对、证书、应用清单和日志。请勿公开此目录。
- `~/.sunshine-display-bridge/settings.json` 保存暂停状态、物理屏策略、显示模式和客户端覆盖项。`layout.json` 仅用于待恢复的显示事务。请勿在恢复前手动删除。
- 要卸载，请关闭登录项，暂停并恢复，退出 Sunshine，再将应用移到废纸篓。用户配置保留。换回上游版本后使用其原配置目录 `~/.config/sunshine/`。
- 调试时显式设置 `SUNSHINE_DISPLAY_BRIDGE=0` 可在启动时关闭集成显示逻辑并使用上游配置和普通屏幕捕获。此模式可能串流物理桌面。请先退出已有实例。

## 开发验证

在仓库根目录运行 `scripts/test-macos-bridge.sh`。Swift 测试覆盖握手、共享、恢复、权限和过期会话，C++ 测试使用独立套接字验证通信与超时，ScreenCaptureKit 替身验证目标匹配、格式、首帧超时和退出。测试输出位于 `cmake-build-verify/`，不切换真实屏幕。真机验收还需检查客户端首次连接、继续、退出和手动恢复，确认主屏、模式及原布局符合预期。
