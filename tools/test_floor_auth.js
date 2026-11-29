const https = require('https');

function trySignIn(label, host, apikey, email, password) {
  return new Promise((resolve) => {
    const payload = JSON.stringify({email, password});
    const options = {
      hostname: host,
      path: '/auth/v1/token?grant_type=password',
      method: 'POST',
      headers: {
        'Content-Type': 'application/json',
        'Content-Length': Buffer.byteLength(payload),
        'apikey': apikey
      }
    };
    const req = https.request(options, res => {
      let d = '';
      res.on('data', c => d += c);
      res.on('end', () => {
        const body = JSON.parse(d);
        console.log(label, '→ status:', res.statusCode, '| has_token:', !!(body && body.access_token));
        if (!body.access_token) console.log(' body:', JSON.stringify(body));
        resolve({status: res.statusCode, body});
      });
    });
    req.on('error', e => { console.error(label, e.message); resolve(null); });
    req.write(payload);
    req.end();
  });
}

// Test floor project with nonexistent user - should get 400 (user not found), not 500
trySignIn(
  'floor-project (expect 400)',
  'lauttgnmksnxohigaqee.supabase.co',
  'sb_publishable_ey_3F41KFw_5xI0NwiEL1Q_r89dUXbe',
  'nobody@example.com',
  'wrongpassword'
);
