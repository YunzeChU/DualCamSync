# DualCamSync

iOS 原生双摄像头同时录制 App（SwiftUI + `AVCaptureMultiCamSession` + iOS 26 Liquid Glass 液态玻璃）。

> 最低部署版本 **iOS 26**，使用 **Xcode 26** 编译；玻璃控件使用原生 `.glassEffect()` 液态玻璃材质（禁止模拟磨砂）。

[![iOS](https://img.shields.io/badge/iOS-26.0-black)]()
[![Swift](https://img.shields.io/badge/Swift-5.0-orange)]()
[![CI](https://github.com/YunzeChU/DualCamSync/actions/workflows/build-ipa.yml/badge.svg)](https://github.com/YunzeChU/DualCamSync/actions)
[![AI](https://img.shields.io/badge/AI-Developed-6a5acd)]()
[![License](https://img.shields.io/badge/License-MIT-green)](LICENSE)

---

## 下载与安装

1. 在浏览器登录 GitHub，打开 [main 分支成功构建列表](https://github.com/YunzeChU/DualCamSync/actions/workflows/build-ipa.yml?query=branch%3Amain+is%3Asuccess)。
2. 点击最上方带绿色对勾的构建标题，进入 **Summary**。向下滚动到 **Artifacts**，点击 **DualCamSync-unsigned-ipa** 下载 ZIP。若进入了单个任务的日志页，点击左侧 **Summary** 返回。
3. 解压后取出 `DualCamSync.ipa`，按[签名安装步骤](#签名安装)安装。只需安装一份。压缩包内的 `build-provenance.json` 记录了提交、运行编号和构建号。

找不到下载入口时，先确认浏览器已登录有仓库读取权限的账号，再检查构建是否成功且附件仍在保留期内。附件过期后，有写入权限的维护者可在 [Build IPA (unsigned)](https://github.com/YunzeChU/DualCamSync/actions/workflows/build-ipa.yml) 选择 **Run workflow**，在 `main` 重新构建。

## 画中画操作

轻点小窗交换主副画面，单指拖动调整位置，双指捏合改变大小。小窗始终限制在视频画布内。应用会记住主副顺序、位置和尺寸，点击 **功能 → 恢复默认画中画** 可复位。

**合成单条** 会把录制中的调整写入同一条视频，无需停录。**双独立文件** 只改变预览，两条原片保持各自镜头的画面。启动和收尾期间暂时锁定构图。

---

## 功能一览

| 功能 | 说明 |
|---|---|
| 双镜头组合 | 运行时探测广角、超广角、长焦、前置等组合，不支持的选项自动置灰 |
| 双路实时预览 | 分屏采用竖屏上下、横屏左右布局。画中画支持交换、拖动、缩放和构图记忆 |
| 每路独立控制 | 对焦锁定、曝光锁定、曝光补偿滑块（A/B 两路独立，互不影响） |
| 分辨率/帧率 | 4K30 / 1080P60 / 1080P30，全局统一，不支持档位自动置灰并自动降级（4K60 档已移除：多摄双路 4K60 超出带宽限制） |
| 10-bit HDR / HEVC | 依据当前镜头组合、档位和多摄能力选择 HLG 10-bit 格式；合成模式使用 P010 + HEVC Main10，双文件模式使用公开 HEVC。任一路不具备可用条件时，界面会明确置灰或回退 SDR |
| 视频防抖 | A/B 两路分别开启/关闭 |
| 空间音频 | 双文件模式原生支持（First Order Ambisonics + 立体声兼容轨），自动能力探测 |
| 麦克风电平 | 预览和录制时显示输入名称与实时电平，区分未授权、无输入、中断及暂时无法读取等状态 |
| 录制模式 A | 两路实时合成为**单条 MP4**，使用 HEVC 和 AAC。画中画的主副顺序、位置和大小随操作更新 |
| 录制模式 B | 输出**两条独立 MP4**，同一会话启动并共享采集时钟 |
| 剩余时间 | 根据档位、编码和可用空间估算。双文件按两路总写入量计算 |
| 自动保存和恢复 | 录制结束自动写入系统相册，仅请求写入权限。未保存的本地文件可在「待保存视频」中重试或导出 |
| 拍摄地点 | 开关打开时把拍摄地点写入视频元数据（仅保存在本地相册，不上传；未授权定位则不写入） |
| 方向系统 | 预览跟随界面方向，按相机分别获取旋转角度。录制和收尾保留开录方向 |
| 拍摄提醒 | 开录前检查空间。录制期间遇到低空间、高温或内存压力时提示风险，不主动中断本段 |

---

## 目录结构

```
DualCamSync/
├── project.yml                        # XcodeGen 工程定义（唯一事实来源）
├── .github/workflows/build-ipa.yml    # GitHub Actions：云端 Xcode 26 编译出 IPA
├── scripts/make_icon.py               # App 图标生成脚本（纯 Python，可重跑）
└── DualCamSync/
    ├── App/                           # 应用入口
    ├── Models/                        # CameraOption / 分辨率档位 / 错误枚举
    ├── Camera/                        # 核心相机层
    │   ├── CameraManager.swift        #   双摄会话管理器（配置/预览/对焦曝光/容错）
    │   ├── CameraPairProbe.swift      #   双摄组合与规格能力探测（置灰依据）
    │   ├── ModeBRecorder.swift        #   模式B：双文件（MovieFileOutput）
    │   ├── ModeARecorder.swift        #   模式A：合成单条（AVAssetWriter）
    │   └── VideoCompositor.swift      #   CI 实时合成器（分屏/PiP）
    ├── Views/                         # SwiftUI 界面
    │   ├── CameraView.swift           #   主界面 + 横竖屏自适应布局
    │   ├── ControlBar.swift           #   快门/功能键/设置键（玻璃按钮）
    │   ├── FunctionPanel.swift        #   功能面板（镜头/布局/模式/分辨率）
    │   ├── SettingsPanel.swift        #   设置面板
    │   ├── Glass.swift                #   .glassEffect() 统一修饰器
    │   ├── OrientationLockView.swift  #   录制中锁界面方向
    │   └── PreviewLayerView.swift     #   预览层包装（纯显示，不拦截触摸）
    ├── Support/                       # 系统监控 / 相册保存 / 方向锁
    └── Resources/Info.plist           # 权限描述文本等
```

---

## 构建（本地）

需要 macOS + Xcode 26（含 iOS 26 SDK）+ XcodeGen：

```bash
brew install xcodegen      # 首次
xcodegen generate          # 生成 DualCamSync.xcodeproj
open DualCamSync.xcodeproj
```

> 工程默认**不做代码签名**（个人真机测试走爱思助手签名，见下）。
> 若你想在 Xcode 里用自己的免费/付费团队直接跑真机：
> 在 Signing & Capabilities 勾选自动签名即可（本工程不需要任何 entitlement）。

---

## 云端编译出 IPA（GitHub Actions）

1. 把本目录推到 GitHub 仓库的 `main` 分支（或手动触发 Actions）。
2. Actions 使用官方 `macos-26` runner（预装 Xcode 26），执行：
   `xcodegen generate` → `xcodebuild ... CODE_SIGNING_ALLOWED=NO build` → 打包 `DualCamSync.ipa`。
3. 在 Actions 运行页的 Artifacts 里下载 `DualCamSync-unsigned-ipa`。

### 签名安装

1. 下载 IPA 到电脑，打开爱思助手并连接 iPhone（需 iOS 26 及以上）。
2. 进入「应用游戏 → 导入安装」选择该 IPA。
3. 按提示登录 Apple ID，自动完成免费签名与安装。
4. 首次打开如提示未受信任的开发者，前往「设置 → 通用 → VPN 与设备管理」信任对应开发者。

签名过期需要重新签名。卸载或更换签名之前，先将「待保存视频」里的素材导出到应用之外，避免本地副本丢失。

---

## 关键实现说明

### 双摄会话
- 使用 `AVCaptureMultiCamSession`，两路 `AVCaptureDeviceInput` 在会话内逐设备配置 `activeFormat`（档位全局统一，两路同规格）。
- 预览层用 `AVCaptureVideoPreviewLayer(sessionWithNoConnection:)` + **手动** `addConnection`（多摄会话禁止自动建连）。
- 镜头组合是否支持由 `CameraPairProbe` 用独立会话做 `canAddInput` 探测并缓存，选摄面板据此置灰。

### 时间戳对齐（模式B）
- 两个 `AVCaptureMovieFileOutput` 由同一会话协调启动并共享会话时钟。文件级逐帧对齐和长时间漂移没有做全条件量化验证。

### 音画同步（模式A）
- 两路视频按采集时间戳配对，保留音频样本的原始时间戳。以 A 路帧的时间戳选择当时的构图，交换只调整合成顺序，不切换相机输入或重启写入器。
- 预览和合成共用相对视频画布的中心点、宽度和圆角比例。停止时检查实际写入的音视频是否覆盖结束时刻，未完整写入时提示并尽量保留可用部分。

### 10-bit HDR 与 HEVC
- HDR 格式选择优先采用适合 HEVC 的 10-bit 4:2:0 HLG 格式（例如 `x420`），而不是会把 Movie File Output 限制到 ProRes 的 4:2:2 路径。
- 合成模式先完成两台相机的 HDR/HLG 格式配置，再请求两路 P010 输出；写入端使用 HEVC Main10 与 BT.2020/HLG 色彩属性。
- 双文件模式在会话完成 HDR 配置后，逐路确认 HEVC 可用并读取实际生效的输出设置；无法同时满足两路 HEVC 时不静默交付 ProRes 文件。
- 已在后置广角 + 后置超广角的真机组合上确认：两路当前格式为 HLG `x420`，模式 A 的 P010 首帧通过，模式 B 两路实际编码为 `hvc1`。

以上为历史真机记录。判断原片是否包含 Dolby Vision 动态元数据，需要检查对应文件的配置记录和元数据。

### 空间音频 / 立体声
- 双文件模式：`audioInput.multichannelAudioMode = .firstOrderAmbisonics`（需 `isMultichannelAudioModeSupported` 探测），MovieFileOutput 自动写出「空间音频轨 + 立体声兼容轨」。
- 合成模式以实际采集声道数创建 AAC 输入，优先使用立体声。
- 电平表读取已有麦克风的音频通道。双文件模式只在采集预算、编码和声道配置允许时增加电平采样输出。电平反映数字输入强度，不能用作校准声级计。

### 存储与素材恢复
- 开录前检查实际录制目录的空间，空间不足或无法确认时提示并阻止开录。剩余时间是估算值，录制时会随可用空间更新。
- 录制中遇到低空间或温度过高时仅提示。应用短暂失焦不主动停录，系统实际中断采集、空间耗尽或写入失败仍可能结束录制。看到空间告警后应尽快手动停录，给文件收尾留出空间。
- 录制文件先写入应用本地恢复目录。相册权限不足、导入失败或空间不足时，点击「待保存视频」可重试、导出或删除本地文件。应用再次启动时会检查上次遗留的文件。中断的文件可能不完整或无法播放。

### 液态玻璃
- 玻璃控件经 `Views/Glass.swift` 的 `.glassEffect(.regular)` + 大圆角实现，底层双摄画面实时透过玻璃动态模糊折射；菜单弹出/收起使用 `.spring` 弹簧动画。
- **面板不套玻璃底**：真机验证 `glassEffect` 背景在面板容器上渲染为胶囊形、`clipShape` 无法裁成圆角矩形，因此 `glassPanel` 不添加背景、也不用任何替代材质，面板内容直接浮在预览画面上。
- 玻璃键命中修复：`glassEffect` 的 UIKit 命中层（UIGlassEffectView）在 body 重算后可能不同步，导致按钮收不到触摸；`GlassIconButton` 采用**玻璃装饰与命中载体分离**（玻璃圆纯装饰 `.allowsHitTesting(false)`，普通 Button 承担命中）。

### UI 刷新通道（iOS 26.6.1 真机实测）
- 普通 `@State` 变化在初始态不触发子树重算（面板打不开、小窗拖不动，第一次点录制键才"一次性补上"）；`@State` 包装的 `@Observable` 属性变化可靠触发刷新。
- 面板开关由 `CameraUIState` 管理。小窗构图由 `CameraManager` 统一管理，预览和合成使用同一份状态。

### 方向系统
- 为两路相机分别建立 `AVCaptureDevice.RotationCoordinator`，根据预览层与实际设备获取方向。系统角度尚未就绪时使用备用映射。
- 开录至文件收尾期间锁定方向，之后重新同步预览。调整画中画不改变物理镜头或录制方向。

### 镜头枚举
- 前置镜头（iPhone 17 系列以多个虚拟设备暴露：TrueDepth / WideAngle）在 UI 上**只保留一个"前置"选项**，后置按"位置+镜头类型"去重。

---

## 历史验收与当前边界

历史基线 `49f0ac5` 的 [CI 运行记录](https://github.com/YunzeChU/DualCamSync/actions/runs/43023968187) 包含 41 项 XCTest、设备 Release 构建和 IPA 打包。该阶段真机确认了后置广角与超广角的 HDR / HEVC 成片、双文件保存和连续录制时计时归零，设置页已移除开发诊断文字。详见 [CLOSEOUT.md](CLOSEOUT.md) 与 [VERIFICATION.md](VERIFICATION.md)。

上文描述当前代码的功能。历史验收不涵盖录制中实时构图、跨机型方向调整、麦克风电平、存储提醒及异常恢复等新增行为。

| 项 | 说明 |
|---|---|
| 合成模式尾部 | 历史秒表测试出现约 1 秒差异。当前收尾逻辑有调整，尚无覆盖所有录制规格的逐帧实测结果 |
| 前置方向 | [iPhone 16 Pro 前置方向反馈](https://github.com/YunzeChU/DualCamSync/issues/1) 所涉及的前后同录组合尚未完成新版真机复验 |
| HDR 验收范围 | 仅覆盖历史实测组合。Main10/HLG 或 `hvc1` 本身不能单独证明 Dolby Vision 动态元数据 |
| 空间音频 | 仅双文件模式（MovieFileOutput 原生支持）；合成模式固定立体声 |
| 安装包 | Actions 输出未签名 IPA，须先签名才能安装 |
