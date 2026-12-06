# 字幕工厂发布约束

## 唯一发布界面

- 原生 macOS 发布版通过 `macos/scripts/package-native-app.sh` 构建（Release `-c release` 优化模式），唯一入口为 `macos/Sources/SubtitleFactoryMac/SubtitleFactoryMacApp.swift → MainSplitView.swift`；内置独立进程组 Python Sidecar（`Contents/Resources/backend-runtime/subtitle-backend`）。
- Web / Tauri 前端发布链仅允许使用 `frontend/src/main.tsx → frontend/src/App.tsx`（`codex/web-media-v1` 项目库首页 + 按需项目工作区），禁止恢复三栏旧界面（“当前 UI 误交付”）。
- 发布界面必须同时包含 `subtitle-factory-ui:professional-v2` 和 `subtitle-factory-ui:library-workspace-v2` 两个标记；仅有 professional 标记不足以证明使用了正确 UI。
- 禁止恢复或打包 v0.1 旧入口、旧 `AISettingsDialog` 界面或任何预构建的旧前端。旧 UI 文件可以保留作为历史参考，但不得进入模块依赖图或最终 bundle。

## 原生界面与动效基线

- **视觉与交互克制**：项目库首页保留独立项目库 + 播放列表合集，不堆砌顶部统计概览块或引擎状态胶囊；「添加链接」采用页内展开卡片；检查器采用四圆角独立悬浮卡片；工具栏与检查器内 `Picker` 保持 `.fixedSize()` 靠右对齐，设置窗口使用独立原生窗口与静态缓存品牌图标（禁止切换侧栏时闪烁）。
- **剧场模式与跨页流动**：剧场模式必须隐藏工具栏并铺满整个 App 窗口（不进入系统空间全屏）；在 `编辑 · 样式 · 导出 · 剧场 · 全屏` 切换及主页打开/关闭视频时，必须保持单一持久化播放器容器的连续滑行缩放。
- **零黑边动效硬约束**：`AVPlayerLayer` 必须锁定规范基准 `bounds` 并用 `position + CATransform3DMakeScale` 缩放，禁用子图层隐式动画，配合硬件圆角裁剪与临界阻尼弹簧，严禁在过渡完成前将外层容器底色切纯黑；涉及布局或动画的改动交付前须截取并检查稳态及过渡中间帧截图（70–160ms）。

## 性能与响应式隔离

- 严禁将 20Hz 播放进度（`currentTime` / `duration`）或悬停/滚动几何状态写入页面级 `@Published` 或 `PreferenceKey`；计时状态隔离在专用轻量模型内，几何追踪使用非响应式引用 + `.onGeometryChange`，当前台词定位保持 `O(log N)` 且滚动缩略图通过 `ImageIO` 后台降采样解码。

## 构建与清理

- 每次构建完成后必须清理以下可重建产物：`frontend/dist`、`frontend/src-tauri/target`、`frontend/src-tauri/backend-runtime`、`backend/build`、`backend/dist`，以及测试产生的 `.pytest_cache` 和 `__pycache__`。
- 清理只能针对上面明确列出的产物，不得删除项目数据、用户模型、媒体、`backend/.venv`、`frontend/node_modules`、`vendor/ffmpeg` 或根目录最终交付的 App、DMG 与校验文件。
- 替换根目录 `字幕工厂.app` 前，必须先把旧版完整移入 `release-archive/<YYYYMMDD-HHMMSS>/字幕工厂.app`；打包签名顶层 `.app` 时不得使用 `--deep` 破坏 `backend-runtime` 的相对软链与子签名；发布脚本必须在源码、构建产物与最终可执行文件中核验两个发布标记并拦截 `AISettingsDialog`。
- 在大小写不敏感文件系统（macOS APFS）提交代码前，必须核对 `git status -u`，确保新增的 `Models/` Swift 目录未被 `.gitignore` 的 `models/` 规则误忽略。
