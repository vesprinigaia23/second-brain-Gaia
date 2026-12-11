(() => {
  'use strict';

  const state = {
    vault: null,
    activeView: 'dashboard', // 'dashboard' | 'note' | 'graph'
    activeNote: null,
    editorMode: 'split', // 'edit' | 'split' | 'preview'
    dirty: false,
    saveTimer: null,
    openFolders: new Set(['00_Inbox', '01_Projects', '02_Areas', '03_Resources', '05_Daily']),
    activeTagFilter: null,
    searchQuery: '',
    captureMode: 'inbox_note',
    graphMode: 'global', // 'global' | 'local'
    graphIncludeGhosts: true,
    autocomplete: {
      active: false,
      startPos: -1,
      items: [],
      selectedIndex: 0
    }
  };

  const $ = (sel) => document.querySelector(sel);
  const $$ = (sel) => Array.from(document.querySelectorAll(sel));

  // ---------- Utilities ----------
  function escapeHtml(str) {
    return String(str ?? '')
      .replace(/&/g, '&amp;')
      .replace(/</g, '&lt;')
      .replace(/>/g, '&gt;')
      .replace(/"/g, '&quot;')
      .replace(/'/g, '&#39;');
  }

  function showToast(msg) {
    const container = $('#toast-container');
    const el = document.createElement('div');
    el.className = 'toast';
    el.textContent = msg;
    container.appendChild(el);
    setTimeout(() => {
      el.remove();
    }, 3000);
  }

  async function api(url, options = {}) {
    const res = await fetch(url, {
      headers: { 'Content-Type': 'application/json', ...(options.headers || {}) },
      ...options
    });
    const data = await res.json().catch(() => ({}));
    if (!res.ok) {
      throw new Error(data.error || `Errore HTTP ${res.status}`);
    }
    return data;
  }

  // ---------- Theme ----------
  function initTheme() {
    const saved = localStorage.getItem('sb_theme') || 'dark';
    document.documentElement.setAttribute('data-theme', saved);
    $('#theme-toggle').addEventListener('click', () => {
      const current = document.documentElement.getAttribute('data-theme');
      const next = current === 'dark' ? 'light' : 'dark';
      document.documentElement.setAttribute('data-theme', next);
      localStorage.setItem('sb_theme', next);
      if (state.activeView === 'graph') graphController.render();
    });
  }

  // ---------- Vault Loading & Sidebar ----------
  async function refreshVault() {
    state.vault = await api('/api/vault');
    $('#vault-path-label').textContent = state.vault.vault_path;
    $('#vault-path-label').title = state.vault.vault_path;
    renderSidebar();
    populateFolderSelects();
    if (state.activeView === 'dashboard') {
      renderDashboard();
    }
  }

  function populateFolderSelects() {
    if (!state.vault) return;
    const folders = state.vault.folders;

    const noteSelect = $('#note-folder-select');
    const newSelect = $('#new-note-folder');
    const tplSelect = $('#new-note-template');

    const folderOptions = folders
      .map((f) => `<option value="${escapeHtml(f.id)}">${escapeHtml(f.id)} — ${escapeHtml(f.label)}</option>`)
      .join('');
    const compactFolderOptions = folders
      .map((f) => `<option value="${escapeHtml(f.id)}">${escapeHtml(f.id)}</option>`)
      .join('');

    noteSelect.innerHTML = compactFolderOptions;
    if (state.activeNote) {
      noteSelect.value = state.activeNote.folder;
    }
    newSelect.innerHTML = folderOptions;

    tplSelect.innerHTML = '<option value="">Nota standard vuota</option>' +
      state.vault.templates
        .map((t) => `<option value="${escapeHtml(t.name)}">${escapeHtml(t.name)}</option>`)
        .join('');

    const courses = state.vault.courses || [];
    const courseDatalist = $('#course-suggestions');
    if (courseDatalist) {
      courseDatalist.innerHTML = courses.map((c) => `<option value="${escapeHtml(c)}"></option>`).join('');
    }
    const subDatalist = $('#subfolder-suggestions');
    if (subDatalist) {
      subDatalist.innerHTML = [
        '<option value="Università"></option>',
        ...courses.map((c) => `<option value="Università/${escapeHtml(c)}"></option>`)
      ].join('');
    }
  }

  function renderNoteRow(n) {
    const isActive = state.activeNote && state.activeNote.path === n.path && state.activeView === 'note';
    const linkTotal = n.outgoing_count + n.backlinks_count;
    return `
      <div class="note-item ${isActive ? 'active' : ''}" data-open-note="${escapeHtml(n.path)}" title="${escapeHtml(n.title)}">
        <span class="note-item-title">${escapeHtml(n.title)}</span>
        ${linkTotal > 0 ? `<span class="note-item-meta">${linkTotal}</span>` : ''}
      </div>
    `;
  }

  function renderSidebar() {
    if (!state.vault) return;

    const treeEl = $('#folder-tree');
    const notesByFolder = {};
    state.vault.folders.forEach((f) => { notesByFolder[f.id] = []; });
    state.vault.notes.forEach((n) => {
      if (!notesByFolder[n.folder]) notesByFolder[n.folder] = [];
      notesByFolder[n.folder].push(n);
    });

    treeEl.innerHTML = state.vault.folders.map((folder) => {
      const isOpen = state.openFolders.has(folder.id);
      const notes = notesByFolder[folder.id] || [];

      const topNotes = notes.filter((n) => !n.subpath);
      const subGroups = new Map();
      notes.filter((n) => n.subpath).forEach((n) => {
        if (!subGroups.has(n.subpath)) subGroups.set(n.subpath, []);
        subGroups.get(n.subpath).push(n);
      });

      const topHtml = topNotes.map(renderNoteRow).join('');
      const subHtml = Array.from(subGroups.entries())
        .sort((a, b) => a[0].localeCompare(b[0]))
        .map(([sub, items]) => `
          <div class="subfolder-group">
            <div class="subfolder-label">📁 ${escapeHtml(sub)}</div>
            <div class="subfolder-notes">${items.map(renderNoteRow).join('')}</div>
          </div>
        `).join('');
      const notesHtml = topHtml + subHtml;

      return `
        <div class="folder-group ${isOpen ? 'open' : ''}" data-folder="${escapeHtml(folder.id)}">
          <div class="folder-row" data-toggle-folder="${escapeHtml(folder.id)}">
            <div class="folder-row-left">
              <span class="folder-caret">▶</span>
              <span class="folder-dot" style="background:${escapeHtml(folder.color)}"></span>
              <span class="folder-name" title="${escapeHtml(folder.description)}">${escapeHtml(folder.label)}</span>
            </div>
            <div class="folder-row-actions">
              <button class="folder-add-btn" data-new-in-folder="${escapeHtml(folder.id)}" title="Nuova nota in ${escapeHtml(folder.label)}">+</button>
              <span class="folder-count">${folder.count}</span>
            </div>
          </div>
          <div class="folder-notes">
            ${notesHtml || '<div class="ins-empty-msg">Nessuna nota</div>'}
          </div>
        </div>
      `;
    }).join('');

    // Render tags
    const tagCloud = $('#tag-cloud');
    tagCloud.innerHTML = state.vault.tags.map((t) => {
      const active = state.activeTagFilter === t.name ? 'active' : '';
      return `<button class="tag-pill ${active}" data-filter-tag="${escapeHtml(t.name)}">#${escapeHtml(t.name)} <span>${t.count}</span></button>`;
    }).join('') || '<span class="ins-empty-msg">Nessun tag</span>';
  }

  // ---------- Search & Tag Filters ----------
  async function runSearch() {
    const q = state.searchQuery.trim();
    const tag = state.activeTagFilter;
    const panel = $('#search-results-panel');
    const filtersEl = $('#active-filters');

    if (tag) {
      filtersEl.classList.remove('hidden');
      filtersEl.innerHTML = `<span class="filter-chip" id="chip-clear-tag">#${escapeHtml(tag)} ✕</span>`;
      $('#chip-clear-tag').addEventListener('click', () => {
        state.activeTagFilter = null;
        runSearch();
        renderSidebar();
      });
    } else {
      filtersEl.classList.add('hidden');
      filtersEl.innerHTML = '';
    }

    if (!q && !tag) {
      panel.classList.add('hidden');
      return;
    }

    const params = new URLSearchParams();
    if (q) params.set('q', q);
    if (tag) params.set('tag', tag);

    const data = await api(`/api/search?${params.toString()}`);
    panel.classList.remove('hidden');
    const list = $('#search-results-list');
    if (data.results.length === 0) {
      list.innerHTML = '<div class="ins-empty-msg">Nessuna nota trovata</div>';
      return;
    }

    list.innerHTML = data.results.map((r) => `
      <div class="ins-card" data-open-note="${escapeHtml(r.path)}">
        <div class="ins-card-title">
          <span>${escapeHtml(r.title)}</span>
          <small style="color:var(--text-muted)">${escapeHtml(r.folder)}</small>
        </div>
        ${r.match_snippet ? `<div class="ins-card-snippet">${escapeHtml(r.match_snippet)}</div>` : ''}
      </div>
    `).join('');
  }

  // ---------- View Switching ----------
  function switchView(view) {
    state.activeView = view;
    $$('.workspace-view').forEach((el) => el.classList.remove('active'));
    $(`#view-${view}`).classList.add('active');

    $('#btn-view-dashboard').classList.toggle('active', view === 'dashboard');
    $('#btn-view-graph').classList.toggle('active', view === 'graph');

    const noteToolbar = $('#note-toolbar');
    const topContext = $('#topbar-context');

    if (view === 'note' && state.activeNote) {
      noteToolbar.classList.remove('hidden');
      topContext.classList.add('hidden');
    } else {
      noteToolbar.classList.add('hidden');
      topContext.classList.remove('hidden');
      const label = view === 'graph' ? '🕸️ Grafo della Conoscenza' : '🏠 Dashboard & Panoramica';
      topContext.innerHTML = `<span class="context-badge">${label}</span>`;
    }

    renderSidebar();
    if (view === 'dashboard') renderDashboard();
    if (view === 'graph') graphController.load();
  }

  // ---------- Dashboard ----------
  function renderDashboard() {
    if (!state.vault) return;
    const s = state.vault.stats;

    $('#dash-stats').innerHTML = `
      <div class="stat-card"><div class="stat-label">Note nel Vault</div><div class="stat-value">${s.total_notes}</div></div>
      <div class="stat-card"><div class="stat-label">Inbox da smistare</div><div class="stat-value">${s.inbox_count}</div></div>
      <div class="stat-card"><div class="stat-label">Collegamenti [[link]]</div><div class="stat-value">${s.total_links}</div></div>
      <div class="stat-card"><div class="stat-label">Task aperti</div><div class="stat-value">${s.open_tasks}</div></div>
    `;

    // Inbox triage
    const inboxNotes = state.vault.notes.filter((n) => n.folder === '00_Inbox');
    $('#dash-inbox-badge').textContent = inboxNotes.length;
    $('#dash-inbox-list').innerHTML = inboxNotes.length
      ? inboxNotes.map((n) => `
          <div class="list-row">
            <div class="list-row-main" data-open-note="${escapeHtml(n.path)}">
              <span>📥</span>
              <span class="list-row-title">${escapeHtml(n.title)}</span>
            </div>
            <div class="triage-actions">
              <button class="mini-btn" data-move-note="${escapeHtml(n.path)}" data-dest="01_Projects" title="Sposta in Projects">Progetto</button>
              <button class="mini-btn" data-move-note="${escapeHtml(n.path)}" data-dest="02_Areas" title="Sposta in Areas">Area</button>
              <button class="mini-btn" data-move-note="${escapeHtml(n.path)}" data-dest="03_Resources" title="Sposta in Resources">Risorsa</button>
            </div>
          </div>
        `).join('')
      : '<div class="ins-empty-msg">Inbox vuota! Ottimo lavoro 🎉</div>';

    // Open tasks across vault
    const openTasks = state.vault.tasks.filter((t) => !t.done);
    $('#dash-tasks-badge').textContent = openTasks.length;
    $('#dash-tasks-list').innerHTML = openTasks.length
      ? openTasks.slice(0, 12).map((t) => `
          <div class="list-row">
            <label class="list-row-main" style="cursor:pointer;">
              <input type="checkbox" data-toggle-task-path="${escapeHtml(t.note_path)}" data-toggle-task-line="${t.line}" />
              <span class="list-row-title">${escapeHtml(t.text)}</span>
            </label>
            <span class="list-row-sub" style="cursor:pointer;" data-open-note="${escapeHtml(t.note_path)}">${escapeHtml(t.note_title)}</span>
          </div>
        `).join('')
      : '<div class="ins-empty-msg">Nessun task aperto nel vault.</div>';

    // Templates
    $('#dash-templates-list').innerHTML = state.vault.templates.map((tpl) => `
      <button class="template-card" data-use-template="${escapeHtml(tpl.name)}">
        <strong>🧩 ${escapeHtml(tpl.name)}</strong>
        <span>Crea nuova nota da modello</span>
      </button>
    `).join('');

    // Recent notes
    $('#dash-recent-list').innerHTML = state.vault.recent_notes.map((n) => `
      <div class="list-row" data-open-note="${escapeHtml(n.path)}" style="cursor:pointer;">
        <div class="list-row-main">
          <span class="list-row-title">${escapeHtml(n.title)}</span>
        </div>
        <span class="list-row-sub">${escapeHtml(n.folder)} · ${escapeHtml(n.updated)}</span>
      </div>
    `).join('');
  }

  // ---------- Note Opening, Editing & Saving ----------
  async function openNote(relPath) {
    if (state.dirty && state.activeNote) {
      await saveCurrentNote();
    }

    const data = await api(`/api/note?path=${encodeURIComponent(relPath)}`);
    state.activeNote = data.note;
    state.dirty = false;
    state.openFolders.add(state.activeNote.folder);

    $('#note-title-input').value = state.activeNote.title;
    populateFolderSelects();
    $('#note-folder-select').value = state.activeNote.folder;
    $('#note-editor').value = state.activeNote.content;
    setSaveStatus('Salvato', false);

    renderNotePreview();
    renderInspector();
    switchView('note');
  }

  function setSaveStatus(text, isDirty) {
    const el = $('#save-status');
    el.textContent = text;
    el.classList.toggle('dirty', isDirty);
  }

  function scheduleSave() {
    state.dirty = true;
    setSaveStatus('Modifiche non salvate...', true);
    clearTimeout(state.saveTimer);
    state.saveTimer = setTimeout(() => {
      saveCurrentNote().catch((err) => showToast(err.message));
    }, 650);
  }

  async function saveCurrentNote(customNewPath = null) {
    if (!state.activeNote) return;
    clearTimeout(state.saveTimer);

    const content = $('#note-editor').value;
    const payload = {
      path: state.activeNote.path,
      content
    };
    if (customNewPath) payload.new_path = customNewPath;

    setSaveStatus('Salvataggio...', true);
    const data = await api('/api/note', {
      method: 'PUT',
      body: JSON.stringify(payload)
    });
    state.activeNote = data.note;
    state.dirty = false;
    $('#note-title-input').value = state.activeNote.title;
    setSaveStatus('Salvato', false);
    renderNotePreview();
    renderInspector();
    await refreshVault();
  }

  async function moveNoteToFolder(relPath, destFolder) {
    const filename = relPath.split('/').pop();
    const newPath = `${destFolder}/${filename}`;
    if (newPath === relPath) return;

    if (state.activeNote && state.activeNote.path === relPath) {
      await saveCurrentNote(newPath);
    } else {
      const noteData = await api(`/api/note?path=${encodeURIComponent(relPath)}`);
      await api('/api/note', {
        method: 'PUT',
        body: JSON.stringify({
          path: relPath,
          content: noteData.note.content,
          new_path: newPath
        })
      });
      await refreshVault();
    }
    showToast(`Nota spostata in ${destFolder}`);
  }

  async function openDailyNote() {
    if (state.dirty && state.activeNote) await saveCurrentNote();
    const data = await api('/api/daily', { method: 'POST', body: '{}' });
    await refreshVault();
    await openNote(data.note.path);
  }

  async function toggleTask(path, lineIndex) {
    const data = await api('/api/note/toggle-task', {
      method: 'POST',
      body: JSON.stringify({ path, line_index: lineIndex })
    });
    if (state.activeNote && state.activeNote.path === path) {
      state.activeNote = data.note;
      $('#note-editor').value = state.activeNote.content;
      state.dirty = false;
      setSaveStatus('Salvato', false);
      renderNotePreview();
      renderInspector();
    }
    await refreshVault();
  }

  // ---------- Markdown Renderer ----------
  function renderNotePreview() {
    if (!state.activeNote) return;
    const raw = $('#note-editor').value;
    const { frontmatter, body, fmLineCount } = splitFrontmatterClient(raw);

    // Meta bar
    const metaBadges = [];
    if (frontmatter.type) metaBadges.push(`<span class="meta-badge">Tipo: ${escapeHtml(frontmatter.type)}</span>`);
    if (frontmatter.status) metaBadges.push(`<span class="meta-badge">Stato: ${escapeHtml(frontmatter.status)}</span>`);
    if (frontmatter.updated) metaBadges.push(`<span class="meta-badge">Aggiornata: ${escapeHtml(frontmatter.updated)}</span>`);
    const tags = extractClientTags(raw, frontmatter);
    tags.forEach((t) => {
      metaBadges.push(`<span class="inline-tag" data-filter-tag="${escapeHtml(t)}">#${escapeHtml(t)}</span>`);
    });
    $('#note-meta-bar').innerHTML = metaBadges.join('');

    $('#note-preview').innerHTML = renderMarkdownHtml(body, fmLineCount);
  }

  function splitFrontmatterClient(raw) {
    const lines = raw.split(/\r?\n/);
    if (lines[0]?.trim() !== '---') return { frontmatter: {}, body: raw, fmLineCount: 0 };

    let endIdx = -1;
    for (let i = 1; i < lines.length; i += 1) {
      if (lines[i].trim() === '---') {
        endIdx = i;
        break;
      }
    }
    if (endIdx === -1) return { frontmatter: {}, body: raw, fmLineCount: 0 };

    const fm = {};
    for (let i = 1; i < endIdx; i += 1) {
      const m = lines[i].match(/^([A-Za-z0-9_-]+)\s*:\s*(.*)$/);
      if (m) {
        let val = m[2].trim();
        if (val.startsWith('[') && val.endsWith(']')) {
          fm[m[1]] = val.slice(1, -1).split(',').map((s) => s.trim().replace(/^["']|["']$/g, '')).filter(Boolean);
        } else {
          fm[m[1]] = val.replace(/^["']|["']$/g, '');
        }
      }
    }
    return {
      frontmatter: fm,
      body: lines.slice(endIdx + 1).join('\n'),
      fmLineCount: endIdx + 1
    };
  }

  function extractClientTags(raw, frontmatter) {
    const set = new Set(Array.isArray(frontmatter.tags) ? frontmatter.tags : []);
    const stripped = raw.replace(/```[\s\S]*?```/g, '');
    const regex = /(?:^|[\s(])#([A-Za-z0-9_\-\u00C0-\u017F]+)/g;
    let m;
    while ((m = regex.exec(stripped)) !== null) {
      set.add(m[1]);
    }
    return Array.from(set);
  }

  function findNoteByTarget(target) {
    if (!state.vault) return null;
    const key = target.replace(/\.md$/i, '').trim().toLowerCase();
    return state.vault.notes.find((n) =>
      n.path.toLowerCase() === key ||
      n.path.replace(/\.md$/i, '').toLowerCase() === key ||
      n.filename.toLowerCase() === key ||
      n.title.toLowerCase() === key
    );
  }

  function renderInlineMarkdown(text) {
    // Protect inline code spans first
    const codeSlots = [];
    let safe = text.replace(/`([^`\n]+)`/g, (_, code) => {
      const idx = codeSlots.length;
      codeSlots.push(`<code>${escapeHtml(code)}</code>`);
      return `\u0000CODE${idx}\u0000`;
    });

    // Protect wiki-links before escaping
    const wikiSlots = [];
    safe = safe.replace(/\[\[([^\[\]\n]+)\]\]/g, (_, inner) => {
      const idx = wikiSlots.length;
      const parts = inner.split('|');
      const target = parts[0].trim();
      const label = (parts[1] || parts[0]).trim();
      const resolved = findNoteByTarget(target);
      const cls = resolved ? 'wiki-link' : 'wiki-link missing';
      const titleAttr = resolved ? `Apri ${resolved.title}` : `Crea nuova nota "${target}"`;
      wikiSlots.push(`<a class="${cls}" data-wikilink="${escapeHtml(target)}" title="${escapeHtml(titleAttr)}">${escapeHtml(label)}</a>`);
      return `\u0000WIKI${idx}\u0000`;
    });

    safe = escapeHtml(safe);

    // Markdown links [label](https://... or /api/asset?path=...)
    safe = safe.replace(/\[([^\]]+)\]\(((?:https?:\/\/|\/api\/asset\?)[^\s)]+)\)/g, (_, label, url) =>
      `<a href="${url}" target="_blank" rel="noopener noreferrer">${label}</a>`
    );

    // Bold, italic, strikethrough
    safe = safe.replace(/\*\*([^*\n]+)\*\*/g, '<strong>$1</strong>');
    safe = safe.replace(/\*([^*\n]+)\*/g, '<em>$1</em>');
    safe = safe.replace(/~~([^~\n]+)~~/g, '<del>$1</del>');

    // Inline #tags
    safe = safe.replace(/(^|[\s(])#([A-Za-z0-9_\-\u00C0-\u017F]+)/g, (_, pre, tag) =>
      `${pre}<span class="inline-tag" data-filter-tag="${tag}">#${tag}</span>`
    );

    safe = safe.replace(/\u0000WIKI(\d+)\u0000/g, (_, idx) => wikiSlots[Number(idx)]);
    safe = safe.replace(/\u0000CODE(\d+)\u0000/g, (_, idx) => codeSlots[Number(idx)]);
    return safe;
  }

  function renderMarkdownHtml(body, fmLineOffset) {
    const lines = body.split(/\r?\n/);
    const html = [];
    let i = 0;
    let listType = null;

    const closeList = () => {
      if (listType) {
        html.push(listType === 'ol' ? '</ol>' : '</ul>');
        listType = null;
      }
    };

    while (i < lines.length) {
      const line = lines[i];
      const absLine = fmLineOffset + i;

      // Fenced code block
      if (line.trim().startsWith('```')) {
        closeList();
        const codeLines = [];
        i += 1;
        while (i < lines.length && !lines[i].trim().startsWith('```')) {
          codeLines.push(escapeHtml(lines[i]));
          i += 1;
        }
        html.push(`<pre><code>${codeLines.join('\n')}</code></pre>`);
        i += 1;
        continue;
      }

      // Headings
      const hMatch = line.match(/^\s*(#{1,4})\s+(.+)$/);
      if (hMatch) {
        closeList();
        const level = hMatch[1].length;
        html.push(`<h${level} data-line="${absLine}">${renderInlineMarkdown(hMatch[2])}</h${level}>`);
        i += 1;
        continue;
      }

      // Horizontal rule
      if (/^\s*([-*_])\1{2,}\s*$/.test(line)) {
        closeList();
        html.push('<hr />');
        i += 1;
        continue;
      }

      // Blockquote
      if (line.trim().startsWith('>')) {
        closeList();
        const quoteLines = [];
        while (i < lines.length && lines[i].trim().startsWith('>')) {
          quoteLines.push(renderInlineMarkdown(lines[i].replace(/^\s*>\s?/, '')));
          i += 1;
        }
        html.push(`<blockquote>${quoteLines.join('<br />')}</blockquote>`);
        continue;
      }

      // Markdown table
      if (
        line.trim().startsWith('|') &&
        i + 1 < lines.length &&
        /^\s*\|?[\s:-]+\|[\s|:-]*$/.test(lines[i + 1])
      ) {
        closeList();
        const splitRow = (rowLine) =>
          rowLine.trim().replace(/^\|/, '').replace(/\|$/, '').split('|').map((c) => renderInlineMarkdown(c.trim()));
        const headers = splitRow(line);
        i += 2;
        const bodyRows = [];
        while (i < lines.length && lines[i].trim().startsWith('|')) {
          bodyRows.push(splitRow(lines[i]));
          i += 1;
        }
        const thead = `<thead><tr>${headers.map((h) => `<th>${h}</th>`).join('')}</tr></thead>`;
        const tbody = `<tbody>${bodyRows.map((r) => `<tr>${r.map((c) => `<td>${c}</td>`).join('')}</tr>`).join('')}</tbody>`;
        html.push(`<div class="table-wrap"><table>${thead}${tbody}</table></div>`);
        continue;
      }

      // Task checkbox item
      const taskMatch = line.match(/^\s*[-*]\s+\[([ xX])\]\s*(.*)$/);
      if (taskMatch) {
        if (listType !== 'ul') {
          closeList();
          html.push('<ul>');
          listType = 'ul';
        }
        const done = taskMatch[1].toLowerCase() === 'x';
        html.push(
          `<li class="task-item ${done ? 'done' : ''}">` +
          `<input type="checkbox" ${done ? 'checked' : ''} data-toggle-task-path="${escapeHtml(state.activeNote.path)}" data-toggle-task-line="${absLine}" />` +
          `<span>${renderInlineMarkdown(taskMatch[2])}</span></li>`
        );
        i += 1;
        continue;
      }

      // Unordered list
      const ulMatch = line.match(/^\s*[-*]\s+(.*)$/);
      if (ulMatch) {
        if (listType !== 'ul') {
          closeList();
          html.push('<ul>');
          listType = 'ul';
        }
        html.push(`<li>${renderInlineMarkdown(ulMatch[1])}</li>`);
        i += 1;
        continue;
      }

      // Ordered list
      const olMatch = line.match(/^\s*\d+\.\s+(.*)$/);
      if (olMatch) {
        if (listType !== 'ol') {
          closeList();
          html.push('<ol>');
          listType = 'ol';
        }
        html.push(`<li>${renderInlineMarkdown(olMatch[1])}</li>`);
        i += 1;
        continue;
      }

      closeList();

      if (line.trim() === '') {
        i += 1;
        continue;
      }

      // Paragraph
      const paraLines = [renderInlineMarkdown(line)];
      i += 1;
      while (
        i < lines.length &&
        lines[i].trim() !== '' &&
        !/^\s*(#{1,4}\s+|[-*]\s+|\d+\.\s+|>|```)/.test(lines[i])
      ) {
        paraLines.push(renderInlineMarkdown(lines[i]));
        i += 1;
      }
      html.push(`<p>${paraLines.join(' ')}</p>`);
    }

    closeList();
    return html.join('\n');
  }

  // ---------- Inspector Panel ----------
  function renderInspector() {
    if (!state.activeNote) {
      $('#inspector-empty').classList.remove('hidden');
      $('#inspector-content').classList.add('hidden');
      return;
    }

    $('#inspector-empty').classList.add('hidden');
    $('#inspector-content').classList.remove('hidden');

    const n = state.activeNote;
    $('#ins-backlinks-count').textContent = n.backlinks.length;
    $('#ins-backlinks').innerHTML = n.backlinks.length
      ? n.backlinks.map((b) => `
          <div class="ins-card" data-open-note="${escapeHtml(b.source_path)}">
            <div class="ins-card-title">
              <span>${escapeHtml(b.source_title)}</span>
              <small style="color:var(--text-muted)">${escapeHtml(b.source_folder)}</small>
            </div>
            <div class="ins-card-snippet">${escapeHtml(b.context)}</div>
          </div>
        `).join('')
      : '<div class="ins-empty-msg">Nessun backlink ancora.</div>';

    $('#ins-outgoing-count').textContent = n.outgoing_links.length;
    $('#ins-outgoing').innerHTML = n.outgoing_links.length
      ? n.outgoing_links.map((l) => `
          <div class="ins-card" data-wikilink="${escapeHtml(l.target)}">
            <div class="ins-card-title">
              <span>${escapeHtml(l.target_title)}</span>
              <small style="color:${l.exists ? 'var(--success)' : 'var(--warning)'}">
                ${l.exists ? 'Esiste' : '+ Crea'}
              </small>
            </div>
          </div>
        `).join('')
      : '<div class="ins-empty-msg">Usa [[Nome Nota]] per collegare altre note.</div>';

    $('#ins-tasks-count').textContent = n.tasks.length;
    $('#ins-tasks').innerHTML = n.tasks.length
      ? n.tasks.map((t) => `
          <label class="ins-card" style="display:flex;align-items:flex-start;gap:7px;">
            <input type="checkbox" ${t.done ? 'checked' : ''} data-toggle-task-path="${escapeHtml(n.path)}" data-toggle-task-line="${t.line}" />
            <span style="${t.done ? 'text-decoration:line-through;color:var(--text-muted)' : ''}">${escapeHtml(t.text)}</span>
          </label>
        `).join('')
      : '<div class="ins-empty-msg">Nessun task in questa nota.</div>';

    $('#ins-outline').innerHTML = n.headings.length
      ? n.headings.map((h) => `
          <div class="outline-item" style="padding-left:${(h.level - 1) * 12 + 6}px" data-scroll-line="${h.line}">
            ${escapeHtml(h.text)}
          </div>
        `).join('')
      : '<div class="ins-empty-msg">Nessun titolo</div>';
  }

  // ---------- Autocomplete [[Wiki-links]] ----------
  function updateAutocomplete() {
    const textarea = $('#note-editor');
    const pos = textarea.selectionStart;
    const before = textarea.value.slice(0, pos);
    const match = before.match(/\[\[([^\[\]\n]*)$/);
    const menu = $('#wikilink-autocomplete');

    if (!match || !state.vault) {
      state.autocomplete.active = false;
      menu.classList.add('hidden');
      return;
    }

    const query = match[1].toLowerCase();
    const candidates = state.vault.notes
      .filter((n) => n.folder !== '06_Templates')
      .filter((n) => !state.activeNote || n.path !== state.activeNote.path)
      .filter((n) => n.title.toLowerCase().includes(query) || n.filename.toLowerCase().includes(query))
      .slice(0, 8);

    if (candidates.length === 0) {
      state.autocomplete.active = false;
      menu.classList.add('hidden');
      return;
    }

    state.autocomplete = {
      active: true,
      startPos: pos - match[1].length,
      items: candidates,
      selectedIndex: 0
    };

    menu.innerHTML = candidates.map((n, idx) => `
      <div class="autocomplete-item ${idx === 0 ? 'selected' : ''}" data-ac-idx="${idx}">
        <span>${escapeHtml(n.title)}</span>
        <small>${escapeHtml(n.folder)}</small>
      </div>
    `).join('');
    menu.classList.remove('hidden');
  }

  function applyAutocomplete(index) {
    const item = state.autocomplete.items[index];
    if (!item) return;

    const textarea = $('#note-editor');
    const pos = textarea.selectionStart;
    const val = textarea.value;
    const before = val.slice(0, state.autocomplete.startPos);
    const after = val.slice(pos);
    const closing = after.startsWith(']]') ? '' : ']]';
    const insertText = item.filename + closing;

    textarea.value = before + insertText + after;
    const nextPos = before.length + insertText.length;
    textarea.setSelectionRange(nextPos, nextPos);
    textarea.focus();

    state.autocomplete.active = false;
    $('#wikilink-autocomplete').classList.add('hidden');
    renderNotePreview();
    scheduleSave();
  }

  // ---------- Interactive Force-Directed Knowledge Graph ----------
  const graphController = {
    nodes: [],
    edges: [],
    transform: { x: 0, y: 0, scale: 0.85 },
    draggingNode: null,
    panning: false,
    panStart: { x: 0, y: 0 },
    hoveredNode: null,
    animFrame: null,
    initialized: false,

    init() {
      if (this.initialized) return;
      this.initialized = true;
      const canvas = $('#graph-canvas');

      const toWorld = (clientX, clientY) => {
        const rect = canvas.getBoundingClientRect();
        const sx = clientX - rect.left;
        const sy = clientY - rect.top;
        return {
          x: (sx - rect.width / 2 - this.transform.x) / this.transform.scale,
          y: (sy - rect.height / 2 - this.transform.y) / this.transform.scale,
          sx,
          sy
        };
      };

      const findNodeAt = (wx, wy) => {
        for (let i = this.nodes.length - 1; i >= 0; i -= 1) {
          const n = this.nodes[i];
          const r = n.radius + 5;
          const dx = wx - n.x;
          const dy = wy - n.y;
          if (dx * dx + dy * dy <= r * r) return n;
        }
        return null;
      };

      canvas.addEventListener('mousedown', (e) => {
        const pt = toWorld(e.clientX, e.clientY);
        const hit = findNodeAt(pt.x, pt.y);
        if (hit) {
          this.draggingNode = hit;
          hit.dragged = true;
          this.dragMoved = false;
        } else {
          this.panning = true;
          this.panStart = { x: e.clientX - this.transform.x, y: e.clientY - this.transform.y };
        }
      });

      window.addEventListener('mousemove', (e) => {
        if (state.activeView !== 'graph') return;
        const pt = toWorld(e.clientX, e.clientY);

        if (this.draggingNode) {
          this.draggingNode.x = pt.x;
          this.draggingNode.y = pt.y;
          this.draggingNode.vx = 0;
          this.draggingNode.vy = 0;
          this.dragMoved = true;
          return;
        }

        if (this.panning) {
          this.transform.x = e.clientX - this.panStart.x;
          this.transform.y = e.clientY - this.panStart.y;
          return;
        }

        const hit = findNodeAt(pt.x, pt.y);
        this.hoveredNode = hit;
        canvas.style.cursor = hit ? 'pointer' : 'grab';
        const tip = $('#graph-tooltip');
        if (hit) {
          tip.classList.remove('hidden');
          tip.style.left = `${pt.sx + 14}px`;
          tip.style.top = `${pt.sy + 14}px`;
          tip.innerHTML = `<strong>${escapeHtml(hit.label)}</strong><br><small>${escapeHtml(hit.folder_label)} · ${hit.degree} collegamenti</small>`;
        } else {
          tip.classList.add('hidden');
        }
      });

      window.addEventListener('mouseup', () => {
        if (this.draggingNode) {
          const clicked = !this.dragMoved ? this.draggingNode : null;
          this.draggingNode.dragged = false;
          this.draggingNode = null;
          if (clicked) {
            if (clicked.exists) {
              openNote(clicked.id);
            } else {
              createNoteFromMissingLink(clicked.label);
            }
          }
        }
        this.panning = false;
      });

      canvas.addEventListener('wheel', (e) => {
        e.preventDefault();
        const factor = e.deltaY < 0 ? 1.12 : 0.89;
        this.transform.scale = Math.max(0.25, Math.min(3.5, this.transform.scale * factor));
      }, { passive: false });
    },

    async load() {
      this.init();
      const params = new URLSearchParams();
      params.set('ghosts', state.graphIncludeGhosts ? 'true' : 'false');
      if (state.graphMode === 'local' && state.activeNote) {
        params.set('center', state.activeNote.path);
      }

      const data = await api(`/api/graph?${params.toString()}`);
      const prevMap = new Map(this.nodes.map((n) => [n.id, n]));

      this.nodes = data.nodes.map((n, idx) => {
        const prev = prevMap.get(n.id);
        const angle = (idx / Math.max(1, data.nodes.length)) * Math.PI * 2;
        const dist = 90 + (idx % 3) * 45;
        return {
          ...n,
          x: prev ? prev.x : Math.cos(angle) * dist,
          y: prev ? prev.y : Math.sin(angle) * dist,
          vx: 0,
          vy: 0,
          radius: Math.max(6, Math.min(18, 6 + n.degree * 1.8))
        };
      });

      const nodeMap = new Map(this.nodes.map((n) => [n.id, n]));
      this.edges = data.edges
        .map((e) => ({ source: nodeMap.get(e.source), target: nodeMap.get(e.target) }))
        .filter((e) => e.source && e.target);

      this.renderLegend();
      for (let i = 0; i < 65; i += 1) this.tickPhysics();
      this.resetView();
      this.startLoop();
    },

    renderLegend() {
      if (!state.vault) return;
      const items = state.vault.folders
        .filter((f) => f.id !== '06_Templates')
        .map((f) => `<span class="legend-item"><span class="folder-dot" style="background:${f.color}"></span>${escapeHtml(f.label)}</span>`);
      if (state.graphIncludeGhosts) {
        items.push('<span class="legend-item"><span class="folder-dot" style="background:#94a3b8"></span>Da creare</span>');
      }
      $('#graph-legend').innerHTML = items.join('');
    },

    resetView() {
      const canvas = $('#graph-canvas');
      const rect = canvas.getBoundingClientRect();
      if (this.nodes.length === 0 || rect.width === 0 || rect.height === 0) {
        this.transform = { x: 0, y: 0, scale: 0.85 };
        return;
      }

      let minX = Infinity;
      let maxX = -Infinity;
      let minY = Infinity;
      let maxY = -Infinity;
      for (const n of this.nodes) {
        const padX = Math.max(60, n.label.length * 3.5);
        minX = Math.min(minX, n.x - padX);
        maxX = Math.max(maxX, n.x + padX);
        minY = Math.min(minY, n.y - n.radius - 16);
        maxY = Math.max(maxY, n.y + n.radius + 26);
      }

      const spanW = Math.max(120, maxX - minX);
      const spanH = Math.max(120, maxY - minY);
      const availW = Math.max(200, rect.width - 48);
      const availH = Math.max(200, rect.height - 86);
      const scale = Math.max(0.35, Math.min(1.15, Math.min(availW / spanW, availH / spanH)));
      const cx = (minX + maxX) / 2;
      const cy = (minY + maxY) / 2;

      this.transform = {
        x: -cx * scale,
        y: -cy * scale - 16,
        scale
      };
    },

    startLoop() {
      cancelAnimationFrame(this.animFrame);
      const step = () => {
        if (state.activeView !== 'graph') return;
        this.tickPhysics();
        this.render();
        this.animFrame = requestAnimationFrame(step);
      };
      this.animFrame = requestAnimationFrame(step);
    },

    tickPhysics() {
      const nodes = this.nodes;
      const edges = this.edges;

      for (let i = 0; i < nodes.length; i += 1) {
        const a = nodes[i];
        // Gentle gravity to center
        a.vx -= a.x * 0.0055;
        a.vy -= a.y * 0.0055;

        for (let j = i + 1; j < nodes.length; j += 1) {
          const b = nodes[j];
          const dx = a.x - b.x;
          const dy = a.y - b.y;
          const distSq = dx * dx + dy * dy + 0.1;
          const repulse = 1050 / distSq;
          const fx = dx * repulse;
          const fy = dy * repulse;
          a.vx += fx;
          a.vy += fy;
          b.vx -= fx;
          b.vy -= fy;
        }
      }

      // Edge springs
      for (const e of edges) {
        const dx = e.target.x - e.source.x;
        const dy = e.target.y - e.source.y;
        const dist = Math.sqrt(dx * dx + dy * dy) || 1;
        const targetDist = 90;
        const force = (dist - targetDist) * 0.018;
        const fx = (dx / dist) * force;
        const fy = (dy / dist) * force;
        e.source.vx += fx;
        e.source.vy += fy;
        e.target.vx -= fx;
        e.target.vy -= fy;
      }

      for (const n of nodes) {
        if (n.dragged) continue;
        n.vx *= 0.84;
        n.vy *= 0.84;
        n.x += n.vx;
        n.y += n.vy;
      }
    },

    render() {
      const canvas = $('#graph-canvas');
      const rect = canvas.getBoundingClientRect();
      if (rect.width === 0 || rect.height === 0) return;

      const dpr = window.devicePixelRatio || 1;
      if (canvas.width !== Math.floor(rect.width * dpr) || canvas.height !== Math.floor(rect.height * dpr)) {
        canvas.width = Math.floor(rect.width * dpr);
        canvas.height = Math.floor(rect.height * dpr);
      }

      const ctx = canvas.getContext('2d');
      ctx.save();
      ctx.scale(dpr, dpr);
      ctx.clearRect(0, 0, rect.width, rect.height);

      ctx.translate(rect.width / 2 + this.transform.x, rect.height / 2 + this.transform.y);
      ctx.scale(this.transform.scale, this.transform.scale);

      const isDark = document.documentElement.getAttribute('data-theme') !== 'light';
      const labelColor = isDark ? '#d8def0' : '#1f2937';
      const edgeColor = isDark ? 'rgba(148, 163, 184, 0.28)' : 'rgba(71, 85, 105, 0.25)';
      const hovered = this.hoveredNode;

      const connectedToHover = new Set();
      if (hovered) {
        connectedToHover.add(hovered.id);
        this.edges.forEach((e) => {
          if (e.source.id === hovered.id) connectedToHover.add(e.target.id);
          if (e.target.id === hovered.id) connectedToHover.add(e.source.id);
        });
      }

      // Draw edges
      for (const e of this.edges) {
        const highlight = hovered && (e.source.id === hovered.id || e.target.id === hovered.id);
        ctx.beginPath();
        ctx.moveTo(e.source.x, e.source.y);
        ctx.lineTo(e.target.x, e.target.y);
        ctx.strokeStyle = highlight ? '#7c83ff' : edgeColor;
        ctx.lineWidth = highlight ? 2 : 1;
        ctx.globalAlpha = hovered && !highlight ? 0.2 : 1;
        ctx.stroke();
      }

      // Draw nodes
      for (const n of this.nodes) {
        const dimmed = hovered && !connectedToHover.has(n.id);
        const isCurrentNote = state.activeNote && state.activeNote.path === n.id;

        ctx.globalAlpha = dimmed ? 0.22 : 1;
        ctx.beginPath();
        ctx.arc(n.x, n.y, n.radius, 0, Math.PI * 2);
        ctx.fillStyle = n.color;
        ctx.fill();

        if (!n.exists) {
          ctx.setLineDash([3, 3]);
          ctx.strokeStyle = labelColor;
          ctx.lineWidth = 1.2;
          ctx.stroke();
          ctx.setLineDash([]);
        } else if (isCurrentNote || (hovered && hovered.id === n.id)) {
          ctx.strokeStyle = '#ffffff';
          ctx.lineWidth = 2.4;
          ctx.stroke();
        }

        // Node label
        ctx.font = `${isCurrentNote ? '600 ' : ''}11.5px -apple-system, BlinkMacSystemFont, sans-serif`;
        ctx.fillStyle = labelColor;
        ctx.textAlign = 'center';
        ctx.fillText(n.label, n.x, n.y + n.radius + 13);
      }

      ctx.restore();
    }
  };

  // ---------- Modals & Creations ----------
  function openModal(id) {
    $(`#${id}`).classList.remove('hidden');
  }

  function closeModal(id) {
    $(`#${id}`).classList.add('hidden');
  }

  function openQuickCaptureModal() {
    $('#capture-title').value = '';
    $('#capture-text').value = '';
    $('#capture-tags').value = '';
    $('#capture-as-task').checked = false;
    openModal('modal-capture');
    setTimeout(() => $('#capture-text').focus(), 40);
  }

  function openNewNoteModal(defaultFolder = '03_Resources', defaultTemplate = '', defaultSubfolder = '') {
    $('#new-note-title').value = '';
    populateFolderSelects();
    $('#new-note-folder').value = defaultFolder;
    $('#new-note-subfolder').value = defaultSubfolder;
    $('#new-note-template').value = defaultTemplate;
    openModal('modal-new-note');
    setTimeout(() => $('#new-note-title').focus(), 40);
  }

  let selectedImportFiles = [];

  function openCourseModal() {
    $('#course-name-input').value = '';
    openModal('modal-course');
    setTimeout(() => $('#course-name-input').focus(), 40);
  }

  function openImportModal() {
    populateFolderSelects();
    selectedImportFiles = [];
    $('#import-file-input').value = '';
    $('#import-files-summary').textContent = 'Nessun file selezionato';
    $('#import-create-lecture-note').checked = true;
    const activeCourse = state.activeNote && state.activeNote.path.startsWith('02_Areas/Università/')
      ? state.activeNote.path.split('/')[2] || ''
      : '';
    $('#import-course-input').value = activeCourse && !activeCourse.endsWith('.md') ? activeCourse : '';
    openModal('modal-import');
    setTimeout(() => $('#import-course-input').focus(), 40);
  }

  function setImportFiles(fileList) {
    selectedImportFiles = Array.from(fileList || []);
    const summary = $('#import-files-summary');
    if (selectedImportFiles.length === 0) {
      summary.textContent = 'Nessun file selezionato';
    } else if (selectedImportFiles.length === 1) {
      summary.textContent = `1 file pronto: ${selectedImportFiles[0].name}`;
    } else {
      summary.textContent = `${selectedImportFiles.length} file pronti: ${selectedImportFiles.map((f) => f.name).slice(0, 3).join(', ')}${selectedImportFiles.length > 3 ? '...' : ''}`;
    }
  }

  function fileToBase64(file) {
    return new Promise((resolve, reject) => {
      const reader = new FileReader();
      reader.onload = () => {
        const result = String(reader.result || '');
        const idx = result.indexOf(',');
        resolve(idx >= 0 ? result.slice(idx + 1) : result);
      };
      reader.onerror = () => reject(new Error(`Impossibile leggere ${file.name}`));
      reader.readAsDataURL(file);
    });
  }

  async function createNoteFromMissingLink(targetName) {
    const data = await api('/api/note', {
      method: 'POST',
      body: JSON.stringify({
        folder: '03_Resources',
        title: targetName,
        template: 'Nota Permanente (Zettelkasten)'
      })
    });
    showToast(`Creata nuova nota: ${data.note.title}`);
    await refreshVault();
    await openNote(data.note.path);
  }

  // ---------- Formatting Helpers ----------
  function applyMarkdownToolbar(type) {
    const textarea = $('#note-editor');
    const start = textarea.selectionStart;
    const end = textarea.selectionEnd;
    const val = textarea.value;
    const selected = val.slice(start, end);

    let replacement = selected;
    let cursorOffset = 0;

    switch (type) {
      case 'h2':
        replacement = `## ${selected || 'Nuova sezione'}`;
        break;
      case 'bold':
        replacement = `**${selected || 'testo'}**`;
        break;
      case 'italic':
        replacement = `*${selected || 'testo'}*`;
        break;
      case 'task':
        replacement = `- [ ] ${selected || 'Nuova attività'}`;
        break;
      case 'wikilink':
        replacement = `[[${selected || ''}]]`;
        if (!selected) cursorOffset = -2;
        break;
      case 'quote':
        replacement = `> ${selected || 'Citazione o callout'}`;
        break;
      case 'code':
        replacement = `\`\`\`\n${selected || 'codice'}\n\`\`\``;
        break;
    }

    textarea.value = val.slice(0, start) + replacement + val.slice(end);
    const nextPos = start + replacement.length + cursorOffset;
    textarea.setSelectionRange(nextPos, nextPos);
    textarea.focus();
    renderNotePreview();
    scheduleSave();
    if (type === 'wikilink') updateAutocomplete();
  }

  // ---------- Event Wiring ----------
  function bindEvents() {
    $('#brand-home').addEventListener('click', () => switchView('dashboard'));
    $('#btn-view-dashboard').addEventListener('click', () => switchView('dashboard'));
    $('#btn-view-graph').addEventListener('click', () => switchView('graph'));
    $('#btn-daily-note').addEventListener('click', openDailyNote);
    $('#dash-btn-daily').addEventListener('click', openDailyNote);
    $('#btn-quick-capture').addEventListener('click', openQuickCaptureModal);
    $('#dash-btn-capture').addEventListener('click', openQuickCaptureModal);
    $('#btn-new-note-modal').addEventListener('click', () => openNewNoteModal());
    $('#dash-btn-new').addEventListener('click', () => openNewNoteModal());
    $('#btn-import-modal').addEventListener('click', openImportModal);
    $('#dash-btn-import').addEventListener('click', openImportModal);
    $('#btn-new-course-modal').addEventListener('click', openCourseModal);
    $('#dash-btn-course').addEventListener('click', openCourseModal);

    $('#btn-toggle-sidebar').addEventListener('click', () => {
      $('#app').classList.toggle('sidebar-collapsed');
    });
    $('#btn-toggle-inspector').addEventListener('click', () => {
      $('#app').classList.toggle('inspector-collapsed');
    });

    // Search input
    let searchDebounce = null;
    $('#search-input').addEventListener('input', (e) => {
      state.searchQuery = e.target.value;
      clearTimeout(searchDebounce);
      searchDebounce = setTimeout(runSearch, 150);
    });
    $('#btn-clear-search').addEventListener('click', () => {
      state.searchQuery = '';
      state.activeTagFilter = null;
      $('#search-input').value = '';
      runSearch();
      renderSidebar();
    });

    // Delegated clicks across app
    document.body.addEventListener('click', async (e) => {
      const openBtn = e.target.closest('[data-open-note]');
      if (openBtn) {
        await openNote(openBtn.dataset.openNote);
        return;
      }

      const toggleFolderBtn = e.target.closest('[data-toggle-folder]');
      if (toggleFolderBtn && !e.target.closest('[data-new-in-folder]')) {
        const fid = toggleFolderBtn.dataset.toggleFolder;
        if (state.openFolders.has(fid)) state.openFolders.delete(fid);
        else state.openFolders.add(fid);
        renderSidebar();
        return;
      }

      const newInFolderBtn = e.target.closest('[data-new-in-folder]');
      if (newInFolderBtn) {
        openNewNoteModal(newInFolderBtn.dataset.newInFolder);
        return;
      }

      const tagBtn = e.target.closest('[data-filter-tag]');
      if (tagBtn) {
        const tag = tagBtn.dataset.filterTag;
        state.activeTagFilter = state.activeTagFilter === tag ? null : tag;
        renderSidebar();
        await runSearch();
        return;
      }

      const wikiBtn = e.target.closest('[data-wikilink]');
      if (wikiBtn) {
        e.preventDefault();
        const target = wikiBtn.dataset.wikilink;
        const resolved = findNoteByTarget(target);
        if (resolved) {
          await openNote(resolved.path);
        } else {
          await createNoteFromMissingLink(target);
        }
        return;
      }

      const moveBtn = e.target.closest('[data-move-note]');
      if (moveBtn) {
        await moveNoteToFolder(moveBtn.dataset.moveNote, moveBtn.dataset.dest);
        return;
      }

      const tplBtn = e.target.closest('[data-use-template]');
      if (tplBtn) {
        const tplName = tplBtn.dataset.useTemplate;
        const isUni = tplName.includes('Corso') || tplName.includes('Lezione') || tplName.includes('Esame');
        const defaultFolder = tplName.includes('Progetto') ? '01_Projects' :
          tplName.includes('Daily') ? '05_Daily' :
          tplName.includes('Cattura') ? '00_Inbox' :
          isUni ? '02_Areas' : '03_Resources';
        const defaultSub = isUni ? 'Università' : '';
        openNewNoteModal(defaultFolder, tplName, defaultSub);
        return;
      }

      const acItem = e.target.closest('[data-ac-idx]');
      if (acItem) {
        applyAutocomplete(Number(acItem.dataset.acIdx));
        return;
      }

      const outlineItem = e.target.closest('[data-scroll-line]');
      if (outlineItem) {
        const line = outlineItem.dataset.scrollLine;
        const headingEl = $(`#note-preview [data-line="${line}"]`);
        if (headingEl) headingEl.scrollIntoView({ behavior: 'smooth', block: 'start' });
        return;
      }

      const closeModalBtn = e.target.closest('[data-close]');
      if (closeModalBtn) {
        closeModal(closeModalBtn.dataset.close);
      }
    });

    // Checkbox task toggles
    document.body.addEventListener('change', async (e) => {
      const cb = e.target.closest('[data-toggle-task-path]');
      if (!cb) return;
      await toggleTask(cb.dataset.toggleTaskPath, Number(cb.dataset.toggleTaskLine));
    });

    // Editor view mode buttons
    $$('.topbar-note-controls .seg-btn').forEach((btn) => {
      btn.addEventListener('click', () => {
        state.editorMode = btn.dataset.mode;
        $$('.topbar-note-controls .seg-btn').forEach((b) => b.classList.toggle('active', b === btn));
        const split = $('#editor-split-container');
        split.className = `editor-split mode-${state.editorMode}`;
      });
    });

    // Markdown toolbar
    $$('.fmt-btn').forEach((btn) => {
      btn.addEventListener('click', () => applyMarkdownToolbar(btn.dataset.md));
    });

    // Editor input + autocomplete keyboard navigation
    const editor = $('#note-editor');
    editor.addEventListener('input', () => {
      renderNotePreview();
      scheduleSave();
      updateAutocomplete();
    });

    editor.addEventListener('keydown', (e) => {
      if (state.autocomplete.active) {
        const items = state.autocomplete.items;
        if (e.key === 'ArrowDown') {
          e.preventDefault();
          state.autocomplete.selectedIndex = (state.autocomplete.selectedIndex + 1) % items.length;
        } else if (e.key === 'ArrowUp') {
          e.preventDefault();
          state.autocomplete.selectedIndex = (state.autocomplete.selectedIndex - 1 + items.length) % items.length;
        } else if (e.key === 'Enter' || e.key === 'Tab') {
          e.preventDefault();
          applyAutocomplete(state.autocomplete.selectedIndex);
          return;
        } else if (e.key === 'Escape') {
          state.autocomplete.active = false;
          $('#wikilink-autocomplete').classList.add('hidden');
          return;
        }
        $$('#wikilink-autocomplete .autocomplete-item').forEach((el, idx) => {
          el.classList.toggle('selected', idx === state.autocomplete.selectedIndex);
        });
      }
    });

    // Rename note via title input (preserving subfolder)
    $('#note-title-input').addEventListener('change', async (e) => {
      if (!state.activeNote) return;
      const nextTitle = e.target.value.trim();
      if (!nextTitle || nextTitle === state.activeNote.title) return;
      const dir = state.activeNote.path.includes('/')
        ? state.activeNote.path.slice(0, state.activeNote.path.lastIndexOf('/'))
        : state.activeNote.folder;
      const newPath = `${dir}/${nextTitle}.md`;
      await saveCurrentNote(newPath);
      showToast(`Nota rinominata in "${nextTitle}" (link aggiornati)`);
    });

    // Move folder via topbar select
    $('#note-folder-select').addEventListener('change', async (e) => {
      if (!state.activeNote) return;
      await moveNoteToFolder(state.activeNote.path, e.target.value);
    });

    // Topbar note actions
    $('#btn-local-graph').addEventListener('click', () => {
      state.graphMode = 'local';
      $('#graph-mode-local').classList.add('active');
      $('#graph-mode-global').classList.remove('active');
      switchView('graph');
    });

    $('#btn-archive-note').addEventListener('click', async () => {
      if (!state.activeNote) return;
      const data = await api(`/api/note?path=${encodeURIComponent(state.activeNote.path)}&archive=true`, { method: 'DELETE' });
      showToast('Nota spostata in 04_Archive');
      await refreshVault();
      if (data.path) await openNote(data.path);
    });

    $('#btn-delete-note').addEventListener('click', async () => {
      if (!state.activeNote) return;
      if (!window.confirm(`Eliminare definitivamente "${state.activeNote.title}"?`)) return;
      await api(`/api/note?path=${encodeURIComponent(state.activeNote.path)}`, { method: 'DELETE' });
      state.activeNote = null;
      state.dirty = false;
      renderInspector();
      await refreshVault();
      switchView('dashboard');
      showToast('Nota eliminata');
    });

    // Graph controls
    $('#graph-mode-global').addEventListener('click', () => {
      state.graphMode = 'global';
      $('#graph-mode-global').classList.add('active');
      $('#graph-mode-local').classList.remove('active');
      graphController.load();
    });
    $('#graph-mode-local').addEventListener('click', () => {
      state.graphMode = 'local';
      $('#graph-mode-local').classList.add('active');
      $('#graph-mode-global').classList.remove('active');
      graphController.load();
    });
    $('#graph-toggle-ghosts').addEventListener('change', (e) => {
      state.graphIncludeGhosts = e.target.checked;
      graphController.load();
    });
    $('#graph-zoom-in').addEventListener('click', () => {
      graphController.transform.scale = Math.min(3.5, graphController.transform.scale * 1.25);
    });
    $('#graph-zoom-out').addEventListener('click', () => {
      graphController.transform.scale = Math.max(0.25, graphController.transform.scale * 0.8);
    });
    $('#graph-reset').addEventListener('click', () => graphController.resetView());

    // Quick Capture modal
    $$('[data-capture-mode]').forEach((btn) => {
      btn.addEventListener('click', () => {
        state.captureMode = btn.dataset.captureMode;
        $$('[data-capture-mode]').forEach((b) => b.classList.toggle('active', b === btn));
        $('#capture-title-row').classList.toggle('hidden', state.captureMode === 'daily_append');
      });
    });

    $('#capture-form').addEventListener('submit', async (e) => {
      e.preventDefault();
      const tags = $('#capture-tags').value.split(',').map((t) => t.trim()).filter(Boolean);
      const data = await api('/api/inbox', {
        method: 'POST',
        body: JSON.stringify({
          mode: state.captureMode,
          title: $('#capture-title').value,
          text: $('#capture-text').value,
          tags,
          as_task: $('#capture-as-task').checked
        })
      });
      closeModal('modal-capture');
      showToast(state.captureMode === 'daily_append' ? 'Aggiunto alla Daily Note di oggi' : 'Salvato in 00_Inbox');
      await refreshVault();
      await openNote(data.note.path);
    });

    // New Note modal
    $('#new-note-form').addEventListener('submit', async (e) => {
      e.preventDefault();
      const data = await api('/api/note', {
        method: 'POST',
        body: JSON.stringify({
          title: $('#new-note-title').value,
          folder: $('#new-note-folder').value,
          subfolder: $('#new-note-subfolder').value,
          template: $('#new-note-template').value
        })
      });
      closeModal('modal-new-note');
      showToast(`Nota "${data.note.title}" creata`);
      await refreshVault();
      await openNote(data.note.path);
    });

    // New Course modal
    $('#course-form').addEventListener('submit', async (e) => {
      e.preventDefault();
      const name = $('#course-name-input').value.trim();
      if (!name) return;
      const data = await api('/api/courses', {
        method: 'POST',
        body: JSON.stringify({ name })
      });
      closeModal('modal-course');
      showToast(`Corso "${name}" creato in 02_Areas/Università`);
      await refreshVault();
      await openNote(data.note.path);
    });

    // Import Slide & Word dropzone + form
    const dropzone = $('#import-dropzone');
    const fileInput = $('#import-file-input');
    dropzone.addEventListener('click', () => fileInput.click());
    fileInput.addEventListener('change', (e) => setImportFiles(e.target.files));
    dropzone.addEventListener('dragover', (e) => {
      e.preventDefault();
      dropzone.classList.add('drag-over');
    });
    dropzone.addEventListener('dragleave', () => dropzone.classList.remove('drag-over'));
    dropzone.addEventListener('drop', (e) => {
      e.preventDefault();
      dropzone.classList.remove('drag-over');
      setImportFiles(e.dataTransfer.files);
    });

    $('#import-form').addEventListener('submit', async (e) => {
      e.preventDefault();
      const course = $('#import-course-input').value.trim();
      if (!course) return;
      if (selectedImportFiles.length === 0) {
        showToast('Seleziona almeno un file (.docx, .pdf, .pptx...)');
        return;
      }

      const submitBtn = $('#import-submit-btn');
      submitBtn.disabled = true;
      submitBtn.textContent = 'Importazione in corso...';

      let lastNote = null;
      let count = 0;
      try {
        const createLectureNote = $('#import-create-lecture-note').checked;
        for (const file of selectedImportFiles) {
          const contentBase64 = await fileToBase64(file);
          const res = await api('/api/import', {
            method: 'POST',
            body: JSON.stringify({
              course,
              filename: file.name,
              content_base64: contentBase64,
              create_lecture_note: createLectureNote
            })
          });
          count += 1;
          if (res.note) lastNote = res.note;
        }
        closeModal('modal-import');
        showToast(`Importati ${count} file nel corso "${course}"`);
        await refreshVault();
        if (lastNote) await openNote(lastNote.path);
      } catch (err) {
        showToast(`Errore importazione: ${err.message}`);
      } finally {
        submitBtn.disabled = false;
        submitBtn.textContent = 'Importa nel Corso';
      }
    });

    // Keyboard shortcuts
    window.addEventListener('keydown', (e) => {
      const mod = e.metaKey || e.ctrlKey;
      if (mod && e.key.toLowerCase() === 'k') {
        e.preventDefault();
        openQuickCaptureModal();
      } else if (mod && e.key.toLowerCase() === 'd') {
        e.preventDefault();
        openDailyNote();
      } else if (mod && e.key.toLowerCase() === 'g') {
        e.preventDefault();
        switchView(state.activeView === 'graph' ? 'dashboard' : 'graph');
      } else if (mod && e.key === '/') {
        e.preventDefault();
        $('#search-input').focus();
      } else if (mod && e.key.toLowerCase() === 's') {
        if (state.activeView === 'note' && state.activeNote) {
          e.preventDefault();
          saveCurrentNote();
        }
      } else if (e.key === 'Escape') {
        closeModal('modal-capture');
        closeModal('modal-new-note');
        closeModal('modal-course');
        closeModal('modal-import');
      }
    });
  }

  // ---------- Boot ----------
  async function boot() {
    initTheme();
    bindEvents();
    await refreshVault();
    renderDashboard();
  }

  boot().catch((err) => {
    console.error(err);
    showToast(`Errore avvio: ${err.message}`);
  });
})();
