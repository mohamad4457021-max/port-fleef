
let pfCentralBackupPending=null;
function pfIndependentBackupPanel(){
 if(role!=='owner'||!syncClient)return '';
 const L=backupLabel;
 return '<section class="panel settings-group" data-raw><h2>'+L('النسخ الاحتياطي الخارجي','Independent backup')+'</h2><p class="muted">'+L('نزّل نسخة مشفرة من السجلات المركزية المؤكدة مباشرة من V2، واحفظها في وسيط مستقل. لا تشمل الحسابات والصلاحيات أو إعدادات الخادم.','Download an encrypted copy of confirmed V2 operational records to independent storage. Excludes accounts, permissions and server configuration.')+'</p><div class="settings-actions"><button type="button" id="pf-central-backup">'+L('تنزيل نسخة مركزية مشفرة','Download encrypted central backup')+'</button><button type="button" class="secondary" id="pf-verify-backup">'+L('فحص نسخة دون استعادة','Verify backup without restoring')+'</button><input type="file" id="pf-verify-file" accept=".pfenc,application/json" hidden></div><p id="pf-central-backup-status" role="status" class="muted"></p></section>';
}
function pfBindIndependentBackup(){
 const button=$('pf-central-backup'), verify=$('pf-verify-backup'), file=$('pf-verify-file');
 if(!button||!verify||!file||role!=='owner'||!syncClient)return;
 button.disabled=!!pfCentralBackupPending;
 button.onclick=()=>void pfDownloadCentralBackup();
 verify.onclick=()=>{if(!backupBusy&&!backupJob){file.value='';file.click()}};
 file.onchange=async()=>{const epoch=syncEpoch,f=file.files?.[0];if(!f)return;try{if(f.size>3200000)throw Error('size');const raw=await f.text();if(epoch!==syncEpoch||role!=='owner'||!syncClient||backupJob)return;openBackupDialog('verify',raw)}catch{toast(backupLabel('تعذر قراءة النسخة.','Cannot read backup.'))}finally{file.value=''}};
}
async function pfDownloadCentralBackup(){
 if(role!=='owner'||!syncClient||backupBusy||backupJob||pfCentralBackupPending)return;
 const epoch=syncEpoch,client=syncClient,pending={epoch};pfCentralBackupPending=pending;
 const status=msg=>{const el=$('pf-central-backup-status');if(epoch===syncEpoch&&el)el.textContent=msg};
 const L=backupLabel;pfBindIndependentBackup();
 status(L('جارٍ جلب المراجعة المركزية…','Fetching confirmed central revision…'));
 try{
  const row=parseRemote(await client.read());
  if(epoch!==syncEpoch||client!==syncClient||role!=='owner'||document.body.classList.contains('pf-locked'))return;
  if(!row||!validSnapshot(row.snapshot))throw Error('empty');
  if(backupJob||backupBusy)return;
  const raw=JSON.stringify(row.snapshot);
  if(new TextEncoder().encode(raw).length>BACKUP_LIMIT)throw Error('size');
  openBackupDialog('export',raw,'portfleet-central-r'+row.revision+'-'+new Date().toISOString().slice(0,10));
  status(L('المراجعة المركزية: ','Central revision: ')+row.revision+L(' — احفظ الملف خارج الجهاز أيضاً.',' — also retain a copy outside this device.'));
 }catch{status(L('تعذر جلب نسخة مركزية مؤكدة؛ لم تُستخدم نسخة محلية بديلة.','Confirmed central backup unavailable; no local fallback was used.'))}
 finally{if(pfCentralBackupPending===pending){pfCentralBackupPending=null;if(epoch===syncEpoch)pfBindIndependentBackup()}}
}
async function pfValidateRecoveryTarget(epoch){
 if(role!=='owner')return;
 const client=syncClient,raw=localRaw(),meta=readMeta();
 requireEmptyForRestore();
 if(syncDirty||!syncTrusted||syncBlocked)throw Error('dirty');
 const row=parseRemote(await client.read());
 ensureCurrent(epoch,raw);
 if(client!==syncClient||role!=='owner'||syncBusy||syncDirty||syncBlocked)throw Error('changed');
 if(row){
  if(!meta||row.revision!==meta.revision||!sameSnapshot(row.snapshot,db))throw Error('changed');
  if(!Object.keys(emptyDb()).filter(k=>!['version','audit'].includes(k)).every(k=>!row.snapshot[k].length))throw Error('not_empty');
 }else if(meta)throw Error('changed');
}
