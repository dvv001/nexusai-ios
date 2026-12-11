/* NexusAI single-agent UI. */
(function (global) {
  'use strict';
  const Nexus = (global.Nexus = global.Nexus || {});
  const { state, util, store } = Nexus;
  const $ = (id) => document.getElementById(id);

  /* ===== Sessions ===== */
  let sessions = [];
  let currentId = null;
  const MAX_SESSIONS = 50;
  const MAX_MESSAGES_PER_SESSION = 200;
  let quotaWarned = false;

  function loadSessions() {
    const arr = store.ls.getJson(store.SESSIONS_KEY, []);
    sessions = (Array.isArray(arr) ? arr : [])
      .filter((s) => s && s.id)
      .map((s) => ({
        id: s.id,
        title: s.title || '新对话',
        createdAt: s.createdAt || Date.now(),
        updatedAt: s.updatedAt || s.createdAt || Date.now(),
        // Heal broken tool_call/tool pairing from older builds or
        // aborted turns so a damaged session can continue.
        messages: Nexus.agent.sanitizeHistory(
          Array.isArray(s.messages) ? s.messages : legacyMessages(s))
      }));
    sessions.sort((a, b) => b.updatedAt - a.updatedAt);
  }
  // Old multi-agent sessions stored turns; surface them read-only-ish as
  // plain user/assistant text so history is not lost or crashing.
  function legacyMessages(s) {
    const out = [];
    for (const t of s.turns || []) {
      if (t && t.task) out.push({ role: 'user', content: String(t.task) });
      const text = t && (t.finalText || t.output || t.summary);
      if (text) out.push({ role: 'assistant', content: String(text).slice(0, 4000) });
    }
    return out;
  }
  function saveSessions() {
    sessions.sort((a, b) => b.updatedAt - a.updatedAt);
    if (sessions.length > MAX_SESSIONS) sessions = sessions.slice(0, MAX_SESSIONS);
    for (const s of sessions) {
      if (s.messages.length > MAX_MESSAGES_PER_SESSION) {
        s.messages = Nexus.agent.sanitizeHistory(
          s.messages.slice(-MAX_MESSAGES_PER_SESSION));
      }
    }
    if (store.ls.setJson(store.SESSIONS_KEY, sessions)) return;
    // localStorage quota: shed oldest sessions / longest histories and
    // retry instead of silently losing the save.
    while (sessions.length > 1 && !store.ls.setJson(store.SESSIONS_KEY, sessions)) {
      // Shed in batches: re-stringifying the whole list per pop is O(n^2).
      sessions.length = Math.max(1, sessions.length - Math.max(1, Math.ceil(sessions.length / 4)));
    }
    if (!store.ls.setJson(store.SESSIONS_KEY, sessions) && sessions.length) {
      const s = sessions[0];
      while (s.messages.length > 10 &&
             !store.ls.setJson(store.SESSIONS_KEY, sessions)) {
        s.messages = Nexus.agent.sanitizeHistory(s.messages.slice(-Math.ceil(s.messages.length / 2)));
      }
    }
    if (!quotaWarned) {
      quotaWarned = true;
      store.logEvent('error', '本地存储已满，已自动裁剪旧会话');
      setTimeout(() => toast('本地存储已满，已自动裁剪旧会话'), 0);
    }
  }
  function currentSession() {
    return sessions.find((s) => s.id === currentId) || null;
  }
  function ensureSession(firstText) {
    let s = currentSession();
    if (!s) {
      s = {
        id: util.uid('sess'),
        title: String(firstText || '新对话').replace(/\s+/g, ' ').trim().slice(0, 28) || '新对话',
        createdAt: Date.now(), updatedAt: Date.now(), messages: []
      };
      sessions.unshift(s);
      currentId = s.id;
    }
    return s;
  }

  /* ===== Mini markdown ===== */
  function mdToHtml(md) {
    const lines = String(md || '').split('\n');
    let html = '';
    let inCode = false;
    let codeBuf = [];
    let listType = null;
    const inline = (s) => util.escHtml(s)
      .replace(/`([^`]+)`/g, '<code>$1</code>')
      .replace(/\*\*([^*]+)\*\*/g, '<strong>$1</strong>');
    const closeList = () => { if (listType) { html += '</' + listType + '>'; listType = null; } };
    for (const line of lines) {
      if (/^\s*```/.test(line)) {
        if (inCode) {
          html += '<pre><code>' + util.escHtml(codeBuf.join('\n')) + '</code></pre>';
          codeBuf = []; inCode = false;
        } else { closeList(); inCode = true; }
        continue;
      }
      if (inCode) { codeBuf.push(line); continue; }
      const h = line.match(/^(#{1,3})\s+(.*)$/);
      const ul = line.match(/^\s*[-*]\s+(.*)$/);
      const ol = line.match(/^\s*\d+[.、]\s+(.*)$/);
      if (h) {
        closeList();
        const lvl = h[1].length;
        html += '<h' + lvl + '>' + inline(h[2]) + '</h' + lvl + '>';
      } else if (ul || ol) {
        const want = ul ? 'ul' : 'ol';
        if (listType !== want) { closeList(); html += '<' + want + '>'; listType = want; }
        html += '<li>' + inline((ul || ol)[1]) + '</li>';
      } else if (line.trim()) {
        closeList();
        html += '<p>' + inline(line) + '</p>';
      } else {
        closeList();
      }
    }
    if (inCode) html += '<pre><code>' + util.escHtml(codeBuf.join('\n')) + '</code></pre>';
    closeList();
    return html;
  }

  /* ===== Rendering ===== */
  const stream = $('chatStream');
  function nearBottom() {
    return stream.scrollHeight - stream.scrollTop - stream.clientHeight < 140;
  }
  function scrollBottom(force) {
    if (force || nearBottom()) stream.scrollTop = stream.scrollHeight;
  }

  function renderEmpty() {
    stream.innerHTML = '<div class="empty-hint"><span class="mark">◆</span><br>问我任何事，我会自己调工具去做。<br>试试「今天天气」</div>';
  }
  function userBubble(text) {
    const d = document.createElement('div');
    d.className = 'msg-user';
    d.innerHTML = '<div class="bubble"></div>';
    d.firstChild.textContent = text;
    stream.appendChild(d);
    scrollBottom();
    return d;
  }
  function assistantBlock() {
    const d = document.createElement('div');
    d.className = 'msg-assistant';
    d.innerHTML = '<div class="assistant-name"><span class="spark">◆</span>NexusAI</div>' +
      '<div class="tool-zone"></div><div class="assistant-body"></div>';
    stream.appendChild(d);
    scrollBottom();
    return {
      el: d,
      toolZone: d.querySelector('.tool-zone'),
      body: d.querySelector('.assistant-body')
    };
  }
  const TERMINAL_ICON = '<svg viewBox="0 0 24 24" width="18" height="18" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><rect x="3" y="4" width="18" height="16" rx="3"/><path d="M7 9l3 3-3 3M13 15h4"/></svg>';
  function toolPill(zone, title) {
    const wrap = document.createElement('div');
    const pill = document.createElement('button');
    pill.className = 'tool-pill running';
    pill.innerHTML = '<span class="ticon">' + TERMINAL_ICON + '</span>' +
      '<span class="ttitle"></span><span class="tdur"></span>';
    pill.querySelector('.ttitle').textContent = title;
    const detail = document.createElement('pre');
    detail.className = 'tool-detail hidden';
    pill.addEventListener('click', () => detail.classList.toggle('hidden'));
    wrap.appendChild(pill);
    wrap.appendChild(detail);
    zone.appendChild(wrap);
    scrollBottom();
    return {
      done(ms, ok, detailText) {
        pill.classList.remove('running');
        if (!ok) pill.classList.add('failed');
        pill.querySelector('.tdur').textContent = !ms ? '' :
          ms >= 1000 ? (ms / 1000).toFixed(ms >= 10000 ? 0 : 1) + 's' : ms + 'ms';
        detail.textContent = String(detailText || '').slice(0, 8000);
      }
    };
  }

  function renderSession() {
    const s = currentSession();
    $('sessionTitle').textContent = s ? s.title : '新对话';
    stream.innerHTML = '';
    if (!s || !s.messages.length) { renderEmpty(); updateCtxLine(); return; }
    // Render only the tail of very long sessions; full history stays saved.
    const RENDER_CAP = 120;
    const msgs = s.messages.length > RENDER_CAP
      ? s.messages.slice(-RENDER_CAP) : s.messages;
    if (msgs.length < s.messages.length) {
      const hint = document.createElement('div');
      hint.className = 'empty-hint';
      hint.textContent = '（更早的 ' + (s.messages.length - msgs.length) + ' 条消息未显示）';
      stream.appendChild(hint);
    }
    let block = null;
    for (const m of msgs) {
      if (m.role === 'user') { userBubble(m.content); block = null; }
      else if (m.role === 'assistant') {
        if (!block) block = assistantBlock();
        if (m.tool_calls) {
          for (const tc of m.tool_calls) {
            let title = tc.function.name;
            try { title = JSON.parse(tc.function.arguments || '{}').tool_title || title; } catch (_) {}
            const p = toolPill(block.toolZone, title);
            p.done(0, true, '');
            p.el = null;
          }
        }
        if (m.content) {
          const seg = document.createElement('div');
          seg.innerHTML = mdToHtml(m.content);
          block.body.appendChild(seg);
        }
      } else if (m.role === 'tool' && block) {
        // Results arrive in call order: fill the FIRST empty detail.
        const details = block.toolZone.querySelectorAll('.tool-detail');
        for (const d of details) {
          if (!d.textContent) { d.textContent = String(m.content || '').slice(0, 8000); break; }
        }
      }
    }
    scrollBottom(true);
    updateCtxLine();
  }

  /* ===== Context usage line ===== */
  function updateCtxLine(extraTokens) {
    const s = currentSession();
    let tokens = extraTokens || 0;
    if (s) {
      for (const m of s.messages.slice(-40)) tokens += util.estimateTokens(m.content || '');
    }
    tokens += util.estimateTokens(Nexus.agent.systemPrompt());
    const win = store.contextWindow(state.api.model);
    const pct = Math.min(100, Math.round(tokens / win * 100));
    $('ctxLine').textContent = '上下文已用 ' + pct + '% · ' +
      util.fmtTokens(tokens) + ' / ' + util.fmtTokens(win);
  }

  /* ===== Floating terminal ===== */
  let termTimer = null;
  let termStartedAt = 0;
  let termSuppressed = false;
  function termShow(cmd) {
    if (termSuppressed) return;
    const f = $('termFloat');
    $('termTitle').textContent = '$ ' + cmd;
    $('termBody').textContent = '';
    f.classList.remove('hidden');
    positionTerm();
    termStartedAt = Date.now();
    clearInterval(termTimer);
    termTimer = setInterval(() => {
      $('termElapsed').textContent = ((Date.now() - termStartedAt) / 1000).toFixed(1) + 's';
    }, 100);
  }
  function termDone(text) {
    clearInterval(termTimer);
    $('termElapsed').textContent = ((Date.now() - termStartedAt) / 1000).toFixed(1) + 's';
    const lines = String(text || '').split('\n');
    $('termBody').textContent = lines.slice(-12).join('\n');
    positionTerm();
  }
  function positionTerm() {
    const wrap = $('composerWrap');
    const f = $('termFloat');
    f.style.bottom = (wrap.offsetHeight + 10) + 'px';
  }
  $('termClose').addEventListener('click', () => {
    $('termFloat').classList.add('hidden');
    termSuppressed = true; // stay closed for the rest of this turn
    clearInterval(termTimer);
  });

  /* ===== Toast / sheet ===== */
  let toastTimer = null;
  function toast(text) {
    const t = $('toast');
    t.textContent = text;
    t.classList.remove('hidden');
    clearTimeout(toastTimer);
    toastTimer = setTimeout(() => t.classList.add('hidden'), 2600);
  }
  function openSheet(rows) {
    const sheet = $('sheet');
    sheet.innerHTML = '';
    for (const row of rows) {
      const b = document.createElement('button');
      b.className = 'sheet-row' + (row.danger ? ' danger' : '');
      b.innerHTML = util.escHtml(row.label) +
        (row.sub ? '<span class="sub">' + util.escHtml(row.sub) + '</span>' : '');
      b.addEventListener('click', () => { closeSheet(); row.onTap(); });
      sheet.appendChild(b);
    }
    $('sheetScrim').classList.remove('hidden');
    sheet.classList.remove('hidden');
  }
  function closeSheet() {
    $('sheetScrim').classList.add('hidden');
    $('sheet').classList.add('hidden');
  }
  $('sheetScrim').addEventListener('click', closeSheet);

  /* ===== Attachments (js/attach.js): files/photos/camera -> sandbox
     inbox, chips above the composer, paths ride in the message. ===== */
  let pendingAttachments = []; // {id,status,name,size,kind,path,dataUrl}
  const ATTACH_ICONS = { image: '▦', video: '▶', file: '▤' };
  function attachVision(att) {
    return att.kind === 'image' && Boolean(att.dataUrl) &&
      Nexus.attach.modelSupportsVision(state.api.model);
  }
  function renderAttachBar() {
    const bar = $('attachBar');
    bar.innerHTML = '';
    bar.classList.toggle('hidden', !pendingAttachments.length);
    for (const att of pendingAttachments) {
      const chip = document.createElement('div');
      chip.className = 'attach-chip' + (att.status === 'saving' ? ' saving' : '');
      let meta;
      if (att.status === 'saving') meta = '保存到沙盒中…';
      else if (att.kind === 'image') {
        meta = Nexus.attach.fmtSize(att.size) +
          (attachVision(att) ? ' · 随消息发送' : ' · 已存沙盒');
      } else {
        meta = Nexus.attach.fmtSize(att.size) + ' · 已存沙盒';
      }
      chip.innerHTML = '<span class="a-ic">' + (ATTACH_ICONS[att.kind] || '▤') + '</span>' +
        '<span class="a-main"><span class="a-name"></span>' +
        '<span class="a-meta"></span></span>' +
        '<button class="a-del" aria-label="移除附件">×</button>';
      chip.querySelector('.a-name').textContent = att.name;
      chip.querySelector('.a-meta').textContent = meta;
      chip.querySelector('.a-del').addEventListener('click', () => {
        pendingAttachments = pendingAttachments.filter((a) => a.id !== att.id);
        renderAttachBar();
        syncComposer();
        if (att.path) {
          Nexus.native.shell('rm -f ' + util.shellQuote(att.path), 30).catch(() => {});
        }
      });
      bar.appendChild(chip);
    }
    positionTerm();
  }
  async function addFiles(fileList) {
    const files = Array.from(fileList || []);
    if (!files.length) return;
    if (pendingAttachments.length + files.length > 10) {
      toast('一次最多带 10 个附件');
      return;
    }
    // Dedupe against pending chips and whatever already sits in inbox.
    const taken = new Set(pendingAttachments.map((a) => a.name));
    try {
      const r = await Nexus.native.shell(
        'ls ' + util.shellQuote(Nexus.attach.INBOX_DIR) + ' 2>/dev/null', 30);
      String(r.stdout || '').split('\n').forEach((n) => { if (n.trim()) taken.add(n.trim()); });
    } catch (_) { /* saveToInbox will surface bridge errors per file */ }
    for (const file of files) {
      const att = {
        id: util.uid('att'), status: 'saving',
        name: Nexus.attach.safeName(file.name), size: file.size,
        kind: Nexus.attach.kindOf(file), path: null, dataUrl: null
      };
      pendingAttachments.push(att);
      renderAttachBar();
      syncComposer();
      try {
        const saved = await Nexus.attach.saveToInbox(file, {
          shell: (cmd, t) => Nexus.native.shell(cmd, t),
          quote: util.shellQuote,
          taken
        });
        Object.assign(att, saved, { status: 'ready' });
        if (!pendingAttachments.includes(att)) {
          // Removed while saving: don't leave an orphan in the inbox.
          Nexus.native.shell('rm -f ' + util.shellQuote(saved.path), 30).catch(() => {});
        }
      } catch (e) {
        pendingAttachments = pendingAttachments.filter((a) => a.id !== att.id);
        toast(e.message || String(e));
        store.logEvent('error', '附件保存失败：' + (e.message || e));
      }
      renderAttachBar();
      syncComposer();
    }
  }
  function pickFiles(mode) {
    const input = document.createElement('input');
    input.type = 'file';
    input.style.display = 'none';
    if (mode === 'media') { input.accept = 'image/*,video/*'; input.multiple = true; }
    else if (mode === 'camera') { input.accept = 'image/*'; input.capture = 'environment'; }
    else { input.multiple = true; } // any file
    const cleanup = () => setTimeout(() => input.remove(), 500);
    input.addEventListener('change', () => { addFiles(input.files); cleanup(); });
    input.addEventListener('cancel', cleanup);
    document.body.appendChild(input);
    input.click();
  }

  /* ===== Top-right menu / model / plus / slash ===== */
  $('menuBtn').addEventListener('click', () => {
    openSheet([
      { label: '新对话', onTap: () => { currentId = null; renderSession(); } },
      {
        label: '打开浏览器', sub: '接管/登录，登录态持久',
        onTap: async () => {
          try { await Nexus.native.call('browser', 'show', {}); }
          catch (e) { toast(e.message); }
        }
      },
      { label: '设置', onTap: openSettings }
    ]);
  });
  $('modelBtn').addEventListener('click', openSettings);
  $('plusBtn').addEventListener('click', () => {
    openSheet([
      {
        label: '添加文件', sub: '任意文件，存入沙盒 /var/nexus/inbox（单文件 ≤20 MB）',
        onTap: () => pickFiles('file')
      },
      {
        label: '选择照片和视频', sub: '图片随消息发送（模型支持时），视频存沙盒',
        onTap: () => pickFiles('media')
      },
      {
        label: '拍照', sub: '拍一张发给 agent',
        onTap: () => pickFiles('camera')
      },
      {
        label: '打开浏览器', sub: '与 agent 共用标签页',
        onTap: async () => {
          try { await Nexus.native.call('browser', 'show', {}); }
          catch (e) { toast(e.message); }
        }
      },
      {
        label: '绑定外部文件夹', sub: '挂到沙盒 /var/external',
        onTap: async () => {
          try { await Nexus.native.call('workspace', 'pickFolder', {}); toast('已绑定，下次打开 App 生效'); }
          catch (e) { toast(e.message); }
        }
      },
      { label: '设置', onTap: openSettings }
    ]);
  });
  $('slashBtn').addEventListener('click', () => {
    const box = $('missionTextarea');
    openSheet([
      { label: '/天气', sub: '查今天天气', onTap: () => { box.value = '今天天气'; syncComposer(); box.focus(); } },
      { label: '/日程', sub: '看今天日程和提醒', onTap: () => { box.value = '看一下我今天的日程和提醒'; syncComposer(); box.focus(); } },
      { label: '/沙盒', sub: '看沙盒状态', onTap: () => { box.value = '在沙盒运行 uname -a 和 df -h，把结果告诉我'; syncComposer(); box.focus(); } }
    ]);
  });
  let micBusy = false;
  $('micBtn').addEventListener('click', async () => {
    if (micBusy) return;
    if (state.isExecuting) { toast('本轮还在运行，结束后再听写'); return; }
    micBusy = true;
    // Voice input via native listen command in the sandbox.
    toast('听写中…说完稍等');
    try {
      const r = await Nexus.native.shell('apple-listen', 60);
      let text = '';
      try {
        const j = JSON.parse(String(r.stdout || '').trim().split('\n').pop());
        text = (j.data && (j.data.text || j.data.transcript)) || j.text || '';
      } catch (_) { text = String(r.stdout || '').trim(); }
      if (text) {
        const box = $('missionTextarea');
        box.value = box.value ? box.value.replace(/\s+$/, '') + ' ' + text : text;
        syncComposer();
        box.focus();
      } else {
        toast('没听清，再试一次');
      }
    } catch (e) { toast('语音不可用：' + e.message); }
    finally { micBusy = false; }
  });

  /* ===== Settings (js/settings.js) ===== */
  function openSettings() { Nexus.settings.open(); }
  $('backBtn').addEventListener('click', showHome);

  /* ===== Model paint ===== */
  function paintModel() {
    $('modelName').textContent = state.api.model || '未配置模型';
    $('modelDot').className = state.api.apiKey ? '' : 'off';
    $('modelDot').id = 'modelDot';
  }

  /* ===== Composer + send ===== */
  const box = $('missionTextarea');
  const sendBtn = $('runMissionBtn');
  function syncComposer() {
    box.style.height = 'auto';
    box.style.height = Math.min(box.scrollHeight, 120) + 'px';
    const hasReadyAtt = pendingAttachments.some((a) => a.status === 'ready');
    const hasSavingAtt = pendingAttachments.some((a) => a.status === 'saving');
    sendBtn.classList.toggle('ready',
      (Boolean(box.value.trim()) || hasReadyAtt) && !hasSavingAtt && !state.isExecuting);
    sendBtn.classList.toggle('stop', state.isExecuting);
    const wantIcon = state.isExecuting ? '■' : '↑';
    if (sendBtn.dataset.icon !== wantIcon) {
      sendBtn.dataset.icon = wantIcon;
      sendBtn.textContent = wantIcon;
    }
    positionTerm();
  }
  box.addEventListener('input', syncComposer);
  box.addEventListener('keydown', (e) => {
    if (e.key === 'Enter' && !e.shiftKey && !e.isComposing) {
      e.preventDefault();
      sendBtn.click();
    }
  });

  sendBtn.addEventListener('click', async () => {
    if (state.isExecuting) {
      if (state.abortCtrl) state.abortCtrl.abort();
      return;
    }
    const text = box.value.trim();
    const atts = pendingAttachments.filter((a) => a.status === 'ready');
    if (!text && !atts.length) return;
    if (pendingAttachments.some((a) => a.status === 'saving')) {
      toast('附件还在保存到沙盒，稍等一下');
      return;
    }
    const vision = Nexus.attach.modelSupportsVision(state.api.model);
    atts.forEach((a) => { a.vision = vision; });
    const sendText = (text || '请查看附件。') + Nexus.attach.buildAttachmentNote(atts);
    const images = atts
      .filter((a) => a.kind === 'image' && a.vision && a.dataUrl)
      .map((a) => ({ dataUrl: a.dataUrl }));
    pendingAttachments = [];
    renderAttachBar();
    $('homePage').classList.add('hidden');
    Nexus.settings.close();
    closeTerminal();
    box.value = '';
    const session = ensureSession(text || (atts[0] && atts[0].name));
    $('sessionTitle').textContent = session.title;
    const empty = stream.querySelector('.empty-hint');
    if (empty) empty.remove();
    userBubble(text + (atts.length
      ? (text ? '\n' : '') + atts.map((a) =>
          '附件：' + a.name + '（' + Nexus.attach.fmtSize(a.size) + '）').join('\n')
      : ''));
    const block = assistantBlock();
    block.body.innerHTML = '<span class="typing">思考中…</span>';

    state.isExecuting = true;
    state.abortCtrl = new AbortController();
    termSuppressed = false;
    syncComposer();

    const pills = new Map();
    let pillSeq = 0;
    let streamRenderAt = 0;
    let streamPending = null;
    let streamTimer = null;
    const renderStreamText = (full) => {
      const stick = nearBottom();
      block.body.innerHTML = full ? mdToHtml(full) : '<span class="typing">思考中…</span>';
      if (stick) scrollBottom(true);
    };
    try {
      const history = session.messages.slice(-40);
      const result = await Nexus.agent.runTurn(sendText, history, {
        onText: (full) => {
          // Throttle markdown re-render during streaming; the final
          // text is rendered unconditionally after runTurn returns.
          const now = Date.now();
          if (now - streamRenderAt >= 90) {
            streamRenderAt = now;
            renderStreamText(full);
          } else {
            streamPending = full;
            if (!streamTimer) {
              streamTimer = setTimeout(() => {
                streamTimer = null;
                streamRenderAt = Date.now();
                if (streamPending != null) renderStreamText(streamPending);
                streamPending = null;
              }, 90);
            }
          }
        },
        onToolStart: ({ title }) => {
          pills.set(++pillSeq, toolPill(block.toolZone, title));
        },
        onToolDone: ({ ms, ok, detail }) => {
          const p = pills.get(pillSeq);
          if (p) p.done(ms, ok, detail);
        },
        onShellStart: (cmd) => termShow(cmd),
        onShellDone: (cmd, text2) => termDone(text2)
      }, { images });
      clearTimeout(streamTimer); streamTimer = null; streamPending = null;
      session.messages = session.messages.concat(result.messages);
      session.updatedAt = Date.now();
      saveSessions();
      block.body.innerHTML = result.finalText
        ? mdToHtml(result.finalText)
        : '<span class="typing">（模型没有返回内容）</span>';
    } catch (e) {
      clearTimeout(streamTimer); streamTimer = null; streamPending = null;
      // Persist whatever the turn produced before it stopped/failed
      // (user msg, tool calls + results) so history stays truthful
      // and the visible bubbles do not vanish on reload.
      const partial = (e && Array.isArray(e.appended) && e.appended.length)
        ? e.appended : [{ role: 'user', content: sendText }];
      if (e && e.name === 'AbortError') {
        block.body.innerHTML += '<div class="error-line">已停止</div>';
        session.messages = Nexus.agent.sanitizeHistory(
          session.messages.concat(partial, [{ role: 'assistant', content: '（已停止）' }]));
        session.updatedAt = Date.now();
        saveSessions();
        store.logEvent('info', '用户停止了本轮');
      } else {
        const msg = e.message || String(e);
        block.body.innerHTML = '<div class="error-line">' + util.escHtml(msg) + '</div>';
        session.messages = Nexus.agent.sanitizeHistory(
          session.messages.concat(partial, [{ role: 'assistant', content: '（出错：' + msg + '）' }]));
        session.updatedAt = Date.now();
        saveSessions();
        store.logEvent('error', msg);
        if (!state.api.apiKey) openSettings();
      }
    } finally {
      state.isExecuting = false;
      state.abortCtrl = null;
      syncComposer();
      updateCtxLine();
      scrollBottom(true);
    }
  });


  /* ===== Home: session list ===== */
  const HOME_COLORS = [
    ['#d9edea', '#0d7a6f'], ['#dcebee', '#155e75'], ['#e4e9e4', '#3f6212'],
    ['#e8e2d5', '#92600a'], ['#dde6e8', '#334155'], ['#d9edea', '#0f766e']
  ];
  function sessionSummary(s) {
    for (let i = s.messages.length - 1; i >= 0; i--) {
      const m = s.messages[i];
      if ((m.role === 'assistant' || m.role === 'user') && m.content) {
        return String(m.content).replace(/[#*>`\-]/g, ' ').replace(/\s+/g, ' ').trim().slice(0, 60);
      }
    }
    return '暂无消息';
  }
  function relTime(ts) {
    const now = new Date(); const d = new Date(ts);
    const mins = Math.floor((now - d) / 60000);
    if (mins < 1) return '刚刚'; // also covers future timestamps
    if (mins < 60) return mins + ' 分钟前';
    const sameDay = d.toDateString() === now.toDateString();
    if (sameDay) return Math.floor(mins / 60) + ' 小时前';
    const y = new Date(now); y.setDate(now.getDate() - 1);
    if (d.toDateString() === y.toDateString()) return '昨天';
    if (now - d < 7 * 86400000) return '星期' + '日一二三四五六'[d.getDay()];
    return d.getDate() + '/' + (d.getMonth() + 1);
  }
  function groupOf(ts) {
    const now = new Date(); const d = new Date(ts);
    if (d > now) return '今天';
    if (d.toDateString() === now.toDateString()) return '今天';
    const monday = new Date(now); monday.setHours(0, 0, 0, 0);
    monday.setDate(now.getDate() - ((now.getDay() + 6) % 7));
    if (d >= monday) return '本周';
    if (d.getFullYear() === now.getFullYear() && d.getMonth() === now.getMonth()) return '本月';
    return '更早';
  }
  function renderHome() {
    const q = ($('homeSearch').value || '').trim().toLowerCase();
    const list = $('homeList');
    list.innerHTML = '';
    const items = sessions.filter((s) => !q ||
      s.title.toLowerCase().includes(q) || sessionSummary(s).toLowerCase().includes(q));
    if (!items.length) {
      list.innerHTML = '<div class="home-empty"><span class="mark">◆</span><br>' +
        (q ? '没有匹配的对话' : '还没有对话，点右下角开始') + '</div>';
      return;
    }
    let lastGroup = null;
    for (const s of items) {
      const g = groupOf(s.updatedAt);
      if (g !== lastGroup) {
        lastGroup = g;
        const h = document.createElement('div');
        h.className = 'home-group'; h.textContent = g;
        list.appendChild(h);
      }
      let hash = 0;
      for (const ch of s.id) hash = (hash * 31 + ch.charCodeAt(0)) >>> 0;
      const [bg, fg] = HOME_COLORS[hash % HOME_COLORS.length];
      const row = document.createElement('div');
      row.className = 'home-row';
      const initial = util.escHtml((s.title || '◆').trim().charAt(0) || '◆');
      row.innerHTML = '<div class="home-ic" style="background:' + bg + ';color:' + fg + '">' + initial + '</div>' +
        '<div class="home-main"><div class="home-tt"></div><div class="home-sum"></div></div>' +
        '<div class="home-when">' + relTime(s.updatedAt) + '</div>' +
        '<button class="home-del" aria-label="删除">×</button>';
      row.querySelector('.home-tt').textContent = s.title;
      row.querySelector('.home-sum').textContent = sessionSummary(s);
      row.addEventListener('click', () => {
        currentId = s.id;
        $('homePage').classList.add('hidden');
        renderSession();
      });
      row.querySelector('.home-del').addEventListener('click', (e) => {
        e.stopPropagation();
        openSheet([
          {
            label: '删除对话「' + s.title + '」', danger: true,
            onTap: () => {
              sessions = sessions.filter((x) => x.id !== s.id);
              if (currentId === s.id) currentId = null;
              saveSessions();
              renderHome();
            }
          },
          { label: '取消', onTap: () => {} }
        ]);
      });
      list.appendChild(row);
    }
  }
  function showHome() {
    $('homeMenu').classList.add('hidden');
    renderHome();
    $('homePage').classList.remove('hidden');
  }
  $('homeSettingsBtn').addEventListener('click', openSettings);
  $('homeNewBtn').addEventListener('click', () => {
    currentId = null;
    $('homePage').classList.add('hidden');
    renderSession();
    $('missionTextarea').focus();
  });
  $('homeSearchBtn').addEventListener('click', () => {
    const w = $('homeSearchWrap');
    w.classList.toggle('hidden');
    if (!w.classList.contains('hidden')) $('homeSearch').focus();
    else { $('homeSearch').value = ''; renderHome(); }
  });
  $('homeSearch').addEventListener('input', renderHome);
  $('homeTermBtn').addEventListener('click', (e) => {
    e.stopPropagation();
    $('homeMenu').classList.toggle('hidden');
  });
  document.addEventListener('click', (e) => {
    if (!$('homeMenu').classList.contains('hidden') &&
        !$('homeMenu').contains(e.target)) $('homeMenu').classList.add('hidden');
  });
  async function showRootfsInfo() {
    toast('读取中…');
    try {
      const r = await Nexus.native.shell(
        "df -h / /var/nexus 2>/dev/null; echo ---; " +
        "du -sh /var/nexus 2>/dev/null; " +
        "find /var/nexus -type f 2>/dev/null | wc -l; " +
        "ls /var/nexus 2>/dev/null | head -20", 60);
      openSheet([{ label: '沙盒空间 / 工作区', sub: String(r.stdout || '').trim().slice(0, 900) || '无输出', onTap: () => {} }]);
    } catch (e) { toast(e.message); }
  }
  $('homeMenu').addEventListener('click', async (e) => {
    const btn = e.target.closest('button[data-act]');
    if (!btn) return;
    $('homeMenu').classList.add('hidden');
    const act = btn.dataset.act;
    if (act === 'terminal') openTerminal();
    else if (act === 'rootfs') showRootfsInfo();
    else if (act === 'browser') {
      try { await Nexus.native.call('browser', 'show', {}); } catch (err) { toast(err.message); }
    } else if (act === 'settings') openSettings();
  });

  /* ===== Full-screen terminal: one scrolling stream.
     Output and the live input line share one scroll area; the prompt
     starts at the top and each command echoes, prints, and drops a
     fresh prompt below it — no input box pinned to the bottom.
     Execution is whole-command over the shell bridge (no PTY). ===== */
  let termCwd = '/root';
  let termHist = [];
  let termHistIdx = -1;
  let termQueue = [];
  let termRunning = false;
  let termDiscard = false; // ^C during a run: drop its output when it lands
  const termScrollEl = () => $('termScroll');
  function termScrollBottom() {
    const el = termScrollEl();
    el.scrollTop = el.scrollHeight;
  }
  function termPrint(text, cls) {
    const out = $('termPageOut');
    if (cls) {
      const span = document.createElement('span');
      span.className = cls;
      span.textContent = text;
      out.appendChild(span);
    } else {
      out.appendChild(document.createTextNode(text));
    }
    // Cap retained scrollback so a huge output cannot bloat the DOM.
    while (out.childNodes.length > 400) out.removeChild(out.firstChild);
    termScrollBottom();
  }
  function termPromptText() {
    const p = termCwd === '/root' ? '~' : termCwd;
    return 'root@nexus:' + p + '#';
  }
  function termSyncLine() {
    $('termPrompt').textContent = termPromptText();
    const input = $('termPageInput');
    input.style.height = 'auto';
    input.style.height = Math.min(input.scrollHeight, 96) + 'px';
  }
  function openTerminal() {
    $('terminalPage').classList.remove('hidden');
    termSyncLine();
    termScrollBottom();
    setTimeout(() => $('termPageInput').focus(), 60);
  }
  function closeTerminal() {
    if ($('terminalPage').classList.contains('hidden')) return;
    $('terminalPage').classList.add('hidden');
    $('termPageInput').blur();
  }
  $('termPageClose').addEventListener('click', closeTerminal);
  $('termPageClear').addEventListener('click', () => {
    $('termPageOut').innerHTML = '';
    termSyncLine();
    $('termPageInput').focus();
  });
  // Tap anywhere in the stream focuses the live input line.
  termScrollEl().addEventListener('click', () => {
    if (!window.getSelection || !String(window.getSelection())) {
      $('termPageInput').focus();
    }
  });
  async function execTermCommand(raw) {
    const cmd = raw.trim();
    termPrint(termPromptText() + ' ', 't-prompt');
    termPrint(raw + '\n');
    if (!cmd) return;
    if (cmd === 'clear') { $('termPageOut').innerHTML = ''; return; }
    if (cmd === 'exit') { closeTerminal(); return; }
    try {
      const wrapped = store.envPrefix() +
        'cd ' + util.shellQuote(termCwd) + ' 2>/dev/null; ' + cmd +
        '; echo "__NEXUS_CWD__$PWD"';
      const r = await Nexus.native.shell(wrapped, 180);
      if (termDiscard) { termDiscard = false; return; }
      let out = String(r.stdout || '');
      const m = out.match(/__NEXUS_CWD__(.*)\n?$/);
      if (m) { termCwd = m[1].trim() || termCwd; out = out.slice(0, m.index); }
      if (out.length > 120000) out = '…[输出过长，只显示最后部分]\n' + out.slice(-120000);
      if (out) termPrint(out.endsWith('\n') ? out : out + '\n');
      let err = String(r.stderr || '');
      if (err.length > 30000) err = err.slice(-30000);
      if (err) termPrint(err.endsWith('\n') ? err : err + '\n', 't-err');
      if (r.exitCode) termPrint('[exit ' + r.exitCode + ']\n', 't-err');
    } catch (e) {
      if (!termDiscard) termPrint('错误：' + e.message + '\n', 't-err');
      termDiscard = false;
    }
  }
  async function drainTermQueue() {
    if (termRunning) return;
    termRunning = true;
    try {
      while (termQueue.length) {
        await execTermCommand(termQueue.shift());
        termSyncLine();
        termScrollBottom();
      }
    } finally {
      termRunning = false;
      termSyncLine();
      termScrollBottom();
    }
  }
  function submitTermLine() {
    const input = $('termPageInput');
    const raw = input.value;
    input.value = '';
    termSyncLine();
    const cmd = raw.trim();
    if (cmd && termHist[termHist.length - 1] !== cmd) termHist.push(cmd);
    termHistIdx = termHist.length;
    if (Nexus.native.shellPending && Nexus.native.shellPending() > 0 && cmd) {
      termPrint('（沙盒忙，命令已排队）\n');
    }
    termQueue.push(raw);
    drainTermQueue();
  }
  $('termPageInput').addEventListener('keydown', (e) => {
    if (e.key === 'Enter' && !e.shiftKey && !e.isComposing) {
      e.preventDefault();
      submitTermLine();
    } else if (e.key === 'ArrowUp' && !$('termPageInput').value.includes('\n')) {
      e.preventDefault(); termHistMove(-1);
    } else if (e.key === 'ArrowDown' && !$('termPageInput').value.includes('\n')) {
      e.preventDefault(); termHistMove(1);
    } else if (e.key === 'c' && e.ctrlKey) {
      e.preventDefault(); termCtrlC();
    } else if (e.key === 'l' && e.ctrlKey) {
      e.preventDefault(); $('termPageOut').innerHTML = '';
    }
  });
  $('termPageInput').addEventListener('input', () => { termSyncLine(); termScrollBottom(); });
  $('termPageInput').addEventListener('paste', (e) => {
    // Multi-line paste: run each line in order instead of jamming
    // newlines into one command.
    const text = e.clipboardData && e.clipboardData.getData('text');
    if (text && text.includes('\n')) {
      e.preventDefault();
      const lines = text.split(/\r?\n/);
      const input = $('termPageInput');
      lines.forEach((line, i) => {
        if (i === lines.length - 1 && !line) return;
        input.value = line;
        submitTermLine();
      });
    }
  });
  function termHistMove(dir) {
    if (!termHist.length) return;
    termHistIdx = Math.min(termHist.length, Math.max(0, termHistIdx + dir));
    $('termPageInput').value = termHist[termHistIdx] || '';
    termSyncLine();
  }
  function termCtrlC() {
    const input = $('termPageInput');
    if (input.value) {
      termPrint(termPromptText() + ' ', 't-prompt');
      termPrint(input.value + '^C\n');
      input.value = '';
      termSyncLine();
    } else if (termRunning) {
      // The bridge cannot kill a running guest command; mark its
      // output to be dropped and say so plainly.
      termPrint('^C（命令已在沙盒运行，无法中断，输出将丢弃）\n');
      termDiscard = true;
      termQueue = [];
    }
    input.focus();
    termScrollBottom();
  }
  $('termToolbar').addEventListener('click', async (e) => {
    const btn = e.target.closest('button[data-t]');
    if (!btn) return;
    const input = $('termPageInput');
    const t = btn.dataset.t;
    if (t === 'hide') input.blur();
    else if (t === 'ctrlc') termCtrlC();
    else if (t === 'esc') { input.value = ''; termSyncLine(); input.focus(); }
    else if (t === 'up') { termHistMove(-1); input.focus(); }
    else if (t === 'down') { termHistMove(1); input.focus(); }
    else if (t === 'tab') {
      const cur = input.value.trim();
      const hit = termHist.slice().reverse().find((h) => h.startsWith(cur) && h !== cur);
      if (hit) { input.value = hit; termSyncLine(); }
      input.focus();
    } else if (t === 'paste') {
      try {
        const text = await navigator.clipboard.readText();
        if (text.includes('\n')) {
          text.split(/\r?\n/).forEach((line, i, arr) => {
            if (i === arr.length - 1 && !line) return;
            input.value = line;
            submitTermLine();
          });
        } else {
          input.value += text;
          termSyncLine();
        }
      } catch (_) { toast('粘贴被拒绝，长按输入行粘贴'); }
      input.focus();
    } else if (t === 'copy') {
      try {
        await navigator.clipboard.writeText($('termPageOut').textContent);
        toast('已复制全部输出');
      } catch (_) { toast('复制失败'); }
    }
  });

  /* ===== Init ===== */
  store.applyAppearance();
  if (global.matchMedia) {
    const mq = global.matchMedia('(prefers-color-scheme: dark)');
    const onScheme = () => { if (store.loadAppearance() === 'system') store.applyAppearance(); };
    if (mq.addEventListener) mq.addEventListener('change', onScheme);
  }
  Nexus.settings.init({
    toast, openSheet, paintModel, updateCtxLine, renderHome,
    getSessions: () => sessions,
    replaceSessions: (arr) => {
      sessions = (Array.isArray(arr) ? arr : [])
        .filter((s) => s && s.id)
        .map((s) => ({
          id: s.id, title: s.title || '新对话',
          createdAt: s.createdAt || Date.now(),
          updatedAt: s.updatedAt || s.createdAt || Date.now(),
          messages: Nexus.agent.sanitizeHistory(Array.isArray(s.messages) ? s.messages : [])
        }));
      currentId = sessions.length ? sessions[0].id : null;
      saveSessions();
      renderSession();
    }
  });
  if (global.visualViewport) {
    const vv = global.visualViewport;
    const fitViewport = () => {
      document.documentElement.style.setProperty('--app-h', vv.height + 'px');
    };
    vv.addEventListener('resize', fitViewport);
    fitViewport();
  }
  loadSessions();
  if (sessions.length) currentId = sessions[0].id;
  paintModel();
  renderSession();
  syncComposer();
  showHome();
})(window);
