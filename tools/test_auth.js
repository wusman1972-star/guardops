const https = require('https');
const fs = require('fs');
const lines = fs.readFileSync('C:\\Users\\T480\\Desktop\\first_signin.txt','utf8').split('\n');
let email='',password='';
for(const l of lines){
  if(l.startsWith('Email:'))email=l.replace('Email:','').trim();
  if(l.startsWith('Password:'))password=l.replace('Password:','').trim();
}
const payload=JSON.stringify({email,password});
const options={
  hostname:'mfysxqhediepzohzhufp.supabase.co',
  path:'/auth/v1/token?grant_type=password',
  method:'POST',
  headers:{
    'Content-Type':'application/json',
    'Content-Length':Buffer.byteLength(payload),
    'apikey':'sb_publishable_s2ZbcCRHYxDdtjTCmPDQ-A_VWY17oEf'
  }
};
const req=https.request(options,res=>{
  let d='';
  res.on('data',c=>d+=c);
  res.on('end',()=>{
    console.log('status:',res.statusCode);
    console.log('body:',d);
  });
});
req.on('error',e=>console.error(e));
req.write(payload);
req.end();
