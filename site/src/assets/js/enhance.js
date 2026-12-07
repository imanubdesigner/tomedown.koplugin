/* Tomedown enhance.js */
(function(){
  var rm=matchMedia("(prefers-reduced-motion: reduce)").matches;
  if(rm){document.querySelectorAll("svg").forEach(function(s){try{s.pauseAnimations()}catch(e){}});return}
  var hero=document.querySelector(".hero");
  if(hero)hero.addEventListener("pointermove",function(e){
    var r=hero.getBoundingClientRect();
    hero.style.setProperty("--mx",(e.clientX-r.left)+"px");hero.style.setProperty("--my",(e.clientY-r.top)+"px")});
  document.querySelectorAll(".tdx-tilt").forEach(function(el){
    el.addEventListener("pointermove",function(e){
      var r=el.getBoundingClientRect(),x=(e.clientX-r.left)/r.width-.5,y=(e.clientY-r.top)/r.height-.5;
      el.style.setProperty("--ry",(x*5)+"deg");el.style.setProperty("--rx",(-y*5)+"deg")});
    el.addEventListener("pointerleave",function(){el.style.setProperty("--rx","0deg");el.style.setProperty("--ry","0deg")})});
})();
