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
4. 选择客户端所需的帧率、SDR 和偶数宽高。默认使用请求的分辨率。客户端请求的奇数宽高会向下对齐到偶数像素，例如 1179 × 2556 会使用 1178 × 2556。手动固定宽高时仍须填写偶数。以 3040 × 1904 像素和 2× HiDPI 为例，桌面的逻辑尺寸为 1520 × 952。可按已认证的配对名在「客户端显示设置」中覆盖下一次连接的显示尺寸。首次配置默认 VideoToolbox 硬编码，码率上限为 10000 kbps。可在 Sunshine 设置中调高码率上限，例如 60000 kbps。修改后重启 Sunshine 生效。实际码率还取决于 Moonlight 的请求和协议开销。
5. Sunshine 创建虚拟屏时，需要一块在线、活动且未镜像的原屏。Jump Desktop 会话可按下述规则自动交接。其他镜像组和额外屏幕仍会阻止创建虚拟屏。首次测试请保留其他可用的本机操作方式。

从「应用程序」启动桥接版后，在 Web 管理页重启 Sunshine 会结束原菜单栏进程，由新进程接管，避免留下无法响应的旧图标。新进程通过 macOS 的 posix_spawn 启动，只继承标准输入输出和错误流，启动时最多等待 2.5 秒让上一实例的看门狗释放锁。从终端直接启动时保留原进程转发退出信号，以便使用 Ctrl+C 停止服务。

## Sunshine 与 Jump Desktop 互斥

菜单栏的「Sunshine 与 Jump 互斥（后连接者接管）」和 Web 管理页 Virtual Display 下的 **Let the newest connection take control** 是同一个开关。新安装和旧设置缺少 `jumpExclusive` 时默认开启。关闭后会保留该选择，两边不再主动断开对方，Sunshine 仍会拒绝捕获不属于自己的镜像桌面。

- **Moonlight 后连接**。已配对客户端发起新的串流请求并通过显示策略检查后，Sunshine 检查录屏权限和原屏身份，使用辅助功能调用 Jump Desktop Connect 状态菜单中各个当前连接的 Disconnect 操作。确认旧会话已退出、同一块原屏恢复可用后，才创建 Sunshine 虚拟屏。请求断开后，后续编码或客户端握手仍可能失败，这时可重新连接 Jump。
- **Jump 后连接**。Sunshine 在握手和串流期间检查本次登录的 Jump 桌面代理进程。新会话出现后，通常在一秒内通知 RTSP 服务结束这一代的待连接请求和所有共享串流，保留已启动的应用、Jump 服务和 Sunshine 服务。旧通知不会结束后来的 Sunshine 会话。
- **适用范围**。针对安装在 `/Applications/Jump Desktop Connect.app` 的 Mac 版 Connect，识别当前用户的 `--desktopproxy` 子进程，并验证 Jump 应用签名。支持共享单块原屏，以及 Jump Desktop Display 为镜像源、原屏为唯一接收屏的布局。自动断开使用 Connect 的[按用户断开菜单](https://docs.jumpdesktop.com/viewer/workflows/remote-support/)，要求状态栏可用且辅助功能能读到英文连接计数和 Disconnect 菜单项。其他版本、菜单语言和隐藏菜单可能影响识别。不会结束 Jump 后台进程、改变登录项或保存管理员密码。
- **诊断**。`--bridge-status` 显示 `jumpExclusive`。开启时，`jumpSession` 表示当前是否检测到 Jump 会话。若出现 `jump_accessibility_required`，请检查 Sunshine 的辅助功能权限。`jump_menu_unavailable` 表示无法确认断开菜单，`jump_layout_unsupported` 表示无法确定会保留哪块屏幕，`jump_disconnect_pending` 表示会话或显示器还没有完成退出。此时 Sunshine 暂停本次接入，可在原屏恢复后重连。

## 虚拟显示器设置

从菜单栏点「虚拟显示器设置…」，或在本机 Web 管理页的配置中打开 Virtual Display。默认跟随客户端分辨率，使用 2× HiDPI 和 60 Hz。关闭 HiDPI 可使用 1×。120 Hz 为实验模式，显示器刷新率不代表实际收到的视频帧率。配对名对应的尺寸优先于全局尺寸。串流过程中支持动态刷新虚拟屏分辨率与横竖屏：客户端可通过控制通道 `0x5506` 请求新分辨率，或由同一客户端以新分辨率 `/resume` 重连；宿主机侧修改 Web 配置、点菜单栏「旋转虚拟屏（仅本次串流）」、在系统设置中切换虚拟屏模式，或执行 `--bridge-rotate` / `--bridge-resize WxH` 也会就地刷新虚拟屏、重建捕获与编码器、同步更新键鼠映射，并向客户端发送 `0x5507` 分辨率变更通知与新的 IDR 帧。关闭虚拟显示器会暂停接入，避免意外串流实体桌面。

**帧率和刷新率独立设置**。Moonlight 可以请求 24、30、50、60、90、120、144 FPS 等帧率。RTSP 的整数帧率接受 2 到 1000，HTTP mode 也兼容毫赫兹值和省略尺寸。虚拟屏继续使用选定的 60 或 120 Hz。每个编码会话按自己的帧率读取最新画面。请求超过虚拟屏刷新率时，独立画面的数量仍受虚拟屏、编码器和网络限制。

**分辨率和缩放分开保存**。新连接默认采用客户端请求的宽高。开启「客户端显示设置…」或 Web 页的 Per-Client Resolution and Scaling，可为每台设备选择分辨率策略，另选 1×、2× HiDPI 或跟随全局缩放。虚拟屏刷新率使用全局保存的 60 或 120 Hz。

- **跟随客户端分辨率**（默认）按每次请求选择尺寸，即使全局设置了固定尺寸也可单独跟随。HTTP 未提供尺寸时，先用 3040 × 1904 进行探测，再按 RTSP 握手收到的尺寸设置显示器。
- **固定分辨率**使用指定的像素宽高，客户端的动态请求不会改写它。切回跟随时，当前串流会重新采用最近一次有效的客户端请求。
- **使用全局分辨率设置**继承全局的跟随或固定策略。仅改变缩放时会保留原有策略。

菜单旋转、CLI 调整和系统设置里的临时宽高只对当前串流生效。旋转按钮只交换虚拟屏宽高。要随设备转动，客户端须发送动态尺寸请求或用新尺寸重连。旧版本已保存的非零宽高无法区分手动固定和自动记忆，升级时保留这些配置。需要恢复自动跟随时，请在对应配对名下选择「跟随客户端分辨率」并保存。

**PiKVM 镜像与物理屏断开**。物理屏策略在下次新建会话时生效。

macOS 可能在创建虚拟屏时自动套用已保存的镜像布局。Sunshine 核对本进程刚刚创建的虚拟屏、原物理屏的 ID 和 UUID 以及镜像方向。当 PiKVM 已在镜像正确的虚拟主屏，且模式与请求一致时，可以直接沿用。准备过程中若发生错误，恢复逻辑也会核对这对显示器，避免遗留无法独立使用的接收屏。外部镜像组不会被接管。

- 默认关闭「断开物理显示器」。当唯一的原显示器在 ColorSync 中名为 PiKVM 或 PiKVM 加空格和型号（如 PiKVM V3）时，虚拟屏为主屏和镜像源，PiKVM 同步显示串流桌面，能看到相同的内容。物理输出的刷新率可能低于虚拟屏。其他显示器保持左侧扩展模式。
- 开启「断开物理显示器」会优先尝试软断开，不会同时镜像。Sunshine 核对双屏布局、虚拟主屏、颜色配置和独立守护进程后，记录恢复信息，再通过 macOS 私有接口临时停用物理输出。系统可能在断开 HDMI 后加载另一个显示模式，程序会重新选中目标模式并核对缩放与 sRGB。软断开不会关闭显示器电源。
- 若系统拒绝镜像或断开，且能确认原布局安全，程序保留左侧扩展屏。菜单栏及 `--bridge-status` 的 `physical` 字段显示实际结果。镜像时 `mirrorSink` 是物理接收屏 ID，`--bridge-inspect` 中该屏的 `mirrors` 指向虚拟主屏 ID。

最后一路串流结束时，程序先解除自己创建的镜像或重新启用物理屏，核对原物理屏，再恢复排列并释放虚拟屏。守护进程在宿主异常退出时接管恢复。如果显示管理队列连续 10 秒没有心跳，守护进程会尝试重新启用记录中的物理屏。首次测试请保留独立远程管理通道。若软断开后系统暂时查不到 UUID，仅在同一登录会话内尝试重新启用当时记录且未被其他屏幕占用的离线 ID。释放虚拟屏前仍须核对物理屏 UUID。

当 Jump 已接管原屏时，macOS 可能把在线的 PiKVM 标记为非活动。恢复流程核实原屏 UUID 和外部镜像方向后，只释放 Sunshine 的虚拟屏，保留 Jump 的镜像组。若仍无法核实输出，服务会保留恢复记录并显示 `restore_pending`，后台重试期间仍能查询状态或执行恢复命令。新串流需等恢复完成后才能开始。

如果 BetterDisplay 等程序自动接回物理屏，菜单会提示物理屏已重新启用。布局仍为已验证的左侧副屏时，Sunshine 会继续串流。需要持续断开时，请退出冲突的显示管理程序。

## 会话与恢复

Sunshine 主程序内的 Swift 模块负责菜单、虚拟屏、显示布局和恢复。启动时仍执行上游编码能力探测。收到有效的启动或继续请求后，程序先创建 sRGB 虚拟主屏，暂时将物理屏移到左侧，再按配置设置镜像或断开物理屏。程序核对模式及显示身份后再探测并捕获。目标失效时停止捕获，避免误播其他屏幕。虚拟屏使用运行时检查的私有 CGVirtualDisplay API，系统更新可能使其失效。

切换主屏后，Sunshine 在第一个客户端开始串流前重新绑定键鼠，继续使用原有的 HiDPI 坐标换算。桥接期间由内置模块独占屏幕配置，Sunshine 的显示设备模式和恢复设置不会另行改动实体屏。

多个客户端共享同一显示器和捕获画面。后加入的客户端需使用相同的编码分辨率和 SDR，各自选择串流帧率。显示尺寸覆盖只对首个连接生效。画面采用 Rec. 709 视频范围。加入失败不会撤掉已有客户端的屏幕。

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
"$host" --bridge-rotate
"$host" --bridge-resize 2266x1488
"$host" --bridge-resize 3840x2160 --hidpi
"$host" --bridge-resize 1920x1080 --no-hidpi
```

以上为各自独立的命令。4K 配合 2× HiDPI 可保持 1920 × 1080 的桌面文字大小。省略缩放参数时使用当前缩放。临时尺寸仅影响当前会话，明确选择的缩放会保留。若要每次都使用相同尺寸，可在「客户端显示设置」中固定分辨率。

遇到 503 时，优先查看报错括号内的原因，例如 `restore_pending` 表示仍在恢复原布局，`invalid_stream_fps` 表示串流帧率参数无效。运行 `log show --last 10m --info --predicate 'subsystem == "local.sunshine.DisplayBridge"'` 可以查看原始尺寸、帧率及恢复失败的原因。

`--bridge-status` 中的 `screenCaptureAllowed` 和 `accessibilityAllowed` 分别反映正在运行的 Sunshine 主程序实际获得的录屏和辅助功能权限。主程序退出后仍可用 `--bridge-recover` 重试恢复。诊断结果含本机显示信息，公开前请检查内容。

## 配置与卸载

- `~/.sunshine-display-bridge/host/.config/sunshine/` 保存 Sunshine 配置、配对、证书、应用清单和日志。请勿公开此目录。
- `~/.sunshine-display-bridge/settings.json` 保存暂停状态、物理屏策略、显示模式和客户端覆盖项。`layout.json` 仅用于待恢复的显示事务。请勿在恢复前手动删除。
- 要卸载，请关闭登录项，暂停并恢复，退出 Sunshine，再将应用移到废纸篓。用户配置保留。换回上游版本后使用其原配置目录 `~/.config/sunshine/`。
- 调试时显式设置 `SUNSHINE_DISPLAY_BRIDGE=0` 可在启动时关闭集成显示逻辑并使用上游配置和普通屏幕捕获。此模式可能串流物理桌面。请先退出已有实例。

## 开发验证

在仓库根目录运行 `scripts/test-macos-bridge.sh`。Swift 测试覆盖握手、共享、恢复、权限和过期会话，C++ 测试使用独立套接字验证通信与超时，ScreenCaptureKit 替身验证目标匹配、格式、首帧超时和退出。测试输出位于 `cmake-build-verify/`，不切换真实屏幕。真机验收还需检查客户端首次连接、继续、退出和手动恢复，确认主屏、模式及原布局符合预期。
