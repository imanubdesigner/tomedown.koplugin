/* Tomedown enhance.js — aggiungi con <script defer> dopo main.js */
(function(){
  document.querySelectorAll(".tdx-copy").forEach(function(b){
    b.addEventListener("click",function(){
      var t=b.getAttribute("data-copy"),o=b.textContent;
      var ok=function(){b.textContent="Copied";b.classList.add("ok");setTimeout(function(){b.textContent=o;b.classList.remove("ok")},1500)};
      if(navigator.clipboard&&navigator.clipboard.writeText){navigator.clipboard.writeText(t).then(ok,function(){})}
      else{var a=document.createElement("textarea");a.value=t;document.body.appendChild(a);a.select();try{document.execCommand("copy");ok()}catch(e){}a.remove()}
    })});
  /* Canali release: Stable e Beta dall'elenco release (GitHub -> Codeberg) */
  (function(){
    var $=function(i){return document.getElementById(i)};
    if(!$("chan-stable")||!$("chan-beta"))return;
    var GH="https://api.github.com/repos/imanubdesigner/tomedown.koplugin/releases?per_page=20",
        CB="https://codeberg.org/api/v1/repos/imanubdesigner/tomedown.koplugin/releases?limit=20";
    var ok=function(r){return r.ok?r.json():Promise.reject(new Error("HTTP "+r.status))};
    var zip=function(r){return(r.assets||[]).filter(function(a){return/\.zip$/.test(a.name)})[0]};
    var when=function(r){return Date.parse(r.published_at||r.created_at||0)||0};
    var fill=function(k,r,extra){
      $(k==="stable"?"latest-version":"beta-version").textContent=/^v/i.test(r.tag_name)?r.tag_name:"v"+r.tag_name;
      var a=zip(r),p=$(k+"-pkg");
      if(a){p.textContent=a.name;p.hidden=false;$(k+"-link").href=a.browser_download_url;if(extra)extra.href=a.browser_download_url}
      $("chan-"+k).hidden=false};
    fetch(GH).then(ok).catch(function(){return fetch(CB).then(ok)}).then(function(list){
      list=(list||[]).filter(function(r){return!r.draft});
      var st=list.filter(function(r){return!r.prerelease})[0],be=list.filter(function(r){return r.prerelease})[0];
      if(st)fill("stable",st,$("latest-link"));
      if(be&&(!st||when(be)>when(st)))fill("beta",be);else $("chan-beta").hidden=true;
    }).catch(function(){
      if(!/-/.test($("beta-version").textContent))$("chan-beta").hidden=true;
    });
  })();
  var rm=matchMedia("(prefers-reduced-motion: reduce)").matches;
  if(rm){document.querySelectorAll("svg").forEach(function(s){try{s.pauseAnimations()}catch(e){}});return}
  var hero=document.querySelector(".hero");
  if(hero)hero.addEventListener("pointermove",function(e){
    var r=hero.getBoundingClientRect();
    hero.style.setProperty("--mx",(e.clientX-r.left)+"px");hero.style.setProperty("--my",(e.clientY-r.top)+"px")});
})();
