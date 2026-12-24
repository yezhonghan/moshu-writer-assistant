<p align="center">
  <img src="frontend/public/favicon.svg" width="84" height="84" alt="墨枢作家助手" />
</p>
<h1 align="center">墨枢作家助手</h1>
<p align="center">
  <strong>长篇网文 AI 工业化创作台，统一覆盖 Web、Windows 桌面端与 Android 端。</strong>
</p>
<p align="center">
  <img src="https://img.shields.io/badge/Python-3.13-3776ab" alt="Python 3.13" />
  <img src="https://img.shields.io/badge/React-19-006d5c" alt="React 19" />
  <img src="https://img.shields.io/badge/Dart-%5E3.9.2-6556cf" alt="Dart ^3.9.2" />
</p>
<p align="center">
  <a href="#快速启动">快速启动</a> · <a href="#核心能力">核心能力</a> · <a href="#构建与测试">构建与测试</a> · <a href="#仓库目录">仓库目录</a>
</p>

`moshu-writer-assistant` 面向长篇网文创作场景，采用「素纸浅色 / 墨夜深色」双主题设计，提供从立项设定、榜单拆书、RAG/GraphRAG 记忆管理到流式写作与闭环审计的完整工作流。日常创作与界面操作详见 [使用教程.md](使用教程.md)。

## 快速启动

以下命令均在项目根目录 **Windows PowerShell** 中执行。三端可按需独立准备环境、启动或打包。

- **Web 网页端** · Python 3.13、Node.js（含 npm），前后端热更新开发或静态构建托管。
- **Windows 桌面端** · Python 3.13（已含 `pywebview`、`pyinstaller`）、Node.js（含 npm）；如需生成单文件 GUI 安装向导，另需系统自带 `.NET Framework 4.x` `csc.exe`（由 `build_all.ps1` 自动探测）。
- **Android 端** · Flutter SDK（Dart `^3.9.2`）、Android SDK + JDK 11+、Node.js（含 npm，用于编译平板大屏 `>= 840dp` 离线加载的前端包）。

> **Windows 下首次解析 Flutter 插件**需开启**开发者模式**（`Win + R` 运行 `start ms-settings:developers`）或使用**管理员终端**。

### Web 网页端

初始化并启动开发模式（前端 `http://localhost:5173`，后端 `http://127.0.0.1:8000`，Swagger 文档 `http://127.0.0.1:8000/docs`）：

```powershell
python -m venv backend\.venv
.\backend\.venv\Scripts\python.exe -m pip install -r backend\requirements.txt
cd frontend
npm install
cd ..
.\start.ps1
```

静态打包产物位于 `frontend\dist\`（后端 FastAPI 启动后自动托管）：

```powershell
.\build_all.ps1 -Web
```

### Windows 桌面端

初始化依赖并编译前端后，可双击或执行 `.\启动桌面端.bat` 直启 PyWebView 独立窗口：

```powershell
python -m venv backend\.venv
.\backend\.venv\Scripts\python.exe -m pip install -r backend\requirements.txt
cd frontend
npm install
npm run build
cd ..
.\启动桌面端.bat
```

打包分发产物：免安装便携版位于 `backend\dist\墨枢作家助手\墨枢作家助手.exe`，单文件 GUI 安装程序位于 `backend\dist\墨枢作家助手_安装程序.exe`。

```powershell
.\build_all.ps1 -Desktop
```

### Android 端（手机原生 / 平板大屏离线版）

`< 840dp` 手机为 Flutter 原生界面（本地 SQLite）；`>= 840dp` 平板自动通过内置 `LocalDesktopBridgeServer` 离线加载桌面同款界面。

```powershell
cd frontend
npm install
cd ..\mobile_app
flutter pub get
flutter run
```

打包 Release APK（自动编译并同步 `frontend\dist\` 到 `mobile_app\assets\web_dist\`），产物位于 `mobile_app\build\app\outputs\flutter-apk\app-release.apk`：

```powershell
.\build_all.ps1 -Android
```

## 核心能力

| 模块 | 核心功能 | 关键实现位置 |
| :--- | :--- | :--- |
| **写作台** | 6 种生成模式（导演分拍精写/按章纲扩写/接续/仿写/先出节拍骨架/局部改写）、斜杠节拍、对话剧场、多版抽卡对比、去 AI 味黑名单 + 毒点红线体检、完成闭环审计 | `frontend/src/components/WriterWorkbench.tsx`、`backend/app/services/moshu_service.py`、`agent_pipeline.py` |
| **项目资产库** | 5 步向导 / 快速立项 / 灵感抽卡、世界观（四根柱子 + 百格战力刻度 + 10 问排雷）、九项人物卡与关系网、7 类场景文风指纹、天地双线总纲、GraphRAG 章节时间线防吃书、数值账本、MD/TXT/EPUB 导出 | `frontend/src/components/ProjectAssetsView.tsx`、`backend/app/services/graph_service.py`、`memory_service.py`、`export_service.py` |
| **拆书与风向** | 参考小说 `.txt`/`.md`/`.epub` 切片、jieba + FTS5 + 向量混合检索、MMR 去重与公式抽象；起点（含 WOFF 解码）/ 番茄网页 & APP 14 榜 / 书荒广场解析、一键拆书/续拆、竞品监控与主编晨报、多本融合立项 | `frontend/src/components/DiscoveryHubView.tsx`、`TrendsView.tsx`、`RagLibraryView.tsx`、`backend/app/services/rank_crawler_service.py`、`trend_deconstruct_service.py`、`book_drought_service.py`、`market_intel_service.py` |
| **模型与同步** | T1/T2/T3 三档模型路由 + E1 向量模式、LLM 用量观测、S3/自定义对象存储双向同步、可选远程 PostgreSQL 建表同步（`init_pg.sql`）、本地整库 `.gz` 备份、慢请求与解析异常日志采集/脱敏导出 | `frontend/src/components/SettingsView.tsx`、`SystemLogsPanel.tsx`、`backend/app/services/cloud_sync_service.py`、`pg_sync_service.py`、`system_log_service.py` |
| **多端与打包** | FastAPI + PyWebView Windows 桌面版、C# `.NET` 单文件 GUI 安装向导、Flutter Android 手机原生界面 + 平板大屏 `LocalDesktopBridgeServer` 离线桥接 | `backend/desktop_app.py`、`installer/MoshuInstaller.cs`、`mobile_app/lib/services/local_desktop_bridge_server.dart`、`build_all.ps1` |

[完整使用教程](使用教程.md) · [数据排除规则](.gitignore)

## 构建与测试

通过根目录 `build_all.ps1` 统一执行测试门禁、三端打包、归档与缓存清理：

```powershell
# 全端离线测试门禁（后端 69 项 unittest + eval_benchmark.py + 前端 tsc + 移动端 flutter analyze & test）
# 后端单测自动通过 MOSHU_DATA_DIR 隔离至临时目录，不写入工作区 backend/data/
.\build_all.ps1 -Test

# 全量打包三端（Web + Windows 桌面端 + Android Release APK）
.\build_all.ps1

# 归档产物至 releases\<时间戳>\（可与 -Web / -Desktop / -Android 组合）
.\build_all.ps1 -Archive

# 清理构建缓存后重编
.\build_all.ps1 -Clean
```

## 仓库目录

```text
moshu-writer-assistant/
├── backend/                     # FastAPI 后端与 Windows 桌面应用入口
│   ├── app/
│   │   ├── routers/             # HTTP & SSE 路由（projects, rag, settings, tasks, trends, writer）
│   │   ├── services/            # AI 工作流、RAG/GraphRAG、起点/番茄解析、云同步、诊断日志
│   │   ├── config.py            # 路径与环境变量配置（支持 MOSHU_DATA_DIR 隔离运行数据目录）
│   │   ├── database.py          # SQLite (WAL + FTS5) 初始化与会话管理
│   │   └── main.py              # FastAPI 入口、慢请求监控与静态前端托管
│   ├── scripts/                 # 线上接口字段探针（probe_live_apis.py）
│   ├── tests/                   # 离线单元测试与演化基准（_test_helpers.py 隔离临时数据目录）
│   ├── desktop_app.py           # PyWebView + Uvicorn Windows 桌面窗口宿主
│   ├── requirements.txt         # 后端运行与桌面打包完整依赖清单
│   └── 墨枢作家助手.spec         # PyInstaller 打包配置
├── frontend/                    # React 19 + TypeScript + Vite 6 + Tailwind CSS 4 Web 前端
│   ├── public/favicon.svg       # 应用图标
│   └── src/
│       ├── components/          # 四大主视图与模态工坊组件
│       └── utils/               # 字符级 Diff、报告解析、下载与 Toast
├── mobile_app/                  # Flutter 多端工程（Android 手机原生 + 平板大屏离线 WebView）
│   ├── assets/web_dist/         # 同步的前端构建包（供平板 >=840dp 离线加载）
│   ├── lib/
│   │   ├── models/              # 本地数据模型
│   │   ├── services/            # SQLite 持久化、本地桌面桥接、榜单/书荒服务、离线创作引擎
│   │   └── ui/                  # 自适应导航、WebView 宿主与手机原生页
│   └── test/                    # Flutter 组件与引擎测试（widget_test.dart）
├── installer/MoshuInstaller.cs  # Windows GUI 安装器源码（通过 csc.exe 编译）
├── build_all.ps1                # Web / Desktop / Android 一键构建、测试门禁与归档脚本
├── init_pg.sql                  # 可选远程 PostgreSQL 表结构初始化 SQL
├── start.ps1                    # 本地 Web 前后端开发一键启动脚本
├── 启动桌面端.bat                # Windows 桌面端直接启动脚本
└── 使用教程.md                  # 完整功能与日常创作工作流指南
```

## 数据安全与隐私边界

个人创作数据库（`*.db` / `*.sqlite*` / `backend/data/`）、环境变量与密钥（`.env*`、`credentials*.json`、`*.pem`、`*.key`）、依赖缓存（`.venv/`、`node_modules/`、`.dart_tool/`）及构建输出（`dist/`、`build/`、`releases/`、`installer/*.exe`）均已在 [.gitignore](.gitignore) 中排除。
