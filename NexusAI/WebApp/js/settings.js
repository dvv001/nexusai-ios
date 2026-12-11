/* NexusAI settings — Minis-style grouped cards.
   Layout mirrors Minis: centered 設定 + 完成 capsule, grey group titles,
   white rounded cards, colored circle icon + name + chevron rows.
   Features that have a real backend are wired; ones without are
   labelled 未实现 with the reason — no fake switches. */
(function (global) {
  'use strict';
  const Nexus = (global.Nexus = global.Nexus || {});
  const { state, util, store } = Nexus;
  const $ = (id) => document.getElementById(id);
  let ctx = null; // injected by app.js
  let pageToken = 0; // guards async page fills after navigation
  let pageStack = []; // [{title, render}] for subpage back navigation

  /* ===== tiny DOM helpers ===== */
  function el(tag, cls, text) {
    const d = document.createElement(tag);
    if (cls) d.className = cls;
    if (text != null) d.textContent = text;
    return d;
  }
  const ICONS = {
    key: ['#2f7df6', '🔑'], group: ['#2f7df6', '⚙'], chart: ['#2f7df6', '📈'],
    appearance: ['#7d4fc9', '🎨'], tools: ['#7d4fc9', '🛠'], sub: ['#7d4fc9', '👥'],
    skill: ['#2f9df6', '🧩'], soul: ['#e5484d', '✨'], memory: ['#b04fc9', '🧠'],
    mcp: ['#12b5b0', '▦'], env: ['#34c759', '>_'], clock: ['#ff9f0a', '◷'],
    storage: ['#2f7df6', '🗄'], shared: ['#34c759', '📁'], mount: ['#ff9f0a', '💾'],
    icloud: ['#12b5d6', '☁'], backup: ['#7d4fc9', '↻'], route: ['#7d4fc9', '🌐'],
    proxy: ['#ff9f0a', '⑂'], tailscale: ['#2f7df6', '⋯'], dns: ['#12b5b0', '▤'],
    bonjour: ['#12b5d6', '📡'], lock: ['#e5484d', '🔒'], face: ['#12b5b0', '☺'],
    log: ['#8e8e93', '📄'], about: ['#7d4fc9', 'ℹ'], privacy: ['#12b5b0', '✋'],
    sandbox: ['#34c759', '▣'], browser: ['#2f7df6', '◎']
  };
  function row(icon, label, opts) {
    opts = opts || {};
    const r = el(opts.onTap ? 'button' : 'div', 'set-row');
    const [bg, glyph] = ICONS[icon] || ['#8e8e93', '•'];
    const ic = el('span', 'set-ic', glyph);
    ic.style.background = bg;
    r.appendChild(ic);
    const main = el('span', 'set-main');
    main.appendChild(el('span', 'set-label', label));
    if (opts.sub) main.appendChild(el('span', 'set-sub', opts.sub));
    r.appendChild(main);
    if (opts.value) r.appendChild(el('span', 'set-value', opts.value));
    if (opts.onTap) r.appendChild(el('span', 'set-chev', '›'));
    if (opts.onTap) r.addEventListener('click', opts.onTap);
    return r;
  }
  function group(title, rows, footnote) {
    const wrap = el('div', 'set-group');
    if (title) wrap.appendChild(el('div', 'set-group-title', title));
    const card = el('div', 'set-card');
    rows.forEach((r) => card.appendChild(r));
    wrap.appendChild(card);
    if (footnote) wrap.appendChild(el('div', 'set-footnote', footnote));
    return wrap;
  }
  function note(text) { return el('p', 'set-note', text); }
  function preBox(text) {
    const p = el('pre', 'set-pre', text || '（无输出）');
    return p;
  }
  function field(labelText, input) {
    const lab = el('label', 'set-field');
    lab.appendChild(el('span', 'set-field-label', labelText));
    lab.appendChild(input);
    return lab;
  }
  function textInput(value, type) {
    const i = el('input', 'set-input');
    i.type = type || 'text';
    i.value = value || '';
    i.autocomplete = 'off';
    i.spellcheck = false;
    if (type !== 'password') i.autocapitalize = 'off';
    return i;
  }
  function primaryBtn(label, onTap) {
    const b = el('button', 'primary-btn set-btn', label);
    b.addEventListener('click', onTap);
    return b;
  }
  function ghostBtn(label, onTap, danger) {
    const b = el('button', 'ghost-btn set-btn' + (danger ? ' danger' : ''), label);
    b.addEventListener('click', onTap);
    return b;
  }
  function confirmSheet(label, sub, onYes) {
    ctx.openSheet([
      { label, sub, danger: true, onTap: onYes },
      { label: '取消', onTap: () => {} }
    ]);
  }
  async function shellText(cmd, timeout) {
    const r = await Nexus.native.shell(cmd, timeout || 60);
    return (String(r.stdout || '') + (r.stderr ? '\n[stderr]\n' + r.stderr : '')).trim();
  }
  function b64encode(text) {
    const bytes = new TextEncoder().encode(String(text));
    let bin = '';
    bytes.forEach((b) => { bin += String.fromCharCode(b); });
    return btoa(bin);
  }

  /* ===== Page shell ===== */
  function open() {
    $('settingsPage').classList.remove('hidden');
    showRoot();
  }
  function close() {
    pageToken++;
    $('settingsPage').classList.add('hidden');
  }
  function setHead(title, isRoot) {
    $('settingsTitle').textContent = title;
    $('settingsBack').classList.toggle('hidden', isRoot);
    $('settingsDone').classList.toggle('hidden', !isRoot);
  }
  function showRoot() {
    pageStack = [];
    const token = ++pageToken;
    setHead('设置', true);
    const body = $('settingsBody');
    body.innerHTML = '';
    body.scrollTop = 0;
    const active = store.providers.get(store.providers.activeId());
    const usage = store.usageSummary();
    const appearanceName = { light: '浅色', dark: '深色', system: '跟随系统' }[store.loadAppearance()];

    body.appendChild(group('AI 服务商', [
      row('key', '管理 AI 服务商', {
        value: active ? active.name : '',
        onTap: () => showPage('管理 AI 服务商', pageProviders)
      }),
      row('group', '模型分组', {
        value: state.api.model || '',
        onTap: () => showPage('模型分组', pageModelGroups)
      }),
      row('chart', 'Token 用量', {
        value: '今日 ' + util.fmtTokens(usage.today),
        onTap: () => showPage('Token 用量', pageUsage)
      })
    ], '配置智能体使用的模型，管理各 AI 服务商的 API Key。当前启用的服务商决定聊天所用模型。'));

    body.appendChild(group('外观', [
      row('appearance', '外观', {
        value: appearanceName,
        onTap: () => showPage('外观', pageAppearance)
      })
    ]));

    body.appendChild(group('智能体运行时', [
      row('tools', '可用工具', { onTap: () => showPage('可用工具', pageTools) }),
      row('sub', '子代理任务', {
        value: '未实现',
        onTap: () => showPage('子代理任务', (b) => b.appendChild(note(
          '未实现。NexusAI 现在是单 agent 循环（和 Minis 一样一个 agent 自己调工具），' +
          '没有子代理派发。复杂任务它会自己分步做完。')))
      }),
      row('skill', '技能', { onTap: () => showPage('技能', pageSkills) }),
      row('soul', '灵魂', { onTap: () => showPage('灵魂', pageSoul) }),
      row('memory', '记忆', { onTap: () => showPage('记忆', pageMemory) }),
      row('mcp', 'MCP 整合', { onTap: () => showPage('MCP 整合', pageMcp) }),
      row('env', '环境变量', { onTap: () => showPage('环境变量', pageEnv) }),
      row('clock', '定时任务', { onTap: () => showPage('定时任务', pageSchedules) })
    ]));

    body.appendChild(group('存储', [
      row('storage', '存储', { onTap: () => showPage('存储', pageStorage) }),
      row('shared', '共享文件夹', {
        value: '/var/nexus',
        onTap: () => showPage('共享文件夹', pageShared)
      }),
      row('mount', '挂载外部文件夹', {
        value: '/var/external',
        onTap: () => showPage('挂载外部文件夹', pageMount)
      }),
      row('icloud', 'iCloud 同步', {
        value: '未实现',
        onTap: () => showPage('iCloud 同步', (b) => b.appendChild(note(
          '未实现。iCloud 需要付费开发者账号的 entitlement，免费侧载签名签不出来。' +
          '数据都在本机；换机/备份请用下面的「备份与还原」导出 JSON。')))
      }),
      row('backup', '备份与还原', { onTap: () => showPage('备份与还原', pageBackup) })
    ]));

    body.appendChild(group('网络', [
      row('route', '网络路由', { onTap: () => showPage('网络路由', pageRoute) }),
      row('proxy', '代理服务器', { onTap: () => showPage('代理服务器', pageProxy) }),
      row('tailscale', 'Tailscale', { onTap: () => showPage('Tailscale', pageTailscale) }),
      row('dns', 'Shell 容器 DNS', { onTap: () => showPage('Shell 容器 DNS', pageDns) }),
      row('bonjour', '本机探索', {
        value: '未实现',
        sub: '允许终端机中的程序探索附近的 Bonjour 装置。',
        onTap: () => showPage('本机探索', (b) => b.appendChild(note(
          '未实现。沙盒没有 Bonjour/mDNS 桥，终端里的程序看不到局域网设备发现。' +
          '已知 IP 的局域网服务可以直接用 curl/ssh 连（需在系统设置里允许本地网络权限）。')))
      })
    ]));

    body.appendChild(group('权限', [
      row('lock', '权限', { onTap: () => showPage('权限', pagePermissions) }),
      row('face', 'Face ID 保护', {
        value: '未实现',
        onTap: () => showPage('Face ID 保护', (b) => b.appendChild(note(
          '未实现。还没有接 LocalAuthentication 原生桥，App 打开不设锁。' +
          'API Key 存在 App 本地存储里，请靠 iPhone 本身的锁屏保护。')))
      })
    ]));

    body.appendChild(group('日志', [
      row('log', '日志', { onTap: () => showPage('日志', pageLog) })
    ]));

    body.appendChild(group('关于', [
      row('about', '关于 NexusAI', { onTap: () => showPage('关于 NexusAI', pageAbout) }),
      row('privacy', '隐私政策', { onTap: () => showPage('隐私政策', pagePrivacy) })
    ]));
    void token;
  }
  function showPage(title, render, replace) {
    if (!replace) pageStack.push({ title, render });
    else if (pageStack.length) pageStack[pageStack.length - 1] = { title, render };
    const token = ++pageToken;
    setHead(title, false);
    const body = $('settingsBody');
    body.innerHTML = '';
    body.scrollTop = 0;
    render(body, token);
  }
  function alive(token) { return token === pageToken; }

  /* ===== AI 服务商 ===== */
  function pageProviders(body) {
    const list = store.providers.list();
    const activeId = store.providers.activeId();
    const rows = list.map((p) => row('key', p.name, {
      sub: p.model + (p.apiKey ? '' : ' · 未填 Key'),
      value: p.id === activeId ? '使用中' : '',
      onTap: () => showPage(p.name, (b) => pageProviderEdit(b, p.id))
    }));
    body.appendChild(group(null, rows,
      '点一行编辑；编辑页里可切换为当前使用。Key 只存在本机。'));
    body.appendChild(primaryBtn('＋ 添加服务商', () => {
      showPage('添加服务商', (b) => pageProviderEdit(b, null));
    }));
  }
  function pageProviderEdit(body, id) {
    const existing = id ? store.providers.get(id) : null;
    const presetSel = el('select', 'set-input');
    for (const [k, v] of Object.entries(store.PRESETS)) {
      const o = el('option', null, v.name);
      o.value = k;
      presetSel.appendChild(o);
    }
    const custom = el('option', null, '自定义');
    custom.value = '';
    presetSel.appendChild(custom);
    const nameIn = textInput(existing ? existing.name : '');
    const baseIn = textInput(existing ? existing.baseUrl : store.PRESETS.deepseek.baseUrl, 'url');
    const keyIn = textInput(existing ? existing.apiKey : '', 'password');
    keyIn.placeholder = 'sk-…';
    const modelIn = textInput(existing ? existing.model : store.PRESETS.deepseek.model);
    const streamIn = el('input');
    streamIn.type = 'checkbox';
    streamIn.checked = existing ? existing.stream : true;
    const match = Object.entries(store.PRESETS).find(([, v]) => v.baseUrl === baseIn.value);
    presetSel.value = match ? match[0] : '';
    if (!existing) nameIn.value = store.PRESETS.deepseek.name;
    presetSel.addEventListener('change', () => {
      const p = store.PRESETS[presetSel.value];
      if (p) { baseIn.value = p.baseUrl; modelIn.value = p.model; nameIn.value = p.name; }
    });
    const streamRow = el('label', 'set-field set-field-row');
    streamRow.appendChild(el('span', 'set-field-label', '流式输出'));
    streamRow.appendChild(streamIn);
    body.appendChild(field('服务商预设', presetSel));
    body.appendChild(field('名称', nameIn));
    body.appendChild(field('接口地址', baseIn));
    body.appendChild(field('API Key', keyIn));
    body.appendChild(field('模型', modelIn));
    body.appendChild(streamRow);
    const saved = el('p', 'set-note', '');
    body.appendChild(primaryBtn('保存', () => {
      const patch = {
        name: nameIn.value.trim() || '未命名服务商',
        baseUrl: baseIn.value.trim(),
        apiKey: keyIn.value.trim(),
        model: modelIn.value.trim(),
        stream: streamIn.checked
      };
      if (!patch.baseUrl || !patch.model) {
        saved.textContent = '接口地址和模型不能为空。';
        return;
      }
      let entry;
      if (existing) entry = store.providers.update(id, patch);
      else entry = store.providers.add(patch);
      store.logEvent('settings', '保存服务商「' + patch.name + '」');
      ctx.paintModel();
      ctx.updateCtxLine();
      saved.textContent = '已保存。';
      if (!existing) {
        // Re-render as edit page so 切换/删除 appear.
        showPage(entry.name, (b) => pageProviderEdit(b, entry.id));
      }
    }));
    body.appendChild(saved);
    if (existing && existing.id !== store.providers.activeId()) {
      body.appendChild(ghostBtn('切换为当前使用', () => {
        store.providers.activate(existing.id);
        store.logEvent('settings', '切换服务商到「' + existing.name + '」');
        ctx.paintModel();
        ctx.updateCtxLine();
        ctx.toast('已切换到 ' + existing.name);
        showRoot();
      }));
    }
    if (existing && store.providers.list().length > 1) {
      body.appendChild(ghostBtn('删除这个服务商', () => {
        confirmSheet('删除「' + existing.name + '」？', '它的 API Key 会一并删掉', () => {
          store.providers.remove(existing.id);
          ctx.paintModel();
          showPage('管理 AI 服务商', pageProviders);
        });
      }, true));
    }
  }
  function pageModelGroups(body) {
    body.appendChild(note(
      '模型分组（失败自动回退/负载均衡）未实现：现在同一时间只用一个服务商。' +
      '下面是已保存的服务商，点「管理 AI 服务商」切换。'));
    const activeId = store.providers.activeId();
    body.appendChild(group('已保存', store.providers.list().map((p) =>
      row('group', p.name, {
        sub: p.model,
        value: p.id === activeId ? '使用中' : ''
      }))));
  }
  function pageUsage(body) {
    const u = store.usageSummary();
    body.appendChild(group(null, [
      row('chart', '今日', { value: util.fmtTokens(u.today) + ' tokens' }),
      row('chart', '总计', { value: util.fmtTokens(u.total) + ' tokens' })
    ], '按接口返回的 usage 累计（流式需服务商回传 usage；没回传的轮次记 0）。'));
    const models = Object.entries(u.byModel).sort((a, b) => b[1] - a[1]);
    if (models.length) {
      body.appendChild(group('按模型', models.map(([m, n]) =>
        row('group', m, { value: util.fmtTokens(n) }))));
    }
    const days = Object.entries(u.byDay).sort().reverse().slice(0, 14);
    if (days.length) {
      body.appendChild(group('最近 14 天', days.map(([d, n]) =>
        row('clock', d, { value: util.fmtTokens(n) }))));
    }
    body.appendChild(ghostBtn('清空用量统计', () => {
      confirmSheet('清空 Token 用量？', '只清统计，不影响聊天', () => {
        store.clearUsage();
        showPage('Token 用量', pageUsage);
      });
    }, true));
  }

  /* ===== 外观 ===== */
  function pageAppearance(body) {
    const cur = store.loadAppearance();
    const opts = [['light', '浅色'], ['dark', '深色'], ['system', '跟随系统']];
    body.appendChild(group(null, opts.map(([v, label]) => row('appearance', label, {
      value: cur === v ? '✓' : '',
      onTap: () => {
        store.saveAppearance(v);
        store.applyAppearance();
        showPage('外观', pageAppearance);
      }
    })), '终端页始终黑底，不受外观影响。'));
  }

  /* ===== 智能体运行时 ===== */
  const APPLE_COMMANDS = [
    ['apple-weather', '天气（裸跑按定位）'], ['apple-calendar', '日历 list/create/delete'],
    ['apple-reminders', '提醒事项'], ['apple-contacts', '通讯录搜索'],
    ['apple-speak', '朗读文字'], ['apple-listen', '语音听写'],
    ['apple-clipboard', '剪贴板 get/set'], ['apple-location', '定位'],
    ['apple-photos', '相册'], ['apple-maps', '地图/路线'],
    ['apple-music', '音乐'], ['apple-alarm', '闹钟'],
    ['apple-bluetooth', '蓝牙'], ['apple-vision', '图片识别'],
    ['apple-health', '健康（需付费 entitlement，未签出时报错说明）'],
    ['apple-home', 'HomeKit（同上）'], ['apple-nfc', 'NFC（同上）'],
    ['apple-drive', '网盘同步（rclone）'], ['ffmpeg', '音视频处理'],
    ['minis-browser-use', '内置浏览器'], ['nexus-proxy', '代理/路由/Tailscale']
  ];
  function pageTools(body) {
    body.appendChild(group('Agent 工具（8 个）',
      Nexus.agent.TOOLS.map((t) => row('tools', t.function.name, {
        sub: t.function.description.slice(0, 80)
      })), '原生能力全部藏在 shell_execute 后面，以命令形式调用。'));
    body.appendChild(group('沙盒原生命令',
      APPLE_COMMANDS.map(([name, desc]) => row('sandbox', name, { sub: desc })),
      '每个命令加 --help 看用法。'));
  }
  async function pageSkills(body, token) {
    body.appendChild(note(
      '技能是 /var/nexus/skills/ 下的 .md 文件。Agent 开聊时会知道技能名单，' +
      '任务相关时自己读文件照做。'));
    const listWrap = el('div');
    listWrap.appendChild(note('读取中…'));
    body.appendChild(listWrap);
    let names = [];
    try {
      const out = await shellText(
        'mkdir -p /var/nexus/skills && ls /var/nexus/skills/*.md 2>/dev/null | ' +
        'sed "s|.*/||; s|\\.md$||"', 60);
      names = out.split('\n').map((s) => s.trim()).filter(Boolean);
    } catch (e) {
      if (alive(token)) listWrap.innerHTML = '', listWrap.appendChild(note('读取失败：' + e.message));
      return;
    }
    store.saveSkillsCache(names);
    if (!alive(token)) return;
    listWrap.innerHTML = '';
    if (!names.length) {
      listWrap.appendChild(note('暂无技能。在下面新建，或让 Agent 把技能文件写到 /var/nexus/skills/。'));
    } else {
      listWrap.appendChild(group('已安装', names.map((name) => row('skill', name, {
        onTap: () => showPage(name, (b, t) => pageSkillView(b, t, name))
      }))));
    }
    const nameIn = textInput('');
    nameIn.placeholder = '技能名（英文/数字/-）';
    const contentIn = el('textarea', 'set-textarea');
    contentIn.rows = 6;
    contentIn.placeholder = '技能内容（Markdown）：什么时候用、怎么做…';
    body.appendChild(field('新建技能名', nameIn));
    body.appendChild(field('内容', contentIn));
    body.appendChild(primaryBtn('保存技能', async () => {
      const name = nameIn.value.trim();
      if (!/^[A-Za-z0-9][A-Za-z0-9_-]*$/.test(name)) {
        ctx.toast('技能名只能用英文、数字、-、_');
        return;
      }
      try {
        await Nexus.native.shell(
          'mkdir -p /var/nexus/skills && printf %s ' +
          util.shellQuote(b64encode(contentIn.value)) +
          ' | base64 -d > ' + util.shellQuote('/var/nexus/skills/' + name + '.md'), 60);
        ctx.toast('技能已保存');
        showPage('技能', pageSkills);
      } catch (e) { ctx.toast(e.message); }
    }));
  }
  async function pageSkillView(body, token, name) {
    const pre = preBox('读取中…');
    body.appendChild(pre);
    try {
      const out = await shellText('cat ' + util.shellQuote('/var/nexus/skills/' + name + '.md'), 60);
      if (alive(token)) pre.textContent = out || '（空文件）';
    } catch (e) {
      if (alive(token)) pre.textContent = '读取失败：' + e.message;
    }
    body.appendChild(ghostBtn('删除这个技能', () => {
      confirmSheet('删除技能「' + name + '」？', '文件会从沙盒删掉', async () => {
        try {
          await Nexus.native.shell('rm -f ' + util.shellQuote('/var/nexus/skills/' + name + '.md'), 60);
          store.saveSkillsCache(store.loadSkillsCache().filter((n) => n !== name));
          showPage('技能', pageSkills);
        } catch (e) { ctx.toast(e.message); }
      });
    }, true));
  }
  function pageSoul(body) {
    body.appendChild(note(
      '灵魂是追加到系统提示词末尾的自定义指令，每轮对话都生效。' +
      '例如：「回答用粤语」「先给结论再解释」。'));
    const ta = el('textarea', 'set-textarea');
    ta.rows = 8;
    ta.value = store.loadSoul();
    ta.placeholder = '写给 Agent 的长期指令…';
    body.appendChild(ta);
    const saved = el('p', 'set-note', '');
    body.appendChild(primaryBtn('保存', () => {
      saved.textContent = store.saveSoul(ta.value) ? '已保存，下一条消息生效。' : '保存失败：本地存储已满。';
    }));
    body.appendChild(saved);
  }
  function pageMemory(body) {
    const mem = store.ls.getJson(store.MEMORY_KEY, []);
    const arr = Array.isArray(mem) ? mem : [];
    if (!arr.length) body.appendChild(note('暂无长期记忆。对话里让 Agent「记住…」即可添加。'));
    else {
      body.appendChild(group('长期记忆（' + arr.length + ' 条）', arr.map((m, i) =>
        row('memory', String(m), {
          value: '删除',
          onTap: () => confirmSheet('删除这条记忆？', String(m).slice(0, 60), () => {
            const next = arr.slice();
            next.splice(i, 1);
            store.ls.setJson(store.MEMORY_KEY, next);
            showPage('记忆', pageMemory);
          })
        }))));
    }
    const addIn = textInput('');
    addIn.placeholder = '手动添加一条记忆';
    body.appendChild(field('添加', addIn));
    body.appendChild(primaryBtn('添加记忆', () => {
      const text = addIn.value.trim().slice(0, 500);
      if (!text) return;
      if (arr.includes(text)) { ctx.toast('这条已经有了'); return; }
      arr.push(text);
      store.ls.setJson(store.MEMORY_KEY, arr.slice(-100));
      showPage('记忆', pageMemory);
    }));
    if (arr.length) {
      body.appendChild(ghostBtn('清空全部记忆', () => {
        confirmSheet('清空全部记忆？', arr.length + ' 条都会删掉', () => {
          store.ls.setJson(store.MEMORY_KEY, []);
          showPage('记忆', pageMemory);
        });
      }, true));
    }
  }
  function pageMcp(body) {
    body.appendChild(note(
      'MCP 整合未实现。单 agent 版的工具是内置的 8 个 + 沙盒命令，' +
      '没有接 MCP 客户端，外部 MCP 服务器现在连不上。' +
      '需要联网搜索等能力时，Agent 可在沙盒里用 curl 直接调 API。'));
  }
  function pageEnv(body) {
    body.appendChild(note(
      '环境变量会在 Agent 和终端执行 shell 命令时注入（export）。' +
      '名字只能用字母、数字、下划线，且不能以数字开头。值存在本机，备份导出会包含它们。'));
    const env = store.loadEnv();
    const rowsWrap = el('div');
    body.appendChild(rowsWrap);
    const entries = Object.entries(env);
    const inputs = [];
    function addRow(k, v) {
      const wrap = el('div', 'set-env-row');
      const kIn = textInput(k || '');
      kIn.placeholder = 'NAME';
      const vIn = textInput(v || '');
      vIn.placeholder = '值';
      const del = el('button', 'set-env-del', '×');
      const entry = { kIn, vIn, wrap };
      del.addEventListener('click', () => {
        wrap.remove();
        const i = inputs.indexOf(entry);
        if (i >= 0) inputs.splice(i, 1);
      });
      wrap.appendChild(kIn);
      wrap.appendChild(vIn);
      wrap.appendChild(del);
      rowsWrap.appendChild(wrap);
      inputs.push(entry);
    }
    entries.forEach(([k, v]) => addRow(k, v));
    if (!entries.length) addRow('', '');
    body.appendChild(ghostBtn('＋ 添加变量', () => addRow('', '')));
    const saved = el('p', 'set-note', '');
    body.appendChild(primaryBtn('保存', () => {
      const map = {};
      for (const { kIn, vIn } of inputs) {
        const k = kIn.value.trim();
        if (!k) continue;
        if (!store.ENV_NAME_RE.test(k)) {
          saved.textContent = '变量名「' + k + '」不合法，未保存。';
          return;
        }
        map[k] = vIn.value;
      }
      saved.textContent = store.saveEnv(map)
        ? '已保存，下一次 shell 执行生效。' : '保存失败：本地存储已满。';
    }));
    body.appendChild(saved);
  }
  async function pageSchedules(body, token) {
    const wrap = el('div');
    wrap.appendChild(note('读取中…'));
    body.appendChild(wrap);
    if (!Nexus.native.available) { wrap.innerHTML = ''; wrap.appendChild(note('原生桥未注入。')); return; }
    try {
      const data = await Nexus.native.call('schedule', 'list', {});
      if (!alive(token)) return;
      const items = (data && (data.schedules || data.items)) || (Array.isArray(data) ? data : []);
      wrap.innerHTML = '';
      if (!items.length) {
        wrap.appendChild(note('暂无。直接对 Agent 说「每天8点查天气」即可建。'));
        return;
      }
      wrap.appendChild(group('已建任务', items.map((it) => {
        const time = String(it.hour).padStart(2, '0') + ':' + String(it.minute).padStart(2, '0');
        return row('clock', time + ' ' + (it.title || ''), {
          sub: it.payload || '',
          value: '删除',
          onTap: () => confirmSheet('删除这个定时任务？', time + ' ' + (it.title || ''), async () => {
            try {
              await Nexus.native.call('schedule', 'delete', { id: it.id });
              showPage('定时任务', pageSchedules);
            } catch (e) { ctx.toast(e.message); }
          })
        });
      })));
    } catch (e) {
      if (alive(token)) { wrap.innerHTML = ''; wrap.appendChild(note('读取失败：' + e.message)); }
    }
  }

  /* ===== 存储 ===== */
  async function pageStorage(body, token) {
    const wrap = el('div');
    wrap.appendChild(note('统计中…'));
    body.appendChild(wrap);
    try {
      const out = await shellText(
        "df -h / /var/nexus 2>/dev/null; echo ---; " +
        "du -sh /var/nexus /var/nexus/browser /var/nexus/offloads /var/nexus/skills 2>/dev/null; echo ---; " +
        "ls /var/nexus/browser/*.png 2>/dev/null | wc -l; " +
        "ls /var/nexus/offloads/* 2>/dev/null | wc -l", 90);
      if (!alive(token)) return;
      wrap.innerHTML = '';
      wrap.appendChild(preBox(out));
    } catch (e) {
      if (alive(token)) { wrap.innerHTML = ''; wrap.appendChild(note('统计失败：' + e.message)); }
    }
    body.appendChild(ghostBtn('清理浏览器截图', () => {
      confirmSheet('删除全部浏览器截图？', '/var/nexus/browser/*.png', async () => {
        try {
          await Nexus.native.shell('rm -f /var/nexus/browser/*.png', 60);
          ctx.toast('已清理');
          showPage('存储', pageStorage);
        } catch (e) { ctx.toast(e.message); }
      });
    }, true));
    body.appendChild(ghostBtn('清理工具卸载文件', () => {
      confirmSheet('删除全部卸载文件？', '/var/nexus/offloads/ 下的大输出存档', async () => {
        try {
          await Nexus.native.shell('rm -rf /var/nexus/offloads/*', 60);
          ctx.toast('已清理');
          showPage('存储', pageStorage);
        } catch (e) { ctx.toast(e.message); }
      });
    }, true));
    body.appendChild(note('聊天记录存在 App 本地存储，最多保留 50 个会话。'));
  }
  async function pageShared(body, token) {
    body.appendChild(note(
      '共享文件夹就是沙盒工作区 /var/nexus（与 /root/workspace 同一目录），' +
      'Agent 写的文件、截图、技能都放这里，重启不丢。'));
    const wrap = el('div');
    wrap.appendChild(note('读取中…'));
    body.appendChild(wrap);
    try {
      const out = await shellText('ls -la /var/nexus 2>/dev/null | head -40', 60);
      if (alive(token)) { wrap.innerHTML = ''; wrap.appendChild(preBox(out)); }
    } catch (e) {
      if (alive(token)) { wrap.innerHTML = ''; wrap.appendChild(note('读取失败：' + e.message)); }
    }
  }
  async function pageMount(body, token) {
    const status = el('p', 'set-note', '检测中…');
    body.appendChild(status);
    body.appendChild(note(
      '把 iPhone「文件」里的一个文件夹绑进来，沙盒里路径是 /var/external。' +
      '绑定后下次打开 App 生效。'));
    body.appendChild(primaryBtn('绑定外部文件夹', async () => {
      try {
        await Nexus.native.call('workspace', 'pickFolder', {});
        ctx.toast('已绑定，下次打开 App 生效');
      } catch (e) { ctx.toast(e.message); }
    }));
    if (!Nexus.native.available) { status.textContent = '原生桥未注入（网页预览模式）'; return; }
    try {
      const st = await Nexus.native.call('workspace', 'folderStatus', {});
      if (!alive(token)) return;
      status.textContent = (st && st.externalMounted)
        ? '外部文件夹已挂载到 /var/external。' : '外部文件夹未绑定。';
    } catch (e) {
      if (alive(token)) status.textContent = '状态读取失败：' + e.message;
    }
  }
  function buildBackup() {
    return {
      app: 'NexusAI', version: 21, exportedAt: new Date().toISOString(),
      providers: { list: store.providers.list(), activeId: store.providers.activeId() },
      sessions: ctx.getSessions(),
      memory: store.ls.getJson(store.MEMORY_KEY, []),
      soul: store.loadSoul(),
      env: store.loadEnv(),
      appearance: store.loadAppearance(),
      usage: store.usageSummary()
    };
  }
  function applyBackup(data) {
    if (!data || data.app !== 'NexusAI') throw new Error('不是 NexusAI 备份文件');
    if (data.providers && Array.isArray(data.providers.list) && data.providers.list.length) {
      store.ls.setJson('nexusai_providers_v1', data.providers);
      // Re-activate through the provider API so state.api mirrors it.
      const first = data.providers.list[0];
      const target = data.providers.list.find((p) => p.id === data.providers.activeId) || first;
      // Reload list into memory by re-adding is messy; simplest: write
      // legacy key + tell user to restart if list differs.
      store.ls.setJson('nexusai_ios_real_cfg', {
        baseUrl: target.baseUrl, apiKey: target.apiKey, model: target.model,
        temperature: target.temperature, stream: target.stream !== false
      });
    }
    if (Array.isArray(data.sessions)) ctx.replaceSessions(data.sessions);
    if (Array.isArray(data.memory)) store.ls.setJson(store.MEMORY_KEY, data.memory.slice(-100));
    if (typeof data.soul === 'string') store.saveSoul(data.soul);
    if (data.env && typeof data.env === 'object') store.saveEnv(data.env);
    if (data.appearance) { store.saveAppearance(data.appearance); store.applyAppearance(); }
  }
  function pageBackup(body) {
    body.appendChild(note(
      '导出包含服务商配置（含 API Key）、会话、记忆、灵魂、环境变量。' +
      '备份文件等于钥匙串，别发给别人。'));
    body.appendChild(primaryBtn('导出备份 JSON', async () => {
      const text = JSON.stringify(buildBackup(), null, 2);
      let savedToSandbox = false;
      try {
        await Nexus.native.shell(
          'printf %s ' + util.shellQuote(b64encode(text)) +
          ' | base64 -d > /var/nexus/nexusai-backup.json', 60);
        savedToSandbox = true;
      } catch (_) {}
      try {
        const blob = new Blob([text], { type: 'application/json' });
        const a = document.createElement('a');
        a.href = URL.createObjectURL(blob);
        a.download = 'nexusai-backup.json';
        a.click();
        setTimeout(() => URL.revokeObjectURL(a.href), 4000);
      } catch (_) {}
      store.logEvent('settings', '导出备份');
      ctx.toast(savedToSandbox
        ? '已导出，并存了一份到 /var/nexus/nexusai-backup.json'
        : '已导出');
    }));
    const fileIn = el('input', 'set-input');
    fileIn.type = 'file';
    fileIn.accept = '.json,application/json';
    body.appendChild(field('导入备份文件', fileIn));
    const pasteIn = el('textarea', 'set-textarea');
    pasteIn.rows = 4;
    pasteIn.placeholder = '或把备份 JSON 粘贴到这里';
    body.appendChild(field('粘贴导入', pasteIn));
    body.appendChild(ghostBtn('导入并覆盖现有数据', () => {
      const doImport = (text) => {
        let data;
        try { data = JSON.parse(text); } catch (_) { ctx.toast('JSON 解析失败'); return; }
        confirmSheet('导入备份并覆盖？', '会话/服务商/记忆会被备份内容替换', () => {
          try {
            applyBackup(data);
            store.logEvent('settings', '导入备份');
            ctx.toast('已导入，重启 App 后服务商列表完全生效');
            ctx.renderHome();
            showRoot();
          } catch (e) { ctx.toast(e.message); }
        });
      };
      if (fileIn.files && fileIn.files[0]) {
        const reader = new FileReader();
        reader.onload = () => doImport(String(reader.result || ''));
        reader.onerror = () => ctx.toast('文件读取失败');
        reader.readAsText(fileIn.files[0]);
      } else if (pasteIn.value.trim()) {
        doImport(pasteIn.value.trim());
      } else {
        ctx.toast('先选文件或粘贴 JSON');
      }
    }, true));
  }

  /* ===== 网络 ===== */
  async function proxyStatusInto(wrap, token, cmd) {
    try {
      const out = await shellText(cmd, 90);
      if (!alive(token)) return;
      wrap.innerHTML = '';
      wrap.appendChild(preBox(out));
    } catch (e) {
      if (alive(token)) { wrap.innerHTML = ''; wrap.appendChild(note('读取失败：' + e.message)); }
    }
  }
  function pageRoute(body, token) {
    body.appendChild(note(
      '路由决定沙盒流量走直连、代理还是 Tailscale，分 shell / backup / default 三类。' +
      '修改用终端命令：nexus-proxy route --shell direct|tailscale|proxy:<id>（--backup/--default 同理）。' +
      '新开的 shell 才吃到新环境变量。'));
    const wrap = el('div');
    wrap.appendChild(note('读取中…'));
    body.appendChild(wrap);
    proxyStatusInto(wrap, token, 'nexus-proxy status');
  }
  function pageProxy(body, token) {
    body.appendChild(note(
      '上游代理由 nexus-proxy 管理。添加：终端运行 ' +
      'nexus-proxy set --type socks5|http --host <主机> --port <端口> [--user --pass]，' +
      '再用 route 指定谁走它。密码不会在状态输出里回显。'));
    const wrap = el('div');
    wrap.appendChild(note('读取中…'));
    body.appendChild(wrap);
    proxyStatusInto(wrap, token, 'nexus-proxy status');
    body.appendChild(ghostBtn('关闭全部代理路由（直连）', () => {
      confirmSheet('关闭代理？', '路由切回直连，代理配置保留', async () => {
        try {
          await Nexus.native.shell('nexus-proxy off', 90);
          ctx.toast('已切直连');
          showPage('代理服务器', pageProxy);
        } catch (e) { ctx.toast(e.message); }
      });
    }, true));
  }
  function pageTailscale(body, token) {
    body.appendChild(note(
      '内置 Tailscale 节点（tsnet）。启动需在终端运行 ' +
      'nexus-proxy tailscale start --auth-key <key>（key 只进终端，不要发聊天）。' +
      '启动后用 nexus-proxy route 把流量指到 tailscale。'));
    const wrap = el('div');
    wrap.appendChild(note('读取中…'));
    body.appendChild(wrap);
    proxyStatusInto(wrap, token, 'nexus-proxy tailscale status');
    body.appendChild(ghostBtn('停止 Tailscale 节点', () => {
      confirmSheet('停止 Tailscale？', '走 tailscale 的路由会断', async () => {
        try {
          await Nexus.native.shell('nexus-proxy tailscale stop', 90);
          ctx.toast('已停止');
          showPage('Tailscale', pageTailscale);
        } catch (e) { ctx.toast(e.message); }
      });
    }, true));
  }
  function pageDns(body, token) {
    body.appendChild(note('沙盒容器当前 DNS 配置（/etc/resolv.conf，只读展示）。'));
    const wrap = el('div');
    wrap.appendChild(note('读取中…'));
    body.appendChild(wrap);
    proxyStatusInto(wrap, token, 'cat /etc/resolv.conf');
  }

  /* ===== 权限 / 日志 / 关于 ===== */
  function pagePermissions(body) {
    body.appendChild(note(
      'iOS 不允许 App 内直接改系统权限；下面是 NexusAI 会用到的权限和用途。' +
      '要改请到 iPhone「设置 → NexusAI」。首次用到对应命令时系统会弹窗询问。'));
    const perms = [
      ['定位', 'apple-weather 裸跑、apple-location'],
      ['日历', 'apple-calendar'],
      ['提醒事项', 'apple-reminders'],
      ['通讯录', 'apple-contacts'],
      ['麦克风/语音识别', 'apple-listen 听写'],
      ['相册', 'apple-photos'],
      ['通知', '定时任务到点提醒'],
      ['本地网络', '沙盒连局域网服务、文件站'],
      ['蓝牙', 'apple-bluetooth'],
      ['健康/HomeKit/NFC', '需付费 entitlement，免费侧载未签出，命令会报错说明']
    ];
    body.appendChild(group('系统权限', perms.map(([name, use]) =>
      row('lock', name, { sub: use }))));
  }
  function pageLog(body) {
    const logs = store.loadLog().slice().reverse();
    if (!logs.length) body.appendChild(note('暂无日志。工具调用、错误、设置变更会记在这里（最多 200 条）。'));
    else {
      const text = logs.map((l) => {
        const d = new Date(l.t);
        const hh = String(d.getHours()).padStart(2, '0');
        const mm = String(d.getMinutes()).padStart(2, '0');
        return (d.getMonth() + 1) + '/' + d.getDate() + ' ' + hh + ':' + mm +
          ' [' + l.type + '] ' + l.text;
      }).join('\n');
      body.appendChild(preBox(text));
    }
    if (logs.length) {
      body.appendChild(ghostBtn('清空日志', () => {
        confirmSheet('清空日志？', '', () => {
          store.clearLog();
          showPage('日志', pageLog);
        });
      }, true));
    }
  }
  function pageAbout(body) {
    body.appendChild(group(null, [
      row('about', 'NexusAI', { value: '2.0 build 21' }),
      row('sandbox', '沙盒引擎', { sub: 'Alpine Linux（iSH / OpenMinis ish-arm64）' }),
      row('tools', '形态', { sub: '单 agent 循环 + 原生 function calling' })
    ]));
    body.appendChild(note(
      '沙盒引擎基于 OpenMinis / ish-arm64（GPLv3），本 App 为个人侧载自用。' +
      '原生命令、浏览器、代理均为本机能力；模型调用走你配置的服务商接口。'));
  }
  function pagePrivacy(body) {
    body.appendChild(note(
      '数据都在本机：会话、记忆、API Key、环境变量存在 App 本地存储；' +
      '沙盒文件在 App 容器内。'));
    body.appendChild(note(
      '只有你配置的模型接口会收到对话内容和工具结果；' +
      'Agent 执行的 shell 命令可能访问网络（curl、浏览器、网盘同步等），以命令本身为准。'));
    body.appendChild(note(
      '备份导出文件包含 API Key，请自行保管。删除 App 会删掉全部本地数据。'));
  }

  function init(context) {
    ctx = context;
    $('settingsDone').addEventListener('click', close);
    $('settingsBack').addEventListener('click', () => {
      pageStack.pop();
      const prev = pageStack[pageStack.length - 1];
      if (prev) showPage(prev.title, prev.render, true);
      else showRoot();
    });
  }

  Nexus.settings = { init, open, close };
})(window);
