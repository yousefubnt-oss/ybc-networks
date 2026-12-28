// YBC Networks — Edge Function: agora-token
// تصدر توكن Agora RTC (AccessToken2، الإصدار 007) قصير العمر
// لمكالمة صوتية واحدة بين الإدارة وعميل، بعد التحقق من بيانات
// دخول الطالب ومن أن له مكالمة حقيقية رنّانة/جارية على القناة
// المطلوبة. الشهادة (App Certificate) لا تخرج من هنا أبداً:
// التطبيقات والويب يطلبون التوكن فقط. العقد:
//   عميل:  POST {role:"client", mobile, password, channel}
//   إدارة: POST {role:"admin", username, password, channel, call_id?}
// ← {token, uid, channel, expire_at} عند النجاح،
//   أو {error} مع 403 عند أي فشل تحقق (نفس الرد لكل الفشل:
//   لا نكشف أيّ خطوة رفضت).
//
// ============ ترتيب التنفيذ للوالد ============
// 1) لا SQL جديداً لهذه الدالة: تعتمد على دوال قائمة منفّذة
//    أصلاً (client_check وclient_call_pending وadmin_has
//    وadmin_call_status وadmin_chat_threads).
// 2) Supabase ← مشروع ybc-networks ← Edge Functions ←
//    Deploy a new function (أو Create function).
// 3) الاسم بالضبط: agora-token
// 4) الصق هذا الملف كاملاً كما هو في محرر الكود.
// 5) ⚠️ أطفئ «Verify JWT» قبل النشر (قد تسمى Enforce JWT
//    verification). إن لم يظهر المفتاح إلا بعد النشر: افتح
//    الدالة ← Settings/Details ← أطفئ Verify JWT ← Save.
//    السبب نفسه كما في receipt-image وchat-media-url: مفتاح
//    التطبيق العام sb_publishable_... ليس JWT، فلو بقي Verify
//    JWT مفعّلاً رفضت بوابة Supabase طلب التطبيق بـ 401 قبل أن
//    يصل إلى هذا الكود أصلاً. إطفاؤه آمن هنا: الدالة تتحقق
//    بنفسها في كل طلب من بيانات الدخول عبر دوال RPC المشروع
//    قبل إصدار أي توكن، والتوكن نفسه مقيّد بقناة واحدة وuid
//    واحد وساعتين فقط.
// 6) الأسرار جاهزة مسبقاً في إعدادات المشروع (Edge Functions ←
//    Secrets): AGORA_APP_ID وAGORA_APP_CERTIFICATE — تقرأهما
//    الدالة من البيئة ولا يُلصقان في أي كود. SUPABASE_URL
//    وSUPABASE_ANON_KEY يضعهما Supabase تلقائياً داخل الدوال،
//    وتستعملهما الدالة لاستدعاء RPC بالمفتاح العام (نفس نمط
//    التطبيقات: apikey + Authorization Bearer).
// 7) اضغط Deploy وانتظر نجاح النشر.
//
// ⚠️ ترتيب جلب التوكن في التطبيقات (مهم): التحقق للعميل يعتمد
// على client_call_pending وهي ترى مكالمات «ringing» فقط، لذلك
// يجلب تطبيق العميل التوكن لحظة ضغط «قبول» وقبل استدعاء
// client_call_respond (وهو نائم على الرنين بعدُ)، ثم يردّ ثم
// يدخل القناة بالتوكن. الإدارة تجلب توكنها داخل شاشة المكالمة
// الجارية (الحالة accepted) أو أثناء الرنين: admin_call_status
// بمعرّف المكالمة يتحقق من القناة والحالة معاً.
//
// خوارزمية التوكن: تنفيذ حرفي لمرجع Agora الرسمي المفتوح
// (AgoraIO/Tools — AccessToken2.js وRtcTokenBuilder2.js):
//   مفتاح التوقيع = HMAC-SHA256(مفتاح=packUint32LE(salt)،
//                     رسالة=HMAC-SHA256(مفتاح=packUint32LE(issueTs)،
//                     رسالة=AppCertificate))
//   التوقيع = HMAC-SHA256(مفتاح التوقيع، signing_info)
//   signing_info = packString(appId) + packUint32(issueTs)
//     + packUint32(expire) + packUint32(salt)
//     + packUint16(عدد الخدمات) + حزم الخدمات
//   خدمة RTC (نوع 1) = packUint16(1) + خريطة الامتيازات
//     (packUint16(العدد) ثم لكل امتياز packUint16(المفتاح) +
//     packUint32(القيمة)) + packString(القناة) + packString(uid)
//   التوكن = "007" + base64(zlib-deflate(packString(التوقيع)
//     + signing_info))
// expire وقيم الامتيازات مددٌ بالثواني من issueTs (كما في
// RtcTokenBuilder2 الرسمي): هنا 7200 ثانية (ساعتان) للتوكن
// ولامتيازَي الانضمام (1) ونشر الصوت (2) معاً.
// بلا أي مكتبات خارجية: HMAC عبر WebCrypto، وdeflate عبر
// CompressionStream("deflate") (صيغة zlib ‏RFC 1950 نفسها
// التي ينتجها zlib.deflateSync في المرجع).
//
// اشتقاق الـuid (ثابت وحتمي، موثّق هنا):
//   clientUid = CRC32(نص معرّف العميل uuid) ‏& 0x7FFFFFFF
//               (وإن كان 0 صار 1)
//   adminUid  = CRC32(نص المعرّف + ":admin") ‏& 0x7FFFFFFF
//               (وإن كان 0 أو ساوى clientUid زيد 1 ضمن النطاق)
// فيدخل الطرفان القناة نفسها دائماً بنفس الرقمين المختلفين،
// والتوكن نفسه لا يصلح إلا للـuid المضمّن فيه.

// ----------------------------------------------------------------
// أدوات التعبئة little-endian (مطابقة ByteBuf في المرجع)
// ----------------------------------------------------------------

class ByteBuf {
  private bytes: number[] = [];

  putUint16(v: number): this {
    this.bytes.push(v & 0xff, (v >>> 8) & 0xff);
    return this;
  }

  putUint32(v: number): this {
    this.bytes.push(
      v & 0xff,
      (v >>> 8) & 0xff,
      (v >>> 16) & 0xff,
      (v >>> 24) & 0xff,
    );
    return this;
  }

  putBytes(b: Uint8Array): this {
    this.putUint16(b.length);
    for (const x of b) this.bytes.push(x);
    return this;
  }

  putString(s: string): this {
    return this.putBytes(new TextEncoder().encode(s));
  }

  // خريطة امتيازات: عدد uint16 ثم (مفتاح uint16 + قيمة uint32)
  // مرتبة تصاعدياً بالمفتاح كما في putTreeMapUInt32.
  putTreeMapUInt32(map: Map<number, number>): this {
    const keys = [...map.keys()].sort((a, b) => a - b);
    this.putUint16(keys.length);
    for (const k of keys) {
      this.putUint16(k);
      this.putUint32(map.get(k) ?? 0);
    }
    return this;
  }

  pack(): Uint8Array {
    return new Uint8Array(this.bytes);
  }
}

function concatBytes(...parts: Uint8Array[]): Uint8Array {
  const total = parts.reduce((n, p) => n + p.length, 0);
  const out = new Uint8Array(total);
  let off = 0;
  for (const p of parts) {
    out.set(p, off);
    off += p.length;
  }
  return out;
}

async function hmacSha256(
  key: Uint8Array,
  message: Uint8Array,
): Promise<Uint8Array> {
  const k = await crypto.subtle.importKey(
    "raw",
    key as BufferSource,
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"],
  );
  const sig = await crypto.subtle.sign("HMAC", k, message as BufferSource);
  return new Uint8Array(sig);
}

// zlib deflate (RFC 1950) عبر CompressionStream("deflate") —
// نفس صيغة zlib.deflateSync في مرجع Agora الرسمي.
async function zlibDeflate(data: Uint8Array): Promise<Uint8Array> {
  const stream = new CompressionStream("deflate");
  const writer = stream.writable.getWriter();
  const writeDone = writer.write(data as BufferSource).then(() =>
    writer.close()
  );
  const chunks: Uint8Array[] = [];
  const reader = stream.readable.getReader();
  const readAll = (async () => {
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      if (value) chunks.push(value);
    }
  })();
  await Promise.all([writeDone, readAll]);
  return concatBytes(...chunks);
}

function base64Encode(data: Uint8Array): string {
  let s = "";
  const CHUNK = 0x8000;
  for (let i = 0; i < data.length; i += CHUNK) {
    s += String.fromCharCode(...data.subarray(i, i + CHUNK));
  }
  return btoa(s);
}

// ----------------------------------------------------------------
// بناء توكن RTC (AccessToken2 / 007) — دالة نقية قابلة للاختبار
// ----------------------------------------------------------------

const TOKEN_EXPIRE_SEC = 7200; // ساعتان
const PRIV_JOIN_CHANNEL = 1;
const PRIV_PUBLISH_AUDIO = 2;
const RTC_SERVICE_TYPE = 1;

export async function buildRtcToken(opts: {
  appId: string;
  appCertificate: string;
  channel: string;
  uid: number;
  issueTs: number;
  salt: number;
  expireSec?: number;
}): Promise<string> {
  const expire = opts.expireSec ?? TOKEN_EXPIRE_SEC;
  const certBytes = new TextEncoder().encode(opts.appCertificate);

  // مفتاح التوقيع بخطوتين كما في AccessToken2.__signing حرفياً.
  const step1 = await hmacSha256(
    new ByteBuf().putUint32(opts.issueTs).pack(),
    certBytes,
  );
  const signingKey = await hmacSha256(
    new ByteBuf().putUint32(opts.salt).pack(),
    step1,
  );

  // خدمة RTC: النوع + الامتيازات + القناة + uid كنص (0 يعني '').
  const privileges = new Map<number, number>([
    [PRIV_JOIN_CHANNEL, expire],
    [PRIV_PUBLISH_AUDIO, expire],
  ]);
  const service = new ByteBuf()
    .putUint16(RTC_SERVICE_TYPE)
    .putTreeMapUInt32(privileges)
    .putString(opts.channel)
    .putString(opts.uid === 0 ? "" : String(opts.uid))
    .pack();

  const signingInfo = concatBytes(
    new ByteBuf()
      .putString(opts.appId)
      .putUint32(opts.issueTs)
      .putUint32(expire)
      .putUint32(opts.salt)
      .putUint16(1) // خدمة واحدة
      .pack(),
    service,
  );

  const signature = await hmacSha256(signingKey, signingInfo);
  const content = concatBytes(
    new ByteBuf().putBytes(signature).pack(),
    signingInfo,
  );
  const compressed = await zlibDeflate(content);
  return "007" + base64Encode(compressed);
}

// ----------------------------------------------------------------
// اشتقاق uid ثابت من معرّف العميل (CRC32 — IEEE، جدول قياسي)
// ----------------------------------------------------------------

const CRC32_TABLE: Uint32Array = (() => {
  const table = new Uint32Array(256);
  for (let n = 0; n < 256; n++) {
    let c = n;
    for (let k = 0; k < 8; k++) {
      c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
    }
    table[n] = c >>> 0;
  }
  return table;
})();

export function crc32(text: string): number {
  const bytes = new TextEncoder().encode(text);
  let crc = 0xffffffff;
  for (const b of bytes) {
    crc = CRC32_TABLE[(crc ^ b) & 0xff] ^ (crc >>> 8);
  }
  return (crc ^ 0xffffffff) >>> 0;
}

// uid العميل: CRC32 لمعرّفه ضمن 1..2^31-1 (آمن لكل SDKs).
export function clientUid(clientId: string): number {
  const v = crc32(clientId) & 0x7fffffff;
  return v === 0 ? 1 : v;
}

// uid الإدارة لنفس القناة: CRC32 لمعرّف العميل مع لاحقة ":admin"،
// مضمون الاختلاف عن uid العميل.
export function adminUid(clientId: string): number {
  let v = crc32(clientId + ":admin") & 0x7fffffff;
  if (v === 0) v = 2;
  if (v === clientUid(clientId)) v = v >= 0x7fffffff ? 1 : v + 1;
  return v;
}

// ----------------------------------------------------------------
// استدعاء RPC عبر REST بالمفتاح العام (نفس نمط التطبيقات)
// ----------------------------------------------------------------

async function rpc(
  supabaseUrl: string,
  anonKey: string,
  fn: string,
  params: Record<string, unknown>,
): Promise<unknown> {
  const res = await fetch(`${supabaseUrl}/rest/v1/rpc/${fn}`, {
    method: "POST",
    headers: {
      "Content-Type": "application/json",
      "apikey": anonKey,
      "Authorization": `Bearer ${anonKey}`,
      "Accept": "application/json",
    },
    body: JSON.stringify(params),
  });
  if (!res.ok) {
    throw new Error(`rpc ${fn} http ${res.status}`);
  }
  const text = await res.text();
  if (!text) return null;
  try {
    return JSON.parse(text);
  } catch {
    return null;
  }
}

// صف أول من نتيجة RPC جدولية (مصفوفة) أو كائن مفرد، وإلا null.
function firstRow(data: unknown): Record<string, unknown> | null {
  if (Array.isArray(data)) {
    const r = data[0];
    return r && typeof r === "object" ? (r as Record<string, unknown>) : null;
  }
  if (data && typeof data === "object") return data as Record<string, unknown>;
  return null;
}

// ----------------------------------------------------------------
// خادم الدالة
// ----------------------------------------------------------------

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
      // الرد يحمل توكن مكالمة؛ لا يُخزَّن في أي وسيط أو متصفح.
      "Cache-Control": "no-store",
    },
  });
}

const CHANNEL_RE = /^ybc-call-([0-9a-fA-F-]{36})$/;

// تُستدعى فقط داخل بيئة Deno (Supabase Edge Functions)؛ الحارس
// يجعل الملف قابلاً للاستيراد والاختبار خارجها دون أثر جانبي.
if (typeof Deno !== "undefined" && typeof Deno.serve === "function") {
  Deno.serve(async (req: Request) => {
    if (req.method === "OPTIONS") {
      return new Response("ok", { headers: cors });
    }
    if (req.method !== "POST") return json({ error: "method" }, 405);

    const declaredLength = Number(req.headers.get("content-length") ?? 0);
    if (declaredLength > 16_384) return json({ error: "too_large" }, 413);

    let role = "", channel = "", callId = "";
    let mobile = "", clientPassword = "";
    let username = "", adminPassword = "";
    try {
      const b: unknown = await req.json();
      if (b === null || typeof b !== "object" || Array.isArray(b)) {
        return json({ error: "bad_json" }, 400);
      }
      const body = b as Record<string, unknown>;
      role = String(body.role ?? "").trim().toLowerCase();
      channel = String(body.channel ?? "").trim();
      callId = String(body.call_id ?? "").trim();
      mobile = String(body.mobile ?? "").trim();
      clientPassword = String(body.password ?? ""); // لا trim
      username = String(body.username ?? "").trim();
      adminPassword = String(body.password ?? ""); // لا trim
    } catch {
      return json({ error: "bad_json" }, 400);
    }

    const channelMatch = CHANNEL_RE.exec(channel);
    if (!channelMatch) return json({ error: "forbidden" }, 403);
    const channelClientId = channelMatch[1].toLowerCase();

    const appId = Deno.env.get("AGORA_APP_ID") ?? "";
    const appCertificate = Deno.env.get("AGORA_APP_CERTIFICATE") ?? "";
    const supabaseUrl = Deno.env.get("SUPABASE_URL") ?? "";
    const anonKey = Deno.env.get("SUPABASE_ANON_KEY") ?? "";
    if (!appId || !appCertificate || !supabaseUrl || !anonKey) {
      console.error("agora-token: missing env (AGORA_*/SUPABASE_*)");
      return json({ error: "config" }, 500);
    }

    let uid = 0;
    try {
      if (role === "client") {
        if (!mobile || !clientPassword) {
          return json({ error: "forbidden" }, 403);
        }
        // ١) بيانات الدخول صحيحة؟ client_check يرجع صف العميل
        //    (أو لا شيء/قيم null عند الخطأ).
        const check = firstRow(
          await rpc(supabaseUrl, anonKey, "client_check", {
            p_mobile: mobile,
            p_password: clientPassword,
          }),
        );
        const clientId = String(check?.id ?? "").toLowerCase();
        if (!clientId) return json({ error: "forbidden" }, 403);
        // ٢) القناة قناة هذا العميل نفسه حصراً.
        if (clientId !== channelClientId) {
          return json({ error: "forbidden" }, 403);
        }
        // ٣) توجد له مكالمة ringing فعلية على هذه القناة الآن
        //    (client_call_pending ترى ringing فقط وتختم
        //    المنتهية missed كأثر جانبي مقصود).
        const pending = await rpc(supabaseUrl, anonKey, "client_call_pending", {
          p_mobile: mobile,
          p_password: clientPassword,
        });
        const pendingRow = firstRow(pending);
        if (
          !pendingRow ||
          String(pendingRow.channel_name ?? "") !== channel
        ) {
          return json({ error: "forbidden" }, 403);
        }
        uid = clientUid(clientId);
      } else if (role === "admin") {
        if (!username || !adminPassword) {
          return json({ error: "forbidden" }, 403);
        }
        // ١) بيانات دخول إدارة صحيحة وبصلاحية chat.
        const has = await rpc(supabaseUrl, anonKey, "admin_has", {
          p_user: username,
          p_password: adminPassword,
          p_perm: "chat",
        });
        if (has !== true) return json({ error: "forbidden" }, 403);
        if (callId) {
          // ٢أ) بمعرّف المكالمة (الطريق المفضّل وترسله التطبيقات):
          //     admin_call_status يتحقق من الصلاحية، ونطابق القناة
          //     والحالة (ringing أو accepted) هنا.
          const st = firstRow(
            await rpc(supabaseUrl, anonKey, "admin_call_status", {
              p_user: username,
              p_password: adminPassword,
              p_call_id: callId,
            }),
          );
          const stStatus = String(st?.status ?? "");
          if (
            !st ||
            String(st.channel_name ?? "") !== channel ||
            (stStatus !== "ringing" && stStatus !== "accepted")
          ) {
            return json({ error: "forbidden" }, 403);
          }
        } else {
          // ٢ب) بلا معرّف مكالمة: القناة يجب أن تخص عميلاً حقيقياً
          //     ظاهراً في قائمة محادثات هذه الإدارة.
          const threads = await rpc(
            supabaseUrl,
            anonKey,
            "admin_chat_threads",
            { p_user: username, p_password: adminPassword },
          );
          const rows = Array.isArray(threads) ? threads : [];
          const known = rows.some(
            (r) =>
              r && typeof r === "object" &&
              String((r as Record<string, unknown>).client_id ?? "")
                  .toLowerCase() === channelClientId,
          );
          if (!known) return json({ error: "forbidden" }, 403);
        }
        uid = adminUid(channelClientId);
      } else {
        return json({ error: "forbidden" }, 403);
      }
    } catch (e) {
      console.error("agora-token: verification rpc failed:", String(e));
      return json({ error: "rpc" }, 500);
    }

    const issueTs = Math.floor(Date.now() / 1000);
    const salt = 1 +
      (crypto.getRandomValues(new Uint32Array(1))[0] % 99_999_999);
    const token = await buildRtcToken({
      appId,
      appCertificate,
      channel,
      uid,
      issueTs,
      salt,
      expireSec: TOKEN_EXPIRE_SEC,
    });
    return json({
      token,
      uid,
      channel,
      expire_at: issueTs + TOKEN_EXPIRE_SEC,
    });
  });
}
