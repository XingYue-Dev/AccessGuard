/* global GetParentResourceName */
const RESOURCE = typeof GetParentResourceName === 'function' ? GetParentResourceName() : 'AccessGuard';
const $ = (id) => document.getElementById(id);

// 面板主题偏好保存在当前客户端。
const configureTheme = (() => {
  const key = `${RESOURCE}:adminTheme`;
  const toggle = $('themeToggle');
  const root = document.documentElement;
  function apply(dark) {
    root.classList.toggle('AccessGuard-night', dark);
    toggle.title = dark ? '切换到亮色模式' : '切换到夜间模式';
    toggle.setAttribute('aria-label', toggle.title);
  }
  let settings = '', remember = true;
  toggle.addEventListener('click', () => {
    const dark = !root.classList.contains('AccessGuard-night');
    apply(dark);
    if (remember) try { localStorage.setItem(key, dark ? 'dark' : 'light'); } catch { /* 此次会话内生效 */ }
  });
  return (ui = {}, reset = false) => {
    const next = JSON.stringify([ui.defaultTheme, ui.rememberTheme]);
    if (settings === next && !reset) return;
    settings = next;
    remember = ui.rememberTheme !== false;
    let value = ui.defaultTheme;
    if (remember) try { value = localStorage.getItem(key) || value; } catch {}
    apply(value === 'dark');
  };
})();

let state = null;
let currentTab = 'overview';
let stateTab = null; // 当前 state 对应的页签，用于切换页签时避免用旧数据闪烁。
let drawerPlayer = null;
const whitelistEnabled = () => state?.whitelistEnabled === true;
let pollTimer = null;
let tickTimer = null;
let panelOpen = false;
const PLAYERS_PAGE_SIZE = 100;
let playersLimit = PLAYERS_PAGE_SIZE;
let modalConfirm = null;
let toastTimer = null;
let generation = 0;
let refreshing = false;
const mutations = new Set();
const rendered = new Map();
const deferredRenders = new Map();
let modalCleanup = null;
let modalFocusTimer = null;
// 按主 License 记录申请的计时起点，用本地单调时钟计算等待时长。
const waitAnchor = new Map();

const search = { waiting: '', audit: '', online: '', whitelist: '', blacklist: '', rejections: '', players: '' };

// ============================================================
// 工具
// ============================================================
function esc(s) {
  return String(s == null ? '' : s).replace(/[&<>"']/g, (m) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[m]));
}

async function post(action, payload = {}) {
  try {
    const res = await fetch(`https://${RESOURCE}/fetch`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json; charset=UTF-8' },
      body: JSON.stringify({ action, payload }),
    });
    const data = await res.json();
    return data || { ok: false, result: '无响应' };
  } catch (err) {
    return { ok: false, result: '请求失败：' + String(err) };
  }
}

function errText(r) {
  if (!r) return '操作失败';
  const d = r.result;
  if (typeof d === 'string') return d;
  if (d && typeof d === 'object') return d.message || '操作失败';
  return '操作失败';
}

async function doAction(action, payload, okMsg) {
  const key = payload.license || action;
  if (mutations.has(key)) return;
  mutations.add(key);
  const session = generation;
  try {
    const r = await post(action, payload);
    if (session !== generation || !panelOpen) return;
    const confirmed = r.ok && r.result?.allianceSubmitted !== false;
    toast(r.ok ? (r.result?.message || okMsg || '操作成功') : errText(r), confirmed ? 'success' : 'error');
    await refresh();
    return r;
  } finally {
    mutations.delete(key);
  }
}

function toast(msg, type = 'info') {
  const el = $('toast');
  el.textContent = msg;
  el.className = `toast ${type}`;
  clearTimeout(toastTimer);
  toastTimer = setTimeout(() => el.classList.add('hidden'), type === 'error' ? 5500 : 2600);
}

async function copyText(text, sourceButton) {
  if (!text) return;
  const previous = document.activeElement;
  const ta = document.createElement('textarea');
  ta.value = text;
  ta.readOnly = true;
  ta.style.cssText = 'position:fixed;top:0;left:0;opacity:0;user-select:text;pointer-events:none';
  document.body.appendChild(ta);
  let copied = false;
  try {
    ta.focus(); ta.select(); ta.setSelectionRange(0, text.length);
    copied = document.execCommand('copy');
  } catch {} finally { ta.remove(); previous?.focus({preventScroll:true}); }
  if (!copied) {
    try { await navigator.clipboard.writeText(text); copied = true; } catch {}
  }
  if (copied) return toast('已复制到剪贴板', 'success');
  if (!panelOpen) return;
  let field = sourceButton?.parentElement?.querySelector('.lb-url');
  if (!field || field.value !== text) {
    openModal({title:'手动复制',bodyHtml:`<textarea class="textarea mono" id="copyFallback" readonly rows="4">${esc(text)}</textarea>`});
    field = $('copyFallback');
  }
  field.focus(); field.select();
  toast('自动复制不可用，已选中内容，请按 Ctrl+C');
}

function copyChip(label, value) {
  if (!value) return '';
  return `<span class="chip"><span class="chip-label">${esc(label)}</span><span class="mono">${esc(value)}</span><button class="chip-copy" data-copy="${esc(value)}">复制</button></span>`;
}

function idsHtml(ids) {
  if (!ids) return '';
  let html = copyChip('License', ids.license);
  html += copyChip('License2', ids.license2);
  html += copyChip('FiveM', ids.fivem);
  html += copyChip('Steam', ids.steam);
  html += copyChip('Discord', ids.discord);
  html += copyChip('XBL', ids.xbl);
  html += copyChip('Live', ids.live);
  return html;
}

function statusBadges(row) {
  let b = '';
  if (row.blacklisted) b += '<span class="pill bad">黑名单</span>';
  if (whitelistEnabled() && row.whitelisted) b += '<span class="pill good">已过白</span>';
  if (whitelistEnabled() && row.rejected) b += '<span class="pill warn">拒绝名单</span>';
  if (!b) b += '<span class="pill">普通</span>';
  return b;
}

function matches(row, q, extra) {
  if (!q) return true;
  const text = (String(row.name || '') + ' ' + (extra || '')).toLowerCase();
  return text.includes(q.toLowerCase());
}

function idsSearchText(ids) {
  if (!ids) return '';
  return Object.values(ids).join(' ');
}

// 复用未变化的列表行，选中文字或操作列表时延后更新。
function listIsBusy(box) {
  if (box.contains(document.activeElement)) return true;
  const selection = window.getSelection();
  return !!selection && !selection.isCollapsed &&
    (box.contains(selection.anchorNode) || box.contains(selection.focusNode));
}

function renderList(box, signature, build) {
  const sig = JSON.stringify(signature);
  const cache = rendered.get(box.id);
  const unchanged = cache?.sig === sig && cache.nodes.length === box.children.length &&
    cache.nodes.every((node, index) => node === box.children[index]);
  if (unchanged && !deferredRenders.has(box.id)) return;
  if (listIsBusy(box)) {
    deferredRenders.set(box.id, () => renderList(box, signature, build));
    return;
  }
  deferredRenders.delete(box.id);
  if (unchanged) return;
  const html = build();
  const template = document.createElement('template');
  template.innerHTML = box.tagName === 'TBODY' ? `<table><tbody>${html}</tbody></table>` : html;
  const fragment = box.tagName === 'TBODY' ? template.content.querySelector('tbody') : template.content;
  const previous = new Map([...box.children].filter(el => el.dataset.row).map(el => [el.dataset.row, el]));
  const desired = [...fragment.children].map(node => {
    const old = previous.get(node.dataset.row);
    return old && old.outerHTML === node.outerHTML ? old : node;
  });
  let cursor = box.firstElementChild;
  for (const node of desired) {
    if (cursor === node) cursor = cursor.nextElementSibling;
    else box.insertBefore(node, cursor);
  }
  const keep = new Set(desired);
  [...box.children].forEach(node => { if (!keep.has(node)) node.remove(); });
  rendered.set(box.id, {sig, nodes:[...box.children]});
}

function flushDeferredRenders() {
  for (const fn of [...deferredRenders.values()]) fn();
}
for (const name of ['focusout', 'selectionchange', 'pointerup', 'keyup']) {
  document.addEventListener(name, () => { if (panelOpen) queueMicrotask(flushDeferredRenders); });
}

function setModalCleanup(fn) {
  if (modalCleanup) modalCleanup();
  modalCleanup = fn;
}

const ACTION_LABELS = {
  approve: '通过白名单',
  whitelist_import: '批量导入白名单',
  reject: '拒绝白名单',
  blacklist_add: '加入黑名单',
  blacklist_remove: '解除黑名单',
  blacklist_block: '黑名单拦截',
  whitelist_remove: '移出白名单',
  rejection_remove: '移出拒绝名单',
  kick: '移出服务器',
  join: '进服成功',
};

const ACTION_CLASS = {
  approve: 'good',
  whitelist_import: 'good',
  reject: 'warn',
  blacklist_add: 'bad',
  blacklist_remove: 'good',
  blacklist_block: 'bad',
  whitelist_remove: 'warn',
  rejection_remove: 'good',
  kick: 'bad',
  join: 'pink',
};

// ============================================================
// 渲染
// ============================================================
function renderAll() {
  if (!state) return;
  renderStats();
  renderCurrentTab();
  if (drawerPlayer) renderDrawer();
}

function renderStats() {
  configureTheme(state.ui);
  $('serverName').textContent = state.serverName || '联盟封禁管理';
  document.querySelectorAll('[data-wl]').forEach(el => el.classList.toggle('hidden', !whitelistEnabled()));
  if (!whitelistEnabled() && ['waiting','whitelist','rejections'].includes(currentTab)) switchTab('overview');
  const s = state.stats || {};
  for (const key of ['waiting','online','whitelist','blacklist','rejections','players']) {
    $(key === 'waiting' ? 'badgeWaiting' : 'num-' + key).textContent = s[key] || 0;
  }
  const me = state.me || {};
  $('subTitle').textContent = me.name || '管理员';
  $('role').textContent = state.alliance?.owner ? '服主' : me.group || '管理员';
  $('stats').textContent = '上次同步  ' + (state.nowStr || '').slice(-8);
  Alliance.sync(state.alliance || {});
}

function renderOverview() {
  const a = state.alliance || {}, stats = state.stats || {}, overview = state.overview || {}, today = overview.today || {};
  const format = n => n == null ? '—' : Number(n).toLocaleString('zh-CN');
  for (const [key,value] of Object.entries({metricGlobal:a.total_bans, metricHits:today.intercepts, metricOnline:stats.online,
    metricReview:a.reviewCount, cacheCount:a.cacheSize, errorCount:today.errors, homeBlocked:stats.blacklist,
    homeApproved:stats.whitelist, homePending:stats.waiting})) $(key).textContent = format(value);
  $('homeUnique').textContent = `今日拦截人数  ${format(today.unique)}`;
  $('lastSuccess').textContent = Alliance.asTime(a.lastSuccess);
  $('interval').textContent = a.onlineInterval ? `每 ${a.onlineInterval % 60 === 0 ? a.onlineInterval / 60 + ' 分钟' : a.onlineInterval + ' 秒'}` : '—';
  $('cacheCount').title = `正在请求 ${a.inFlight || 0} · 排队 ${a.queued || 0}`;
  $('metricGlobal').title = `统计更新于 ${Alliance.asTime(a.lastStats)}`;
  const recent = Array.isArray(overview.recentIntercepts) ? overview.recentIntercepts.slice(0,4) : [];
  const audit = Array.isArray(overview.recentAudit) ? overview.recentAudit.slice(0,5) : [];
  const clock = v => v ? String(v).split(' ').pop() : '—';
  renderList($('recentHits'),recent,()=>recent.length ? recent.map(row => `<div class="feed-item">
      <span class="dot"></span><strong>${esc(row.name || row.identifier || '未知玩家')}</strong>
      <span title="${esc(row.reason)}">${esc(row.reason || row.decision || '—')}</span>
      <time title="${esc(Alliance.asTime(row.lastAt))}">${esc(clock(Alliance.asTime(row.lastAt)))}</time></div>`).join('') : '<div class="quiet">暂无联盟拦截记录</div>');
  renderList($('recentAudit'),audit,()=>audit.length ? audit.map(row => `<div class="feed-item">
      <time title="${esc(row.timeStr)}">${esc(clock(row.timeStr))}</time>
      <strong>${esc(row.actorName || '系统')}</strong><span>${esc(ACTION_LABELS[row.action] || row.action || '—')}</span>
      <span title="${esc(row.targetLicense)}">${esc(row.targetName || row.targetLicense || '—')}</span>
      <span title="${esc(row.detail)}">${esc(row.detail || '—')}</span></div>`).join('') : '<div class="quiet">暂无操作记录</div>');
}

function updateWaitTimes() {
  if (!state) return;
  const list = state.pending || [];
  if (!list.length) return;
  const nowMono = performance.now();
  document.querySelectorAll('[data-wait]').forEach((el) => {
    const lic = el.getAttribute('data-wait');
    const anchor = waitAnchor.get(lic);
    if (!anchor) return;
    const waited = Math.max(0, Math.floor(anchor.baseWaited + (nowMono - anchor.mono) / 1000));
    const text = `已等待 ${waited} 秒`;
    if (el.textContent !== text) el.textContent = text;
  });
}

function renderWaiting() {
  if (!state) return;
  const q = search.waiting;
  if (!whitelistEnabled()) return;
  // 服务端已过滤 review 条目，这里直接使用 pending 列表。
  const all = state.pending || [];
  const list = q ? all.filter(p => matches(p, q, [p.license, idsSearchText(p.ids)].join(' '))) : all;
  $('waitingMatches').textContent = q ? `匹配 ${list.length} / ${all.length} 人` : '';
  const box = $('waitingList');
  // 申请信息未变时只更新等待时长。
  const sig = [!!q, state.alliance?.owner, state.alliance?.canSubmit, state.alliance?.configured, state.alliance?.auth,
    list.map(p => [p.license, p.applicationId, p.name, p.review, p.alliance, p.ids])];
  renderList(box, sig, () => !list.length
    ? q ? '<div class="empty">没有匹配的待审核玩家</div>' : '<div class="empty">暂时没有等待审核的玩家</div>'
    : list.map((p) => `
    <div class="wait-card" data-row="${esc(p.license)}" data-application="${esc(p.applicationId)}" data-card="${esc(p.license)}">
      <div class="card-head">
        <span class="initial" aria-hidden="true">${esc(Array.from(p.name || "?")[0])}</span>
        <div class="person">
          <div class="pname">${esc(p.name || '未知玩家')} ${Alliance.badge(p.alliance)}</div>
          <div class="time" data-wait="${esc(p.license)}">已等待 ${esc(p.waited)} 秒</div>
        </div>
        <div class="actions">
          ${Alliance.waitActions(p)}
        </div>
      </div>
      ${Alliance.summary(p.alliance)}
      <div class="ids">${idsHtml(p.ids)}</div>
    </div>
  `).join(''));
  updateWaitTimes();
}

function renderOnline() {
  const q = search.online;
  const list = (state.online || []).filter((p) => matches(p, q, (p.license || '') + ' ' + idsSearchText(p.ids) + ' ' + (p.group || '') + ' ' + p.serverId));
  const body = $('onlineBody');
  if (!list.length) {
    renderList(body, [], () => '<tr><td colspan="8" class="empty-row">暂无匹配的在线玩家</td></tr>');
    return;
  }
  renderList(body, [list,whitelistEnabled()], () => list.map((p) => {
    let ops = '';
    if (whitelistEnabled() && p.whitelisted) {
      ops += btnHtml('whitelist_remove', 'dark', '取消过白', `data-license="${esc(p.license)}" data-name="${esc(p.name)}"`);
    } else if (whitelistEnabled()) {
      ops += btnHtml('wh_add_online', 'good', '过白', `data-license="${esc(p.license)}" data-name="${esc(p.name)}"`);
    }
    if (p.blacklisted) {
      ops += btnHtml('blacklist_remove', 'dark', '解除拉黑', `data-license="${esc(p.license)}" data-name="${esc(p.name)}"`);
    } else {
      ops += btnHtml('blacklist', 'danger', '拉黑', `data-license="${esc(p.license)}" data-name="${esc(p.name)}"`);
    }
    ops += btnHtml('kick', 'dark', '踢出', `data-license="${esc(p.license)}" data-id="${esc(p.serverId)}" data-name="${esc(p.name)}"`);
    const detail = `data-detail="${esc(p.serverId)}" data-license="${esc(p.license)}"`;
    return `<tr data-row="${esc(p.license)}:${esc(p.serverId)}">
      <td><button class="player-link" ${detail} title="${esc(p.name)} · 查看详情">${esc(p.name)}</button></td>
      <td>#${esc(p.serverId)}</td>
      <td>${esc(p.group || '—')}</td>
      <td>${esc(p.ping)} ms</td>
      <td>${statusBadges(p)}</td>
      <td>${esc(p.joinCount || 0)}</td>
      <td title="${esc(Alliance.asTime(p.alliance?.checkedAt))}">${Alliance.badge(p.alliance)}</td>
      <td><div class="actions"><button class="btn mini detail-btn" ${detail}>详情</button>${ops}</div></td>
    </tr>`;
  }).join(''));
}

function renderWhitelist() {
  const q = search.whitelist;
  const list = (state.whitelist || []).filter((v) => matches(v, q, (v.license || '') + ' ' + (v.note || '') + ' ' + (v.addedBy || '')));
  const body = $('whitelistBody');
  if (!list.length) {
    renderList(body, [q], () => `<tr><td colspan="6" class="empty-row">${q ? '没有匹配的白名单记录' : '白名单为空'}</td></tr>`);
    return;
  }
  renderList(body, list, () => list.map((v) => `<tr data-row="${esc(v.license)}">
    <td>${esc(v.name || '—')}</td>
    <td><div class="cell-license"><span class="mono">${esc(v.license)}</span><button class="chip-copy" data-copy="${esc(v.license)}">复制</button></div></td>
    <td class="cell-wrap">${esc(v.note || '—')}</td>
    <td>${esc(v.addedBy || '—')}</td>
    <td>${esc(v.addedAtStr || '—')}</td>
    <td><button class="btn dark mini" data-act="whitelist_remove" data-license="${esc(v.license)}" data-name="${esc(v.name || '')}">移出白名单</button></td>
  </tr>`).join(''));
}

function renderBlacklist() {
  const q = search.blacklist;
  const list = (state.blacklist || []).filter((v) => matches(v, q, (v.license || '') + ' ' + (v.reason || '') + ' ' + (v.by || '')));
  const body = $('blacklistBody');
  if (!list.length) {
    renderList(body, [q], () => `<tr><td colspan="6" class="empty-row">${q ? '没有匹配的黑名单记录' : '黑名单为空'}</td></tr>`);
    return;
  }
  renderList(body, [list,state.alliance?.configured,state.alliance?.canSubmit,state.alliance?.auth], () => list.map((v) => `<tr data-row="${esc(v.license)}">
    <td>${esc(v.name || '—')}</td>
    <td><div class="cell-license"><span class="mono">${esc(v.license)}</span><button class="chip-copy" data-copy="${esc(v.license)}">复制</button></div></td>
    <td class="cell-wrap">${esc(v.reason || '—')}</td>
    <td>${esc(v.by || '—')}</td>
    <td>${esc(v.atStr || '—')}</td>
    <td><div class="actions">${Alliance.submitButton(v.license, v.reason)}<button class="btn dark mini" data-act="blacklist_remove" data-license="${esc(v.license)}" data-name="${esc(v.name || '')}">解除拉黑</button></div></td>
  </tr>`).join(''));
}

function renderRejections() {
  const q = search.rejections;
  const list = (state.rejections || []).filter((v) => matches(v, q, (v.license || '') + ' ' + (v.reason || '') + ' ' + (v.by || '')));
  const body = $('rejectionsBody');
  if (!list.length) {
    renderList(body, [q], () => `<tr><td colspan="6" class="empty-row">${q ? '没有匹配的拒绝记录' : '拒绝名单为空'}</td></tr>`);
    return;
  }
  renderList(body, list, () => list.map((v) => `<tr data-row="${esc(v.license)}">
    <td>${esc(v.name || '—')}</td>
    <td><div class="cell-license"><span class="mono">${esc(v.license)}</span><button class="chip-copy" data-copy="${esc(v.license)}">复制</button></div></td>
    <td class="cell-wrap">${esc(v.reason || '—')}</td>
    <td>${esc(v.by || '—')}</td>
    <td>${esc(v.atStr || '—')}</td>
    <td><div class="actions">
      <button class="btn dark mini" data-act="rejection_to_blacklist" data-license="${esc(v.license)}" data-name="${esc(v.name || '')}" data-reason="${esc(v.reason || '')}">移入黑名单</button>
      <button class="btn dark mini" data-act="rejection_remove" data-license="${esc(v.license)}" data-name="${esc(v.name || '')}">移出名单</button>
    </div></td>
  </tr>`).join(''));
}

function renderPlayers() {
  const q = search.players;
  const all = (state.players || []).filter((p) => matches(p, q, [p.license, p.license2, p.fivem, p.steam, p.discord, p.xbl, p.live].join(' ')));
  $('playersCount').textContent = q ? `匹配 ${all.length} / 共 ${(state.players || []).length} 人` : `共 ${all.length} 人`;
  const list = all.slice(0, playersLimit);
  const body = $('playersBody');
  const moreBtn = $('playersMoreBtn');
  if (all.length > playersLimit) moreBtn.classList.remove('hidden'); else moreBtn.classList.add('hidden');
  if (!list.length) {
    renderList(body, [q], () => `<tr><td colspan="10" class="empty-row">${q ? '没有匹配的玩家档案' : '暂无玩家档案记录'}</td></tr>`);
    return;
  }
  renderList(body, [list,state.alliance?.configured,state.alliance?.auth,whitelistEnabled()], () => list.map((p) => `<tr data-row="${esc(p.license)}">
    <td><button class="player-link" data-detail="archive" data-license="${esc(p.license)}">${esc(p.name || '—')}</button><div class="actions">${Alliance.badge(p.alliance)}${Alliance.checkButton(p.license)}</div></td>
    <td><div class="cell-license"><span class="mono">${esc(p.license || '—')}</span>${p.license ? `<button class="chip-copy" data-copy="${esc(p.license)}">复制</button>` : ''}</div></td>
    <td class="mono">${p.license2 ? `${esc(p.license2)} <button class="chip-copy" data-copy="${esc(p.license2)}">复制</button>` : '—'}</td>
    <td class="mono">${p.fivem ? `${esc(p.fivem)} <button class="chip-copy" data-copy="${esc(p.fivem)}">复制</button>` : '—'}</td>
    <td class="mono">${p.steam ? `${esc(p.steam)} <button class="chip-copy" data-copy="${esc(p.steam)}">复制</button>` : '—'}</td>
    <td class="mono">${p.discord ? `${esc(p.discord)} <button class="chip-copy" data-copy="${esc(p.discord)}">复制</button>` : '—'}</td>
    <td>${statusBadges(p)}</td>
    <td>${esc(p.firstJoinStr || '—')}</td>
    <td>${esc(p.lastJoinStr || '—')}</td>
    <td>${esc(p.joinCount || 0)}</td>
  </tr>`).join(''));
}

function renderAudit() {
  const q = search.audit.toLowerCase();
  const all = state.audit || [];
  const list = q ? all.filter(v => [v.timeStr, ACTION_LABELS[v.action], v.action, v.actorName || '系统', v.actorLicense, v.targetName, v.targetLicense, v.detail].join(' ').toLowerCase().includes(q)) : all;
  $('auditMatches').textContent = q ? `匹配 ${list.length} / ${all.length} 条` : '';
  const body = $('auditBody');
  if (!list.length) {
    renderList(body, [q], () => `<tr><td colspan="5" class="empty-row">${q ? '没有匹配的操作记录' : '暂无操作记录'}</td></tr>`);
    return;
  }
  renderList(body, list, () => list.map((v, i) => `<tr data-row="${esc([v.timeStr,v.action,v.actorLicense,v.targetLicense,i].join('|'))}">
    <td>${esc(v.timeStr || '—')}</td>
    <td><span class="pill ${ACTION_CLASS[v.action] || ''}">${esc(ACTION_LABELS[v.action] || v.action || '—')}</span></td>
    <td>${esc(v.actorName || '系统')}</td>
    <td>${esc(v.targetName || '—')}<span class="cell-sub mono">${esc(v.targetLicense || '')}</span></td>
    <td class="cell-wrap">${esc(v.detail || '—')}</td>
  </tr>`).join(''));
}

function btnHtml(act, cls, text, attrs) {
  return `<button class="btn ${cls} mini" data-act="${esc(act)}" ${attrs || ''}>${esc(text)}</button>`;
}

function renderCurrentTab() {
  if (!state) return;
  if (currentTab === 'overview') renderOverview();
  else if (currentTab === 'waiting') renderWaiting();
  else if (currentTab === 'online') renderOnline();
  else if (currentTab === 'whitelist') renderWhitelist();
  else if (currentTab === 'blacklist') renderBlacklist();
  else if (currentTab === 'rejections') renderRejections();
  else if (currentTab === 'players') renderPlayers();
  else if (currentTab === 'audit') renderAudit();
}

// ============================================================
// 数据刷新
// ============================================================
// 历史类列表页签不参与 2 秒轮询；进入页签或执行操作后仍会刷新一次。
const HISTORY_TABS = new Set(['players', 'audit', 'blacklist', 'whitelist', 'rejections']);
async function refresh(poll = false) {
  if (!panelOpen || (poll && (refreshing || HISTORY_TABS.has(currentTab)))) return;
  const id = ++requestId;
  const tab = currentTab;
  refreshing = true;
  const r = await post('dashboard', {tab});
  if (id !== requestId || !panelOpen) return;
  refreshing = false;
  if (!r || !r.ok) {
    if (r && typeof r.result === 'string' && panelOpen) toast(r.result, 'error');
    return;
  }
  state = r.result || {};
  stateTab = tab;
  for (const k of ['pending','online','whitelist','blacklist','rejections','players','audit']) {
    if (!Array.isArray(state[k])) state[k] = [];
  }
  // 同一申请沿用计时起点，玩家重新申请时开始新的计时。
  const monoNow = performance.now();
  const alive = new Set();
  (state.pending || []).forEach((p) => {
    alive.add(p.license);
    if (waitAnchor.get(p.license)?.id !== p.applicationId) {
      waitAnchor.set(p.license, { id: p.applicationId, baseWaited: Number(p.waited) || 0, mono: monoNow });
    }
  });
  for (const lic of Array.from(waitAnchor.keys())) {
    if (!alive.has(lic)) waitAnchor.delete(lic);
  }
  renderAll();
}

let requestId = 0;
function startPolling() {
  stopPolling();
  pollTimer = setInterval(() => refresh(true), 2000);
  tickTimer = setInterval(updateWaitTimes, 500);
}

function stopPolling() {
  if (pollTimer) {
    clearInterval(pollTimer);
    pollTimer = null;
  }
  if (tickTimer) {
    clearInterval(tickTimer);
    tickTimer = null;
  }
}

// ============================================================
// 弹窗
// ============================================================
function openModal({ title, bodyHtml, okText = '确认', onOk }) {
  setModalCleanup(null);
  clearTimeout(modalFocusTimer);
  $('modalOk').classList.toggle('hidden', !onOk);
  $('modalCancel').textContent = onOk ? '取消' : '关闭';
  $('modalTitle').textContent = title;
  $('modalBody').innerHTML = bodyHtml;
  $('modalOk').textContent = okText;
  modalConfirm = onOk;
  $('modal').classList.remove('hidden');
  const firstInput = $('modalBody').querySelector('input, textarea');
  if (firstInput) modalFocusTimer = setTimeout(() => { if (firstInput.isConnected) firstInput.focus(); }, 30);
}

function closeModal() {
  setModalCleanup(null);
  clearTimeout(modalFocusTimer);
  $('modal').classList.add('hidden');
  modalConfirm = null;
}

function confirmModal(title, text, onOk) {
  openModal({
    title,
    bodyHtml: `<p class="modal-text">${esc(text)}</p>`,
    okText: '确认',
    onOk,
  });
}

function openReasonModal(title, label, preset, onOk) {
  openModal({
    title,
    bodyHtml: `<label class="field-label">${esc(label)}</label><textarea id="modalReason" class="textarea" rows="3" placeholder="可不填">${esc(preset || '')}</textarea>`,
    okText: '确认',
    onOk: () => onOk((($('modalReason') || {}).value || '').trim()),
  });
}

// ============================================================
// 操作分发
// ============================================================
function handleAct(btn) {
  const act = btn.dataset.act;
  const license = btn.dataset.license || '';
  const name = btn.dataset.name || '';
  if (!license && act !== 'kick') return;
  const applicationId = Number(btn.closest('[data-application]')?.dataset.application) || undefined;

  if (act === 'approve') {
    doAction('approve', { license, applicationId }, '已通过');
  } else if (act === 'reject') {
    openReasonModal('拒绝白名单', '拒绝原因（会显示给玩家，并记入拒绝名单）', '', (reason) => {
      doAction('reject', { license, reason, applicationId }, '已拒绝');
    });
  } else if (act === 'blacklist') {
    Alliance.blacklist({ license, name, applicationId });
  } else if (act === 'whitelist_remove') {
    confirmModal('移出白名单', `确定把 ${name || license} 移出白名单吗？移出后下次进服需要重新审核。`, () => {
      doAction('whitelist_remove', { license }, '已移出白名单');
    });
  } else if (act === 'wh_add_online') {
    doAction('whitelist_add', { license, note: '在服玩家一键过白' }, '已过白');
  } else if (act === 'blacklist_remove') {
    confirmModal('解除黑名单', `确定解除 ${name || license} 的黑名单吗？`, () => {
      doAction('blacklist_remove', { license }, '已解除黑名单');
    });
  } else if (act === 'rejection_remove') {
    confirmModal('移出拒绝名单', `确定把 ${name || license} 移出拒绝名单吗？`, () => {
      doAction('rejection_remove', { license }, '已移出拒绝名单');
    });
  } else if (act === 'rejection_to_blacklist') {
    Alliance.blacklist({ license, name, reason: btn.dataset.reason });
  } else if (act === 'kick') {
    const serverId = Number(btn.dataset.id);
    if (!serverId) return;
    openReasonModal('移出服务器', `确定把 ${name || '该玩家'} 移出服务器吗？可填写原因`, '', (reason) => {
      doAction('kick', { serverId, reason, license }, '已移出服务器');
    });
  }
}

function switchTab(target) {
  const tabs = [...document.querySelectorAll('.tab')];
  const tab = tabs.find(el => (el.dataset.view || el.dataset.tab) === target);
  if (!tab || tab.classList.contains('hidden')) return;
  closeDrawer();
  currentTab = tab.dataset.tab;
  $('pageTitle').textContent = tab.dataset.label;
  for (const el of tabs) {
    el.setAttribute('aria-pressed', String(el === tab));
    el.classList.toggle('active', el === tab);
  }
  document.querySelectorAll('.tab-panel').forEach((el) => el.classList.toggle('active', el.id === 'tab-' + currentTab));
  Alliance.switchTab(currentTab, tab.dataset.view);
  const fresh = stateTab === currentTab;
  if (!fresh) $('stats').textContent = '正在同步…';
  if (currentTab !== 'overview' && fresh) renderCurrentTab();
  refresh();
}

function closeDrawer() {
  drawerPlayer = null;
  $('drawerShade').classList.add('hidden');
  $('drawerBody').replaceChildren();
  $('drawerBody').scrollTop = 0;
}
function renderDrawer() {
  const {detail,license} = drawerPlayer;
  const archive = detail === 'archive';
  const p = (archive ? state?.players : state?.online)?.find(row => (archive || String(row.serverId) === detail) && row.license === license);
  if (!p) {
    closeDrawer(); toast('玩家信息已更新，请重新选择', 'error'); return;
  }
  const signature = JSON.stringify([p,whitelistEnabled(),state.alliance?.canSubmit,state.alliance?.configured,state.alliance?.auth]);
  if (signature === drawerPlayer.signature || listIsBusy($('drawerBody'))) return;
  drawerPlayer.signature = signature;
  const attrs = `data-license="${esc(license)}" data-name="${esc(p.name)}"`;
  const actions = p.blacklisted ? btnHtml('blacklist_remove','dark','解除拉黑',attrs) : btnHtml('blacklist','danger','本服拉黑',attrs);
  $('drawerBody').innerHTML = `<div class="drawer-name"><span class="initial">${esc(Array.from(p.name || '?')[0])}</span><div><h3>${esc(p.name || '未知玩家')}</h3><span class="time">${archive ? '历史档案' : `#${esc(p.serverId)} · ${esc(p.group || '无职位')} · ${esc(p.ping)} ms`}</span></div>${statusBadges(p)}</div>
    <section><h3>联盟核查</h3>${Alliance.profile(p)}</section>
    <section><h3>身份标识</h3><div class="ids">${idsHtml(archive ? p : p.ids) || '暂无标识符'}</div></section>
    <section class="service-data"><div><span>首次进服</span>${esc(p.firstJoinStr || '—')}</div><div><span>最近进服</span>${esc(p.lastJoinStr || '—')}</div><div><span>累计进服</span>${esc(p.joinCount || 0)} 次</div></section>
    <div class="actions">${actions}${archive ? '' : btnHtml('kick','dark','移出服务器',attrs + ` data-id="${esc(p.serverId)}"`)}</div>`;
  $('drawerShade').classList.remove('hidden');
}
$('drawerClose').addEventListener('click',closeDrawer);
$('drawerShade').addEventListener('click',e=>{ if(e.target === $('drawerShade')) closeDrawer(); });

function closePanel() {
  fetch(`https://${RESOURCE}/close`, { method: 'POST', body: '{}' }).catch(() => {});
  hidePanel();
}

function hidePanel() {
  panelOpen = false;
  closeDrawer();
  closeModal();
  if (state?.ui?.rememberTheme === false) configureTheme(state.ui, true);
  generation++;
  requestId++;
  refreshing = false;
  rendered.clear();
  deferredRenders.clear();
  waitAnchor.clear();
  state = null;
  stateTab = null;
  Alliance.reset();
  $('app').querySelectorAll('tbody, #waitingList, #stats, .feed').forEach(el => el.replaceChildren());
  $('app').querySelectorAll('.metric strong, .service-data strong, .local-links b, #homeUnique').forEach(el => el.textContent = '—');
  $('homeError').classList.add('hidden');
  $('serverName').textContent = '联盟封禁管理';
  $('subTitle').textContent = '管理员';
  $('role').textContent = '';
  $('app').querySelectorAll('[data-wl]').forEach(el => el.classList.add('hidden'));
  $('toast').classList.add('hidden');
  $('app').classList.add('hidden');
  stopPolling();
}

function openPanel() {
  panelOpen = true;
  $('stats').textContent = '正在同步…';
  document.querySelectorAll('.badge').forEach(el => el.textContent = '—');
  $('app').classList.remove('hidden');
  switchTab('overview');
  startPolling();
}

// ============================================================
// 事件绑定
// ============================================================
document.addEventListener('click', (e) => {
  const copyBtn = e.target.closest('[data-copy]');
  if (copyBtn) {
    copyText(copyBtn.getAttribute('data-copy'), copyBtn);
    return;
  }
  const detail = e.target.closest('[data-detail]');
  if (detail) {
    drawerPlayer = {detail:detail.dataset.detail,license:detail.dataset.license};
    renderDrawer();
    $('drawerClose').focus();
    return;
  }
  const actBtn = e.target.closest('[data-act]');
  if (actBtn) {
    handleAct(actBtn);
    return;
  }
  const tabBtn = e.target.closest('.tab,[data-go]');
  if (tabBtn) switchTab(tabBtn.dataset.go || tabBtn.dataset.view || tabBtn.dataset.tab);
});

$('btnClose').addEventListener('click', closePanel);
$('modalClose').addEventListener('click', closeModal);
$('modalCancel').addEventListener('click', closeModal);
$('modal').addEventListener('click', (e) => {
  if (e.target === $('modal')) closeModal();
});
$('modalOk').addEventListener('click', async () => {
  const fn = modalConfirm;
  if (!fn) return;
  const form = $('modalBody').querySelector('form');
  if (form) {
    for (const field of form.querySelectorAll('input:not([type=radio]),textarea')) {
      field.setCustomValidity(field.required && !field.value.trim() ? '请填写有效内容' : '');
    }
    if (!form.reportValidity()) return;
  }
  closeModal();
  await fn();
});

// 白名单添加
$('wlAddBtn').addEventListener('click', async () => {
  const license = $('wlLicense').value.trim();
  if (!license) return toast('请先粘贴许可证码', 'error');
  const note = $('wlNote').value.trim();
  const r = await doAction('whitelist_add', { license, note }, '已加入白名单');
  if (r?.ok && $('wlLicense').value.trim() === license && $('wlNote').value.trim() === note) {
    $('wlLicense').value = '';
    $('wlNote').value = '';
  }
});

// 黑名单添加
$('blAddBtn').addEventListener('click', async () => {
  const license = $('blLicense').value.trim();
  if (!license) return toast('请先粘贴许可证码', 'error');
  const reason = $('blReason').value.trim();
  Alliance.blacklist({ license, reason }, () => {
    if ($('blLicense').value.trim() === license && $('blReason').value.trim() === reason) {
      $('blLicense').value = '';
      $('blReason').value = '';
    }
  });
});

// 批量导入
$('wlImportBtn').addEventListener('click', () => {
  openModal({
    title: '批量导入白名单',
    bodyHtml: `<label class="field-label">每行一条，支持「license:xxx」或「license:xxx,备注」</label>
      <textarea id="importText" class="textarea mono" rows="10" placeholder="license:xxxxxxxxxxxxxxxx,备注&#10;license:yyyyyyyyyyyyyyyy"></textarea>`,
    okText: '开始导入',
    onOk: async () => {
      const text = (($('importText') || {}).value || '').trim();
      if (!text) return;
      await doAction('whitelist_import', { text }, '导入完成');
    },
  });
});

// 导出白名单（复制到剪贴板）
$('wlExportBtn').addEventListener('click', () => {
  const list = (state && state.whitelist) || [];
  if (!list.length) return toast('白名单为空', 'error');
  const text = list.map((v) => v.license + (v.note ? ',' + v.note : '')).join('\n');
  copyText(text);
});

// 搜索
for (const [id, key, render] of [['searchWaiting', 'waiting', renderWaiting], ['searchAudit', 'audit', renderAudit]]) {
  $(id).addEventListener('input', e => {
    search[key] = e.target.value.trim();
    if (state) render();
  });
}
$('searchOnline').addEventListener('input', (e) => { search.online = e.target.value.trim(); if (state) renderOnline(); });
$('searchWhitelist').addEventListener('input', (e) => { search.whitelist = e.target.value.trim(); if (state) renderWhitelist(); });
$('searchBlacklist').addEventListener('input', (e) => { search.blacklist = e.target.value.trim(); if (state) renderBlacklist(); });
$('searchRejections').addEventListener('input', (e) => { search.rejections = e.target.value.trim(); if (state) renderRejections(); });
$('searchPlayers').addEventListener('input', (e) => {
  search.players = e.target.value.trim();
  playersLimit = PLAYERS_PAGE_SIZE;
  if (state) renderPlayers();
});

$('playersMoreBtn').addEventListener('click', () => {
  playersLimit += PLAYERS_PAGE_SIZE;
  if (state) renderPlayers();
});

// 回车快捷添加
$('wlLicense').addEventListener('keydown', (e) => { if (e.key === 'Enter') $('wlAddBtn').click(); });
$('wlNote').addEventListener('keydown', (e) => { if (e.key === 'Enter') $('wlAddBtn').click(); });
$('blLicense').addEventListener('keydown', (e) => { if (e.key === 'Enter') $('blAddBtn').click(); });
$('blReason').addEventListener('keydown', (e) => { if (e.key === 'Enter') $('blAddBtn').click(); });

// 按 ESC 依次关闭证据大图、弹窗、玩家详情和管理面板。
document.addEventListener('keydown', (e) => {
  if (e.key === 'Escape') {
    if (!$('zoomImage').classList.contains('hidden')) Alliance.closeZoom();
    else if (!$('modal').classList.contains('hidden')) closeModal();
    else if (drawerPlayer) closeDrawer();
    else if (panelOpen) closePanel();
  }
});

// 接收客户端消息
window.addEventListener('message', (event) => {
  const d = event.data || {};
  if (d.action === 'open') openPanel();
  else if (d.action === 'close') hidePanel();
});
