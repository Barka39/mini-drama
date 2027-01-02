const allowed = new Set(["series-261231-1553","series-261231-1623","series-270101-1616"]);
const consentKey = "md-ads-choice-1";
let frame: HTMLIFrameElement | undefined;
let ready = false;
let queue: string[] = [];
let current = "";
const choice = () => { try { return localStorage.getItem(consentKey); } catch { return "no"; } };
function dispatch(name: string) {
  if (choice() !== "yes" || !allowed.has(current)) return;
  if (!frame) {
    const click = new URLSearchParams(location.search).get("fbclid") || "";
    if (/^[\w-]{5,500}$/.test(click)) document.cookie="_fbc=fb.1."+Date.now()+"."+click+"; Max-Age=604800; Path=/; Secure; SameSite=Lax";
    if (!document.cookie.includes("_fbp=")) document.cookie="_fbp=fb.1."+Date.now()+"."+crypto.getRandomValues(new Uint32Array(1))[0]+"; Max-Age=604800; Path=/; Secure; SameSite=Lax";
    const el = document.createElement("iframe");
    frame = el;
    el.hidden = true;
    el.referrerPolicy = "no-referrer";
    el.src = "/measure.html";
    el.onload = () => {
      if (frame !== el || choice() !== "yes") return;
      ready = true;
      for (const item of queue) el.contentWindow?.postMessage(item,location.origin);
      queue = [];
    };
    document.body.append(el);
  }
  if (ready) frame.contentWindow?.postMessage(name,location.origin);
  else queue.push(name);
}
export function marketing(event:string, series?:string) {
  if (event === "open_series") {
    current = series || "";
    document.getElementById("md-choice")?.remove();
    if (!allowed.has(current)) return;
    if (choice()==="yes") dispatch("ViewContent");
    const box = document.createElement("aside");
    box.id = "md-choice";
    const draw = (open:boolean) => {
      box.replaceChildren();
      box.style.cssText = "position:fixed;bottom:calc(74px + env(safe-area-inset-bottom));left:10px;z-index:90;background:#151722;color:white;border-radius:14px;max-width:min(370px,94vw);font:14px/1.45 system-ui;"+(open?"padding:15px;box-shadow:0 4px 24px #0007":"");
      const btn = (label:string,fn:()=>void) => {
        const b=document.createElement("button");
        b.type="button"; b.textContent=label; b.onclick=fn;
        b.style.cssText="background:#303346;color:white;padding:8px 10px;border:0;border-radius:10px;margin:3px;cursor:pointer;font-size:"+(open?"14px":"11px");
        box.append(b);
      };
      if(!open){btn("Зарын тохиргоо",()=>draw(true));return;}
      box.textContent="Зарын үр дүнг хэмжихийн тулд Meta Pixel, күүки ашиглаж, үзсэн болон захиалсан үйлдэл, хөтчийн мэдээлэл, зарын товшилтын таних дугаар, төлбөрийн дүнг Meta-д дамжуулахыг зөвшөөрөх үү? Татгалзсан ч кино үзэх боломжтой. Сонголтоо дараа нь өөрчилж болно.";
      box.append(document.createElement("br"));
      const set = (v:string) => {
        try { localStorage.setItem(consentKey,v); } catch { box.remove(); return; }
        if(v==="yes") dispatch("ViewContent");
        else {
          frame?.remove(); frame=undefined; ready=false;queue=[];
          for(const name of ["_fbp","_fbc"]) for(const domain of ["","; Domain=kinomandal.com"])
            document.cookie=name+"=; Max-Age=0; Path=/"+domain;
        }
        draw(false);
      };
      btn("Татгалзах",()=>set("no"));btn("Зөвшөөрөх",()=>set("yes"));
    };
    draw(!choice());document.body.append(box);
  } else if(event==="order_created" && (!series || allowed.has(series))) dispatch("InitiateCheckout");
}
export function marketingIds() {
  try {
    if(choice()!=="yes" || !allowed.has(current)) return "";
    const cookie=(n:string)=>document.cookie.split("; ").find(x=>x.startsWith(n+"="))?.slice(n.length+1)||"";
    const b=cookie("_fbp"), c=cookie("_fbc");
    if(!/^fb\.1\.\d{13}\.\d{1,20}$/.test(b))return "";
    return ":"+b+":"+(/^fb\.1\.\d{13}\.[\w-]{5,500}$/.test(c)?c:"");
  } catch {return "";}
}
