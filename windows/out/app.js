/* Field Notes - Windows shell frontend.
   Talks only to the Rust shell via window.__TAURI__ (no network from the
   webview). Implements docs/FRONTEND-IPC-CONTRACT.md v1, including the
   binding wording rules:
     - audio toggle names the exact app: "Capture audio from <app> (selected app only)"
     - both capture toggles default OFF, every meeting; nothing is remembered
     - slide-content toggle renders disabled with the shell's reason
     - "No recording is saved on this laptop" (never a cloud-retention promise)
     - on daily limit: say the free daily allowance is spent; no upgrade hints */

(function () {
  const T = window.__TAURI__;
  const invoke = T.core.invoke;
  const listen = T.event.listen;

  const $ = (id) => document.getElementById(id);
  const show = (id) => $(id).classList.remove('hidden');
  const hide = (id) => $(id).classList.add('hidden');

  const state = {
    probe: null,
    apps: [],               // AudioSessionInfo[] { pid, name, state }
    selectedApp: null,      // { pid, name }
    audioOn: false,
    micOn: false,
    windowOn: false,
    ocrOn: false,
    windowTitle: null,
    meetingId: null,
    capturing: false,
    startedAt: 0,
    slides: 0,
    pollTimer: null,
    elapsedTimer: null,
  };

  const VIEWS = ['setup', 'past', 'live', 'done', 'about'];

  function showView(name) {
    for (const v of VIEWS) hide('view-' + v);
    show('view-' + name);
    for (const nav of ['new', 'past', 'about']) {
      $('nav-' + nav).classList.remove('nav-active');
    }
    if (name === 'setup') $('nav-new').classList.add('nav-active');
    if (name === 'done' && !viewingFromPast) $('nav-new').classList.add('nav-active');
    if (name === 'past' || (name === 'done' && viewingFromPast)) $('nav-past').classList.add('nav-active');
    if (name === 'about') $('nav-about').classList.add('nav-active');
  }

  function switchScreen(name) {
    if (name === 'link') {
      show('screen-link');
      hide('screen-shell');
      return;
    }
    hide('screen-link');
    show('screen-shell');
    showView(name);
  }

  /* Sidebar navigation. During a live capture the nav is locked so the
     recording view cannot be left by accident. */
  let viewingFromPast = false;

  $('nav-new').addEventListener('click', () => {
    if (state.capturing) return;
    viewingFromPast = false;
    showView('setup');
  });
  $('nav-past').addEventListener('click', async () => {
    if (state.capturing) return;
    await loadPastMeetings();
    showView('past');
  });
  $('nav-about').addEventListener('click', async () => {
    if (state.capturing) return;
    await fillAbout();
    refreshGcalStatus();
    showView('about');
  });

  async function fillAbout() {
    // Link state, straight from the service check.
    try {
      const st = await invoke('fn_link_status');
      $('about-link-chip').textContent = st.linked ? 'Linked' : 'Not linked';
      $('about-link-chip').classList.toggle('linked-chip-off', !st.linked);
      $('about-link-desc').textContent = st.linked
        ? 'This laptop is approved by the family service.'
        : 'This laptop is not linked right now (' + (st.state || 'unknown') + ').';
    } catch (e) {
      $('about-link-chip').textContent = 'Unknown';
      $('about-link-desc').textContent = 'Could not check the link: ' + e;
    }
    // App-audio support from the helper probe.
    try {
      const probe = state.probe || await invoke('fn_probe');
      const ok = probe && probe.ok && probe.supportsSystemAudio;
      $('about-audio-state').textContent = ok ? 'Available' : 'Not available';
      $('about-audio-state').className = ok ? 'ledger-state-ok' : 'ledger-state-bad';
    } catch (_) {
      $('about-audio-state').textContent = 'Unknown';
      $('about-audio-state').className = 'ledger-state-bad';
    }
    // Slide-upload gate reason, as the shell reports it.
    try {
      const v = await invoke('fn_slide_vision_status');
      $('about-vision-reason').textContent = v.reason || '';
    } catch (_) { /* keep empty */ }
    $('about-version').textContent = 'Field Notes for Windows 0.5.0';
  }

  // Minimal safe renderer for the notes document: escapes everything,
  // then applies headers/bold/italic markup. No innerHTML with raw content.
  function renderNotes(doc, container) {
    container.innerHTML = '';
    for (const line of doc.split('\n')) {
      const esc = line.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
      const styled = esc
        .replace(/^# (.*)$/, '<h3 class="nv-h1">$1</h3>')
        .replace(/^## (.*)$/, '<h4 class="nv-h2">$1</h4>')
        .replace(/\*\*([^*]+)\*\*/g, '<strong>$1</strong>')
        .replace(/\*([^*]+)\*/g, '<em>$1</em>');
      const div = document.createElement('div');
      if (styled.trim() === '') div.className = 'nv-gap';
      div.innerHTML = styled || '&nbsp;';
      container.appendChild(div);
    }
  }

  function fmtElapsed(ms) {
    const s = Math.floor(ms / 1000);
    const m = Math.floor(s / 60);
    const h = Math.floor(m / 60);
    const pad = (n) => String(n).padStart(2, '0');
    return h > 0 ? `${h}:${pad(m % 60)}:${pad(s % 60)}` : `${m}:${pad(s % 60)}`;
  }

  /* ---------------- link screen ---------------- */

  function linkShow(which) {
    for (const p of ['idle', 'waiting', 'pending', 'error']) hide('link-' + p);
    show('link-' + which);
  }

  async function refreshLinkStatus() {
    try {
      const st = await invoke('fn_link_status');
      if (st.linked) { enterSetup(); return; }
      if (st.state === 'pending') {
        linkShow('pending');
        $('link-pending-reason').textContent =
          st.reason === 'not-on-family-list'
            ? 'The owner adds this Google email on the service manage page, then the link completes.'
            : 'Ask the owner to approve this laptop on the service manage page.';
      } else {
        linkShow('idle');
      }
    } catch (e) {
      $('link-error-text').textContent = 'Could not check the link: ' + e;
      linkShow('error');
    }
  }

  $('btn-link').addEventListener('click', async () => {
    linkShow('waiting');
    $('link-waiting-text').textContent = 'Finish sign-in in your browser…';
    try { await invoke('fn_begin_google_link'); }
    catch (e) { $('link-error-text').textContent = String(e); linkShow('error'); }
  });
  $('btn-link-recheck').addEventListener('click', refreshLinkStatus);
  $('btn-link-retry').addEventListener('click', refreshLinkStatus);

  /* ---------------- setup screen ---------------- */

  async function enterSetup() {
    switchScreen('setup');
    // Probe gates the audio toggle; the helper is the truth about support.
    try { state.probe = await invoke('fn_probe'); }
    catch (e) { state.probe = { ok: false, error: String(e) }; }
    if (!state.probe.ok || !state.probe.supportsSystemAudio) {
      $('audio-desc').textContent = 'App audio capture is not available on this PC' +
        (state.probe && state.probe.error ? ': ' + state.probe.error : '.');
      $('toggle-audio').classList.add('toggle-disabled');
    }
    // Slide-content toggle renders disabled with the shell's reason.
    try {
      const v = await invoke('fn_slide_vision_status');
      $('vision-reason').textContent = v.reason;
    } catch (_) { /* keep placeholder */ }
    await refreshApps();
    await loadPastMeetings();
  }

  async function refreshApps() {
    const list = $('app-picker-list');
    list.innerHTML = '';
    try {
      state.apps = await invoke('fn_list_audio_apps');
    } catch (_) { state.apps = []; }
    const active = state.apps.filter(a => a.state === 'active');
    const rest = state.apps.filter(a => a.state !== 'active');
    const ordered = [...active, ...rest];
    if (ordered.length === 0) {
      list.innerHTML = '<div class="app-option-empty">No app is playing or holding audio right now. ' +
        'Open your meeting app first, then refresh.</div>';
      return;
    }
    for (const app of ordered) {
      const row = document.createElement('div');
      row.className = 'app-option' + (state.selectedApp && state.selectedApp.pid === app.pid ? ' selected' : '');
      row.setAttribute('role', 'option');
      row.setAttribute('aria-selected', state.selectedApp && state.selectedApp.pid === app.pid ? 'true' : 'false');
      row.tabIndex = 0;
      const name = document.createElement('span');
      name.textContent = app.name;
      const st = document.createElement('span');
      st.className = 'app-option-state';
      st.textContent = app.state === 'active' ? 'playing audio' : 'idle';
      row.appendChild(name); row.appendChild(st);
      const pick = () => {
        state.selectedApp = { pid: app.pid, name: app.name };
        for (const el of list.children) { el.classList.remove('selected'); el.setAttribute('aria-selected', 'false'); }
        row.classList.add('selected');
        row.setAttribute('aria-selected', 'true');
        $('audio-desc').textContent = 'Capture audio from ' + app.name + ' (selected app only).';
        $('audio-risk').classList.remove('hidden');
      };
      row.addEventListener('click', pick);
      row.addEventListener('keydown', (ev) => {
        if (ev.key === 'Enter' || ev.key === ' ') { ev.preventDefault(); pick(); }
      });
      list.appendChild(row);
    }
  }

  $('btn-refresh-apps').addEventListener('click', refreshApps);

  function setToggle(el, on) {
    el.classList.toggle('on', on);
    el.setAttribute('aria-checked', on ? 'true' : 'false');
  }

  async function flipAudio() {
    if ($('toggle-audio').classList.contains('toggle-disabled')) return;
    if (!state.audioOn) {
      // Turning ON needs a chosen app; the grant names exactly that app.
      if (!state.selectedApp) {
        show('app-picker');
        if (state.apps.length === 0) await refreshApps();
        return;
      }
      try {
        await invoke('fn_grant_audio_consent', {
          meetingId: currentMeetingId(), appName: state.selectedApp.name, pid: state.selectedApp.pid,
        });
        state.audioOn = true;
        setToggle($('toggle-audio'), true);
        hide('app-picker');
      } catch (e) { $('setup-error').textContent = String(e); }
    } else {
      try {
        await invoke('fn_revoke_audio_consent', {
          meetingId: currentMeetingId(), appName: state.selectedApp.name, pid: state.selectedApp.pid,
        });
      } catch (_) { /* revoke is local; keep UI honest anyway */ }
      state.audioOn = false;
      setToggle($('toggle-audio'), false);
    }
  }

  async function flipMic() {
    if (!state.micOn) {
      try {
        await invoke('fn_grant_mic_consent', { meetingId: currentMeetingId() });
        state.micOn = true;
        setToggle($('toggle-mic'), true);
      } catch (e) { $('setup-error').textContent = String(e); }
    } else {
      try { await invoke('fn_revoke_mic_consent', { meetingId: currentMeetingId() }); } catch (_) {}
      state.micOn = false;
      setToggle($('toggle-mic'), false);
    }
  }

  async function flipWindow() {
    if (!state.windowOn) {
      // The OS picker is the consent: picking a window turns this on.
      try {
        await invoke('fn_pick_and_start_window_capture', {
          meetingId: currentMeetingId(),
          ocrEnabled: state.ocrOn,
        });
        // fn-window-picked / fn-window-capture-ended events finish the story.
      } catch (e) { $('setup-error').textContent = String(e); }
    } else {
      try { await invoke('fn_stop_window_capture'); } catch (_) {}
      if (state.ocrOn) { state.ocrOn = false; setToggle($('toggle-ocr'), false); }
    }
  }

  function flipOcr() {
    // On-device reading only (Windows' built-in OCR): no OS prompt, no upload.
    // Dependency is enforced: slide text needs slide timestamps (a picked window).
    if (!state.ocrOn && !state.windowOn) {
      $('setup-error').textContent = 'Turn Slide timestamps on first (pick a window); slide text needs it.';
      return;
    }
    state.ocrOn = !state.ocrOn;
    setToggle($('toggle-ocr'), state.ocrOn);
    $('setup-error').textContent = '';
  }

  $('toggle-audio').addEventListener('click', flipAudio);
  $('toggle-mic').addEventListener('click', flipMic);
  $('toggle-window').addEventListener('click', flipWindow);
  $('toggle-ocr').addEventListener('click', flipOcr);

  // Keyboard: every switch toggles with Enter or Space, like a native control.
  for (const id of ['toggle-audio', 'toggle-mic', 'toggle-window', 'toggle-ocr']) {
    $(id).addEventListener('keydown', (ev) => {
      if (ev.key === 'Enter' || ev.key === ' ') {
        ev.preventDefault();
        $(id).click();
      }
    });
  }

  function currentMeetingId() {
    if (!state.meetingId) {
      const name = ($('meeting-name').value || 'Meeting').trim() || 'Meeting';
      state.meetingId = name.replace(/\s+/g, '-').toLowerCase() + '-' +
        new Date().toISOString().slice(0, 16).replace(/[:T]/g, '');
    }
    return state.meetingId;
  }

  $('btn-start').addEventListener('click', async () => {
    $('setup-error').textContent = '';
    if (!state.audioOn || !state.selectedApp) {
      $('setup-error').textContent = 'Turn on app audio and choose the meeting app first.';
      return;
    }
    if (state.ocrOn && !state.windowOn) {
      $('setup-error').textContent = 'Slide text notes needs Slide timestamps on (pick a window), or turn slide text off.';
      return;
    }
    const meetingId = currentMeetingId();
    try {
      await invoke('fn_start_capture', {
        meetingId,
        appName: state.selectedApp.name,
        pid: state.selectedApp.pid,
        language: $('language').value,
        micEnabled: state.micOn,
      });
    } catch (e) {
      $('setup-error').textContent = String(e);
      return;
    }
    enterLive(meetingId);
  });

  /* ---------------- live screen ---------------- */

  function scopePills(st) {
    const pills = [];
    const scope = st && (st.scope_label || st.scopeLabel);
    if (scope) pills.push('Audio: ' + scope);
    if (st && st.mic_live) pills.push('Your microphone');
    const win = (st && st.window_label) || (state.windowOn && state.windowTitle);
    if (win) pills.push('Slides: ' + win);
    if (win && state.ocrOn) pills.push('Slide text: on this laptop');
    return pills;
  }

  function renderScope(st) {
    const box = $('live-scope');
    box.innerHTML = '';
    for (const p of scopePills(st)) {
      const el = document.createElement('span');
      el.className = 'scope-pill';
      el.textContent = p;
      box.appendChild(el);
    }
  }

  function enterLive(meetingId) {
    state.capturing = true;
    state.startedAt = Date.now();
    state.slides = 0;
    $('stat-slides').textContent = '0';
    $('live-notice').textContent = '';
    switchScreen('live');
    renderScope({ scopeLabel: state.selectedApp.name + ' (selected app only)', mic_live: state.micOn });

    state.elapsedTimer = setInterval(() => {
      $('stat-elapsed').textContent = fmtElapsed(Date.now() - state.startedAt);
    }, 1000);

    state.pollTimer = setInterval(async () => {
      try {
        const st = await invoke('fn_capture_status');
        $('stat-acked').textContent = String(st.chunks_acked);
        renderScope(st);
        if (st.last_event && /daily/i.test(st.last_event)) {
          $('live-notice').textContent =
            'The free daily allowance is spent and capture has paused. Stop to finish the notes.';
        }
      } catch (_) { /* events carry the details */ }
    }, 2000);
  }

  $('btn-stop').addEventListener('click', async () => {
    try { if (state.windowOn) await invoke('fn_stop_window_capture'); } catch (_) {}
    try { await invoke('fn_stop_capture'); } catch (_) {}
    clearInterval(state.pollTimer);
    clearInterval(state.elapsedTimer);
    // The capture thread flushes the partial chunk and writes the notes
    // asynchronously; wait for it to finish before showing them.
    const deadline = Date.now() + 45000;
    while (Date.now() < deadline) {
      try {
        const st = await invoke('fn_capture_status');
        if (!st.capturing) break;
      } catch (_) { break; }
      await new Promise(r => setTimeout(r, 1000));
    }
    state.capturing = false;
    enterDone(state.meetingId);
  });

  /* ---------------- done screen ---------------- */

  let viewingMeetingId = null;

  async function enterDone(meetingId) {
    viewingFromPast = false;
    switchScreen('done');
    viewingMeetingId = meetingId;
    draftReset();
    $('calendar-box').classList.add('hidden');
    $('calendar-result').textContent = '';
    $('export-result').textContent = '';
    $('done-title').textContent = 'Meeting finished';
    const box = $('done-notes');
    box.textContent = 'Assembling notes…';
    try {
      const doc = await invoke('fn_get_notes', { meetingId });
      renderNotes(doc, box);
      $('done-summary').textContent = '';
    } catch (_) {
      box.textContent = '';
      $('done-summary').textContent = 'The meeting ended before any part could be noted.';
    }
  }

  /* ------------ Google Calendar connect (off by default) ------------ */
  let gcalConnected = false;
  let calendarSaveMode = 'ics'; // 'ics' | 'google'

  async function refreshGcalStatus() {
    try {
      const st = await invoke('fn_gcal_status');
      gcalConnected = !!st.connected;
      gcalEmail = st.email || null;
      $('gcal-desc').textContent = st.connected
        ? 'Connected as ' + (st.email || 'your Google account')
        : 'Not connected';
      $('gcal-chip').classList.toggle('hidden', !st.connected);
      $('btn-gcal-connect').classList.toggle('hidden', st.connected);
      $('btn-gcal-disconnect').classList.toggle('hidden', !st.connected);
    } catch (e) { $('gcal-desc').textContent = String(e); }
  }

  $('btn-gcal-connect').addEventListener('click', async () => {
    $('gcal-status-line').textContent = 'Opening Google sign-in in your browser...';
    try { await invoke('fn_gcal_connect'); }
    catch (e) { $('gcal-status-line').textContent = String(e); }
  });

  $('btn-gcal-disconnect').addEventListener('click', async () => {
    try {
      await invoke('fn_gcal_disconnect');
      $('gcal-status-line').textContent =
        'Disconnected. The Field Notes calendar and its events stay in your Google account; this laptop can no longer add to it.';
      await refreshGcalStatus();
    } catch (e) { $('gcal-status-line').textContent = String(e); }
  });

  listen('fn-gcal', (ev) => {
    const p = ev.payload || {};
    if (p.stage === 'done') {
      $('gcal-status-line').textContent = 'Google Calendar connected' + (p.email ? ' as ' + p.email : '') + '.';
      refreshGcalStatus();
    } else if (p.stage === 'error') {
      $('gcal-status-line').textContent = p.reason || 'Connect failed.';
    } else if (p.stage === 'signed-in') {
      $('gcal-status-line').textContent = 'Sign-in received, finishing...';
    }
  });

  let gcalEmail = null;

  function setCalendarSaveMode(mode) {
    calendarSaveMode = mode;
    const google = mode === 'google';
    const acct = gcalEmail ? ' (' + gcalEmail + ')' : '';
    $('calendar-mode').firstChild.textContent = google
      ? 'Save to: your Field Notes Google Calendar' + acct + ' '
      : 'Save to: a calendar file (.ics) ';
    $('calendar-mode-switch').classList.toggle('hidden', google || !gcalConnected);
    $('calendar-mode-switch-ics').classList.toggle('hidden', !google);
    $('calendar-intro').textContent = google
      ? 'Adds the event you review below straight to your Field Notes Google Calendar. Only events you confirm here are added; nothing else in your Google account is touched.'
      : 'Creates a calendar file (.ics) and passes it to your calendar app for confirmation. It is not Google Calendar sync.';
    $('calendar-dialog-note').textContent = google
      ? 'It can be the meeting itself or a follow-up. Check or change every field - pressing Create calendar event adds it directly to your Field Notes Google Calendar' + acct + '.'
      : 'It can be the meeting itself or a follow-up. Check or change every field - the event is only a suggestion until you save it in your calendar app.';
  }
  $('calendar-mode-switch').addEventListener('click', (ev) => { ev.preventDefault(); setCalendarSaveMode('google'); });
  $('calendar-mode-switch-ics').addEventListener('click', (ev) => { ev.preventDefault(); setCalendarSaveMode('ics'); });

  /* ------------ AI notes draft (owner-initiated, review before save) ------------ */

  let currentDraft = null;
  const draftKeep = new Set();

  const DRAFT_GROUPS = [
    ['findings', 'Key findings'],
    ['observations', 'Observations'],
    ['follow_ups', 'Follow-ups (suggestions, not commitments)'],
    ['uncertainties', 'Uncertainties'],
  ];

  function draftReset() {
    currentDraft = null;
    $('draft-status').textContent = '';
    const box = $('draft-review');
    if (box) { box.innerHTML = ''; box.classList.add('hidden'); }
    const btn = $('btn-apply-draft');
    if (btn) { btn.classList.add('hidden'); btn.disabled = true; btn.textContent = 'Add reviewed draft to notes'; }
    draftKeep.clear();
  }

  function renderDraft(draft) {
    const box = $('draft-review');
    box.innerHTML = '';
    draftKeep.clear();
    const tag = document.createElement('div');
    tag.className = 'draft-label';
    tag.textContent = 'DRAFT - not saved. Read every line before keeping it.';
    box.appendChild(tag);
    const title = document.createElement('div');
    title.className = 'draft-title';
    title.textContent = draft.title || 'Draft notes';
    box.appendChild(title);
    const hint = document.createElement('div');
    hint.className = 'draft-hint';
    hint.textContent = 'Tick only the lines you have read and confirmed against their quote. ' +
      'A quote proves the words were said - it cannot prove the line means the same thing.';
    box.appendChild(hint);
    let any = false;
    let idx = 0;
    for (const [key, label] of DRAFT_GROUPS) {
      const items = Array.isArray(draft[key]) ? draft[key] : [];
      if (!items.length) continue;
      any = true;
      const h = document.createElement('div');
      h.className = 'draft-group';
      h.textContent = label;
      box.appendChild(h);
      for (const it of items) {
        const myIdx = idx++;
        const row = document.createElement('div');
        row.className = 'draft-item';
        const check = document.createElement('input');
        check.type = 'checkbox';
        check.checked = false;
        check.className = 'draft-item-check';
        check.title = 'Keep this line in the notes';
        check.addEventListener('change', () => {
          if (check.checked) draftKeep.add(myIdx); else draftKeep.delete(myIdx);
          row.classList.toggle('draft-item-dropped', !check.checked);
          $('btn-apply-draft').disabled = draftKeep.size === 0;
          $('btn-apply-draft').textContent = draftKeep.size === 0
            ? 'Add reviewed draft to notes'
            : 'Add ' + draftKeep.size + ' reviewed line' + (draftKeep.size === 1 ? '' : 's') + ' to notes';
        });
        row.appendChild(check);
        const body = document.createElement('div');
        body.className = 'draft-item-body';
        const t = document.createElement('div');
        t.className = 'draft-item-text';
        t.textContent = it.text || '';
        body.appendChild(t);
        for (const q of (it.quotes || [])) {
          const quote = document.createElement('div');
          quote.className = 'draft-quote';
          quote.textContent = '"' + q + '"';
          body.appendChild(quote);
        }
        row.appendChild(body);
        box.appendChild(row);
      }
    }
    if (!any) {
      const p = document.createElement('div');
      p.className = 'body-text';
      p.textContent = 'The draft found nothing it could support with source quotes.';
      box.appendChild(p);
      box.classList.remove('hidden');
      return;
    }
    box.classList.remove('hidden');
    const applyBtn = $('btn-apply-draft');
    applyBtn.classList.remove('hidden');
    applyBtn.disabled = true;
    applyBtn.textContent = 'Add reviewed draft to notes';
  }

  function draftMarkdown(draft) {
    let md = '### ' + (draft.title || 'Draft notes') + '\n\n';
    let idx = 0;
    for (const [key, label] of DRAFT_GROUPS) {
      const items = Array.isArray(draft[key]) ? draft[key] : [];
      if (!items.length) continue;
      const kept = items.filter(() => { const k = draftKeep.has(idx); idx++; return k; });
      if (!kept.length) continue;
      md += '**' + label + '**\n';
      for (const it of kept) {
        md += '- ' + (it.text || '') + '\n';
        for (const q of (it.quotes || [])) md += '  > "' + q + '"\n';
      }
      md += '\n';
    }
    return md;
  }

  $('btn-draft').addEventListener('click', async () => {
    if (!viewingMeetingId) return;
    draftReset();
    $('draft-status').textContent = 'Asking the family service for a draft…';
    try {
      const draft = await invoke('fn_draft_notes', { meetingId: viewingMeetingId });
      currentDraft = draft;
      renderDraft(draft);
      $('draft-status').textContent =
        'Review the draft below. Every line shows the exact words it came from. Nothing is saved yet.';
    } catch (e) {
      $('draft-status').textContent = String(e);
    }
  });

  $('btn-apply-draft').addEventListener('click', async () => {
    if (!currentDraft || !viewingMeetingId) return;
    try {
      await invoke('fn_apply_draft', {
        meetingId: viewingMeetingId,
        sectionMarkdown: draftMarkdown(currentDraft),
      });
      $('draft-status').textContent = 'Draft added to the saved notes.';
      $('draft-review').classList.add('hidden');
      $('btn-apply-draft').classList.add('hidden');
      const doc = await invoke('fn_get_notes', { meetingId: viewingMeetingId });
      renderNotes(doc, $('done-notes'));
    } catch (e) { $('draft-status').textContent = String(e); }
  });

  // Ids from the shell are "<slug>-YYYY-MM-DDHHMM" (UTC stamp); anything
  // else (older records) is shown unchanged.
  function displayTitle(id) {
    const m = id.match(/^(.*)-(\d{4}-\d{2}-\d{2})(\d{4})$/);
    if (!m || !m[1]) return id;
    return m[1].split('-').filter(Boolean)
      .map(w => w.charAt(0).toUpperCase() + w.slice(1)).join(' ') || id;
  }

  // "YYYYMMDDTHHMMSSZ" -> local Date for the dialog's date/time fields.
  function icsUtcToLocal(ics) {
    return new Date(Date.UTC(+ics.slice(0, 4), +ics.slice(4, 6) - 1, +ics.slice(6, 8),
      +ics.slice(9, 11), +ics.slice(11, 13)));
  }
  function pad2(n) { return String(n).padStart(2, '0'); }

  $('btn-calendar').addEventListener('click', async () => {
    if (!viewingMeetingId) return;
    $('calendar-result').textContent = '';
    try {
      try {
        const gst = await invoke('fn_gcal_status');
        gcalConnected = !!gst.connected;
        gcalEmail = gst.email || null;
      } catch (_) { gcalConnected = false; }
      setCalendarSaveMode(gcalConnected ? 'google' : 'ics');
      const pre = await invoke('fn_calendar_prefill', { meetingId: viewingMeetingId });
      $('cal-title').value = pre.title || '';
      $('cal-date').value = '';
      $('cal-time').value = '';
      $('cal-duration').value = pre.duration_minutes && pre.duration_minutes > 0 ? pre.duration_minutes : '';
      if (pre.recorded_start_utc) {
        const d = icsUtcToLocal(pre.recorded_start_utc);
        $('cal-date').value = d.getFullYear() + '-' + pad2(d.getMonth() + 1) + '-' + pad2(d.getDate());
        $('cal-time').value = pad2(d.getHours()) + ':' + pad2(d.getMinutes());
        $('calendar-note').textContent =
          'Date, time and length come from what the app recorded when this meeting happened (shown in your time zone). Change anything - for example to book a follow-up instead.';
      } else {
        $('calendar-note').textContent =
          "This meeting's start time isn't recorded (it was saved by an older version). Choose the date, time and length yourself.";
      }
      $('calendar-box').classList.remove('hidden');
    } catch (e) { $('calendar-result').textContent = String(e); }
  });

  $('btn-calendar-cancel').addEventListener('click', () => {
    $('calendar-box').classList.add('hidden');
  });

  $('btn-calendar-create').addEventListener('click', async () => {
    if (!viewingMeetingId) return;
    const date = $('cal-date').value, time = $('cal-time').value;
    const duration = parseInt($('cal-duration').value, 10);
    if (!date || !time || !(duration >= 1)) {
      $('calendar-result').textContent = 'Choose a date, a start time and a length first.';
      return;
    }
    const [y, mo, d] = date.split('-').map(Number);
    const [h, mi] = time.split(':').map(Number);
    const local = new Date(y, mo - 1, d, h, mi);
    const u = local.toISOString(); // local wall time -> UTC stamp
    const startUtc = u.slice(0, 4) + u.slice(5, 7) + u.slice(8, 10) + 'T' +
      u.slice(11, 13) + u.slice(14, 16) + '00Z';
    try {
      if (calendarSaveMode === 'google') {
        $('btn-calendar-create').disabled = true;
        try {
          const res = await invoke('fn_gcal_add_event', {
            title: $('cal-title').value,
            startUtc,
            durationMinutes: duration,
          });
          $('calendar-result').textContent = res.already_saved
            ? 'Already in your Field Notes Google Calendar - not added twice.'
            : res.event_link
              ? 'Saved to your Field Notes Google Calendar. You can open the event there: ' + res.event_link
              : 'Saved to your Field Notes Google Calendar.';
        } finally {
          $('btn-calendar-create').disabled = false;
        }
      } else {
        const outcome = await invoke('fn_create_calendar_event', {
          meetingId: viewingMeetingId,
          title: $('cal-title').value,
          startUtc,
          durationMinutes: duration,
        });
        $('calendar-result').textContent = outcome.launched
          ? 'Created ' + outcome.path + ' and passed it to your calendar app. If the event window appeared, check the details and save it there - nothing is added until you do.'
          : 'Saved the calendar file at ' + outcome.path + ', but no calendar app accepted it (Windows may not have one set for .ics files). Open the file yourself to add the event.';
      }
    } catch (e) { $('calendar-result').textContent = String(e); }
  });

  $('btn-export').addEventListener('click', async () => {
    if (!viewingMeetingId) return;
    try {
      const path = await invoke('fn_export_notes', { meetingId: viewingMeetingId });
      $('export-result').textContent = 'Saved: ' + path;
    } catch (e) { $('export-result').textContent = String(e); }
  });

  async function loadPastMeetings() {
    let meetings = [];
    try { meetings = await invoke('fn_list_meetings'); } catch (_) {}
    show('past-section');
    const list = $('past-list');
    list.innerHTML = '';
    if (!meetings.length) {
      const empty = document.createElement('div');
      empty.className = 'app-option-empty';
      empty.textContent = 'No meetings on this laptop yet. Finished meetings appear here.';
      list.appendChild(empty);
      return;
    }
    for (const m of meetings.slice(0, 20)) {
      const row = document.createElement('div');
      row.className = 'past-row';
      row.setAttribute('role', 'button');
      row.tabIndex = 0;
      const name = document.createElement('span');
      name.textContent = displayTitle(m.id);
      const date = document.createElement('span');
      date.className = 'past-date';
      date.textContent = m.modified_ms
        ? new Date(m.modified_ms).toLocaleDateString(undefined, { weekday: 'short', day: 'numeric', month: 'short' }) +
          ', ' + new Date(m.modified_ms).toLocaleTimeString(undefined, { hour: 'numeric', minute: '2-digit' })
        : '';
      row.appendChild(name); row.appendChild(date);
      const openNotes = async () => {
        viewingFromPast = true;
        switchScreen('done');
        viewingMeetingId = m.id;
        $('calendar-box').classList.add('hidden');
        $('calendar-result').textContent = '';
        $('done-title').textContent = 'Meeting notes';
        $('done-summary').textContent = '';
        $('export-result').textContent = '';
        try { renderNotes(await invoke('fn_get_notes', { meetingId: m.id }), $('done-notes')); }
        catch (_) { $('done-notes').textContent = 'Could not load these notes.'; }
      };
      row.addEventListener('click', openNotes);
      row.addEventListener('keydown', (ev) => {
        if (ev.key === 'Enter' || ev.key === ' ') { ev.preventDefault(); openNotes(); }
      });
      list.appendChild(row);
    }
  }

  $('btn-new-meeting').addEventListener('click', () => {
    // Every meeting starts clean: toggles OFF, no remembered consent.
    viewingFromPast = false;
    state.meetingId = null;
    state.audioOn = false; state.micOn = false;
    state.windowOn = false; state.windowTitle = null;
    setToggle($('toggle-audio'), false);
    setToggle($('toggle-mic'), false);
    setToggle($('toggle-window'), false);
    hide('app-picker');
    switchScreen('setup');
  });

  /* ---------------- shell events ---------------- */

  listen('fn-link', (ev) => {
    const { stage, status, reason } = ev.payload || {};
    if (stage === 'browser-opened') {
      $('link-waiting-text').textContent = 'Finish sign-in in your browser…';
    } else if (stage === 'signed-in') {
      $('link-waiting-text').textContent = 'Sign-in received. Asking the service…';
    } else if (stage === 'done') {
      if (status === 'approved') enterSetup();
      else refreshLinkStatus();
    } else if (stage === 'error') {
      $('link-error-text').textContent = reason || 'Linking failed.';
      linkShow('error');
    }
  });

  listen('fn-window-picked', (ev) => {
    state.windowOn = true;
    state.windowTitle = (ev.payload && ev.payload.title) || 'selected window';
    setToggle($('toggle-window'), true);
    $('window-desc').textContent = 'Timestamping slide changes from: ' + state.windowTitle;
    if (state.capturing) renderScope(null);
  });

  listen('fn-slide-change', () => {
    state.slides += 1;
    $('stat-slides').textContent = String(state.slides);
  });

  listen('fn-window-capture-ended', (ev) => {
    state.windowOn = false;
    state.windowTitle = null;
    setToggle($('toggle-window'), false);
    if (state.ocrOn) { state.ocrOn = false; setToggle($('toggle-ocr'), false); }
    $('window-desc').textContent = 'Pick a window (Windows shows its own picker and a capture border). ' +
      'Only the times slides changed are noted - no picture is kept.';
    if (state.capturing) renderScope(null);
  });

  listen('fn-capture-error', (ev) => {
    if (state.capturing) $('live-notice').textContent = String(ev.payload);
  });

  listen('fn-capture-ended', (ev) => {
    const gaps = ev.payload && ev.payload.coverage_gaps;
    if (state.capturing && gaps > 0) {
      $('live-notice').textContent = 'Capture ended with ' + gaps + ' coverage gap' +
        (gaps > 1 ? 's' : '') + '.';
    }
  });

  listen('fn-chunk', (ev) => {
    const p = ev.payload || {};
    if (p.outcome === 'DailyLimit') {
      $('live-notice').textContent =
        'The free daily allowance is spent and capture has paused. Stop to finish the notes.';
    }
  });

  /* ---------------- boot ---------------- */
  switchScreen('link');
  refreshLinkStatus();
})();
