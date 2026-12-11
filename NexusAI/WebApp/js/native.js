/* ============================================================================
   Native Bridge Client (Nexus.native) — bundled-app only.
   Exposes iOS Calendar / Reminders / Notifications / Speech / Alpine
   Linux shell (iSH sandbox) to the agent engine as a pseudo MCP server
   named 「本机能力」. On the open web (no nativeBridge handler injected)
   `available` is false and nothing changes.
   Contract: postMessage({api, action, params}) → reply {ok:true, data} or
   {ok:false, error}; malformed payloads reject the promise instead.
   ============================================================================ */
(function (global) {
  'use strict';

  const Nexus = (global.Nexus = global.Nexus || {});
  const handler =
    (global.webkit && global.webkit.messageHandlers && global.webkit.messageHandlers.nativeBridge) || null;

  const SERVER_NAME = '本机能力';

  const TOOLS = [
    {
      name: 'calendar_today', api: 'calendar', action: 'today',
      description: '读取本机今天的日历日程（标题、起止时间、地点）',
      inputSchema: { type: 'object', properties: {} }
    },
    {
      name: 'calendar_create', api: 'calendar', action: 'create',
      description: '在本机日历新建日程（需标题与 ISO 8601 起止时间）',
      inputSchema: {
        type: 'object',
        properties: {
          title: { type: 'string', description: '日程标题' },
          startISO: { type: 'string', description: '开始时间（ISO 8601，如 2026-11-28T15:00:00+08:00）' },
          endISO: { type: 'string', description: '结束时间（ISO 8601）' },
          notes: { type: 'string', description: '备注（可选）' }
        },
        required: ['title', 'startISO', 'endISO']
      }
    },
    {
      name: 'reminders_list', api: 'reminders', action: 'list',
      description: '列出本机未完成的提醒事项',
      inputSchema: { type: 'object', properties: {} }
    },
    {
      name: 'reminders_create', api: 'reminders', action: 'create',
      description: '在本机提醒事项中新建一条提醒（可带到期时间）',
      inputSchema: {
        type: 'object',
        properties: {
          title: { type: 'string', description: '提醒标题' },
          dueISO: { type: 'string', description: '到期时间（ISO 8601，可选）' },
          notes: { type: 'string', description: '备注（可选）' }
        },
        required: ['title']
      }
    },
    {
      name: 'notify_now', api: 'notify', action: 'now',
      description: '立即在本机发出一条通知（标题 + 正文）',
      inputSchema: {
        type: 'object',
        properties: {
          title: { type: 'string', description: '通知标题' },
          body: { type: 'string', description: '通知正文' }
        },
        required: ['title', 'body']
      }
    },
    {
      name: 'speak_say', api: 'speak', action: 'say',
      description: '用本机语音朗读一段文字（默认中文）。text 必须是要朗读的全文原样，禁止填占位语',
      inputSchema: {
        type: 'object',
        properties: {
          text: { type: 'string', description: '要朗读的文字' },
          lang: { type: 'string', description: '语言代码（可选，默认 zh-CN）' }
        },
        required: ['text']
      }
    },
    {
      // NOTE: only name + description (truncated to 120 chars) reach the
      // model; inputSchema is never shown. The description must carry the
      // calling convention and a concrete example within 120 chars.
      name: 'shell_exec', api: 'shell', action: 'exec',
      description: 'Alpine沙盒shell；apple-*原生命令、ffmpeg、网盘、minis-browser-use浏览器，--help看用法。浏览器例：minis-browser-use navigate https://example.com 然后 minis-browser-use screenshot（必须带动作词，裸跑只回帮助）。例[[MCP:本机能力:shell_exec:{"command":"apple-weather"}]]',
      inputSchema: {
        type: 'object',
        properties: {
          command: { type: 'string', description: '要执行的 shell 命令（cwd=/root，stdin=/dev/null）' },
          timeoutSeconds: { type: 'number', description: '超时秒数（可选，默认 60，上限 300）' }
        },
        required: ['command']
      }
    },
    {
      name: 'workspace_pick_folder', api: 'workspace', action: 'pickFolder',
      description: '弹出文件夹选择器，让用户选一个外部文件夹绑定到沙盒/var/external（已启动则下次打开App生效）',
      inputSchema: { type: 'object', properties: {} }
    },
    {
      name: 'browser_show', api: 'browser', action: 'show',
      description: '打开本机浏览器界面让用户接管/登录（与shell的minis-browser-use同一组标签页，登录态持久）',
      inputSchema: { type: 'object', properties: {} }
    },
    {
      name: 'workspace_status', api: 'workspace', action: 'folderStatus',
      description: '查沙盒工作区状态：/var/nexus与/root/workspace为同一目录，及外部文件夹/var/external是否已挂载',
      inputSchema: { type: 'object', properties: {} }
    },
    {
      name: 'schedule_create', api: 'schedule', action: 'create',
      description: '建定时任务：每天hour:minute跑prompt/shell，weekdays可选1周日..7周六。例{"title":"晨报","kind":"prompt","payload":"查天气","hour":8,"minute":0}',
      inputSchema: {
        type: 'object',
        properties: {
          title: { type: 'string', description: '任务名' },
          kind: { type: 'string', description: 'prompt 或 shell' },
          payload: { type: 'string', description: '提示词或 shell 命令' },
          hour: { type: 'number', description: '时 0-23' },
          minute: { type: 'number', description: '分 0-59' },
          weekdays: { type: 'array', items: { type: 'number' }, description: '可选，1=周日..7=周六，空=每天' }
        },
        required: ['title', 'kind', 'payload', 'hour', 'minute']
      }
    },
    {
      name: 'schedule_list', api: 'schedule', action: 'list',
      description: '列出全部定时任务（含上次运行时间与结果）',
      inputSchema: { type: 'object', properties: {} }
    },
    {
      name: 'schedule_delete', api: 'schedule', action: 'delete',
      description: '按id删除定时任务（id从schedule_list拿）',
      inputSchema: {
        type: 'object',
        properties: { id: { type: 'string', description: '任务 id' } },
        required: ['id']
      }
    },
    {
      name: 'pip_toggle', api: 'pip', action: 'toggle',
      description: '开关画中画终端预览：小窗实时看沙盒命令执行（命令、耗时、输出尾巴）',
      inputSchema: { type: 'object', properties: {} }
    }
  ];

  async function call(api, action, params) {
    if (!handler) throw new Error('本机能力不可用：原生桥未注入（仅内置 App 可用）');
    let reply;
    try {
      reply = await handler.postMessage({ api, action, params: params || {} });
    } catch (e) {
      throw new Error((e && e.message) || String(e || '原生桥无响应'));
    }
    if (reply && reply.ok) return reply.data;
    throw new Error((reply && reply.error) || '本机调用失败');
  }

  async function callTool(name, args) {
    const tool = TOOLS.find((t) => t.name === name);
    if (!tool) throw new Error(`本机工具不存在：${name}`);
    args = args || {};
    if (name === 'speak_say') {
      // Models sometimes pass a template placeholder (e.g. 此处填入播报全文)
      // instead of the composed text, and the synthesizer then reads the
      // placeholder aloud (seen on-device 2026-11-28). Reject it here so
      // the model retries with the full text in the same turn.
      const t = String(args.text || '').trim();
      if (t.length < 10 || /此处填入|占位符|placeholder|待填写|待补充/i.test(t)) {
        throw new Error('speak_say 的 text 参数无效：你传入的是占位语或过短文本。必须把要朗读的全文原样放进 text 参数，然后重新调用 speak_say。');
      }
    }
    return call(tool.api, tool.action, args);
  }

  Nexus.native = {
    available: Boolean(handler),
    SERVER_NAME,
    TOOLS,
    call,
    callTool
  };

  // External task injection (Batch D): Shortcuts / share sheet / URL
  // scheme / scheduled tasks arrive natively and call this entry.
  // Stable contract for native code — Batch E UI redesign must keep
  // this working (update the element ids here if they change).
  // autoRun=true fills the mission box and clicks run (full UI hooks);
  // autoRun=false only fills the box for the user to review.
  // Injected tasks serialize: batch flush (share + schedule + shortcut
  // landing together) must not race the mission box / pipeline.
  var injectQueue = [];
  var injectTimer = null;
  function drainInjectQueue() {
    if (injectTimer) return;
    var step = function () {
      injectTimer = null;
      var item = injectQueue[0];
      if (!item) return;
      var busy = global.Nexus && Nexus.state && Nexus.state.isExecuting;
      if (busy && item.opts.autoRun !== false) {
        injectTimer = setTimeout(step, 1500);
        return;
      }
      injectQueue.shift();
      runInjected(item.text, item.opts);
      if (injectQueue.length) injectTimer = setTimeout(step, 500);
    };
    injectTimer = setTimeout(step, 0);
  }
  function runInjected(clean, opts) {
    var box = document.getElementById('missionTextarea');
    if (box) {
      box.value = clean;
      box.dispatchEvent(new Event('input', { bubbles: true }));
      if (opts.autoRun !== false) {
        var btn = document.getElementById('runMissionBtn');
        if (btn) btn.click();
      }
      return;
    }
    // Fallback: drive the engine directly with minimal hooks.
    if (global.Nexus && Nexus.engine && Nexus.engine.startPipeline) {
      Nexus.engine.startPipeline({
        taskText: clean,
        hooks: {
          onUpdate: function () {},
          onLog: function () {},
          onToast: function () {},
          onNeedKey: function () {}
        }
      });
    }
  }
  global.__nexusInjectTask = function (text, opts) {
    opts = opts || {};
    var clean = String(text || '').trim();
    if (!clean) return false;
    injectQueue.push({ text: clean, opts: opts });
    drainInjectQueue();
    return true;
  };
  // Drain anything native parked before this script loaded.
  if (Array.isArray(global.__nexusPendingTasks)) {
    global.__nexusPendingTasks.splice(0).forEach(function (t) {
      if (t && t.text) global.__nexusInjectTask(t.text, t.opts || {});
    });
  }

  // Settings-page status line (bundled app only; stays empty on the web).
  if (handler) {
    const paint = () => {
      const el = document.getElementById('nativeBridgeStatus');
      if (el) {
        el.textContent = '本机能力已启用：日历 · 提醒事项 · 通知 · 语音朗读 · Alpine 沙盒 shell（智能体可通过「本机能力」工具调用）';
      }
    };
    if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', paint);
    else paint();
  }
})(window);
