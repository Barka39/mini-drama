const key = "md-first-entry-v1";
const week = 604800000;
const valid = /^(meta|chat|fb|web):[\w-]{1,70}:(?:\d{5,25}|-)$/;
let memory = "";
export function entry(now = Date.now()) {
  let saved = memory;
  try { saved = localStorage.getItem(key) || saved; } catch { /* private browser */ }
  const [at, tag] = saved.split("|");
  if (tag && valid.test(tag) && +at <= now && now - +at < week) return tag;
  return "";
}
export function capture(url: URL, now = Date.now()) {
  const old = entry(now);
  const series = (url.pathname + url.hash).match(/\/series\/([\w-]{1,70})(?:[/?#]|$)/)?.[1];
  if (!series) return old;
  const q = url.searchParams;
  const id = q.get("ad_id") || "";
  const ad = /^\d{5,25}$/.test(id) ? id : "-";
  const kind = q.get("src") === "chat" ? "chat" : ad !== "-" || q.get("src") === "meta" ? "meta" : q.has("fbclid") ? "fb" : "web";
  if (old && (!old.startsWith("web:") || kind === "web")) return old;
  const tag = kind + ":" + series + ":" + ad;
  memory = now + "|" + tag;
  try { localStorage.setItem(key, memory); } catch { /* memory only */ }
  return tag;
}
if (typeof location !== "undefined") capture(new URL(location.href));
