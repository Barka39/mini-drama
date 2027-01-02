import { marketingIds } from "./marketing";
import { entry } from "./attribution";
import { createClient } from "@supabase/supabase-js";
import { CONFIG } from "../config";

export const supa = createClient(CONFIG.supabaseUrl, CONFIG.supabaseAnonKey, {
  global: {
    fetch: (input, init) => {
      if (/\/rpc\/md_request_(purchase|subscription)(?:\?|$)/.test(String(input))) {
        const tag = entry();
        if (tag) {
          const headers = new Headers(init?.headers);
          headers.set("x-client-info", "md:" + tag + marketingIds());
          return fetch(input, { ...init, headers });
        }
      }
      return fetch(input, init);
    },
  },
  auth: {
    autoRefreshToken: true,
    persistSession: true,
    detectSessionInUrl: false,
  },
});

// Утасны дугаарыг нэвтрэлтийн имэйл болгож хувиргана (Supabase auth имэйл шаарддаг)
export function phoneToEmail(phone: string): string | null {
  const digits = phone.replace(/\D/g, "");
  if (digits.length !== 8) return null;
  return `${digits}@minidram.app`;
}
