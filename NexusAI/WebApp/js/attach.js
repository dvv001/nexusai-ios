/* NexusAI attachments: pick files/photos/camera shots, save them into
   the sandbox inbox (/var/nexus/inbox/, same folder the share sheet
   uses) over the shell bridge, and describe them to the agent.
   Pure helpers + IO with injected deps so Node can smoke-test them. */
(function (global) {
  'use strict';
  const Nexus = (global.Nexus = global.Nexus || {});

  const INBOX_DIR = '/var/nexus/inbox';
  const MAX_BYTES = 20 * 1024 * 1024; // per file; base64 over argv in chunks
  const INLINE_IMAGE_MAX = 6 * 1024 * 1024; // vision payload cap
  const CHUNK_BYTES = 192 * 1024; // multiple of 3 -> clean base64 slices

  function fmtSize(n) {
    n = Math.max(0, Number(n) || 0);
    if (n < 1024) return n + ' B';
    if (n < 1024 * 1024) return (n / 1024).toFixed(n < 10240 ? 1 : 0) + ' KB';
    return (n / 1024 / 1024).toFixed(n < 10 * 1024 * 1024 ? 1 : 0) + ' MB';
  }

  // Strip anything that could escape the inbox or break the shell:
  // path separators, control chars, leading dots. Keep unicode names.
  function safeName(name) {
    let s = String(name || '').split(/[\\/]/).pop() || '';
    s = s.replace(/[\u0000-\u001f\u007f]/g, '').replace(/^\.+/, '').trim();
    if (!s) s = 'file';
    if (s.length > 80) {
      const dot = s.lastIndexOf('.');
      const ext = dot > 0 && s.length - dot <= 10 ? s.slice(dot) : '';
      s = s.slice(0, 80 - ext.length) + ext;
    }
    return s;
  }

  // name.ext -> name-2.ext, name-3.ext ... against a Set of taken names.
  function uniqueName(name, taken) {
    if (!taken.has(name)) return name;
    const dot = name.lastIndexOf('.');
    const stem = dot > 0 ? name.slice(0, dot) : name;
    const ext = dot > 0 ? name.slice(dot) : '';
    for (let i = 2; ; i++) {
      const cand = stem + '-' + i + ext;
      if (!taken.has(cand)) return cand;
    }
  }

  function kindOf(file) {
    const mime = String((file && file.type) || '').toLowerCase();
    if (mime.startsWith('image/')) return 'image';
    if (mime.startsWith('video/')) return 'video';
    const ext = String((file && file.name) || '').toLowerCase().split('.').pop();
    if (['jpg', 'jpeg', 'png', 'gif', 'webp', 'heic', 'heif', 'bmp'].includes(ext)) return 'image';
    if (['mp4', 'mov', 'm4v', 'webm', 'mkv', 'avi'].includes(ext)) return 'video';
    return 'file';
  }

  // Conservative vision-model detection; unknown models get the
  // sandbox-path route (agent can still apple-vision / shell them).
  function modelSupportsVision(model) {
    const m = String(model || '').toLowerCase();
    return /gpt-4o|gpt-4\.1|gpt-5|claude|gemini|qwen[^ ]*vl|qvq|glm-4v|llava|pixtral|internvl|step-1v|doubao[^ ]*vision|llama-3\.2[^ ]*vision|kimi[^ ]*vision|moonshot[^ ]*vision/.test(m);
  }

  // HEIC/HEIF are rejected by vision APIs; everything else common is fine.
  function inlineableImage(file) {
    const mime = String((file && file.type) || '').toLowerCase();
    if (/heic|heif/.test(mime)) return false;
    if (file && file.size > INLINE_IMAGE_MAX) return false;
    return true;
  }

  function b64OfBytes(bytes) {
    let bin = '';
    for (let i = 0; i < bytes.length; i += 32768) {
      bin += String.fromCharCode.apply(null, bytes.subarray(i, i + 32768));
    }
    return global.btoa(bin);
  }

  /* Save one File into the inbox. deps: {shell(cmd, timeout), quote(s),
     taken:Set<string>} — taken is updated with the final name.
     Returns {name, path, size, kind, mime, dataUrl|null}. */
  async function saveToInbox(file, deps) {
    if (!file) throw new Error('没有选中文件');
    if (file.size > MAX_BYTES) {
      throw new Error('「' + (file.name || '文件') + '」' + fmtSize(file.size) +
        '，超过单文件上限 ' + fmtSize(MAX_BYTES) + '，未保存');
    }
    const name = uniqueName(safeName(file.name), deps.taken);
    const path = INBOX_DIR + '/' + name;
    const bytes = new Uint8Array(await file.arrayBuffer());
    const quote = deps.quote;
    try {
      await deps.shell('mkdir -p ' + quote(INBOX_DIR), 30);
      if (!bytes.length) {
        await deps.shell(': > ' + quote(path), 30);
      }
      for (let off = 0; off < bytes.length; off += CHUNK_BYTES) {
        const chunk = bytes.subarray(off, off + CHUNK_BYTES);
        const redir = off === 0 ? ' > ' : ' >> ';
        const r = await deps.shell(
          'printf %s ' + quote(b64OfBytes(chunk)) + ' | base64 -d' + redir + quote(path), 120);
        if (r && r.exitCode) {
          throw new Error('写入沙盒失败（exit ' + r.exitCode + '）' +
            (r.stderr ? '：' + String(r.stderr).slice(0, 200) : ''));
        }
      }
      // Verify the byte count landed intact before promising the path.
      const chk = await deps.shell('wc -c < ' + quote(path), 30);
      const landed = parseInt(String((chk && chk.stdout) || '').trim(), 10);
      if (landed !== bytes.length) {
        throw new Error('写入校验失败（应为 ' + bytes.length + ' 字节，实际 ' +
          (Number.isFinite(landed) ? landed : '未知') + '），已删除残件');
      }
    } catch (e) {
      try { await deps.shell('rm -f ' + quote(path), 30); } catch (_) {}
      throw e;
    }
    deps.taken.add(name);
    const kind = kindOf(file);
    let dataUrl = null;
    if (kind === 'image' && inlineableImage(file)) {
      const mime = String(file.type || 'image/jpeg').toLowerCase();
      dataUrl = 'data:' + mime + ';base64,' + b64OfBytes(bytes);
    }
    return { name, path, size: bytes.length, kind, mime: String(file.type || ''), dataUrl };
  }

  /* Text block appended to the user message so the agent knows where
     the files are and how to read each kind. items: saved attachments
     plus {vision:boolean} decided by the caller. */
  function buildAttachmentNote(items) {
    if (!items || !items.length) return '';
    const lines = items.map((it) => {
      let how;
      if (it.kind === 'image' && it.vision && it.dataUrl) {
        how = '图片已随消息发送，可直接看；沙盒里也有原文件';
      } else if (it.kind === 'image') {
        how = '当前模型不能直接看图；需要时用 apple-vision ocr/classify 分析，或 shell 处理';
      } else if (it.kind === 'video') {
        how = '视频文件；需要时用 ffmpeg 抽帧/转码/提取音频';
      } else {
        how = '用 file_read 或 shell 读取';
      }
      return '- ' + it.path + '（' + fmtSize(it.size) + '）' + how;
    });
    return '\n\n[附件已存入沙盒]\n' + lines.join('\n');
  }

  Nexus.attach = {
    INBOX_DIR, MAX_BYTES, INLINE_IMAGE_MAX,
    fmtSize, safeName, uniqueName, kindOf,
    modelSupportsVision, inlineableImage,
    saveToInbox, buildAttachmentNote
  };
})(window);
