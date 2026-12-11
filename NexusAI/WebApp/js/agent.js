/* NexusAI single-agent loop.
   One agent, native function calling, ~8 tools. All apple-* native
   commands, ffmpeg, browser, drives live behind shell_execute.
   Tool results are truncated to 4000 chars (head+tail) before being
   fed back; the full text is offloaded to /var/nexus/offloads/. */
(function (global) {
  'use strict';
  const Nexus = (global.Nexus = global.Nexus || {});
  const { state, util, store } = Nexus;

  const MAX_STEPS = 50;
  const RESULT_CAP = 4000;

  const TOOLS = [
    {
      type: 'function',
      function: {
        name: 'shell_execute',
        description: '在 Alpine Linux 沙盒里执行 shell 命令。原生能力都是命令：apple-weather（天气，裸跑按定位）、apple-calendar list、apple-reminders list、apple-contacts、apple-speak "文字"（朗读）、apple-clipboard get/set、apple-location、apple-photos、apple-music、ffmpeg、minis-browser-use navigate <url> / screenshot / snapshot、apple-drive（网盘）、nexus-proxy。每个命令加 --help 看用法。工作区 /var/nexus 持久化。',
        parameters: {
          type: 'object',
          properties: {
            tool_title: { type: 'string', description: '给用户看的简短标题，5-10 个字，如「获取当前天气」' },
            command: { type: 'string', description: '要执行的 shell 命令' },
            timeout_seconds: { type: 'number', description: '超时秒数，默认 120，上限 300' }
          },
          required: ['tool_title', 'command']
        }
      }
    },
    {
      type: 'function',
      function: {
        name: 'file_read',
        description: '读取沙盒里的文本文件（如 /var/nexus/...）。',
        parameters: {
          type: 'object',
          properties: {
            tool_title: { type: 'string', description: '给用户看的简短标题' },
            path: { type: 'string', description: '文件路径' }
          },
          required: ['tool_title', 'path']
        }
      }
    },
    {
      type: 'function',
      function: {
        name: 'file_write',
        description: '把文本写入沙盒文件（覆盖），父目录自动创建。',
        parameters: {
          type: 'object',
          properties: {
            tool_title: { type: 'string', description: '给用户看的简短标题' },
            path: { type: 'string', description: '文件路径' },
            content: { type: 'string', description: '文件内容' }
          },
          required: ['tool_title', 'path', 'content']
        }
      }
    },
    {
      type: 'function',
      function: {
        name: 'browser_use',
        description: '操作内置浏览器：navigate 打开网址，snapshot 看页面结构，screenshot 截图存 /var/nexus/browser/，click/type/fill 需先 snapshot 拿 ref。需要登录时不要索要密码/验证码/手机号，引导用户点「+」→「打开浏览器」自己登录。',
        parameters: {
          type: 'object',
          properties: {
            tool_title: { type: 'string', description: '给用户看的简短标题' },
            action: { type: 'string', description: 'navigate|snapshot|screenshot|click|type|fill|extract|tabs' },
            url: { type: 'string', description: 'navigate 时的网址' },
            args: { type: 'string', description: '其他动作的附加参数（原样拼到命令后）' }
          },
          required: ['tool_title', 'action']
        }
      }
    },
    {
      type: 'function',
      function: {
        name: 'memory_write',
        description: '把一条长期记忆存下来（用户偏好、重要事实），以后对话可读。',
        parameters: {
          type: 'object',
          properties: {
            tool_title: { type: 'string', description: '给用户看的简短标题' },
            text: { type: 'string', description: '要记住的内容，一句话' }
          },
          required: ['tool_title', 'text']
        }
      }
    },
    {
      type: 'function',
      function: {
        name: 'memory_get',
        description: '读取全部长期记忆。',
        parameters: {
          type: 'object',
          properties: {
            tool_title: { type: 'string', description: '给用户看的简短标题' }
          },
          required: ['tool_title']
        }
      }
    },
    {
      type: 'function',
      function: {
        name: 'schedule_task',
        description: '建定时任务：每天 hour:minute 执行 prompt（到点发通知并排队运行）。',
        parameters: {
          type: 'object',
          properties: {
            tool_title: { type: 'string', description: '给用户看的简短标题' },
            title: { type: 'string', description: '任务名' },
            prompt: { type: 'string', description: '到点要执行的任务描述' },
            hour: { type: 'number', description: '时 0-23' },
            minute: { type: 'number', description: '分 0-59' }
          },
          required: ['tool_title', 'title', 'prompt', 'hour', 'minute']
        }
      }
    },
    {
      type: 'function',
      function: {
        name: 'ask_user',
        description: '信息不足、必须由用户决定时，向用户提问并结束本轮。',
        parameters: {
          type: 'object',
          properties: {
            tool_title: { type: 'string', description: '给用户看的简短标题' },
            question: { type: 'string', description: '要问用户的问题' }
          },
          required: ['tool_title', 'question']
        }
      }
    }
  ];

  function systemPrompt() {
    const now = new Date();
    const dateStr = now.getFullYear() + '-' + String(now.getMonth() + 1).padStart(2, '0') +
      '-' + String(now.getDate()).padStart(2, '0');
    const memory = store.ls.getJson(store.MEMORY_KEY, []);
    let memBlock = '';
    if (Array.isArray(memory) && memory.length) {
      memBlock = '\n\n## 长期记忆\n' + memory.slice(-30).map((m) => '- ' + m).join('\n');
    }
    const skills = store.loadSkillsCache();
    let skillBlock = '';
    if (skills.length) {
      skillBlock = '\n\n## 技能\n沙盒 /var/nexus/skills/ 下有技能文件：' +
        skills.join('、') + '。任务相关时先用 file_read 读对应 .md 再照做。';
    }
    const soul = store.loadSoul().trim();
    const soulBlock = soul ? '\n\n## 用户自定义指令（灵魂）\n' + soul : '';
    return [
      '你是 NexusAI，运行在用户 iPhone 上的个人智能体，带一个 Alpine Linux 沙盒和原生系统能力。',
      '今天是 ' + dateStr + '。用户在深圳（除非工具结果显示别处）。',
      '',
      '## 工具',
      '用 shell_execute 跑命令。原生命令：apple-weather（裸跑按定位查天气）、apple-calendar list（日程）、apple-reminders list（提醒）、apple-contacts、apple-speak "文字"（朗读）、apple-clipboard get/set、apple-location、apple-photos、apple-music、ffmpeg、minis-browser-use（浏览器）、apple-drive（网盘）、nexus-proxy。命令 --help 看用法。工作区 /var/nexus 持久化，/root/workspace 是同一目录。',
      '每个工具调用必须带 tool_title：5-10 个字、中文、给用户看，如「获取当前天气」。',
      '用户通过「+」添加的附件存在沙盒 /var/nexus/inbox/，消息末尾会列出路径；按路径用工具读取，不要让用户重新发。',
      '',
      '## 执行纪律',
      '- 需要数据就立刻调工具，不要描述意图，不要说「我来帮你查」然后停下。',
      '- 只说查到的。没查的不要提，不要编造日程、新闻、数字。工具失败就如实说失败。',
      '- 回答简洁：结论先行，Markdown 列表呈现要点，不要写报告、不要复述工具原始 JSON。',
      '- 一次任务做完再回答；多步任务连续调工具，不要中途停下来汇报进度。',
      '- 同一命令/工具失败或无进展，不要原样重试：先分析原因、换方法；连续两次无进展就停下来如实汇报卡在哪。',
      '- 用户要求朗读/播报时，用 apple-speak 朗读你的最终回答全文。',
      '- 信息不足必须用户决定时用 ask_user。',
      '',
      '## 登录网站（硬规则）',
      '- 绝不索要用户的密码、验证码、手机号，也不要让用户把这些发到聊天里。',
      '- 需要登录网站时：先用 browser_use navigate 打开该站登录页，再用 ask_user 告诉用户：点输入框左侧「+」→「打开浏览器」（或右上角「…」→「打开浏览器」），在浏览器里自己完成登录（密码/验证码只输入浏览器），登录完关闭浏览器、回来发「好了」，你再继续。登录态会持久保存，下次不用再登。'
    ].join('\n') + memBlock + skillBlock + soulBlock;
  }

  function shellQuote(s) {
    return "'" + String(s).replace(/'/g, "'\\''") + "'";
  }
  function b64encode(text) {
    const bytes = new TextEncoder().encode(String(text));
    let bin = '';
    for (let i = 0; i < bytes.length; i += 32768) {
      bin += String.fromCharCode.apply(null, bytes.subarray(i, i + 32768));
    }
    return btoa(bin);
  }

  function formatShellResult(r) {
    const parts = [];
    if (r && r.stdout) parts.push(String(r.stdout));
    if (r && r.stderr) parts.push('[stderr]\n' + String(r.stderr));
    const code = r && typeof r.exitCode === 'number' ? r.exitCode : 0;
    parts.push('[exit ' + code + ']');
    return parts.join('\n');
  }

  async function truncateResult(text) {
    const s = String(text || '');
    if (s.length <= RESULT_CAP) return s;
    const head = s.slice(0, RESULT_CAP / 2);
    const tail = s.slice(-RESULT_CAP / 2);
    let note = '\n…[中间省略 ' + (s.length - RESULT_CAP) + ' 字符]…\n';
    // Skip offload for very large results: base64 in argv would blow
    // past ARG_MAX and burn memory for no benefit.
    if (s.length > 512 * 1024) {
      return head + note + '[全文过大未存档]\n' + tail;
    }
    try {
      const path = '/var/nexus/offloads/' + Date.now() + '.txt';
      await Nexus.native.shell(
        'mkdir -p /var/nexus/offloads && printf %s ' + shellQuote(b64encode(s)) +
        ' | base64 -d > ' + shellQuote(path), 60);
      note += '[全文已存 ' + path + '，需要时用 file_read 读]\n';
    } catch (_) { /* offload is best-effort */ }
    return head + note + tail;
  }

  async function executeTool(name, args, hooks) {
    const title = (args && args.tool_title) || name;
    if (name === 'shell_execute') {
      const cmd = String(args.command || '').trim();
      if (!cmd) return '命令为空，未执行。';
      if (hooks.onShellStart) hooks.onShellStart(cmd, title);
      try {
        const r = await Nexus.native.shell(
          store.envPrefix() + cmd, Math.min(300, args.timeout_seconds || 120));
        const text = formatShellResult(r);
        if (hooks.onShellDone) hooks.onShellDone(cmd, text, r && r.exitCode);
        return text;
      } catch (e) {
        if (hooks.onShellDone) hooks.onShellDone(cmd, String(e.message || e), 1);
        throw e;
      }
    }
    if (name === 'file_read') {
      if (!args.path) return '缺少 path，未执行。';
      const r = await Nexus.native.shell('cat ' + shellQuote(args.path), 60);
      return formatShellResult(r);
    }
    if (name === 'file_write') {
      if (!args.path) return '缺少 path，未执行。';
      if (String(args.content || '').length > 384 * 1024) {
        return '内容超过 384KB，单次写入会超 shell 参数上限。请分段追加写入（cat >> heredoc 或拆多个文件）。';
      }
      const dir = String(args.path).replace(/\/[^/]*$/, '') || '/';
      const r = await Nexus.native.shell(
        'mkdir -p ' + shellQuote(dir) + ' && printf %s ' +
        shellQuote(b64encode(args.content || '')) + ' | base64 -d > ' + shellQuote(args.path), 60);
      return formatShellResult(r);
    }
    if (name === 'browser_use') {
      const ACTIONS = ['navigate', 'snapshot', 'screenshot', 'click', 'type',
        'fill', 'extract', 'tabs', 'back', 'forward', 'reload', 'show', 'hide'];
      const action = ACTIONS.includes(args.action) ? args.action : 'snapshot';
      let cmd = 'minis-browser-use ' + action;
      if (args.url) cmd += ' ' + shellQuote(args.url);
      if (args.args) cmd += ' ' + String(args.args);
      if (hooks.onShellStart) hooks.onShellStart(cmd, title);
      try {
        const r = await Nexus.native.shell(store.envPrefix() + cmd, 180);
        const text = formatShellResult(r);
        if (hooks.onShellDone) hooks.onShellDone(cmd, text, r && r.exitCode);
        return text;
      } catch (e) {
        if (hooks.onShellDone) hooks.onShellDone(cmd, String(e.message || e), 1);
        throw e;
      }
    }
    if (name === 'memory_write') {
      const text = String(args.text || '').trim().slice(0, 500);
      if (!text) return '记忆内容为空，未保存。';
      const mem = store.ls.getJson(store.MEMORY_KEY, []);
      const arr = Array.isArray(mem) ? mem : [];
      if (arr.includes(text)) return '这条已经记过了：' + text;
      arr.push(text);
      if (!store.ls.setJson(store.MEMORY_KEY, arr.slice(-100))) {
        return '记忆保存失败：本地存储已满。';
      }
      return '已记住：' + text;
    }
    if (name === 'memory_get') {
      const mem = store.ls.getJson(store.MEMORY_KEY, []);
      return (Array.isArray(mem) && mem.length) ? mem.join('\n') : '（暂无长期记忆）';
    }
    if (name === 'schedule_task') {
      const hour = Math.floor(Number(args.hour));
      const minute = Math.floor(Number(args.minute));
      if (!(hour >= 0 && hour <= 23) || !(minute >= 0 && minute <= 59)) {
        return '定时任务时间无效：hour 须 0-23、minute 须 0-59，未创建。';
      }
      if (!args.title || !args.prompt) return '定时任务缺少 title/prompt，未创建。';
      const data = await Nexus.native.call('schedule', 'create', {
        title: args.title, kind: 'prompt', payload: args.prompt,
        hour, minute
      });
      return '定时任务已建：' + JSON.stringify(data);
    }
    if (name === 'ask_user') {
      return '__ASK_USER__' + String(args.question || '');
    }
    throw new Error('未知工具：' + name);
  }

  /* Repair a history so the API always sees a legal sequence.
     Persisted sessions keep assistant tool_calls + tool tool_call_id
     pairs, but the last-40 slice, an aborted turn, or an old build can
     leave orphans. Rules:
     - tool result with no matching pending tool_call id -> dropped
       (covers orphans and duplicates);
     - tool_calls left unanswered when the next non-tool message (or
       the end) arrives -> placeholder '已中断' results inserted;
     - malformed tool_calls entries (no id / no function name) stripped;
       an assistant left with none becomes a plain text message. */
  function sanitizeHistory(history) {
    const out = [];
    let pending = []; // tool_call ids awaiting results, in order
    const flushPending = () => {
      for (const id of pending) {
        out.push({ role: 'tool', tool_call_id: id, content: '（已中断，无结果）' });
      }
      pending = [];
    };
    for (const m of history || []) {
      if (!m || !m.role) continue;
      if (m.role === 'tool') {
        const idx = pending.indexOf(m.tool_call_id);
        if (idx === -1) continue; // orphan or duplicate result
        pending.splice(idx, 1);
        out.push({ role: 'tool', tool_call_id: m.tool_call_id, content: String(m.content || '') });
        continue;
      }
      flushPending();
      if (m.role === 'assistant' && Array.isArray(m.tool_calls) && m.tool_calls.length) {
        const calls = m.tool_calls.filter((tc) => tc && tc.id && tc.function && tc.function.name)
          .map((tc) => ({
            id: tc.id, type: 'function',
            function: { name: tc.function.name, arguments: tc.function.arguments || '{}' }
          }));
        if (calls.length) {
          out.push({ role: 'assistant', content: String(m.content || ''), tool_calls: calls });
          pending = calls.map((tc) => tc.id);
          continue;
        }
      }
      if (m.role === 'system') continue; // system prompt is rebuilt per turn
      const content = String(m.content || '');
      out.push({
        role: m.role,
        content: content || (m.role === 'assistant' ? '（无回复）' : '（空）')
      });
    }
    flushPending();
    return out;
  }

  /* Repeat guard: the model sometimes re-runs the identical call
     (same tool + same args, tool_title ignored) until the step cap.
     Rule: up to 3 consecutive identical calls execute (the 3rd gets a
     warning appended to its result); the 4th and beyond are NOT
     executed and are fed back a block notice telling the model to
     change method or report. Any different call resets the streak. */
  const REPEAT_LIMIT = 3;
  function callSignature(name, args) {
    const clean = {};
    for (const k of Object.keys(args || {}).sort()) {
      if (k === 'tool_title') continue;
      let v = args[k];
      if (typeof v === 'string') v = v.trim().replace(/\s+/g, ' ');
      clean[k] = v;
    }
    return name + '|' + JSON.stringify(clean);
  }
  function createRepeatGuard() {
    let lastSig = null;
    let streak = 0;
    return {
      // Returns {count, blocked} for this call.
      check(name, args) {
        const sig = callSignature(name, args);
        streak = (sig === lastSig) ? streak + 1 : 1;
        lastSig = sig;
        return { count: streak, blocked: streak > REPEAT_LIMIT };
      }
    };
  }

  /* Run one user turn. history: prior messages (OpenAI shape, no system).
     hooks: onText(fullText), onToolStart({title,name}), onToolDone({title,name,ms,ok,detail}),
            onShellStart(cmd,title), onShellDone(cmd,text,exitCode)
     Returns {messages: new messages appended this turn, usageTokens}. */
  async function runTurn(userText, history, hooks, opts) {
    hooks = hooks || {};
    opts = opts || {};
    const userMsg = { role: 'user', content: userText };
    // Vision images ride along for this turn only; the persisted
    // message (appended below) stays text so localStorage and later
    // turns never carry megabytes of base64.
    if (Array.isArray(opts.images) && opts.images.length) {
      userMsg.images = opts.images;
    }
    const messages = [{ role: 'system', content: systemPrompt() }]
      .concat(sanitizeHistory(history))
      .concat([userMsg]);
    const appended = [{ role: 'user', content: userText }];
    const repeatGuard = createRepeatGuard();
    let usageTokens = 0;
    let lastText = '';
    try {
      return await runSteps();
    } catch (e) {
      // Let the UI persist the partial turn (tool calls/results so far).
      if (e && typeof e === 'object' && !e.appended) e.appended = appended;
      throw e;
    }

    async function runSteps() {
    for (let step = 0; step < MAX_STEPS; step++) {
      if (state.abortCtrl && state.abortCtrl.signal.aborted) {
        throw new DOMException('Aborted', 'AbortError');
      }
      const resp = await Nexus.transport.requestChat({
        messages,
        tools: TOOLS,
        signal: state.abortCtrl ? state.abortCtrl.signal : undefined,
        onText: (full) => { lastText = full; if (hooks.onText) hooks.onText(full); }
      });
      usageTokens += resp.usageTokens || 0;
      store.recordUsage(state.api.model, resp.usageTokens || 0);
      lastText = resp.content || lastText;

      if (!resp.toolCalls || !resp.toolCalls.length) {
        const finalMsg = { role: 'assistant', content: resp.content || '' };
        appended.push(finalMsg);
        return { messages: appended, usageTokens, finalText: resp.content || '' };
      }

      const assistantMsg = {
        role: 'assistant',
        content: resp.content || '',
        tool_calls: resp.toolCalls
      };
      messages.push(assistantMsg);
      appended.push(assistantMsg);

      let askQuestion = null;
      for (const tc of resp.toolCalls) {
        let args = {};
        try { args = JSON.parse(tc.function.arguments || '{}'); } catch (_) {}
        const title = args.tool_title || tc.function.name;
        const started = performance.now();
        if (hooks.onToolStart) hooks.onToolStart({ title, name: tc.function.name });
        let resultText;
        let ok = true;
        const rep = repeatGuard.check(tc.function.name, args);
        if (rep.blocked) {
          ok = false;
          resultText = '已拦截：同一工具相同参数已连续调用 ' + rep.count +
            ' 次且无进展，本次未执行。不要再原样重试——换方法，或停下来向用户汇报卡在哪。';
        } else {
          try {
            resultText = await executeTool(tc.function.name, args, hooks);
          } catch (e) {
            if (e && e.name === 'AbortError') throw e;
            ok = false;
            resultText = '工具执行失败：' + (e.message || String(e));
          }
          if (rep.count === REPEAT_LIMIT) {
            resultText += '\n[提醒：这已是连续第 ' + REPEAT_LIMIT +
              ' 次相同调用。若仍无进展，下一次将被拦截，请换方法或汇报。]';
          }
        }
        const ms = Math.round(performance.now() - started);
        store.logEvent(ok ? 'tool' : 'tool-error',
          tc.function.name + '「' + title + '」' + ms + 'ms' + (ok ? '' : ' 失败'));
        if (hooks.onToolDone) {
          hooks.onToolDone({ title, name: tc.function.name, ms, ok, detail: resultText });
        }
        if (typeof resultText === 'string' && resultText.startsWith('__ASK_USER__')) {
          askQuestion = resultText.slice('__ASK_USER__'.length);
          resultText = '已向用户提问，等待回复。';
        }
        const toolMsg = {
          role: 'tool',
          tool_call_id: tc.id,
          content: await truncateResult(resultText)
        };
        messages.push(toolMsg);
        appended.push(toolMsg);
      }
      if (askQuestion != null) {
        const qMsg = { role: 'assistant', content: askQuestion };
        appended.push(qMsg);
        if (hooks.onText) hooks.onText(askQuestion);
        return { messages: appended, usageTokens, finalText: askQuestion };
      }
      // Next step: model sees tool results and continues / answers.
      if (hooks.onText) hooks.onText('');
      lastText = '';
    }
    const limitMsg = { role: 'assistant', content: '（已达单轮步数上限，先停在这里。需要继续就发「继续」。）' };
    appended.push(limitMsg);
    return { messages: appended, usageTokens, finalText: limitMsg.content };
    }
  }

  Nexus.agent = { TOOLS, runTurn, systemPrompt, sanitizeHistory, MAX_STEPS, createRepeatGuard, callSignature, REPEAT_LIMIT };
})(window);
