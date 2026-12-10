const SuiteHeader = {
  setUser(el, user) {
    if (!el || !user) return;
    const full  = (user.full_name || user.email || '').trim();
    const first = user.first_name || full.split(/\s+/)[0] || '';
    el.textContent = '';
    for (const [cls, text] of [['ds-full', full], ['ds-first', first]]) {
      const span = document.createElement('span');
      span.className = cls;
      span.textContent = text;
      el.appendChild(span);
    }
  },
  showActiveTab(nav) {
    const tab = nav && nav.querySelector('.active');
    if (!tab) return;
    const t = tab.getBoundingClientRect(), n = nav.getBoundingClientRect();
    if (t.left < n.left || t.right > n.right) nav.scrollLeft += t.left - n.left - (n.width - t.width) / 2;
  },
};
