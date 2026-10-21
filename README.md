# PLC LAD 工具包

> 让 AI 写**能真正导进博图并编译通过**的梯形图（LAD），而不是一段"看起来像 PLC"的代码。

一条本地工具链，把「自然语言需求」变成「博图里能打开、能编译的梯形图」：

```
需求  →  JSON（IR，声明式）  →  引擎编译  →  SimaticML XML  →  导入 TIA Portal 并编译
        ↑ 你或 AI 写这份      ↑ 结构合法性由引擎保证
```

**不写 XML，只写 IR。** 这是整个项目存在的理由 —— 手写 SimaticML 会踩几十个 TIA 根本不告诉你的隐性规则
（报错只有一句「该程序段不符合 LAD 规则」，连第几段都不说）。

---

## 目录

- [项目介绍](#项目介绍)
- [特性](#特性)
- [环境要求](#环境要求)
- [安装与准备](#安装与准备)
- [快速开始](#快速开始)
- [使用指南](#使用指南)
- [它是怎么工作的](#它是怎么工作的)
- [仓库结构](#仓库结构)
- [指令覆盖](#指令覆盖)
- [验证程度](#验证程度)
- [常见问题](#常见问题)
- [已知限制](#已知限制)
- [相关项目](#相关项目)
- [许可](#许可)

---

## 项目介绍

PLC 教学 / 实训场景里（交通灯、天塔之光、流水灯、伺服·步进顺序控制…），大家都试过让 AI 生成梯形图，
但基本卡在三处：

| 卡点 | 现实情况 | 本项目的做法 |
|---|---|---|
| **导不进博图** | AI 直接写 SimaticML XML，会踩十几个隐性规则；TIA 只回一句「该程序段不符合 LAD 规则」，**不告诉你第几段** | AI 只写 **JSON（IR）**；结构规则由 `引擎\ladc.ps1` 保证，出错时给「第几段 + 哪条规则 + 怎么改」，且一轮报全 |
| **问都没问就开写** | 不知道你的 PLC 型号、灯接在哪几个点、要多复杂 —— 写出来就是废的 | `program.json` 必须带一张 `需求确认` 表；缺表 / IO 分配对不上变量表 / 段数超预算 → **引擎直接拒绝生成** |
| **写得太复杂** | 一句"做个交通灯"能生成 6 个定时器、25 个程序段，能跑但没人看得懂 | 段数只能来自「输出点数」和「必须顺序等待的外部事件」；复杂档位由**你**选，实际段数超预算 1.5 倍就失败 |

一句话：**AI 写声明式 IR，引擎当编译器** —— 而不是让 AI 直接吐汇编。

---

## 特性

- ✅ **生成真正的梯形图**（LAD 图元：触点 / 线圈 / 比较 / 功能块），不是 SCL 文本
- ✅ **引擎保证结构合法**：13 条 SimaticML 铁律由代码保证，不是靠文档提醒
- ✅ **需求确认门禁**（机器强制）：先问清 PLC 型号 / IO 分配 / 复杂档位，缺一项就拒绝生成
- ✅ **复杂度可量化**：段预算 + `S1–S6` 简化铁律，超预算 1.5 倍直接失败
- ✅ **三步走可回滚**：`build`（离线秒级）→ `lint`/`render`（看接成什么样）→ `deploy`（导入，失败不保存）
- ✅ **13 个样例回归基线**：改引擎后跑一条命令，逐段接线签名对比，改坏立刻知道
- ✅ **三层指令库**（203 条）：每条都标可信度（`实测` / `文档` / `手册`），不糊弄
- ✅ **AI 友好**：`AGENTS.md` 是给 AI 的操作手册；另有 DSH 插件把功能暴露成 `plc_*` 工具

---

## 环境要求

| 项 | 要求 |
|---|---|
| 操作系统 | **Windows**（用到 TIA Portal Openness，只有 Windows） |
| TIA Portal | **V18**（`Openness 18.0`）实测通过；其它版本需改 `配置\profile.json` |
| PowerShell | **`powershell.exe` 5.1**（⚠️ **不能用 `pwsh`** —— 见[常见问题](#常见问题)） |
| 权限 | 当前 Windows 账号必须加入本地用户组 **`Siemens TIA Openness`** |
| CPU 家族 | 支持 **S7-1200 / S7-1500** |
| 不装博图能用吗 | **能**。`build` / `lint` / `render` / `selftest` 全是离线的，只有 `deploy` 需要 TIA |

> ⚠️ **不支持**三菱 / 欧姆龙 / 信捷 / 台达等非西门子平台 —— 本项目生成的是西门子专有的 SimaticML。

---

## 安装与准备

本项目**不需要安装**，克隆/解压即用（纯 PowerShell + JSON，无第三方依赖）。

```powershell
git clone https://github.com/<你的账号>/plc-lad-toolkit.git

# ① 改一份配置：TIA 版本、CPU 名、块号段
notepad .\配置\profile.json

# ② 环境自检（换机器跑一次就够，只读）
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\工具\check_env.ps1
```

自检通过会长这样：

```
① PowerShell 宿主   [OK] Windows PowerShell 5.1
② 配置 profile.json [OK] TIA 版本=V18  CPU 家族=S7-1200  名称=PLC_1
③ Openness DLL      [OK] Siemens.Engineering.dll
④ 加载并列出实例    [OK] 三个 DLL 加载成功
check_env.ps1 DONE —— 环境可用。
```

**第一次用之前必须做**（否则 Openness 会让你"什么都看不到"）：

```powershell
# 用管理员 PowerShell 执行，然后注销重登（或重启）
net localgroup "Siemens TIA Openness" "$env:USERNAME" /add
```

---

## 快速开始

```powershell
$T = '.\工具'      # 换成你的实际路径

# ① 环境自检（只读）
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$T\check_env.ps1"

# ② 写一份 IR：手写、或者抄样例
Copy-Item '.\示例\01_最小样板_起保停\program.json' .\我的程序.json
notepad .\我的程序.json          # 改 需求确认 / tags / networks

# ③ 生成 + 自检（离线，秒级）
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$T\build.ps1" -In .\我的程序.json
#    判据：看到 "build.ps1 DONE —— 可以拿去导入了"

# ④ 想看看生成得对不对（人话版）
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$T\render.ps1" -In '.\生成输出\我的程序\Main.xml'

# ⑤ 导入博图并编译（会真改工程，失败不保存）
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$T\deploy.ps1" `
    -OutDir '.\生成输出\我的程序' -ProjectPath 'D:\...\你的工程.ap18'
#    判据：STATE=Success ERRORS=0
```

**三个样板，按项目规模挑一个抄**（⚠️ 不要一律抄最大的那个）：

| 规模 | 样板 | 段数 | 教什么 |
|---|---|---|---|
| 小（起保停 / 单电机 / 一个灯） | `示例\01_最小样板_起保停\` | **3** | 自锁、触点极性、一个 Q 一段 |
| 小中（交通灯 / 流水灯 / 分时启停） | `示例\02_周期性时序_交通灯\` | **13** | 秒脉冲 + 区间比较、取反线圈 |
| 中（伺服 / 步进顺序运动） | `示例\双轴往复\` | 16 | 步号状态机、`MC_*` 硬规则（已实测） |

---

## 使用指南

### 方式一：让 AI 写（推荐）

给 AI 装好 [`AGENTS.md`](./AGENTS.md)（多数 agent 会自动读取仓库里的这个文件），然后直接说需求：

> "帮我做一个天塔之光的梯形图"

AI 会**先问**你 4 组问题（PLC 型号/固件、对象有哪些接口、动作时序、要简单还是复杂），
答完落成三张表（设备表 / IO 分配表 / 结构档位表）给你确认，然后才写 `program.json`。

这条流程是**机器强制**的：`program.json` 少了 `需求确认` 表，`build.ps1` 直接拒绝。
问法与话术见 [`参考\开工前问答.md`](./参考/开工前问答.md)。

### 方式二：装成 DSH 插件的工具

见 [`dsh-plugin\README.md`](./dsh-plugin/README.md)。装上后 AI 的工具列表里会直接出现：

| 工具 | 作用 |
|---|---|
| `plc_ask_requirements` | 先发需求澄清清单（写 IR 之前必须先调） |
| `plc_env` | 环境自检 |
| `plc_build` | IR → XML（含需求确认门禁） |
| `plc_lint` | 对块 XML 跑 10 项结构检查 |
| `plc_render` | 把某段接了什么渲染成文字 |
| `plc_selftest` | 13 样例回归 |
| `plc_deploy` | 导入 TIA 并编译（必须显式 `confirm`） |

### 方式三：完全手动

```powershell
# 手上有什么指令、引脚叫什么：查这张表
notepad .\指令资料\手册指令总表.md

# 不知道某条指令怎么接：抄这些"实测过的坑"
notepad .\AGENTS.md   # §4 常用指令到底怎么接
```

### 日常命令速查

| 我要… | 命令 |
|---|---|
| 环境自检（只读） | `check_env.ps1` |
| IR → XML | `build.ps1 -In <program.json>` |
| 看某段接成了什么 | `render.ps1 -In <Main.xml> [-Seg 5,6]` |
| 检查 XML 结构 | `lint.ps1 -In <文件或目录>` |
| 改过引擎后回归 | `selftest.ps1`（要 `全部样例与基线一致`） |
| 导入并编译 | `deploy.ps1 -OutDir <输出> -ProjectPath <工程.ap18>` |
| 列出/盘点 TIA 工程 | `tia_list.ps1` / `tia_inspect.ps1` |
| 补 UTF-8 BOM | `set_bom.ps1 -Path <工具包>` |

---

## 它是怎么工作的

```
program.json（IR，声明式 JSON）
    │
    ├─【门禁】需求确认表：PLC 型号 / IO 分配 / 复杂档位 / 段预算    ← 缺了就 FAIL
    ├─【指令库】三层合并（collected > 人工 > 手册），同名靠前优先
    ├─【引擎】ladc.ps1：按 IR 生成 SimaticML（UId 分配、电源轨、连线顺序全自动）
    │        └─ 违反 13 条铁律 → 编译期就报「第几段 + 怎么改」
    └─【输出】生成输出\<项目名>\Main.xml + tags + DB/UDT + _manifest.json
             │
             └─ deploy.ps1（Openness）：先导 UDT → 再导块 → 建背景 DB → 编译
                        └─ 失败时 Abort，**不保存**，盘上工程保持原样
```

**为什么不让 AI 直接写 XML**：SimaticML 有 13 条隐性规则（`<Parts>` 按 UId 升序、一根线里引用顺序要与声明顺序一致、
每段恰好一根电源轨、没用的引脚要显式标空、不传功率的指令只能在支路末端……）。这些规则**没有任何一份文档写全**，
本项目是实测二分出来的。让 AI 记这些 = 不可靠；让代码保证 = 可靠。

---

## 仓库结构

```
PLC_LAD工具包\
├── README.md              ← 你在这
├── AGENTS.md              ⭐ 给 AI 的唯一入口（怎么写 IR、指令怎么接、引擎会拦什么）
├── IR规范.md               完整 IR 字段说明 + 例子
├── 上机手册.md             坐在博图电脑前照着做的步骤
├── 指令库说明.md           三层指令库结构、怎么加一条指令
├── LICENSE / NOTICE        许可与第三方声明
│
├── 引擎\
│   ├── ladc.ps1           ⭐ 编译器：IR → SimaticML（含需求确认门禁）
│   └── lib\               三层指令库
│       ├── instructions_collected.json  ①实测（采集器写入）
│       ├── instructions.json            ②人工整理
│       ├── instructions_manual.json     ③手册推导（自动生成）
│       ├── not_lad_instructions.json    不是 LAD 指令的名单（防假条目）
│       └── prerequisites.json           前置条件表
│
├── 工具\                  全部脚本（build / deploy / lint / render / selftest / check_env …）
├── 示例\                  ⭐ 可跑样板（3 段 / 13 段 / 16 段）
├── 指令资料\              手册衍生：手册指令总表.md、手册指令表.json
├── 参考\                  踩坑档案：报错速查表、报错标本、开工前问答、工艺对象 …
├── 配置\profile.json      ⭐ 唯一需要按机器/项目改的地方
├── docs\
│   ├── README.md          文档分类索引
│   ├── 沿革.md            它为什么会变成现在这样
│   └── internal\          开发过程记录（不是使用文档）
└── dsh-plugin\            DSH 插件（把功能暴露成 plc_* 工具）
```

> 文档太多不知道看哪？看 [`docs\README.md`](./docs/README.md)。

---

## 指令覆盖

引擎靠**三层指令库**认识博图指令，同名以优先级高的为准，合起来 **203 条**：

| 优先级 | 文件 | 条数 | 可信度 |
|---|---|---|---|
| ① | `instructions_collected.json` | 7 | ✅ 真机采集，放心用 |
| ② | `instructions.json` | 113 | ✅ 标 `实测` 的放心用；标 `文档` 的先对账 |
| ③ | `instructions_manual.json` | 120（被遮 30） | ⚠️ 从官方手册自动推导，第一次用建议对账 |

覆盖手册第 8/9/10/11/13 章：位逻辑 / 定时 / 计数 / 比较 / 数学 / 移动 / 转换 / 字逻辑 / 程序控制 /
日期时间 / 字符串 / 分布式 IO / 中断 / 报警 / 诊断 / 脉冲 / PID / 运动控制 / 通信 / 点对点 USS·Modbus。

> 用了一条非 `实测` 的指令时，`build.ps1` 会打印警告并告诉你它来自哪一页手册 ——
> **这不是错误，是提醒**：第一次导入博图前先对账，就能升级成 `实测`。

### 手册层是怎么来的（可复现）

```
指令资料\S7-1200系统手册_V4.4_官方.pdf          ← 自行从西门子官网下载（不进仓库，版权原因）
   ↓ 工具\tia_help_extract.ps1 -Tsv            （PDF → 每行"页/x/y/文字"）
   ↓ 工具\manual_catalog.ps1                    （还原参数表 → 手册指令表.json + 手册指令总表.md）
   ↓ 工具\lib_from_manual.ps1                   （→ 引擎\lib\instructions_manual.json）
```

---

## 验证程度

诚实地说清楚**哪些测过、哪些没测过**。

### ✅ 已验证

- **导入 + 编译**：真机 TIA V18 跑通，`STATE=Success ERRORS=0 WARNINGS=0`
- **数组 / UDT / 结构**：基本类型数组、UDT 成员、数组装 UDT、UDT 嵌 UDT、常量下标、混合点号路径，全部真机编译通过
- **定时器 / 计数器**：`TON`/`TOF`/`TP`/`CTU`/`CTD`/`CTUD` 真机 0 错 0 警
- **回归基线**：13 个样例逐段接线签名比对，`selftest.ps1` 当前 `全部样例与基线一致`
- **需求确认门禁**：三个负例实测会被拦（无表 / IO 对不上 / 段数超预算 1.5 倍）

### ⚠️ 未验证 / 不支持

| 项 | 状态 |
|---|---|
| 203 条指令里**只有 12 条**真机实测 | 其余标注 `手册` / `文档`，第一次用建议按 `参考\采集清单_一次采完.md` 对账 |
| `JMP` / `JMPN` / `LABEL` / `JMP_LIST` / `SWITCH` | **刻意不支持** —— 没有真机样例，宁可不做也不猜（`build` 会明确拦住并给采集配方） |
| 数组**变量下标**（`表[序号]`） | 不支持，只支持常量下标（需要真机采样才有据可依） |
| 非西门子平台 | 不支持 |

---

## 常见问题

**Q：为什么必须用 `powershell.exe`，不能用 `pwsh`？**
A：`pwsh` 不在博图 Openness 的白名单里，`GetProcesses()` 会**静默返回空** —— 你会以为博图没开。
本工具包所有脚本第一条命令就检查这个。

**Q：自检说"没有正在运行的 TIA Portal 实例"，但我明明开着博图。**
A：多半是白名单或用户组问题。检查 ① 是不是用了 `pwsh`；② 当前账号在不在 `Siemens TIA Openness` 用户组里（改过要注销重登）。

**Q：报「该程序段不符合 LAD 规则」，不告诉我第几段。**
A：用 `render.ps1 -In <块.xml> -Seg N` 逐段看接成了什么，对照 `参考\报错速查表.md`。
如果用工包生成，这个错误不应该出现 —— 出现说明是手改过 XML。

**Q：`build.ps1` 说「拒绝生成：需求确认不完整」。**
A：这是**故意的**。先按 `参考\开工前问答.md` 问清需求，把答案写进 `program.json` 顶层的
`需求确认` 表（PLC 型号 / 固件 / 博图版本 / 输出类型 / 复杂档位 / 段预算 / IO分配）。

**Q：导入报 `Block 'MC_xxx' does not exist`。**
A：项目里没有该 FB 类型。`deploy.ps1` 已按正确顺序导块 → 建背景 DB；仍失败就在博图里手工拖一次该指令，
或先导入 `参考\种子实例DB\` 里的种子块。

**Q：生成的程序为什么不能直接下载到真实设备跑？**
A：它生成的是**程序结构**，不是经过安全认证的控制逻辑。急停、互锁、安全回路必须用**经认证的硬件安全功能**实现，
不能只靠程序逻辑。用于真实设备前请由具备资质的人员做安全评估。

**Q：我改了引擎，怎么确认没改坏？**
A：跑 `工具\selftest.ps1`，必须报「全部样例与基线一致」。如果是**有意的**改动，再 `-UpdateBaseline` 刷新基线。

---

## 已知限制

- **只支持西门子** S7-1200/1500 + TIA Portal（生成的是专有 SimaticML，不是 PLCopen XML）
- **只在 TIA V18 上真机验证过**；其它版本需自行改 `配置\profile.json` 并对账
- **写的是梯形图**，不生成 SCL / STL / FBD / Graph
- 指令覆盖 203 条，但**实测率低**（12 条）—— 详见[验证程度](#验证程度)
- 无单元测试框架，只有「13 样例 + 基线签名」的回归（够用但不精细）
- 只做离线生成与导入编译，**不下装设备、不做在线调试**

---

## 相关项目

同类工具，可对照参考 —— 各自的路线不同：

| 项目 | 路线 | 与本项目的差别 |
|---|---|---|
| [`Parozzz/TiaUtilities`](https://github.com/Parozzz/TiaUtilities) | C# 库，直接解析/生成 SimaticML LAD；带 GUI + JS 脚本（TIA V16–V19） | 技术重叠最大（都生成 LAD XML）。差别：C# 桌面工具、面向重复性工程；**不是 AI 驱动、无 IR、无需求门禁、无回归基线** |
| [`huahaizo/tia-portal-openness-ai`](https://github.com/huahaizo/tia-portal-openness-ai) | AI skill + C# 脚手架，Openness 项目级自动化（V15–V21） | 理念重叠最大（都是 AI 驱动博图）。差别：它**导入 SCL 源文件**，不生成梯形图；偏项目运维 |
| [Beremiz](https://beremiz.org/) / [OpenPLC](https://openplcproject.com/) | 厂商中立的 IEC 61131-3 / PLCopen XML + 开源运行时 | 另一条赛道：要跨厂商、要开源 runtime 的话看它们 |

本项目的差异点：**AI + 声明式 IR + 生成真正的梯形图 + 需求确认门禁 + 回归基线**。

---

## 许可

[Apache-2.0](./LICENSE)。第三方商标与资料说明见 [NOTICE](./NOTICE)。

本项目**不包含**任何西门子软件、库或官方文档。指令参数表抽取自西门子官方手册，仅供学习与互操作；
原始 PDF 不随仓库分发，请自行从西门子官网获取。

**免责声明**：本软件按"现状"提供，不附带任何担保。用于真实设备前必须人工进行安全评估。

---

## 贡献

欢迎 Issue / PR。改引擎前请先读 [`AGENTS.md`](./AGENTS.md) 的三条铁律，特别是：

1. **只能用 `powershell.exe`**，不能用 `pwsh`
2. **改完任何 `.ps1` 必须补 UTF-8 BOM**（PS 5.1 会按 GBK 解析，中文字节撑破字符串）
3. **改完引擎必须跑 `selftest.ps1`**，要报「全部样例与基线一致」

CI（`.github/workflows/selftest.yml`）会自动检查：不许提交 PDF、所有 `.ps1` 必须有 BOM、
需求确认门禁必须真的拦得住、13 样例回归必须通过。
