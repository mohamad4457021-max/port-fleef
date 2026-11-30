// Staged row vault. All records, ordering and sync metadata are authenticated ciphertext.
const SECTIONS=['assets','staff','requests','assignments','cranes','fuel','work','plans','parts','moves','oils','audit'];
const FIELDS=['current','meta','previous'], FORMAT='portfleet-row-vault', ITER=600000;
const E=new TextEncoder(), D=new TextDecoder('utf-8',{fatal:true});
const fail=x=>{throw Error(x)}, obj=x=>x&&typeof x==='object'&&!Array.isArray(x), own=(x,k)=>Object.hasOwn(x,k);
const b64=x=>{let s='';for(let i=0;i<x.length;i+=16384)s+=String.fromCharCode(...x.subarray(i,i+16384));return btoa(s)};
const un64=(s,n)=>{if(typeof s!=='string'||s.length>Math.ceil(n/3)*4)fail('INVALID_ENVELOPE');let a;try{a=Uint8Array.from(atob(s),c=>c.charCodeAt(0))}catch{fail('INVALID_ENVELOPE')}if(a.length>n||b64(a)!==s)fail('INVALID_ENVELOPE');return a};
const parse=s=>{try{return JSON.parse(s)}catch{fail('INVALID_DATA')}};
const hex=x=>Array.from(x,v=>v.toString(16).padStart(2,'0')).join('');
const digest=async(c,s)=>s===null?null:hex(new Uint8Array(await c.subtle.digest('SHA-256',E.encode(s))));
const token=c=>hex(c.getRandomValues(new Uint8Array(16)));
const MAX_ROW=262144, MAX_MANIFEST=32*1024*1024, MAX_ROWS=250000;
const goodToken=x=>typeof x==='string'&&/^[0-9a-f]{32}$/.test(x);
const goodDigest=x=>x===null||typeof x==='string'&&/^[0-9a-f]{64}$/.test(x);
async function keyFor(c,pass,salt){if(typeof pass!=='string'||pass.length<12||pass.length>256)fail('PASSPHRASE_LENGTH');const m=await c.subtle.importKey('raw',E.encode(pass),'PBKDF2',false,['deriveKey']);return c.subtle.deriveKey({name:'PBKDF2',hash:'SHA-256',iterations:ITER,salt},m,{name:'AES-GCM',length:256},false,['encrypt','decrypt'])}
async function seal(c,key,aad,clear,limit){const bytes=E.encode(clear);if(bytes.length>limit)fail('SIZE_LIMIT');const iv=c.getRandomValues(new Uint8Array(12));const ct=await c.subtle.encrypt({name:'AES-GCM',iv,additionalData:E.encode(JSON.stringify(aad)),tagLength:128},key,bytes);return JSON.stringify([b64(iv),b64(new Uint8Array(ct))])}
async function unseal(c,key,aad,raw,limit){if(typeof raw!=='string'||raw.length>Math.ceil((limit+16)/3)*4+100)fail('INVALID_ENVELOPE');const a=parse(raw);if(!Array.isArray(a)||a.length!==2)fail('INVALID_ENVELOPE');const iv=un64(a[0],12),ct=un64(a[1],limit+16);if(iv.length!==12||ct.length<16)fail('INVALID_ENVELOPE');try{return D.decode(await c.subtle.decrypt({name:'AES-GCM',iv,additionalData:E.encode(JSON.stringify(aad)),tagLength:128},key,ct))}catch{fail('UNLOCK_OR_INTEGRITY_FAILED')}}
function split(raw){if(typeof raw!=='string')fail('INVALID_SNAPSHOT');const s=parse(raw);if(!obj(s)||s.version!==1)fail('INVALID_SNAPSHOT');const keys=Object.keys(s),other=Object.fromEntries(keys.filter(k=>!SECTIONS.includes(k)).map(k=>[k,s[k]])),rows={};let count=0;
 for(const k of SECTIONS){if(k==='oils'&&!own(s,k))continue;if(!Array.isArray(s[k]))fail('INVALID_SNAPSHOT');const seen=new Set();rows[k]=s[k].map(r=>{if(!obj(r)||typeof r.id!=='string'||!r.id.trim()||r.id.length>512||seen.has(r.id))fail('INVALID_RECORD_ID');seen.add(r.id);const raw=JSON.stringify(r);if(E.encode(raw).length>MAX_ROW)fail('SIZE_LIMIT');count++;return {id:r.id,raw}})}if(count>MAX_ROWS)fail('ROW_LIMIT');return {keys,other,rows}}
function assemble(layout,lookup){if(layout===null)return null;if(!obj(layout)||!Array.isArray(layout.keys)||new Set(layout.keys).size!==layout.keys.length||!obj(layout.other)||!obj(layout.rows))fail('INVALID_MANIFEST');const o=Object.create(null);for(const k of layout.keys){if(typeof k!=='string')fail('INVALID_MANIFEST');if(SECTIONS.includes(k)){if(!Array.isArray(layout.rows[k]))fail('INVALID_MANIFEST');o[k]=layout.rows[k].map(x=>parse(lookup(x)))}else{if(!own(layout.other,k))fail('INVALID_MANIFEST');o[k]=layout.other[k]}}return JSON.stringify(o)}
async function normalize(c,data){if(!obj(data)||Object.keys(data).length!==3||!FIELDS.every(k=>own(data,k)))fail('INVALID_BUNDLE');const current=JSON.stringify(parse(data.current));split(current);let previous=null;if(data.previous!==null){previous=JSON.stringify(parse(data.previous));split(previous)}let meta=data.meta;if(meta!==null){if(typeof meta!=='string')fail('INVALID_META');const m=parse(meta);if(!obj(m)||!Number.isSafeInteger(m.revision)||m.revision<1||typeof m.hash!=='string')fail('INVALID_META');if(current!==data.current){const before=await digest(c,data.current),after=await digest(c,current);let changed=false;if(m.hash===before){m.hash=after;changed=true}if(obj(m.pending)&&m.pending.targetHash===before){m.pending.targetHash=after;changed=true}if(changed)meta=JSON.stringify(m)}}return {current,meta,previous}}
function decodeHeader(raw,scope){if(typeof raw!=='string'||raw.length>Math.ceil(MAX_MANIFEST/3)*4+4096)fail('INVALID_ENVELOPE');const h=parse(raw);if(!obj(h)||h.format!==FORMAT||h.scope!==scope||h.version!==2||h.iterations!==ITER||!Number.isSafeInteger(h.revision)||h.revision<1||typeof h.body!=='string')fail('INVALID_ENVELOPE');const salt=un64(h.salt,16);if(salt.length!==16)fail('INVALID_ENVELOPE');return h}
const headerAAD=(scope,h)=>[FORMAT,2,scope,h.revision,h.salt,'manifest'];
const rowAAD=(scope,salt,slot,section,id,t)=>[FORMAT,2,scope,salt,slot,section,id,t];
async function legacyHashes(c,storage,keys){return Object.fromEntries(await Promise.all(FIELDS.map(async k=>[k,await digest(c,storage.getItem(keys[k]))])))}
function same(a,b){return JSON.stringify(a)===JSON.stringify(b)}
async function prepare(c,key,scope,salt,revision,data,checkpoint,old){const puts=[],keep=new Set(),plain=new Map(),layouts={};const prior=new Map();
 if(old)for(const slot of ['current','previous'])for(const [section,refs] of Object.entries(old.manifest.layouts[slot]?.rows||{}))for(const r of refs)prior.set(JSON.stringify([slot,section,r.id]),r);
 for(const slot of ['current','previous']){if(data[slot]===null){layouts[slot]=null;continue}const p=split(data[slot]),rows={};
 for(const [section,list] of Object.entries(p.rows)){rows[section]=[];for(const r of list){const prev=prior.get(JSON.stringify([slot,section,r.id]));let t;if(prev&&old.plain.get(prev.t)===r.raw)t=prev.t;else{t=token(c);if(plain.has(t)||old?.plain.has(t))fail('TOKEN_COLLISION');const a=rowAAD(scope,salt,slot,section,r.id,t);const ct=await seal(c,key,a,r.raw,MAX_ROW);if(await unseal(c,key,a,ct,MAX_ROW)!==r.raw)fail('VERIFY_FAILED');puts.push([t,ct])}keep.add(t);plain.set(t,r.raw);rows[section].push({id:r.id,t})}}
 layouts[slot]={keys:p.keys,other:p.other,rows}}
 const manifest={checkpoint,meta:data.meta,layouts};const h={format:FORMAT,version:2,scope,iterations:ITER,revision,salt};h.body=await seal(c,key,headerAAD(scope,h),JSON.stringify(manifest),MAX_MANIFEST);if(await unseal(c,key,headerAAD(scope,h),h.body,MAX_MANIFEST)!==JSON.stringify(manifest))fail('VERIFY_FAILED');const raw=JSON.stringify(h),remove=old?[...old.plain.keys()].filter(t=>!keep.has(t)):[];return {raw,manifest,plain,puts,remove}}
async function load(c,key,scope,h,rows){const manifest=parse(await unseal(c,key,headerAAD(scope,h),h.body,MAX_MANIFEST));if(!obj(manifest)||!obj(manifest.checkpoint)||!goodDigest(manifest.checkpoint.source)||!obj(manifest.checkpoint.legacy)||!FIELDS.every(k=>goodDigest(manifest.checkpoint.legacy[k]))||!obj(manifest.layouts)||!manifest.layouts.current)fail('INVALID_MANIFEST');const byToken=new Map(rows);if(byToken.size!==rows.length||rows.length>2*MAX_ROWS)fail('INVALID_RECORDS');const plain=new Map();
 for(const slot of ['current','previous']){const l=manifest.layouts[slot];if(l===null&&slot==='previous')continue;if(!obj(l)||!obj(l.rows))fail('INVALID_MANIFEST');let count=0;for(const [section,refs] of Object.entries(l.rows)){if(!SECTIONS.includes(section)||!Array.isArray(refs))fail('INVALID_MANIFEST');const seen=new Set();for(const ref of refs){if(!obj(ref)||typeof ref.id!=='string'||seen.has(ref.id)||!goodToken(ref.t)||plain.has(ref.t)||!byToken.has(ref.t))fail('MISSING_OR_DUPLICATE_RECORD');seen.add(ref.id);const clear=await unseal(c,key,rowAAD(scope,h.salt,slot,section,ref.id,ref.t),byToken.get(ref.t),MAX_ROW);if(parse(clear)?.id!==ref.id)fail('INVALID_RECORD_ID');plain.set(ref.t,clear);count++}}if(count>MAX_ROWS)fail('ROW_LIMIT')}
 if(plain.size!==byToken.size)fail('UNEXPECTED_RECORD');const data=await normalize(c,{current:assemble(manifest.layouts.current,r=>plain.get(r.t)),previous:assemble(manifest.layouts.previous,r=>plain.get(r.t)),meta:manifest.meta});return {manifest,plain,data}}
/* Adapter: read(scope) => {header,source,rows}; head(scope) => {header,source};
   commit(scope,expectedHeader,expectedSource,nextHeader,puts,remove) => boolean.
   The source is the frozen encrypted V1 blob, never a clear snapshot. */
export async function openRowVault({scope,passphrase,store,legacyStorage,legacyKeys,openLegacy,initial,cryptoProvider=globalThis.crypto}){
 const c=cryptoProvider;if(!c?.subtle||!store||!legacyStorage||!legacyKeys||!FIELDS.every(k=>typeof legacyKeys[k]==='string'&&legacyKeys[k])||new Set(FIELDS.map(k=>legacyKeys[k])).size!==3||typeof openLegacy!=='function'||typeof scope!=='string'||!/^(owner|personal|guest):[a-zA-Z0-9-]{1,80}$/.test(scope))fail('INVALID_CONFIG');
 let state=await store.read(scope),key,h,raw,data,current,source=state.source;let revision;
 const verifyCheckpoint=async cp=>{if(await digest(c,source)!==cp.source||!same(await legacyHashes(c,legacyStorage,legacyKeys),cp.legacy))fail('LEGACY_CHANGED')};
 if(state.header!==null){h=decodeHeader(state.header,scope);key=await keyFor(c,passphrase,un64(h.salt,16));current=await load(c,key,scope,h,state.rows);await verifyCheckpoint(current.manifest.checkpoint);raw=state.header;revision=h.revision;data=current.data}
 else {
  if(state.rows.length)fail('ORPHAN_RECORDS');let legacy=null,sourceData;
  // Existing v1 encrypted data (or plaintext legacy migrated by its own validator).
  try{legacy=await openLegacy({scope,passphrase,store,legacyStorage,legacyKeys,initial,cryptoProvider:c});sourceData=legacy.read().data;await legacy.assertCurrent();source=await store.get(scope);if(source===null)fail('LEGACY_INCOMPLETE');const checkpoint={source:await digest(c,source),legacy:await legacyHashes(c,legacyStorage,legacyKeys)};
   data=await normalize(c,sourceData);const salt=b64(c.getRandomValues(new Uint8Array(16)));key=await keyFor(c,passphrase,un64(salt,16));revision=1;
   const candidate=await prepare(c,key,scope,salt,revision,data,checkpoint,null);
   h=decodeHeader(candidate.raw,scope);const checked=await load(c,key,scope,h,candidate.puts);
   if(!same(checked.data,data))fail('VERIFY_FAILED');await legacy.assertCurrent();await verifyCheckpoint(checkpoint);
   if(!await store.commit(scope,null,source,candidate.raw,candidate.puts,[]))fail('CONFLICT');
   const durable=await store.read(scope);if(durable.header!==candidate.raw||durable.source!==source)fail('CONFLICT');
   current=await load(c,key,scope,h,durable.rows);if(!same(current.data,data))fail('VERIFY_FAILED');await verifyCheckpoint(checkpoint);raw=candidate.raw;
  }finally{legacy?.close()}
 }
 passphrase=null;state=null;let busy=false,closed=false;
 const active=()=>{if(closed||!key)fail('LOCKED')};
 const exclusive=async fn=>{active();if(busy)fail('BUSY');busy=true;try{return await fn()}finally{busy=false}};
 const guard=async()=>{const x=await store.head(scope);if(x.header!==raw)fail('CONFLICT');if(x.source!==source)fail('LEGACY_CHANGED');await verifyCheckpoint(current.manifest.checkpoint);active()};
 await guard();
 return Object.freeze({
  read(){active();return {revision,data:{...data}}},
  async assertCurrent(){return exclusive(async()=>{await guard();return revision})},
  async commit(next,expected){return exclusive(async()=>{if(expected!==revision)fail('CONFLICT');await guard();const normalized=await normalize(c,next),nr=revision+1;if(!Number.isSafeInteger(nr))fail('REVISION_LIMIT');const candidate=await prepare(c,key,scope,h.salt,nr,normalized,current.manifest.checkpoint,current);active();await verifyCheckpoint(current.manifest.checkpoint);active();if(!await store.commit(scope,raw,source,candidate.raw,candidate.puts,candidate.remove))fail('CONFLICT');active();raw=candidate.raw;h=decodeHeader(raw,scope);current={manifest:candidate.manifest,plain:candidate.plain,data:normalized};data=normalized;revision=nr;await guard();return nr})},
  close(){closed=true;key=null;data=null;current=null;raw=null;source=null}
 });
}
// The same database upgrades from v1 to v2. An old version-1 client cannot
// open it after upgrade. The source vault remains intact for verified recovery.
export async function openIndexedRowStore(indexedDB=globalThis.indexedDB,range=globalThis.IDBKeyRange){
 if(!indexedDB||!range)fail('STORAGE_UNAVAILABLE');
 const db=await new Promise((resolve,reject)=>{const r=indexedDB.open('portfleet-vault-v1',2);let blocked=false;r.onupgradeneeded=()=>{if(blocked){r.transaction.abort();return}for(const name of ['vaults','row_manifests','row_records'])if(!r.result.objectStoreNames.contains(name))r.result.createObjectStore(name)};r.onsuccess=()=>{if(blocked)r.result.close();else resolve(r.result)};r.onerror=()=>reject(r.error);r.onblocked=()=>{blocked=true;reject(Error('STORAGE_BLOCKED'))}});db.onversionchange=()=>db.close();
 function tx(names,mode,work){return new Promise((resolve,reject)=>{let t;try{t=db.transaction(names,mode)}catch(e){reject(e);return}let value;const set=x=>{value=x};t.oncomplete=()=>resolve(value);t.onabort=t.onerror=()=>reject(t.error||Error('STORAGE_FAILED'));try{work(t,set)}catch(e){try{t.abort()}catch{}reject(e)}})}
 const bound=scope=>range.bound([scope,''],[scope,'\uffff']);
 function read(scope,withRows){return tx(withRows?['vaults','row_manifests','row_records']:['vaults','row_manifests'],'readonly',(t,set)=>{const result={source:null,header:null,rows:[]};set(result);const a=t.objectStore('vaults').get(scope),b=t.objectStore('row_manifests').get(scope);a.onsuccess=()=>{result.source=a.result??null};b.onsuccess=()=>{result.header=b.result??null};if(withRows){const r=t.objectStore('row_records').openCursor(bound(scope));r.onsuccess=()=>{const x=r.result;if(x){result.rows.push([x.key[1],x.value]);x.continue()}}}})}
 return Object.freeze({
  get(scope){return tx(['vaults'],'readonly',(t,set)=>{const r=t.objectStore('vaults').get(scope);r.onsuccess=()=>set(r.result??null)})},
  cas(scope,expected,next){return tx(['vaults','row_manifests'],'readwrite',(t,set)=>{set(false);const s=t.objectStore('vaults'),m=t.objectStore('row_manifests').get(scope);m.onsuccess=()=>{if(m.result!==undefined)return;const r=s.get(scope);r.onsuccess=()=>{if((r.result??null)===expected){s.put(next,scope);set(true)}}}})},
  read:scope=>read(scope,true),head:scope=>read(scope,false),
  commit(scope,expectedHeader,expectedSource,nextHeader,puts,remove){return tx(['vaults','row_manifests','row_records'],'readwrite',(t,set)=>{set(false);const m=t.objectStore('row_manifests'),r=t.objectStore('row_records'),a=t.objectStore('vaults').get(scope);a.onsuccess=()=>{if((a.result??null)!==expectedSource)return;const b=m.get(scope);b.onsuccess=()=>{if((b.result??null)!==expectedHeader)return;for(const id of remove)r.delete([scope,id]);for(const [id,v] of puts)r.add(v,[scope,id]);m.put(nextHeader,scope);set(true)}}})},
  close(){db.close()}
 });
}
