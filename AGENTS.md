# AGENTS.md

This file provides guidance to coding agents when working with code in this repository.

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

`src-tauri/` 是 Cargo workspace，`default-members = ["."]`：不带 `-p`/`--workspace` 的命令只作用于根包 `codeg`。根包与中间层五个包（`codeg-core`、`codeg-acp`、`codeg-work`、`codeg-harness`、`codeg-personal-agent`）在 CI 里一起测，下面用 `$APP` 代表这组 `-p`：

```bash
APP="-p codeg -p codeg-core -p codeg-acp -p codeg-work -p codeg-harness -p codeg-personal-agent"

# 桌面模式（默认 feature）
cargo check
cargo test $APP --features codeg/test-utils
cargo clippy $APP --all-targets --features codeg/test-utils -- -D warnings

# 服务器模式
cargo check --no-default-features --features server-bin --bin codeg-server
cargo test $APP --no-default-features --features codeg/server-bin --lib --bins
cargo clippy $APP --no-default-features --features codeg/server-bin --lib --bins -- -D warnings

# 单个中间层包（改了哪个包就只测它和它上面的包，下面的包不重编）
cargo test -p codeg-acp --features codeg-acp/test-utils

# 其余拆出的库与程序包（crates/codeg-{base,protocol,db-schema,history,macros,extension}、apps/*，CI 的 crates 格）
cargo test --workspace --exclude codeg --exclude codeg-core --exclude codeg-acp --exclude codeg-work --exclude codeg-harness --exclude codeg-personal-agent --features codeg-history/test-utils,codeg-extension/test-utils
cargo clippy --workspace --exclude codeg --exclude codeg-core --exclude codeg-acp --exclude codeg-work --exclude codeg-harness --exclude codeg-personal-agent --all-targets --features codeg-history/test-utils,codeg-extension/test-utils -- -D warnings
cargo check -p codeg-mcp                       # 单个包：codeg-mcp / codeg-cli / codeg-computer-helper / codeg-history / codeg-extension …
cargo clippy -p codeg-mcp --all-targets -- -D warnings
bash scripts/check-crate-boundaries.sh         # 依赖方向（见下文）与服务器构建不含 tauri
python3 scripts/check_tracing_targets.py       # crates/、apps/ 里的 tracing 宏必须写明原 target（codeg_lib::…）

# 解析器快照评审（输出变化时）
cargo insta review
INSTA_UPDATE=auto cargo test -p codeg-history --features test-utils    # 解析器快照（crates/codeg-history/tests）
INSTA_UPDATE=auto cargo test --features test-utils                     # 根包里的快照
```

## 架构

### 双模式运行与 workspace

`src-tauri/` 是 Cargo workspace，依赖自下而上：

- **底层库**（`crates/`）：`codeg-base`（paths、process、logging）、`codeg-protocol`（跨进程消息类型）、`codeg-db-schema`（entities、migration）、`codeg-history`（parsers、消息与会话模型）、`codeg-macros`、`codeg-extension`（扩展的契约：清单与校验、宿主 API 方法表、进程协议、钩子与运行时的 trait、撤销闸门；`test-utils` 下的替身 `codeg_extension::testing`）。不依赖其它层和 tauri/wry/axum；sea-orm 仅限 `codeg-db-schema`、`codeg-history`。
- **中间层**（`crates/`）：`codeg-core` → `codeg-acp` → `codeg-work` / `codeg-harness`（互不依赖）→ `codeg-personal-agent`。
- **根包 `codeg`**（lib 名 `codeg_lib`）：桌面二进制 `codeg`（默认 feature）；服务器二进制 `codeg-server`（`--no-default-features --features server-bin`，不含 tauri）。
- **`apps/`**：`codeg-mcp`（注入 agent 的 MCP 服务，提供子智能体委托）、`codeg-cli`、`codeg-computer-helper`。不依赖根包，由 `pnpm tauri:prepare-sidecars` 构建为 sidecar。

约定：

- 模块路径与所在包无关：`crates/codeg-acp/src/acp/manager.rs` 是 `crate::acp::manager`，根包以 `codeg_lib::acp::manager` 重导出。同一模块跨多个包时，上层同名模块重导出下层部分。
- 下层用到上层功能时走钩子：下层定义，上层启动时注入（`acp::pa_bridge`、`work_task::pa_hooks`、`db::init_database_with`），未注入即视为没有上层。
- 中间层包的 feature 为 `tauri-runtime`、`test-utils`，由根包转发；跨包共用的测试辅助放在 `#[cfg(any(test, feature = "test-utils"))]` 下。
- `crates/`、`apps/` 中的 tracing 宏和 `#[instrument]` 必须写 `target: "codeg_lib::<模块路径>"`。
- 被根包直接 await 的中间层 async 函数加 `#[codeg_macros::boxed_async]`（紧贴 `fn`，泛型函数不适用）。
- 版本号在 `src-tauri/Cargo.toml` 的 `[workspace.package].version`、`tauri.conf.json`、`package.json` 三处保持一致；改后在 `src-tauri/` 下跑 `cargo update --workspace --offline` 同步 `Cargo.lock`。

### 共享核心

- **`app_state.rs`** — `AppState` 共享状态结构，两种模式通过 `EventEmitter` 枚举区分事件发射方式
- **`web/event_bridge.rs`** — `EventEmitter::Tauri(AppHandle)` 或 `EventEmitter::WebOnly(Arc<WebEventBroadcaster>)`
- **`web/router.rs`** — Axum 路由，接受 `Arc<AppState>`
- **`web/handlers/`** — HTTP API 端点，全部使用 `Extension<Arc<AppState>>`

### Rust 后端（`src-tauri/src/`，以及 `crates/`、`apps/`；下面按模块路径列，实际文件可能在中间层某个包里）

后端负责读取和解析本地文件系统上的代理会话文件：

- **`app_state.rs`** — 共享状态（db、连接管理器、终端管理器、事件广播器）
- **`models/`** — 共享数据结构（消息与会话模型在 `crates/codeg-history`）
- **`parsers/`** — 每个智能体一个解析器（在 `crates/codeg-history/src/parsers/`，根包重导出）
- **`commands/`** — 业务逻辑，`_core` 函数供两种模式共用，`#[tauri::command]` 函数仅桌面模式
- **`web/`** — Axum HTTP API + WebSocket + 静态文件服务 + 认证中间件
- **`acp/`** — Agent Client Protocol 连接管理
- **`db/`** — SeaORM + SQLite（entities 与 migration 在 `crates/codeg-db-schema`）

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
- `#[cfg_attr(feature = "tauri-runtime", tauri::command)]` — 函数始终可用，仅在桌面模式标记为 Tauri 命令；新命令注册到 `src-tauri/src/invoke_handler.rs` 里列着同模块其它命令的那一组（每组一个 `generate_handler!`，按命令名分派；拆组是为了 release 构建不必优化一个几百个分支的大函数）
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
- **构建与验证策略**：本地运行环境为 Linux（Node.js 24 + pnpm，无本地 Rust 工具链，保持宿主机零污染）；本地执行定向 ESLint 与 Vitest 校验，完整前端构建（`pnpm build`）、Rust 后端（多 crate workspace：`desktop` / `server` / `cli` 的 `cargo test` 与 `cargo clippy -- -D warnings`）以及 Linux 服务端发包（`Build Linux Server`，`codeg-mcp` 通过 `-p codeg-mcp` 编译）统一通过 GitHub Actions 云端执行。
- **新增核心模块**：
  - **对话与工作区回退**：
    - 后端快照引擎：`src-tauri/crates/codeg-acp/src/acp/checkpoint.rs`（基于 `$CODEG_DATA_DIR/checkpoints/` 独立影子裸 Git 仓库，不污染目标项目 `.git`；同时自动排除并过滤所有智能体外部资源目录如 `.agents/`、`.opencode/`、`.claude/`、`.grok/`、`.gemini/` 等以及 `.mcp.json`、`opencode.json` 等外部配置文件，确保回退只还原业务代码、资源与项目文档，绝不误删用户配置的 Skill / 插件 / MCP）
    - 后端回退协调器：`src-tauri/crates/codeg-acp/src/acp/rollback.rs`（当前仅对 `ClaudeCode` 与 `Antigravity` 开放：`supports_rollback_agent` + 前后端与快照采集统一门控；Claude Code 支持原生 `_session/rewind` 及实时轮次 `agent_message_id` 持久化兜底补全，Antigravity 支持 SQLite `steps` 可见用户输入精确截断 + WAL checkpoint，且两者均支持第 1 条消息归零回退与独立工作区回退）
    - 数据库表与服务：`workspace_checkpoint`（迁移 `src-tauri/crates/codeg-db-schema/src/db/migration/m20261216_000001_workspace_checkpoint.rs`、`codeg-core/src/db/mod.rs` 内含 Fork 旧迁移名自动兼容清理）、`codeg-db-schema/src/db/entities/workspace_checkpoint.rs`、`codeg-core/src/db/service/workspace_checkpoint_service.rs`
    - 命令与 HTTP 端点：`conversation_rollback_preview`、`conversation_rollback_execute`（注册于 `src-tauri/src/invoke_handler.rs` 与 Axum 路由）
    - 前端 UI：消息旁回退按钮（`src/components/message/message-list-view.tsx`）与回退确认弹窗（`src/components/message/rollback-dialog.tsx`），支持「对话 + 工作区 / 仅对话 / 仅工作区」、变更文件预览及原消息回填输入框。
  - **驾驭工程 GitHub Skill 扫描与导入**：
    - 后端扫描与安装：`src-tauri/src/commands/github_skills.rs`、`src-tauri/src/web/handlers/github_skills.rs`（支持 `owner/repo` / HTTPS / SSH / tree URL，浅克隆或 Zipball 自动扫描 `SKILL.md`，支持安装到全局仓库并按需关联智能体，或安装到指定项目的 `.agents/skills` / 智能体专属目录）
    - 前端 UI：`src/components/harness/skills/github-skill-import-dialog.tsx`，入口位于「驾驭工程 -> 技能 -> + 添加」下拉菜单中。
  - **驾驭工程 MCP 全局 / 项目内部管理与自动注入**：
    - 后端项目级存储与 CRUD：`src-tauri/crates/codeg-acp/src/commands/mcp_engine/project.rs`（读写 `<project>/.mcp.json` 标准 `{ "mcpServers": { ... } }` 格式，支持 `disabled` 开关且保留未知字段；通过 `mcp_project_list`、`mcp_project_upsert`、`mcp_project_set_enabled`、`mcp_project_remove` 同时暴露 Tauri 命令与 Axum HTTP 路由）
    - ACP 会话自动注入：`src-tauri/crates/codeg-acp/src/acp/connection.rs`（`merge_project_mcp_servers` 在会话启动时自动读取 `<cwd>/.mcp.json` 中已启用且智能体支持该传输协议的服务并合并进 ACP `mcpServers`，覆盖同名全局配置，覆盖 Antigravity、Grok、OpenCode、Codex、Claude Code、Gemini 等全部支持 ACP wire MCP 的智能体；`resolve_mcp_command` 在 `PATH` 之外自动探测 `~/.local/bin`、`~/.cargo/bin` 等常见用户可执行目录及 Codeg 内置 `uv` 缓存）
    - 前端 UI：`src/components/harness/mcp/mcp-scope-picker.tsx`、`src/components/harness/mcp/mcp-project-view.tsx` 及 `mcp-toolbar.tsx` / `mcp-section.tsx` / `mcp-paste-dialog.tsx` / `mcp-editor-dialog.tsx`，支持在粘贴配置、手动添加弹窗中切换「全局 / 项目内部（`.mcp.json`）」安装位置，并在 MCP 页面新增「项目级」视图统一管理各项目的 MCP 服务。
  - **Linux VPS 一键部署与控制终端 (`cg`)**（Fork 专属，不动上游 `install.sh`）：
    - 一键安装脚本：`scripts/vps-install.sh`（支持 `curl -fsSL https://raw.githubusercontent.com/Wangbaofushuai/codeg/main/scripts/vps-install.sh | bash`，从个人 Fork Release 拉取并校验 SHA256，配置 `systemd` 守护服务 `codeg.service`、`--supervise`、自动丰富 `PATH`、受保护 `0600` 配置文件 `/etc/codeg/codeg.env`、防火墙联动及全局命令 `/usr/local/bin/cg`）
    - 交互式控制终端：`scripts/cg.sh`（安装为 `cg`，支持交互菜单与子命令：启动/停止/重启、状态与实时日志、从 Fork Release 一键更新、开启/关闭公网访问、改端口、改/重置入口密码 `CODEG_TOKEN`、`ufw`/`firewalld` 联动、以及标准彻底卸载 + 核弹全清分级卸载）
  - **国际化约束**：所有新增前端文案必须同步写入 `src/i18n/messages/` 全部 10 种语言文件，确保 `src/i18n/messages.test.ts` 键集完全一致且符合 ICU 语法。

<!-- BEGIN:nextjs-agent-rules -->

## This is NOT the Next.js you know

This version has breaking changes — APIs, conventions, and file structure may all differ from your training data. Read the relevant guide in `node_modules/next/dist/docs/` (resolved from this file's directory; in monorepos the `next` package may not be visible from the repo root) before writing any code. Heed deprecation notices.

This block is written and re-added by `next dev` — verify at `node_modules/next/dist/server/lib/generate-agent-files.js`. Removing it from a diff only re-creates the uncommitted change; committing it with your work keeps the tree clean.

<!-- END:nextjs-agent-rules -->
