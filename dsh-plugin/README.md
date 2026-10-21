# dsh-plc-lad —— 把 PLC_LAD 工具包注册成 DSH 工具

> **它是什么**：一个 **DSH host 侧插件**（无面板）。装上之后，DSH 的工具列表里会直接出现
> `plc_*` 工具，AI 不需要先读 `AGENTS.md` 才知道有这么个工具包。
> **它不是什么**：不是 MCP server，不是前端面板，不改 DSH 源码。

## 提供的工具

| 工具 | 作用 | 会不会动工程 |
|---|---|---|
| `plc_ask_requirements` | ⭐ **写任何 IR 之前先调它**：把需求澄清清单（PLC 型号/固件、对象接口、要复杂还是简单）原样发给用户 | 不会 |
| `plc_env` | 环境自检：PowerShell 宿主、Openness DLL、有没有在跑的博图 | 只读 |
| `plc_selftest` | 13 个样例回归（改过引擎必须跑） | 不会 |
| `plc_build` | IR → SimaticML XML（会先过"需求确认"门禁） | 不会 |
| `plc_lint` | 对块 XML 跑 10 项结构检查 | 不会 |
| `plc_render` | 把某段接了什么渲染成文字 | 不会 |
| `plc_deploy` | 导入 TIA 工程并编译。**必须显式 `confirm: true`** | **会**（有 Abort 保险） |

## 安装

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\install.ps1
```

它做两件事：

1. 把本目录**复制**到 `%DSH_HOME%\profiles\desktop\node_modules\dsh-plc-lad`
   （必须是实体目录，不能只做符号链接 —— 插件要能沿上级 `node_modules` 解析到
   `@deepseek-ai/dsh-tools`，它在 `%DSH_HOME%\profiles\node_modules` 下）
2. 往 `%DSH_HOME%\profiles\desktop\cordis.patch.yml` 末尾追加一段带
   `dsh-plc-lad BEGIN/END` 标记的插件行（**不碰** dsh-desktop 自动生成的那几段，重复运行不会重复插）

> ⚠ **装完必须重启 DSH Desktop** —— 插件只在进程启动时装载，热加不会出现在工具列表里。

卸载：`.\install.ps1 -Uninstall`

改配置：patch 行里的 `config.toolkitRoot`（默认 `D:\DSH-project\PLC_LAD工具包`），
也可以设环境变量 `PLC_LAD_ROOT`。

## 验证（不用重启也能验）

用 Electron 自带的 Node 加载插件、桩一个 ctx，看工具是否注册、真跑几个：

```powershell
$env:ELECTRON_RUN_AS_NODE = "1"
& "C:\Users\<你>\AppData\Local\Programs\DeepSeek Harness Desktop\DeepSeek Harness Desktop.exe" `
  "D:\DSH-project\_lab\verify_plugin.mjs" `
  "$env:DSH_HOME\profiles\desktop\node_modules\dsh-plc-lad\lib\index.js"
```

（`verify_plugin.mjs` 在 `_lab\` 下；注意 electron-as-node **不回传退出码**，别用它判断成败，看输出。）

## 实现里踩过的 4 个坑（改这个插件前先看）

| # | 坑 | 表现 | 解法 |
|---|---|---|---|
| 1 | powershell 子进程按**系统代码页**（中文=GBK）输出 | 中文全成 `û������` | 在子进程里先 `[Console]::OutputEncoding=[Text.Encoding]::UTF8` |
| 2 | 用 `-Command` 传脚本，PowerShell 会重新解析字符串 | 内嵌双引号被吃掉 → 语法错 | 改成 `-File` 调 `lib\run-wrapped.ps1`，无引号面 |
| 3 | **数组 splat 只按位置传参** | `"-In"` 变成位置 0 的**值**，路径报 `A positional parameter cannot be found...` | 传 JSON **对象**，在包装脚本里转哈希表 `@params` splat |
| 4 | PS 5.1 里 `@('[]' \| ConvertFrom-Json)` | 得到**含一个 `$null`** 的数组，塞进脚本就报类型转换错 | 包装脚本里判 `-is [System.Array]` / `$null -ne` 分开处理 |

## 与工具包里其它东西的关系

- `AGENTS.md` 仍然是 AI 的操作手册（讲"怎么写 IR、踩什么坑"）；
  **本插件只解决"AI 知道有这个工具"**，不替代文档。
- 需求确认的硬门禁在 `引擎\ladc.ps1` 里（`Test-RequirementCard`），
  插件只是把它变得更顺手，**不是**门禁本身。
