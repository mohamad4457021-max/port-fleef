
let pfReportPeriod='month',pfReportEpoch=-1,pfReportCache=null,pfReportPending=null,pfReportAttempt=null;
const pfReportFields=[
 ['assets.total','إجمالي الآليات','Total assets'],['assets.ready','جاهزة وآمنة','Ready and marked safe'],['assets.running','قيد التشغيل','In operation'],['assets.maintenance','قيد الصيانة','In maintenance'],['assets.stopped','متوقفة','Stopped'],['requests.pending','طلبات معلقة','Pending requests'],['requests.active','مهام منطلقة','Active trips'],['work.open','أوامر صيانة مفتوحة','Open work orders'],['parts.low_stock','أصناف عند حد المخزون','Items at reorder level'],['fuel_balance','رصيد الوقود (لتر)','Fuel balance (L)'],['oil.due','تبديلات زيت مستحقة','Oil changes due'],['oil.near','تبديلات زيت قريبة','Oil changes upcoming'],
 ['cranes.shifts','مناوبات الرافعات','Crane shifts'],['cranes.tonnes','الأطنان المنقولة','Tonnes handled'],['cranes.work_hours','ساعات العمل','Work hours'],['cranes.downtime_hours','ساعات التوقف','Downtime hours'],['cost.fuel_litres','الوقود المصروف (لتر)','Fuel issued (L)'],['cost.unpriced_fuel_litres','وقود غير مسعّر (لتر)','Unpriced fuel (L)'],['cost.priced_fuel_cost','تكلفة الوقود المسعّر','Priced fuel cost'],['cost.parts_cost','تكلفة القطع المصروفة','Issued parts cost'],['cost.work_cost','تكلفة أعمال الصيانة','Work order cost'],['cost.oil_cost','تكلفة الزيوت','Oil cost'],['cost.recorded_subtotal','مجموع التكاليف المسجلة','Recorded cost subtotal']
];
function pfDashboardReportPanel(){
 if(role!=='owner'||!syncClient?.dashboardReport)return '';
 const L=syncText;
 const grid=fields=>'<div class="cards">'+fields.map(([key,ar,en])=>'<article class="card"><small>'+esc(L(ar,en))+'</small><strong data-pf-report-field="'+key+'">—</strong></article>').join('')+'</div>';
 return '<section class="panel" data-raw id="pf-central-report"><div class="section-title"><h2>'+L('التقارير المركزية V2','Central reports V2')+'</h2><button type="button" class="secondary small" id="pf-report-retry">'+L('تحديث','Refresh')+'</button></div><p id="pf-report-status" class="muted" role="status" aria-live="polite">'+L('التحقق من البيانات المركزية…','Checking central records…')+'</p><div class="toolbar"><label for="pf-report-period">'+L('الفترة','Period')+'</label><select id="pf-report-period"><option value="today">'+L('اليوم','Today')+'</option><option value="month">'+L('الشهر الحالي','Current month')+'</option><option value="all">'+L('كامل السجل','All records')+'</option></select></div><h3>'+L('الحالة الحالية','Current state')+'</h3>'+grid(pfReportFields.slice(0,12))+'<h3>'+L('نشاط الفترة وتكاليفها','Period activity and costs')+'</h3>'+grid(pfReportFields.slice(12))+'<p class="muted">'+L('الوقود المصروف ليس قياساً فعلياً للاستهلاك. التكاليف مبالغ مسجلة دون تحويل عملات؛ قد تتداخل تكلفة أمر الصيانة مع القطع والزيوت. الوقود غير المسعّر خارج المجموع.','Fuel issued is not measured consumption. Recorded amounts are not currency-converted; work-order cost may overlap with parts or oils. Unpriced fuel is excluded.')+'</p></section>';
}
function pfReportValue(data,key){return key.split('.').reduce((v,k)=>v?.[k],data)}
function pfValidDashboardReport(data,rev,period){return !!data&&data.revision===String(rev)&&data.period===period&&typeof data.through==='string'&&/^\d{4}-\d{2}-\d{2}$/.test(data.through)&&pfReportFields.every(([key])=>typeof pfReportValue(data,key)==='number'&&Number.isFinite(pfReportValue(data,key)))}
function pfPaintDashboardReport(data,status){
 const panel=$('pf-central-report');if(!panel)return;
 $('pf-report-status').textContent=status;
 for(const el of panel.querySelectorAll('[data-pf-report-field]')){const v=data?pfReportValue(data,el.dataset.pfReportField):null;el.textContent=v===null?'—':pfNumber(v,true)}
}
function pfRefreshDashboardReport(){
 if(pfReportEpoch!==syncEpoch){pfReportEpoch=syncEpoch;pfReportCache=null;pfReportAttempt=null;pfReportPending=null;pfReportPeriod='month'}
 const panel=$('pf-central-report');if(!panel||role!=='owner'||!syncClient?.dashboardReport||document.body.classList.contains('pf-locked'))return;
 const L=syncText,select=$('pf-report-period');select.value=pfReportPeriod;
 select.onchange=()=>{if(!['today','month','all'].includes(select.value))return;pfReportPeriod=select.value;pfReportAttempt=null;pfRefreshDashboardReport()};
 $('pf-report-retry').onclick=()=>{pfReportCache=null;pfReportAttempt=null;pfRefreshDashboardReport()};
 if(!navigator.onLine||syncDirty||syncBlocked||!syncTrusted||!remoteRev||!['ready','saved','loaded'].includes(syncStatus)){
  pfPaintDashboardReport(null,L('بانتظار مزامنة السجلات المركزية. الأرقام المحلية أعلاه مستقلة.','Waiting for central sync. Local figures above are separate.'));return
 }
 const client=syncClient,epoch=syncEpoch,rev=remoteRev,period=pfReportPeriod,key=epoch+':'+rev+':'+period,now=Date.now();
 if(pfReportCache?.key===key&&now-pfReportCache.at<60000){pfPaintDashboardReport(pfReportCache.data,L('بيانات مركزية مؤكدة • مراجعة ','Confirmed central data • revision ')+rev+' • '+pfReportCache.data.through);return}
 if(pfReportPending){pfPaintDashboardReport(null,L('جارٍ تحميل التقرير…','Loading report…'));return}
 if(pfReportAttempt?.key===key&&now-pfReportAttempt.at<30000){pfPaintDashboardReport(null,L('التقرير غير متاح حالياً؛ حاول التحديث.','Report unavailable; try refreshing.'));return}
 const pending={key};pfReportPending=pending;pfReportAttempt={key,at:now};pfPaintDashboardReport(null,L('جارٍ تحميل التقرير…','Loading report…'));
 void (async()=>{try{
  const res=await client.dashboardReport(period);
  if(epoch!==syncEpoch||client!==syncClient||pfReportPending!==pending)return;
  if(res.ok&&pfValidDashboardReport(res.data,rev,period))pfReportCache={key,at:Date.now(),data:res.data};
 }catch{}finally{
  if(epoch===syncEpoch&&client===syncClient&&pfReportPending===pending){pfReportPending=null;pfRefreshDashboardReport()}
 }})();
}
