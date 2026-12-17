# Fan Control

Fan Control 是使用 SwiftUI 构建的原生 macOS 风扇控制工具，功能参考 Macs Fan Control。它提供实时温度与转速监控、风扇调速、本机预设和菜单栏快捷操作。

## 功能

- 实时显示风扇最低、当前、最高转速，以及温度传感器读数。
- 支持系统自动、固定转速和温度双阈值调速，可分别配置每只风扇。
- 提供系统（日常使用）、中负载、高负载和全速散热快捷预设，以及自定义预设的保存、重命名、删除和应用。
- 菜单栏可独立配置图标、旋转动画、温度、转速和数据来源；同时显示温度与转速时采用上下两行。
- 菜单中可选择普通保持唤醒或含合盖模式。普通模式不需要控制服务；含合盖模式尝试关闭内屏和内建键盘背光，并保留低电量、热保护和崩溃恢复。
- CPU、GPU、内存和电池平均温度置顶，具体测点按上游库提供的名称显示；缺少有效测点时不生成对应平均值。
- 支持温度排序、名称或原始键搜索，以及未识别测点筛选。
- 支持摄氏／华氏温标、显示精度、简体中文／英文界面和登录启动。
- 通过 Sparkle 自动检查 GitHub Releases 更新，提供更新说明、下载、签名验证与安装入口。
- 使用原生 macOS 材质；macOS 26 及更新系统提供 Liquid Glass 效果。
- 独立控制服务通过 XPC 通信，具备签名校验、控制权隔离、服务自主调速、写入前恢复日志和读回确认。

## 系统与机型支持

| 项目 | 支持范围 |
| --- | --- |
| 运行系统 | macOS 14 或更新版本 |
| 应用架构 | 仅支持 Apple Silicon（arm64） |
| 温度与转速监控 | 取决于机型公开的 SMC／HID 传感器 |
| 风扇调速 | 不限制 Apple Silicon 机型；识别到兼容控制接口和有效转速范围的风扇即可调速 |
| 无风扇或接口不兼容的设备 | 提供可用的监控功能，并显示不能调速的原因 |

应用按风扇实际提供的 SMC 接口判断能力，支持 `F?md`／`F?Md` 直接模式，按 `flt `／`fpe2` 格式写入目标转速。每次写入都进行读回确认，失败时尝试恢复系统自动。部分机型的接口可能被系统限制，读取成功不保证可以写入；不通过修改测试键或绕过热管理强制开放。全速预设作用于所有检测到的可调速风扇。

设备名称由 DeviceHardware 提供，真实温度测点名称和分类由 SiliconScopeCore 提供。

## 安装与使用

打开 DMG，将 `Fan Control.app` 拖到其中的 `Applications` 快捷入口，再从“应用程序”打开。替换已有应用前先退出正在运行的版本。

目前发布包使用 ad hoc 签名，没有 Apple Developer ID 或 Apple 公证。首次打开时，如果 macOS 阻止运行，请在“系统设置 → 隐私与安全性”中确认来源后选择“仍要打开”。应用应安装到可写的位置；不要直接从只读 DMG 中执行更新。

打开应用即可监控。首次调速时，点击“启用风扇控制…”→“安装并启用…”，由 macOS 请求管理员授权。随后选择策略并应用。关闭主窗口（红色关闭按钮或 `⌘W`）后，应用继续在菜单栏运行；关闭全部普通窗口后隐藏 Dock 图标，可从菜单栏重新打开。`⌘Q` 和“退出”会结束整个应用，包括菜单栏。

### 选择散热预设

主窗口、菜单栏和“管理预设”使用同一组内置策略。预设由用户选择，切换语言或温标不会改变正在运行的策略。

| 预设 | 适用场景 | 控制方式 |
| --- | --- | --- |
| 系统（日常使用） / System (Daily Usage) | 日常办公、浏览网页、轻量开发 | 取消待恢复的调速请求，把风扇交给 macOS |
| 中负载 / Medium Load | 多任务、间歇编译 | CPU 平均温度 60°C 开始提速，90°C 达到最高转速 |
| 高负载 / High Load | 持续编译、CPU 密集计算 | CPU 平均温度 55°C 开始提速，85°C 达到最高转速 |
| 全速散热 / Full speed | 需要持续最大风量 | 每只可控风扇使用自身的最高转速 |

中、高负载需要可调速风扇和 CPU 平均温度测点。两档只使用 CPU 平均温度，GPU 密集型任务可选择系统自动。阈值为预设参数，不代表处理器的温度限制。温度低于起点时，手动曲线仍有最低转速。自定义预设的名称、传感器和阈值保持原样。

所有温度曲线按每只风扇的转速范围做 1.5 次幂插值。曲线预览显示稳态目标。最近三个样本连续升温且趋势持续至少两秒时，控制服务按最近五秒的升温速率预判两秒，最多补偿 3°C，并保留至少一半的剩余温差。实测温度达到上限立即请求全速。降速需要连续三个有效低目标样本确认，之后每秒最多下降 200 RPM。

### 控制与恢复

菜单栏风扇动画默认开启，可在“设置 → 菜单栏”关闭。动画由系统图层合成，减少逐帧重绘；风扇转速不可用时图标保持静止。

更新或重新构建后，若首次连接旧控制服务失败，应用会对当前构建自动尝试更新一次，并请求管理员授权。取消授权后，可在设置或主页弹窗中点击“更新并重新连接…”手动重试。安装器先检查旧安装签名和风扇恢复日志，再迁移服务；失败时尝试回滚。恢复尚未确认时，需先使用原版本应用恢复系统自动。

应用记住最后确认的策略，启动时在连接服务并通过硬件预检后提交一次恢复意图。睡眠前由控制服务交还风扇，唤醒后由同一服务重新验证硬件并恢复仍属于原连接的意图。用户选择“系统”会取消当前策略和待恢复意图。服务重启时先处理恢复日志；同一应用进程的自动重连不会重新提交旧策略。

风扇策略由特权服务独立采温、计算、写入和恢复。状态查询只读取服务已发布的快照，并计算这份快照的年龄。即使 SMC 工作线程阻塞，状态查询也不会排入其队列。短时间没有新状态时保留上次已确认的策略，新调速操作等待最新确认。真正连接断开或退出时，服务撤销意图并尝试确认系统自动。模式和目标转速写入后都要读回确认。实际 RPM 独立用于监控。合盖防休眠使用独立连接和心跳。

服务在内存中保留当前连接的期望策略。温度样本自然过期或暂时采样中断时，已重新确认全速的风扇可保持全速等待新读数，否则先恢复并确认系统自动，再由服务按 1、2、4、8、16、30 秒退避使用新样本重试，不需要 GUI 重发。连续三次无法确认控制反馈时尝试恢复系统自动，并取消自动重试。恢复尚未确认时禁止重新接管；真实写入失败、外部接管、热保护和原因不明的服务重启停止自动恢复。使用其他风扇工具前请先恢复自动并退出。

控制采样不读取 RPM。能力缓存和控制反馈、温度分别处理，静态发现耗时不消耗尚未开始的采温预算。模式、目标和温度保留实际读取起点，写入前后检查最新请求序号和连接状态。运行中一次写入已确认但样本过期时，若尚未全部全速，服务可补采一次完整数据，重新核对控制权并计算目标。不会直接重放旧的写入。已经进入内核的 SMC 调用无法强制中断，调用返回后才可检查取消及落实恢复，不能保证永久硬件阻塞时立即恢复。

已识别的风扇控制键或所选温度读数暂时不可用时，每次采样最多重开一次 SMC 连接。重读后仍遇到 SMC 温度读取中断，服务会尝试交还系统并等待新的完整读数。运行中读到非有限或超出有效范围的温度则停止调速。菜单栏和主窗口会提示等待恢复、热保护或控制中断。热保护、外部接管和真实写入失败不会触发自动抢回控制权。

### 调速与界面刷新频率

预设只在选择或恢复时提交。服务按约 1 秒的周期检查调速所需的温度和风扇反馈，目标不变时跳过写入。每轮耗时计入周期，慢读后至少间隔 0.2 秒再开始下一轮，不并发补跑。温度与转速读数仍仅在采样后 3 秒内有效，界面会独立标记过期，无需为此访问硬件。

| 正常运行时的场景 | App 向服务查询风扇状态 |
| --- | --- |
| 系统（日常使用） | 确认后停止定时查询 |
| 自定义调速，主窗口或菜单打开，或菜单栏复用调速温度 | 约每 2 秒一次 |
| 自定义调速，窗口与菜单都已关闭，菜单栏无需调速温度 | 约每 10 秒一次 |

打开窗口或菜单时立即刷新，已有查询在途时沿用该次结果。服务短暂无新状态时，App 会在约 0.25 秒后复查一次，等待确认期间约每秒查询一次。诊断日志记录状态中断和恢复。后台服务自行处理热保护、控制权变化和睡眠，无需等待界面轮询。

主窗口可见时，App 约每 2 秒更新一次监控数据，复用库返回的传感器目录及 SMC 类型信息。异常读数仍走库的 HID/SMC fallback。设置页不单独触发完整温度采样。主窗口不可见时，只监控菜单栏所需的数据。菜单温度能复用服务的新鲜读数时跳过重复采温，即将过期时按需补读。仅显示静态图标且未展开菜单、没有待恢复策略时，完成初次读取后停止监控采样。开启动画时，转速读数仍用于更新图标。

控制服务不执行完整温度监控：固定转速和全速仅检查风扇，温度调速只独立读取所选源，平均温度使用库已识别的该组测点，并对同一测点去重读取。所选温度源首次无效时，仅重开一次 SMC 连接、清除不可用键缓存，再复核风扇状态并补读完整来源，避免深睡或重新上电后的暂时故障被永久缓存；仍缺失或无效的平均值成员会停止调速，不使用旧温度或不完整平均值。写入及恢复只访问对应风扇，不等待温度采样。服务控制周期独立运行；设备信息、传感器及风扇目录和应用菜单与实时读数分开观察，设置页选择列表不会随采样重建；macOS 26 及更新系统中，风扇表头、名称和策略文字使用独立绘制，绕过已知的 SwiftUI 局部文字倒置问题；唤醒时只重建风扇区域的绘制缓存，不增加后台轮询；风扇和温度数值独立刷新，默认温度列表不随采样重新排序。菜单弹窗关闭后停止观察其数值。服务安装状态在启动、硬件能力变化、打开窗口或菜单、安装操作及连接中断时检查，不随状态轮询反复访问文件系统。菜单栏风扇动画持续使用后台风扇读数；故障恢复时也会获取必要的新读数。正常控制不会重复应用策略。菜单栏内容使用独立 Core Graphics／Core Text 上下文绘制为 Retina 位图，风扇图标按实时转速比例旋转。界面使用的服务签名检查结果也会缓存，连接和安装仍验证当前代码身份。

应用策略或切回“系统”的请求超时后，应用按命令序号核对服务记录的结果。迟到的旧命令不会覆盖更新的“系统”选择。写入失败、外部接管和热保护会停止自动恢复。健康的系统模式下，温度和 RPM 监控独立运行，打开窗口也无需持续轮询控制服务。

## 保持唤醒

在菜单栏选择关闭、保持唤醒或含合盖。普通保持唤醒使用 macOS 的空闲睡眠断言，显示器仍可休眠，合盖和手动睡眠仍由系统处理。它不需要控制服务，也不受服务断线或更新影响。含合盖模式首次开启时，如果服务未安装或需要更新，macOS 会请求管理员授权。无风扇设备也可使用两种模式。每次启动默认关闭，关闭窗口后继续运行，退出应用时释放当前模式。

含合盖模式使用系统的 `SleepDisabled` 设置阻止睡眠（包括合盖和手动睡眠），不改变显示休眠时间、锁屏或密码策略。合盖时只操作内建显示器与内建键盘的背光，开盖后恢复原亮度；外接屏不受此背光处理影响。电池供电且电量不高于 20%、电池状态无法确认、严重热压力或背光故障时结束会话，不会自动重新接管。通信意外中断后，在确认睡眠设置已恢复且原因允许重试时，重新检查电源和背光后尝试恢复；主动关闭、外部接管、安全故障和无法确认原故障原因的服务重启不会自动开启。独立于风扇采样发送心跳。

服务先写入受保护的恢复记录再修改系统设置，退出、断连或心跳超过 15 秒时尝试恢复；服务重新启动时也会补偿上次操作。恢复未确认时保留记录、显示未知状态并阻止更新或卸载。全局开关没有跨 App 的所有权标记，请避免与其他防休眠工具同时使用。初始已被外部禁止休眠时不会接管该状态。

内屏与键盘背光依赖运行时加载的私有接口。开启前先进行只读能力探测，失败则不修改电源设置。合盖后的背光处理使用短生命周期用户态子进程，开盖、父进程管道关闭或连续 4 秒未收到心跳时恢复亮度并退出，以释放键盘自动亮度控制权；不写自动亮度偏好。背光归零使屏幕物理变暗，不代表显示面板进入低功耗状态。系统升级或机型差异可能影响这些接口，实际合盖、物理灭灯和自动亮度恢复仍需在目标机器验证。

验证记录：本机背光接口探测和已授权的风扇、防休眠启停验证通过；会话与界面模型另使用模拟后端回归。长时间高负载下的所有阻塞情形尚未完成实机验证。

### 试用反馈与诊断

遇到开关无效、合盖后任务中断、灭灯或开盖恢复异常时，记下大约发生时间，然后在菜单中选择 **“导出诊断信息…”**，把导出的 `FanControl-diagnostics.txt` 发回即可。导出不会切换防休眠或风扇策略；控制服务不可达时，报告会保留 App 日志并说明服务日志获取失败。

日志包括 App 版本、系统版本、代码身份、XPC 协议与系统错误码、合盖和电源变化、租约超时、`pmset` 退出码／耗时／错误输出、背光私有符号／选择器检查、实际亮度读回、子进程退出原因和恢复结果。普通心跳不逐秒记录，活动状态每分钟保留一次检查点。日志重启后保留，各文件上限约 128 KiB，导出只附带最近部分；不自动上传。

App 与背光日志位于 `~/Library/Logs/FanControl/sleep.log`，服务日志位于 `/Library/Application Support/FanControl-helper/sleep.log`，通过已鉴权的控制服务读出。两者也写入 macOS 统一日志，子系统为 `com.itswenb.fancontrol.sleep`。仅记录背光归零及恢复写入的结果，不能由这些日志证明面板低功耗状态或自动亮度的物理行为，反馈时请同时描述实际观察。

## 从源码构建

工程使用 Swift 6，建议安装 Xcode 26 或更新版本。在项目根目录执行：

```sh
bash scripts/build-app.sh
open "build/Build/Products/Release/Fan Control.app"
```

脚本生成仅包含 arm64 的完整 Release 应用与控制服务，并执行签名校验。构建过程只生成产物。

生成带有 `Applications` 快捷入口的 DMG：

```sh
bash scripts/build-dmg.sh
```

产物为 `build/FanControl.dmg`。

默认使用 `/Applications/Xcode.app`，支持该路径为软连接；可通过 `DEVELOPER_DIR` 指定其他 Xcode。默认签名为 ad hoc，也可通过 `FANCONTROL_SIGN_IDENTITY` 指定自己的签名身份：

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer bash scripts/build-app.sh
FANCONTROL_SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" bash scripts/build-dmg.sh
```

Xcode 工程为 `macs-fan-control.xcodeproj`，共享 scheme 为 `macs-fan-control`。Swift Package 管理控制服务、硬件层和核心测试的依赖。

## 自动更新与发布

无需购买 Apple 开发者账号。应用使用本地 ad hoc 代码签名；Sparkle 使用独立的 Ed25519 密钥验证更新包和更新清单，公钥嵌入应用，私钥不随源码或安装包分发。这种签名不能代替 Apple 公证。通过菜单或设置中的“检查更新…”手动检查，也可在设置中启用或关闭定期检查。安装更新需要重启应用；控制服务的信任升级仍可能请求管理员授权，完成后按最后保存的策略恢复控制。

更新源为本仓库 GitHub Releases 的 `appcast.xml`，安装包和清单同时发布到相应版本。`.github/workflows/ci.yml` 在 main 分支和 Pull Request 上运行测试并构建 arm64 DMG；`.github/workflows/release.yml` 在推送 `vmajor.minor.patch` 标签时运行测试、构建签名更新并创建 Release。工作流使用 GitHub 托管的 `macos-26`，不会访问真实风扇。

维护者在仓库的 **Settings → Secrets and variables → Actions** 中添加 `SPARKLE_PRIVATE_KEY`，内容为本机 `.secrets/sparkle.key` 的 Base64 文本。可使用 GitHub CLI 直接读取文件配置，避免将密钥打印到终端：

```sh
gh secret set SPARKLE_PRIVATE_KEY --repo itswenb/fan-control < .secrets/sparkle.key
```

私钥应单独安全备份；`.secrets/` 已被 Git 忽略。每次发布必须使用与 `Configuration/Updates.xcconfig` 公钥匹配的同一私钥。没有 Developer ID 时，不应随意更换公钥，否则已安装版本将无法验证新更新。Fork 项目应使用自己的密钥和更新源，并同步修改发布脚本中的仓库地址；新项目可运行 `swift scripts/update-key.swift generate` 生成自己的密钥，工具拒绝覆盖现有私钥。

本地生成已签名的发布产物：

```sh
FANCONTROL_VERSION=0.4.0 bash scripts/build-release.sh
```

产物位于 `build/releases/`，包含 `FanControl-0.4.0.dmg` 和带签名的 `appcast.xml`。脚本检查版本、公私钥匹配、签名、篡改拒绝和下载地址。准备好 Actions Secret 后，推送对应版本标签即可触发发布：

```sh
git tag v0.4.0
git push origin main v0.4.0
```

首次发布更新功能后，使用旧版且尚未包含 Sparkle 的用户需要手动安装一次，之后可在应用内更新。

## 测试与贡献

使用与应用构建相同的 Xcode 工具链运行核心测试：

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --scratch-path .build
```

核心测试覆盖控制接口识别、转速编码、调速策略、转速范围、温度读数有效性、预设持久化、会话隔离、失联恢复、恢复日志异常，以及传感器名称和平均值。控制采样测试使用 SMC 替身验证固定策略不采集温度、仅采集选中测点、平均值完整性、目标不变时不重复写入，以及监控失效时仍可恢复；应用生命周期测试覆盖健康会话不重复应用策略。模拟硬件仅用于测试。

欢迎提交问题和 Pull Request。报告机型兼容性问题时，请附上机型标识、macOS 版本、应用版本和错误信息；不要上传管理员密码、签名私钥或个人数据。新增控制接口的支持应提供硬件读回及恢复验证结果。

## 本机数据

温度、风扇读数和调速策略在本机处理。用户设置和预设保存在本机，控制服务的信任记录与恢复日志由 root 管理。源码中没有集成分析上报。

检查更新时会通过 HTTPS 访问 GitHub 获取更新清单和安装包，不上传温度、风扇策略或本机诊断报告；Sparkle 的可选系统配置上报已关闭。

## 许可证与第三方声明

本项目采用 [MIT License](LICENSE)。第三方依赖及协议参考的版权声明如下；分发应用或修改源码时，请一并保留相应声明。

| 项目 | 用途 | 许可证 |
| --- | --- | --- |
| [DeviceHardware](https://github.com/Shakshi3104/DeviceHardware) | 设备型号与人类可读名称 | MIT |
| [SiliconScopeCore 4.4.0](https://github.com/kennss/SiliconScope) | 温度采样、分类与传感器名称 | MIT |
| [Stats](https://github.com/exelban/stats) | SiliconScope 上游传感器映射资料 | MIT |
| [beltex/SMCKit](https://github.com/beltex/SMCKit) | SMC 消息布局与键枚举协议参考 | MIT |
| [Sparkle 2.10.0](https://github.com/sparkle-project/Sparkle) | 应用内自动更新与发布签名工具 | MIT 及附带第三方许可 |

Sparkle 的完整版权和附带许可保存在 [LICENSES/Sparkle.txt](LICENSES/Sparkle.txt)，并随应用分发。说明文档仅保留本 README；LICENSE 与第三方许可属于法律文件。

Stats © Serhiy Mytrovtsiy。本项目通过 SiliconScopeCore 使用上游温度映射；SMC 消息编码、数值解码和风扇控制服务由本项目实现。

<details>
<summary>DeviceHardware 版权与许可证</summary>

```text
MIT License

Copyright (c) 2020 Shakshi3104

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

</details>

<details>
<summary>SiliconScope 版权与许可证</summary>

```text
MIT License

Copyright (c) 2026 Kennt Kim (Calida Lab)

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

</details>

<details>
<summary>SMCKit 参考实现版权与许可证</summary>

```text
The MIT License

Copyright (C) 2014-2017 beltex <https://beltex.github.io>

Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
```

</details>
