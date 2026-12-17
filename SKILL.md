---
name: plc-lad
description: 生成能导入西门子 TIA Portal（博图）并编译通过的梯形图（LAD）。当用户要用 S7-1200/1500 做梯形图程序（起保停、交通灯、流水灯、定时器/计数器、伺服/步进顺序控制等）时使用；输入是自然语言需求，输出是 program.json（IR）以及引擎生成的 SimaticML XML。
---

# PLC LAD 工具包（Skill）

你是写 IR 的 AI，不是写 XML 的 AI。**绝对不要手写 SimaticML XML**，结构合法性由引擎保证。

## 工具包位置

本文件所在目录就是工具包根目录（下称 `<ROOT>`）。脚本在 `<ROOT>\工具\`，引擎在 `<ROOT>\引擎\ladc.ps1`。
**只能用 `powershell.exe`（Windows PowerShell 5.1）运行脚本，不能用 `pwsh`。**

仓库地址：<https://github.com/super123shi/PLC-LAD>。如果当前目录里没有 `工具\` / `引擎\`（只加载了本 `SKILL.md`），先 `git clone https://github.com/super123shi/PLC-LAD.git`，再把克隆出的目录作为 `<ROOT>`。

## 工作流（每次做新程序都按这个顺序）

1. **先读规则**：完整读 `<ROOT>\AGENTS.md`（尤其 §3 IR 速查、§4 指令接法、§9 注释与段数铁律）。写复杂 IR 时查 `<ROOT>\IR规范.md`；引脚名查 `<ROOT>\指令资料\手册指令总表.md`，不要凭记忆猜。
2. **先问需求，再写 IR**：按 `<ROOT>\参考\开工前问答.md` 向用户确认 PLC 型号 / 固件 / 博图版本、输出类型（继电器 / 晶体管）、IO 分配、复杂档位、段预算。需求不清不要写 IR。
3. **写 `program.json`**：按项目规模参考示例——小项目抄 `示例\01_最小样板_起保停`，周期时序抄 `示例\02_周期性时序_交通灯`，顺序运动抄 `示例\双轴往复`。顶层必须有 `需求确认` 表；每个程序段写 `title` 和详细 `comment`；变量用中文业务名并带 `comment`。
4. **编译并自检**：

   ```powershell
   powershell.exe -NoProfile -ExecutionPolicy Bypass -File "<ROOT>\工具\build.ps1" -In "<你的>\program.json"
   ```

   必须看到 `build.ps1 DONE —— 可以拿去导入了`。有 `FAIL` 就按提示改 IR，反复直到通过。看接线用 `render.ps1`，查结构用 `lint.ps1`。
5. **导入博图（仅在用户明确要求且提供 TIA 工程路径时）**：先用 `check_env.ps1` 检查环境，再运行 `deploy.ps1 -OutDir <输出目录> -ProjectPath "<工程>.ap18"`。成功判据 `STATE=Success ERRORS=0`；失败会 Abort 且不保存。**未经用户确认，不要导入或修改任何 TIA 工程。**
6. **改引擎时**（普通用户只需要写 IR）：改任何 `.ps1` 后补 UTF-8 BOM（`工具\set_bom.ps1`），并跑 `工具\selftest.ps1`，必须报「全部样例与基线一致」。

## 硬规则

- 只支持西门子 S7-1200 / S7-1500 + TIA Portal；只生成 LAD（不生成 SCL / STL）。
- 写 IR 不写 XML；`JMP` / `JMPN` / `LABEL` / `JMP_LIST` / `SWITCH` 与数组变量下标会被引擎拦住，改用步号状态机 / 常量下标。
- IEC 定时器 / 计数器（`TON` 等）不接 `en` / `eno`、放支路末尾，实例写成普通全局 DB 成员（见 `示例\_指令覆盖\定时器计数器.json`）。
- `MC_*` 一个框占一段、一个独立实例 DB，且必须先 `MC_Power` 使能。
- 用到非 `实测` 指令时 `build.ps1` 会打印警告，提醒用户首次上机对账。
- 生成的是程序结构，不是安全认证逻辑；用于真实设备前必须人工安全评估。

完成后向用户报告：生成目录与文件、程序段数、`build.ps1` 判据结果；导入前再次确认工程路径。
