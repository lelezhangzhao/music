---
name: feature-pipeline
description: 多 agent 串行开发流水线。每个阶段（方案 → 架构 → 按需专项 agent → 执行 → 方案验收）必须由 2~3 个 agent 共同执行，执行完后须经上一步的 agent 组确认通过才能继续往下走；验收不通过自动返工。强制分支开发：每次流水线从主分支 main 切出独立 feature 分支，验收通过 merge 回 main 后删除临时分支。当用户说「/feature-pipeline」「按流水线实现」「走流水线」「继续 pipeline」时使用。
---

# Feature Pipeline（多 agent 串行流水线）

主 agent 作为编排器，串行派发以下角色 subagent（定义在 `.qoder/agents/`）：

| 阶段 | 角色 agent | 参与 agent 数 |
|---|---|---|
| 1. 方案 | `plan-agent`（方案模式） | 2~3 |
| 2. 架构 | `arch-agent` | 2~3 |
| 3. 专项（按需插入） | 映射表对应专项 agent（如 `ui-agent`） | 2~3（合计） |
| 4. 执行 | `exec-agent` | 2~3 |
| 5. 验收 | `plan-agent`（验收模式），高风险可用 `accept-agent` | 2~3 |

**专项类型 → agent 映射表**：`ui → ui-agent`。后续在 `.qoder/agents/` 新增专项 agent 后在此登记。遇到未注册类型：先询问用户是否创建，或降级交给 `exec-agent` 并在报告中注明。

## 铁律（编排器必须遵守，对所有 agent 强制生效）

0. **分支强制（所有 agent 必须执行）**：步骤 0 由编排器从最新主分支 `main` 切出独立分支 `feature/<slug>`（修复用 `fix/<slug>`），流水线全程**所有 agent 只能在该分支工作**；禁止直接在主分支 `main` 上改动或提交。验收 PASS 且用户确认提交后，按 `music-release-cicd` 将分支 merge 回 `main`、push、等远端 CI 绿灯，并删除临时分支（本地 + 远端）。任何 agent 开工时若发现自己在 `main` 分支，必须立即停止并告知编排器先切分支。
1. **每步 2~3 个 agent**：任何阶段都必须由 **2 或 3 个** agent 参与执行（不得只派 1 个，也不得超过 3 个）。编排器在派发前为每个成员编号（如 `plan-agent#1`、`plan-agent#2`）并登记到 state.json。
2. **阶段内对齐（Consensus）**：同一步的所有成员必须明确表示「同意」最终产物，该步才算执行完成：
   - **产出型阶段（方案 / 架构 / 验收）**：2~3 个同角色 agent 先**独立起草**（互不参考，分别写 `<n>.<name>.a.md` / `.b.md` / 可选 `.c.md`）；编排器指定 1 名为**整合者**，合并为正式产物并逐条回应其他草稿的差异（采纳/不采纳 + 理由）；其余成员对正式产物回复「同意」或「有异议（附具体修订要求）」。有异议 → 整合者修订，最多 2 轮，仍不一致则停下上报用户。
   - **变更型阶段（专项 / 执行）**：2~3 个 agent 组成执行组避免互相覆盖文件——`#1` 主实现（改代码）、`#2` 独立复核（不写代码：读 diff、重跑门禁、逐条核对 DoD，回复同意或异议）、`#3`（可选，仅分歧或大任务时加入）补充或仲裁。全部明确同意才算完成。
3. **上游确认（Stage Confirm Gate，强制）**：某阶段执行完成并产出正式产物后，**必须交给上一步的全部成员 agent 确认**（检查本步产物是否忠实于上一步产物/契约，有无遗漏、越界或冲突），全部「确认通过」才允许进入下一步：
   - 任一成员「不通过」→ 输出异议清单 → 退回本步整合者/主实现者修订 → 再次提交确认（最多 2 轮）；仍不通过则停下向用户汇报，或按异议归属回退上一步修订。
   - 第 1 步（方案）无上游 agent：由编排器对照需求原文做 Gate 检查，`confirmedBy: orchestrator`。
   - 每次确认必须落盘到 `docs/pipeline/<slug>/confirm-<stage>.md`（确认人、逐项核对、结论、异议清单），并写入 state.json 的 `confirmations`。
4. **主 agent 只做调度**：不亲自写业务代码、不亲自写方案/架构/验收文档。
5. **阶段间只传「文件路径 + 不超过 5 行的摘要」**，不把整份产物贴进主对话或下一个 agent 的输入。
6. **状态落盘**：阶段状态、参与 agent、确认记录写入 `docs/pipeline/<slug>/state.json`，只有主 agent 可改。
7. **进度可见**：维护 todo 列表，阶段切换和确认结果同步更新。
8. **未经用户确认不 commit / push / 部署**；发布走 `music-release-cicd`。

## 目录与产物命名

`docs/pipeline/<slug>/`（slug 用英文短横线命名，如 `play-history-export`）：

```
01-plan.a.md / 01-plan.b.md [/ 01-plan.c.md]  → 01-plan.md
02-architecture.a.md / .b.md [/ .c.md]        → 02-architecture.md
03-impl-ui.md（含主实现 + 复核记录）
03-impl-exec.md（含主实现 + 复核记录）
04-acceptance.a.md / .b.md [/ .c.md]          → 04-acceptance.md
confirm-plan.md / confirm-arch.md / confirm-specialize.md / confirm-exec.md / confirm-accept.md
state.json
```

`state.json` 模板：

```json
{
  "slug": "play-history-export",
  "branch": "feature/play-history-export",
  "requirement": "<需求原文>",
  "stage": "plan | arch | specialize | exec | accept | done | blocked",
  "round": 1,
  "needs_agents": [],
  "agents": {
    "plan": ["plan-agent#1", "plan-agent#2"],
    "arch": ["arch-agent#1", "arch-agent#2"],
    "exec": ["exec-agent#1", "exec-agent#2"]
  },
  "artifacts": {
    "plan": "01-plan.md",
    "arch": "02-architecture.md",
    "acceptance": "04-acceptance.md"
  },
  "confirmations": [
    {"stage": "plan", "confirmedBy": "orchestrator", "result": "approved", "file": "confirm-plan.md"}
  ],
  "history": [{"step": "plan", "result": "ok", "at": "<timestamp>"}]
}
```

## 流水线步骤

### 0. 初始化

- 生成 slug，创建 `docs/pipeline/<slug>/`；写 state.json（stage=plan, round=1）；创建 todo 列表。
- **强制切分支**：`git checkout main && git pull origin main && git checkout -b feature/<slug>`（从最新主分支切出，分支名写入 state.json 的 `branch` 字段）；后续所有阶段的 agent 都只能在此分支工作，禁止直接在 `main` 上改动。

### 1. 方案（2~3 × plan-agent · 方案模式）

- 并行派发 2~3 个 `plan-agent` 独立起草：需求原文 + 各自输出路径 `01-plan.a.md` / `.b.md`（可选 `.c.md`）。
- 对齐：指定 1 名为整合者产出正式 `01-plan.md`（逐条回应其他草稿差异）；其余成员复核并回复同意/异议。
- **上游确认**：无上一步 agent → 编排器对照需求原文做 Gate 检查（含「验收标准」且可客观验证），写 `confirm-plan.md`。
- 通过 → state.stage=arch。

### 2. 架构（2~3 × arch-agent）

- 并行派发 2~3 个 `arch-agent`：输入 `01-plan.md`，独立起草 `02-architecture.a.md` / `.b.md`（可选 `.c.md`）。
- 对齐：整合者产出正式 `02-architecture.md`（含任务拆解、每项负责 agent 与 DoD、`needs_agents`）；其余成员同意。
- **上游确认**：把 `01-plan.md` + `02-architecture.md` 交阶段 1 的 plan-agent 组确认（覆盖度、忠实度、验收标准可实现性），写 `confirm-arch.md`；全部通过才继续。
- 将 `needs_agents` 写回 state.json；非空 → stage=specialize，为空 → stage=exec。

### 3. 专项插入（2~3 agent，按 needs_agents）

- 仅当 `needs_agents` 非空时执行：按映射表派 **合计 2~3 个**专项 agent（如 `ui-agent#1` 主实现、`ui-agent#2` 独立复核；多种专项类型按任务量分配、每类至少 1 个，合计不超过 3 个），传任务编号 + 契约片段 + 涉及文件，报告写 `03-impl-<type>.md`。
- 对齐：主实现与复核成员同意。
- **上游确认**：交阶段 2 的 arch-agent 组确认（是否按契约实现、有无越界改动），写 `confirm-specialize.md`；通过才继续。
- 完成后 stage=exec。（无 needs_agents 则本步跳过，state 记录 skipped。）

### 4. 执行（2~3 × exec-agent）

- 派发 2~3 个 `exec-agent` 组成执行组：`#1` 主实现（写代码，只做未分配给专项的任务）、`#2` 独立复核（不写代码：读 diff、重跑门禁、逐条核对 DoD）、`#3` 可选。报告写 `03-impl-exec.md`（含复核结论）。
- 对齐：全体成员同意。
- **硬门禁**：按改动范围运行验证命令（失败不算完成，反馈主实现修复，最多 2 次仍失败停下汇报）：
  - music-app：`flutter analyze --no-fatal-infos --no-fatal-warnings` + `flutter test`
  - music-server / music-agent：`go build ./... && go vet ./... && go test ./...`
- **上游确认**：交上一步 agent 组（arch 组；开展了专项时同时含专项成员的复核意见）确认实现与架构/专项契约一致，写 `confirm-exec.md`；通过才继续。
- 通过 → state.stage=accept。

### 5. 验收（2~3 × plan-agent · 验收模式；高风险可用 accept-agent）

- 并行派发 2~3 个验收 agent 独立验收，各自产出 `04-acceptance.a.md` / `.b.md`（可选 `.c.md`），每份包含逐条标准核对表 + 证据 + 缺陷清单 + 结论 PASS/FAIL。
- 对齐：整合者合并为正式 `04-acceptance.md`；结论必须一致，分歧点时启用第 3 个 agent 复核或上报用户。
- **上游确认**：把 `04-acceptance.md` 交上一步（exec 组，含专项复核成员）确认「验收结论与实现实际情况一致」，写 `confirm-accept.md`；全部通过后结论生效。
- **PASS** → stage=done，向用户汇报（见下方模板），并询问是否按 `music-release-cicd` 流程发布；用户确认后按该流程执行：在 `feature/<slug>` 分支 commit → 分支 CI 绿灯 → merge 回 `main` → push → 删除临时分支（本地 + 远端）→ `main` CI 绿灯 → 部署。
- **FAIL** → round+1；若 round > 3 则 stage=blocked，停下向用户汇报。否则带缺陷清单返工：
  - 归属「架构」的缺陷 → 先派 arch-agent 组修订 `02-architecture.md`（追加「修订 rN」），并按规则做上游确认。
  - 归属「实现 / UI」的缺陷 → 派 exec-agent 组或对应专项组，附 `04-acceptance.md` 缺陷清单；返工后重新过步骤 4 的硬门禁与上游确认，再进入本步重新验收（验收组沿用或重新派 2~3 个）。

## 断点续跑

用户说「继续 pipeline <slug>」时：读取 `state.json` 与已有产物，先切回 `state.json` 记录的 `branch`（不直接切回 `main` 开发），从当前 `stage` 继续，不重跑已完成且已确认通过的阶段（除非用户要求）。

## 最终汇总模板

```markdown
# Pipeline 完成：<需求标题>

- 结论：PASS（第 N 轮验收通过）
- 产物目录：docs/pipeline/<slug>/
- 各阶段参与 agent 与上游确认记录
- 改动文件清单
- 本地门禁结果
- 下一步建议（如：是否需要发布）
```
