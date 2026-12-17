// =============================================================================
//  dsh-plc-lad —— 把 PLC_LAD 工具包注册成 DSH 的 host 侧工具（无面板）
//
//  设计目标（用户要求）：
//    "人只负责提需求，DSH 直接用" —— 所以把这些脚本变成 AI【工具列表里能看到】的工具，
//    不再依赖 AGENTS.md 被读到。
//
//  铁律：一律用 powershell.exe，绝不用 pwsh。
//    pwsh 不在博图 Openness 白名单里，GetProcesses() 会静默返回空（工具包铁律 1）。
// =============================================================================

import { spawn } from "node:child_process";
import { existsSync } from "node:fs";
import path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

// ---------------------------------------------------------------------------
// 解析 @deepseek-ai/dsh-tools —— 做【位置无关】
//
//  为什么不能只写 `import { defineTool } from "@deepseek-ai/dsh-tools"`：
//    插件用 `link:`/`file:` 装到任意目录时，Node 的 ESM 解析是**基于真实路径**
//    往上找 node_modules，而 @deepseek-ai/dsh-tools 只存在于 DSH 自己的目录里
//    （<exe目录>/resources/app.asar.unpacked/node_modules 或 <DSH_HOME>/profiles/node_modules）。
//    ⇒ 插件放哪都能跑，才谈得上"随便装"。
//
//  顺序：① 裸解析（装在 App node_modules 里时直接命中）
//        ② 从可执行文件位置推
//        ③ DSH_HOME 下推
//  全失败就抛一句人话，别让它变成裸的 ERR_MODULE_NOT_FOUND。
// ---------------------------------------------------------------------------
async function loadDefineTool() {
  const tried = [];
  try {
    const m = await import("@deepseek-ai/dsh-tools");
    if (m && typeof m.defineTool === "function") return m.defineTool;
    tried.push("裸解析：模块里没有 defineTool");
  } catch (e) {
    tried.push("裸解析：" + e.message);
  }

  const bases = [];
  try {
    const exeDir = path.dirname(process.execPath);
    bases.push(path.join(exeDir, "resources", "app.asar.unpacked", "node_modules"));
  } catch { }
  if (process.env.DSH_HOME) bases.push(path.join(process.env.DSH_HOME, "profiles", "node_modules"));

  for (const base of bases) {
    const entry = path.join(base, "@deepseek-ai", "dsh-tools", "lib", "index.js");
    if (!existsSync(entry)) { tried.push(entry + "（不存在）"); continue; }
    try {
      const m = await import(pathToFileURL(entry).href);
      if (m && typeof m.defineTool === "function") return m.defineTool;
      tried.push(entry + "（模块里没有 defineTool）");
    } catch (e) {
      tried.push(entry + " → " + e.message);
    }
  }

  throw new Error("dsh-plc-lad 找不到 @deepseek-ai/dsh-tools。已尝试：\n  - " + tried.join("\n  - "));
}

const defineTool = await loadDefineTool();

export const name = "dsh-plc-lad";
export const inject = ["tools"];

// 工具包根目录 = 本文件往上两级（<根>\dsh-plugin\lib\index.js → <根>）。
// ⚠ 故意【不写死绝对路径】：整个文件夹搬到哪儿都能用，不用改代码。
//   要指到别的工具包，设环境变量 PLC_LAD_ROOT（优先级最高），或改 cordis 层传进来的 config.toolkitRoot。
const HERE = path.dirname(fileURLToPath(import.meta.url));
const DEFAULT_ROOT = path.resolve(HERE, "..", "..");
const MAX_OUT = 20000;

/** 固定用 -File 调这个包装脚本（见 run-wrapped.ps1 顶部的坑说明） */
const WRAPPER = fileURLToPath(new URL("./run-wrapped.ps1", import.meta.url));

let cfg = {};
function toolkitRoot() {
  return cfg?.toolkitRoot || process.env.PLC_LAD_ROOT || DEFAULT_ROOT;
}
function inToolkit(...seg) {
  return path.join(toolkitRoot(), ...seg);
}

function clip(s) {
  if (!s) return "";
  return s.length > MAX_OUT ? s.slice(0, MAX_OUT) + `\n…（输出已截断，原长 ${s.length} 字符）` : s;
}

/** 跑一个工具包里的 .ps1；永不抛异常，统一返回 { exitCode, output }
 *
 *  ⚠ 为什么不用 `-File` 直接跑：
 *    powershell.exe 子进程的 stdout 默认按【系统代码页】（中文 Windows 是 GBK）输出，
 *    而 Node 只能按 utf8 解码 → 中文全成乱码（实测：`û���������`）。
 *    解法是在子进程里先把 [Console]::OutputEncoding 设成 UTF-8，再调脚本。
 *    参数通过环境变量传 JSON，避免拼命令行的引号地狱。
 */
function runPs(scriptName, params, timeoutMs, signal) {
  const script = path.isAbsolute(scriptName) ? scriptName : inToolkit("工具", scriptName);

  // ⚠ 四个坑，都实测踩过：
  //   1) powershell.exe 子进程 stdout 默认按系统代码页（GBK）输出 → Node 按 utf8 解码就是乱码；
  //   2) 用 `-Command` 传脚本时 PowerShell 会重新解析字符串、把内嵌双引号吃掉；
  //   3) 传【参数数组】再 splat 是错的：数组 splat 只按位置传值，"-In" 会变成位置 0 的**值**，
  //      真正的路径反而没处绑，报 "A positional parameter cannot be found that accepts argument '<path>'"；
  //      只有【哈希表 splat】才会按名字绑参数。
  //   4) PS 5.1 里 `@('[]' | ConvertFrom-Json)` 会得到含一个 $null 的数组。
  //   所以：统一走 lib\run-wrapped.ps1（-File，无引号面），参数传 JSON **对象**，由它转哈希表 splat。
  return new Promise((resolve) => {
    const child = spawn(
      "powershell.exe",
      ["-NoProfile", "-ExecutionPolicy", "Bypass", "-File", WRAPPER],
      {
        cwd: toolkitRoot(),
        windowsHide: true,
        env: { ...process.env, PLC_LAD_SCRIPT: script, PLC_LAD_ARGS: JSON.stringify(params || {}) },
      }
    );
    let out = "";
    let err = "";
    let timedOut = false;
    const timer = setTimeout(() => {
      timedOut = true;
      try { child.kill(); } catch {}
    }, timeoutMs);
    const onAbort = () => { try { child.kill(); } catch {} };
    if (signal) signal.addEventListener("abort", onAbort, { once: true });

    child.stdout.on("data", (d) => (out += d.toString("utf8")));
    child.stderr.on("data", (d) => (err += d.toString("utf8")));
    child.on("error", (e) => {
      clearTimeout(timer);
      resolve({ exitCode: -1, output: `启动 powershell.exe 失败：${e.message}` });
    });
    child.on("close", (code) => {
      clearTimeout(timer);
      if (signal) signal.removeEventListener("abort", onAbort);
      const parts = [out, err].filter((s) => s && s.trim());
      let text = parts.join("\n").trim() || "(无输出)";
      if (timedOut) text = `⏱ 超时（${Math.round(timeoutMs / 1000)} 秒）被终止。\n` + text;
      resolve({ exitCode: code ?? -1, output: clip(text) });
    });
  });
}

function checkPath(p, wantExt) {
  if (!p) return "缺少路径参数。";
  if (!existsSync(p)) return `路径不存在：${p}`;
  if (wantExt && path.extname(p).toLowerCase() !== wantExt) {
    return `期望 ${wantExt} 文件，收到 '${path.extname(p) || '(无扩展名)'}'：${p}`;
  }
  return null;
}

function checkRoot() {
  const r = toolkitRoot();
  if (!existsSync(inToolkit("工具"))) {
    return `工具包根目录不对：${r}\n（找不到 ${path.join(r, "工具")}。请在插件配置里设置 toolkitRoot，或设环境变量 PLC_LAD_ROOT。）`;
  }
  return null;
}

const outSchema = {
  type: "object",
  additionalProperties: false,
  properties: {
    exitCode: { type: "integer", required: true },
    output: { type: "string", required: true },
  },
};
const renderOut = (_args, value) => [{ type: "text", text: value.output }];

/** 每个工具都先查根目录，避免"看着跑成功其实跑的是老路径" */
function guard() {
  const bad = checkRoot();
  if (bad) return { exitCode: 2, output: bad };
  return null;
}

// ---------------------------------------------------------------------------
// 1) 需求澄清清单 —— 最该先被调用的那个
// ---------------------------------------------------------------------------
const REQUIREMENTS = `做之前先把下面这些问用户，一个问题都不要跳（我给了默认值，用户只回要改的）：

A 设备
  A1 PLC 型号 + 固件：？            ← 必答。本工具包只支持西门子 S7-1200 / S7-1500 + TIA Portal
  A2 博图版本：默认 V18
  A3 目标工程路径 + CPU 名（如 PLC_1）：？
  A4 输出类型：继电器 / 晶体管？      ← 决定能不能直驱负载、能不能做 PTO

B 接口（= 对象上的接线端子 → PLC 地址）
  B1 这个对象上有哪些接口？几个灯/按钮/电机/传感器，各什么电压？
  B2 负载 24V 还是 220V？直接接 PLC 输出，还是过中间继电器？
  B3 按钮几个？常开还是常闭？有急停吗（常闭硬线）？
  B4 有传感器/限位/编码器吗？PNP 还是 NPN？
  B5 IO 怎么分配？默认建议：I0.0 启动 / I0.1 停止 / I0.2 急停，输出从 Q0.0 顺排

C 动作
  C1 具体图案 / 时序是什么？（能贴教材原文最好 —— 例如"天塔之光"就有多种花样）
  C2 启动方式：按钮自锁 / 单键启停 / 上电就跑？
  C3 循环还是单次？一轮多长？
  C4 每档几秒？要可调吗？
  C5 停止时输出什么状态（全灭 / 保持 / 回位）？

D 风格（决定段数）★
  D1 要复杂还是简单：①最简（段数最少）②推荐（默认）③教材式（一相位一段，段数最多）
  D2 注释写多细？
  D3 变量名中文 / 英文？
  D4 要不要状态机（步号）？

答完之后：
  · 把答案落成三张表（设备表 / IO 分配表 / 结构档位表）交给用户确认；
  · 然后把它们写进 program.json 顶层 "需求确认" —— 缺表、IO 对不上、段数超预算 1.5 倍，
    ladc.ps1 会直接拒绝生成；
  · 细节见 参考\\开工前问答.md。`;

const askRequirements = defineTool({
  name: "plc_ask_requirements",
  description:
    "在写任何 PLC 梯形图（IR / program.json）之前，必须先调用本工具，把需求澄清清单原样发给用户：PLC 型号与固件、对象的接线接口（几个灯/按钮/传感器、什么电压、直驱还是过中继）、动作时序、以及【要复杂还是简单】。用户回答后，把答案写进 program.json 的 \"需求确认\" 字段——引擎会校验，缺表或 IO 对不上会直接拒绝生成。任何'帮我做个 XXX 的梯形图'的请求都从这里开始。",
  parameters: {},
  output: { schema: outSchema, render: renderOut },
  async execute() {
    const bad = guard();
    if (bad) return bad;
    return { exitCode: 0, output: REQUIREMENTS };
  },
});

// ---------------------------------------------------------------------------
// 2) 环境自检 / 回归 / 生成 / 校验 / 渲染 / 导入
// ---------------------------------------------------------------------------
const env = defineTool({
  name: "plc_env",
  description:
    "检查本机能不能用：PowerShell 宿主是否 5.1、TIA/Openness 的 DLL 能否加载、有没有正在运行的博图实例。换机器、或导入报'找不到实例'时先跑它。只读，不动任何工程。",
  parameters: {},
  output: { schema: outSchema, render: renderOut },
  async execute(_args, exec) {
    const bad = guard();
    if (bad) return bad;
    return runPs("check_env.ps1", {}, 180000, exec?.signal);
  },
});

const selftest = defineTool({
  name: "plc_selftest",
  description:
    "跑工具包自带的 13 个样例回归（逐个编译 + 与基线比对）。改过引擎/指令库之后必须跑，要看到'全部样例与基线一致'才算没改坏。只写 生成输出\\_selftest，不动任何博图工程。",
  parameters: {},
  output: { schema: outSchema, render: renderOut },
  async execute(_args, exec) {
    const bad = guard();
    if (bad) return bad;
    return runPs("selftest.ps1", {}, 600000, exec?.signal);
  },
});

const build = defineTool({
  name: "plc_build",
  description:
    "把 program.json（IR）编译成西门子 SimaticML XML，并做结构自检。必须看到 'build.ps1 DONE' 才能拿去导入博图。会先过【需求确认】门禁：缺需求确认表、IO 分配对不上变量表、实际段数超段预算 1.5 倍，都会直接失败。",
  parameters: {
    programJson: {
      type: "string",
      required: true,
      description: "program.json 的绝对路径（IR 文件）。",
    },
    outDir: {
      type: "string",
      description: "可选。XML 输出目录；不填则自动放在 工具包\\生成输出\\<JSON 所在目录名>。",
    },
  },
  output: { schema: outSchema, render: renderOut },
  async execute(args, exec) {
    const bad = guard();
    if (bad) return bad;
    const p = checkPath(args.programJson, ".json");
    if (p) return { exitCode: 2, output: p };
    const params = { In: args.programJson };
    if (args.outDir) params.OutDir = args.outDir;
    return runPs("build.ps1", params, 300000, exec?.signal);
  },
});

const lint = defineTool({
  name: "plc_lint",
  description:
    "对任意 LAD 块 XML 跑 10 项结构检查（UId 唯一性、电源轨、连线引用、Parts 排序等），把问题定位到'第几段 + 哪个 UId'。不需要博图。用于排查'该程序段不符合 LAD 规则'。",
  parameters: {
    xmlPath: {
      type: "string",
      required: true,
      description: "要检查的块 XML 绝对路径，或目录。",
    },
  },
  output: { schema: outSchema, render: renderOut },
  async execute(args, exec) {
    const bad = guard();
    if (bad) return bad;
    const p = checkPath(args.xmlPath);
    if (p) return { exitCode: 2, output: p };
    return runPs("lint.ps1", { In: args.xmlPath }, 120000, exec?.signal);
  },
});

const render = defineTool({
  name: "plc_render",
  description:
    "把生成的块 XML 渲染成'每个程序段到底接了什么'的可读文本。看某一段为什么不对时用；配合 segment 参数只看第 N 段。",
  parameters: {
    xmlPath: {
      type: "string",
      required: true,
      description: "块 XML 的绝对路径（通常是 生成输出\\<项目>\\Main.xml）。",
    },
    segment: {
      type: "integer",
      description: "只看第几段（1 开始）。不填则全部渲染。",
    },
  },
  output: { schema: outSchema, render: renderOut },
  async execute(args, exec) {
    const bad = guard();
    if (bad) return bad;
    const p = checkPath(args.xmlPath, ".xml");
    if (p) return { exitCode: 2, output: p };
    const params = { In: args.xmlPath };
    if (Number.isInteger(args.segment) && args.segment > 0) params.Seg = args.segment;
    return runPs("render.ps1", params, 120000, exec?.signal);
  },
});

const deploy = defineTool({
  name: "plc_deploy",
  description:
    "把生成好的 XML 导入 TIA Portal 工程并编译。⚠ 会真实修改工程（有 Abort 保险：失败不保存）。必须显式传 confirm=true 才会执行——先跟用户确认工程路径，再调用。判据：输出里 STATE=Success 且 ERRORS=0。",
  parameters: {
    outDir: {
      type: "string",
      required: true,
      description: "plc_build 的输出目录（含 Main.xml / tags / DB 等）。",
    },
    projectPath: {
      type: "string",
      required: true,
      description: "目标 .ap18 工程文件的绝对路径。",
    },
    confirm: {
      type: "boolean",
      required: true,
      description: "必须为 true。表示用户已确认要把这些块写进该工程。",
    },
  },
  output: { schema: outSchema, render: renderOut },
  async execute(args, exec) {
    const bad = guard();
    if (bad) return bad;
    if (args.confirm !== true) {
      return {
        exitCode: 2,
        output:
          "已拒绝：plc_deploy 会真实修改 TIA 工程，必须显式传 confirm=true。\n" +
          "请先向用户确认目标工程路径，并说明'这次会导入并编译，失败不保存'，得到同意后再调用。",
      };
    }
    const d = checkPath(args.outDir);
    if (d) return { exitCode: 2, output: d };
    const p = checkPath(args.projectPath, ".ap18");
    if (p) return { exitCode: 2, output: p };
    return runPs(
      "deploy.ps1",
      { OutDir: args.outDir, ProjectPath: args.projectPath },
      900000,
      exec?.signal
    );
  },
});

// ---------------------------------------------------------------------------
// 注册
// ---------------------------------------------------------------------------
export function apply(ctx, config = {}) {
  cfg = config || {};
  for (const t of [askRequirements, env, selftest, build, lint, render, deploy]) {
    ctx.tools.register(t);
  }
}

export const tools = [askRequirements, env, selftest, build, lint, render, deploy];
export { REQUIREMENTS };
