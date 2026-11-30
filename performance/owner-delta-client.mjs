// Owner-only protocol helpers. The caller owns authentication and encrypted persistence.
import {SECTIONS,packDelta,applyDelta} from './delta-sync.mjs';
const fail=code=>{throw Error(code)};
export function checkResponse(r){if(!r?.ok){if(r?.data?.code==='40001'||r?.status===409)fail('REVISION_CONFLICT');if(r?.data?.code==='22023')fail('invalid');if(r?.data?.code==='55000'||[400,401,403,404].includes(r?.status))fail('setup');fail('offline')}return r.data}
export function manifestValue(r){const m=checkResponse(r);if(!m||!Number.isSafeInteger(m.revision)||m.revision<1||!['v1','v2'].includes(m.mode)||m.metadata?.version!==1||typeof m.counts!=='object'||!m.counts||SECTIONS.some(k=>Object.hasOwn(m.metadata,k)||!Number.isSafeInteger(m.counts[k])||m.counts[k]<0)||Object.keys(m.counts).length!==SECTIONS.length)fail('invalid');return m}
export async function readRevisionPages(client,m,check=()=>{},onPage=()=>{}){
 const snapshot={...m.metadata};let total=0;
 for(const k of SECTIONS){const count=m.counts[k];total+=count;if(total>100000)fail('invalid');const rows=[],ids=new Set();let after=0;
 while(rows.length<count){check();const r=await client.page(m.revision,k,after,Math.min(250,count-rows.length));check();const p=checkResponse(r);onPage(r);
 if(!p||p.revision!==m.revision||p.section!==k||!Array.isArray(p.rows)||!p.rows.length||p.rows.length>Math.min(250,count-rows.length)||p.next_after!==after+p.rows.length)fail('invalid');
 for(const row of p.rows){if(!row||typeof row.id!=='string'||!row.id.trim()||ids.has(row.id))fail('invalid');ids.add(row.id);rows.push(row)}after=p.next_after}
 snapshot[k]=rows;
 }return {revision:m.revision,snapshot}
}
export function buildPending(revision,base,target,targetHash){
 if(!Number.isSafeInteger(revision)||revision<1||typeof targetHash!=='string'||!targetHash)fail('invalid');
 const patch=packDelta(base,target,{maxBytes:180000});
 if(!Object.keys(patch.sections).length)return null;
 return {expected:revision,patch,targetHash}
}
export function validPending(p,m){return !!p&&p.expected===m?.revision&&Number.isSafeInteger(p.expected)&&p.expected>0&&typeof p.targetHash==='string'&&p.targetHash.length>0&&p.patch?.version===1&&p.patch.sections&&typeof p.patch.sections==='object'&&!Array.isArray(p.patch.sections)&&Object.keys(p.patch.sections).length>0&&Object.keys(p.patch.sections).every(k=>SECTIONS.includes(k))}
export async function deliverPending(client,p){const r=await client.saveDelta(p.expected,p.patch);const rev=Number(checkResponse(r));if(!Number.isSafeInteger(rev)||rev!==p.expected+1)fail('invalid');return rev}
