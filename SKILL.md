---
name: plc-lad
description: 生成能导入西门子 TIA Portal（博图）并编译通过的梯形图（LAD）。当用户要用 S7-1200/1500 做梯形图程序（起保停、交通灯、流水灯、定时器/计数器、伺服/步进顺序控制等）时使用；输入是自然语言需求，输出是 program.json（IR）以及引擎生成的 SimaticML XML。
---

# PLC LAD 工具包（Skill）

你是写 IR 的 AI，不是写 XML 的 AI。**绝对不要手写 SimaticML XML**，结构合法性由引擎保证。

## 工具包位置

本文件所在目录就是工具包根目录（下称 `<ROOT>`）。脚本在 `<ROOT>\工具\`，引擎在 `<ROOT>\引擎\ladc.ps1`。
仓库地址：<https://github.com/super123shi/PLC-LAD>。如果当前目录里没有 `工具\` / `引擎\`（只加载了本 `SKILL.md`），先 `git clone https://github.com/super123shi/PLC-LAD.git`，再把克隆出的目录作为 `<ROOT>`。

**只能用 `powershell.exe`（Windows PowerShell 5.1）运行脚本，不能用 `pwsh`**（`pwsh` 不在博图 Openness 白名单里，查询实例会静默返回空）。

## 工作流（每次做新程序都按这个顺序）

1. **先读规则**：有仓库时完整读 `<ROOT>\AGENTS.md`（尤其 §3 IR 速查、§4 指令接法、§9 注释与段数铁律）；写复杂 IR 查 `<ROOT>\IR规范.md`；引脚名查 `<ROOT>\指令资料\手册指令总表.md`，不要凭记忆猜。
2. **先问需求，再写 IR**：按 `<ROOT>\参考\开工前问答.md` 向用户确认 PLC 型号 / 固件 / 博图版本、输出类型（继电器 / 晶体管）、IO 分配（接口名、地址 `%I0.0` / `%Q0.0`、接法）、复杂档位（①最简 / ②推荐 / ③教材式）、段预算。需求不清不要写 IR。
3. **写 `program.json`**：按项目规模参考示例——小项目抄 `示例\01_最小样板_起保停`（3 段），周期时序抄 `示例\02_周期性时序_交通灯`（13 段），顺序运动抄 `示例\双轴往复`（16 段）。顶层必须有 `需求确认` 表；每个程序段写 `title` 和详细 `comment`；变量用中文业务名并带 `comment`；DB 参数带 `start`。
4. **编译并自检**：

   ```powershell
   powershell.exe -NoProfile -ExecutionPolicy Bypass -File "<ROOT>\工具\build.ps1" -In "<你的>\program.json"
   ```

   必须看到 `build.ps1 DONE —— 可以拿去导入了`。有 `FAIL` 就按提示改 IR，反复直到通过。看接线用 `render.ps1 -In <输出>\Main.xml -Seg N`，查结构用 `lint.ps1 -In <文件或目录>`，回归用 `selftest.ps1`。
5. **导入博图（仅在用户明确要求且提供 TIA 工程路径时）**：先用 `check_env.ps1` 检查环境，再运行 `deploy.ps1 -OutDir <输出目录> -ProjectPath "<工程>.ap18"`。成功判据 `STATE=Success ERRORS=0`；失败会 Abort 且不保存。**未经用户确认，不要导入或修改任何 TIA 工程。**
6. **改引擎时**（普通用户只需要写 IR）：改任何 `.ps1` 后补 UTF-8 BOM（`工具\set_bom.ps1`），并跑 `工具\selftest.ps1`，必须报「全部样例与基线一致」。

## IR 最小结构

```json
{
  "需求确认": {
    "PLC型号": "S7-1200 1214C DC/DC/DC", "固件": "V4.4", "博图版本": "V18",
    "输出类型": "晶体管", "复杂档位": "①最简", "段预算": 3,
    "IO分配": [
      { "接口": "启动按钮", "地址": "%I0.0", "接法": "常开" },
      { "接口": "停止按钮", "地址": "%I0.1", "接法": "常开" },
      { "接口": "急停开关", "地址": "%I0.2", "接法": "常闭" },
      { "接口": "电机接触器", "地址": "%Q0.0", "接法": "24V 直驱" }
    ]
  },
  "tags": {
    "tableName": "默认变量表",
    "items": [
      { "name": "启动按钮", "type": "Bool", "address": "%I0.0", "comment": "SB1 启动，常开" },
      { "name": "停止按钮", "type": "Bool", "address": "%I0.1", "comment": "SB2 停止，常开" },
      { "name": "急停开关", "type": "Bool", "address": "%I0.2", "comment": "急停，常闭硬线" },
      { "name": "电机接触器", "type": "Bool", "address": "%Q0.0", "comment": "KM1 线圈" }
    ]
  },
  "dataBlocks": [
    { "name": "DB_起保停", "number": 402, "layout": "Standard",
      "members": [ { "name": "运行中", "type": "Bool", "start": false, "comment": "运行标志" } ] }
  ],
  "blocks": [
    { "name": "Main", "type": "OB", "number": 1, "secondaryType": "ProgramCycle",
      "networks": [
        { "title": "1 起保停：启动 + 自锁 + 停止",
          "comment": "启动按钮 或 运行中（自锁）→ 串『非停止按钮』→ 线圈『运行中』。",
          "rungs": [
            { "series": [
                { "parallel": [ [ { "contact": "启动按钮" } ], [ { "contact": "DB_起保停.运行中" } ] ] },
                { "contact": "停止按钮", "negated": true }
              ],
              "coils": [ { "operand": "DB_起保停.运行中", "type": "normal" } ] }
          ] }
      ] }
  ]
}
```

### 节点速查

| 要画 | IR 写法 |
|---|---|
| 常开 / 常闭触点 | `{ "contact": "符号名" }` / `{ "contact": "符号名", "negated": true }` |
| 上升沿触点 | `{ "contact": "符号名", "edge": "P", "edgeBit": "边沿存储位" }` |
| 比较 | `{ "compare": { "op": "Eq", "type": "Int", "a": "DB.步号", "b": 40 } }`（`op`: Eq/Ne/Gt/Ge/Lt/Le） |
| 赋值 / MOVE | `{ "move": { "from": "DB.速度", "to": "DB.目标", "type": "Real" } }` |
| 并联分支 | `{ "parallel": [ [节点...], [节点...] ] }` |
| 指令框 | `{ "box": "指令名", "instance": "背景DB名", "pins": {...}, "outs": {...} }` |
| 线圈 | `{ "operand": "符号名", "type": "normal" }`（`type`: normal / S / R；取反加 `"negated": true`） |
| 数组 / 结构 / UDT | 顶层 `dataTypes` 定义 UDT，成员 `"type": "UDT名"`；只支持常量下标 `DB.计数表[3]`；点号路径 `DB_配方.限位.正向` |

## 硬规则与常见坑

- 只支持西门子 S7-1200 / S7-1500 + TIA Portal；只生成 LAD（不生成 SCL / STL）；仅在 TIA V18 真机验证。
- 写 IR 不写 XML。`JMP` / `JMPN` / `LABEL` / `JMP_LIST` / `SWITCH` 与数组变量下标会被引擎拦住，改用步号状态机 / 常量下标。
- `需求确认` 缺项、`%I`/`%Q` 地址不在 `IO分配`、实际段数超过 `段预算` 1.5 倍 → 引擎 `FAIL` 拒绝生成。
- IEC 定时器 / 计数器（`TON` / `TOF` / `TP` / `TONR` / `CTU` / `CTD` / `CTUD`）不接 `en` / `eno`、必须放支路末尾；实例写成普通全局 DB 成员，如 `"instance": "定时器_DB.T_接通"`（DB 里声明 `T_接通 : TON_TIME`），见 `示例\_指令覆盖\定时器计数器.json`。
- `MC_*`：一个框占一段、一个独立实例 DB，且必须先 `MC_Power` 使能；轴（工艺对象）名字要与 `Axis` 完全一致。`MC_Reset.Restart` 是必需脚。
- `Move` 的脚是 `en / in / out1`；`Eq / Gt / Ge…` 挂母线脚是 `pre`；数学框（`ADD` / `MUL` / `MIN`）要写 `Card`。
- 一个 Q 点只在一段里算完（S5）；纯时间推进全场最多 1 个时基 + 区间比较（S2）；互斥输出用取反线圈（S4）；段数必须能逐段解释（S1）。
- 用到非 `实测` 指令时 `build.ps1` 会打印警告，提醒用户首次上机对账（`工具\collect_instruction.ps1 -In <导出.xml> -Verify` / `-Merge`）。
- 生成的是程序结构，不是安全认证逻辑；急停、互锁、安全回路必须用经认证的安全功能实现，真实设备使用前需人工安全评估。

## 常用命令

| 我要… | 命令（在工具包根目录执行） |
|---|---|
| 环境自检（只读） | `powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\工具\check_env.ps1` |
| IR → XML | `powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\工具\build.ps1 -In .\你的\program.json` |
| 看某段接线 | `powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\工具\render.ps1 -In .\生成输出\你的程序\Main.xml -Seg 5,6` |
| 检查 XML 结构 | `powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\工具\lint.ps1 -In .\生成输出\你的程序` |
| 13 样例回归 | `powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\工具\selftest.ps1` |
| 导入 TIA 并编译 | `powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\工具\deploy.ps1 -OutDir .\生成输出\你的程序 -ProjectPath "D:\测试工程\test.ap18"` |

完成后向用户报告：生成目录与文件、程序段数、`build.ps1` 判据结果；导入前再次确认工程路径。
