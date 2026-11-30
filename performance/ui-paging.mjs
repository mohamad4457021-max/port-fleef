// UI-only paging. Does not truncate stored records, totals, exports or explicit printing.
export const PAGE_SIZE=40;
export function pageWindow(count,requested=0,size=PAGE_SIZE,all=false){
 if(!Number.isSafeInteger(count)||count<0||!Number.isSafeInteger(size)||size<1)throw Error('INVALID_PAGE');
 const pages=Math.max(1,Math.ceil(count/size)),index=Math.max(0,Math.min(pages-1,Number.isSafeInteger(requested)?requested:0));
 return {count,pages,index,start:all?0:index*size,end:all?count:Math.min(count,(index+1)*size)};
}
export function lazyRows(source,mapper){if(!Array.isArray(source)||typeof mapper!=='function')throw Error('INVALID_ROWS');return {source,mapper}}
export function selectRows(input,match,requested=0,all=false){
 const source=Array.isArray(input)?input:input.source,mapper=Array.isArray(input)?x=>x:input.mapper;
 const selected=match?source.filter(x=>match(mapper(x))):source;
 const window=pageWindow(selected.length,requested,PAGE_SIZE,all);
 return {...window,total:source.length,rows:selected.slice(window.start,window.end).map(mapper)};
}
