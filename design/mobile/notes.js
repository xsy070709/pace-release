window.paceNotes = function (host, api) {
  const s = (api.store.notes ??= {
    docs: [
      {
        title: '评审记录',
        f: 0,
        rows: [
          { t: '优先测试单手排日程。先看这周的空档，再决定哪天开会。' },
          { t: '下一步', k: 'h' },
          { t: '整理访谈记录', k: 'c', ok: true },
          { t: '补一版周视图', k: 'c' },
          { t: '约小林试用', k: 'c' },
        ],
      },
      {
        title: '周末采购',
        f: 1,
        rows: [
          { t: '咖啡豆', k: 'c' },
          { t: '燕麦奶', k: 'c' },
        ],
      },
    ],
    i: 0,
    a: 3,
  });
  const icons = {
    menu: 'M3 5h18M3 12h18M3 19h18',
    new: 'M5 12h14M12 5v14',
    day: 'M9 5l7 7-7 7',
    c: 'M9 12l2 2 5-5M3 7q0-4 4-4h10q4 0 4 4v10q0 4-4 4H7q-4 0-4-4Z',
    h: 'M3 5v14M13 5v14M3 12h10M17 12l3-2v9',
    u: 'M7 6h14M7 12h14M7 18h14M3 6h.1M3 12h.1M3 18h.1',
    pic: 'M3 5q0-2 2-2h14q2 0 2 2v14q0 2-2 2H5q-2 0-2-2ZM3 17l6-6 5 5 3-3 4 4M16 8a1 1 0 1 0 0 .1',
    mic: 'M9 5a3 3 0 0 1 6 0v6a3 3 0 0 1-6 0ZM5 10a7 7 0 0 0 14 0M12 17v5',
    project: 'M2 7q0-3 3-3h5l3 3h7q2 0 2 2v9q0 2-2 2H4q-2 0-2-2Z',
    plan: 'M3 5h18v16H3ZM7 3v4M17 3v4M3 10h18M9 15h6M12 12v6',
    more: 'M5 12h.6m6-.1h.6m6 .1h.6',
  };
  const folders = ['工作', '生活', '随手记'],
    root = document.createElement('div');
  root.className = 'pNotes';
  host.replaceChildren(root);
  const $ = (q) => root.querySelector(q),
    esc = (t) => String(t).replaceAll('&', '&amp;').replaceAll('<', '&lt;');
  function btn(k, text = '', label = text, icon = k, state = '') {
    return `<button type="button" data-pn="${k}" aria-label="${label}" ${state}>${icons[icon] ? `<svg aria-hidden="true" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="${icon === 'more' ? 3 : 1.8}" stroke-linecap="round" stroke-linejoin="round"><path d="${icons[icon]}"/></svg>` : ''}${text}</button>`;
  }
  let d, r;
  function band() {
    const a = String(api.slot)
      .match(/[0-9]{1,2}:[0-9]{2}/g)
      ?.map((x) => +x.split(':')[0] + Number(x.slice(-2)) / 60);
    return a && a[0] >= 6 && a[1] <= 22 && a[1] > a[0]
      ? `<i style="--pnLeft:${(a[0] - 6) * 6.25}%;--pnWidth:${(a[1] - a[0]) * 6.25}%"></i>`
      : '';
  }
  function size(el) {
    if (!CSS.supports('field-sizing', 'content') && el.offsetWidth) {
      el.style.height = 'auto';
      el.style.height = el.scrollHeight + 'px';
    }
  }
  function media(x, zoom = false) {
    const t = x.tag;
    return `<${t} src="${x.src}" ${zoom && t != 'img' ? 'controls' : ''} aria-label="附件">${t == 'img' ? '' : `</${t}>`}`;
  }
  function draw(focus, pos) {
    const y = $('.pnBody')?.scrollTop || 0;
    d = s.docs[s.i];
    r = d.rows;
    root.innerHTML = `<div class="pnTop">${btn('menu', '', '文件夹')}<strong>笔记</strong>${btn('menu2', folders[d.f])}${btn('new', '', '新建笔记')}${btn('done', '完成')}</div>
 <button class="pnDay" data-pn="day"><span><b>${esc(api.day.split(' ')[0])}</b>${esc(api.day.split(' ')[1] || '')}</span><span><b>${esc(api.title)}</b>${esc(api.slot)}</span><svg viewBox="0 0 24 24" stroke="currentColor" fill="none" stroke-width="2"><path d="${icons.day}"/></svg>${band()}</button>
 <div class="pnBody"><textarea class="pnTitle" data-i="-1" rows="1" placeholder="标题" aria-label="笔记标题">${esc(d.title)}</textarea>
 ${r
   .map((x, i) =>
     x.tag
       ? `<button data-pn="zoom${i}" class="pnMedia" aria-label="打开附件">${x.tag == 'audio' ? '音频' : media(x)}</button>`
       : `<div class="pnRow" data-kind="${x.k || 'p'}">
 ${x.k == 'c' ? `<input type="checkbox" aria-label="标为完成" data-ok="${i}" ${x.ok ? 'checked' : ''}>` : ''}
 <textarea rows="1" data-i="${i}" aria-label="第${i + 1}行" placeholder="${x.k == 'c' ? '待办' : '记录想法…'}">${esc(x.t)}</textarea>
 ${x.k == 'c' ? btn('line' + i, '', '安排这项待办', 'more') : ''}</div>`,
   )
   .join('')}</div>
 <div class="pnActions">${btn('project', '移入项目')}${btn('plan', '加入日程')}</div>
 <div class="pnBar">${Object.entries({
   h: '标题',
   u: '列表',
   c: '待办',
   pic: '添加照片或视频',
   mic: '插入音频',
 })
   .map(([k, v]) => btn(k, '', v))
   .join('')}</div>
 <input type="file" hidden>`;
    root.querySelectorAll('textarea').forEach(size);
    $('.pnBody').scrollTop = y;
    mark();
    if (focus != null) {
      const el = $('[data-i="' + focus + '"]');
      el.focus();
      pos ??= el.value.length;
      el.setSelectionRange(pos, pos);
    }
  }
  function mark() {
    root
      .querySelectorAll('.pnRow')
      .forEach((e) =>
        e.toggleAttribute('data-active', +e.querySelector('textarea').dataset.i === s.a),
      );
    $('.pnActions').style.display = r[s.a]?.t?.trim() ? 'flex' : 'none';
    root
      .querySelectorAll('.pnBar button')
      .forEach((b) => b.setAttribute('aria-pressed', b.dataset.pn === r[s.a]?.k));
  }
  function leave() {
    if (!d.title.trim() && !r.some((x) => x.src || x.t.trim())) {
      s.docs.splice(s.i, 1);
      s.i = 0;
      s.a = 0;
    }
    if (!s.docs.length) s.docs.push({ f: d.f, title: '', rows: [{ t: '' }] });
  }
  function drawer(f) {
    $('.pnShade')?.remove();
    root.insertAdjacentHTML(
      'beforeend',
      `<div class="pnShade"><div class="pnDrawer"><h3>文件夹</h3>
 ${folders.map((name, i) => btn('folder' + i, name, name, 'project', f === i ? 'aria-current="true"' : '')).join('')}
 <hr>${s.docs.map((n, i) => (n.f === f ? btn('doc' + i, esc(n.title || n.rows.find((x) => x.t)?.t || '无标题'), '打开笔记', '', i === s.i ? 'aria-current="true"' : '') : '')).join('')}
 ${btn('add' + f, '新建笔记', '新建笔记', 'new')}${d.f === f ? '' : btn('move' + f, '将当前笔记移入此处')}</div></div>`,
    );
  }
  root.onfocusin = (e) => {
    if (e.target.matches('textarea')) {
      s.a = +e.target.dataset.i;
      mark();
    }
  };
  root.oninput = (e) => {
    const el = e.target,
      i = +el.dataset.i;
    if (el.dataset.ok != null) {
      s.a = +el.dataset.ok;
      r[s.a].ok = el.checked;
      return mark();
    }
    if (!el.matches('textarea')) return;
    size(el);
    const [first, ...rest] = el.value.split(String.fromCharCode(10));
    if (i < 0) d.title = first;
    else r[i].t = first;
    if (!rest.length) return mark();
    const k = i >= 0 && r[i].k !== 'h' ? r[i].k : '';
    r.splice(i + 1, 0, ...rest.map((t) => ({ t, k })));
    draw(
      (s.a = i + rest.length),
      el.selectionStart - el.value.lastIndexOf(String.fromCharCode(10)) - 1,
    );
  };
  root.onkeydown = (e) => {
    if (e.key === 'Escape' && $('.pnShade')) {
      e.stopPropagation();
      return $('.pnShade').remove();
    }
    if (e.isComposing || !e.target.matches('textarea')) return;
    const i = +e.target.dataset.i;
    if (i < 0 && e.key === 'Enter') {
      e.preventDefault();
      draw(0, 0);
    } else if (i >= 0 && !r[i].t) {
      if (r[i].k && ['Enter', 'Backspace'].includes(e.key)) {
        e.preventDefault();
        r[i].k = '';
        draw(i);
      } else if (e.key === 'Backspace' && i > 0 && !r[i - 1].tag) {
        e.preventDefault();
        r.splice(i, 1);
        draw((s.a = i - 1));
      }
    }
  };
  root.onclick = (e) => {
    const k = e.target.closest('button')?.dataset.pn;
    if (e.target.matches('.pnShade') || k === 'close') return $('.pnShade').remove();
    if (!k) return;
    const j = +k.replace(/\D/g, ''),
      i = Math.max(0, s.a);
    if (k === 'menu' || k === 'menu2') return drawer(d.f);
    if (k.startsWith('folder')) return drawer(j);
    if (k.startsWith('move')) {
      d.f = j;
      return draw();
    }
    if (k.startsWith('doc')) {
      if (j !== s.i) {
        const n = s.docs[j];
        leave();
        s.i = s.docs.indexOf(n);
        s.a = 0;
      }
      return draw();
    }
    if (k === 'new' || k.startsWith('add')) {
      leave();
      s.docs.unshift({ title: '', f: k === 'new' ? d.f : j, rows: [{ t: '' }] });
      s.i = 0;
      draw(-1);
      $('.pnBody').scrollTop = 0;
      return;
    }
    if (k === 'done' || k === 'day') {
      return k === 'day' ? api.toDay() : api.back();
    }
    if (k === 'plan' || k === 'project') return api.toTask(r[i].t, k === 'plan');
    if (k.startsWith('line')) {
      s.a = j;
      mark();
      return $('[data-i="' + j + '"]').focus();
    }
    if (k.startsWith('zoom'))
      return root.insertAdjacentHTML(
        'beforeend',
        `<div class="pnShade pnZoom">${media(r[j], true)}<div>${btn('remove' + j, '移除附件')}${btn('close', '关闭')}</div></div>`,
      );
    if (k.startsWith('remove')) {
      URL.revokeObjectURL(r[j].src);
      r.splice(j, 1);
      s.a = j - 1;
      return draw();
    }
    if (k === 'pic' || k === 'mic') {
      const file = $('input[type=file]');
      file.accept = k === 'pic' ? 'image/*,video/*' : 'audio/*';
      file.onchange = () => {
        const f = file.files[0];
        if (!f) return;
        const tag = { image: 'img', video: 'video', audio: 'audio' }[f.type.split('/')[0]];
        if (!tag) return;
        r.splice(i + 1, 0, { tag, src: URL.createObjectURL(f) }, { t: '' });
        draw((s.a = i + 2));
      };
      return file.click();
    }
    if (['c', 'h', 'u'].includes(k)) {
      r[i].k = r[i].k === k ? '' : k;
      draw(i);
    }
  };
  draw();
};
