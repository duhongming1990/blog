# 高频开发下安全 Git 提交实践：AICommits + Gitleaks 全链路防护方案

## 1 前言：高频提交的两大核心痛点

在日常迭代、敏捷开发、高频调试的场景中，开发者往往保持着**小步快跑、多次提交**的开发习惯。高频提交能有效降低代码合并冲突、清晰记录迭代节点、方便问题回溯，但也随之带来两个高频安全与规范隐患：

1. **提交不规范，日志混乱**：手动编写 commit 日志随意、语义模糊，`fix bug`、`update code` 等无效日志泛滥，长期导致仓库迭代历史混乱，故障追溯、代码复盘效率极低；
2. **密钥无意识泄露，高危隐患**：本地调试时的 API Key、数据库密码、Token、密钥文件极易被误提交，尤其是 AI 辅助编码场景下，AI 生成代码常自带测试密钥，开发者高频提交时无暇逐行校验，一旦入库、推送，会造成不可逆的安全风险，即使删除历史记录，密钥也需全部轮换。

针对以上问题，本文搭建一套**零侵入、高效率、全自动**的高频 Git 提交安全方案：通过 `AICommits` 标准化提交日志，统一团队提交规范；通过 `Gitleaks` 前置拦截密钥泄露，从本地提交阶段筑牢安全防线，完美适配高频开发节奏，兼顾**开发效率**与**代码安全**。

## 2 核心工具能力解析

### 2.1 AICommits：解决高频提交不规范问题

AICommits 是一款智能 Git 提交信息生成工具，核心价值是**解放双手、统一规范**，完美适配高频提交场景：

- 自动解析代码变更 diff，按配置的格式（如 Conventional Commits）生成语义清晰的提交日志；
- 支持自定义提交模板、中英文切换、提交类型定制，适配个人与团队规范；
- 无繁琐手动输入，一秒生成合规日志，不打断高频迭代节奏；
- 彻底杜绝无效、模糊的提交记录，让每一次高频提交都可追溯、可复盘。

### 2.2 Gitleaks：Git 密钥泄露终极拦截工具

Gitleaks 是业界主流的 Git 密钥扫描工具，专门针对**本地提交、代码入库**场景做安全防护，是高频开发的第一道安全屏障：

- 精准识别 API 密钥、数据库密码、JWT Token、私钥、云服务密钥等上百种敏感信息；
- 支持 pre-commit 钩子自动扫描，**提交即检测、违规即拦截**，阻止敏感信息写入 Git 仓库；
- 支持自定义白名单、忽略规则、误报过滤，适配本地调试场景，不影响正常开发；
- 支持历史仓库全量扫描，可排查过往提交的隐藏泄露风险，实现存量 + 增量双重防护；
- 核心安全准则：**任何密钥一旦提交入库，无论是否推送远程，均视为泄露，必须轮换**。

## 3 环境快速安装

### 3.1 一键安装脚本（推荐）

脚本会自动完成本章和下一章的配置：检查 Node.js（要求 ≥ 22），按需安装 aicommits、gitleaks、pre-commit，生成 `.pre-commit-config.yaml` 与 `.gitleaks.toml`，补充 `.gitignore` 的密钥规则，安装 pre-commit 与 aicommits 两套 Git 钩子，并在尚无配置时交互式执行一次 `aicommits setup`。

> 请在需要启用防护的 Git 仓库根目录执行。脚本会读取并备份仓库内已有的 `.pre-commit-config.yaml`（`.gitleaks.toml`、`.gitignore` 则保留或追加），可能全局安装缺失的工具，`aicommits setup` 还会写入用户级 `~/.aicommits`。执行前建议先下载脚本审阅内容。

**macOS / Linux**

```bash
# GitHub
curl -fsSL https://raw.githubusercontent.com/duhongming1990/blog/refs/heads/main/safe-git-commit-kit/setup-safe-commit.sh | bash

# Gitee（国内推荐）
curl -fsSL https://raw.giteeusercontent.com/duhongming/blog/raw/main/safe-git-commit-kit/setup-safe-commit.sh | bash
```

**Windows（PowerShell）**

```powershell
# GitHub
irm https://raw.githubusercontent.com/duhongming1990/blog/refs/heads/main/safe-git-commit-kit/setup-safe-commit.ps1 | iex

# Gitee（国内推荐）
irm https://raw.giteeusercontent.com/duhongming/blog/raw/main/safe-git-commit-kit/setup-safe-commit.ps1 | iex
```

脚本已覆盖 4.1–4.4 的配置与钩子安装，执行成功后可直接按 4.5 开始提交；想了解每一步做了什么，或需要自定义（版本、模型、规则），继续看下面的手动安装步骤。

### 3.2 安装 AICommits

https://github.com/nutlope/aicommits#setup

```bash
# npm 安装（通用）
npm install -g aicommits

# 验证安装
aicommits --version
# 5.0.1
```

### 3.3 安装 Gitleaks
https://github.com/gitleaks/gitleaks#installing
```bash
# macOS or Linux
brew install gitleaks

# Windows（PowerShell）
choco install gitleaks

# Docker
docker pull ghcr.io/gitleaks/gitleaks:latest

# 验证安装
gitleaks version
# 8.30.1
```

### 3.4 安装 pre-commit
https://pre-commit.com/#install
```bash
# 或（推荐，uv 最快）
uv tool install pre-commit

# macOS or Linux
brew install pre-commit

# 验证安装
pre-commit -V
# pre-commit 4.7.0
```

## 4 核心流程：AICommits + Gitleaks 自动化安全提交

整套流程实现 **staged 扫描 → 安全拦截 → 智能提交** 全自动化，适配每日高频迭代，无需人工干预。

### 4.1 配置 Pre-Commit 自动扫描钩子

项目根目录创建 `.pre-commit-config.yaml`

```yaml
repos:
  - repo: https://github.com/gitleaks/gitleaks
    rev: v8.30.1              # 锁 tag，别用 master
    hooks:
      - id: gitleaks-system
        pass_filenames: false # ←←← 关键，少这一行钩子等于没装
        # `--staged`：仅扫描待提交的暂存文件，**极速扫描**，适配高频提交；
        # `--redact`：自动脱敏展示敏感内容，避免控制台二次泄露；
        # `--verbose`：详细输出扫描结果，方便快速定位问题文件。
        args: [--staged, --redact, --verbose]
```

### 4.2 Gitleaks 自定义规则配置

项目根目录生成默认配置文件 `.gitleaks.toml`，用于自定义扫描规则、过滤误报：

```toml
title = "safe-commit-kit config"
[extend]
useDefault = true
```

### 4.3 AICommits 模型配置
```bash
aicommits setup
```

配置文件路径：`~/.aicommits`
```
provider=custom
OPENAI_BASE_URL=
OPENAI_API_KEY=
OPENAI_MODEL=
type=conventional+body

# https://github.com/nutlope/aicommits#timeout
# 对 OpenAI API 的网络请求超时时间（毫秒），默认：托管提供商 10000（10 秒），Together AI 和本地提供商 60000（60 秒）
timeout=120000
```

### 4.4 激活钩子
激活后，**每次 `git commit` 都会先触发 Gitleaks 扫描；未通过 `-m` 指定提交信息时，由 AICommits 自动生成提交日志**，零额外操作。
```bash
pre-commit install --install-hooks

aicommits hook install
```

### 4.5 标准化安全提交流程（日常高频开发通用）

#### 4.5.1 步骤 1：正常代码变更、暂存

```bash
git add .
# 精准暂存（推荐高频迭代使用，避免多余文件扫描）
git add <具体变更文件路径>
```

#### 4.5.2 步骤 2：自动密钥扫描 + 智能提交

直接使用 AICommits 替代手动 commit，一键完成合规提交：
```bash
# 直接使用 AICommits 生成合规提交日志
git commit

# 手动指定提交信息（可选，此时不会触发 AI 生成）
git commit -m "提交信息"
```

## 5 误报处理与高危问题修复方案

### 5.1 合法测试内容误报解决（高频开发常用）

本地调试的**测试密钥、占位 Token** 会被 Gitleaks 误拦截，禁止使用 `git commit --no-verify` 暴力跳过，推荐两种合规方案：

1. **局部白名单放行（单文件单行）**
代码行添加放行注释，仅放行合法测试内容：

```js
const apiKey = "sk-test-9f8a7b6c5d4e3f2a1b0c" // gitleaks:allow
```

2. **全局规则放行（批量测试场景）**
在 `.gitleaks.toml` 中添加 allowlist，匹配本地测试规则，永久过滤误报。

### 5.2 真实密钥泄露紧急修复

若 Gitleaks 扫描拦截真实敏感信息，严格按照以下流程修复，**禁止直接提交覆盖**：

1. 删除代码中所有明文密钥、敏感配置；
2. 将敏感信息迁移至环境变量、本地 `.env` 文件或密钥管理工具（Vault、系统密钥管理器）；
3. 重新执行 `git add` + `git commit` 完成安全提交；
4. 若已不慎提交入库（未推送远程），立即清理 Git 历史。注意 `git reset --soft` 只移动分支指针，敏感内容仍留在 reflog 和对象库中，必须一并清理；若泄露发生在更早的提交，`git reset` 覆盖不到，需用 `git rebase -i` 或 `git filter-repo` 改写历史：

   ```bash
   # 撤销最近一次提交，改动保留在暂存区
   git reset --soft HEAD~1
   # 删除明文密钥后，重新扫描、提交
   git add .
   git commit

   # 确认旧提交不再需要后，清理 reflog 与悬空对象
   git reflog expire --expire=now --all
   git gc --prune=now
   ```

5. 无论是否推送远程，**均应按 2.2 的准则轮换该密钥**；已推送远程时必须立即轮换，即使仓库私有也不可豁免。清理历史只能缩小扩散面，无法保证密钥未被读取（本地副本、备份、CI 缓存都可能留存）。

## 6 进阶：多层防护体系（适配团队高频协作）

个人本地防护 + 流水线兜底，构建闭环安全：

1. **本地层**：pre-commit + Gitleaks 增量扫描、AICommits 规范提交（第一道防线）；
2. **CI/CD 层**：流水线配置 Gitleaks 全量扫描，`fetch-depth: 0` 扫描全量历史，禁止跳过；
3. **规范层**：统一 AICommits 模板，团队全员启用，杜绝不规范提交；
4. **巡检层**：定时执行 Gitleaks 全局扫描，排查仓库中的存量泄露风险。

## 7 常见问题（FAQ）

### 7.1 `git commit` 时 `password = "123456"` 为什么没有被 Gitleaks 拦截？

Gitleaks 会先按关键字（`password`、`token`、`api` 等）定位候选值，再校验值的**长度和熵值**，并非命中关键字就告警。默认的 `generic-api-key` 规则要求值长度至少 10 位、熵值不低于 3.5；`123456` 只有 6 位且没有随机性，会被当作噪声跳过——这正是默认规则控制误报的方式。

可以手动确认扫描结果（与 pre-commit 钩子的扫描范围保持一致）：

```bash
# 只扫描暂存区
gitleaks git --pre-commit --staged --verbose

# 扫描整个工作区
gitleaks dir . --verbose
```

如果确实需要拦截弱密码、占位密码，可以在 `.gitleaks.toml` 中追加自定义规则（弱值会一并命中，误报也会增多，需配合 `gitleaks:allow` 或 allowlist 使用）：

```toml
title = "safe-commit-kit config"
[extend]
useDefault = true

[[rules]]
id = "hardcoded-password"
description = "Detected a hardcoded password"
regex = '''(?i)passw(?:or)?d\s*[:=]\s*["'][^"']{4,}["']'''
```

> Gitleaks 的定位是高置信度的泄露检测，而不是密码强度检查；弱口令治理更适合交给代码评审或专门的静态检查。

### 7.2 提交内容太多，`git commit` 超时怎么办？

AICommits 只会把**暂存区的 diff** 发给模型，暂存的文件越多、diff 越大，等待时间越长；超过 `timeout`（托管提供商默认 10 秒，Together AI 和本地模型默认 60 秒）就会中断。可按顺序处理：

1. **调大超时（最直接）**：

   ```bash
   # 单位毫秒，120 秒
   aicommits config set timeout=120000
   ```

   也可以直接编辑 `~/.aicommits`，确认其中有 `timeout=120000`；本文 4.3 的示例配置已经设为 120000。

2. **缩小单次提交范围**：用 `git add <文件>` 精准暂存，把大批改动拆成多个语义独立的提交，既避免超时，也符合小步提交的习惯。
3. **本地 / 自建模型更慢**：继续调大 `timeout`；如果请求经过代理或私有网关，先排查链路，再考虑用 `aicommits model` 换一个更快的模型。

## 8 总结

高频开发的核心矛盾是**效率与安全的平衡**，很多开发者为了迭代速度牺牲提交规范与安全校验，最终引发仓库混乱、密钥泄露等重大问题。

通过 **AICommits + Gitleaks** 组合方案，可实现：

1. **效率无损**：全自动日志生成、极速增量扫描，不打断高频迭代节奏；
2. **规范统一**：所有提交日志标准化，迭代历史清晰可追溯；
3. **安全兜底**：从本地提交源头拦截 99% 的密钥泄露风险，杜绝人为疏忽；
4. **低成本落地**：零侵入、轻量配置、无需复杂运维，个人 / 团队均可快速落地。

高频提交不代表随意提交，自动化工具赋能，既能保持小步快跑的迭代效率，也能筑牢代码安全与规范底线。

## References

- [AICommits（aicommits）仓库与文档](https://github.com/nutlope/aicommits)
- [aicommits 安装与 setup](https://github.com/nutlope/aicommits#setup)
- [aicommits timeout 配置](https://github.com/nutlope/aicommits#timeout)
- [Gitleaks 仓库](https://github.com/gitleaks/gitleaks)
- [Gitleaks 安装方式](https://github.com/gitleaks/gitleaks#installing)
- [Gitleaks 行内放行：gitleaks:allow](https://github.com/gitleaks/gitleaks#gitleaksallow)
- [Gitleaks 官方 pre-commit hook 定义](https://github.com/gitleaks/gitleaks/blob/master/.pre-commit-hooks.yaml)
- [pre-commit 官方文档](https://pre-commit.com/)
- [Conventional Commits 规范](https://www.conventionalcommits.org/)
- [git-filter-repo（改写历史，清理敏感信息）](https://github.com/newren/git-filter-repo)
- [GitHub：从仓库中移除敏感数据](https://docs.github.com/en/authentication/keeping-your-account-and-data-secure/removing-sensitive-data-from-a-repository)
