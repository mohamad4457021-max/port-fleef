// Staged protocol. Not wired into production. V1 mirror limit still enforced server-side.
export const SECTIONS=Object.freeze(['assets','staff','requests','assignments','cranes','fuel','work','plans','parts','moves','oils','audit']);
const own=(o,k)=>Object.hasOwn(o,k), object=o=>!!o&&typeof o==='object'&&!Array.isArray(o), err=c=>{throw Error(c)};
const canonical=o=>Array.isArray(o)?o.map(canonical):object(o)?Object.fromEntries(Object.keys(o).sort().map(k=>[k,canonical(o[k])])):o;
const eq=(a,b)=>JSON.stringify(canonical(a))===JSON.stringify(canonical(b));
function mapRows(rows){if(!Array.isArray(rows))err('INVALID_SECTION');const map=new Map();for(const row of rows){if(!object(row)||typeof row.id!=='string'||!row.id.trim()||map.has(row.id))err('INVALID_ID');map.set(row.id,row)}return map}
function metadata(s){if(!object(s)||s.version!==1)err('INVALID_SNAPSHOT');return Object.fromEntries(Object.keys(s).filter(k=>!SECTIONS.includes(k)).map(k=>[k,s[k]]))}
function only(x,keys){return object(x)&&Object.keys(x).every(k=>keys.includes(k))}
function ids(list){if(!Array.isArray(list)||list.some(id=>typeof id!=='string'||!id.trim())||new Set(list).size!==list.length)err('INVALID_IDS');return list}
export function makeDelta(base,next){if(!eq(metadata(base),metadata(next)))err('METADATA_CHANGED');const sections={};for(const key of SECTIONS){const old=mapRows(base[key]),current=mapRows(next[key]);const remove=[...old.keys()].filter(id=>!current.has(id));const upsert=[...current].filter(([id,row])=>!old.has(id)||!eq(row,old.get(id))).map(([,row])=>row);
 const surviving=[...old.keys()].filter(id=>current.has(id)),newIds=[...current.keys()].filter(id=>!old.has(id));let prepend=[];for(const id of current.keys()){if(old.has(id))break;prepend.push(id)}
 const head=new Set(prepend),natural=[...prepend,...surviving,...newIds.filter(id=>!head.has(id))];const actual=[...current.keys()];const order=actual.every((id,i)=>id===natural[i])?null:actual;
 if(remove.length||upsert.length||order)sections[key]={remove,upsert,prepend,...(order?{order}:{})};
 }return {version:1,sections}}
export function applyDelta(base,patch){metadata(base);if(!only(patch,['version','sections'])||patch.version!==1||!only(patch.sections,SECTIONS))err('INVALID_PATCH');const result={...base};
 for(const key of SECTIONS){const old=mapRows(base[key]);if(!own(patch.sections,key))continue;const p=patch.sections[key];if(!only(p,['remove','upsert','prepend','order']))err('INVALID_PATCH');const remove=ids(p.remove),prepend=ids(p.prepend),updates=mapRows(p.upsert);const deleted=new Set(remove),head=new Set(prepend);
 if(remove.some(id=>!old.has(id)||updates.has(id))||prepend.some(id=>old.has(id)||!updates.has(id)))err('INVALID_CHANGE');
 const next=new Map(old);for(const id of remove)next.delete(id);for(const [id,row] of updates)next.set(id,row);
 const order=own(p,'order')?ids(p.order):[...prepend,...[...next.keys()].filter(id=>!head.has(id))];if(order.length!==next.size||order.some(id=>!next.has(id)))err('INVALID_ORDER');result[key]=order.map(id=>next.get(id));
 }return result}
export function packDelta(base,next,{maxBytes=262144}={}){const patch=makeDelta(base,next),size=new TextEncoder().encode(JSON.stringify(patch)).length;if(size>maxBytes)err('PATCH_TOO_LARGE');return patch}
// Immutable pending envelope: caller persists inside encrypted vault before sending.
// Never regenerate from a new baseline during an ambiguous network failure.
export function pendingDelta(revision,base,next){if(!Number.isSafeInteger(revision)||revision<1)err('INVALID_REVISION');return JSON.stringify({expected:revision,patch:packDelta(base,next)})}
export function readPending(raw){const p=JSON.parse(raw);if(!only(p,['expected','patch'])||!Number.isSafeInteger(p.expected)||p.expected<1||p.patch?.version!==1)err('INVALID_PENDING');return p}
