# 墨枢作家助手（moshu-writer-assistant）

长篇网文 AI 工业化创作台，统一覆盖 **Web 网页端**、**Windows 桌面端（PyWebView + 安装向导）** 与 **Android 端（手机原生 + 平板大屏离线桌面桥接）**，采用「素纸浅色 / 墨夜深色」双主题设计。

> 详细操作指南见：[使用教程.md](使用教程.md)

---

## 核心能力全景

| 模块 | 核心功能 | 关键实现位置 |
| :--- | :--- | :--- |
| **写作台** | 6 种生成模式（导演分拍精写/按章纲扩写/接续/仿写/先出节拍骨架/局部改写）、斜杠节拍、对话剧场、多版抽卡对比、去 AI 味黑名单 + 毒点红线体检、完成闭环审计 | `frontend/src/components/WriterWorkbench.tsx`、`backend/app/services/moshu_service.py`、`agent_pipeline.py` |
| **项目资产库** | 5 步向导 / 快速立项 / 灵感抽卡、世界观（四根柱子 + 百格战力刻度 + 10 问排雷）、九项人物卡与关系网、7 类场景文风指纹、天地双线总纲、GraphRAG 章节时间线防吃书、数值账本、MD/TXT/EPUB 导出 | `frontend/src/components/ProjectAssetsView.tsx`、`backend/app/services/graph_service.py`、`memory_service.py`、`export_service.py` |
| **拆书与风向** | 参考小说 `.txt`/`.md`/`.epub` 切片、jieba + FTS5 + 向量混合检索、MMR 去重与公式抽象；起点（含 WOFF 解码）/ 番茄网页 & APP 14 榜 / 书荒广场解析、一键拆书/续拆、竞品监控与主编晨报、多本融合立项 | `frontend/src/components/DiscoveryHubView.tsx`、`TrendsView.tsx`、`RagLibraryView.tsx`、`backend/app/services/rank_crawler_service.py`、`trend_deconstruct_service.py`、`book_drought_service.py`、`market_intel_service.py` |
| **模型与同步** | T1/T2/T3 三档模型路由 + E1 向量模式、LLM 用量观测、S3/自定义对象存储双向同步、可选远程 PostgreSQL 建表同步（`init_pg.sql`）、本地整库 `.gz` 备份、慢请求与解析异常日志采集/脱敏导出 | `frontend/src/components/SettingsView.tsx`、`SystemLogsPanel.tsx`、`backend/app/services/cloud_sync_service.py`、`pg_sync_service.py`、`system_log_service.py` |
| **多端与打包** | FastAPI + PyWebView Windows 桌面版、C# `.NET` 单文件 GUI 安装向导、Flutter Android 手机原生界面 + 平板大屏 `LocalDesktopBridgeServer` 离线桥接 | `backend/desktop_app.py`、`installer/MoshuInstaller.cs`、`mobile_app/lib/services/local_desktop_bridge_server.dart`、`build_all.ps1` |

---

## 系统架构与仓库目录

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

---

## 环境准备与快速运行

### 1. 基础环境
- **Python**：3.13（创建 `backend\.venv`）
- **Node.js / npm**：用于构建 React 前端
- **Flutter SDK + Android SDK**（可选，仅移动端测试及 APK 构建需要）
- **Windows GUI 安装器编译**（可选）：系统自带 `.NET Framework 4.x` `csc.exe`（由 `build_all.ps1` 自动探测）

### 2. 初始化依赖

```powershell
# 1. 创建后端虚拟环境并安装核心 + 桌面运行时与打包依赖
python -m venv backend\.venv
.\backend\.venv\Scripts\python.exe -m pip install -r backend\requirements.txt

# 2. 安装前端依赖
cd frontend
npm install
cd ..
```

### 3. 启动应用

- **Web 开发模式**（后端 `http://127.0.0.1:8000` + 前端热更新 `http://localhost:5173`）：
  ```powershell
  .\start.ps1
  ```
- **Windows 桌面端开发启动**（先确保已有 `frontend\dist`）：
  ```powershell
  cd frontend && npm run build && cd ..
  .\启动桌面端.bat
  ```

---

## 质量门禁与多端打包（`build_all.ps1`）

### 运行全端测试门禁

```powershell
.\build_all.ps1 -Test
```

依次执行 4 项离线校验（后端单测通过 `MOSHU_DATA_DIR` 隔离至临时目录，不写入工作区 `backend/data/`）：
1. `[Test 1/4]` 后端 `unittest` 离线单测（`backend/tests/`，69 项）
2. `[Test 2/4]` 演化质量基准评测（`backend/tests/eval_benchmark.py`）
3. `[Test 3/4]` 前端 TypeScript 类型检查（`npx tsc -b --noEmit`）
4. `[Test 4/4]` 移动端 `flutter analyze` 与 `flutter test --no-pub`（12 项）

### 构建打包产物

```powershell
# 全量打包 Web + Windows 桌面端（目录版 + GUI 安装向导）+ Android Release APK
.\build_all.ps1

# 按需单端打包 / 归档产物至 releases/<timestamp>/
.\build_all.ps1 -Web
.\build_all.ps1 -Desktop
.\build_all.ps1 -Android
.\build_all.ps1 -Archive
```

输出位置：
- **Web 静态包**：`frontend\dist\`
- **Windows 桌面端**：`backend\dist\墨枢作家助手\墨枢作家助手.exe`
- **Windows GUI 安装程序**：`backend\dist\墨枢作家助手_安装程序.exe`
- **Android Release APK**：`mobile_app\build\app\outputs\flutter-apk\app-release.apk`

---

## 常见问题排查

1. **Windows 下 `flutter analyze` / `flutter pub get` 提示 `Building with plugins requires symlink support`**：因为 `mobile_app` 含 `windows/` 桌面插件目录，在刚清理 `.dart_tool` / `.flutter-plugins-dependencies` 或执行 `.\build_all.ps1 -Clean` 后首次解析插件时，Flutter SDK 需要创建插件符号链接。请开启 Windows **开发者模式**（Win + R 运行 `start ms-settings:developers`），或以**管理员身份终端**运行构建脚本。
2. **桌面端打包提示找不到 `pyinstaller.exe` 或运行 `desktop_app.py` 缺少 `webview`**：请确认已使用最新的 [backend/requirements.txt](backend/requirements.txt) 安装依赖；新版 [build_all.ps1](build_all.ps1) 在缺少 `pywebview` / `pyinstaller` 等依赖时也会自动触发 `pip install -r requirements.txt` 补齐。

---

## 数据安全与隐私边界

- 个人创作数据库（`*.db` / `*.sqlite*` / `backend/data/`）、环境变量与密钥（`.env*`、`credentials*.json`、`*.pem`、`*.key`）、依赖缓存（`.venv/`、`node_modules/`、`.dart_tool/`）及构建输出（`dist/`、`build/`、`releases/`、`installer/*.exe`）均已在 [.gitignore](.gitignore) 中排除。
