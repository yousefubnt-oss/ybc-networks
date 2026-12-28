-- YBC Networks — وسائط الشات (صور/ملفات/صوت) + مكالمات Agora الصوتية (2026-12-28)
--
-- تعليمات التنفيذ للوالد (مرة واحدة):
--   Supabase ← مشروع ybc-networks ← SQL Editor ← New query ←
--   الصق هذا الملف كاملاً ← Run. المتوقع: Success دون أخطاء.
--
-- ⚠️ ترتيب التنفيذ (مهم جداً):
--   هذا الملف يُنفَّذ أخيراً بعد:
--     1) ybc-chat.sql            (جدولا الشات ودوال الشات الثلاث عشرة)
--     2) ybc-chat-auto-reply.sql (الرد الآلي داخل client_chat_send)
--   هذا الملف يبني على أحدث تعريف لـ client_chat_send (نسخة الرد
--   الآلي) ويوسّعه بالوسائط دون أن يفقده. تنبيه العكس: إعادة تشغيل
--   ybc-chat.sql أو ybc-chat-auto-reply.sql بعد هذا الملف تُرجع
--   دوال الرسائل لنسخ بلا أعمدة وسائط (وتفقد client_chat_messages
--   أعمدة media_* في إرجاعها)؛ عندها أعد تشغيل هذا الملف بعدهما
--   ليعود كل شيء. إعادة تشغيل هذا الملف نفسه آمنة ولا تحذف بيانات.
--
-- ما يضيفه:
--   أ) أعمدة وسائط على chat_messages: media_path وmedia_kind
--      ('image'/'file'/'audio') وmedia_name وmedia_mime و
--      media_size وmedia_duration_sec. رسائل النص القائمة لا
--      تتغير (أعمدتها فارغة).
--   ب) دالتا إرسال وسائط جديدتان: client_chat_send_media
--      وadmin_chat_send_media. نسخة العميل تحمل منطق الرد الآلي
--      نفسه: أول رسالة (نصاً كانت أو وسيطاً) في محادثة فارغة
--      تُدرج بعدها الرد الآلي مرة واحدة فقط.
--      client_chat_messages وadmin_chat_messages أُعيد تعريفهما
--      ليرجعا أعمدة الوسائط أيضاً (حذف + إعادة لأن تغيير نوع
--      الإرجاع لا يقبله create or replace)، وadmin_chat_threads
--      أُعيد تعريفها لترجع last_media_kind لمعاينة نوع آخر رسالة.
--      التطبيقات القديمة تتجاهل الأعمدة الإضافية فلا تنكسر.
--   ج) bucket تخزين خاص chat-media (public=false) وسياسات رفع
--      فقط لـ anon/authenticated (المسار يبدأ بمعرّف العميل،
--      والدوال تتحقق من البادئة عند الإرسال). القراءة لا تتم إلا
--      بروابط موقّعة قصيرة العمر من Edge Function chat-media-url
--      (ملف ybc-chat-media-edge-function.ts) بعد التحقق أن
--      المسار يخص رسالة في محادثة يراها طالب الرابط فعلاً.
--      لا service_role في أي تطبيق.
--   د) حذف تلقائي للوسائط بعد 30 يوماً (قرار يوسف حتى لا يمتلئ
--      التخزين المجاني): العمود media_expired على الرسائل، ودالة
--      chat_media_cleanup() تحذف ملفات bucket chat-media الأقدم
--      من 30 يوماً (حذف صفوف storage.objects يحذف الملفات
--      فعلياً في Supabase) وتعلّم رسائلها media_expired=true
--      دون حذف أي نص محادثة، فتعرض التطبيقات «انتهت صلاحية
--      الوسائط» بدل الوسيط. الجدولة في نهاية الملف عبر pg_cron
--      يومياً 03:15 إن كانت الإضافة متاحة، وبديلها Edge Function
--      chat-media-cleanup (ملف ybc-chat-media-cleanup-edge-
--      function.ts) لمن يفضّل جدولة خارجية.
--   هـ) جدول مكالمات chat_calls ودوالها الست: الإدارة وحدها تبدأ
--      (admin_call_start)، العميل يرى الواردة (client_call_pending)
--      ويقبل/يرفض (client_call_respond)، الإدارة تتابع الحالة
--      (admin_call_status)، والإنهاء من الطرفين (admin_call_end
--      وclient_call_end). اسم قناة Agora فريد لكل عميل:
--      'ybc-call-' + client_id. المكالمة الصوتية نفسها عبر Agora
--      (وضع Testing بلا شهادة: joinChannel بلا توكن)، وهذا الملف
--      يدير «الرنين والقبول والرفض» فقط. مكالمة نشطة واحدة لكل
--      عميل (قيد فريد جزئي)، والرنين الأقدم من 120 ثانية يُختم
--      missed تلقائياً عند أول فحص لاحق.
--
-- قبل تنفيذ هذا الملف: التطبيقان يعملان كما هما (نصوص الشات
-- والرد الآلي والترحيب والإنهاء)، والوسائط والمكالمات تظهر
-- «غير مفعّلة بعد» دون انكسار. بعد تنفيذه (ونشر Edge Function
-- chat-media-url لروابط العرض/التحميل) تعمل الوسائط والمكالمات
-- فوراً. رفع الملفات نفسه يتم مباشرة إلى bucket chat-media
-- بمفتاح التطبيق العام وسياسة الرفع أدناه.

create extension if not exists pgcrypto;

-- ===== أ) أعمدة الوسائط على chat_messages =====
alter table public.chat_messages add column if not exists media_path text;
alter table public.chat_messages add column if not exists media_kind text;
alter table public.chat_messages add column if not exists media_name text;
alter table public.chat_messages add column if not exists media_mime text;
alter table public.chat_messages add column if not exists media_size bigint;
alter table public.chat_messages add column if not exists media_duration_sec integer;
alter table public.chat_messages add column if not exists media_expired boolean not null default false;

-- قيود معقولة على الوسائط، NOT VALID كنمط المشروع (لا فشل بسبب
-- صف قديم، وتُفرض على كل إدخال جديد). تُستبدل دائماً بنفس
-- الأسماء حتى تبقى إعادة التشغيل آمنة.
do $$
begin
  alter table public.chat_messages
    drop constraint if exists chat_messages_media_kind_check;
  alter table public.chat_messages
    add constraint chat_messages_media_kind_check
    check (media_kind is null or media_kind in ('image', 'file', 'audio')) not valid;
  alter table public.chat_messages
    drop constraint if exists chat_messages_media_pair_check;
  alter table public.chat_messages
    add constraint chat_messages_media_pair_check
    check ((media_path is null) = (media_kind is null)) not valid;
  alter table public.chat_messages
    drop constraint if exists chat_messages_media_size_check;
  alter table public.chat_messages
    add constraint chat_messages_media_size_check
    check (media_size is null or media_size between 1 and 10485760) not valid;
  alter table public.chat_messages
    drop constraint if exists chat_messages_media_duration_check;
  alter table public.chat_messages
    add constraint chat_messages_media_duration_check
    check (media_duration_sec is null or media_duration_sec between 1 and 3600) not valid;
end;
$$;

create index if not exists chat_messages_media_path_idx
  on public.chat_messages (media_path)
  where media_path is not null;

-- ===== ب) bucket الوسائط وسياسات الرفع =====
-- bucket خاص: القراءة بروابط موقّعة من Edge Function فقط
-- (service_role يتجاوز السياسات أصلاً). الرفع لـ anon/
-- authenticated بمفتاح التطبيق العام، والمسار إلزامي بصيغة
-- <client_id>/<اسم-ملف>، ودالتا الإرسال تتحققان من البادئة
-- ومن أن العميل/المحادثة حقيقيان قبل قبول أي رسالة وسيط،
-- فمسار بلا رسالة مقبولة لا يظهر لأحد ولا يُوقَّع رابطه.
insert into storage.buckets (id, name, public)
values ('chat-media', 'chat-media', false)
on conflict (id) do nothing;

do $$
begin
  drop policy if exists "ybc chat media upload" on storage.objects;
  create policy "ybc chat media upload"
    on storage.objects for insert
    to anon, authenticated
    with check (
      bucket_id = 'chat-media'
      and (storage.foldername(name))[1] ~ '^[0-9a-fA-F-]{36}$'
    );
  drop policy if exists "ybc chat media replace" on storage.objects;
  create policy "ybc chat media replace"
    on storage.objects for update
    to anon, authenticated
    using (bucket_id = 'chat-media')
    with check (
      bucket_id = 'chat-media'
      and (storage.foldername(name))[1] ~ '^[0-9a-fA-F-]{36}$'
    );
  -- لا سياسة select/delete عمداً: لا قراءة مباشرة ولا حذف من
  -- التطبيقات؛ العرض والتحميل بروابط موقّعة قصيرة العمر فقط.
end;
$$;

-- ===== ج) إرجاع الرسائل مع الوسائط (حذف + إعادة لتغيّر الإرجاع) =====
drop function if exists public.client_chat_messages(text, text);
drop function if exists public.admin_chat_messages(text, text, uuid);
drop function if exists public.admin_chat_threads(text, text);

-- رسائل أحدث محادثة للعميل مع أعمدة الوسائط. نفس سلوك النسخة
-- السابقة حرفياً (أحدث 200 تصاعدياً، أحدث محادثة فقط).
create or replace function public.client_chat_messages(p_mobile text, p_password text)
returns table (id uuid, sender text, body text, created_at timestamptz,
               read_by_client boolean, read_by_admin boolean,
               media_path text, media_kind text, media_name text,
               media_mime text, media_size bigint, media_duration_sec integer,
               media_expired boolean)
language sql stable security definer set search_path = public, extensions
as $$
  select s.id, s.sender, s.body, s.created_at, s.read_by_client, s.read_by_admin,
         s.media_path, s.media_kind, s.media_name, s.media_mime,
         s.media_size, s.media_duration_sec, s.media_expired
  from (
    select m.id, m.sender, m.body, m.created_at, m.read_by_client, m.read_by_admin,
           m.media_path, m.media_kind, m.media_name, m.media_mime,
           m.media_size, m.media_duration_sec, m.media_expired
    from public.client_check(p_mobile, p_password) c
    join lateral (
      select cv.id
      from public.chat_conversations cv
      where c.id is not null and cv.client_id = c.id
      order by cv.created_at desc, cv.id desc
      limit 1
    ) latest on true
    join public.chat_messages m on m.conversation_id = latest.id
    order by m.created_at desc, m.id desc
    limit 200
  ) s
  order by s.created_at asc, s.id asc;
$$;
revoke all on function public.client_chat_messages(text,text) from public;
grant execute on function public.client_chat_messages(text,text) to anon, authenticated;

-- رسائل محادثة بعينها للإدارة مع أعمدة الوسائط (صلاحية chat).
create or replace function public.admin_chat_messages(p_user text, p_password text, p_conversation_id uuid)
returns table (id uuid, sender text, body text, created_at timestamptz,
               read_by_client boolean, read_by_admin boolean,
               media_path text, media_kind text, media_name text,
               media_mime text, media_size bigint, media_duration_sec integer,
               media_expired boolean)
language sql stable security definer set search_path = public, extensions
as $$
  with auth as materialized (
    select public.admin_has(p_user, p_password, 'chat') as ok
  )
  select s.id, s.sender, s.body, s.created_at, s.read_by_client, s.read_by_admin,
         s.media_path, s.media_kind, s.media_name, s.media_mime,
         s.media_size, s.media_duration_sec, s.media_expired
  from (
    select m.id, m.sender, m.body, m.created_at, m.read_by_client, m.read_by_admin,
           m.media_path, m.media_kind, m.media_name, m.media_mime,
           m.media_size, m.media_duration_sec, m.media_expired
    from public.chat_messages m, auth
    where auth.ok
      and m.conversation_id = p_conversation_id
    order by m.created_at desc, m.id desc
    limit 200
  ) s
  order by s.created_at asc, s.id asc;
$$;
revoke all on function public.admin_chat_messages(text,text,uuid) from public;
grant execute on function public.admin_chat_messages(text,text,uuid) to anon, authenticated;

-- قائمة المحادثات مع نوع آخر وسيط (last_media_kind) حتى تعرض
-- المعاينة «📷 صورة / 🎤 رسالة صوتية / 📎 ملف» بدل نص فارغ.
-- بقية الأعمدة والترتيب والصلاحية كما في ybc-chat.sql حرفياً.
create or replace function public.admin_chat_threads(p_user text, p_password text)
returns table (conversation_id uuid, client_id uuid, client_name text,
               mobile text, area text, status text, ended_at timestamptz,
               last_body text, last_sender text, last_at timestamptz,
               unread_count integer, last_media_kind text)
language sql stable security definer set search_path = public, extensions
as $$
  with auth as materialized (
    select public.admin_has(p_user, p_password, 'chat') as ok
  )
  select cv.id, c.id, c.name, c.mobile, c.area,
         cv.status, cv.ended_at,
         lm.body, lm.sender, lm.created_at,
         coalesce(u.unread_count, 0)::integer,
         lm.media_kind
  from public.clients c
  cross join auth
  left join public.chat_conversations cv on cv.client_id = c.id
  left join lateral (
    select m.body, m.sender, m.created_at, m.media_kind
    from public.chat_messages m
    where m.conversation_id = cv.id
    order by m.created_at desc, m.id desc
    limit 1
  ) lm on true
  left join lateral (
    select count(*)::integer as unread_count
    from public.chat_messages m
    where m.conversation_id = cv.id
      and m.sender = 'client'
      and not m.read_by_admin
  ) u on true
  where auth.ok
  order by lm.created_at desc nulls last, c.name asc,
           cv.created_at desc nulls last;
$$;
revoke all on function public.admin_chat_threads(text,text) from public;
grant execute on function public.admin_chat_threads(text,text) to anon, authenticated;

-- ===== د) إرسال وسيط من العميل (مع الرد الآلي) =====
-- نفس منطق client_chat_send بنسخة الرد الآلي (ybc-chat-auto-reply)
-- حرفياً — إيجاد/إنشاء المحادثة المفتوحة، قفل الصف، فحص الفراغ،
-- إدراج الرد الآلي مرة واحدة بعد أول رسالة في محادثة فارغة —
-- لكن الرسالة وسيط: body يُخزَّن تعليق العميل إن كتبه، وإلا
-- وسماً افتراضياً حسب النوع (حتى يبقى قيد طول body سعيداً
-- وترى التطبيقات القديمة وسماً مفهوماً). تحقق إضافي: النوع
-- من الثلاثة، والحجم 1..10MB، والمسار يبدأ بمعرّف العميل
-- نفسه وبصيغة آمنة (لا .. ولا روابط)، ومدة الصوت 1..3600.
-- يرجع uuid الرسالة أو null عند أي رفض (مثل send النصية).
create or replace function public.client_chat_send_media(
  p_mobile text, p_password text,
  p_media_path text, p_media_kind text, p_media_name text,
  p_media_mime text, p_media_size bigint, p_duration_sec integer,
  p_caption text
)
returns uuid
language plpgsql security definer set search_path = public, extensions
as $$
declare
  v_client_id uuid;
  v_conv uuid;
  v_status text;
  v_id uuid;
  v_created_at timestamptz;
  v_was_empty boolean;
  v_kind text := lower(btrim(coalesce(p_media_kind, '')));
  v_path text := btrim(coalesce(p_media_path, ''));
  v_body text := btrim(coalesce(p_caption, ''));
begin
  select c.id into v_client_id from public.client_check(p_mobile, p_password) c;
  if v_client_id is null then return null; end if;
  if v_kind not in ('image', 'file', 'audio') then return null; end if;
  if p_media_size is null or p_media_size not between 1 and 10485760 then return null; end if;
  if v_kind = 'audio' and (p_duration_sec is null or p_duration_sec not between 1 and 3600) then
    return null;
  end if;
  if v_path = '' or v_path <> v_client_id::text || '/' || split_part(v_path, '/', 2)
     or split_part(v_path, '/', 2) = ''
     or array_length(string_to_array(v_path, '/'), 1) <> 2
     or v_path like '%..%' or v_path like '%://%' or v_path like '/%'
     or v_path ~ '[\u0000-\u001f\u007f]' then
    return null;
  end if;
  if char_length(v_body) > 2000 then return null; end if;
  if v_body = '' then
    v_body := case v_kind
      when 'image' then '📷 صورة'
      when 'audio' then '🎤 رسالة صوتية'
      else '📎 ملف: ' || coalesce(nullif(btrim(coalesce(p_media_name, '')), ''), 'ملف')
    end;
  end if;
  select cv.id, cv.status into v_conv, v_status
    from public.chat_conversations cv
   where cv.client_id = v_client_id
   order by cv.created_at desc, cv.id desc
   limit 1
     for update;
  if v_conv is not null and v_status = 'ended' then return null; end if;
  if v_conv is null then
    begin
      insert into public.chat_conversations (client_id, status)
      values (v_client_id, 'open')
      returning id into v_conv;
    exception when unique_violation then
      select cv.id into v_conv
        from public.chat_conversations cv
       where cv.client_id = v_client_id
         and cv.status = 'open'
       order by cv.created_at desc, cv.id desc
       limit 1
         for update;
      if v_conv is null then return null; end if;
    end;
  end if;
  -- فحص الفراغ بعد قفل الصف وداخل نفس المعاملة (كما في الرد الآلي).
  v_was_empty := not exists (
    select 1 from public.chat_messages m
     where m.conversation_id = v_conv
  );
  insert into public.chat_messages
    (client_id, conversation_id, sender, body, read_by_client, read_by_admin,
     media_path, media_kind, media_name, media_mime, media_size, media_duration_sec)
  values
    (v_client_id, v_conv, 'client', v_body, true, false,
     v_path, v_kind, nullif(btrim(coalesce(p_media_name, '')), ''),
     nullif(btrim(coalesce(p_media_mime, '')), ''),
     p_media_size, case when v_kind = 'audio' then p_duration_sec else null end)
  returning id, created_at into v_id, v_created_at;
  if v_was_empty then
    -- رد آلي واحد فقط، في نفس المعاملة، وبعد الرسالة بميلي ثانية
    -- حتى يترتب بعدها دائماً في العرض (نفس نص ونسخة الرد الآلي).
    insert into public.chat_messages
      (client_id, conversation_id, sender, body, created_at, read_by_client, read_by_admin)
    values
      (v_client_id, v_conv, 'system',
       'هلا وغلا 🌹

نرجو منك الانتظار لحظات، وسيقوم أحد ممثلي خدمة العملاء بالرد عليك قريباً.

شاكرين لك حسن انتظارك ❤️',
       v_created_at + interval '1 millisecond', false, true);
  end if;
  return v_id;
end;
$$;
revoke all on function public.client_chat_send_media(text,text,text,text,text,text,bigint,integer,text) from public;
grant execute on function public.client_chat_send_media(text,text,text,text,text,text,bigint,integer,text) to anon, authenticated;

-- ===== هـ) إرسال وسيط من الإدارة =====
-- صلاحية chat + محادثة مفتوحة + نفس تحققات النوع/الحجم/المسار
-- (المسار يبدأ بمعرّف عميل المحادثة). body افتراضي كنسخة العميل.
create or replace function public.admin_chat_send_media(
  p_user text, p_password text, p_conversation_id uuid,
  p_media_path text, p_media_kind text, p_media_name text,
  p_media_mime text, p_media_size bigint, p_duration_sec integer,
  p_caption text
)
returns uuid
language plpgsql security definer set search_path = public, extensions
as $$
declare
  v_client_id uuid;
  v_status text;
  v_id uuid;
  v_kind text := lower(btrim(coalesce(p_media_kind, '')));
  v_path text := btrim(coalesce(p_media_path, ''));
  v_body text := btrim(coalesce(p_caption, ''));
begin
  if not public.admin_has(p_user, p_password, 'chat') then return null; end if;
  if v_kind not in ('image', 'file', 'audio') then return null; end if;
  if p_media_size is null or p_media_size not between 1 and 10485760 then return null; end if;
  if v_kind = 'audio' and (p_duration_sec is null or p_duration_sec not between 1 and 3600) then
    return null;
  end if;
  if char_length(v_body) > 2000 then return null; end if;
  select cv.client_id, cv.status into v_client_id, v_status
    from public.chat_conversations cv
   where cv.id = p_conversation_id
     for update;
  if v_client_id is null or v_status <> 'open' then return null; end if;
  if v_path = '' or v_path <> v_client_id::text || '/' || split_part(v_path, '/', 2)
     or split_part(v_path, '/', 2) = ''
     or array_length(string_to_array(v_path, '/'), 1) <> 2
     or v_path like '%..%' or v_path like '%://%' or v_path like '/%'
     or v_path ~ '[\u0000-\u001f\u007f]' then
    return null;
  end if;
  if v_body = '' then
    v_body := case v_kind
      when 'image' then '📷 صورة'
      when 'audio' then '🎤 رسالة صوتية'
      else '📎 ملف: ' || coalesce(nullif(btrim(coalesce(p_media_name, '')), ''), 'ملف')
    end;
  end if;
  insert into public.chat_messages
    (client_id, conversation_id, sender, body, read_by_client, read_by_admin,
     media_path, media_kind, media_name, media_mime, media_size, media_duration_sec)
  values
    (v_client_id, p_conversation_id, 'admin', v_body, false, true,
     v_path, v_kind, nullif(btrim(coalesce(p_media_name, '')), ''),
     nullif(btrim(coalesce(p_media_mime, '')), ''),
     p_media_size, case when v_kind = 'audio' then p_duration_sec else null end)
  returning id into v_id;
  return v_id;
end;
$$;
revoke all on function public.admin_chat_send_media(text,text,uuid,text,text,text,text,bigint,integer,text) from public;
grant execute on function public.admin_chat_send_media(text,text,uuid,text,text,text,text,bigint,integer,text) to anon, authenticated;

-- ===== و) مكالمات Agora الصوتية =====
-- سجل مكالمة لكل محاولة: الإدارة تبدأ (ringing)، العميل يقبل
-- (accepted) أو يرفض (rejected)، لا رد خلال 120 ثانية (missed)،
-- إلغاء الإدارة أثناء الرنين (cancelled)، انتهاء بعد القبول
-- (ended). الصوت نفسه عبر قناة Agora باسم channel_name.
create table if not exists public.chat_calls (
  id uuid primary key default gen_random_uuid(),
  client_id uuid not null references public.clients(id) on delete cascade,
  conversation_id uuid not null references public.chat_conversations(id) on delete cascade,
  channel_name text not null,
  started_by text not null,
  status text not null default 'ringing'
    check (status in ('ringing', 'accepted', 'rejected', 'missed', 'cancelled', 'ended')),
  created_at timestamptz not null default now(),
  responded_at timestamptz,
  ended_at timestamptz
);
alter table public.chat_calls add column if not exists client_id uuid references public.clients(id) on delete cascade;
alter table public.chat_calls add column if not exists conversation_id uuid references public.chat_conversations(id) on delete cascade;
alter table public.chat_calls add column if not exists channel_name text;
alter table public.chat_calls add column if not exists started_by text;
alter table public.chat_calls add column if not exists status text not null default 'ringing';
alter table public.chat_calls add column if not exists created_at timestamptz not null default now();
alter table public.chat_calls add column if not exists responded_at timestamptz;
alter table public.chat_calls add column if not exists ended_at timestamptz;

alter table public.chat_calls enable row level security;
revoke all on public.chat_calls from anon, authenticated;

do $$
begin
  if not exists (select 1 from pg_constraint
                 where conname = 'chat_calls_status_check'
                   and conrelid = 'public.chat_calls'::regclass) then
    alter table public.chat_calls
      add constraint chat_calls_status_check
      check (status in ('ringing', 'accepted', 'rejected', 'missed', 'cancelled', 'ended')) not valid;
  end if;
end;
$$;

create index if not exists chat_calls_client_created_idx
  on public.chat_calls (client_id, created_at desc);
-- مكالمة نشطة واحدة (ringing/accepted) لكل عميل في أي لحظة.
create unique index if not exists chat_calls_one_active_per_client_idx
  on public.chat_calls (client_id)
  where status in ('ringing', 'accepted');

-- ختم الرنين المنتهي (أقدم من 120 ثانية) missed. داخلية بلا
-- grant: تُستدعى من دوال المكالمات نفسها فقط.
create or replace function public.chat_call_expire_stale(p_client_id uuid)
returns void
language sql security definer set search_path = public, extensions
as $$
  update public.chat_calls
     set status = 'missed', ended_at = now()
   where client_id = p_client_id
     and status = 'ringing'
     and created_at < now() - interval '120 seconds';
$$;
revoke all on function public.chat_call_expire_stale(uuid) from public, anon, authenticated;

-- بدء مكالمة من الإدارة: صلاحية chat + محادثة مفتوحة. إن وُجدت
-- مكالمة نشطة للعميل نفسه تُرجع كما هي (لا مكالمتين معاً)،
-- وإلا تُنشأ ringing باسم قناة ثابت لكل عميل وتُدرج رسالة نظام
-- في المحادثة (read_by_client=false فتُشعر العميل عبر تنبيهات
-- الشات الحالية، وread_by_admin=true فلا ترفع شارة الإدارة).
-- يرجع صف (id, channel_name, status) أو لا شيء عند الرفض.
create or replace function public.admin_call_start(p_user text, p_password text, p_conversation_id uuid)
returns table (id uuid, channel_name text, status text)
language plpgsql security definer set search_path = public, extensions
as $$
declare
  v_client_id uuid;
  v_status text;
  v_call public.chat_calls%rowtype;
begin
  if not public.admin_has(p_user, p_password, 'chat') then return; end if;
  select cv.client_id, cv.status into v_client_id, v_status
    from public.chat_conversations cv
   where cv.id = p_conversation_id
     for update;
  if v_client_id is null or v_status <> 'open' then return; end if;
  perform public.chat_call_expire_stale(v_client_id);
  select * into v_call
    from public.chat_calls
   where client_id = v_client_id
     and status in ('ringing', 'accepted')
   order by created_at desc, id desc
   limit 1;
  if v_call.id is not null then
    return query select v_call.id, v_call.channel_name, v_call.status;
    return;
  end if;
  begin
    insert into public.chat_calls (client_id, conversation_id, channel_name, started_by, status)
    values (v_client_id, p_conversation_id, 'ybc-call-' || v_client_id::text,
            btrim(p_user), 'ringing')
    returning * into v_call;
  exception when unique_violation then
    -- سباق بدء متزامن: أرجع النشطة الفائزة.
    select * into v_call
      from public.chat_calls
     where client_id = v_client_id
       and status in ('ringing', 'accepted')
     order by created_at desc, id desc
     limit 1;
    if v_call.id is null then return; end if;
    return query select v_call.id, v_call.channel_name, v_call.status;
    return;
  end;
  insert into public.chat_messages
    (client_id, conversation_id, sender, body, created_at, read_by_client, read_by_admin)
  values
    (v_client_id, p_conversation_id, 'system',
     '📞 مكالمة صوتية واردة من إدارة YBC',
     clock_timestamp(), false, true);
  return query select v_call.id, v_call.channel_name, v_call.status;
end;
$$;
revoke all on function public.admin_call_start(text,text,uuid) from public;
grant execute on function public.admin_call_start(text,text,uuid) to anon, authenticated;

-- حالة مكالمة للإدارة أثناء الرنين/المكالمة (صلاحية chat
-- والمكالمة تخص محادثة يراها). صف واحد أو لا شيء.
create or replace function public.admin_call_status(p_user text, p_password text, p_call_id uuid)
returns table (id uuid, channel_name text, status text, created_at timestamptz)
language plpgsql stable security definer set search_path = public, extensions
as $$
declare
  v_client_id uuid;
begin
  if not public.admin_has(p_user, p_password, 'chat') then return; end if;
  select c.client_id into v_client_id from public.chat_calls c where c.id = p_call_id;
  if v_client_id is null then return; end if;
  perform public.chat_call_expire_stale(v_client_id);
  return query
    select c.id, c.channel_name, c.status, c.created_at
      from public.chat_calls c
     where c.id = p_call_id;
end;
$$;
revoke all on function public.admin_call_status(text,text,uuid) from public;
grant execute on function public.admin_call_status(text,text,uuid) to anon, authenticated;

-- إنهاء/إلغاء من الإدارة: ringing ← cancelled وaccepted ← ended،
-- مع رسالة نظام في المحادثة. false إن لم تتغير حالة.
create or replace function public.admin_call_end(p_user text, p_password text, p_call_id uuid)
returns boolean
language plpgsql security definer set search_path = public, extensions
as $$
declare
  v_call public.chat_calls%rowtype;
  v_new_status text;
begin
  if not public.admin_has(p_user, p_password, 'chat') then return false; end if;
  select * into v_call from public.chat_calls where id = p_call_id for update;
  if v_call.id is null then return false; end if;
  if v_call.status = 'ringing'
     and v_call.created_at < now() - interval '120 seconds' then
    update public.chat_calls
       set status = 'missed', ended_at = now()
     where id = p_call_id;
    return false;
  end if;
  v_new_status := case v_call.status
    when 'ringing' then 'cancelled'
    when 'accepted' then 'ended'
    else null end;
  if v_new_status is null then return false; end if;
  update public.chat_calls
     set status = v_new_status, ended_at = now()
   where id = p_call_id;
  insert into public.chat_messages
    (client_id, conversation_id, sender, body, created_at, read_by_client, read_by_admin)
  values
    (v_call.client_id, v_call.conversation_id, 'system',
     case when v_new_status = 'cancelled'
          then '📞 أُلغيت المكالمة الصوتية'
          else '📞 انتهت المكالمة الصوتية' end,
     clock_timestamp(), false, true);
  return true;
end;
$$;
revoke all on function public.admin_call_end(text,text,uuid) from public;
grant execute on function public.admin_call_end(text,text,uuid) to anon, authenticated;

-- المكالمة الواردة الحالية للعميل (ringing غير منتهية فقط):
-- صف واحد أو لا شيء. يختم المنتهية missed كأثر جانبي مقصود.
create or replace function public.client_call_pending(p_mobile text, p_password text)
returns table (id uuid, channel_name text, started_by text, created_at timestamptz)
language plpgsql stable security definer set search_path = public, extensions
as $$
declare
  v_client_id uuid;
begin
  select c.id into v_client_id from public.client_check(p_mobile, p_password) c;
  if v_client_id is null then return; end if;
  perform public.chat_call_expire_stale(v_client_id);
  return query
    select c.id, c.channel_name, c.started_by, c.created_at
      from public.chat_calls c
     where c.client_id = v_client_id
       and c.status = 'ringing'
     order by c.created_at desc, c.id desc
     limit 1;
end;
$$;
revoke all on function public.client_call_pending(text,text) from public;
grant execute on function public.client_call_pending(text,text) to anon, authenticated;

-- قبول/رفض العميل لمكالمة ringing خاصة به وغير منتهية.
-- القبول يرجع اسم القناة ليدخلها التطبيقان؛ الرفض يرجع null
-- ويدرج رسالة نظام تراها الإدارة. أي حالة أخرى: null بلا أثر.
create or replace function public.client_call_respond(
  p_mobile text, p_password text, p_call_id uuid, p_accept boolean
)
returns text
language plpgsql security definer set search_path = public, extensions
as $$
declare
  v_client_id uuid;
  v_call public.chat_calls%rowtype;
begin
  select c.id into v_client_id from public.client_check(p_mobile, p_password) c;
  if v_client_id is null then return null; end if;
  perform public.chat_call_expire_stale(v_client_id);
  select * into v_call
    from public.chat_calls
   where id = p_call_id and client_id = v_client_id
     for update;
  if v_call.id is null or v_call.status <> 'ringing' then return null; end if;
  if p_accept then
    update public.chat_calls
       set status = 'accepted', responded_at = now()
     where id = p_call_id;
    insert into public.chat_messages
      (client_id, conversation_id, sender, body, created_at, read_by_client, read_by_admin)
    values
      (v_client_id, v_call.conversation_id, 'system',
       '📞 بدأت المكالمة الصوتية',
       clock_timestamp(), true, true);
    return v_call.channel_name;
  else
    update public.chat_calls
       set status = 'rejected', responded_at = now(), ended_at = now()
     where id = p_call_id;
    insert into public.chat_messages
      (client_id, conversation_id, sender, body, created_at, read_by_client, read_by_admin)
    values
      (v_client_id, v_call.conversation_id, 'system',
       '📞 رفض العميل المكالمة الصوتية',
       clock_timestamp(), true, false);
    return null;
  end if;
end;
$$;
revoke all on function public.client_call_respond(text,text,uuid,boolean) from public;
grant execute on function public.client_call_respond(text,text,uuid,boolean) to anon, authenticated;

-- إنهاء العميل لمكالمة مقبولة خاصة به (accepted ← ended) مع
-- رسالة نظام. false لغير ذلك.
create or replace function public.client_call_end(p_mobile text, p_password text, p_call_id uuid)
returns boolean
language plpgsql security definer set search_path = public, extensions
as $$
declare
  v_client_id uuid;
  v_call public.chat_calls%rowtype;
begin
  select c.id into v_client_id from public.client_check(p_mobile, p_password) c;
  if v_client_id is null then return false; end if;
  select * into v_call
    from public.chat_calls
   where id = p_call_id and client_id = v_client_id
     for update;
  if v_call.id is null or v_call.status <> 'accepted' then return false; end if;
  update public.chat_calls
     set status = 'ended', ended_at = now()
   where id = p_call_id;
  insert into public.chat_messages
    (client_id, conversation_id, sender, body, created_at, read_by_client, read_by_admin)
  values
    (v_client_id, v_call.conversation_id, 'system',
     '📞 انتهت المكالمة الصوتية',
     clock_timestamp(), true, true);
  return true;
end;
$$;
revoke all on function public.client_call_end(text,text,uuid) from public;
grant execute on function public.client_call_end(text,text,uuid) to anon, authenticated;

-- ===== ز) الحذف التلقائي للوسائط بعد 30 يوماً =====
-- تحذف ملفات الوسائط الأقدم من 30 يوماً من bucket chat-media
-- وتعلّم رسائلها media_expired=true. نصوص المحادثات وكل بيانات
-- الرسائل (النوع والاسم والحجم والمدة) تبقى كما هي؛ التطبيقات
-- تعرض «انتهت صلاحية الوسائط» بدل الوسيط متى رأت العلم.
-- حذف صفوف storage.objects عبر SQL يحذف الملفات فعلياً من
-- التخزين في Supabase (سلوك موثّق)، والدالة security definer
-- بملكية postgres فتصل لجدول storage. لا grant لـ anon/
-- authenticated إطلاقاً: التشغيل من الجدولة (pg_cron بالأسفل)
-- أو من Edge Function chat-media-cleanup بـ service_role.
create or replace function public.chat_media_cleanup(p_days integer default 30)
returns integer
language plpgsql security definer set search_path = public, extensions
as $$
declare
  v_paths text[];
  v_count integer;
begin
  select coalesce(array_agg(media_path), '{}') into v_paths
    from public.chat_messages
   where media_path is not null
     and not media_expired
     and created_at < now() - make_interval(days => greatest(coalesce(p_days, 30), 1));
  if coalesce(array_length(v_paths, 1), 0) = 0 then return 0; end if;
  delete from storage.objects
   where bucket_id = 'chat-media'
     and name = any (v_paths);
  update public.chat_messages
     set media_expired = true
   where media_path = any (v_paths)
     and not media_expired;
  get diagnostics v_count = row_count;
  return v_count;
end;
$$;
revoke all on function public.chat_media_cleanup(integer) from public, anon, authenticated;
grant execute on function public.chat_media_cleanup(integer) to service_role;

-- جدولة يومية عبر pg_cron (03:15 UTC) إن كانت الإضافة متاحة في
-- المشروع. Supabase: Database ← Extensions ← فعّل pg_cron إن لم
-- تكن مفعّلة، ثم أعد تشغيل هذا القسم/الملف. إن تعذّرت الجدولة
-- هنا لا يفشل الملف: الدالة تبقى جاهزة، والبديل Edge Function
-- chat-media-cleanup تُستدعى بجدولة خارجية (انظر ملفها).
do $$
begin
  execute 'create extension if not exists pg_cron';
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.unschedule('ybc-chat-media-cleanup')
      where exists (select 1 from cron.job where jobname = 'ybc-chat-media-cleanup');
    perform cron.schedule(
      'ybc-chat-media-cleanup',
      '15 3 * * *',
      $cleanup$select public.chat_media_cleanup(30);$cleanup$
    );
  end if;
exception when others then
  raise notice 'pg_cron scheduling skipped: %', sqlerrm;
end;
$$;

-- تحقق اختياري بعد التنفيذ (شغّله منفصلاً إن أردت):
-- select proname from pg_proc
--  where pronamespace = 'public'::regnamespace
--    and proname in ('client_chat_send_media','admin_chat_send_media',
--                    'admin_call_start','admin_call_status','admin_call_end',
--                    'client_call_pending','client_call_respond','client_call_end')
--  order by proname;  -- المتوقع 8 دوال جديدة
-- select id, public from storage.buckets where id = 'chat-media';  -- صف واحد، public=false
-- بيانات خاطئة: المتوقع null/فارغ ولا يُدخل شيء:
-- select public.client_chat_send_media('رقم-خاطئ','خاطئ',
--   '00000000-0000-0000-0000-000000000000/x.jpg','image','x.jpg','image/jpeg',1000,null,'');
-- select public.admin_chat_send_media('خاطئ','خاطئ',
--   '00000000-0000-0000-0000-000000000000'::uuid,
--   '00000000-0000-0000-0000-000000000000/x.jpg','image','x.jpg','image/jpeg',1000,null,'');
-- select * from public.admin_call_start('خاطئ','خاطئ',
--   '00000000-0000-0000-0000-000000000000'::uuid);                 -- 0 صف
-- select * from public.client_call_pending('رقم-خاطئ','خاطئ');    -- 0 صف
-- select public.client_call_respond('رقم-خاطئ','خاطئ',
--   '00000000-0000-0000-0000-000000000000'::uuid, true);           -- null
-- ببيانات صحيحة: admin_call_start على محادثة مفتوحة يرجع ringing
-- وقناة ybc-call-<client_id>، وclient_call_pending يراها العميل،
-- وclient_call_respond بقبول يرجع القناة، وadmin_call_status
-- يريها accepted، وإنهاء أي طرف يختمها ended مع رسالة نظام.
