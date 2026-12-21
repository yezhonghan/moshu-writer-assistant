# 墨枢作家助手（moshu-writer-assistant）

长篇网文 AI 工业化创作工作台，覆盖 **Web / Windows 桌面端 / Android（手机 + 平板双适配）** 三端，支持本地与多端协同创作、拆书 RAG 检索、动态世界书防吃书、去 AI 味体检及榜单市场洞察。

详细日常操作指引请参见 [使用教程.md](使用教程.md)。

---

## 核心特性

- **三档大模型路由与离线向量混合检索**：配置 T1（架构/审稿推演）、T2（主力扩写/精修）、T3（并发拆书/摘要）与 E1（可选向量模型），默认内置 `jieba` 分词 + SQLite FTS5 多列 BM25 混合检索。
- **长篇创作闭环与防吃书引擎**：支持 5 步向导/快速立项、世界观与战力刻度设定、九项人物卡与关系网、天地双线总纲、分卷故事卡、逐章细纲，以及基于章节时间线的 GraphRAG 与伏笔账本。
- **写作台与多智能体精修**：支持按章纲扩写、接续草稿、先出节拍骨架再扩写、划词局部改写、去 AI 味体检与平台敏感词预检、多视角审稿与字符级 Diff 自动回滚/修补。
- **参考小说 RAG 拆书与市场洞察**：支持 `.txt` / `.md` / `.epub` 导入切片、剧情公式抽象、起点/番茄榜单与书荒广场解析洞察及竞品监控。
- **多端数据互通**：支持本地 SQLite（WAL）、对象存储双向同步与可选远程 PostgreSQL 同步（`init_pg.sql`），移动端支持 Android 平板大屏（`>= 840dp`）本地桥接渲染完整桌面 React UI 与手机小屏原生 Flutter 界面无缝切换。

---

## 项目结构

```text
moshu-writer-assistant/
├── backend/                     # FastAPI 后端与 Windows 桌面壳入口
│   ├── app/
│   │   ├── routers/             # API 路由（projects, rag, settings, tasks, trends, writer）
│   │   ├── services/            # 业务逻辑、拆书爬虫、LLM/RAG/GraphRAG/导出与同步服务
│   │   ├── config.py            # 路径与环境变量配置（支持 MOSHU_DATA_DIR 隔离测试目录）
│   │   ├── database.py          # SQLite schema、FTS5 与会话管理
│   │   └── main.py              # FastAPI 应用入口与静态资源托管
│   ├── scripts/                 # 线上接口字段探针脚本（probe_live_apis.py）
│   ├── tests/                   # 离线单元测试与演化评估基准（eval_benchmark.py）
│   ├── desktop_app.py           # PyWebView + Uvicorn Windows 桌面应用入口
│   ├── requirements.txt         # 后端与桌面端打包依赖清单
│   └── 墨枢作家助手.spec         # PyInstaller 打包配置
├── frontend/                    # React 19 + TypeScript + Vite 6 + Tailwind CSS 4 前端
│   └── src/
│       ├── components/          # 写作台、资产库、RAG 书库、趋势洞察、设置等视图组件
│       └── utils/               # Diff、报告解析、下载与提示工具
├── mobile_app/                  # Flutter 客户端（Android 手机原生 + 平板大屏离线 WebView）
│   ├── assets/web_dist/         # 同步的前端构建静态包（供平板离线桥接加载）
│   ├── lib/
│   │   ├── models/              # 本地数据模型
│   │   ├── services/            # SQLite、桌面桥接服务器、爬虫、云同步与离线生成引擎
│   │   └── ui/                  # 自适应外壳、平板 WebView 壳与手机原生页面
│   └── test/                    # Flutter 组件与引擎单元测试
├── installer/
│   └── MoshuInstaller.cs        # Windows 单文件 GUI 安装向导源码（csc.exe 编译）
├── build_all.ps1                # Web / Desktop / Android 一键构建、测试与归档脚本
├── init_pg.sql                  # 远程 PostgreSQL 数据库初始化表结构
├── start.ps1                    # 本地 Web 开发环境一键启动脚本
├── 启动桌面端.bat                # Windows 桌面端启动脚本
└── 使用教程.md                  # 完整功能与工作流使用说明
```

---

## 快速开始

### 1. 环境准备

- **Python**：3.13（创建 `backend\.venv`）
- **Node.js / npm**：用于构建 `frontend` React 应用
- **Flutter SDK + Android SDK**（可选，仅移动端开发与 APK 打包需要）

### 2. 安装依赖

```powershell
# 1. 创建后端虚拟环境并安装核心 + 桌面打包依赖
python -m venv backend\.venv
.\backend\.venv\Scripts\python.exe -m pip install -r backend\requirements.txt

# 2. 安装前端依赖
cd frontend
npm install
cd ..
```

### 3. 启动运行

- **Web 开发模式**（同时启动 FastAPI 后端 `127.0.0.1:8000` 与 Vite 前端 `localhost:5173`）：

  ```powershell
  .\start.ps1
  ```

- **Windows 桌面端模式**（需先确保存在 `frontend\dist`，若无请先在 `frontend` 执行 `npm run build`）：

  ```powershell
  .\启动桌面端.bat
  ```

---

## 测试与多端构建

根目录提供统一脚本 [build_all.ps1](build_all.ps1)：

```powershell
# 运行全端离线质量门禁：
# [1/4] 后端 unittest 离线单测  [2/4] eval_benchmark 评测
# [3/4] 前端 tsc -b --noEmit    [4/4] Flutter analyze & test --no-pub
.\build_all.ps1 -Test

# 全量打包 Web + Windows 桌面端 (.exe + GUI 安装程序) + Android Release APK
.\build_all.ps1

# 按需单端打包 / 归档产物至 releases/<timestamp>/
.\build_all.ps1 -Web
.\build_all.ps1 -Desktop
.\build_all.ps1 -Android
.\build_all.ps1 -Archive
```

> **Windows 提示**：`mobile_app` 包含 Windows 插件配置；若使用 `.\build_all.ps1 -Clean` 或首次 `flutter clean` 后执行 `flutter pub get`，需开启 Windows **开发者模式**（`start ms-settings:developers`）或以管理员权限终端运行，以支持 Flutter 创建插件符号链接。

---

## 安全与数据说明

- 个人创作数据库（`*.db` / `*.sqlite*` / `backend/data/`）、环境变量与密钥文件（`.env*`、`credentials*.json`、`*.pem`、`*.key`）、依赖缓存（`.venv/`、`node_modules/`、`.dart_tool/`）及构建输出（`dist/`、`build/`、`releases/`、`installer/*.exe`）均已通过 [.gitignore](.gitignore) 排除，提交代码前请确认未包含本地个人数据或真实 API 密钥。
