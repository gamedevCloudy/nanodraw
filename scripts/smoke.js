// Page half of scripts/smoke.sh; talks to the shell through nanoui.log lines "page: P<n> ...".
(async()=>{const L=(...a)=>nanoui.log(...a),w=ms=>new Promise(r=>setTimeout(r,ms));
const until=async(f,ms=8000)=>{for(let t=0;t<ms;t+=100){const v=f();if(v)return v;await w(100)}throw new Error("timeout: "+f)};
const side=()=>(document.querySelector("aside")||document.body).innerText.replace(/\n/g,"|");
const btn=t=>[...document.querySelectorAll("aside button")].find(x=>x.textContent===t);
try{await until(()=>side().includes("No files yet"));await w(1500);L("P1");await w(700);
await until(()=>btn("New file"));btn("New file").click();btn("New file").click();
await until(()=>document.querySelectorAll(".sb-more").length>0);await w(500);L("P2",document.querySelectorAll(".sb-more").length);
document.querySelector(".sb-more").click();await until(()=>document.querySelector("[role=menuitem]"));[...document.querySelectorAll("[role=menuitem]")][0].click();
const n=await until(()=>document.querySelector(".sb-edit input"));n.value="renamed";n.dispatchEvent(new KeyboardEvent("keydown",{key:"Enter",bubbles:true}));
await until(()=>document.title.includes("renamed")&&side().includes("renamed"));L("P3");
const a=await until(()=>document.querySelector("[role=alert]")&&document.querySelector("[role=alert]").innerText,15000);L("P4",a);
}catch(e){L("PFAIL",String(e))}})()
