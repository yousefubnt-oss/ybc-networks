// YBC Networks — Edge Function: chat-media-url
// تعرض وسيط شات واحد (صورة/ملف/رسالة صوتية) برابط موقّع قصير العمر
// (5 دقائق) من bucket chat-media الخاص، دون جعل الـ bucket عاماً
// ودون وضع service_role في أي تطبيق. العقد ثابت:
//   عميل:  POST {mode:"client", mobile, password, media_path}
//   إدارة: POST {mode:"admin", username, password, conversation_id, media_path}
// ← {signed_url} عند النجاح، أو {error} مع حالة HTTP عند الرفض.
//
// ============ ترتيب التنفيذ للوالد ============
// 1) نفّذ ybc-chat-media.sql أولاً في SQL Editor (مشروع
//    ybc-networks) — بعد ybc-chat.sql وybc-chat-auto-reply.sql.
//    هذا الملف يعتمد على client_chat_messages وadmin_chat_messages
//    بنسختهما الموسّعة بأعمدة الوسائط للتحقق من ملكية المسار.
// 2) Supabase ← مشروع ybc-networks ← Edge Functions ←
//    Deploy a new function (أو Create function).
// 3) الاسم بالضبط: chat-media-url
// 4) الصق هذا الملف كاملاً كما هو في محرر الكود.
// 5) ⚠️ أطفئ «Verify JWT» قبل النشر (قد تسمى Enforce JWT
//    verification). إن لم يظهر المفتاح إلا بعد النشر: افتح
//    الدالة ← Settings/Details ← أطفئ Verify JWT ← Save، وأعد
//    النشر إن طلبت اللوحة ذلك. السبب نفسه كما في receipt-image:
//    مفتاح التطبيق العام sb_publishable_... ليس JWT، فلو بقي
//    Verify JWT مفعّلاً رفضت بوابة Supabase طلب التطبيق بـ 401
//    قبل أن يصل إلى هذا الكود أصلاً. إطفاؤه آمن هنا ولا يجعل
//    الوسائط عامة: الدالة تتحقق بنفسها في كل طلب من بيانات
//    الدخول عبر دوال RPC المشروع، ولا توقّع أي رابط إلا لمسار
//    يخص رسالة فعلية في محادثة يراها طالب الرابط (العميل يرى
//    أحدث محادثة له فقط، والإدارة بصلاحية chat ترى المحادثة
//    المطلوبة بعينها). bucket chat-media يبقى خاصاً.
// 6) اضغط Deploy وانتظر نجاح النشر.
// 7) لا تضف أي أسرار يدوياً ولا تلصق service_role في أي مكان:
//    SUPABASE_URL وSUPABASE_SERVICE_ROLE_KEY متاحان تلقائياً
//    داخل دوال Supabase فقط، ولا يخرجان إلى التطبيق.
// 8) اختبار: أرسل صورة من تطبيق العميل في الشات ← يجب أن تظهر
//    داخل التطبيقين. بيانات دخول خاطئة أو مسار لا يخص محادثة
//    الطالب ← رفض 403. إن ظهر 401 ولا أثر للطلب في Logs
//    الدالة، فـ Verify JWT ما زال مفعّلاً؛ أطفئه كما في 5.
//
// قبل نشر هذه الدالة: التطبيقان يعملان كما هما (الشات النصي
// والرد الآلي ورفع الوسائط عبر SQL) لكن عرض الصورة/الصوت/الملف
// داخل التطبيق لا يعمل (يظهر زر «حاول مرة ثانية»)، لأن التوقيع
// يحتاج service_role الموجود هنا فقط. بعد النشر يعمل العرض
// فوراً دون تحديث التطبيقين.

import { createClient } from "jsr:@supabase/supabase-js@2";

const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers":
    "authorization, apikey, content-type, x-client-info",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

function json(body: unknown, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: {
      ...cors,
      "Content-Type": "application/json",
      // الرد يحمل رابطاً موقّعاً؛ لا يُخزَّن في أي وسيط أو متصفح.
      "Cache-Control": "no-store",
    },
  });
}

type MessageRow = { media_path: string | null };

// مسار وسيط آمن صيغةً: <uuid>/<اسم> بلا .. ولا روابط ولا تحكم.
function sanePath(path: string): boolean {
  if (!path || path.length > 300) return false;
  if (path.includes("://") || path.startsWith("/") || path.includes("..")) {
    return false;
  }
  if (/[\u0000-\u001f\u007f]/.test(path)) return false;
  const parts = path.split("/");
  if (parts.length !== 2 || !parts[0] || !parts[1]) return false;
  return /^[0-9a-fA-F-]{36}$/.test(parts[0]);
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") {
    return new Response("ok", { headers: cors });
  }
  if (req.method !== "POST") return json({ error: "method" }, 405);

  // جسم الطلب صغير بطبيعته؛ ارفض الضخم قبل قراءته.
  const declaredLength = Number(req.headers.get("content-length") ?? 0);
  if (declaredLength > 16_384) return json({ error: "too_large" }, 413);

  let mode = "", mediaPath = "";
  let mobile = "", clientPassword = "";
  let username = "", adminPassword = "", conversationId = "";
  try {
    const b: unknown = await req.json();
    if (b === null || typeof b !== "object" || Array.isArray(b)) {
      return json({ error: "bad_json" }, 400);
    }
    const body = b as Record<string, unknown>;
    mode = String(body.mode ?? "").trim().toLowerCase();
    mediaPath = String(body.media_path ?? "").trim();
    mobile = String(body.mobile ?? "").trim();
    clientPassword = String(body.password ?? ""); // لا trim
    username = String(body.username ?? "").trim();
    adminPassword = String(body.password ?? ""); // لا trim
    conversationId = String(body.conversation_id ?? "").trim();
  } catch {
    return json({ error: "bad_json" }, 400);
  }
  if (!sanePath(mediaPath)) return json({ error: "missing" }, 400);

  const supabaseUrl = Deno.env.get("SUPABASE_URL");
  const serviceRoleKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (!supabaseUrl || !serviceRoleKey) {
    console.error("chat-media-url: missing Supabase env");
    return json({ error: "config" }, 500);
  }
  const supabase = createClient(supabaseUrl, serviceRoleKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  });

  // التحقق عبر دوال المشروع نفسها وببيانات الطالب: الدالة
  // المطلوبة ترجع رسائل محادثة يراها الطالب فقط، فلا يُوقَّع
  // رابط إلا لمسار ظهر فعلاً في إحدى تلك الرسائل.
  let rows: MessageRow[] | null = null;
  if (mode === "client") {
    if (!mobile || !clientPassword) return json({ error: "missing" }, 400);
    const { data, error } = await supabase.rpc("client_chat_messages", {
      p_mobile: mobile,
      p_password: clientPassword,
    });
    if (error) {
      console.error("chat-media-url: client_chat_messages failed:", error.message);
      return json({ error: "rpc" }, 500);
    }
    rows = (data ?? []) as MessageRow[];
  } else if (mode === "admin") {
    if (!username || !adminPassword || !conversationId) {
      return json({ error: "missing" }, 400);
    }
    const { data, error } = await supabase.rpc("admin_chat_messages", {
      p_user: username,
      p_password: adminPassword,
      p_conversation_id: conversationId,
    });
    if (error) {
      console.error("chat-media-url: admin_chat_messages failed:", error.message);
      return json({ error: "rpc" }, 500);
    }
    rows = (data ?? []) as MessageRow[];
  } else {
    return json({ error: "missing" }, 400);
  }

  const found = rows.some((m) => String(m.media_path ?? "") === mediaPath);
  // نفس الرد لبيانات خاطئة/بلا صلاحية/مسار غير موجود: لا نكشف أيّها.
  if (!found) return json({ error: "not_found_or_no_permission" }, 403);

  const { data, error } = await supabase.storage
    .from("chat-media")
    .createSignedUrl(mediaPath, 300); // 5 دقائق
  if (error || !data?.signedUrl) {
    console.error("chat-media-url: createSignedUrl failed:", error?.message);
    return json({ error: "sign_failed" }, 500);
  }

  return json({ signed_url: data.signedUrl });
});
