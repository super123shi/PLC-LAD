# PowerShell 避坑

## 这份文档什么时候看

| 什么时候 | 为什么 |
|---|---|
| **写任何** `<工具包>\工具\`、`<工具包>\引擎\` 下的 `.ps1` 之前 | 照着 §8「工具脚本写作规约」写，可以直接避开本文 **90%** 的坑 |
| 脚本"跑了、没报错、但结果不对"（文件没变化、XML 里少部件、少了几个文件） | 这类**静默出错**是本文的主战场，见 §1、§2、§3、§5 |
| 准备用 `[IO.File]::WriteAllText` / `-replace` / `.Replace()` 改文件 | §2.1（BOM）、§2.2（行尾符）、§3.1（替换所有出现处） |
| 准备连 TIA Openness 跑导入 | §6（`pwsh` 不在白名单） |
| 交付脚本前 | §9 自检清单 |

> **价值判断（2026-09-17 实测）**：那次 **13 轮导入里有 9 轮的时间耗在本文这些坑上**。
> 它们几乎全是"**不报错、静默出错**"的类型，**比 LAD 结构规则更费时间**。
> 因此：**这类错误单次代价小、重复代价大 —— 所以必须写下来。**

**路径约定**：`<工具包>\` = 工具包根目录；脚本放 `<工具包>\工具\`，编译引擎是 `<工具包>\引擎\ladc.ps1`。

---

## 1. 命名与作用域（A 类：静默失效，最贵）

### 1.1 ⭐ 内建**别名**会盖住你定义的函数（实测踩了 5 次）

**别名的优先级高于同名函数。** 定义 `function AC(...)` 后调用 `AC 1 'x'`，
**实际执行的是 `Add-Content`** —— **不报错、函数静默不生效**，只会在后面报：

```
'IdentCon' does not exist at the object with UID '1'.
```

把你引到完全错误的方向（去查 XML 结构，而问题在脚本）。

#### 实测撞过的四个

| 函数名 | 撞上的别名 | 后果 |
|---|---|---|
| `AC` | `ac` = `Add-Content` | 测试脚本里 `<Access>` 压根没生成，**3 个拓扑变体全 FAIL**，差点得出"这个拓扑不可行"的错误结论 |
| `GA` | `ga` = `Get-Alias` | 报 `Get-Item 找不到路径`，查了半天 |
| `GI` | `gi` = `Get-Item` | 同上 |
| `R` | `r` = `Invoke-History` | 替换函数完全没执行，**文件没改动**（好在是原子的） |

#### 改法

**工具函数名一律加前缀**，别用 2~3 个字母的通用缩写：`Lad_` / `Tia_` / `Gen_` / `FixTxt`。

写完先查一遍：

```powershell
Get-Alias -Name 你的函数名 -ErrorAction SilentlyContinue
```

> **常见高危短名**：`ac` `gi` `ga` `gv` `gc` `gm` `sp` `sl` `sc` `si` `rm` `ri` `ni` `mv` `cp`
> `ls` `cd` `md` `rd` `del` `ren` `fc` `ft` `fl` `h` `r` `p` `ps` `type` `where` `sort` `select`
>
> **完整名单**：`Get-Alias | Sort-Object Name`

### 1.2 ⭐ 变量名**大小写不敏感**（实测踩了 5 次，最大的时间黑洞）

`$L` 和 `$l` 是**同一个变量**。`$ax1` 和常量 `$AX1` 也是。

#### 实测撞过的三个

```powershell
# ① 日志收集器被循环变量覆盖
$L = New-Object System.Collections.Generic.List[string]
foreach($x in $items){ $l = '?' ; ... }      # ← 把 $L 整个覆盖了
```

```powershell
# ② 变体表被自己的取值覆盖
$V = @{}
$V['A'] = @{...}
foreach($k in $order){ $v = $V[$k]; ... }    # ← 第二轮 $V 已经不是表了
```

```powershell
# ③ 常量被局部变量覆盖（最隐蔽）
$AX1 = '轴_1'                                 # 常量
...
$ax1 = Acc @($AX1)                            # ← 把常量 $AX1 覆盖成了哈希表！
...
$ax  = Acc @($AX1)                            # 后面拿到的是哈希表
# 结果：XML 里出现 <Component Name="System.Collections.Hashtable" />
```

#### 改法

- **常量用 `$K_` 前缀 + 全大写**：`$K_AXIS1`、`$K_STEP`
- **局部变量用完整单词**：`$accAxis1` 而不是 `$ax1`、`$variant` 而不是 `$v`
- 开头加 `Set-StrictMode -Version Latest`（能抓到一部分）
- **生成器自检里查 `<Component Name="System.Collections`** —— 漏出来就说明撞名了

---

## 2. 编码与行尾符（B 类：改文件时最容易翻车）

### 2.1 脚本文件存 **UTF-8 with BOM**

PowerShell 5.1 读**无 BOM** 的 `.ps1` 会按 **GBK** 解析：中文串被撕碎 → 报莫名其妙的语法错误，
甚至把后面的引号"吞掉"。

```powershell
$p='脚本.ps1'
$c=[IO.File]::ReadAllText($p,[Text.Encoding]::UTF8)
[IO.File]::WriteAllText($p,$c,(New-Object Text.UTF8Encoding($true)))   # $true = 带 BOM
```

> **典型症状**：报错位置总在**含中文的那一行的下一行**。

### 2.2 ⭐ 行尾符不一致 → `.Replace()` **静默不匹配**

同一个文件里可能既有 LF（编辑器写的）又有 CRLF（`[IO.File]::WriteAllLines()` 写的）。

**`.Replace()` 找不到目标时不会报错，什么都不做** —— 会以为"改了但没生效"，然后反复导入同一个错。

#### 改法：替换前统一行尾符，并且**每次都断言命中了**

```powershell
$s = $s -replace "`r`n","`n"                       # 先统一成 LF
if(-not $s.Contains($old)){ throw '替换目标没找到 —— 检查行尾符 / 空格 / 缩进' }
$s = $s.Replace($old,$new)
```

**多行替换更要注意**：脚本里的 here-string 是 LF，文件是 CRLF → 匹配不上。
**用单行拼接 + 明确写 `` `n ``** 比多行 here-string 稳。

---

## 3. 字符串与替换（C 类：改错了却不报错）

### 3.1 ⭐ `.Replace()` 会替换**所有**出现处；跑两遍就插两份

实测事故：同一段改动被脚本执行了两次（一次 CRLF 命令、一次 LF 命令），
`AlarmAxis` 里**多出一份线圈分配**，生成的 XML 里出现了两个线圈，**第二个没人接**。

#### 改法：改完立刻数一遍，期望 1

```powershell
([regex]::Matches($s,[regex]::Escape($new))).Count
```

### 3.2 双引号字符串里**不要出现 ASCII 双引号**（哪怕在中文注释里）

```powershell
# ❌ 整条命令解析失败，一行都不执行
$new = "  # 保证声明序最大，"或块 → 线圈" 这根线才是升序"
```

整条 PowerShell 命令会**解析失败**（不是运行失败）—— 那次靠"文件完全没被改动"才确认它是原子的。

#### 改法

- 中文引号用 **「」**
- 或整段改用**单引号** / here-string

---

## 4. 输出与管道（D 类：看起来像"没执行"）

### 4.1 `[void](函数调用)` 会把函数的 `Write-Output` **一起吞掉**

```powershell
[void](DoCompile 'final')     # ← 编译结果完全消失，看起来像"根本没编译"
```

#### 改法

要抑制输出就在**函数内部**用 `Write-Host`，别靠外面的 `[void]`。

### 4.2 输出被 `Select-Object -First N` 截断时上游报 `NativeCommandError`

那是**管道断裂**，不是脚本失败。

```powershell
powershell.exe -File x.ps1 | Select-Object -First 30
# ↑ 会打印 NativeCommandError: ... 忽略它
```

---

## 5. 语法与解析结构（E 类：写的时候就该挡住）

### 5.1 写完 `.ps1` 先做**语法检查**再跑

```powershell
$e=$null
[void][System.Management.Automation.Language.Parser]::ParseFile('脚本.ps1',[ref]$null,[ref]$e)
if($e -and $e.Count){ $e | Select-Object -First 5 | ForEach-Object { 'ERR: '+$_.Message } } else { '语法 OK' }
```

**能省下一次几分钟的导入。**

### 5.2 here-string 的收尾 `'@` 必须在**行首**

```powershell
$s = @'
内容
'@          # ← 必须顶格，前面不能有空格
```

### 5.3 ⭐ 数组字面量里**行首逗号**会造出嵌套数组

**症状**：`foreach` 里每个元素变成了"数组的数组"，`Join-Path` 报

```
Join-Path : Cannot convert 'System.Object[]' to the type 'System.String'
required by parameter 'ChildPath'. Specified method is not supported.
```

**原因**：这样写数组 ——

```powershell
$names = @(
 'a.ps1'
,'b.ps1'
,'c.ps1'
)
```

`@(` 之后表达式没结束，解析器继续读；行首的 `,` 变成了**一元逗号运算符**（`$x = ,'a'` 是"造一个单元素数组"），
于是 `'a.ps1'` 和 `'b.ps1'` 被粘成了一个**子数组**，而不是两个元素。

#### 改法（任选）

```powershell
# ① 逗号放行尾
$names = @(
  'a.ps1',
  'b.ps1',
  'c.ps1'
)

# ② 单行
$names = 'a.ps1','b.ps1','c.ps1'

# ③ 多行字符串 + split（最不容易看错，推荐给文件清单）
$names = @'
a.ps1
b.ps1
c.ps1
'@ -split "`r?`n" | Where-Object { $_.Trim() -ne '' }
```

> 这个 bug 特别坑的地方：**它不报错**，只是"少移了几个文件"，
> 要靠 `未找到: xxx, yyy, zzz` 这种输出才发现。
> ⇒ **批量操作脚本一定要打印"成功几个 / 失败几个 / 失败是哪些"。**

---

## 6. TIA Openness 运行环境相关（F 类）

| 现象 | 说明 |
|---|---|
| 用 `pwsh` 跑 TIA Openness | **`pwsh` 不在博图白名单**，`GetProcesses()` 返回空（**不报错**）→ 一定用 **`powershell.exe`**。机制见手册 P10–11（本地用户组「Siemens TIA Openness」）与 P61–62（应用白名单）。⚠ 症状是"加载成功但什么都看不到"，与白名单拦截一致；把 `pwsh.exe` 自己登记进白名单能不能解除，**没试过** |
| 自定义 exe 跑 Openness | 同样受 **V18 应用白名单**限制。两条路：① 改用 `powershell.exe`；② 按手册 **P61–62** 自行登记 —— `HKLM\SOFTWARE\Siemens\Automation\Openness\{版本}\Whitelist\{exe名}\Entry` 下写 `Path`、`DateModified`、`FileHash`（SHA256 的 Base64）；或在弹窗时点"全部接受"自动登记。⚠ **本文档以前让人跑 `工具\白名单.ps1`（旧名 `_whitelist.ps1`）—— 该脚本在整个工作区不存在（2026-10-21 核实），别再找它** |
| `GetProcesses()` 返回空却"不报错" | 这是**环境问题**的典型表现，不是脚本 bug。先查白名单和宿主进程，再去查代码 |

> 与 TIA 交互的完整故障清单见《报错速查表》§B。

---

## 7. 其它小坑

| 现象 | 说明 |
|---|---|
| `$s=[]` | PowerShell 里空数组是 `@()`，不是 `[]` |
| `"$a=$(...)` 里再套单引号 | PS 5.1 有时解析不出来 → 用 `-f` 格式化或字符串拼接 |
| 函数里改了全局变量却没生效 | 要显式写 `$script:名字` |
| `Move-Item` 到不存在的目录**静默失败** | 先 `New-Item -ItemType Directory`，并检查 `Test-Path` |
| 用 `pwsh` 跑 TIA Openness | **`pwsh` 不在白名单**，`GetProcesses()` 返回空 → 一定用 `powershell.exe`（详见 §6） |

---

## 8. 写工具脚本的**规约**（照这个写就不会踩上面）

```powershell
$ErrorActionPreference='Continue'          # 生成器/工具脚本用 Continue，便于收集多条错误
# $ErrorActionPreference='Stop'            # 只在"必须立刻停"的短脚本里用

# ① 函数名加前缀，不用 2~3 字母缩写
function Lad_Acc([string[]]$c){ ... }

# ② 常量 $K_ 全大写；局部变量用完整单词
$K_AXIS1='轴_1'
$accAxis1 = Lad_Acc @($K_AXIS1)

# ③ 替换前统一行尾符 + 断言
$s = $s -replace "`r`n","`n"
if(-not $s.Contains($old)){ throw '替换目标没找到' }
$s = $s.Replace($old,$new)

# ④ 改完数一遍
([regex]::Matches($s,[regex]::Escape($new))).Count

# ⑤ 收尾：语法检查
$e=$null; [void][System.Management.Automation.Language.Parser]::ParseFile($path,[ref]$null,[ref]$e)
if($e.Count){ $e | ForEach-Object { 'ERR: '+$_.Message }; exit 1 }
```

补充三条同级的硬规矩：

- **脚本文件存 UTF-8 with BOM**（§2.1）。
- **中文说明里的引号用「」**，不在双引号串里放 ASCII 双引号（§3.2）。
- **批量操作必须打印统计**："成功几个 / 失败几个 / 失败是哪些"（§5.3）—— 静默漏项只能靠这个发现。
- **连 TIA 的脚本一律用 `powershell.exe` 跑**（§6）。

---

## 9. 交付脚本前的自检清单

- [ ] 所有自定义函数名都带前缀，且 `Get-Alias -Name <函数名> -ErrorAction SilentlyContinue` 返回空
- [ ] 常量 `$K_` 全大写；没有仅靠大小写区分的变量名
- [ ] 文件是 **UTF-8 with BOM**
- [ ] 所有 `.Replace()` 前有行尾符统一 + `throw` 断言；改完有计数核对
- [ ] 双引号字符串里没有 ASCII 双引号（中文注释也一样）
- [ ] 数组字面量逗号在行尾（或改用 here-string + `-split`）
- [ ] 需要抑制函数输出时用函数内的 `Write-Host`，没用 `[void]` 包函数调用
- [ ] 批量操作打印了"成功/失败/失败清单"
- [ ] 语法检查通过（`Parser::ParseFile`）
- [ ] 连 TIA 的入口明确调用 `powershell.exe`
