// Visitor counter. Calls the Azure Function named in <meta name="visitor-api">.
// POST counts this visit (once per browser session); GET just reads the
// number, so refreshing the page doesn't inflate it. If the API isn't
// configured or doesn't answer, the counter stays hidden rather than showing
// an error to every visitor.
(function () {
  var meta = document.querySelector('meta[name="visitor-api"]');
  var api = meta && meta.content.trim();
  if (!api) return;

  var KEY = 'visit-counted';
  var counted = false;
  try { counted = sessionStorage.getItem(KEY) === '1'; } catch (e) { /* private mode */ }

  var controller = new AbortController();
  var timer = setTimeout(function () { controller.abort(); }, 5000);

  fetch(api, { method: counted ? 'GET' : 'POST', signal: controller.signal })
    .then(function (res) {
      if (!res.ok) throw new Error('HTTP ' + res.status);
      return res.json();
    })
    .then(function (data) {
      if (typeof data.count !== 'number') return;
      try { sessionStorage.setItem(KEY, '1'); } catch (e) { /* ignore */ }
      document.getElementById('visit-count').textContent = data.count.toLocaleString('en-US');
      document.getElementById('visits').hidden = false;
    })
    .catch(function () { /* stay hidden */ })
    .finally(function () { clearTimeout(timer); });
})();
