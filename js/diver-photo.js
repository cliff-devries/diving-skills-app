// Diver profile photos, shared by every app (migration v99).
// Photos are square JPEGs in the private "diver-photos" bucket, readable by coaches only.
//   DiverPhoto.load()                     fetch which divers have photos + signed links (call once per page)
//   DiverPhoto.html(profileId, name, px)  rounded-square avatar HTML (photo, or initials if none)
//   html(..., { add: true })              also shows a tap-to-add camera badge while there is no photo
//   DiverPhoto.choose(profileId)          pick or take a photo on the phone, crop, upload
//   DiverPhoto.remove(profileId)          delete the photo
// Anything rendered with html() is updated in place when photos load or change.
const DiverPhoto = (() => {
  const BUCKET = 'diver-photos';
  const SIZE = 320;
  const TTL = 6 * 60 * 60;
  const map = {};
  const urls = {};
  let loading = null;

  const esc = s => String(s == null ? '' : s).replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));

  function addStyle() {
    if (document.getElementById('dp-style')) return;
    const st = document.createElement('style');
    st.id = 'dp-style';
    st.textContent = `
      .dp-ava { position: relative; display: inline-block; flex: none; width: var(--dp, 40px); height: var(--dp, 40px); vertical-align: middle; }
      .dp-ava img, .dp-ava .dp-ini { width: 100%; height: 100%; border-radius: 22%; display: block; border: 1px solid var(--border, #2e2e2e); box-sizing: border-box; }
      .dp-ava img { object-fit: cover; background: var(--bg-surface-2, #242424); }
      .dp-ava .dp-ini { display: grid; place-items: center; background: var(--bg-surface-2, #242424); color: var(--text-secondary, #a0a0a0); font-weight: 700; font-size: calc(var(--dp, 40px) * 0.38); letter-spacing: 0.5px; user-select: none; }
      .dp-ava .dp-add { position: absolute; right: -5px; bottom: -5px; width: 24px; height: 24px; padding: 0; border-radius: 50%; border: 2px solid var(--bg-surface, #1a1a1a); background: var(--dp-accent, var(--accent, #2196F3)); color: #fff; font-size: 11px; line-height: 1; display: grid; place-items: center; cursor: pointer; }
    `;
    document.head.appendChild(st);
  }

  function initials(name) {
    const w = String(name || '').replace(/\(.*?\)/g, ' ').trim().split(/\s+/).filter(Boolean);
    if (!w.length) return '?';
    const a = w[0][0] || '', b = w.length > 1 ? (w[w.length - 1][0] || '') : '';
    return (a + b).toUpperCase();
  }

  function has(id) { return !!(urls[id] && urls[id].url); }

  function inner(id, name, add) {
    const body = has(id)
      ? `<img src="${esc(urls[id].url)}" alt="" loading="lazy" decoding="async" onerror="DiverPhoto.broken(this)">`
      : `<span class="dp-ini">${esc(initials(name))}</span>`;
    const badge = add && id && !has(id)
      ? `<button type="button" class="dp-add" aria-label="Add photo for ${esc(name)}" title="Add photo">📷</button>` : '';
    return body + badge;
  }

  function html(id, name, px, opts) {
    addStyle();
    const add = !!(opts && opts.add);
    return `<span class="dp-ava" data-dp="${esc(id || '')}" data-name="${esc(name)}" data-add="${add ? 1 : 0}" style="--dp:${px || 40}px">${inner(id, name, add)}</span>`;
  }

  function refreshDom(onlyId) {
    document.querySelectorAll('.dp-ava[data-dp]').forEach(el => {
      const id = el.dataset.dp;
      if (onlyId && id !== onlyId) return;
      el.innerHTML = inner(id, el.dataset.name, el.dataset.add === '1');
    });
  }

  function broken(img) {
    const el = img.closest('.dp-ava');
    if (!el) return;
    delete urls[el.dataset.dp];
    el.innerHTML = inner(el.dataset.dp, el.dataset.name, el.dataset.add === '1');
  }

  async function sign(ids) {
    const sb = SupabaseDB.db;
    for (let i = 0; i < ids.length; i += 100) {
      const chunk = ids.slice(i, i + 100);
      const { data, error } = await sb.storage.from(BUCKET).createSignedUrls(chunk.map(id => map[id].path), TTL);
      if (error || !data) return;
      const byPath = {};
      data.forEach(r => { if (r && r.signedUrl) byPath[r.path] = r.signedUrl; });
      chunk.forEach(id => {
        const u = byPath[map[id].path];
        if (u) urls[id] = { url: u, v: map[id].v, at: Date.now() };
      });
    }
  }

  function load(force) {
    if (loading && !force) return loading;
    loading = (async () => {
      try {
        const m = await SupabaseDB.diverPhotoMap();
        Object.keys(map).forEach(id => { if (!m[id]) { delete map[id]; delete urls[id]; } });
        Object.assign(map, m);
        const stale = Object.keys(map).filter(id => {
          const u = urls[id];
          return !u || u.v !== map[id].v || Date.now() - u.at > TTL * 800;
        });
        await sign(stale);
      } catch (err) {
        console.warn('[DiverPhoto] load failed', err);
      }
      refreshDom();
    })();
    return loading;
  }

  async function loadImage(file) {
    if (window.createImageBitmap) {
      try { return await createImageBitmap(file, { imageOrientation: 'from-image' }); } catch (e) { /* fall through */ }
    }
    return new Promise((resolve, reject) => {
      const u = URL.createObjectURL(file);
      const img = new Image();
      img.onload = () => { URL.revokeObjectURL(u); resolve(img); };
      img.onerror = () => { URL.revokeObjectURL(u); reject(new Error('That photo could not be read. Try a JPEG or PNG.')); };
      img.src = u;
    });
  }

  // Centre crop to a square (portrait shots start nearer the top so heads stay in), 320px JPEG.
  async function toSquareJpeg(file) {
    const img = await loadImage(file);
    const w = img.width, h = img.height, side = Math.min(w, h);
    const sx = (w - side) / 2;
    const sy = h > w ? (h - side) * 0.2 : (h - side) / 2;
    const canvas = document.createElement('canvas');
    canvas.width = canvas.height = SIZE;
    const ctx = canvas.getContext('2d');
    ctx.imageSmoothingQuality = 'high';
    ctx.drawImage(img, sx, sy, side, side, 0, 0, SIZE, SIZE);
    if (img.close) img.close();
    const blob = await new Promise(res => canvas.toBlob(res, 'image/jpeg', 0.82));
    if (!blob) throw new Error('That photo could not be processed.');
    return blob;
  }

  function friendly(err) {
    const m = String((err && err.message) || err || '');
    if (/bucket not found|not found/i.test(m) && /bucket/i.test(m)) return 'Photos are not set up yet. Run migration v99 in Supabase first.';
    if (/set_diver_photo|photo_path/i.test(m)) return 'Photos are not set up yet. Run migration v99 in Supabase first.';
    if (/row-level security|policy|not authorized|unauthorized/i.test(m)) return 'Only coaches can add diver photos.';
    return m || 'The photo could not be saved.';
  }

  async function upload(id, file) {
    const blob = await toSquareJpeg(file);
    const path = id + '.jpg';
    const { error } = await SupabaseDB.db.storage.from(BUCKET).upload(path, blob, { upsert: true, contentType: 'image/jpeg', cacheControl: '3600' });
    if (error) throw new Error(error.message);
    await SupabaseDB.setDiverPhoto(id, path);
    map[id] = { path, v: new Date().toISOString() };
    await sign([id]);
    refreshDom(id);
  }

  // Opens the phone's camera / photo library. Must be called straight from a tap.
  function choose(id) {
    return new Promise(resolve => {
      if (!id) { DiverPhoto.notify('Add the diver\'s first name first, then add the photo.', 'error'); resolve(false); return; }
      const input = document.createElement('input');
      input.type = 'file';
      input.accept = 'image/*';
      input.style.display = 'none';
      document.body.appendChild(input);
      let settled = false;
      const done = ok => { if (settled) return; settled = true; input.remove(); resolve(ok); };
      input.addEventListener('change', async () => {
        const file = input.files && input.files[0];
        if (!file) { done(false); return; }
        DiverPhoto.notify('Saving photo…', 'info');
        try {
          await upload(id, file);
          DiverPhoto.notify('Photo saved', 'success');
          done(true);
        } catch (err) {
          DiverPhoto.notify(friendly(err), 'error');
          done(false);
        }
      });
      input.addEventListener('cancel', () => done(false));
      input.click();
    });
  }

  async function remove(id) {
    try {
      if (map[id]) await SupabaseDB.db.storage.from(BUCKET).remove([map[id].path]);
      await SupabaseDB.setDiverPhoto(id, null);
      delete map[id];
      delete urls[id];
      refreshDom(id);
      DiverPhoto.notify('Photo removed', 'success');
      return true;
    } catch (err) {
      DiverPhoto.notify(friendly(err), 'error');
      return false;
    }
  }

  document.addEventListener('click', e => {
    const b = e.target.closest && e.target.closest('.dp-add');
    if (!b) return;
    e.preventDefault();
    e.stopPropagation();
    const el = b.closest('.dp-ava');
    if (el) choose(el.dataset.dp);
  }, true);

  return {
    html, load, choose, remove, has, refreshDom, broken, initials,
    url: id => (has(id) ? urls[id].url : ''),
    notify(msg, type) {
      if (window.App && App.showToast) App.showToast(msg, type === 'error' ? 'error' : undefined);
      else console.log('[DiverPhoto]', msg);
    },
  };
})();
