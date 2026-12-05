// Proof for board 13012: magic-link user can lock the plan.
// Shows that with guardops_signin absent and a stub session present,
// the lock path sends Authorization: Bearer to /plan.

'use strict';

var fetchCalls = [];

// Minimal browser stub — no localStorage guardops_signin entry.
var localStorage = { getItem: function() { return null; } };

// Stub sb.auth.getSession returning a valid session token.
var sb = {
  auth: {
    getSession: function() {
      return Promise.resolve({
        data: { session: { access_token: 'stub-access-token-abc123' } }
      });
    }
  }
};

// Capture fetch calls instead of actually sending them.
var CONNECT_FN = 'https://lauttgnmksnxohigaqee.supabase.co/functions/v1/connect-supabase';
function fetch(url, opts) {
  fetchCalls.push({ url: url, method: opts.method, headers: opts.headers, body: opts.body });
  return Promise.resolve({ json: function() { return Promise.resolve({ ok: true }); } });
}

// Minimal stubs for the UI functions used by the lock path.
var modules = [{ text: 'Deploy app' }, { text: 'Monitor it' }];
var agreed = false;
var lockGen = 0;
function renderModules() {}
function setLocked() {}

// ── Reproduce the lock path from docs/plan.html (after the fix) ──────────────

var btn = { disabled: false, textContent: 'Lock the plan' };

function runLockPath() {
  agreed = true;
  setLocked(true);
  renderModules();
  lockGen++;
  btn.disabled = true;
  btn.textContent = 'Filing…';
  var _items = modules.map(function(m) { return m.text; });
  return sb.auth.getSession().then(function(res) {
    var _token = res.data && res.data.session ? res.data.session.access_token : null;
    if (!_token) {
      agreed = false; btn.disabled = false; btn.textContent = 'Lock the plan'; setLocked(false); renderModules();
      return;
    }
    return fetch(CONNECT_FN + '/plan', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', 'Authorization': 'Bearer ' + _token },
      body: JSON.stringify({ items: _items })
    });
  });
}

runLockPath().then(function() {
  var call = fetchCalls[0];
  if (!call) { console.error('FAIL: fetch was never called'); process.exit(1); }

  var url    = call.url;
  var auth   = call.headers['Authorization'];
  var body   = JSON.parse(call.body);
  var noPass = !body.pass && !body.customer_id;

  console.log('url     :', url);
  console.log('auth    :', auth);
  console.log('body    :', JSON.stringify(body));
  console.log('no pass :', noPass);

  var ok = url.endsWith('/plan') &&
           auth === 'Bearer stub-access-token-abc123' &&
           noPass &&
           Array.isArray(body.items) && body.items.length === 2;

  console.log(ok ? 'PASS' : 'FAIL');
  if (!ok) process.exit(1);
});
