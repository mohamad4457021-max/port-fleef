let staffViewEpoch=0;
function hideStaffData(message){
 staffViewEpoch++;staffOverview={};staffDetails=[];staffCanCreate=false;
 closeRequestEntry();clearRecords();showOverview({});
 $('pf-staff-status').textContent=message;
}
async function refreshOverview(){
 if(!staffMode||!session||staffBusy||!navigator.onLine)return;
 staffBusy=true;const s=session,epoch=staffViewEpoch;
 const current=()=>s===session&&staffMode&&epoch===staffViewEpoch&&navigator.onLine;
 try{
  const r=await staffRPC('portfleet_staff_overview',{},s);if(!current())return;
  if(!r.ok||!r.data||Array.isArray(r.data)){
   if(r.status===403||r.data?.code==='42501'){
    hideStaffData(t('سُحبت صلاحية الاطلاع المشترك.','Shared access revoked.'));
    void returnPersonal();return;
   }throw Error('network');
  }
  const d=await staffRPC('portfleet_staff_detail_access',{},s);if(!current())return;
  if(!d.ok||!Array.isArray(d.data))throw Error('permission');
  const details=d.data.filter(k=>Object.hasOwn(r.data,k));
  const p=await staffRPC('portfleet_staff_can_create_request',{},s);if(!current())return;
  if(!p.ok||typeof p.data!=='boolean')throw Error('permission');
  staffDetails=details;staffCanCreate=p.data===true&&details.includes('requests');
  if(!staffCanCreate)closeRequestEntry();
  staffOverview=r.data;showOverview(staffOverview);
  if(recordSection){if(staffDetails.includes(recordSection))void loadRecords(recordSection,recordOffset);else clearRecords()}
  $('pf-staff-status').textContent=t('تم تحديث الصلاحيات والسجلات.','Access and records refreshed.');
 }catch{if(current())hideStaffData(t('تعذر الاتصال أو التحقق من الصلاحيات؛ أُخفيت البيانات.','Access could not be verified; data hidden.'))}
 finally{staffBusy=false}
}
window.addEventListener('offline',()=>{if(staffMode)hideStaffData(t('انقطع الاتصال؛ أُخفيت بيانات الإدارة المشتركة.','Offline; shared administration data hidden.'))});
window.addEventListener('online',()=>{if(staffMode)void refreshOverview()});
document.addEventListener('visibilitychange',()=>{if(!document.hidden&&staffMode)void refreshOverview()});
