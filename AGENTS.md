# AGENTS.md

This file provides guidance to Code Agent when working with code in this repository.

## 项目概述

Codeg（Code Generation）是一个多智能体编码工作台，它将多个智能体（Claude Code、Codex CLI、OpenCode、Gemini CLI、OpenClaw、Cline 等）统一到一个工作区中，支持会话聚合和多智能体协作，支持桌面安装，服务器/Docker 部署。

## 技术栈

- **桌面运行时**: Tauri 2（Rust 后端 + webview 前端）
- **服务器运行时**: 独立 Rust 二进制（Axum HTTP + WebSocket）
- **前端**: Next.js 16（静态导出模式）+ React 19 + TypeScript（strict）
- **样式**: Tailwind CSS v4 + shadcn/ui（radix-maia 风格）
- **国际化**: next-intl
- **数据库**: SeaORM + SQLite
- **包管理器**: pnpm

## 代码检查与测试（任务完成后进行必要的检查）

### 前端

```bash
pnpm lint .                    # lint
pnpm test                      # vitest 全跑（CI 用同一条命令）
pnpm test:watch                # 开发时增量重跑
pnpm test:coverage             # 覆盖率报告（输出到 coverage/index.html）
pnpm build                     # 静态导出构建
```

### 后端 Rust（在 `src-tauri/` 目录下执行）

```bash
# 桌面模式（默认 feature）
cargo check
cargo test --features test-utils
cargo clippy --all-targets --features test-utils -- -D warnings

# 服务器模式
cargo check --no-default-features --features server-bin --bin codeg-server
cargo test --no-default-features --features server-bin --bin codeg-server --lib
cargo clippy --no-default-features --features server-bin --bin codeg-server --lib -- -D warnings

# codeg-mcp 协作伴生进程（多智能体委托）
cargo check --no-default-features --features mcp-bin --bin codeg-mcp
cargo clippy --no-default-features --features mcp-bin --bin codeg-mcp -- -D warnings

# 解析器快照评审（输出变化时）
cargo insta review
INSTA_UPDATE=auto cargo test --features test-utils     # 自动写新 .snap
```

## 架构

### 双模式运行

项目通过 Cargo feature flags 支持三种二进制：

- **`codeg`**（`tauri-runtime`，默认）：完整桌面应用，包含 Tauri 窗口管理、系统通知、自动更新等
- **`codeg-server`**（`--no-default-features --features server-bin`）：独立服务器模式，仅编译 Axum HTTP API + WebSocket
- **`codeg-mcp`**（`--no-default-features --features mcp-bin`）：per-launch stdio MCP 伴生进程，被注入到代理 CLI 的 MCP 配置中，向 LLM 暴露**异步**子智能体委托工具。

后两个（以及 `codeg-computer-helper` 的 `computer-helper`）各要一个默认不开的 feature：Tauri CLI 会把所有 feature 已开的二进制目标打进桌面安装包，不开就不进包。

### 共享核心

- **`app_state.rs`** — `AppState` 共享状态结构，两种模式通过 `EventEmitter` 枚举区分事件发射方式
- **`web/event_bridge.rs`** — `EventEmitter::Tauri(AppHandle)` 或 `EventEmitter::WebOnly(Arc<WebEventBroadcaster>)`
- **`web/router.rs`** — Axum 路由，接受 `Arc<AppState>`
- **`web/handlers/`** — HTTP API 端点，全部使用 `Extension<Arc<AppState>>`

### Rust 后端（`src-tauri/src/`）

后端负责读取和解析本地文件系统上的代理会话文件：

- **`app_state.rs`** — 共享状态（db、连接管理器、终端管理器、事件广播器）
- **`models/`** — 共享数据结构
- **`parsers/`** — 每个智能体一个解析器
- **`commands/`** — 业务逻辑，`_core` 函数供两种模式共用，`#[tauri::command]` 函数仅桌面模式
- **`web/`** — Axum HTTP API + WebSocket + 静态文件服务 + 认证中间件
- **`acp/`** — Agent Client Protocol 连接管理
- **`db/`** — SeaORM + SQLite

### 前端（`src/`）

#### 核心库（`lib/`）

- **`transport/`** — Transport 抽象层（自动检测 Tauri/Web 环境切换 `invoke()`/`fetch()`）
- **`adapters/`** — AI 响应到组件渲染的适配器
- **`types.ts`** — Rust 模型的 TypeScript 镜像
- **`api.ts`** — 主 API 客户端
- **`tauri.ts`** — Tauri API 封装

#### 国际化（`i18n/`）

- 支持 10 种语言：英语、简体中文、繁体中文、日语、韩语、西班牙语、德语、法语、葡萄牙语、阿拉伯语
- 使用 next-intl 框架，消息文件存放在 `i18n/messages/`

### 数据流

桌面模式：前端 `invoke()` → Tauri 命令 → 业务逻辑 → 返回数据
服务器模式：前端 `fetch()` → Axum HTTP API → 同一业务逻辑 → 返回 JSON
实时通信：后端事件 → EventEmitter（Tauri 事件 / WebSocket 广播）→ 前端

### 条件编译约定

- `#[cfg(feature = "tauri-runtime")]` — 仅桌面模式编译（Tauri 窗口、通知、`tauri::State` 参数等）
- `#[cfg_attr(feature = "tauri-runtime", tauri::command)]` — 函数始终可用，仅在桌面模式标记为 Tauri 命令
- `_core` 后缀函数 — 接受普通引用参数（`&AppDatabase`、`&EventEmitter`），供 Web handlers 和 Tauri 命令共用

## 关键约束

- **仅支持静态导出**：`next.config.ts` 设置 `output: "export"`，不支持动态路由（`[param]`），必须使用查询参数替代
- **路径别名**：`@/*` 映射到 `./src/*`，导入写法为 `@/lib/utils`、`@/components/ui/button`
- **服务器部署**：通过环境变量配置（`CODEG_PORT`、`CODEG_HOST`、`CODEG_TOKEN`、`CODEG_DATA_DIR`、`CODEG_STATIC_DIR`）
- **Docker 支持**：多阶段构建（Node.js + Rust），支持 `docker-compose` 一键部署

## 代码风格

- Prettier：无分号、尾逗号（es5）、2 空格缩进、80 字符宽度
- ESLint：next/core-web-vitals + typescript + prettier
- TypeScript：strict 模式，启用 `noUnusedLocals` 和 `noUnusedParameters`
- Rust：2021 edition，使用 `thiserror` 定义错误类型

## 二开扩展与仓库约定（Fork: `Wangbaofushuai/codeg`）

- **上游同步与更新源**：`origin` 指向个人 Fork（`Wangbaofushuai/codeg`），`upstream` 指向原仓库（`spacering-net/codeg`）。严禁在 `.git/config`、文档或代码中保存明文凭据/Token。Fork `main` 中的应用内更新源（`src-tauri/src/update/version.rs`、`src-tauri/tauri.conf.json`、`status-bar-update.tsx`、`system-network-settings.tsx`）已改指向 `Wangbaofushuai/codeg` Releases，并嵌入个人 Fork 专属 minisign 公钥（`src-tauri/src/update/verify.rs`、`src-tauri/tauri.conf.json`，对应签名私钥仅加密托管于 GitHub Actions Secrets `TAURI_SIGNING_PRIVATE_KEY` / `TAURI_SIGNING_PRIVATE_KEY_PASSWORD`）；运行 `.github/workflows/build-linux-server.yml` 时会自动签名并发布含 `latest.json` 与 `.sig` 的 GitHub Release，完整支持个人 Fork 应用内检查更新与一键自更新（提交给上游的独立 PR 分支不带这些 Fork 专属改动）。
- **构建与验证策略**：本地运行环境为 Linux（Node.js 24 + pnpm，无本地 Rust 工具链，保持宿主机零污染）；本地执行定向 ESLint 与 Vitest 校验，完整前端构建（`pnpm build`）、Rust 后端（`desktop` / `server` / `cli` 的 `cargo test` 与 `cargo clippy -- -D warnings`）以及 Linux 服务端发包（`Build Linux Server`）统一通过 GitHub Actions 云端执行。
- **新增核心模块**：
  - **对话与工作区回退**：
    - 后端快照引擎：`src-tauri/src/acp/checkpoint.rs`（基于 `$CODEG_DATA_DIR/checkpoints/` 独立影子裸 Git 仓库，不污染目标项目 `.git`；同时自动排除并过滤所有智能体外部资源目录如 `.agents/`、`.opencode/`、`.claude/`、`.grok/`、`.gemini/` 等以及 `.mcp.json`、`opencode.json` 等外部配置文件，确保回退只还原业务代码、资源与项目文档，绝不误删用户配置的 Skill / 插件 / MCP）
    - 后端回退协调器：`src-tauri/src/acp/rollback.rs`（支持 Claude Code / Codex 原生 `_session/rewind`、OpenCode SQLite 截断、Grok JSONL 截断、Antigravity SQLite `steps` 截断、以及任意 Agent 的第 1 条消息归零回退与独立工作区回退）
    - 数据库表与服务：`workspace_checkpoint`（迁移 `m20261207_000001_workspace_checkpoint`）、`db/entities/workspace_checkpoint.rs`、`db/service/workspace_checkpoint_service.rs`
    - 命令与 HTTP 端点：`conversation_rollback_preview`、`conversation_rollback_execute`（同时注册 Tauri 命令与 Axum 路由）
    - 前端 UI：消息旁回退按钮（`src/components/message/message-list-view.tsx`）与回退确认弹窗（`src/components/message/rollback-dialog.tsx`），支持「对话 + 工作区 / 仅对话 / 仅工作区」、变更文件预览及原消息回填输入框。
  - **驾驭工程 GitHub Skill 扫描与导入**：
    - 后端扫描与安装：`src-tauri/src/commands/github_skills.rs`、`src-tauri/src/web/handlers/github_skills.rs`（支持 `owner/repo` / HTTPS / SSH / tree URL，浅克隆或 Zipball 自动扫描 `SKILL.md`，支持安装到全局仓库并按需关联智能体，或安装到指定项目的 `.agents/skills` / 智能体专属目录）
    - 前端 UI：`src/components/harness/skills/github-skill-import-dialog.tsx`，入口位于「驾驭工程 -> 技能 -> + 添加」下拉菜单中。
  - **驾驭工程 MCP 全局 / 项目内部管理与自动注入**：
    - 后端项目级存储与 CRUD：`src-tauri/src/commands/mcp_engine/project.rs`（读写 `<project>/.mcp.json` 标准 `{ "mcpServers": { ... } }` 格式，支持 `disabled` 开关且保留未知字段；通过 `mcp_project_list`、`mcp_project_upsert`、`mcp_project_set_enabled`、`mcp_project_remove` 同时暴露 Tauri 命令与 Axum HTTP 路由）
    - ACP 会话自动注入：`src-tauri/src/acp/connection.rs`（`merge_project_mcp_servers` 在会话启动时自动读取 `<cwd>/.mcp.json` 中已启用且智能体支持该传输协议的服务并合并进 ACP `mcpServers`，覆盖同名全局配置，覆盖 Antigravity、Grok、OpenCode、Codex、Claude Code、Gemini 等全部支持 ACP wire MCP 的智能体；`resolve_mcp_command` 在 `PATH` 之外自动探测 `~/.local/bin`、`~/.cargo/bin` 等常见用户可执行目录及 Codeg 内置 `uv` 缓存）
    - 前端 UI：`src/components/harness/mcp/mcp-scope-picker.tsx`、`src/components/harness/mcp/mcp-project-view.tsx` 及 `mcp-toolbar.tsx` / `mcp-section.tsx` / `mcp-paste-dialog.tsx` / `mcp-editor-dialog.tsx`，支持在粘贴配置、手动添加弹窗中切换「全局 / 项目内部（`.mcp.json`）」安装位置，并在 MCP 页面新增「项目级」视图统一管理各项目的 MCP 服务。
  - **Linux VPS 一键部署与控制终端 (`cg`)**（Fork 专属，不动上游 `install.sh`）：
    - 一键安装脚本：`scripts/vps-install.sh`（支持 `curl -fsSL https://raw.githubusercontent.com/Wangbaofushuai/codeg/main/scripts/vps-install.sh | bash`，从个人 Fork Release 拉取并校验 SHA256，配置 `systemd` 守护服务 `codeg.service`、`--supervise`、自动丰富 `PATH`、受保护 `0600` 配置文件 `/etc/codeg/codeg.env`、防火墙联动及全局命令 `/usr/local/bin/cg`）
    - 交互式控制终端：`scripts/cg.sh`（安装为 `cg`，支持交互菜单与子命令：启动/停止/重启、状态与实时日志、从 Fork Release 一键更新、开启/关闭公网访问、改端口、改/重置入口密码 `CODEG_TOKEN`、`ufw`/`firewalld` 联动、以及标准彻底卸载 + 核弹全清分级卸载）
  - **国际化约束**：所有新增前端文案必须同步写入 `src/i18n/messages/` 全部 10 种语言文件，确保 `src/i18n/messages.test.ts` 键集完全一致且符合 ICU 语法。
