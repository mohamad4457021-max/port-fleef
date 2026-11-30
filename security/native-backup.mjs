// Portable encrypted native backup. Does not persist secrets or upload a backup.
// Caller must save the returned file to independent storage and verify it there.
// Recovery reads authenticated pages into a sandbox; no production restore endpoint.
const enc=new TextEncoder(),dec=new TextDecoder('utf-8',{fatal:true});
const FORMAT='portfleet-native-encrypted-backup',ITER=600000;
const sections=['assets','staff','parts','plans','work','requests','assignments','cranes','fuel','moves','oils','audit','workspace','checkpoint','receipts','deleted','changes','staff_permissions','staff_history','staff_operations'];
const fail=c=>{throw Error(c)}, obj=x=>x&&typeof x==='object'&&!Array.isArray(x), int=x=>Number.isSafeInteger(x)&&x>=0;
const MAX_PAGE=32*1024*1024, MAX_FILE=256*1024*1024;
const hex=x=>Array.from(x,n=>n.toString(16).padStart(2,'0')).join('');
const b64=x=>{let s='';for(let i=0;i<x.length;i+=16384)s+=String.fromCharCode(...x.subarray(i,i+16384));return btoa(s)};
const un64=(s,n)=>{if(typeof s!=='string'||s.length>Math.ceil(n/3)*4)fail('INVALID_BACKUP');let a;try{a=Uint8Array.from(atob(s),c=>c.charCodeAt(0))}catch{fail('INVALID_BACKUP')}if(a.length>n||b64(a)!==s)fail('INVALID_BACKUP');return a};
const canonical=x=>Array.isArray(x)?x.map(canonical):obj(x)?Object.fromEntries(Object.keys(x).sort().map(k=>[k,canonical(x[k])])):x;
const eq=(a,b)=>JSON.stringify(canonical(a))===JSON.stringify(canonical(b));
const json=s=>{try{return JSON.parse(s)}catch{fail('INVALID_BACKUP')}};
function manifest(m){if(!obj(m)||m.format!=='portfleet-native-backup'||m.version!==1||typeof m.owner!=='string'||!/^[0-9a-f-]{36}$/i.test(m.owner)||!obj(m.head)||!int(m.head.revision)||m.head.revision<1||!obj(m.counts)||Object.keys(m.counts).length!==sections.length||sections.some(k=>!int(m.counts[k])))fail('INVALID_MANIFEST');return m}
function response(r){if(!r?.ok)fail('BACKUP_READ_FAILED');return r.data}
async function derive(c,pass,salt){if(typeof pass!=='string'||pass.length<12||pass.length>256)fail('PASSPHRASE_LENGTH');const k=await c.subtle.importKey('raw',enc.encode(pass),'PBKDF2',false,['deriveKey']);return c.subtle.deriveKey({name:'PBKDF2',hash:'SHA-256',iterations:ITER,salt},k,{name:'AES-GCM',length:256},false,['encrypt','decrypt'])}
const aad=(h,i)=>enc.encode(JSON.stringify([FORMAT,1,h.id,h.salt,ITER,i]));
async function seal(c,k,h,i,value){const raw=enc.encode(JSON.stringify(value));if(raw.length>MAX_PAGE)fail('BACKUP_PAGE_LIMIT');const iv=c.getRandomValues(new Uint8Array(12));return [b64(iv),b64(new Uint8Array(await c.subtle.encrypt({name:'AES-GCM',iv,additionalData:aad(h,i),tagLength:128},k,raw)))]}
async function open(c,k,h,i,ct){if(!Array.isArray(ct)||ct.length!==2)fail('INVALID_BACKUP');const iv=un64(ct[0],12),data=un64(ct[1],MAX_PAGE+16);if(iv.length!==12||data.length<16)fail('INVALID_BACKUP');let raw;try{raw=await c.subtle.decrypt({name:'AES-GCM',iv,additionalData:aad(h,i),tagLength:128},k,data)}catch{fail('BACKUP_INTEGRITY_OR_PASSPHRASE')}return json(dec.decode(raw))}
function pageCheck(p,m,k,offset){if(!obj(p)||p.section!==k||p.offset!==offset||!eq(p.head,m.head)||!Array.isArray(p.rows)||!p.rows.length||p.rows.length>Math.min(100,m.counts[k]-offset)||p.next_offset!==offset+p.rows.length||p.rows.some(raw=>{if(typeof raw!=='string')return true;const r=json(raw);return !obj(r)||(Object.hasOwn(r,'owner_id')&&r.owner_id!==m.owner)}))fail('INVALID_BACKUP_PAGE')}
export async function createNativeBackup(client,pass,{cryptoProvider=globalThis.crypto}={}){
 const c=cryptoProvider,m=manifest(response(await client.manifest())),salt=c.getRandomValues(new Uint8Array(16)),h={format:FORMAT,version:1,id:hex(c.getRandomValues(new Uint8Array(16))),salt:b64(salt),iterations:ITER},key=await derive(c,pass,salt),pages=[];let size=0;pass=null;
 for(const k of sections){let offset=0;while(offset<m.counts[k]){const p=response(await client.page(m.head,k,offset,Math.min(100,m.counts[k]-offset)));pageCheck(p,m,k,offset);const ct=await seal(c,key,h,pages.length,p);size+=JSON.stringify(ct).length+1;if(size>MAX_FILE-4096)fail('BACKUP_FILE_LIMIT');pages.push(ct);offset=p.next_offset}}
 if(!eq(manifest(response(await client.manifest())),m))fail('BACKUP_HEAD_CHANGED');
 const catalog=await seal(c,key,h,-1,{manifest:m,pageCount:pages.length});const file=JSON.stringify({...h,catalog,pages});if(file.length>MAX_FILE)fail('BACKUP_FILE_LIMIT');return file
}
export async function verifyNativeBackup(file,pass,{cryptoProvider=globalThis.crypto,expectedOwner=null}={}){
 if(typeof file!=='string'||file.length>MAX_FILE)fail('BACKUP_FILE_LIMIT');const c=cryptoProvider,h=json(file);if(!obj(h)||h.format!==FORMAT||h.version!==1||h.iterations!==ITER||typeof h.id!=='string'||!/^[0-9a-f]{32}$/.test(h.id)||!Array.isArray(h.pages))fail('INVALID_BACKUP');const salt=un64(h.salt,16);if(salt.length!==16)fail('INVALID_BACKUP');const key=await derive(c,pass,salt);pass=null;const catalog=await open(c,key,h,-1,h.catalog),m=manifest(catalog?.manifest);if(catalog.pageCount!==h.pages.length||expectedOwner!==null&&m.owner!==expectedOwner)fail('BACKUP_SCOPE_OR_LENGTH');
 const rows=Object.fromEntries(sections.map(k=>[k,[]]));let index=0;
 for(const k of sections){let offset=0;while(offset<m.counts[k]){if(index>=h.pages.length)fail('BACKUP_TRUNCATED');const p=await open(c,key,h,index,h.pages[index]);pageCheck(p,m,k,offset);rows[k].push(...p.rows);offset=p.next_offset;index++}}
 if(index!==h.pages.length)fail('BACKUP_EXTRA_PAGES');
 return {manifest:m,rows}
}
