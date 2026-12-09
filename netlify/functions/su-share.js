// Share link for a Dive Sign-Up activity: /s/<activity id>.
// Text-message and social apps read the Open Graph tags below (they don't run page
// scripts), so the pasted link shows the event's title, date and open spots; people
// are then forwarded straight to the sign-up page.

const EMOJI = { practice: '🤸', competition: '🏆', event: '🎉' };
const esc = s => String(s ?? '').replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;');
const clip = (s, n) => (s.length > n ? s.slice(0, n - 1).trimEnd() + '…' : s);

const page = (code, headers, body) => ({
  statusCode: code,
  headers: { 'Content-Type': 'text/html; charset=utf-8', ...headers },
  body,
});

exports.handler = async (event) => {
  const siteUrl = (process.env.URL || 'https://divedrills.com').replace(/\/+$/, '');
  const origin = event.headers?.host ? `https://${event.headers.host}` : siteUrl;
  // The id comes from the original /s/<id> path (Netlify keeps it on rewrites); the
  // ?id= query is a backup. Search for the UUID itself so stray slashes, tracking
  // params or encoding added by messaging apps can't hide it.
  const haystack = decodeURIComponent([event.path, event.rawUrl, event.queryStringParameters?.id].filter(Boolean).join(' ').replace(/%(?![0-9a-f]{2})/gi, '%25'));
  const id = (haystack.match(/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/i) || [''])[0].toLowerCase();
  const go = id ? `/dive-signup?a=${id}` : '/dive-signup';

  let title = 'Dive Sign-Up';
  let desc = 'Sign up for practices, competitions and events with Upstate Diving. No account needed.';

  const url = process.env.SUPABASE_URL;
  const key = process.env.SUPABASE_SERVICE_ROLE_KEY;
  if (url && key && id) {
    try {
      const base = url.replace(/\/+$/, '') + '/rest/v1';
      const h = { apikey: key, Authorization: `Bearer ${key}` };
      const get = async p => {
        const r = await fetch(base + p, { headers: h, signal: AbortSignal.timeout(4000) });
        if (!r.ok) throw new Error(String(r.status));
        return r.json();
      };
      const [acts, its, sgs] = await Promise.all([
        get(`/su_activities?id=eq.${id}&select=*`),
        get(`/su_items?activity_id=eq.${id}&select=id,spots_needed`),
        get(`/su_signups?activity_id=eq.${id}&select=qty`),
      ]);
      const a = acts[0];
      if (a) {
        title = `${EMOJI[a.kind] || EMOJI.event} ${a.title}`;
        const when = a.date
          ? new Date(a.date + 'T12:00:00Z').toLocaleDateString('en-US', { weekday: 'short', month: 'short', day: 'numeric', timeZone: 'UTC' })
          : '';
        const total = its.reduce((n, i) => n + (i.spots_needed || 0), 0);
        const taken = sgs.reduce((n, s) => n + (s.qty || 1), 0);
        const open = Math.max(0, total - taken);
        const bits = [when, a.time_text, a.location].filter(Boolean).join(' · ');
        const status = total === 0 ? 'Tap to see details and sign up.'
          : open === 0 ? 'All spots are filled.'
          : `${open} spot${open === 1 ? '' : 's'} still open. Tap to sign up!`;
        desc = clip([bits, status].filter(Boolean).join(' — '), 200);
      }
    } catch (e) {
      console.error('su-share lookup failed', e.message);
    }
  }

  const shareUrl = id ? `${origin}/s/${id}` : `${origin}/dive-signup`;
  const html = `<!DOCTYPE html>
<html lang="en"><head><meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0">
<meta name="robots" content="noindex">
<title>${esc(title)}</title>
<meta property="og:type" content="website">
<meta property="og:site_name" content="Upstate Diving — Dive Sign-Up">
<meta property="og:title" content="${esc(title)}">
<meta property="og:description" content="${esc(desc)}">
<meta property="og:url" content="${esc(shareUrl)}">
<meta property="og:image" content="${esc(origin)}/assets/upstate-diving-logo.png">
<meta name="twitter:card" content="summary">
<meta http-equiv="refresh" content="0;url=${esc(go)}">
<style>body{background:#0f0f0f;color:#f0f0f0;font-family:-apple-system,Segoe UI,Roboto,sans-serif;text-align:center;padding:60px 20px}a{color:#00c9a7}</style>
</head><body>
<script>location.replace(${JSON.stringify(go)});</script>
<p>Opening sign-up… <a href="${esc(go)}">Tap here if nothing happens</a></p>
</body></html>`;
  return page(200, { 'Cache-Control': 'public, max-age=60' }, html);
};
