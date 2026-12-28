-- YBC Networks — إصلاح خطأ 42702 في admin_call_start (2026-12-28)
--
-- الخطأ من تطبيق الإدارة عند بدء مكالمة:
--   rpc admin_call_start → HTTP 400
--   {"code":"42702","message":"column reference \"status\" is ambiguous",
--    "details":"It could refer to either a PL/pgSQL variable or a table column."}
--
-- السبب: الدالة معلنة بـ returns table (id, channel_name, status)،
-- وأعمدة RETURNS TABLE في PL/pgSQL تصبح متغيرات إخراج (OUT) في
-- فضاء أسماء الدالة. الاستعلامان اللذان يبحثان عن مكالمة نشطة
-- للعميل كانا يراجعان أعمدة chat_calls دون تأهيل:
--     where client_id = v_client_id
--       and status in ('ringing', 'accepted')   ← status غامض:
--           متغير الإخراج status أم عمود chat_calls.status؟
--     order by created_at desc, id desc          ← id غامض أيضاً:
--           متغير الإخراج id أم عمود chat_calls.id؟
-- PL/pgSQL بسلوكه الافتراضي (#variable_conflict error) يرفض
-- الاسم الغامض بخطأ 42702 — وstatus أول اسم غامض يصادفه
-- المخطِّط (في WHERE قبل ORDER BY) فظهر هو في الرسالة.
-- (client_id وcreated_at لم يتعارضا: لا متغيرات PL بنفس
-- الاسمين، فالمتغيرات المحلية v_client_id/v_status/v_call.)
--
-- الإصلاح: تأهيل أعمدة chat_calls بالاسم المستعار cc في
-- الاستعلامين فقط. لا تغيير في المنطق ولا التوقيع ولا
-- الصلاحيات؛ بقية الدالة حرفياً كما في ybc-chat-media.sql
-- (وقد حُدّث ذلك الملف بنفس الإصلاح).
--
-- مراجعة بقية دوال المكالمات في ybc-chat-media.sql — سليمة
-- ولا تحتاج تعديلاً:
--   chat_call_expire_stale: لغة SQL، لا متغيرات PL أصلاً.
--   admin_call_status: أعمدة إرجاعها (id/channel_name/status/
--     created_at) وكل مراجعها مؤهَّلة بالاسم المستعار c.
--   client_call_pending: كذلك، مراجعها مؤهَّلة بـ c.
--   admin_call_end وclient_call_end: إرجاع boolean بلا
--     متغيرات إخراج، وid غير المؤهَّل لا ينافسه أي متغير.
--   client_call_respond: إرجاع text، ولا متغير باسم id أو
--     client_id ينافس الأعمدة.
--
-- التنفيذ: Supabase ← مشروع ybc-networks ← SQL Editor ←
-- الصق هذا الملف ← Run. المتوقع: Success. آمن لإعادة التشغيل
-- (create or replace)، ولا يمس أي بيانات.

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
    from public.chat_calls cc
   where cc.client_id = v_client_id
     and cc.status in ('ringing', 'accepted')
   order by cc.created_at desc, cc.id desc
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
      from public.chat_calls cc
     where cc.client_id = v_client_id
       and cc.status in ('ringing', 'accepted')
     order by cc.created_at desc, cc.id desc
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
