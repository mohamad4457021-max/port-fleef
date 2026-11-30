// Staged native V2 transport. A single source: native commands and row pages.
// Durable adapter: read() -> {revision,snapshot,pending}; cas(expected,next) -> boolean.
// Persist the entire next local state atomically in the encrypted row vault.
export const SECTIONS=Object.freeze(['assets','staff','parts','plans','work','requests','assignments','cranes','fuel','moves','oils','audit']);
const fail=c=>{throw Error(c)}, obj=x=>x&&typeof x==='object'&&!Array.isArray(x), integer=x=>Number.isSafeInteger(x), clone=x=>JSON.parse(JSON.stringify(x));
const uuid=x=>typeof x==='string'&&/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(x);
const validRow=x=>obj(x)&&typeof x.id==='string'&&x.id.trim()!=='';
export function response(r){if(!r?.ok){if(r?.data?.code==='40001'||r?.status===409)fail('REVISION_CONFLICT');if(r?.data?.code==='22023')fail('INVALID_COMMAND');if(r?.data?.code==='42501'||[401,403].includes(r?.status))fail('ACCESS_DENIED');if(r?.data?.code==='55000')fail('NATIVE_NOT_READY');fail('OFFLINE')}return r.data}
function manifest(x){if(!obj(x)||x.mode!=='native'||!integer(x.revision)||x.revision<1||!obj(x.metadata)||x.metadata.version!==1||!obj(x.counts)||Object.keys(x.counts).length!==SECTIONS.length||SECTIONS.some(k=>Object.hasOwn(x.metadata,k)||!integer(x.counts[k])||x.counts[k]<0))fail('INVALID_MANIFEST');return x}
function rowsMap(snapshot){if(!obj(snapshot)||snapshot.version!==1)fail('INVALID_LOCAL');const map={};for(const k of SECTIONS){if(!Array.isArray(snapshot[k]))fail('INVALID_LOCAL');const m=new Map();for(const r of snapshot[k]){if(!validRow(r)||m.has(r.id))fail('INVALID_LOCAL');m.set(r.id,r)}map[k]=m}return map}
function verifyCounts(s,m){for(const k of SECTIONS)if(s[k].length!==m.counts[k])fail('COUNT_MISMATCH')}
export async function fullRead(client,m){m=manifest(m);const s=clone(m.metadata);for(const k of SECTIONS){s[k]=[];const seen=new Set();let cursor=0;while(s[k].length<m.counts[k]){const limit=Math.min(250,m.counts[k]-s[k].length),p=response(await client.page(m.revision,k,cursor,limit));if(!obj(p)||p.revision!==m.revision||p.section!==k||!Array.isArray(p.rows)||!p.rows.length||p.rows.length>limit||!integer(p.next_after)||p.next_after<=cursor||p.next_after-cursor<p.rows.length)fail('INVALID_PAGE');for(const r of p.rows){if(!validRow(r)||seen.has(r.id))fail('INVALID_PAGE');seen.add(r.id);s[k].push(r)}cursor=p.next_after}}verifyCounts(s,m);return s}
export async function differentialRead(client,base,m){m=manifest(m);if(!integer(base.revision)||base.revision>m.revision)fail('REVISION_CONFLICT');const maps=rowsMap(base.snapshot);let cursor=0,lastRev=base.revision;while(base.revision<m.revision){const p=response(await client.changes(base.revision,m.revision,cursor,250));if(!obj(p)||p.revision!==m.revision||!Array.isArray(p.rows)||p.rows.length>250)fail('INVALID_FEED');if(!p.rows.length){if(p.next_after!==null)fail('INVALID_FEED');break}
for(const r of p.rows){if(!obj(r)||!integer(r.seq)||r.seq<=cursor||!integer(r.revision)||r.revision<=base.revision||r.revision<lastRev||r.revision>m.revision||!SECTIONS.includes(r.section)||typeof r.record_id!=='string'||!integer(r.position)||r.position<1||typeof r.deleted!=='boolean')fail('INVALID_FEED');const rows=maps[r.section];if(r.deleted){if(r.payload!==null||!rows.delete(r.record_id))fail('INVALID_DELETE')}else{if(!validRow(r.payload)||r.payload.id!==r.record_id)fail('INVALID_RECORD');rows.set(r.record_id,r.payload)}cursor=r.seq;lastRev=r.revision}if(p.next_after!==cursor)fail('INVALID_CURSOR');if(p.rows.length<250)break}
const s=clone(m.metadata);for(const k of SECTIONS)s[k]=[...maps[k].values()];verifyCounts(s,m);return s}
const commands=new Set(['fuel.post','inventory.post','oil.post','crane.post','assignment.new','assignment.end','request.new','request.approve','request.dispatch','request.return','request.reject','asset.new','asset.edit','staff.new','staff.edit','part.new','plan.new','work.new','work.advance','part.replace','record.delete','registry.import']);
function pending(p){if(!obj(p)||!uuid(p.operation)||!integer(p.expected)||p.expected<1||!commands.has(p.action)||!obj(p.arguments))fail('INVALID_COMMAND');return p}
export async function queueNative(store,operation,action,args){const old=await store.read();if(!integer(old.revision)||old.revision<1||old.pending)fail('PENDING_OR_UNINITIALIZED');rowsMap(old.snapshot);const p=pending({operation,expected:old.revision,action,arguments:clone(args)});if(!await store.cas(old,{...old,pending:p}))fail('LOCAL_CONFLICT');return p}
export async function synchronizeNative(client,store,{initialize=false}={}){
 const old=await store.read();let receipt=null;
 if(old.pending){const p=pending(old.pending);if(p.expected!==old.revision)fail('INVALID_PENDING');receipt=Number(response(await client.submit(p.operation,p.expected,p.action,p.arguments)));if(!integer(receipt)||receipt!==p.expected+1)fail('INVALID_RECEIPT')}
 const m=manifest(response(await client.manifest()));if(receipt!==null&&m.revision<receipt)fail('INVALID_RECEIPT');
 let snapshot;
 if(old.revision===null){if(!initialize||old.pending||old.snapshot!==null)fail('INITIAL_REQUIRES_VERIFIED_MIGRATION');snapshot=await fullRead(client,m)}
 else{if(!integer(old.revision)||old.revision>m.revision)fail('REVISION_CONFLICT');snapshot=await differentialRead(client,old,m)}
 // No local change until all pages pass and the manifest still matches.
 const end=manifest(response(await client.manifest()));if(end.revision!==m.revision)fail('REVISION_CONFLICT');
 const next={revision:m.revision,snapshot,pending:null};
 if(!await store.cas(old,next))fail('LOCAL_CONFLICT');return next
}

export async function resolveNativePending(client,store){
 const old=await store.read(),p=pending(old.pending);
 if(p.expected!==old.revision)fail('INVALID_PENDING');
 const receipt=response(await client.cancelPending(p.operation,p.expected,p.action,p.arguments));
 if(!obj(receipt)||!['cancelled','committed'].includes(receipt.status)||!integer(receipt.revision)||receipt.revision<=p.expected)fail('INVALID_RECEIPT');
 const m=manifest(response(await client.manifest()));if(m.revision<receipt.revision)fail('INVALID_RECEIPT');
 const snapshot=await differentialRead(client,old,m),end=manifest(response(await client.manifest()));
 if(end.revision!==m.revision)fail('REVISION_CONFLICT');
 const next={revision:m.revision,snapshot,pending:null};
 if(!await store.cas(old,next))fail('LOCAL_CONFLICT');
 return {status:receipt.status,state:next}
}
