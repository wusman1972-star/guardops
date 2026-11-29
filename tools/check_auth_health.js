const https = require('https');

function get(path) {
  return new Promise((resolve, reject) => {
    const options = {
      hostname: 'mfysxqhediepzohzhufp.supabase.co',
      path,
      method: 'GET',
      headers: { 'apikey': 'sb_publishable_s2ZbcCRHYxDdtjTCmPDQ-A_VWY17oEf' }
    };
    const req = https.request(options, res => {
      let d = '';
      res.on('data', c => d += c);
      res.on('end', () => {
        console.log(path, '→ status:', res.statusCode);
        try { console.log(JSON.parse(d)); } catch(e) { console.log(d.slice(0,300)); }
      });
    });
    req.on('error', reject);
    req.end();
  });
}

(async () => {
  await get('/auth/v1/health');
  await get('/auth/v1/settings');
})();
