const state = {
  health: null,
  currentAnalysis: null,
  selectedScene: 'first_hello',
  loading: false,
  theme: 'light',
  lastRenderedAt: 0,
  captureAbort: null
};

const $ = (id) => document.getElementById(id);

function notifyNativeHost(payload) {
  try {
    window.webkit?.messageHandlers?.nativeHost?.postMessage(payload);
  } catch {}
}

function applyTheme(theme) {
  const normalized = theme === 'dark' ? 'dark' : 'light';
  state.theme = normalized;
  document.documentElement.setAttribute('data-theme', normalized);
  $('segLight')?.classList.toggle('active', normalized === 'light');
  $('segDark')?.classList.toggle('active', normalized === 'dark');
  const toggleBtn = $('btnThemeToggle');
  if (toggleBtn) {
    toggleBtn.title = normalized === 'dark' ? '当前苹果黑 · 点击切苹果白' : '当前苹果白 · 点击切苹果黑';
  }
  notifyNativeHost({ action: 'setTheme', value: normalized });
}

function showToast(msg, duration = 2400) {
  const el = $('toast');
  el.textContent = msg;
  el.classList.remove('hidden');
  clearTimeout(showToast._timer);
  showToast._timer = setTimeout(() => el.classList.add('hidden'), duration);
}

function sanitizeZeroPuncClient(text) {
  if (state.health?.settings?.zeroPunctuation === false) return text;
  return text
    .replace(/[\p{P}~～·—…|｜`^°+=<>《》「」『』【】〔〕（）()\[\]{}、，。！？；：“”‘’.,!?;:'"\/\\@#$%&*_]+/gu, ' ')
    .replace(/ {2,}/g, ' ');
}

function autoResizeTextarea(ta) {
  ta.style.height = 'auto';
  ta.style.height = `${Math.max(24, ta.scrollHeight)}px`;
}

async function api(path, options = {}) {
  const res = await fetch(path, {
    headers: { 'Content-Type': 'application/json', ...(options.headers || {}) },
    ...options
  });
  const data = await res.json();
  if (!res.ok || data.ok === false) {
    throw new Error(data.error || `请求失败 (${res.status})`);
  }
  return data;
}

function setLoadingState(active, labelText = '分析中') {
  state.loading = active;
  const root = $('panelRoot');
  const btn = $('btnCaptureNow');
  root.classList.toggle('is-loading', active);
  btn.classList.toggle('is-busy', active);
  btn.querySelector('.capture-label').textContent = active ? labelText : '抓取';

  if (active) {
    $('emptyState').classList.add('hidden');
    $('replyList').classList.add('hidden');
    $('skeletonList').classList.remove('hidden');
  } else {
    $('skeletonList').classList.add('hidden');
  }
}

// MARK: - Health & Settings
async function loadHealth() {
  try {
    const h = await api('/api/health');
    state.health = h;

    applyTheme(h.settings.theme || 'light');

    const dot = $('statusDot');
    dot.className = `status-dot ${h.engineOk ? 'ok' : 'err'}`;
    dot.title = h.engineOk ? `本地模型 ${h.activeModel}` : '千问四启动中';
    if (!h.engineOk) {
      loadHealth._retries = (loadHealth._retries || 0) + 1;
      if (loadHealth._retries <= 30) {
        clearTimeout(loadHealth._retryTimer);
        loadHealth._retryTimer = setTimeout(loadHealth, 3000);
      }
    } else {
      loadHealth._retries = 0;
      clearTimeout(loadHealth._retryTimer);
    }

    const watchOn = h.settings.watchEnabled !== false;
    $('btnWatchPill').classList.toggle('active', watchOn);
    $('setWatchEnabled').checked = watchOn;
    $('setZeroPunc').checked = h.settings.zeroPunctuation !== false;
    $('setMyName').value = h.settings.myName || '';
    $('setMyPersona').value = h.settings.myPersona || '';

    const sel = $('setModel');
    sel.innerHTML = '';
    (h.models || []).forEach((m) => {
      const opt = document.createElement('option');
      opt.value = m.name;
      opt.textContent = m.name;
      if (m.name === h.activeModel || m.name === h.settings.model) opt.selected = true;
      sel.appendChild(opt);
    });

    const wc = h.wechat || {};
    if (!state.currentAnalysis && wc.captureProtected) {
      document.querySelector('.empty-title').textContent = '用微信截图，自动生成回复';
      document.querySelector('.empty-sub').textContent = '开启「自动」，点微信输入框上方的剪刀，框选聊天气泡，点「完成」。新截图会交给本地模型，无需粘贴。';
    }
    $('diagLine').textContent = `引擎 ${h.engineOk ? '正常' : '离线'} · 录屏 ${wc.screenCaptureGranted ? '已授权' : '待授权'} · 辅助功能 ${wc.accessibilityGranted ? '已授权' : '待授权'}`;
  } catch (err) {
    showToast(err.message);
  }
}

// MARK: - Build Glass Reply Card
function createReplyCard(item, index = 0) {
  const card = document.createElement('div');
  card.className = 'glass-card reveal';
  card.style.animationDelay = `${index * 60}ms`;
  card.addEventListener('animationend', () => card.classList.remove('reveal'), { once: true });

  const top = document.createElement('div');
  top.className = 'card-top';

  const tag = document.createElement('span');
  tag.className = 'tag-pill';
  tag.textContent = item.tag || '回复';

  const btns = document.createElement('div');
  btns.className = 'card-btns';

  const btnCopy = document.createElement('button');
  btnCopy.className = 'mini-icon-btn';
  btnCopy.type = 'button';
  btnCopy.textContent = '复制';

  const btnPaste = document.createElement('button');
  btnPaste.className = 'paste-btn';
  btnPaste.type = 'button';
  btnPaste.innerHTML = '<span>填入</span>';

  btns.append(btnCopy, btnPaste);
  top.append(tag, btns);

  const editor = document.createElement('textarea');
  editor.className = 'reply-text';
  editor.rows = 1;
  editor.value = item.text || '';
  editor.addEventListener('input', () => {
    const cleaned = sanitizeZeroPuncClient(editor.value);
    if (cleaned !== editor.value) {
      const pos = editor.selectionStart;
      editor.value = cleaned;
      editor.setSelectionRange(Math.min(pos, cleaned.length), Math.min(pos, cleaned.length));
    }
    autoResizeTextarea(editor);
  });

  btnCopy.addEventListener('click', async () => {
    const txt = editor.value.trim();
    if (!txt) return;
    notifyNativeHost({ action: 'haptic' });
    await navigator.clipboard.writeText(txt);
    fetch('/api/record-sent', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ text: txt })
    }).catch(() => {});
    btnCopy.textContent = '已复制';
    setTimeout(() => { btnCopy.textContent = '复制'; }, 1200);
  });

  btnPaste.addEventListener('click', async () => {
    const txt = editor.value.trim();
    if (!txt || btnPaste.disabled) return;
    btnPaste.disabled = true;
    notifyNativeHost({ action: 'haptic' });

    card.classList.remove('reveal', 'sending');
    void card.offsetWidth;
    card.classList.add('sending');
    clearTimeout(card._sendingTimer);
    card._sendingTimer = setTimeout(() => card.classList.remove('sending'), 580);

    try {
      await api('/api/paste', {
        method: 'POST',
        body: JSON.stringify({ text: txt, autoSend: false })
      });
      btnPaste.classList.add('confirmed');
      btnPaste.innerHTML = `
        <svg class="check-svg" viewBox="0 0 16 16" aria-hidden="true">
          <path class="check-path" d="M3 8.5L6.5 12L13 4.5"></path>
        </svg>
        <span>已填入</span>
      `;
      setTimeout(() => {
        btnPaste.classList.remove('confirmed');
        btnPaste.innerHTML = '<span>填入</span>';
        btnPaste.disabled = false;
      }, 1400);
    } catch (err) {
      btnPaste.classList.remove('confirmed');
      btnPaste.innerHTML = '<span>填入</span>';
      btnPaste.disabled = false;
      showToast(err.message, 3200);
    }
  });

  card.append(top, editor);
  requestAnimationFrame(() => autoResizeTextarea(editor));
  return card;
}

function renderAnalysis(data) {
  const ts = Number(data.capturedAt) || Date.now();
  if (ts < state.lastRenderedAt) return;
  state.lastRenderedAt = ts;
  state.currentAnalysis = data;
  setLoadingState(false);

  $('contactTitle').textContent = data.contactName || '微语参谋';

  const whisperParts = [];
  if (data.lastHerMessage) whisperParts.push(`她刚说 ${data.lastHerMessage}`);
  if (Number(data.contextCount) > 1) whisperParts.push(`${data.contextCount} 轮上下文`);
  if (data.avoid) whisperParts.push(data.avoid);
  const whisper = $('whisperLine');
  if (whisperParts.length) {
    whisper.textContent = whisperParts.join(' · ');
    whisper.title = whisper.textContent;
    whisper.classList.remove('hidden');
  } else {
    whisper.classList.add('hidden');
  }

  $('emptyState').classList.add('hidden');
  const list = $('replyList');
  list.innerHTML = '';
  list.classList.remove('hidden');
  (data.replies || []).slice(0, 4).forEach((item, idx) => {
    list.appendChild(createReplyCard(item, idx));
  });
}

// MARK: - Actions
async function captureAndAnalyze() {
  state.captureAbort?.abort();
  const controller = new AbortController();
  state.captureAbort = controller;

  notifyNativeHost({ action: 'haptic' });
  setLoadingState(true, '读微信');
  const stepTimer = setTimeout(() => {
    if (state.captureAbort === controller && state.loading) {
      $('btnCaptureNow').querySelector('.capture-label').textContent = '想回复';
    }
  }, 600);
  const queueTimer = setTimeout(() => {
    if (state.captureAbort === controller && state.loading) {
      $('btnCaptureNow').querySelector('.capture-label').textContent = '排队中';
    }
  }, 4200);

  try {
    const data = await api('/api/capture-analyze', {
      method: 'POST',
      signal: controller.signal,
      body: JSON.stringify({})
    });
    clearTimeout(stepTimer);
    clearTimeout(queueTimer);
    if (state.captureAbort !== controller) return;
    renderAnalysis(data);
  } catch (err) {
    clearTimeout(stepTimer);
    clearTimeout(queueTimer);
    if (err.name === 'AbortError' || state.captureAbort !== controller) return;
    setLoadingState(false);
    state.currentAnalysis = null;
    $('contactTitle').textContent = '微语参谋';
    $('whisperLine').classList.add('hidden');
    $('replyList').replaceChildren();
    $('replyList').classList.add('hidden');
    document.querySelector('.empty-title').textContent = '抓取未完成';
    document.querySelector('.empty-sub').textContent = err.message;
    $('emptyState').classList.remove('hidden');
  }
}

$('btnCaptureNow').addEventListener('click', captureAndAnalyze);
$('btnEmptyCapture').addEventListener('click', captureAndAnalyze);

// Close (×) button (hidden visually inside native host so native SF Symbol NSButton occupies the slot)
if (window.webkit?.messageHandlers?.nativeHost) {
  $('btnClosePanel').style.visibility = 'hidden';
  $('btnClosePanel').style.pointerEvents = 'none';
}
$('btnClosePanel').addEventListener('click', () => {
  notifyNativeHost({ action: 'closeApp' });
  setTimeout(() => {
    window.close();
  }, 220);
});

// Theme toggle button & segmented control
async function switchTheme(nextTheme) {
  applyTheme(nextTheme);
  notifyNativeHost({ action: 'haptic' });
  try {
    await api('/api/settings', {
      method: 'PUT',
      body: JSON.stringify({ theme: nextTheme })
    });
  } catch {}
}

$('btnThemeToggle').addEventListener('click', () => {
  switchTheme(state.theme === 'dark' ? 'light' : 'dark');
});
$('segLight').addEventListener('click', () => switchTheme('light'));
$('segDark').addEventListener('click', () => switchTheme('dark'));

$('btnRegenerate').addEventListener('click', async () => {
  if (state.loading) return;
  if (!state.currentAnalysis) return captureAndAnalyze();

  notifyNativeHost({ action: 'haptic' });
  setLoadingState(true, '换一批');
  try {
    const isTextMode = state.currentAnalysis.source === 'wechat_text' || state.currentAnalysis.source === 'text';
    const data = await api('/api/analyze-text', {
      method: 'POST',
      body: JSON.stringify({
        contactName: state.currentAnalysis.contactName,
        messages: state.currentAnalysis.messages || [],
        rawText: state.currentAnalysis.rawText || '',
        capturedAt: state.currentAnalysis.capturedAt,
        selection: state.currentAnalysis.source === 'wechat_screenshot',
        fromClipboardText: state.currentAnalysis.source === 'wechat_text',
        useLastImage: !isTextMode,
        extraHint: '请换一组更不一样的角度 保持自然口语零标点'
      })
    });
    renderAnalysis(data);
  } catch (err) {
    setLoadingState(false);
    $('replyList').classList.remove('hidden');
    showToast(err.message);
  }
});

$('btnClearCtx')?.addEventListener('click', async () => {
  notifyNativeHost({ action: 'haptic' });
  try {
    await api('/api/clear-context', { method: 'POST', body: '{}' });
  } catch {}
  state.currentAnalysis = null;
  state.lastRenderedAt = Date.now();
  setLoadingState(false);
  $('contactTitle').textContent = '微语参谋';
  $('whisperLine').classList.add('hidden');
  $('replyList').replaceChildren();
  $('replyList').classList.add('hidden');
  document.querySelector('.empty-title').textContent = '自动读微信上下文 出 4 种回复';
  document.querySelector('.empty-sub').textContent = '打开左侧任意微信聊天窗口，自动结合整屏上下文给出 4 种不同风格回复，也可随时点右上「抓取」';
  $('emptyState').classList.remove('hidden');
  showToast('已清空上下文，可切新对话');
});

// Watch toggle pill
$('btnWatchPill').addEventListener('click', async () => {
  const next = !$('btnWatchPill').classList.contains('active');
  $('btnWatchPill').classList.toggle('active', next);
  $('setWatchEnabled').checked = next;
  notifyNativeHost({ action: 'haptic' });
  try {
    await api('/api/settings', {
      method: 'PUT',
      body: JSON.stringify({ watchEnabled: next })
    });
    showToast(next ? '已开启自动监听' : '已暂停自动监听');
  } catch (err) {
    showToast(err.message);
  }
});

// Screenshot upload & drop
async function analyzeImageFile(file) {
  if (!file || state.loading) return;
  const reader = new FileReader();
  reader.onload = async () => {
    setLoadingState(true, '读截图');
    try {
      const ext = (file.name.split('.').pop() || 'png').toLowerCase();
      const data = await api('/api/analyze-image', {
        method: 'POST',
        body: JSON.stringify({ imageBase64: reader.result, ext })
      });
      renderAnalysis(data);
    } catch (err) {
      setLoadingState(false);
      if (state.currentAnalysis) $('replyList').classList.remove('hidden');
      else $('emptyState').classList.remove('hidden');
      showToast(err.message, 3200);
    }
  };
  reader.readAsDataURL(file);
}

$('fileScreenshot').addEventListener('change', (e) => {
  if (e.target.files?.[0]) analyzeImageFile(e.target.files[0]);
  e.target.value = '';
});
$('fileScreenshotDock').addEventListener('change', (e) => {
  if (e.target.files?.[0]) analyzeImageFile(e.target.files[0]);
  e.target.value = '';
});

const root = $('panelRoot');
['dragenter', 'dragover'].forEach((ev) => {
  window.addEventListener(ev, (e) => {
    e.preventDefault();
    root.classList.add('dragover');
  });
});
['dragleave', 'drop'].forEach((ev) => {
  window.addEventListener(ev, (e) => {
    e.preventDefault();
    root.classList.remove('dragover');
  });
});
window.addEventListener('drop', (e) => {
  const file = e.dataTransfer?.files?.[0];
  if (file) analyzeImageFile(file);
});

// MARK: - Slide-up Sheets
$('btnOpenIce').addEventListener('click', () => {
  $('sheetSettings').classList.add('hidden');
  $('sheetIce').classList.remove('hidden');
});

$('btnOpenSettings').addEventListener('click', () => {
  $('sheetIce').classList.add('hidden');
  $('sheetSettings').classList.remove('hidden');
  loadHealth();
});

document.querySelectorAll('.sheet-close').forEach((btn) => {
  btn.addEventListener('click', () => {
    $(btn.dataset.close).classList.add('hidden');
  });
});

document.querySelectorAll('#sceneChips .chip').forEach((chip) => {
  chip.addEventListener('click', () => {
    state.selectedScene = chip.dataset.scene;
    document.querySelectorAll('#sceneChips .chip').forEach((c) => c.classList.toggle('active', c === chip));
  });
});

$('btnGenIcebreaker').addEventListener('click', async () => {
  const btn = $('btnGenIcebreaker');
  btn.disabled = true;
  btn.textContent = '构思中';
  notifyNativeHost({ action: 'haptic' });
  try {
    const data = await api('/api/icebreaker', {
      method: 'POST',
      body: JSON.stringify({
        contactName: state.currentAnalysis?.contactName || '',
        scene: state.selectedScene,
        clue: $('iceClue').value.trim()
      })
    });
    const list = $('iceList');
    list.innerHTML = '';
    (data.icebreakers || []).forEach((item, idx) => list.appendChild(createReplyCard(item, idx)));
  } catch (err) {
    showToast(err.message);
  } finally {
    btn.disabled = false;
    btn.textContent = '生成 3 条开场';
  }
});

$('btnSaveSettings').addEventListener('click', async () => {
  try {
    await api('/api/settings', {
      method: 'PUT',
      body: JSON.stringify({
        theme: state.theme,
        zeroPunctuation: $('setZeroPunc').checked,
        watchEnabled: $('setWatchEnabled').checked,
        myName: $('setMyName').value.trim(),
        myPersona: $('setMyPersona').value.trim(),
        model: $('setModel').value
      })
    });
    await loadHealth();
    $('sheetSettings').classList.add('hidden');
    showToast('已保存');
  } catch (err) {
    showToast(err.message);
  }
});

$('btnOpenScreenPrivacy')?.addEventListener('click', () => {
  notifyNativeHost({ action: 'openPrivacy', target: 'screen' });
});

$('btnOpenAxPrivacy').addEventListener('click', () => {
  notifyNativeHost({ action: 'openPrivacy', target: 'accessibility' });
});

// MARK: - SSE Live Stream
function connectSSE() {
  const es = new EventSource('/api/events');
  es.addEventListener('ready', (e) => {
    try {
      const payload = JSON.parse(e.data);
      if (payload.lastAnalysis && (!state.currentAnalysis || (Number(payload.lastAnalysis.capturedAt) || 0) > state.lastRenderedAt)) {
        renderAnalysis(payload.lastAnalysis);
      }
    } catch {}
  });
  es.addEventListener('settings_updated', (e) => {
    try {
      const s = JSON.parse(e.data);
      if (s.theme) applyTheme(s.theme);
    } catch {}
  });
  es.addEventListener('selection_reading', (e) => {
    let kind = 'image';
    try { kind = JSON.parse(e.data).kind || 'image'; } catch {}
    setLoadingState(true, kind === 'text' ? '读消息' : '读截图');
    $('whisperLine').classList.add('hidden');
    if (kind !== 'text') $('contactTitle').textContent = '微信截图';
  });
  es.addEventListener('selection_end', (e) => {
    let d = {};
    try { d = JSON.parse(e.data); } catch {}
    setLoadingState(false);
    if (d.silentIgnore) {
      if (state.currentAnalysis) $('replyList').classList.remove('hidden');
      else $('emptyState').classList.remove('hidden');
      return;
    }
    state.currentAnalysis = null;
    $('replyList').classList.add('hidden');
    $('emptyState').classList.remove('hidden');
    $('contactTitle').textContent = '微语参谋';
    if (d.error) showToast(d.error, 4500);
  });
  es.addEventListener('watcher_reading', (e) => {
    if (state.loading) return;
    let d = {};
    try { d = JSON.parse(e.data); } catch {}
    setLoadingState(true, '读微信');
    if (d.contactName) $('contactTitle').textContent = d.contactName;
  });
  es.addEventListener('watcher_end', (e) => {
    if (!state.loading) return;
    setLoadingState(false);
    if (state.currentAnalysis) $('replyList').classList.remove('hidden');
    else $('emptyState').classList.remove('hidden');
    let d = {};
    try { d = JSON.parse(e.data); } catch {}
    if (d.error) showToast(d.error, 3600);
  });
  es.addEventListener('new_message', (e) => {
    try {
      const payload = JSON.parse(e.data);
      renderAnalysis(payload);
      notifyNativeHost({ action: 'popup' });
      notifyNativeHost({ action: 'haptic' });
    } catch {}
  });
  es.addEventListener('analysis_done', (e) => {
    try {
      const payload = JSON.parse(e.data);
      renderAnalysis(payload);
    } catch {}
  });
  es.onerror = () => {
    setTimeout(() => {
      if (es.readyState === EventSource.CLOSED) connectSSE();
    }, 3000);
  };
}

loadHealth();
connectSSE();
