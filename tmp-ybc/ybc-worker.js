/**
 * YBC Networks — Cloudflare Worker بديل تدفقات n8n Cloud
 * =====================================================
 * يستبدل ثلاثة تدفقات n8n الحالية بنفس المسارات ونفس شكل البيانات،
 * فلا يحتاج الموقع ولا التطبيق ولا نسخة الويب أي تعديل سوى تبديل النطاق:
 *
 *   1) POST /webhook/ybc-payment-submit  — تأكيد سداد (multipart):
 *      name, mobile, receipt_path, receipt (ملف)
 *      → يرفع الحوالة إلى Supabase Storage bucket «receipts» بالمسار نفسه
 *        الذي يبنيه العميل، ثم يُدخل صفاً في public.payments
 *        (name, mobile, receipt_path, status='جديد')، ثم إيميل إشعار
 *        إلى NOTIFY_EMAIL عبر Resend مع إرفاق الحوالة (اختياري).
 *   2) POST /webhook/ybc-request-submit  — طلب تركيب/صيانة (JSON):
 *      { name, mobile, area, type, notes }
 *      → يُدخل صفاً في public.requests (الحالة الافتراضية في القاعدة «جديد»)
 *        + إيميل إشعار اختياري.
 *   3) Cron يومي 06:00 UTC (9 صباحاً بتوقيت الرياض):
 *      إيميل ملخص بعدد السدادات والطلبات في آخر 24 ساعة.
 *   + GET /health → { ok: true }
 *
 * كل العملاء الحاليين (الموقع، تطبيق أندرويد، نسخة الويب) يكتفون بفحص
 * رمز HTTP (نجاح = 200–299) ويتجاهلون جسم الرد، لذلك يرد الـWorker
 * بـ JSON { ok: true }.
 *
 * ------------------------- خطوات النشر -------------------------
 * 1) لوحة Cloudflare → Workers & Pages → Create Worker → الصق هذا الملف
 *    كاملاً → Deploy. (أو عبر wrangler: ضع الملف باسم worker.js وانشر.)
 * 2) الأسرار (Settings → Variables and Secrets → Add → Secret):
 *      SUPABASE_URL               رابط مشروع Supabase (https://<ref>.supabase.co)
 *      SUPABASE_SERVICE_ROLE_KEY  مفتاح service role (سري — لا يخرج من هنا)
 *      NOTIFY_EMAIL               إيميل الإدارة الذي تصله الإشعارات
 *      RESEND_API_KEY             (اختياري) مفتاح Resend لإرسال الإيميلات؛
 *                                 بدونه يعمل كل شيء ويُتخطى الإيميل بصمت.
 *      RESEND_FROM                (اختياري) عنوان المُرسل، الافتراضي:
 *                                 "YBC Networks <onboarding@resend.dev>"
 *                                 (مُرسل Resend التجريبي يصل فقط لإيميل صاحب
 *                                 حساب Resend؛ للنطاق الموثّق غيّره هنا.)
 * 3) الـCron يُضبط من لوحة Cloudflare: Settings → Triggers →
 *    Cron Triggers → Add → التعبير: 0 6 * * *
 *    (06:00 UTC = 9:00 صباحاً بتوقيت الرياض طوال السنة).
 *    أو في wrangler.toml:
 *      [triggers]
 *      crons = ["0 6 * * *"]
 * 4) بعد النشر: بدّل قيمة PAYMENT_SUBMIT_URL وREQUEST_SUBMIT_URL في
 *    الموقع والتطبيق ونسخة الويب إلى نطاق الـWorker الجديد بنفس المسارين
 *    /webhook/ybc-payment-submit و/webhook/ybc-request-submit، واختبر
 *    بسداد تجريبي كامل قبل إيقاف n8n.
 *
 * لا توجد أي قيم حقيقية أو مفاتيح داخل هذا الملف — كل شيء من env.
 */

const CORS_HEADERS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
  "Access-Control-Allow-Headers": "Content-Type, Authorization, Accept",
  "Access-Control-Max-Age": "86400",
};

function jsonResponse(body, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json; charset=utf-8", ...CORS_HEADERS },
  });
}

/** ترويسات Supabase بمفتاح service role (يتجاوز RLS — للخادم فقط). */
function supabaseHeaders(env, extra = {}) {
  return {
    apikey: env.SUPABASE_SERVICE_ROLE_KEY,
    Authorization: `Bearer ${env.SUPABASE_SERVICE_ROLE_KEY}`,
    ...extra,
  };
}

/** إدخال صف عبر PostgREST. يرمي عند الفشل. */
async function insertRow(env, table, row) {
  const res = await fetch(`${env.SUPABASE_URL}/rest/v1/${table}`, {
    method: "POST",
    headers: supabaseHeaders(env, {
      "Content-Type": "application/json",
      Prefer: "return=minimal",
    }),
    body: JSON.stringify(row),
  });
  if (!res.ok) {
    throw new Error(`insert ${table} failed: ${res.status} ${await res.text()}`);
  }
}

/** عدد الصفوف المنشأة منذ لحظة معينة عبر PostgREST (content-range). */
async function countSince(env, table, sinceIso) {
  const url =
    `${env.SUPABASE_URL}/rest/v1/${table}` +
    `?select=id&created_at=gte.${encodeURIComponent(sinceIso)}`;
  const res = await fetch(url, {
    headers: supabaseHeaders(env, { Prefer: "count=exact", Range: "0-0" }),
  });
  if (!res.ok) throw new Error(`count ${table} failed: ${res.status}`);
  const range = res.headers.get("content-range") || "";
  const total = parseInt(range.split("/")[1], 10);
  return Number.isFinite(total) ? total : 0;
}

/** ArrayBuffer → base64 على دفعات (آمن للملفات الكبيرة). */
function toBase64(buffer) {
  const bytes = new Uint8Array(buffer);
  let binary = "";
  const CHUNK = 0x8000;
  for (let i = 0; i < bytes.length; i += CHUNK) {
    binary += String.fromCharCode.apply(null, bytes.subarray(i, i + CHUNK));
  }
  return btoa(binary);
}

/**
 * إرسال إيميل عبر Resend. اختياري بالكامل: إن غاب RESEND_API_KEY أو
 * NOTIFY_EMAIL يُتخطى بصمت، وأي فشل يُسجَّل فقط ولا يُفشل الطلب الأصلي.
 */
async function sendEmail(env, { subject, text, attachments }) {
  if (!env.RESEND_API_KEY || !env.NOTIFY_EMAIL) return;
  try {
    const res = await fetch("https://api.resend.com/emails", {
      method: "POST",
      headers: {
        Authorization: `Bearer ${env.RESEND_API_KEY}`,
        "Content-Type": "application/json",
      },
      body: JSON.stringify({
        from: env.RESEND_FROM || "YBC Networks <onboarding@resend.dev>",
        to: [env.NOTIFY_EMAIL],
        subject,
        text,
        ...(attachments && attachments.length ? { attachments } : {}),
      }),
    });
    if (!res.ok) {
      console.error("resend failed:", res.status, await res.text());
    }
  } catch (e) {
    console.error("resend error:", e);
  }
}

/** تشغيل مهمة في الخلفية بعد الرد إن توفر ctx.waitUntil، وإلا انتظارها. */
async function inBackground(ctx, promise) {
  if (ctx && typeof ctx.waitUntil === "function") ctx.waitUntil(promise);
  else await promise;
}

/** تنظيف مسار التخزين القادم من العميل (يمنع .. وأي محارف غريبة). */
function safeReceiptPath(rawPath, fileName) {
  if (rawPath) {
    const cleaned = String(rawPath)
      .split("/")
      .map((seg) => seg.replace(/[^A-Za-z0-9._-]/g, ""))
      .filter((seg) => seg && seg !== "." && seg !== "..")
      .join("/");
    if (cleaned) return cleaned;
  }
  const date = new Date().toISOString().slice(0, 10);
  const ext = (fileName && fileName.split(".").pop()) || "jpg";
  return `${date}/${Date.now()}-${Math.floor(100000 + Math.random() * 900000)}.${ext.toLowerCase()}`;
}

function encodePath(path) {
  return path.split("/").map(encodeURIComponent).join("/");
}

/* ------------------------- تأكيد السداد ------------------------- */
async function handlePayment(request, env, ctx) {
  let form;
  try {
    form = await request.formData();
  } catch (e) {
    return jsonResponse({ ok: false, error: "expected multipart/form-data" }, 400);
  }

  const name = String(form.get("name") || "").trim();
  const mobile = String(form.get("mobile") || "").trim();
  if (!name || !mobile) {
    return jsonResponse({ ok: false, error: "name and mobile are required" }, 400);
  }

  const file = form.get("receipt");
  const hasFile = file && typeof file === "object" && typeof file.arrayBuffer === "function" && file.size > 0;
  const receiptPath = safeReceiptPath(form.get("receipt_path"), hasFile ? file.name : null);

  let fileBuffer = null;
  let fileType = "application/octet-stream";
  let fileName = `receipt.${receiptPath.split(".").pop() || "jpg"}`;

  if (hasFile) {
    fileBuffer = await file.arrayBuffer();
    fileType = file.type || fileType;
    if (file.name) fileName = file.name;

    // رفع الحوالة إلى Supabase Storage (bucket: receipts) بمفتاح service role.
    // x-upsert: true حتى لا تفشل إعادة محاولة العميل إن كان الرفع الأول نجح.
    const upload = await fetch(
      `${env.SUPABASE_URL}/storage/v1/object/receipts/${encodePath(receiptPath)}`,
      {
        method: "POST",
        headers: supabaseHeaders(env, {
          "Content-Type": fileType,
          "x-upsert": "true",
        }),
        body: fileBuffer,
      }
    );
    if (!upload.ok) {
      console.error("storage upload failed:", upload.status, await upload.text());
      return jsonResponse({ ok: false, error: "receipt upload failed" }, 502);
    }
  }

  // إدخال صف السداد بنفس حقول تدفق n8n؛ الحالة «جديد» = بانتظار مراجعة الإدارة
  // (نفس ما تعدّه دالة admin_stats سداداً معلّقاً، والمراجعة تحوّله مقبول/مرفوض).
  await insertRow(env, "payments", {
    name,
    mobile,
    receipt_path: receiptPath,
    status: "جديد",
  });

  // إيميل إشعار مع إرفاق الحوالة — اختياري ولا يُفشل الطلب.
  await inBackground(
    ctx,
    sendEmail(env, {
      subject: `تأكيد سداد جديد — ${name} (${mobile})`,
      text:
        `وصل تأكيد سداد جديد في YBC Networks\n\n` +
        `الاسم: ${name}\nرقم الجوال: ${mobile}\n` +
        `مسار الحوالة: ${receiptPath}\nالحالة: جديد (بانتظار المراجعة)\n\n` +
        `راجعه من تطبيق «إدارة YBC».`,
      attachments:
        fileBuffer !== null
          ? [{ filename: fileName, content: toBase64(fileBuffer) }]
          : undefined,
    })
  );

  return jsonResponse({ ok: true });
}

/* ------------------------- طلب تركيب/صيانة ------------------------- */
async function handleRequest(request, env, ctx) {
  let data;
  try {
    data = await request.json();
  } catch (e) {
    return jsonResponse({ ok: false, error: "expected JSON body" }, 400);
  }

  const row = {
    name: String(data.name || "").trim(),
    mobile: String(data.mobile || "").trim(),
    area: String(data.area || "").trim(),
    type: String(data.type || "").trim(),
    notes: String(data.notes || "").trim(),
  };
  if (!row.name || !row.mobile) {
    return jsonResponse({ ok: false, error: "name and mobile are required" }, 400);
  }

  // الحالة تترك لافتراضي القاعدة («جديد») كما في إنشاء الطلب من داخل التطبيق.
  await insertRow(env, "requests", row);

  await inBackground(
    ctx,
    sendEmail(env, {
      subject: `طلب جديد (${row.type || "—"}) — ${row.name} (${row.mobile})`,
      text:
        `وصل طلب جديد في YBC Networks\n\n` +
        `الاسم: ${row.name}\nرقم الجوال: ${row.mobile}\n` +
        `المنطقة: ${row.area || "—"}\nنوع الطلب: ${row.type || "—"}\n` +
        `ملاحظات: ${row.notes || "—"}\n\n` +
        `تابعه من تطبيق «إدارة YBC».`,
    })
  );

  return jsonResponse({ ok: true });
}

/* ------------------------- الملخص اليومي ------------------------- */
async function handleDailySummary(env) {
  if (!env.RESEND_API_KEY || !env.NOTIFY_EMAIL) return; // يتخطى بصمت
  const since = new Date(Date.now() - 24 * 60 * 60 * 1000).toISOString();
  try {
    const [payments, requests] = await Promise.all([
      countSince(env, "payments", since),
      countSince(env, "requests", since),
    ]);
    await sendEmail(env, {
      subject: "ملخص YBC Networks اليومي",
      text:
        `ملخص آخر 24 ساعة — YBC Networks\n\n` +
        `تأكيدات سداد جديدة: ${payments}\n` +
        `طلبات تركيب/صيانة جديدة: ${requests}\n\n` +
        `التفاصيل في تطبيق «إدارة YBC».`,
    });
  } catch (e) {
    console.error("daily summary failed:", e);
  }
}

export default {
  async fetch(request, env, ctx) {
    const url = new URL(request.url);

    if (request.method === "OPTIONS") {
      return new Response(null, { status: 204, headers: CORS_HEADERS });
    }

    try {
      if (request.method === "GET" && url.pathname === "/health") {
        return jsonResponse({ ok: true });
      }
      if (request.method === "POST" && url.pathname === "/webhook/ybc-payment-submit") {
        return await handlePayment(request, env, ctx);
      }
      if (request.method === "POST" && url.pathname === "/webhook/ybc-request-submit") {
        return await handleRequest(request, env, ctx);
      }
      return jsonResponse({ ok: false, error: "not found" }, 404);
    } catch (e) {
      console.error("worker error:", e);
      return jsonResponse({ ok: false, error: "internal error" }, 500);
    }
  },

  // Cron Trigger: 0 6 * * * (06:00 UTC = 9 صباحاً الرياض) — يُضبط من اللوحة.
  async scheduled(event, env, ctx) {
    await inBackground(ctx, handleDailySummary(env));
  },
};
