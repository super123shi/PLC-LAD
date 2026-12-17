<div align="center">

<img src="./docs/cover.png" alt="PLC LAD 工具包：让 AI 写出能真正导入博图并编译通过的西门子梯形图" width="100%">

[![CI](https://github.com/super123shi/PLC-LAD/actions/workflows/selftest.yml/badge.svg)](https://github.com/super123shi/PLC-LAD/actions/workflows/selftest.yml)
[![License](https://img.shields.io/badge/license-Apache--2.0-blue.svg)](./LICENSE)
[![PowerShell](https://img.shields.io/badge/PowerShell-5.1-5391FE?logo=powershell&logoColor=white)](https://learn.microsoft.com/powershell/)
[![TIA Portal](https://img.shields.io/badge/TIA%20Portal-V18-009999)](https://support.industry.siemens.com/)
[![Platform](https://img.shields.io/badge/platform-Windows-0078D6)](https://www.microsoft.com/windows)

**让 AI 写能真正导入博图并编译通过的西门子梯形图（LAD）。**

</div>

> **简介**：PLC LAD 工具包是一套面向西门子 S7-1200 / S7-1500 的本地工具链——你（或 AI）只写声明式 JSON（**IR**），引擎把它编译成合规的 SimaticML XML，再通过 Openness 导入 TIA Portal 编译。生成、检查与回归都能离线完成，只有导入需要安装 TIA Portal。

**不写 XML，只写 IR。** 手写 SimaticML 会踩几十条 TIA 根本不告诉你的隐性规则——报错往往只有一句「该程序段不符合 LAD 规则」，连第几段都不说。

```mermaid
flowchart LR
    A["自然语言需求"] --> B["需求确认门禁<br/>型号 / IO / 段预算"]
    B --> C["program.json<br/>声明式 IR"]
    C --> D["引擎 ladc.ps1<br/>IR → SimaticML"]
    D --> E["Main / DB / UDT / 变量表<br/>SimaticML XML"]
    E --> F["deploy.ps1<br/>Openness 导入 + 编译"]
    F --> G["TIA Portal V18"]
    D -. 离线自检 .-> H["build / lint / render / selftest"]
```

---

## 为什么是它

| 痛点 | 常见做法 | 本项目 |
|---|---|---|
| **导不进博图** | 让 AI 直接写 SimaticML XML，隐性规则全靠猜 | AI 只写 JSON（IR），结构规则由引擎保证；出错直接报「第几段 + 哪条规则 + 怎么改」 |
| **需求没问清就开写** | 不知道 PLC 型号、IO 接在哪、要多复杂 | `program.json` 必须带 `需求确认` 表，缺表 / IO 对不上 / 段数超预算 → **引擎拒绝生成** |
| **程序写得又长又难懂** | 一句「做个交通灯」生成 6 个定时器、25 段 | 段数预算 + 结构简化铁律，超过预算 1.5 倍直接失败 |

一句话：**AI 写声明式 IR，引擎当编译器**——而不是让 AI 直接吐汇编。

## 特性

- **真梯形图**：输出触点 / 线圈 / 比较 / 定时器 / 功能块等 LAD 图元，不是 SCL 文本
- **离线可用**：`build` / `lint` / `render` / `selftest` 全都不需要装 TIA，秒级出结果
- **机器强制门禁**：需求确认、IO 一致性、段预算都由引擎检查，不靠文档提醒
- **三层指令库（203 条）**：每条都标可信度（`实测` / `文档` / `手册` / `待核实`），未实测的指令编译时会提醒
- **13 个样例回归基线**：改引擎后一条命令逐段比对连线签名，改坏立刻知道
- **AI 友好**：仓库自带 [`AGENTS.md`](./AGENTS.md) 作为 AI 操作手册；可选 DSH 插件把功能暴露成 `plc_*` 工具
- **导入有保险**：`deploy.ps1` 先导 UDT → 再导块 → 建背景 DB → 编译；失败即 Abort，**不保存**

## 快速开始（离线，无需安装依赖）

**环境**：Windows + Windows PowerShell 5.1（`powershell.exe`，**不要用 `pwsh`**）。只有最后导入博图时才需要 TIA Portal V18 与 Openness。

```powershell
git clone https://github.com/super123shi/PLC-LAD.git
cd PLC-LAD

# ① 把示例 IR 编译成 SimaticML XML（离线，秒级）
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\工具\build.ps1 -In .\示例\01_最小样板_起保停\program.json

# ② 把生成的程序段渲染成人话，看看接成了什么样
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\工具\render.ps1 -In .\生成输出\01_最小样板_起保停\Main.xml -Seg 1

# ③ 跑全部 13 个样例回归（改引擎后必须跑）
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\工具\selftest.ps1
```

`build.ps1` 成功时最后一行是：

```
build.ps1 DONE —— 可以拿去导入了（工具\deploy.ps1）。
```

### 导入 TIA Portal

1. 把当前 Windows 账号加入本地用户组 `Siemens TIA Openness`，**注销重登**。
2. 按需修改 [`配置/profile.json`](./配置/profile.json)（TIA 版本、CPU 名、块号段）。
3. 先做环境自检，再导进**测试工程**：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\工具\check_env.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\工具\deploy.ps1 `
    -OutDir .\生成输出\01_最小样板_起保停 -ProjectPath "D:\测试工程\test.ap18"
```

成功判据：`[final] STATE=Success ERRORS=0`。完整上机步骤与排错见 [`上机手册.md`](./上机手册.md)。

## 怎么让 AI 用它（接入为 Skill）

仓库根目录自带 [`SKILL.md`](./SKILL.md)（标准 Agent Skill 格式）和 [`AGENTS.md`](./AGENTS.md)（AI 操作手册）。三种接入方式，任选其一：

**方式 A：当成 Skill 放进 AI 客户端（推荐，Claude Code 等）**

把这个仓库放到客户端的 skills 目录，目录名即 skill 名 `plc-lad`；重启客户端后，直接说需求即可：

```powershell
# 个人 skill（Claude Code 等）
git clone https://github.com/super123shi/PLC-LAD.git "$env:USERPROFILE\.claude\skills\plc-lad"

# 或放到项目里：<项目>\.claude\skills\plc-lad\
```

**方式 B：用读 `AGENTS.md` 的 AI（Codex / Cursor / DSH / 自建 Agent）**

用 AI 工具打开本仓库目录（或把本仓库作为工作区），AI 会自动读取 `AGENTS.md`；如果你的工具不自动读，就在对话里说一句「先读本目录的 `AGENTS.md`，按里面的流程做」。

**方式 C：DSH 插件（把脚本注册成 `plc_*` 工具）**

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\dsh-plugin\install.ps1
```

重启 DSH Desktop 后工具列表会出现 `plc_ask_requirements` / `plc_build` / `plc_render` / `plc_deploy` 等，详见 [`dsh-plugin/README.md`](./dsh-plugin/README.md)。

**接好之后怎么用**——像跟人说话一样提需求：

> 「帮我做一个交通灯梯形图，PLC 是 S7-1200 1214C，输出晶体管。」

AI 会按 `SKILL.md` / `AGENTS.md` 的流程：先问清 IO 分配和复杂档位 → 写 `program.json`（IR）→ 运行 `build.ps1` 直到 `DONE` →（可选）`render.ps1` 给你看接线 → 导入前先跟你确认 TIA 工程路径。产物在 `生成输出\<项目名>\`（`Main.xml` / DB / 变量表 / `_manifest.json`）。

> AI 只写 `program.json` 和运行脚本，**不要让它直接编辑生成的 XML**；`deploy.ps1` 会修改 TIA 工程，运行前必须由你确认工程路径。

## IR 长什么样

> 下面是节选（省略了 `dataBlocks` 等字段），完整可运行版本见 [`示例/01_最小样板_起保停/program.json`](./示例/01_最小样板_起保停/program.json)。

```jsonc
{
  "需求确认": {
    "PLC型号": "S7-1200（示例工程）", "固件": "V4.4", "博图版本": "V18",
    "输出类型": "晶体管", "复杂档位": "①最简", "段预算": 3,
    "IO分配": [
      { "接口": "启动按钮", "地址": "%I0.0", "接法": "见变量表" },
      { "接口": "电机接触器", "地址": "%Q0.0", "接法": "见变量表" }
    ]
  },
  "tags": {
    "tableName": "默认变量表",
    "items": [
      { "name": "启动按钮", "type": "Bool", "address": "%I0.0", "comment": "SB1 启动，常开" },
      { "name": "停止按钮", "type": "Bool", "address": "%I0.1", "comment": "SB2 停止，常开" }
    ]
  },
  "blocks": [{
    "name": "Main", "type": "OB", "number": 1, "secondaryType": "ProgramCycle",
    "networks": [{
      "title": "1 起保停：启动 + 自锁 + 停止",
      "comment": "启动按钮 或 运行中（自锁）→ 串『非停止按钮』→ 线圈『运行中』。",
      "rungs": [{
        "series": [
          { "parallel": [[{ "contact": "启动按钮" }], [{ "contact": "DB_起保停.运行中" }]] },
          { "contact": "停止按钮", "negated": true }
        ],
        "coils": [{ "operand": "DB_起保停.运行中", "type": "normal" }]
      }]
    }]
  }]
}
```

支持节点：常开 / 常闭 / 边沿触点、比较、`move`、并联分支、任意指令框（`box` + `pins`/`outs`）、常量数组下标、UDT / STRUCT 成员。完整字段说明见 [`IR规范.md`](./IR规范.md)。

## 示例

| 示例 | 段数 | 内容 |
|---|---|---|
| [`示例/01_最小样板_起保停`](./示例/01_最小样板_起保停) | 3 | 自锁、触点极性、一个 Q 一段 |
| [`示例/02_周期性时序_交通灯`](./示例/02_周期性时序_交通灯) | 13 | 秒脉冲 + 区间比较、取反线圈 |
| [`示例/双轴往复`](./示例/双轴往复) | 16 | 步号状态机、`MC_*` 运动控制 |
| `示例/_引擎自检`、`示例/_指令覆盖` | — | 数组 / UDT / FB / FC / 定时器 / 负样本等回归用例 |

## 指令库

引擎靠三层指令库认识博图指令，同名以优先级高的为准，合并后 **203 条**：

| 优先级 | 文件 | 条数 | 说明 |
|---|---|---|---|
| ① | `引擎/lib/instructions_collected.json` | 7 | 真机采集，`verify=实测` |
| ② | `引擎/lib/instructions.json` | 113 | 人工整理；含 `实测` / `文档` / `手册` / `待核实` |
| ③ | `引擎/lib/instructions_manual.json` | 120 | 从 S7-1200 官方手册自动推导，`verify=手册` |

合并去重后的可信度分布：**实测 12 · 文档 43 · 手册 146 · 待核实 2**。用到非 `实测` 指令时 `build.ps1` 会打印警告；可用 `工具/collect_instruction.ps1` 在真机上采集对账后升级。详见 [`指令库说明.md`](./指令库说明.md)。

## 文档导航

| 文档 | 什么时候看 |
|---|---|
| [`SKILL.md`](./SKILL.md) | **AI Skill 入口**：给 AI 客户端加载的精简指令 |
| [`AGENTS.md`](./AGENTS.md) | **给 AI 的唯一入口**：怎么写 IR、指令怎么接、引擎会拦什么 |
| [`IR规范.md`](./IR规范.md) | IR 的完整字段说明与例子 |
| [`上机手册.md`](./上机手册.md) | 在装博图的电脑上照着做的步骤与判据 |
| [`指令库说明.md`](./指令库说明.md) | 三层指令库结构、`pins` 格式、怎么加一条指令 |
| [`参考/开工前问答.md`](./参考/开工前问答.md) | 接到需求先问什么，怎么落成 `需求确认` 表 |
| [`参考/报错速查表.md`](./参考/报错速查表.md) | 报错时按原文搜 |
| [`指令资料/手册指令总表.md`](./指令资料/手册指令总表.md) | 逐条指令的官方参数表（引脚名 / 方向 / 类型 / 页码） |
| [`dsh-plugin/README.md`](./dsh-plugin/README.md) | 把工具包注册成 DSH 插件的 `plc_*` 工具 |
| [`docs/README.md`](./docs/README.md) | 完整文档地图与 [`docs/沿革.md`](./docs/沿革.md) 项目演化史 |

## 验证范围

**已验证**

- TIA Portal V18 真机导入 + 编译通过（`STATE=Success ERRORS=0 WARNINGS=0`）
- 数组 / UDT / STRUCT、`TON`/`TOF`/`TP`/`CTU`/`CTD`/`CTUD` 真机编译通过
- 13 个样例回归基线逐段签名一致；需求确认门禁的负例都会被拦下
- CI（GitHub Actions）检查：不提交 PDF、所有 `.ps1` 带 UTF-8 BOM、门禁有效、13 样例回归通过

**已知限制**

- 203 条指令中仅 12 条真机实测，其余为 `文档` / `手册`，首次使用建议先对账
- 只支持西门子 S7-1200 / S7-1500 + TIA Portal（仅在 V18 上真机验证）
- 不生成 SCL / STL / FBD / Graph；不支持 `JMP` / `LABEL` / `SWITCH` 和数组变量下标
- 只做离线生成与导入编译，不下装设备、不做在线调试
- 生成的是程序结构，**不构成经安全认证的控制逻辑**；用于真实设备前必须由具备资质的人员做安全评估

## 贡献

欢迎 Issue / PR。改引擎前请先读 [`AGENTS.md`](./AGENTS.md)，注意三条铁律：

1. 只能用 `powershell.exe`（5.1），不能用 `pwsh`
2. 改完任何 `.ps1` 必须补 UTF-8 BOM（`工具/set_bom.ps1`）
3. 改完引擎必须跑 `工具/selftest.ps1`，要看到「全部样例与基线一致」

## 许可

[Apache-2.0](./LICENSE)。第三方商标与资料说明见 [NOTICE](./NOTICE)。

本项目不包含任何西门子软件、库或官方文档；指令参数抽取自西门子官方手册，仅供学习与互操作。Siemens、SIMATIC、TIA Portal、S7-1200/1500 等是 Siemens AG 的商标，本项目与其无隶属关系。
