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

**它不往 DSH 的安装目录复制任何东西**（这一点被用户明确否掉过：App 一升级文件就找不到）。
它只做三件事：

1. profile `package.json`：`dependencies["dsh-plc-lad"] = "link:D:/.../dsh-plugin"`、`dsh.profile.bundles += "dsh-plc-lad"`
2. profile `node_modules\dsh-plc-lad` 建目录联接 → **你的项目目录**
3. 清掉历史上可能复制进 App 目录的旧副本

> ⚠ **装完必须重启 DSH Desktop**（插件在进程启动时装载）。

**验证（不用猜）**：重启后 DSH 会写一份插件清单，能搜到就是进去了：

```powershell
Select-String -Path "$env:DSH_HOME\profiles\desktop\desktop-plugins.lock.json" -Pattern plc-lad
```

期望记录形如：

```json
{ "name": "dsh-plc-lad", "requested": "link:D:/.../dsh-plugin",
  "enabled": true, "managedByDesktop": false, "bundled": false,
  "compatibility": { "status": "unknown", "reasons": [{ "code": "compatibility-undeclared" }] } }
```

`unknown` 只是"没声明兼容元数据"，**`enabled: true` 才是能否加载的判据**。

卸载：`.\install.ps1 -Uninstall`（清依赖 / bundles / 目录联接，不碰你的项目文件）

**升级 DSH Desktop 不需要重跑本脚本** —— 插件在项目目录里，升级动不到。
只有 profile 被重建（例如"修复安装"）时才需要重跑，且幂等。

路径配置：默认取代码里的 `DEFAULT_ROOT`（= **按插件自身位置推算**，本文件往上两级）；换地方一般不用改，要指到别的工具包再设环境变量 `PLC_LAD_ROOT`。

## 移动文件夹之后

插件是 `link:` 到**本目录**的，所以把整个工具包搬走之后旧链接会失效 —— **重跑一次 install.ps1 即可**（它会按脚本自身的新位置重新登记 + 重建目录联接）：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "<新位置>\PLC_LAD工具包\dsh-plugin\install.ps1"
```

然后重启 DSH Desktop。

其余东西**不依赖绝对路径**：`配置\profile.json` 里没有本机路径；插件源码里的工具包根目录按自身位置推算；
`.git` 跟着文件夹走，远端是 SSH 地址不受影响。

## 为什么其它三种装法不行（都实测过）

| 装法 | 结果 |
|---|---|
| 只往 profile 的 `cordis.patch.yml` 追加一行 | ❌ 不加载 —— 那不是插件名册 |
| 只往 `dsh.profile.bundles` 加名字 | ❌ 不加载 —— 没进 `dependencies`，清单不认 |
| 复制进 `<App>\resources\app.asar.unpacked\node_modules\` | ⚠️ 能加载，但 **App 一升级文件就没了** |
| **`link:` 指向项目目录（本方案）** | ✅ 进清单、`enabled: true`、升级安全 |

配套条件：插件要能自己解析到 `@deepseek-ai/dsh-tools` —— `lib/index.js` 做了
三级动态兜底（裸解析 → 按 `process.execPath` 推 App 目录 → 按 `DSH_HOME` 推），
所以 `link:` 到任意路径都能跑。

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
