# IR 规范 —— 声明式梯形图中间表示

> **这份文档什么时候看**：要写/改 `program.json`、或者引擎报的错你不太确定什么意思时。
>
> 日常写代码看 `AGENTS.md` §2 的速查表就够了；这里是不省略版本的完整字段说明。

---

## 一、为什么要有 IR（而不是直接写 XML）

手写 SimaticML 要同时满足 13 条铁律，而这些铁律**TIA 报错时基本不告诉你哪里错了**
（最典型的是笼统一句「该程序段不符合 LAD 规则」，连第几段都不给）。

IR 的定位：**你只描述"逻辑长什么样"，结构由引擎保证。**

| 你可能写错的东西 | 谁保证 | 引擎怎么保证 |
|---|---|---|
| `UId` 唯一、十进制 | 【引擎自动保证】 | 统一计数器分配 |
| `<Parts>` 按 UId 升序（铁律 5） | 【引擎自动保证】 | 生成后统一归一化排序 |
| 一根线内引用顺序 = Parts 声明顺序（铁律 6） | 【引擎自动保证】 | 同上：声明顺序 = UId 顺序 = 线内顺序，三者合一 |
| 一个源引脚只用在一根线里（铁律 2） | 【引擎自动保证】 | 线按"源"归并，同源多去向合并成一根线多目标 |
| 一段只有一根 `<Powerrail/>`（铁律 3） | 【引擎自动保证】 | 每段固定发一根，目标追加进同一根线 |
| 分叉/汇合的写法 | 【引擎自动保证】 | 分叉 = 一源多目标；汇合 = 多源各自一根线 |
| 没用的引脚要显式标空（铁律 4） | 【引擎自动保证】 | 输出脚与 `:opt` 脚自动补 `OpenCon` |
| 线要按电流方向排（铁律 7） | 【引擎自动保证】 | 逐支路按遍历顺序发射连线 |
| `ID` 全文档唯一（铁律 10） | 【引擎自动保证】 | `CompileUnit ID=X`，子节点 X+1..X+4，段间 +5 |
| 一个 MC 框一个背景 DB（铁律 11） | 【引擎自动保证】 | 同一 `instance` 在块内用两次 → 报错 |
| 一段一个引脚多的块（铁律 8） | 【引擎自动保证】 | 库里 `netLimit` 超了 → 报错 |
| 必需输入脚要接线 | 【引擎自动保证】 | 库里标 `req` 的脚没接 → 报错 |
| 并联分支不能汇总成一个 OR（铁律 9） | ⚠️ **靠你** | 引擎不阻止 `O`；请写成"每条支路各自带线圈"（多写几个 rung） |
| 整块生成不要追加（铁律 13） | ⚠️ **靠你** | 改 IR 重新生成，不要改生成的 XML |

---

## 二、顶层结构

```json
{
  "tags":        { ... },     // 可选：变量表
  "dataBlocks":  [ ... ],     // 可选：全局数据块
  "blocks":      [ ... ]      // 必填：OB / FB / FC
}
```

### 2.1 `tags` —— 变量表（符号名 + 绝对地址 + 注释）

```json
"tags": {
  "tableName": "默认变量表",
  "items": [
    { "name": "启动按钮", "type": "Bool", "address": "%I0.0", "comment": "SB1 启动，常开" },
    { "name": "伺服速度", "type": "Real", "address": "%MD100", "comment": "mm/s，0.1~100" },
    { "name": "轴_1",      "type": "Bool", "address": "%M0.0",  "comment": "占位" }
  ]
}
```

| 字段 | 必填 | 说明 |
|---|---|---|
| `tableName` | | 变量表名。要跟博图里现有的表名一致，否则会新建一张表 |
| `name` | ✅ | 符号名。**程序里所有 `contact`/`operand`/`pins` 都引用这个名字** |
| `type` | ✅ | `Bool` / `Int` / `DInt` / `Real` / `LReal` / `Word` / `Time` / `String` … |
| `address` | ✅ | 绝对地址，如 `%I0.0` / `%Q0.5` / `%M10.0` / `%MD100` |
| `comment` | | 注释。**建议都写**，用户要的就是这个 |

> ⚠️ **工艺对象（TO）轴不需要登记在变量表里**。`轴_1` 这类符号由博图的工艺对象提供，
> 直接在 `pins` 里写 `"Axis": "轴_1"` 即可。
>
> ⚠️ **变量表默认不导入**（`deploy.ps1 -ImportTags skip`）。因为重复导入「默认变量表」
> 不会覆盖，而会追加出 `名字(1)` 这种重复项。新工程可用 `-ImportTags create`。

### 2.2 `dataBlocks` —— 全局数据块

```json
"dataBlocks": [
  {
    "name": "DB_参数", "number": 400,
    "comment": "参数块：监控表里改这里就行，不用改程序。",
    "layout": "Standard",
    "members": [
      { "name": "步号",   "type": "Int",  "start": 0,    "comment": "0 待机 / 20 回零 / 40 走位" },
      { "name": "速度",   "type": "Real", "start": 10.0, "comment": "mm/s" },
      { "name": "运行中", "type": "Bool", "start": false,"comment": "程序自己管" }
    ]
  }
]
```

| 字段 | 必填 | 说明 |
|---|---|---|
| `name` / `number` | ✅ | 块名与块号。**块号别跟工程里已有的撞** |
| `layout` | | `Standard` = 非优化（能绝对寻址，监控表里能看到 `%DB400.DBW…`）；`Optimized` = 优化。默认 `Standard` |
| `comment` | | 块注释 |
| `members[].name` | ✅ | 成员名 |
| `members[].type` | ✅ | 成员类型（数组写【元素】类型）。自定义类型直接写 UDT 名，如 `"UDT_配方"`（见 §2.2.1） |
| `members[].array` | | 数组语法糖 `{ "from": 0, "to": 9 }`（见 §2.2.1） |
| `members[].members` | ⛔ | **只允许出现在顶层 `dataTypes` 里。** 写在这里＝匿名内联结构，引擎会报错（见 §2.2.1） |
| `members[].start` | | 起始值。**建议都给** —— 下载后不用在线改就能跑。⚠ 结构/数组成员的 `start` 暂不支持（见下） |
| `members[].remanence` | | 默认 `NonRetain`（掉电回起始值）。要断电保持写 `Retain` |
| `members[].comment` | | 成员注释 |

> ⚠️ **成员顺序决定偏移量**（`Standard` 布局下）。中途插成员会改变后面所有成员的地址。
>
> ⚠️ 成员注释默认**不写进 XML**（`配置\profile.json` 的 `generate.memberComments`，默认 `false`）。
> 原因：Interface 成员注释的 SimaticML 形式在本机未实测。想开就把那个开关设成 `true`，然后
> 先拿测试工程验一次。

#### 2.2.1 数组 / STRUCT / UDT / 数组下标（欠账 A + G，**已真机 V18 编译通过**）

> ⛔ **嵌套结构必须走【命名 UDT】—— 没有"内联结构"这条路。**
> 真机实测 8 种候选写法：`Datatype="Struct"` 一律编译报
> `A structure without components is not allowed`；连 `Datatype` 都不写则**导入即失败**
> （`Member: 缺少必需的特性"Datatype"`）。所以引擎现在会**直接拦住**匿名结构写法，见下。

##### ① 先定义 UDT（顶层 `dataTypes`）

```json
"dataTypes": [
  { "name": "UDT_限位", "comment": "子结构",
    "members": [
      { "name": "正向", "type": "Bool" },
      { "name": "反向", "type": "Bool" }
    ] },

  { "name": "UDT_配方", "comment": "可以嵌套别的 UDT，也可以放数组",
    "members": [
      { "name": "长度",   "type": "Real" },
      { "name": "速度",   "type": "Real" },
      { "name": "限位",   "type": "UDT_限位" },                             // 嵌套 UDT
      { "name": "计数表", "type": "Int", "array": { "from": 0, "to": 4 } }  // UDT 里也能放数组
    ] }
]
```

- `name` 就是 UDT 名本体（`UDT_配方` → 生成 `UDT_配方.xml`，**不会**再加一层前缀）
- 每个成员都必须有 `type`；`members` 子成员**只在这里合法**
- 生成 `SW.Types.PlcStruct`；`deploy.ps1` 会**最先**导入 UDT（引用它的 DB/块需要它先存在）

##### ② 在 DB / 块接口里引用（`members`）

```json
"members": [
  { "name": "步号", "type": "Int" },

  // 数组：语法糖
  { "name": "计数表", "type": "Int", "array": { "from": 0, "to": 9 } },
  //   → Datatype="Array[0..9] of Int"

  // 数组：也可以直接把完整 Datatype 写进 type（等效，原样透传）
  { "name": "速度表", "type": "Array[1..4] of Real" },

  // 引用 UDT：type 直接写 UDT 名 —— 引擎【自动加转义引号】，不用手写 \"…\"
  { "name": "配方", "type": "UDT_配方" },
  //   → Datatype="&quot;UDT_配方&quot;"

  // 数组装 UDT
  { "name": "工位", "type": "UDT_配方", "array": { "from": 1, "to": 3 } }
  //   → Datatype="Array[1..3] of &quot;UDT_配方&quot;"
]
```

> ⚠️ **别在这里写 `members` 描述结构。** 引擎报错原文：
> `… 用 [子成员] 直接描述了结构，但匿名内联结构【写不出来】：… → 请在 program.json 的
> dataTypes 里定义成 UDT（例如 "name": "UDT_xxx"），然后把这个成员改成 "type": "UDT_xxx"。`
> 若某成员**同时**给了 `type` 和 `members`，只告警并忽略子成员（类型由 `type` 决定）。

##### 真机已证实可用清单（2026-10-09 在 TIA V18 上导入并编译通过）

| 能力 | IR 写法 | 真机结论 |
|---|---|---|
| 基本类型数组 | `"type": "Int", "array": {"from":0,"to":9}` | ✅ |
| UDT 成员 | `"type": "UDT_配方"` | ✅ |
| **数组装 UDT** | `"type": "UDT_配方", "array": {"from":1,"to":3}` | ✅ |
| UDT 里嵌 UDT | `"type": "UDT_限位"` | ✅ |
| **常量下标访问** | `DB.计数表[3]` | ✅ |
| 点号结构路径 | `DB.配方.限位.正向` | ✅ |
| 下标 + 成员混合 | `DB.工位[2].限位.正向` | ✅ |

**写法依据**（不是猜的）：`PLC知识库\09_参考程序\环形检测demo_导出\` 里的
`block_Moons_PN_DB.xml` / `udt_Moons_PN_Input.xml` 是真机 V18 导出，规矩是：

- 数组成员 = `Datatype="Array[0..4] of Int"`，外在形态跟标量成员一样（带 `Remanence` + `Accessibility`）
- **UDT 引用** = `Datatype="&quot;UDT名&quot;"`（**带转义引号**）—— IR 里只写 `"type": "UDT名"`，
  引擎的 `Format-UdtRef` 会自动加引号
- **UDT 本体** = `<SW.Types.PlcStruct>` → `<Interface><Sections><Section Name="None">`，
  里面每个成员是**完整形态**（`<AttributeList>` 四连 + `<Comment>`），
  实样见导入成功的 `UDT_配方.xml`

##### 数组下标访问（**只支持常量下标**）

```json
{ "move": { "from": 7, "to": "DB_数组结构.计数表[3]", "type": "Int" } }
{ "contact": "DB_数组结构.工位[2].到位" }
{ "compare": { "op": "Ge", "type": "Int", "a": "DB_数组结构.工位[2].计数", "b": 5 } }
```

生成的是（与真机导出一致）：

```xml
<Component Name="计数表" AccessModifier="Array">
  <Access Scope="LiteralConstant">
    <Constant><ConstantType>DInt</ConstantType><ConstantValue>3</ConstantValue></Constant>
  </Access>
</Component>
```

⚠️ **下标只能是常量整数。** 写变量（`计数表[序号]`）引擎会**明确报错**，不会猜 ——
真机导出的 71 处数组访问**全是常量下标**，变量下标的写法在本工具包里没有依据。
需要变量下标时，用「常量下标 + 比较/状态机」展开，或先在真机采一份写法。

⚠️ 结构/数组成员的 `start` 起始值**暂不支持**（结构起始值在 SimaticML 里是整块字面量，
本工具包没有对账样例），写了会被告警并忽略。

> ✅ **UDT 生成已实现并真机验证**（欠账 G 完成）：`dataTypes` → `SW.Types.PlcStruct`，
> `deploy.ps1` 里**最先**导入。2026-10-09 在 TIA V18 上实测：
> `UDT_IMPORT OK UDT_限位 / UDT_配方` → `DB_IMPORT OK` → `BLOCK_IMPORT OK Main` →
> `TAGS_IMPORT OK` → **`[final] STATE=Success ERRORS=0 WARNINGS=0`**。
> 可跑的样例：`示例\_引擎自检\数组结构.json`。


### 2.3 `blocks` —— OB / FB / FC

```json
{
  "name": "Main", "type": "OB", "number": 1,
  "secondaryType": "ProgramCycle",
  "comment": "块注释",
  "networks": [ ... ]
}
```

| 字段 | 适用 | 说明 |
|---|---|---|
| `type` | ✅ | `OB` / `FB` / `FC` |
| `secondaryType` | OB | `ProgramCycle`(OB1) / `Startup`(OB100) / `TimeDelay` / `CyclicInterrupt` … 默认 `ProgramCycle` |
| `interface` | FB/FC | 见 §2.4 |
| `networks` | ✅ | 程序段数组 |

### 2.4 `interface` —— FB/FC 的接口

```json
"interface": {
  "input":    [ { "name": "使能",   "type": "Bool", "comment": "上升沿触发" } ],
  "output":   [ { "name": "完成",   "type": "Bool", "comment": "" } ],
  "inOut":    [ { "name": "数据",   "type": "Real", "comment": "" } ],
  "static":   [ { "name": "内部步号","type": "Int", "start": 0, "comment": "FB 内部状态" } ],
  "temp":     [ { "name": "临时1",  "type": "Bool", "comment": "" } ],
  "constant": [ { "name": "上限",   "type": "Int",  "start": 100, "comment": "" } ],
  "return"   : [ { "name": "结果",  "type": "Int",  "comment": "FC 的返回值" } ]
}
```

接口成员一旦声明，就能在 `networks` 里直接用 `"块名.成员名"` 引用（引擎会在符号类型表里登记它们）。

> ⚠️ **各块类型写到 XML 里的接口段清单**：
> - `OB`：`Input`（含 `Initial_Call`/`Remanence`）、`Temp`、`Constant` —— **实测确认**
> - `FB`：`Input`、`Output`、`InOut`、`Static`、`Temp`、`Constant`
> - `FC`：`Input`、`Output`、`InOut`、`Temp`、`Constant`、`Return`
>
> FB/FC 那两行**未在本机实测**。若导入报接口相关错误，用
> `配置\profile.json` → `blocks.sections.FB` / `.FC` 覆盖，例如：
> ```json
> "blocks": { "sections": { "FB": ["Input","Output","InOut","Static","Temp","Constant"] } }
> ```

---

## 三、程序段（network）与支路（rung）

```json
{
  "title": "伺服往正方向走 10",
  "comment": "步号=40 → 伺服相对走「伺服步长」。改这个数就改步长；填负数就反向。",
  "rungs": [
    {
      "series": [ 节点, 节点, ... ],
      "coils":  [ 末端... ]
    }
  ]
}
```

一个 `rung` = 梯级图里**一条从左母线到右端**的通路：

```
电源轨 →  series[0] → series[1] → … → ┬→ coils[0]
                                        └→ coils[1]
```

- `series`：串联节点，按电流方向从左到右。
- `coils`：这一路末端接什么。可以是**线圈**，也可以是**节点**（表示与其它末端并联）。

> **一个 network 可以有多条 rung**（多条并联的独立通路）。
> 原工程第 7 段就是 2 条 rung，第 11 段是 3 条 rung。

---

## 四、节点详解

### 4.1 `contact` —— 触点

```json
{ "contact": "DB_参数.开始" }
{ "contact": "停止按钮", "negated": true }
{ "contact": "计数脉冲", "edge": "P", "edgeBit": "计数沿" }
{ "contact": "计数脉冲", "edge": "N", "edgeBit": "计数沿" }
```

| 字段 | 说明 |
|---|---|
| `contact` | ✅ 符号名（可以是 `DB.成员` 形式，也可以带层级如 `A.B.C`） |
| `negated` | `true` = 常闭（生成 `<Negated Name="operand"/>`，**不是** `NContact`） |
| `edge` | `"P"` 上升沿 / `"N"` 下降沿 |
| `edgeBit` | 边沿存储位符号名。**用 `edge` 时必填** —— 它只是个"上一周期的值"的存储位，随便给个 Bool 变量即可 |

> 用 `edge` 时引擎生成 `PContact`/`NContact`，三根线分别是：电源轨→`pre`、
> 被检测变量→`operand`、存储位→`bit`。

### 4.2 `compare` —— 比较（语法糖）

```json
{ "compare": { "op": "Eq", "type": "Int",  "a": "DB_参数.步号", "b": 40 } }
{ "compare": { "op": "Ge", "type": "Real", "a": "DB_参数.位置", "b": 0.0 } }
{ "compare": { "op": "Lt", "type": "Int",  "a": "计数", "b": "上限" } }
```

| 字段 | 说明 |
|---|---|
| `op` | `Eq` `Ne` `Gt` `Ge` `Lt` `Le`，也接受 `==` `=` `<>` `!=` `>` `>=` `<` `<=` |
| `type` | 被比较操作数的类型。**不写则从符号类型表推**（推不出来按 `Int` 并告警） |
| `a` / `b` | 操作数。字符串 = 符号名；数字 = 字面量（按 `type` 生成常量） |

引擎会自动：
- 写 `<TemplateValue Name="SrcType" Type="Type">Int</TemplateValue>`
- 把上游功率接到 `pre`（比较框挂母线的是 `pre`，**不是** `en`）
- `a`→`in1`、`b`→`in2`，`out` 作为向下游的功率输出
- 检查 `a`/`b` 的类型是否可比（不一致报错）

### 4.3 `move` —— 赋值（语法糖）

```json
{ "move": { "from": "DB_参数.速度", "to": "DB_参数.目标速度", "type": "Real" } }
{ "move": { "from": 20, "to": "DB_参数.步号", "type": "Int" } }
```

| 字段 | 说明 |
|---|---|
| `from` | 源，可以是符号名或字面量 |
| `to` | ✅ **必须是符号名**（不能是常量） |
| `type` | 字面量的类型。`from` 是符号时可不写（从符号表推） |

生成 `<Part Name="Move">` + `Card=1`；`eno` 没被下游用到时引擎自动加 `DisabledENO="true"`。

> ⚠️ Move 的**输出脚叫 `out1`**（不是 `out`）—— 引擎知道，你不用管。

### 4.4 `parallel` —— 并联分支

```json
{
  "series": [
    {
      "parallel": [
        [ { "contact": "左限位" } ],
        [ { "contact": "右限位" } ]
      ]
    },
    { "contact": "急停", "negated": true }
  ],
  "coils": [ { "operand": "报警", "type": "normal" } ]
}
```

表示 `(左限位 或 右限位) 且 非急停 → 报警`。

引擎的接线方式（与 TIA 一致）：
- **分叉**（上游 → 两条支路的第一个节点）：**一根线带多个目标**
- **汇合**（两条支路 → 下游同一个节点）：**各自一根线指向同一个目标**

> ⚠️ **铁律 9 的对比**：上面这种"并联条件汇到一个线圈"是**合法**的。
> 但**并联的报警分支不能汇总成一个 `O` 再驱动一个线圈** —— 那种写法会被 TIA 拒绝
> （证据：`参考\报错标本\A_级联OR(原样).xml` 被拒 vs `B_四独立分支.xml` 通过）。
> 正解是**每条支路各自带一个线圈**，也就是写成多条 rung：
> ```json
> "rungs": [
>   { "series": [ { "contact": "左限位" } ], "coils": [ { "operand": "报警", "type": "S" } ] },
>   { "series": [ { "contact": "右限位" } ], "coils": [ { "operand": "报警", "type": "S" } ] }
> ]
> ```

### 4.5 `box` —— 任意指令框

```json
{
  "box": "MC_MoveRelative",
  "instance": "伺服_走_DB",
  "pins": {
    "Axis": "轴_1",
    "Distance": "DB_参数.伺服步长",
    "Velocity": "DB_参数.伺服速度",
    "Execute": "<rail>"
  },
  "outs": { "Done": "DB_参数.走完" },
  "types": { "SrcType": "Real" },
  "use": "Execute"
}
```

| 字段 | 说明 |
|---|---|
| `box` | ✅ 指令名（要在指令库里，见 `指令库说明.md`） |
| `instance` | 背景 DB 名。库里 `kind: "fb"` 时**必填**；`fc` 时不要写 |
| `pins` | 引脚 → 值。值可以是：符号名字符串 / 数字 / `true`/`false` / `{"lit":值,"type":"Int"}` / `{"open":true}`（显式标空） |
| `outs` | 引脚 → 符号名（输出接到某个变量） |
| `types` | 覆盖 TemplateValue。一般不用写，引擎会推 |
| `use` | 覆盖"串联条件接到哪个脚"。一般不用写 |

**引擎自动做的事**（帮你省掉最容易错的部分）：

1. **决定串联条件接到哪个脚** —— 指令库里 `chain.use`：
   - `MC_*` → 接 `Execute`
   - `TON`/`TOF`/`TP`/`TONR` → 接 `IN`
   - `CTU` → 接 `CU`，`CTD` → 接 `CD`
   - 普通功能框（`Move`/`ADD`/`SHL`…）和比较器 → 接 `en`/`pre`
2. **条件接到非电源脚时，自动把 `en`/`pre` 挂到电源轨**
   （所以 `MC_Power` 的 `Enable` 来自条件时，`en` 自动接母线 —— 与原工程一致）
3. **没接的输出脚、以及库里标 `:opt` 的输入脚，自动补 `<OpenCon>` 占位**
4. **写 `Version`**（从 `配置\profile.json` 的 `instructionVersion` 取）
5. **FB 自动加 `<Instance>`**
6. **`eno` 没被下游用到时自动加 `DisabledENO="true"`**
7. **校验**：指令名在不在库、引脚名对不对（不对会列出可用引脚）、必需脚接没接、
   同一 `instance` 有没有用两次、`netLimit` 超没超

**`"Execute": "<rail>"` 是什么意思**：让这个脚直接接电源轨（不串条件）。
也可以把整个 `use` 写成 `"<rail>"`。

### 4.6 节点顺序即电流顺序

`series` 里节点的**书写顺序就是电流方向**，也是引擎发射连线的顺序。
所以不要为了"好读"重排节点。

---

## 五、完整例子

### 5.1 定时器 + 计数器

```json
{
  "title": "启动延时 3 秒后开始计数",
  "comment": "TON 的串联条件自动接到 IN，en 自动挂母线。PT 用 Time 字面量。",
  "rungs": [
    {
      "series": [
        { "contact": "启动按钮" },
        {
          "box": "TON", "instance": "启动延时_DB",
          "pins": { "PT": { "lit": "T#3S", "type": "Time" } },
          "outs": { "Q": "延时到", "ET": "已延时" }
        },
        {
          "box": "CTU", "instance": "计数_DB",
          "pins": { "R": "复位按钮", "PV": 100 },
          "outs": { "Q": "计数到", "CV": "当前计数" }
        }
      ],
      "coils": []
    }
  ]
}
```

> 注意：`TON` 的 `Q` 是输出，`CTU` 的 `CU` 是它的串联输入脚。
> 这里 `TON` 通过 `eno` 继续往下传（因为后面还有 `CTU`），所以不会加 `DisabledENO`。

### 5.2 状态机（步号推进）

```json
{
  "title": "动作走完 → 下一步",
  "comment": "⚠ 每条支路各自带一个 Move（铁律 9）。",
  "rungs": [
    {
      "series": [
        { "compare": { "op": "Eq", "type": "Int", "a": "DB_循环.步号", "b": 40 } },
        { "contact": "伺服_走_DB.Done" },
        { "move": { "from": 50, "to": "DB_循环.步号", "type": "Int" } }
      ],
      "coils": []
    },
    {
      "series": [
        { "compare": { "op": "Eq", "type": "Int", "a": "DB_循环.步号", "b": 50 } },
        { "contact": "步进_走下_DB.Done" },
        { "move": { "from": 60, "to": "DB_循环.步号", "type": "Int" } }
      ],
      "coils": []
    }
  ]
}
```

### 5.3 线圈与赋值并联

```json
{
  "title": "回原点完成 → 待机",
  "rungs": [
    {
      "series": [
        { "compare": { "op": "Eq", "type": "Int", "a": "DB_循环.步号", "b": 90 } },
        { "contact": "伺服_回原点_DB.Done" }
      ],
      "coils": [
        { "operand": "DB_循环.运行中", "type": "R" },
        { "move": { "from": 0, "to": "DB_循环.步号", "type": "Int" } }
      ]
    }
  ]
}
```

生成结果：触点输出 → 一根线带两个目标（`RCoil.in` 和 `Move.en`），与当年的手工写法一致。

### 5.4 一个自定义 FB

```json
{
  "name": "FB_单轴步进", "type": "FB", "number": 100,
  "comment": "把一个轴的一步动作封成一个可复用块。",
  "interface": {
    "input":  [
      { "name": "执行",   "type": "Bool", "comment": "上升沿触发走一步" },
      { "name": "目标位置","type": "Real", "comment": "绝对坐标 mm" }
    ],
    "output": [ { "name": "完成", "type": "Bool", "comment": "" } ],
    "inOut":  [ { "name": "轴",   "type": "Int",  "comment": "占位：真身是工艺对象" } ],
    "static": [ { "name": "实例DB", "type": "Int", "start": 0, "comment": "内部背景 DB 编号占位" } ]
  },
  "networks": [
    {
      "title": "绝对定位",
      "comment": "串联条件自动驱动 Execute。",
      "rungs": [
        {
          "series": [
            { "contact": "执行" },
            {
              "box": "MC_MoveAbsolute", "instance": "本块_走位_DB",
              "pins": { "Axis": "轴", "Position": "目标位置", "Velocity": 20.0 },
              "outs": { "Done": "完成" }
            }
          ],
          "coils": []
        }
      ]
    }
  ]
}
```

> ⚠️ 上面 `interface` 里 `inOut.轴` 写 `Int` 只是为了演示格式 —— 真要用工艺对象，
> 应该用 `TO_PositioningAxis` 之类的类型名，或者干脆把轴符号写死在 `pins` 里。
> FB/FC 的接口段清单**未在本机实测**，第一次用请拿测试工程验。

---

## 六、引擎的错误信息怎么看

引擎的报错都带**第几段 + 段标题**，而且**一轮把所有错都报出来**（不会遇到第一个错就停）。

```
--- 错误 (4) ---
  X 第 5 段「走位」：指令 'MC_MoveRelative' 的必需引脚 'Distance' 没接线。
     → 在 box 的 "pins" 里给它一个值，或把库里的该脚标成 ':opt'
  X 第 5 段「走位」：指令 'MC_MoveRelative' 没有引脚 'Distans'（拼错了？还是库里漏了？）。
     该指令可用引脚：en, Axis, Execute, Distance, Velocity, Done, Busy, ...
  X 块 'Main'：背景 DB '公用的_DB' 在第 2 段和第 3 段被调用了两次。（铁律 11）
  X 第 6 段「判断」：比较两边类型不一致（Int vs Real），会编译报错
```

常见错因 → 改法：

| 报错关键词 | 改法 |
|---|---|
| `指令库里没有 'X'` | 指令名拼错，或要按 `AGENTS.md` §5 采集后补进指令库。报错里会说明指令库是三层合并的 |
| `引擎【暂不支持生成】` | 用到 `JMP`/`JMPN`/`LABEL`/`JMP_LIST`/`SWITCH` —— 这几条没有真机导出可对照，引擎**拒绝凭空生成**。报错里带了一次就能采到的配方；在此之前用「步号 + 比较」状态机代替（见 `交接说明` §0.5） |
| `【有前置条件，不做会编译不过】` | **这不是错误，是提醒**。这条指令要先做组态（建工艺对象 / 组态连接 / 要硬件标识符…）。照提示做完就能编译。查表：`引擎\lib\prerequisites.json` |
| `必需引脚 'X' 没接线` | 在 `pins` 里补上；若该脚确实可以空，把库里那条改成 `:opt` |
| `没有引脚 'X'` | 拼错了 —— 报错里已列出全部可用引脚 |
| `不传递功率，只能放在串联支路的最后` | `MC_*` 这类框后面不能再串节点；把它移到 `series` 末尾 |
| `出现了 N 次，但一段最多只能放 1 个` | 拆到不同程序段（铁律 8） |
| `背景 DB 'X' 被调用了两次` | 给每一处调用各建一个背景 DB（铁律 11） |
| `比较两边类型不一致` | 统一两侧操作数类型，或写对 `type` |
| `TemplateValue 'X' 推不出值` | 报错里会列出"库里已知类型的脚"和该怎么办。最省事：在 box 里加 `"types": { "X": "Int" }`；或把用到的符号先登记进 `tags`/`dataBlocks`，引擎就能自动推 |
| `array 要同时给 from 和 to` | 数组语法糖写全：`{ "from": 0, "to": 9 }` |
| `成员 'X' 是数组但没给元素类型` | 数组必须写【元素】类型：`"type": "Int"`；元素是自定义结构就写 UDT 名 |
| `成员 'X' 缺 type` | 每个成员都必须有 `type`。**别用 `members` 描述结构** —— 匿名内联结构写不出来，见 §2.2.1 |
| `成员 'X' 用 [子成员] 直接描述了结构，但匿名内联结构【写不出来】` | 把结构定义搬到顶层 `dataTypes`，成员改成 `"type": "UDT_xxx"`，见 §2.2.1 |
| `下标 'X' 不是常量整数` | 数组下标只支持常量。用常量下标 + 比较/状态机展开，或先在真机采一份变量下标的写法 |
| `成员 'X' 既有 type 又有子成员 —— 子成员定义被忽略`（**告警**，不报错） | 矛盾写法：类型由 `type` 决定，子成员没有意义。删掉 `members`，或改成真正的 UDT 引用 |

---

## 七、生成输出长什么样

`build.ps1` 会在 `生成输出\<程序名>\` 下产出：

| 文件 | 内容 |
|---|---|
| `<块名>.xml` | 每个 OB/FB/FC 一个块 XML |
| `<DB名>.xml` | 每个全局数据块 |
| `tags_<表名>.xml` | 变量表 |
| `_manifest.json` | 清单：生成了哪些文件、需要哪些背景 DB（`deploy.ps1` 靠它干活） |

**不要手动改这些 XML** —— 改 IR 重新生成（铁律 13）。
想看生成得对不对：`render.ps1 -In <块名>.xml`。
