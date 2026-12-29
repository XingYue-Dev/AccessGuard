/* global $, esc, post, doAction, state, generation, panelOpen, currentTab, openModal, confirmModal, copyChip, errText, toast, refresh, switchTab, ACTION_LABELS, renderList, setModalCleanup */
'use strict';
const Alliance = (() => {
  const statuses = new Map([
    ['queued', ['', '待联查']],
    ['banned', ['bad', '联盟封禁']], ['clear', ['good', '联查正常']], ['exempt', ['good', '本服豁免']],
    ['checking', ['warn', '检测中']], ['error', ['warn', '联查异常']], ['unchecked', ['', '未检测']],
  ]);
  const localViews = new Set(['review', 'intercepts', 'exemptions']);
  const headers = {
    review: ['玩家 / 本服许可证码', '连接', '联封详情', '裁决'],
    intercepts: ['玩家 / 本服许可证码', '命中信息', '次数', '首次 / 最近拦截', '最近处理', '操作'],
    exemptions: ['玩家 / 本服许可证码', '豁免理由', '操作人', '时间', '操作'],
    list_bans: ['标识符', '封禁原因', '来源服务器', '时间', '操作'],
    my_bans: ['标识符', '封禁原因', '状态', '时间', '操作'],
    my_unban_requests: ['标识符 / 封禁编号', '解封理由', '状态', '提交时间', '审核时间'],
  };
  Object.assign(ACTION_LABELS, {
    alliance_submit_ban: '联盟 · 提交封禁', alliance_request_unban: '联盟 · 申请解封', alliance_batch: '联盟 · 批量复查',
    alliance_hit: '联盟 · 命中封禁', alliance_decision: '联盟 · 裁决', alliance_error: '联盟 · 检测异常',
  });
  const size = 40;
  let view = 'review';
  let meta = {};
  let rows = [];
  let page = 0;
  let serial = 0;
  let modalRequest = 0;
  let loading = false;
  let loaded = false;
  let lastReviews = '';
  let lastBatch = '';
  let lastError = '';
  let selected = [];
  let listTotal = 0;
  const visible = (el, show) => el.classList.toggle('hidden', !show);
  const text = (id, value) => { if ($(id).textContent !== value) $(id).textContent = value; };
  const onPage = () => panelOpen && currentTab === 'alliance';
  const latest = () => state?.alliance || {};
  const list = value => Array.isArray(value) ? value : [];
  const asTime = value => {
    if (!value) return '—';
    if (!/^\d+$/.test(String(value))) return String(value);
    const date = new Date(Number(value) * (Number(value) < 1e11 ? 1000 : 1));
    return isNaN(date.getTime()) ? '—' : date.toLocaleString('zh-CN', { hour12: false });
  };
  const pill = (cls, title) => `<span class="pill ${cls}">${esc(title)}</span>`;
  const badge = a => pill(...(statuses.get(a?.status) || statuses.get('unchecked')));
  function evidenceUrl(url) {
    if (typeof url !== 'string' || !/^https?:\/\//i.test(url.trim())) return '';
    try {
      const u = new URL(url.trim());
      return u.username || u.password ? '' : u.href;
    } catch { return ''; }
  }
  function evidence(url) {
    const href = evidenceUrl(url);
    return href ? ` <button class="chip-copy" data-lb="evidence" data-url="${esc(href)}">查看证据</button> <button class="chip-copy" data-copy="${esc(href)}">复制链接</button>` : '';
  }
  function preview(url) {
    const href = evidenceUrl(url);
    if (!href) return '<p class="lb-note">没有可用的证据链接</p>';
    return `<div class="lb-evidence"><div class="lb-address"><input class="input mono lb-url" readonly aria-label="证据链接" value="${esc(href)}"><button class="chip-copy" data-copy="${esc(href)}">复制证据链接</button></div><p class="lb-note lb-progress">正在加载证据图片…</p><img alt="封禁证据" class="lb-image hidden" referrerpolicy="no-referrer"></div>`;
  }
  function closeZoom() {
    visible($('zoomImage'),false);
    $('zoomImage').querySelector('img').removeAttribute('src');
  }
  $('zoomImage').addEventListener('click',closeZoom);
  function loadPreview() {
    const img = $('modalBody').querySelector('.lb-image');
    if (!img) return;
    const box = img.parentElement, status = box.querySelector('.lb-progress');
    const url = new URL(box.querySelector('.lb-url').value);
    let timer;
    let finished = false;
    const stop = () => {
      clearTimeout(timer);
      img.onload = img.onerror = null;
      if (!finished) img.removeAttribute('src');
    };
    setModalCleanup(() => { stop(); closeZoom(); img.removeAttribute('src'); });
    img.title = '点击放大';
    img.addEventListener('click', () => {
      if (img.classList.contains('hidden')) return;
      $('zoomImage').querySelector('img').src = img.src;
      visible($('zoomImage'),true);
      $('zoomImage').focus();
    });
    const fail = () => {
      if (finished) return;
      stop(); finished = true;
      status.textContent = '无法预览：请复制链接，在浏览器中查看原始证据。';
    };
    if (url.protocol !== 'https:' || /^(localhost$|127\.|10\.|192\.168\.|169\.254\.|172\.(1[6-9]|2\d|3[01])\.|0\.|\[)/i.test(url.hostname)) return fail();
    img.onload = () => { finished = true; stop(); status.remove(); visible(img,true); };
    img.onerror = fail;
    timer = setTimeout(fail, 12000);
    img.src = url.href;
  }
  function summary(a) {
    if (!a) return '';
    const fields = [a.reason, a.identifier, a.checkedAt && '检测于 ' + asTime(a.checkedAt)].filter(Boolean);
    return fields.length || a.evidence ? `<div class="lb-note">${esc(fields.join(' · '))}${evidence(a.evidence)}</div>` : '';
  }
  function button(action, title, data = {}, style = 'dark') {
    const attrs = Object.entries(data).filter(([,v]) => v != null).map(([k,v]) => `data-${k}="${esc(v)}"`).join(' ');
    return `<button class="btn mini ${style}" data-lb="${action}" ${attrs}>${title}</button>`;
  }
  const ready = a => a.configured && a.auth !== 'invalid' && a.auth !== 'missing';
  function submitButton(identifier, reason) {
    return ready(latest()) && latest().canSubmit && identifier ? button('submit', '提交联盟', {identifier, reason}, 'danger') : '';
  }
  function checkButton(license) {
    return ready(latest()) && license ? button('check', '联盟复查', {license}, 'detail-btn') : '';
  }
  function profile(p) {
    return `<div class="lb-note">${badge(p.alliance)}${summary(p.alliance)}</div><div class="actions">${checkButton(p.license)}${submitButton(p.license)}</div>`;
  }
  function options(p) {
    const data = {license:p.license, name:p.name, app:p.applicationId};
    return button('allow', '仅本次放行', data, 'good') +
      (!p.online ? button('deny','拒绝本次',data) : '') + button('block', '本服拉黑', data, 'danger') +
      (p.fault ? checkButton(p.license) : latest().owner ? button('exempt', '长期豁免', data) : '');
  }
  function waitActions(p) {
    if (p.alliance?.status === 'checking') return '<span class="pill warn">复查中，暂不可审核</span>';
    return `${checkButton(p.license)}
      <button class="btn good" data-act="approve" data-license="${esc(p.license)}">通过</button>
      <button class="btn danger" data-act="reject" data-license="${esc(p.license)}" data-name="${esc(p.name)}">拒绝</button>
      <button class="btn dark" data-act="blacklist" data-license="${esc(p.license)}" data-name="${esc(p.name)}">拉黑</button>`;
  }
  function sync(a) {
    const prior = meta;
    meta = a;
    const n = Number(a.reviewCount) || 0;
    text('num-alliance', String(n));
    $('num-alliance').classList.toggle('pending', n > 0);
    visible($('lbAlert'), n > 0);
    text('lbAlert', `联盟待裁决 · ${n}`);
    const [health,tone] = !a.configured || a.auth === 'missing' ? ['密钥未配置','bad'] : a.auth === 'invalid' ? ['联盟认证失败','bad'] : a.retryAt ? ['冷却重试中','warn'] : a.auth === 'pending' ? ['正在连接联盟','warn'] : a.available === true ? ['联盟服务正常','good'] : a.lastError || a.lastCheck ? ['联盟服务异常','bad'] : ['等待同步','warn'];
    for (const id of ['lbHealth','railHealth','homeHealth']) {
      text(id, health);
      $(id).className = 'health ' + tone;
      $(id).title = a.lastError || '';
    }
    const error = tone === 'good' ? '' : a.lastError || (tone === 'bad' ? '请检查服务端的联盟密钥。' : '');
    text('homeError',error);
    visible($('homeError'),!!error);
    text('num-global',String(a.total_bans ?? '—'));
    text('lbTotal', '全网封禁 ' + (a.total_bans == null ? '—' : a.total_bans));
    text('lbWhen', a.lastStats ? '统计于 ' + asTime(a.lastStats) : '');
    $('homeStats').disabled = $('lbStats').disabled = !a.configured;
    visible($('lbSubmit'), ready(a) && a.canSubmit);
    visible(document.querySelector('[data-view="exemptions"]'), !!a.owner);
    const b = a.batch || {};
    const sig = JSON.stringify(b);
    if (sig !== lastBatch) {
      lastBatch = sig;
      document.querySelectorAll('.lb-batch').forEach(el => { el.textContent = b.total ? `${b.running ? '复查中' : '已复查'} ${b.done || 0}/${b.total} · 命中 ${b.banned || 0} · 异常 ${b.errors || 0}` : ''; });
    }
    document.querySelectorAll('[data-lb="batch"]').forEach(el => {el.disabled = !ready(a) || !!b.running;});
    if (!onPage()) return;
    if (!a.owner && view === 'exemptions') return switchTab('review');
    updateControls();
    const reviewKey = a.reviewKey ?? String(n);
    if (view === 'review' && !loading && reviewKey !== lastReviews) {
      lastReviews = reviewKey;
      load();
    } else if (loaded && ['owner','canSubmit','canUnban','configured','auth'].some(k => a[k] !== prior[k])) renderTable();
  }
  function updateControls() {
    const check = view === 'check';
    $('lbLoad').textContent = loading ? '加载中…' : check ? '查询' : localViews.has(view) || loaded ? '刷新' : '加载记录';
    $('lbLoad').disabled = loading || (!localViews.has(view) && !ready(meta));
    $('lbSearch').placeholder = check ? '输入 license:…、license2:… 或 steam:…' : view === 'list_bans' ? '搜索标识符、原因或来源服务器' : '搜索玩家、标识符或原因';
    visible($('lbFilter'), view === 'my_bans' || view === 'my_unban_requests');
    visible($('lbExempt'), view === 'exemptions' && meta.owner);
  }
  function show(next) {
    ++serial;
    view = next;
    rows = selected = [];
    listTotal = 0;
    loaded = loading = false;
    lastError = '';
    page = 0;
    $('lbSearch').value = $('lbFilter').value = '';
    document.querySelectorAll('[data-view]').forEach(el => el.setAttribute('aria-pressed', String(el.dataset.view === view)));
    updateControls();
    if (view === 'review') lastReviews = meta.reviewKey ?? String(meta.reviewCount || 0);
    if (onPage() && (localViews.has(view) || (view !== 'check' && ready(meta)))) load(); else renderTable();
  }
  function switchPage(tab, next) {
    ++serial;
    if (tab === 'alliance') show(next || 'review');
  }
  function reset() {
    ++modalRequest;
    lastBatch = lastReviews = '';
    show('review');
    sync({});
    $('lbResults').replaceChildren();
    $('modalBody').replaceChildren();
  }
  function message(value, error = false) {
    renderList($('lbResults'), ['message',value,error], () => `<div class="lb-message${error ? ' error' : ''}">${esc(value)}</div>`);
    text('lbCount', '');
    visible($('lbPages'), false);
  }
  async function load() {
    const id = ++serial;
    const query = $('lbSearch').value.trim();
    if (view === 'check' && !query) return message('请先输入标识符');
    const local = localViews.has(view);
    const action = local ? 'alliance_local' : 'alliance_' + view;
    loading = true;
    lastError = '';
    updateControls();
    if (!loaded) message(view === 'check' || local ? '正在读取…' : '正在读取联盟记录，数据较多时可能需要几秒…');
    const r = await post(action, view === 'check' ? {identifier:query} : local ? {view} : {});
    if (id !== serial || !onPage()) return;
    loading = false;
    loaded = !!r?.ok;
    if (!loaded) lastError = errText(r);
    listTotal = 0;
    if (!loaded) rows = [];
    else if (local) rows = list(r.result?.[view]);
    else if (view === 'check') rows = [{...r.result, query}];
    else if (Array.isArray(r.result)) rows = r.result;
    else {
      rows = list(r.result?.items);
      listTotal = Number(r.result?.total) || rows.length;
    }
    page = 0;
    updateControls();
    renderTable();
  }
  function approval(status) {
    const key = String(status).toLowerCase();
    if (['1','approved','active'].includes(key)) return 'approved';
    if (['2','rejected','denied'].includes(key)) return 'rejected';
    return ['pending','0'].includes(key) ? 'pending' : 'unknown';
  }
  function approvalLabel(row) {
    switch (approval(row.status)) {
      case 'approved': return pill('good',view === 'my_bans' ? '已生效' : '已通过');
      case 'rejected': return pill('bad','已驳回');
      case 'pending': return pill('warn','待审核');
      default: return pill('','未知');
    }
  }
  function rowCells(r, index) {
    const player = `<b>${esc(r.name || '—')}</b><span class="cell-sub mono">${esc(r.license)}</span>`;
    const ident = `<span class="mono">${esc(r.identifier || '—')}</span>`;
    const detail = `${esc(r.reason || '—')}${evidence(r.evidence)}`;
    const ops = content => `<div class="actions lb-ops">${content}</div>`;
    switch (view) {
      case 'review': return [player, r.online ? '在服' : '连接中', (r.fault ? pill('warn','故障复核') : badge(r.alliance)) + summary(r.alliance), ops(options(r))];
      case 'intercepts': return [player, `${detail}<span class="cell-sub mono">${esc(r.identifier)}</span>`, esc(r.count), `${esc(asTime(r.firstAt))}<br>${esc(asTime(r.lastAt))}`, esc(r.decision || '—'), ops(checkButton(r.license) + (meta.owner ? button('exempt','长期豁免',{license:r.license}) : ''))];
      case 'exemptions': return [player, esc(r.note), esc(r.by), esc(asTime(r.at)), button('unexempt','撤销豁免',{license:r.license},'danger')];
      case 'my_unban_requests': return [ident + `<span class="cell-sub">#${esc(r.ban_id)}</span>`, esc(r.reason), approvalLabel(r), esc(asTime(r.created_at)), esc(asTime(r.reviewed_at))];
      case 'my_bans': return [ident, detail, approvalLabel(r), esc(asTime(r.created_at)), ops(button('more','详情',{index}) + (Number(r.id) > 0 && ready(meta) && meta.canUnban && approval(r.status) === 'approved' ? button('unban','申请解封',{index},'detail-btn') : ''))];
      default: return [ident, esc(r.reason || '—'), esc(r.sourceServer || '未返回'), esc(asTime(r.created_at)), ops(button('more','详情',{index}) + (evidenceUrl(r.evidence) ? button('evidence','证据',{url:r.evidence},'detail-btn') : ''))];
    }
  }
  function renderTable() {
    if (loading) return;
    if (lastError) return message(lastError, true);
    if (!loaded) return message(!localViews.has(view) && !ready(meta) ? '请先检查联盟密钥与连接状态' : view === 'check' ? '请在上方输入标识符查询' : '尚未加载记录');
    if (view === 'check') {
      const r = rows[0];
      renderList($('lbResults'), ['check',r,meta.canSubmit,ready(meta)], () => `<div class="lb-result">${badge(r)} ${copyChip('查询',r.query)}${summary(r)}<div class="actions">${submitButton(r.query)}${r.status === 'banned' && /^license2?:[a-f0-9]+$/i.test(r.query) ? button('block','加入本服黑名单',{license:r.query,reason:r.reason},'danger') : ''}</div></div>`);
      return;
    }
    const q = $('lbSearch').value.trim().toLowerCase();
    const flag = $('lbFilter').value;
    const matches = rows.filter(r => (!flag || flag === approval(r.status)) && (!q || [r.identifier,r.license,r.name,r.reason,r.note,r.by,r.id,r.ban_id,r.decision,r.sourceServer,r.alliance?.reason,r.alliance?.identifier].join(' ').toLowerCase().includes(q)));
    const pages = Math.max(1, Math.ceil(matches.length / size));
    page = Math.max(0, Math.min(page,pages-1));
    const nextSelected = matches.slice(page*size, page*size+size);
    const head = headers[view].map(label => `<th>${label}</th>`).join('');
    renderList($('lbResults'), [view,page,nextSelected,!!q,!!flag,meta.owner,meta.canSubmit,meta.canUnban,ready(meta)], () => {
      selected = nextSelected;
      const body = selected.map((r,i) => `<tr>${rowCells(r,i).map(c => `<td>${c}</td>`).join('')}</tr>`).join('');
      return `<table><thead><tr>${head}</tr></thead><tbody>${body || `<tr><td class="empty-row" colspan="${headers[view].length}">${q || flag ? '没有匹配的记录' : view === 'review' ? '暂无待裁决的玩家' : '暂无记录'}</td></tr>`}</tbody></table>`;
    });
    const more = listTotal > rows.length ? `（共 ${listTotal} 条，仅显示 ${rows.length} 条）` : '';
    text('lbCount', `${matches.length} / ${rows.length} 条${more}`);
    visible($('lbPages'), pages > 1);
    text('lbPage', `${page+1} / ${pages}`);
    $('lbPrev').disabled = page === 0;
    $('lbNext').disabled = page === pages-1;
  }
  async function mutate(action, payload, done) {
    const session = generation;
    const r = await doAction(action, payload);
    if (!r || session !== generation) return;
    if (r.ok && done) done();
    if (onPage() && localViews.has(view) && !loading) load();
    if (r.ok && onPage() && ['alliance_submit_ban','alliance_request_unban'].includes(action) && ['my_bans','my_unban_requests'].includes(view)) show(view);
  }
  function reasonField(preset = '', required = true) {
    return `<label class="field-label">理由${required ? '（必填）' : ''}<textarea class="textarea" id="lbReason" maxlength="500" rows="3" ${required ? 'required' : ''}>${esc(preset)}</textarea></label>`;
  }
  function evidenceField(required) {
    return `<label id="lbEvidenceField" class="field-label${required ? '' : ' hidden'}">证据链接（HTTPS）<input class="input" id="lbEvidence" type="url" maxlength="1500" pattern="https://.+" ${required ? 'required' : ''} placeholder="https://…" /></label>`;
  }
  function form(title, html, okText, onOk) {
    openModal({title, bodyHtml:`<form class="lb-form">${html}</form>`, okText, onOk});
    const el = $('modalBody').querySelector('form');
    el.addEventListener('submit', e => { e.preventDefault(); $('modalOk').click(); });
    el.addEventListener('input', e => e.target.setCustomValidity(''));
    el.addEventListener('change', () => {
      const scope = el.querySelector('input[name=lbScope]:checked');
      if (scope) {
        const both = scope.value === 'both';
        visible($('lbEvidenceField'), both);
        $('lbEvidence').required = $('lbReason').required = both;
        $('lbEvidence').disabled = !both;
        $('modalOk').textContent = both ? '下一步' : '确认拉黑';
      }
    });
  }
  function confirmSubmit(payload, done) {
    const local = !!payload.submitAlliance;
    const title = local ? '确认本服拉黑并提交联盟？' : '确认向联盟提交封禁？';
    const note = local ? '本服封禁立即生效，即使联盟提交失败也会保留。' : '仅提交联盟申请，不变更本服黑名单。';
    openModal({title, bodyHtml:`<p class="modal-text">${note}联盟审核通过后才会全网生效。</p><div class="lb-note">标识符：${esc(payload.identifier || payload.license)}<br>理由：${esc(payload.reason)}<br>证据：${esc(payload.evidence)}</div>`,okText:'确认提交',onOk:() => mutate(local ? 'blacklist_add' : 'alliance_submit_ban', payload, done)});
  }
  function blacklist({license, name, reason, applicationId}, done) {
    const meta = latest();
    const unavailable = !state?.alliance ? '权限信息尚未加载，请稍后重新打开。'
      : !ready(meta) ? '联盟密钥未配置或认证失败，请检查服务端配置。'
      : !meta.canSubmit ? '当前账号没有联盟封禁提交权限，请联系服主授权。' : '';
    const scope = `<div class="field-label">封禁范围</div><div class="scope" role="radiogroup" aria-label="封禁范围">
      <label><input type="radio" name="lbScope" value="local" checked /> 仅本服</label>
      <label ${unavailable ? 'style="color:var(--muted);cursor:not-allowed"' : ''}><input type="radio" name="lbScope" value="both" ${unavailable ? 'disabled' : ''} /> 本服 + 提交联盟封禁申请</label>
      </div>${unavailable ? `<span class="lb-note">${unavailable}</span>` : ''}${evidenceField(false)}`;
    form('加入本服黑名单', `<b>${esc(name || '本服封禁')}</b><span class="mono">${esc(license)}</span>${reasonField(reason,false)}${scope}<p class="lb-note">本服拉黑会立即拦截或踢出该玩家。</p>`, '确认拉黑', () => {
      const payload = {license, name, applicationId, reason:$('lbReason').value.trim()};
      if (!unavailable && document.querySelector('[name=lbScope]:checked')?.value === 'both') {
        confirmSubmit({...payload,submitAlliance:true,evidence:$('lbEvidence').value.trim()}, done);
      } else mutate('blacklist_add',payload,done);
    });
  }
  function submit({identifier,reason}) {
    if (!latest().canSubmit || !ready(latest())) return;
    form('提交联盟封禁',`<label class="field-label">完整标识符<input class="input" id="lbIdentifier" required maxlength="100" value="${esc(identifier)}" placeholder="license:…、license2:… 或 steam:…" /></label>${reasonField(reason)}${evidenceField(true)}`,'下一步',()=>confirmSubmit({identifier:$('lbIdentifier').value.trim(),reason:$('lbReason').value.trim(),evidence:$('lbEvidence').value.trim()}));
  }
  async function recheck(license) {
    const token = ++modalRequest;
    openModal({title:'联盟复查',bodyHtml:'<p id="lbChecking" class="lb-note">正在复查…</p>'});
    const r = await post('alliance_check',{license});
    if (token !== modalRequest || !panelOpen) return;
    if ($('lbChecking') && !$('modal').classList.contains('hidden')) {
      const a = r.result;
      $('modalBody').innerHTML = r.ok ? `${badge(a)} ${copyChip('License',license)}${summary(a)}<div class="actions">${submitButton(license)}${a.status === 'banned' ? button('review','查看待裁决') : ''}</div>` : `<p class="lb-note">${esc(errText(r))}</p>`;
    }
    refresh();
  }
  function handle(btn) {
    const {lb, license, name, reason, app, index} = btn.dataset;
    const record = selected[Number(index)];
    const applicationId = app ? Number(app) : undefined;
    switch (lb) {
      case 'review':
        if (!$('modal').classList.contains('hidden')) closeModal();
        switchTab('review'); break;
      case 'stats': mutate('alliance_stats',{}); break;
      case 'batch': confirmModal('批量复查', '向联盟逐一查询当前在线玩家。命中后转人工裁决，不自动拉黑。', () => mutate('alliance_batch',{})); break;
      case 'check': recheck(license); break;
      case 'allow': confirmModal('仅本次放行', `确认仅放行 ${name || license} 的本次联盟核查？${state?.whitelistEnabled ? '本服白名单审核仍然有效。' : ''}下次进服仍检查联盟记录。`, () => mutate('alliance_allow',{license,applicationId})); break;
      case 'deny': confirmModal('拒绝本次连接', `确认断开 ${name || license} 的本次连接？不会加入本服黑名单。`, () => mutate('alliance_deny',{license,applicationId})); break;
      case 'block': blacklist({license,name,reason,applicationId}); break;
      case 'submit': submit(btn.dataset); break;
      case 'exempt':
        if (!latest().owner) break;
        form('本服长期豁免',`<label class="field-label">许可证码<input required id="lbLicense" class="input" placeholder="license:…" value="${esc(license)}" ${license ? 'readonly' : ''} /></label>${reasonField()}<p class="lb-note">仅豁免联盟拦截，不解除本服黑名单。${state?.whitelistEnabled ? '未过白的玩家仍需本服审核。' : ''}</p>`,'确认豁免',()=>mutate('alliance_exempt',{license:$('lbLicense').value.trim(),note:$('lbReason').value.trim()})); break;
      case 'unexempt': if (latest().owner) confirmModal('撤销豁免',`确认恢复对 ${license} 的联盟检查？`,()=>mutate('alliance_unexempt',{license})); break;
      case 'unban':
        if (!record || !latest().canUnban || !ready(latest())) break;
        form('申请联盟解封',`<b>#${esc(record.id)} · ${esc(record.identifier)}</b><p class="lb-note">原原因：${esc(record.reason)}</p>${reasonField()}<p class="lb-note">提交后需等待联盟审核，本服黑名单不受影响。</p>`,'提交解封申请',()=>mutate('alliance_request_unban',{ban_id:record.id,reason:$('lbReason').value.trim()})); break;
      case 'evidence':
        openModal({title:'封禁证据',bodyHtml:preview(btn.dataset.url)});
        loadPreview(); break;
      case 'more':
        if (!record) break;
        openModal({title:'封禁详情',bodyHtml:`${copyChip('标识符',record.identifier)}<p class="lb-note">封禁原因：${esc(record.reason || '—')}</p><p class="lb-note">来源服务器：${esc(record.sourceServer || '未返回')}</p><p class="lb-note">编号：${esc(record.id || '—')}　提交：${esc(asTime(record.created_at))}</p>${preview(record.evidence)}`});
        loadPreview(); break;
      case 'load': load(); break;
      case 'prev': --page; renderTable(); break;
      case 'next': ++page; renderTable(); break;
    }
  }
  document.addEventListener('click', e => {
    if (!panelOpen) return;
    const btn = e.target.closest('[data-lb]');
    if (btn && !btn.disabled) handle(btn);
  });
  $('lbSearch').addEventListener('input', () => {
    if (view === 'check') {
      ++serial; loaded = loading = false; lastError = ''; rows = []; updateControls();
    }
    page = 0; renderTable();
  });
  $('lbSearch').addEventListener('keydown', e => { if (e.key === 'Enter' && !e.isComposing && !$('lbLoad').disabled) $('lbLoad').click(); });
  $('lbFilter').addEventListener('change', () => { page = 0; renderTable(); });
  return {sync, switchTab:switchPage, reset, badge, waitActions, summary, checkButton, submitButton, profile, blacklist, asTime, closeZoom};
})();
