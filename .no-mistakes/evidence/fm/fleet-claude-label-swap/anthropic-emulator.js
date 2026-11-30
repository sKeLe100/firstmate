// Local stand-in for api.anthropic.com: CONNECT proxy -> local TLS server, synthetic usage per fake token.
const http=require('http'),https=require('https'),net=require('net'),fs=require('fs'),d=__dirname;
const acct={'Bearer fake-primary':{u:90,r:'2026-12-07T15:00:00Z'},'Bearer fake-secondary':{u:0,r:'2026-12-03T15:00:00Z'}};
const tls=https.createServer({key:fs.readFileSync(d+'/k.pem'),cert:fs.readFileSync(d+'/c.pem')},(q,s)=>{
  const a=acct[q.headers.authorization];
  fs.appendFileSync(d+'/requests.log',`${q.url} ${q.headers.authorization}\n`);
  const j=(c,b,h={})=>{s.writeHead(c,{'content-type':'application/json',...h});s.end(JSON.stringify(b))};
  if(!a)return j(401,{});
  if(fs.existsSync(d+'/limit-'+q.headers.authorization.split(' ')[1]))return j(429,{},{'retry-after':'120'});
  if(q.url.includes('profile'))return j(200,{account:{uuid:q.headers.authorization},organization:{uuid:q.headers.authorization}});
  j(200,{five_hour:{utilization:10,resets_at:'2026-12-01T01:00:00Z'},seven_day:{utilization:a.u,resets_at:a.r}});
});
tls.listen(0,'127.0.0.1',()=>{
  const p=http.createServer();
  p.on('connect',(q,c,h)=>{ if(!q.url.startsWith('api.anthropic.com')){c.end('HTTP/1.1 403 No\r\n\r\n');return;}
    const u=net.connect(tls.address().port,'127.0.0.1',()=>{c.write('HTTP/1.1 200 OK\r\n\r\n');u.write(h);c.pipe(u).pipe(c)});u.on('error',()=>c.destroy());c.on('error',()=>u.destroy())});
  p.listen(0,'127.0.0.1',()=>fs.writeFileSync(d+'/port',String(p.address().port)));
});
