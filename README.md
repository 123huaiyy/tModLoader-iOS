# tModLoader-iOS (TMLMono)

将《泰拉瑞亚 Terraria》+ **tModLoader (v2026.10.3.1 / 1.4.4.9)** 原生移植到 iOS `arm64`（iOS 16+ / LiveContainer / 全能签直装），**无需模拟器、无需越狱，免 JIT 也可加载运行 PC `.tmod` C# Mod（支持 `MonoMod.RuntimeDetour` `On.*`/`IL.*` 与 `0Harmony`）**，并内置 **SwiftUI Steam 创意工坊（AppID `1281930` & `105600`）** 与 **触控手柄悬浮层**。

> 本仓库仅包含开源宿主桥接、MonoMod/Harmony 免 JIT 适配、Cecil 自动兼容改写器、触控 HUD 与 SwiftUI 工坊源码，不包含任何版权游戏文件或资源（打包时通过 `scripts/package_local_ipa.ps1` 注入本机 `Content/` 与 `tModLoader` 程序集）。

## 核心架构

1. **免 JIT / 双模 Mono 9.0.22 运行时（复用 `StS2Mono` / `SVMono`）**
   - `TMLMono.GameFixes.InterpDetourFactory` 实现 `MonoMod.Core.IDetourFactory`（`ICoreDetourWithClone`）并接入 `mono_interp_redirect_method`，同时支持 `MonoMod.RuntimeDetour 25.3.2`（`Hook` / `ILHook` / `On.*` / `IL.*`）与 `0Harmony 2.4.2`。
   - `bridge.m` 保留双模 ARM64 JIT 探测（兼容 StikDebug / LiveContainer TXM），未开启 JIT 时无缝运行于 Mono 解释器 + `System.Private.CoreLib` AOT。
2. **原生 FNA + FNA3D (OpenGL ES 3.0 / MojoShader) + FAudio + SDL2 渲染音频栈**
   - 静态编译 iOS `arm64` 版 `SDL2`、`FNA3D`（含 MojoShader 自动将 XNA DX9 `.xnb` 着色器转译为 GLSL ES）、`FAudio`（XACT `.xgs`/`.xsb`/`.xwb` 与 `.ogg`/`.mp3`）与 `theorafile`。
3. **Device-Side Mod AutoCompat + 崩溃哨兵 (`TMLMono.GameFixes`)**
   - `ModCompatRewriter` 在加载 `.tmod` 内嵌 DLL 前用 `Mono.Cecil` 自动改写桌面 P/Invoke、统一 `0Harmony` 版本、修复 APFS 大小写路径，并缓存至 `Documents/mods/.tmlcompat_cache/` 以激活 Mono 解释器动态编译标志与 C 层签名漂移适配。
   - `ModCrashSentinel` 在每个模组加载前写入落盘哨兵，若发生闪退则下次启动自动将该模组隔离并从 `enabled.json` 禁用，避免死循环闪退。
4. **SwiftUI 触控 HUD + Steam 创意工坊 (`SwiftSteam` AppID `1281930`)**
   - 右侧悬浮齿轮唤醒原生 SwiftUI 面板：Steam 登录与正版许可校验、创意工坊浏览/搜索/ID 直达/前置依赖安装、本地 `.tmod` 开关管理、崩溃隔离查看、`LCModHub` 联动，以及可拖拽触控按键布局编辑器。
