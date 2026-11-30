// Translate existing owner forms into explicit server commands (never snapshot writes).
const forms={
 addAsset:['asset.new','code type model plate year serial department notes meter status safe tank ref','meter tank ref'],
 addTyped:['asset.new','code type model plate year serial department notes meter status safe tank ref','meter tank ref'],
 editAsset:['asset.edit','code type model plate year serial department notes meter status safe tank ref','meter tank ref',true],
 addStaff:['staff.new','code name role qual expiry',''],
 editStaff:['staff.edit','code name role qual expiry','',true],
 addOil:['oil.post','asset oil date meter qty interval nextDate cost ref','meter qty interval cost'],
 replacePart:['part.replace','asset part qty ref','qty'],
 addRequest:['request.new','dept purpose start end',''],
 approve:['request.approve','asset driver','',true],
 dispatch:['request.dispatch','startMeter','startMeter',true],
 return:['request.return','endMeter','endMeter',true],
 addAssign:['assignment.new','asset holder decision date quota','quota'],
 endAssign:['assignment.end','returned','',true],
 addCrane:['crane.post','asset operator date shift work wait down tons fuel','work wait down tons fuel'],
 addFuel:['fuel.post','kind asset qty meter date note','qty meter'],
 addWork:['work.new','asset date kind fault',''],
 advanceWork:['work.advance','note cost passed','cost',true],
 addPlan:['plan.new','asset title interval last due','interval last'],
 addPart:['part.new','code name compat min cost','min cost'],
 movePart:['inventory.post','part kind qty work ref','qty']
};
export function nativeFormCommand(action,id,input,day,number){
 const spec=forms[action];if(!spec)throw Error('NATIVE_ACTION_UNSUPPORTED');
 const [command,fields,numbers,needsId]=spec,allowed=fields.split(' '),numeric=new Set(numbers.split(' ')),args={};
 for(const k of allowed)if(Object.hasOwn(input,k)){const v=String(input[k]??'').trim();args[k]=numeric.has(k)?number(v):v}
 if(needsId){if(typeof id!=='string'||!id)throw Error('INVALID_ID');args.id=id}
 if(action==='movePart'){args.date=day;if(args.kind==='استلام')args.work=''}
 if(action==='addFuel'&&args.kind==='استلام'){args.asset='';args.meter=0}
 if(action==='addWork')args.plan='';
 return {action:command,arguments:args}
}
export function nativeDirectCommand(action,id,db,day,reason){
 if(action==='reject')return {action:'request.reject',arguments:{id}};
 if(action==='planWork'){const p=db.plans.find(x=>x.id===id);if(!p)throw Error('INVALID_PLAN');return {action:'work.new',arguments:{asset:p.asset,date:day,kind:'وقائية',fault:p.title,plan:id}}}
 if(action==='deleteRecord'){const n=id.indexOf(':');if(n<1||!reason?.trim())throw Error('DELETE_REASON_REQUIRED');return {action:'record.delete',arguments:{section:id.slice(0,n),id:id.slice(n+1),reason:reason.trim()}}}
 throw Error('NATIVE_ACTION_UNSUPPORTED')
}
export const nativeFormActions=Object.freeze(Object.keys(forms));
