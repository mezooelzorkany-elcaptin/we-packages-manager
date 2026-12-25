/* CASH BACK: safe page-local Back navigation. No style or data changes. */
(function(){
  'use strict';
  if(window.CashbackBack)return;
  const root=new URL('./',document.currentScript.src);
  const routes=new Set(["admin-renew-v2.html","admin.html","allocation-helper.html","allocation-helper/index.html","checkout.html","client.html","customers-list.html","customers.html","edit-customer.html","finances.html","inbox.html","invoices.html","modules.html","new-orders.html","numbers.html","package-debts.html","package-stats.html","packages.html","payment.html","renew.html","renewal-center.html","renewal-whatsapp.html","shop.html","whatsapp-import.html","allocation-helper/"]);
  const redirectOnly=new Set(['index.html','admin-renew.html','']);
  const key='cb-back-v1:'+root.pathname, pendingKey=key+':pending', stateKey='__cashbackBackV1';
  function url(value,base=root){
    try{
      if(!value)return null;
      const u=new URL(value,base);
      if(u.origin!==root.origin||!u.pathname.startsWith(root.pathname))return null;
      const relative=u.pathname.slice(root.pathname.length);
      if(!routes.has(relative))return null;
      return u.href;
    }catch{return null;}
  }
  function isInternalRedirect(value){
    try{const u=new URL(value);return u.origin===root.origin&&u.pathname.startsWith(root.pathname)&&redirectOnly.has(u.pathname.slice(root.pathname.length));}catch{return false;}
  }
  const read=k=>{try{return JSON.parse(sessionStorage.getItem(k)||'null')}catch{return null}};
  const write=(k,v)=>{try{sessionStorage.setItem(k,JSON.stringify(v))}catch{}};
  const remove=k=>{try{sessionStorage.removeItem(k)}catch{}};
  function normalizedStack(items){return (Array.isArray(items)?items:[]).map(v=>url(v)).filter(Boolean).filter((v,i,a)=>i===0||v!==a[i-1]).slice(-40)}
  function existing(){const v=history.state?.[stateKey];return v&&v.current===url(location.href)?v:null}
  function initialize(){
    const current=url(location.href);
    if(!current)return null;
    const old=existing(),last=read(key),pending=read(pendingKey),ref=url(document.referrer);
    let stack,actual=false;
    if(pending?.target===current){
      remove(pendingKey);stack=normalizedStack(pending.stack);
      if(stack[stack.length-1]!==current)stack.push(current);
    }else if(old){
      stack=normalizedStack(old.stack);actual=!!old.actual;
      if(stack[stack.length-1]!==current)stack.push(current);
    }else {
      if(pending)remove(pendingKey);
      if(ref&&ref!==current){
        const known=last?.current===ref;
        stack=known?normalizedStack(last.stack):[ref];
        if(stack[stack.length-1]!==ref)stack.push(ref);
        actual=known&&Number(history.length)>Number(last.length)&&history.length>1;
      }else if(isInternalRedirect(document.referrer)&&last?.current&&last.current!==current&&Number(history.length)>Number(last.length)){
        // Redirect-only pages replace themselves, so the previous real page is the last tracked one.
        stack=normalizedStack(last.stack);actual=history.length>1;
      }else{stack=[];}
      if(stack[stack.length-1]!==current)stack.push(current);
    }
    const mark={current,stack:normalizedStack(stack),actual,length:history.length};
    try{history.replaceState({...((history.state&&typeof history.state==='object')?history.state:{}),[stateKey]:mark},'')}catch{}
    write(key,mark);
    return mark;
  }
  let mark=initialize();
  function safeFallback(value,current){
    let dest=url(value);
    if(!dest||dest===current)dest=url('customers.html');
    if(!dest||dest===current)dest=url('modules.html');
    return dest&&dest!==current?dest:null;
  }
  function replaceTo(target,stack){
    const current=url(location.href);
    if(!target||!url(target)||target===current)return;
    write(pendingKey,{target,stack:normalizedStack(stack)});
    location.replace(target);
  }
  let busy=false;
  function go(fallback){
    if(busy)return false;
    const current=url(location.href);if(!current)return false;
    mark=existing()||mark||initialize();
    const stack=normalizedStack(mark?.stack);
    if(stack[stack.length-1]===current)stack.pop();
    const prev=stack[stack.length-1]||null;
    // Modern browsers expose the real previous entry: traverse only to a verified in-app URL.
    try {
      const nav=window.navigation,entry=nav?.currentEntry;
      if(entry&&typeof nav.entries==='function'&&typeof nav.traverseTo==='function'){
        const before=nav.entries().filter(e=>e.index<entry.index).sort((a,b)=>b.index-a.index)[0];
        const target=before&&url(before.url);
        if(target&&target!==current&&(!prev||target===prev)){
          busy=true;nav.traverseTo(before.key).committed.catch(()=>{busy=false;if(url(location.href)===current)replaceTo(prev||safeFallback(fallback,current),prev?stack:[safeFallback(fallback,current)])});return false;
        }
        // If the browser exposes history but not a safe previous entry, never traverse outside.
        const dest=prev||safeFallback(fallback,current);busy=true;replaceTo(dest,prev?stack:[dest]);return false;
      }
    }catch{}
    // Safari fallback. Use real back only for a same-tab, same-site entry established on navigation.
    if(prev&&mark?.actual&&history.length>1&&url(document.referrer)===prev){
      busy=true;history.back();return false;
    }
    const dest=prev||safeFallback(fallback,current);
    if(dest){busy=true;replaceTo(dest,prev?stack:[dest])}
    return false;
  }
  window.CashbackBack=Object.freeze({go});
  window.addEventListener('pageshow',()=>{busy=false;mark=initialize()});
  document.addEventListener('click',e=>{
    const target=e.target?.closest?.('[data-cb-back]');if(!target||e.button!==0||e.ctrlKey||e.metaKey||e.shiftKey||e.altKey)return;
    e.preventDefault();e.stopImmediatePropagation();go(target.dataset.cbBack);
  },true);
})();
