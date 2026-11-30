// Bridge native synchronization to the existing encrypted per-record vault.
// No automatic adoption of a dirty, unknown, or unacknowledged V1 state.
import {fullRead,response,SECTIONS} from './native-sync.mjs';
const fail=x=>{throw Error(x)};
const canonical=x=>Array.isArray(x)?x.map(canonical):x&&typeof x==='object'?Object.fromEntries(Object.keys(x).sort().map(k=>[k,canonical(x[k])])):x;
const eq=(a,b)=>JSON.stringify(canonical(a))===JSON.stringify(canonical(b));
const hash=async raw=>Array.from(new Uint8Array(await crypto.subtle.digest('SHA-256',new TextEncoder().encode(raw))),x=>x.toString(16).padStart(2,'0')).join('');
const unpack=v=>{const m=JSON.parse(v.data.meta||'null');if(!m||!Number.isSafeInteger(m.revision)||m.revision<1||typeof m.hash!=='string')fail('LOCAL_MIGRATION_REQUIRED');return m};
export async function migrateNativeVault(vault,client,{digest=hash}={}){
 const v=vault.read(),m=unpack(v);
 if(m.native===true){if(m.pending)fail('UNACKNOWLEDGED_LEGACY_OPERATION');return makeNativeVaultStore(vault,{digest})}
 if(m.pending||m.nativePending)fail('UNACKNOWLEDGED_LEGACY_OPERATION');
 if(await digest(v.data.current)!==m.hash)fail('UNSYNCED_LOCAL_RECORDS');
 const manifest=response(await client.manifest());if(manifest.mode!=='native'||manifest.revision!==m.revision)fail('MIGRATION_REVISION_MISMATCH');
 const remote=await fullRead(client,manifest),local=JSON.parse(v.data.current);
 if(!eq(remote,local))fail('MIGRATION_RECORD_MISMATCH');
 const end=response(await client.manifest());if(end.mode!=='native'||end.revision!==manifest.revision)fail('REVISION_CONFLICT');
 await vault.assertCurrent();
 // Preserve old current/previous exactly; only mark the verified checkpoint.
 await vault.commit({...v.data,meta:JSON.stringify({...m,native:true,nativePending:null})},v.revision);
 return makeNativeVaultStore(vault,{digest})
}
export function makeNativeVaultStore(vault,{digest=hash}={}){
 const read=async()=>{const v=vault.read(),m=unpack(v);if(m.native!==true||m.pending)fail('LOCAL_MIGRATION_REQUIRED');if(await digest(v.data.current)!==m.hash)fail('UNSYNCED_LOCAL_RECORDS');return {v,state:{revision:m.revision,snapshot:JSON.parse(v.data.current),pending:m.nativePending??null}}};
 return Object.freeze({
  async read(){return (await read()).state},
  async cas(expected,next){const {v,state}=await read();if(!eq(expected,state))return false;
   if(!Number.isSafeInteger(next.revision)||next.revision<state.revision||next.snapshot?.version!==1||SECTIONS.some(k=>!Array.isArray(next.snapshot[k])))fail('INVALID_NATIVE_STATE');
   const current=JSON.stringify(next.snapshot),m=JSON.stringify({revision:next.revision,hash:await digest(current),native:true,nativePending:next.pending??null});
   await vault.commit({...v.data,current,meta:m},v.revision);return true}
 })
}
