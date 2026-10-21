# 待解决：含 IEC 定时器（TON）的 XML 导不进博图

> ## ✅ 已解决（2026-10-10，真机 TIA V18 复验通过）
>
> **结论：TON/TOF/TP/TONR/CTU/CTD/CTUD 七条全部可用 —— 导入 + 编译 `0 错误 0 警告`。**
>
> **真因不是 TIA，是引擎：`en` 脚不能接电源轨。**
>
> 引擎的规则是"`chain.in` 自动挂电源轨"（`MC_*` 靠它把 `en` 挂上母线，实测没问题），
> 但**IEC 定时器/计数器的 `en` 脚一旦接线，TIA 就报**：
>
> ```
> UId 为 24 的元素产生以下错误消息：当前使用的 CPU 或库版本不支持块"TON"。
> ```
>
> —— 这句报错完全看不出根因（所以被误判了 9 个月、还写成"TIA 侧限制"）。
>
> ### 证据链（都在本机 TIA V18 上跑过）
>
> | # | 实验 | 结果 |
> |---|---|---|
> | 1 | 把真机 V18 导出的 `block_Moons_PN.xml`（含 **4 个 TON**，多实例 `Ton : Array[0..4] of IEC_TIMER`）导进**新建的干净工程** | ✅ 导入 OK + 编译 **0 错 0 警** ⇒ **TON 本来就能导入** |
> | 2 | 同一个实验里，`block_Moons_PN.xml` 的 TON **没有任何 en/eno 连线** | ← 这是关键差异 |
> | 3 | 把 `LAD_计时测试.xml` 里唯一那根 `<Wire><Powerrail/><NameCon UId=22 Name=in/><NameCon UId=24 Name=en/></Wire>` 中的 **`TON.en` 去掉**（其余一字不改） | ✅ **导入 OK + 编译 0 错 0 警** |
> | 4 | 只补 `Version="1.0"` / 补 `<Sections>` 展开 / 补 AttributeList（对照 Moons_PN 的成员形态） | ❌ 全部无效 ⇒ 与"库版本号"无关 |
> | 5 | 换 CPU 型号 1214C V4.6 / 1215C V4.4、换工程 | 结论与 CPU/工程无关 |
>
> ### 修了什么
>
> | 位置 | 改动 |
> |---|---|
> | `引擎\lib\instructions.json` | `TON` / `TOF` / `TP` / `TONR` / `CTU` / `CTD` / `CTUD`：**删掉 `en`/`eno` 两个脚**，`chain` 改成 `{ "in": "", "out": "", "use": "IN"\|"CU"\|"CD" }`（=不接电源轨、不传功率、放支路末尾） |
> | `引擎\ladc.ps1` | ① `instance` 支持**点号路径** `"定时器_DB.T1"` → 生成两个 `<Component>`；② `chain` 里的引脚名按 `pins` 里的真名**纠正大小写**（`-ceq`，见下）；③ `Card` 计算把 `chain.use` 算进去 |
> | `引擎\lib\prerequisites.json` | 原来那条"定时器导不进、请手工放置"的警告**删掉**，改成"怎么用"的两步说明 |
>
> ### 怎么用（`示例\_指令覆盖\定时器计数器.json`，真机 0 错 0 警）
>
> 定时器的**单实例背景 DB 是系统块**（`Openness` 建不出来，这一点原文档说得对），
> 但**不需要**它：把实例声明在一只**普通全局 DB** 里就行。
>
> ```json
> "dataBlocks": [ { "name": "定时器_DB", "number": 400, "members": [
>     { "name": "T_接通", "type": "TON_TIME" },
>     { "name": "C_加",   "type": "CTU_INT"  } ] } ],
> ...
> { "box": "TON", "instance": "定时器_DB.T_接通", "pins": { "PT": "预设时间" }, "outs": { "Q": "计时到" } }
> ```
>
> 实例类型：`TON_TIME` / `TOF_TIME` / `TP_TIME` / `TONR_TIME` / `CTU_INT` / `CTD_INT` / `CTUD_INT`
> （`_INT` 可换成 `_DINT` / `_USINT` / …，与 `PV` 脚的类型对应）。
>
> ### 顺手修掉的另一个真 bug：引脚名大小写比较
>
> `引擎\ladc.ps1` 里判断"`chain.use` 是不是等于 `chain.in`"用的是 `-eq`，
> 而 **PowerShell 的 `-eq` 对字符串大小写不敏感** —— 于是 `'EN' -eq 'en'` 为真。
> 指令 `RTM` 同时有 `en` 和 `EN` 两个脚，被这条坑得"必需引脚 EN 没接线"、**完全不可用**。
> 已改成 `-ceq`，并在 `chain` 与 `pins` 之间加了"按真名纠正大小写"的一步（手册层有 `REQ` vs `req` 这类噪声）。
>
> ### 替代方案还需要吗
>
> 不需要了。「CPU 时钟存储器位 + ADD 加法计数」（`十字交通灯`）仍然是**可用**的做法，
> 但它不再是"因为定时器导不进"的被迫选择 —— 只是另一种实现风格。
>
> ---
>
> 下面是**原始（已被推翻）的交接记录**，保留下来是为了让后人看到"哪里想错了"。
> **别再照着它下结论。**

> **这份文档是给"下一个接手这个问题的 AI"看的。**
> 写于 2026-10-10。**请先读完"已排除"那一节，不要重复我们已经做过的实验。**
>
> 相关：`进度存档.md` §2.7（原始结论）/ §2.8（替代方案已跑通）、`AGENTS.md` §4、`引擎\lib\prerequisites.json` 第一条。

---

## 1. 问题一句话

**用 Openness 把一个含 `<Part Name="TON">` 的 SimaticML 块导入 TIA V18 工程，一律被拒绝。**

```
Cannot create the 'SW.Blocks.CompileUnit' object with Simatic ML ID '28' at line number 152 at line position 8.
Error when calling method 'Create' of type 'Siemens.Engineering.SW.Blocks.CompileUnitComposition'.
No import will be performed. UId 为 7 的元素产生以下错误消息：当前使用的 CPU 或库版本不支持块"TON"。
```

**最关键的一条证据**：**连 TIA 自己导出的含 TON 的块，都导不进任何工程。**（见 §3.6）

---

## 2. 环境（都是实测过的，不是推测）

| 项 | 值 |
|---|---|
| TIA | TIA Portal **V18**，装在 `D:\TIA_V18\Portal V18` |
| 宿主 | Windows + **Windows PowerShell 5.1**（⚠ 必须用 `powershell.exe`，**不能用 `pwsh`** —— pwsh 不在 Openness 白名单，`GetProcesses()` 静默返回空） |
| 账号 | 在 `Siemens TIA Openness Alias` 组 |
| 测试工程 A | `D:\DSH-project\项目2\项目2.ap18` —— CPU **`6ES7 214-1AG40-0XB0` / V4.6**（1214C） |
| 测试工程 B | `D:\DSH-project\伺服和步进控制_V18` 的副本 —— CPU **`6ES7 215-1AG40-0XB0` / V4.4**（1215C） |
| 导入 API | `plc.BlockGroup.Blocks.Import(FileInfo, ImportOptions.Override)` |

**注：`ImportOptions.None` 还没试过**（见 §5 线索 6）。

---

## 3. 已经做过的实验（**全部失败**，请勿重复）

### 3.1 `Version="1.0"` + 工程里确实有 IEC 定时器库

从真机导出抄来的 `Version="1.0"`。工程里**手工拖过 TON**，编译输出里能看到系统块：

```
Path=System blocks → Path=Program resources
  Description=Block was successfully compiled. | Path=IEC_Timer_0_DB (DB1)
```

→ **仍报「当前使用的 CPU 或库版本不支持块 TON」**。

### 3.2 版本扫描（逐个 `Version` 试，共 15 个）

| 试的 Version | 结果 |
|---|---|
| `1.0` | 「版本存在，但 CPU/库不支持」 |
| `1.1` `1.2` `1.3` `1.4` `1.5` `1.6` | `Cannot find an instruction with name 'TON' and version 'X'`（**该版本不存在**） |
| `2.0` `3.0` `4.0` `5.0` `6.0` `7.0` `8.0` `10.0` | 同上（不存在） |
| **不写 Version** | 「CPU/库不支持」 |

⇒ **这台机器上 TON 只有 `1.0` 一个版本，而它被判定为"CPU 不支持"。**

> ⚠ **扫描时踩过的坑（务必注意）**：扫描脚本的"还原版本号"发生在最后一次 `build` **之后**，
> 导致生成产物里残留了扫描用的最后一个版本（`Version="1.6"`）——
> 后面几次部署其实都在用一个**伪造的版本号**，报错也因此变成
> `Cannot find an instruction ... version '10.0'`。**扫完版本必须重新生成一次产物。**

### 3.3 补齐 TemplateValue（报了不同的错，说明这一步是有效的，但仍未通过）

真机导出的 TON 长这样（`_归档\模拟模块_中间导出\模拟模块_梯形图_导出\LAD_计时测试.xml`）：

```xml
<Part Name="TON" Version="1.0" UId="24">
  <Instance Scope="LocalVariable" UId="25"><Component Name="T1" /></Instance>
  <TemplateValue Name="time_type" Type="Type">Time</TemplateValue>
</Part>
```

我们照抄后，报错依次推进（每一步都有价值，但最后仍卡在"不支持块 TON"）：

| 现象 | TIA 报错 | 是否已解决 |
|---|---|---|
| 缺 `time_type` | `The value 'T#1S' cannot be set for the parameter of the type 'Time'` | ✅ 已解决（补 `time_type`；且 `Time` 常量要用 `Scope="TypedConstant"` 且**不带** `ConstantType`） |
| 带 `DisabledENO="true"` | `ENO cannot be deactivated for the 'TON' instruction` | ✅ 已解决（去掉 `DisabledENO`） |
| `<Part>` 子元素顺序 | `元素 "Part" 的子元素 "Instance" 无效。应为: TemplateValue, AutomaticTyped, ...` | ✅ 已解决（**`Instance` 必须排在 `TemplateValue` 之前**） |
| 全部补齐后 | **「当前使用的 CPU 或库版本不支持块 TON」** | ❌ **未解决** |

### 3.4 实例改成 FB 静态成员（`Scope="LocalVariable"`）

照真机导出把 6 个定时器做成 FB 的静态成员（接口里 `T1 : TON_TIME`），
实例写 `<Instance Scope="LocalVariable"><Component Name="T1" /></Instance>`。

→ **同一报错。**

### 3.5 换 CPU 型号

1214C V4.6 → **1215C V4.4**（另一个工程的副本，headless 打开）。
→ **同一报错。** ⇒ 不是 CPU 型号/固件的问题。

### 3.6 ⭐ **把 TIA 自己导出的块原样导回** —— 关键否定实验

`_归档\模拟模块_中间导出\模拟模块_梯形图_导出\LAD_计时测试.xml` 是 **TIA V18 在这个机器上
从 `模拟模块` 工程（CPU `6ES7 215-1AG40-0XB0`/V4.6，同为 S7-1200）导出的**，
里面有一个 `TON`（UId 24）。

把它**原样**导入：

```
UId 为 24 的元素产生以下错误消息：当前使用的 CPU 或库版本不支持块"TON"。
```

⇒ **TIA 导不进自己导出的东西。** 这一条基本排除了"我们的 XML 写法有问题"。

### 3.7 SCL 引导块（试图把库引进工程）

`_归档\模拟模块_中间导出\模拟模块_梯形图_导出\SCL源\引导_定时器.scl`
（前人的产物，注释原话：*"这个块只是为了让博图把 IEC 定时器指令库引入项目"*）：

```scl
FUNCTION_BLOCK "FB_引定时器库"
VERSION : 0.1
   VAR 使能 : Bool;  T1 : TON_TIME;  END_VAR
BEGIN
	#T1(IN := #使能, PT := #T1S);
END_FUNCTION_BLOCK
```

把它（编译后的 `EX_FB_引定时器库.xml`）导进工程 → **导入成功，`STATE=Success ERRORS=0`**。
→ **但对 TON 的 XML 导入毫无帮助**，仍报"不支持块 TON"。
⇒ "声明一个 `TON_TIME` 变量" ≠ "把 TON 指令装进工程"。

### 3.8 命名空间 / 结构比对

真机导出与引擎生成的 XML：

- `<Engineering version="V18" />` —— 一致
- `xmlns` 集合 —— **完全一致**（`.../Openness/SW/Interface/v5` + `.../Openness/SW/NetworkSource/FlgNet/v4`）
- TON 部件逐字段 —— **一致**（见 §3.3 的表）

⇒ 不是命名空间/版本声明的问题。

### 3.9 顺带确认的两条"系统块"事实（有 API 原文依据）

1. **定时器的背景 DB 是【系统块】**，只能用文档 p518 的 API 枚举到：
   `plc.BlockGroup.SystemBlockGroups → .Groups("程序资源") → .Blocks`
   （普通 `plc.BlockGroup.Blocks` **看不到**它）
2. **系统块组合是只读的** —— API 原话：
   ```
   'Create' is not supported by type 'Siemens.Engineering.SW.Blocks.PlcBlockComposition'.
   'Blocks' is a read-only attribute of type 'Siemens.Engineering.SW.Blocks.PlcSystemBlockGroup'.
   ```
   ⇒ **脚本永远创建不出定时器的背景 DB。**
3. `CreateInstanceDB(name, isAutoNumber, number, instanceOfName)` 的第 4 个参数是
   「它作为哪个 **FB** 的实例」（文档 p1081/1082 的示例全是**用户块**）。
   对系统库类型无效：`TON` 和 `TON_TIME` 都报 `Block does not exist`。

   > ### 📌 2026-10-21 复现 + 补强（结论不变，证据更硬）
   >
   > 有人看到 Openness 手册 p1081/1082 有 `CreateInstanceDB`，怀疑上面这条是错的。
   > 于是用 `_lab\probe_ton_instancedb.ps1` 在 `_lab\canvas\canvas\canvas.ap18` 上
   > **无界面打开、不保存**跑了一遍，结果：
   >
   > | 父块名 | 结果 |
   > |---|---|
   > | `'TON'` / `'TOF'` / `'CTU'` | ✘ `Block 'TON' does not exist at the object with UID ''` |
   > | **`'IEC_TIMER'`**（TON 的**真正类型名**） | ✘ **`DataBlockCreationNotAllowedException`：`For 'IEC_TIMER', no instance DB can be created.`** |
   > | 用户 FB `'Moons_PN'`（**对照组**） | ✔ **成功** |
   >
   > **关键在第 2 行和第 3 行**：
   > - `Block does not exist` 只是因为 `TON` 不是工程里的块类型名 —— 别被它误导成"名字写错了"；
   > - 换成真正的类型名 `IEC_TIMER` 后，TIA 抛的是**专用的"不允许建"异常**（`DataBlockCreationNotAllowedException`），
   >   这是**语义层面的拒绝**，不是找不到；
   > - 同一工程、同一个 API，给用户 FB 建就成功 ⇒ **API 本身没问题，限制确实在系统块**。
   >
   > 所以 §3.5 第 2 条（系统块组合只读）和本条的结论**都成立**，做法照旧：
   > 在**普通全局 DB** 里声明 `TON_TIME` 成员当实例用。
   >
   > ⚠ 副作用：无界面打开工程会刷新 TIA 自己的索引缓存（`IM\SearchIndex\*`、`AdditionalFiles\PLCM\*`），
   > 但**真实程序数据 `System\PEData.plf` 未被改动**，`.ap18` 大小/mtime 也不变。

---

## 4. 已经排除的可能（结论汇总）

| 可能性 | 排除依据 |
|---|---|
| 我们的 XML 结构/命名空间写错了 | §3.6：TIA 自己的导出也导不进 |
| CPU 型号 / 固件 | §3.5：1214C V4.6 与 1215C V4.4 都失败 |
| 具体某个工程 | 三个不同工程都失败 |
| `Version` 号不对 | §3.2：15 个版本全试过；不写 Version 也失败 |
| 缺 TemplateValue | §3.3：补齐后报错推进，但最后仍卡住 |
| `<Instance>` 作用域 / 实例 DB 不存在 | §3.4：`GlobalVariable` 与 `LocalVariable` 都试过 |
| 子元素顺序 | §3.3：已按真机导出调正 |
| `DisabledENO` | §3.3：已去掉 |
| "工程里没有 IEC 定时器库" | §3.1：手工拖过 TON、系统块在场，仍失败 |
| "声明 `TON_TIME` 变量就能引库" | §3.7：导入成功但没用 |

> **用户的判断（2026-10-10）**：*"肯定不是人家工程库的原因"*。请把注意力放在
> **导入 API / 指令库版本解析机制**上，而不是工程侧。

---

## 5. 还没试过的方向（**给下一个 AI 的线索**）

按我的优先级排序：

1. **⭐ 让手工拖出来的 TON 编译得干净，然后导出它对账。**
   现有证据里，用户在 GUI 里拖出来的 TON 所在块是**编译不一致**的：
   ```
   Path=块_1 (FC1) | State=Error
     Description=Invalid character '_bool_in_'. | Path=1
     Description=Invalid character '_time_in_'. | Path=2
   ```
   而"不一致的块不允许导出"（`Inconsistent blocks and PLC data types (UDT) cannot be exported.`）
   ⇒ 所以一直没能拿到**这台机器、这个 CPU、这个 TIA 版本**上手工 TON 的权威 XML。
   **把那个 TON 接好线（IN 接一个 Bool、PT 接 T#1S）让它编译 0 错，再导出**，
   然后逐字段和 `LAD_计时测试.xml` 对比 —— 很可能还有第二个差异是我们没发现的。
2. **用 `工具\collect_instruction.ps1 -In <导出的xml> -Verify`** 采集上面那个权威 XML，
   它会打印 Version / TemplateValue / 每个脚的状态，并和指令库对账。
3. **查 Openness 文档**（已经在本地，见 §6）里关于
   **库 / 主副本 / 库类型版本** 的章节：`MasterCopy`、`LibraryTypeVersion`、`ProjectLibrary`、
   `FindType(...).Versions[...]`。相关页：**178~233、601**（`复制到项目库`/主副本）。
   重点找：**有没有"把一条库指令（如 TON）装进工程"的 API**。
4. **换一个 S7-1500 工程试**（本机现有的测试工程都是 S7-1200）。
5. **换 TIA 的"库版本"建工程**：新建工程时 TIA 可选库版本，换一个再导。
6. **`ImportOptions.None`**（而不是 `Override`）—— 还没试过。
7. **把 TON 放进 OB / FB / FC 三种块分别试**，以及 **FBD**（另一种语言）的 XML。
8. **检查是否需要在导入前先 `Export` 一次**（有些 Openness 版本对"覆盖已有块"有额外要求）。

---

## 6. 现成的工具与素材（都用得上）

| 路径 | 是什么 |
|---|---|
| `D:\DSH-project\PLC_LAD工具包\tmp1409.pdf` | **Openness 官方文档**（1363 页《用于工程组态工作流自动化的 API》） |
| `D:\DSH-project\_e2e验证\openness_text.txt` | 上面那份 PDF 的**全文抽取**（逐页，`########## 第 N 页 ##########` 分隔） |
| `D:\DSH-project\_e2e验证\openness_idx.tsv` | 上者的**去空格索引**（`页号<TAB>去空格全文`）—— ⚠ 原文是逐字符带空格的（CID 字体产物），**检索前必须先去掉空格** |
| `_归档\模拟模块_中间导出\模拟模块_梯形图_导出\LAD_计时测试.xml` | **TIA 自己导出的含 TON 的块**（UId 24 是那个 TON）—— §3.6 的主角 |
| `…\模拟模块_梯形图_导出\T_VER1.xml` ~ `T_VER6.xml` | 前人做的 TON 版本实验（1.0 / 1.2 / 1.3 / 6.0 / 8.0 / 10.0） |
| `…\模拟模块_梯形图_导出\SCL源\引导_定时器.scl` | 前人试图引库的 SCL 引导块（注释见 §3.7） |
| `PLC知识库\09_参考程序\环形检测demo_导出\block_Main.xml` | 另一份真机导出，也含 TON（`Version="1.0"`） |
| `_e2e验证\import_groundtruth.ps1` | **一键复现**（见 §7） |
| `_e2e验证\probe_sysblocks.ps1` | 用文档 p518 的 API 枚举系统块 |
| `_e2e验证\sweep_ton_ver2.ps1` | 版本扫描（已修好日志/残留问题） |

---

## 7. 一键复现

前置：博图里打开任意一个带 CPU 的工程（本机是 `项目2`）。

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File `
    'D:\DSH-project\_e2e验证\import_groundtruth.ps1' -Hint '项目2'
```

它会把 TIA 自己导出的 `LAD_计时测试.xml`（含 TON）导进当前工程 —— 预期复现：

```
UId 为 24 的元素产生以下错误消息：当前使用的 CPU 或库版本不支持块"TON"。
```

（脚本是附加模式，**不保存**，失败也不动工程。）

---

## 8. 在问题解决之前，本工具包的应对

**替代方案已经真机跑通**（`进度存档.md` §2.8）：

> **用 CPU 的时钟存储器位（M0.5 = 1Hz）当秒脉冲 → 每个上升沿用 `ADD` 给计数器 +1
> → 比较阈值 → 推进状态。** 全程只用语言内置指令（`触点 / PContact / ADD / 比较 /
> 赋值 / S-R 线圈`），**导入 + 编译 0 错 0 警**。

成品：`D:\DSH-project\十字交通灯\program.json`（20 段，六相位交通灯）—— ⚠ 2026-10-10 已挪到 `_归档\十字交通灯_时钟存储器版\`；现在的成品是 `D:\DSH-project\十字交通灯\program_精简定时器版.json`（13 段，真定时器）。
前置：CPU 属性里启用『时钟存储器字节』（Openness 没有暴露这个设置，要手工勾一次）。

另外，`引擎\lib\prerequisites.json` 的第一条规则已经会**在编译期**提醒使用者：
含 TON 的 XML 导不进、请用时钟存储器 + ADD 替代 —— 这样别人不会再去踩这个坑。

---

## 9. 如果解决了，请更新这几处

1. `进度存档.md` §2.7 —— 把"导不进"改成正确的写法 + 真机证据
2. `引擎\lib\prerequisites.json` 第一条 —— 撤掉/改写 TON 的警告
3. `引擎\lib\instructions.json` 的 `TON`/`TOF`/`TP`/`TONR` 条目 —— `verify` 升级为 `实测`
4. `AGENTS.md` §4 的前置条件表 —— 更新定时器那一行
5. 给 `示例\` 加一个含定时器的样例，并加进 `工具\selftest.ps1` 的回归
