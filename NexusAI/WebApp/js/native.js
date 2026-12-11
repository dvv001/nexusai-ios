/* Native bridge client. Contract: postMessage({api, action, params})
   -> {ok:true, data} | {ok:false, error}. Also hosts the external task
   injection entry (__nexusInjectTask) used by Shortcuts / share sheet /
   URL scheme / scheduled tasks — keep ids missionTextarea/runMissionBtn. */
(function (global) {
  'use strict';
  const Nexus = (global.Nexus = global.Nexus || {});
  const handler =
    (global.webkit && global.webkit.messageHandlers && global.webkit.messageHandlers.nativeBridge) || null;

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

  // Run one shell command in the Alpine sandbox. Returns
  // {stdout, stderr, exitCode, ...} as produced by the native side.
  // Serialize shell executions: the guest kernel is single-process, and
  // agent / terminal / mic / settings firing commands concurrently can
  // interleave or starve each other. Queue FIFO; a queued command still
  // runs even if an earlier one fails.
  let shellQueue = Promise.resolve();
  let shellPendingCount = 0;
  function shell(command, timeoutSeconds) {
    shellPendingCount++;
    const run = async () => {
      const data = await call('shell', 'exec', {
        command: String(command || ''),
        timeoutSeconds: timeoutSeconds || 120
      });
      if (typeof data === 'string') return { stdout: data, stderr: '', exitCode: 0 };
      return data || { stdout: '', stderr: '', exitCode: 0 };
    };
    const result = shellQueue.then(run, run);
    shellQueue = result.then(() => {}, () => {});
    const dec = () => { shellPendingCount = Math.max(0, shellPendingCount - 1); };
    result.then(dec, dec);
    return result;
  }

  Nexus.native = {
    available: Boolean(handler), call, shell,
    shellPending: () => shellPendingCount
  };

  /* ===== External task injection (stable native contract) ===== */
  var injectQueue = [];
  var injectTimer = null;
  function drainInjectQueue() {
    if (injectTimer) return;
    var step = function () {
      injectTimer = null;
      var item = injectQueue[0];
      if (!item) return;
      var busy = Nexus.state && Nexus.state.isExecuting;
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
    if (!box) return;
    box.value = clean;
    box.dispatchEvent(new Event('input', { bubbles: true }));
    if (opts.autoRun !== false) {
      var btn = document.getElementById('runMissionBtn');
      if (btn) btn.click();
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
  if (Array.isArray(global.__nexusPendingTasks)) {
    global.__nexusPendingTasks.splice(0).forEach(function (t) {
      if (t && t.text) global.__nexusInjectTask(t.text, t.opts || {});
    });
  }
})(window);
