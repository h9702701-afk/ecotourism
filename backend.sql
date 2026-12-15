-- Run once in a NEW Supabase project's SQL editor. Never publish service-role keys.
begin;
create table public.eco_admins(user_id uuid primary key references auth.users(id) on delete cascade);
create table public.eco_tasks(id text primary key, points integer not null, kg integer not null);
insert into public.eco_tasks values ('plastic',100,0),('clean',200,1),('bottle',50,0),('trail',300,0),('local',150,0),('group',400,2),('stamp-terelj',50,0),('stamp-khuvsgul',50,0),('stamp-gobi',50,0);
create table public.eco_rewards(id text primary key, cost integer not null, title text not null);
insert into public.eco_rewards values ('coffee',150,'Кофены хөнгөлөлт'),('gear',300,'Аяллын хэрэгслийн хөнгөлөлт'),('camp',600,'Жуулчны баазын хөнгөлөлт'),('guide',450,'Аяллын зөвлөгөө');
create table public.eco_tickets(user_id uuid not null references auth.users(id) on delete cascade,task_id text not null references public.eco_tasks(id),code text not null unique,expires_at timestamptz not null,primary key(user_id,task_id));
create table public.eco_claims(id uuid primary key default gen_random_uuid(),user_id uuid not null references auth.users(id) on delete cascade,task_id text not null references public.eco_tasks(id),place text not null,note text not null,amount numeric not null,proof_code text not null,before_photo text not null,after_photo text not null,status text not null default 'pending' check(status in ('pending','approved','rejected')),review_note text,reviewed_by uuid references auth.users(id),created_at timestamptz not null default now());
create unique index eco_one_open_task on public.eco_claims(user_id,task_id) where status in ('pending','approved');
create table public.eco_ledger(id bigint generated always as identity primary key,user_id uuid not null references auth.users(id) on delete cascade,amount integer not null,description text not null,claim_id uuid unique references public.eco_claims(id),created_at timestamptz not null default now());
alter table public.eco_tickets enable row level security;
revoke all on public.eco_tickets from anon,authenticated;
alter table public.eco_admins enable row level security;
alter table public.eco_tasks enable row level security;
alter table public.eco_rewards enable row level security;
alter table public.eco_claims enable row level security;
alter table public.eco_ledger enable row level security;
revoke all on public.eco_admins,public.eco_tasks,public.eco_rewards,public.eco_claims,public.eco_ledger from anon,authenticated;
create function public.eco_issue_ticket(p_task text) returns jsonb language plpgsql security definer set search_path='' as $$
declare uid uuid:=auth.uid(); c text; begin
if uid is null or not exists(select 1 from public.eco_tasks where id=p_task) then raise exception 'Нэвтэрч даалгавар сонгоно уу'; end if;
if exists(select 1 from public.eco_claims where user_id=uid and task_id=p_task and status in ('pending','approved')) then raise exception 'Хүсэлт бүртгэлтэй'; end if;
insert into public.eco_tickets(user_id,task_id,code,expires_at) values(uid,p_task,'ECO-'||upper(substr(gen_random_uuid()::text,1,8)),now()+interval '24 hours') on conflict(user_id,task_id) do update set code=case when eco_tickets.expires_at>now() then eco_tickets.code else excluded.code end,expires_at=case when eco_tickets.expires_at>now() then eco_tickets.expires_at else excluded.expires_at end returning code into c; return jsonb_build_object('code',c); end $$;
create function public.eco_submit(p_task text,p_place text,p_note text,p_before text,p_after text,p_amount numeric,p_code text,p_check boolean) returns uuid language plpgsql security definer set search_path='' as $$
declare uid uuid:=auth.uid(); rid uuid; t public.eco_tickets%rowtype; minimum numeric; begin
if uid is null then raise exception 'Нэвтэрнэ үү'; end if;
perform pg_advisory_xact_lock(38152671);
select * into t from public.eco_tickets where user_id=uid and task_id=p_task for update;
if not found or t.expires_at<now() or p_code is distinct from t.code then raise exception 'Код хүчингүй эсвэл хугацаа дууссан'; end if;
minimum:=case p_task when 'plastic' then 10 when 'group' then 2 else 1 end;
if p_amount is null or p_amount<minimum or p_amount>10000 or p_check is distinct from true then raise exception 'Даалгаврын шаардлага хангаагүй'; end if;
if p_task not in ('clean','group') and p_amount<>trunc(p_amount) then raise exception 'Бүхэл тоо оруулна уу'; end if;
if p_place is null or char_length(trim(p_place)) not between 3 and 100 or p_note is null or char_length(trim(p_note)) not between 20 and 350 then raise exception 'Байршил, тайлбар шаардлагатай'; end if;
if p_before is null or p_after is null or length(p_before) not between 100 and 400000 or length(p_after) not between 100 and 400000 or p_before !~ '^data:image/jpeg;base64,[A-Za-z0-9+/=]+$' or p_after !~ '^data:image/jpeg;base64,[A-Za-z0-9+/=]+$' or p_before=p_after then raise exception 'Хоёр өөр зураг шаардлагатай'; end if;
if exists(select 1 from public.eco_claims where before_photo in (p_before,p_after) or after_photo in (p_before,p_after)) then raise exception 'Зураг өмнө ашиглагдсан'; end if;
if exists(select 1 from public.eco_claims where user_id=uid and task_id=p_task and status in ('pending','approved')) then raise exception 'Хүсэлт бүртгэлтэй байна'; end if;
if (select count(*) from public.eco_claims where user_id=uid and created_at>now()-interval '1 day')>=15 then raise exception 'Өдрийн хүсэлтийн хязгаар'; end if;
insert into public.eco_claims(user_id,task_id,place,note,amount,proof_code,before_photo,after_photo) values(uid,p_task,trim(p_place),trim(p_note),p_amount,t.code,p_before,p_after) returning id into rid;
delete from public.eco_tickets where user_id=uid and task_id=p_task; return rid; end $$;
create function public.eco_review(p_id uuid,p_status text,p_note text) returns void language plpgsql security definer set search_path='' as $$
declare uid uuid:=auth.uid(); c public.eco_claims%rowtype; pts integer; begin
if uid is null or not exists(select 1 from public.eco_admins where user_id=uid) then raise exception 'Шалгагчийн эрх шаардлагатай'; end if;
if p_status is null or p_status not in ('approved','rejected') or p_note is null or char_length(trim(p_note)) not between 1 and 500 then raise exception 'Шалгалтын тайлбар шаардлагатай'; end if;
select * into c from public.eco_claims where id=p_id for update;
if not found or c.status<>'pending' then raise exception 'Хүсэлт аль хэдийн шийдвэрлэгдсэн'; end if;
if c.user_id=uid then raise exception 'Өөрийн хүсэлтийг шалгах боломжгүй'; end if;
update public.eco_claims set status=p_status,review_note=trim(p_note),reviewed_by=uid where id=p_id;
if p_status='approved' then select points into pts from public.eco_tasks where id=c.task_id; insert into public.eco_ledger(user_id,amount,description,claim_id) values(c.user_id,pts,c.task_id||' +'||pts||' EP',c.id); end if; end $$;
create function public.eco_me() returns jsonb language plpgsql security definer set search_path='' as $$
declare uid uuid:=auth.uid(); result jsonb; begin
if uid is null then raise exception 'Нэвтэрнэ үү'; end if;
select jsonb_build_object('claims',coalesce((select jsonb_agg(to_jsonb(c) - 'user_id' - 'reviewed_by' order by created_at desc) from public.eco_claims c where user_id=uid),'[]'::jsonb),'points',coalesce((select sum(amount) from public.eco_ledger where user_id=uid),0),'xp',coalesce((select sum(amount) from public.eco_ledger where user_id=uid and amount>0),0),'kg',coalesce((select sum(t.kg) from public.eco_claims c join public.eco_tasks t on t.id=c.task_id where c.user_id=uid and c.status='approved'),0),'done',coalesce((select jsonb_agg(task_id) from public.eco_claims where user_id=uid and status='approved' and task_id not like 'stamp-%'),'[]'::jsonb),'stamps',coalesce((select jsonb_agg(substr(task_id,7)) from public.eco_claims where user_id=uid and status='approved' and task_id like 'stamp-%'),'[]'::jsonb),'history',coalesce((select jsonb_agg(jsonb_build_object('t',description,'date',to_char(created_at,'YYYY-MM-DD')) order by created_at desc) from public.eco_ledger where user_id=uid),'[]'::jsonb),'admin',exists(select 1 from public.eco_admins where user_id=uid)) into result; return result; end $$;
create function public.eco_review_queue() returns jsonb language plpgsql security definer set search_path='' as $$ begin
if auth.uid() is null or not exists(select 1 from public.eco_admins where user_id=auth.uid()) then raise exception 'Шалгагчийн эрх шаардлагатай'; end if;
return coalesce((select jsonb_agg(to_jsonb(c) - 'user_id' - 'reviewed_by' order by created_at) from (select * from public.eco_claims where status='pending' and user_id<>auth.uid() order by created_at limit 30) c),'[]'::jsonb); end $$;
create function public.eco_public_stats() returns jsonb language sql stable security definer set search_path='' as $$ select jsonb_build_object('kg',coalesce((select sum(t.kg) from public.eco_claims c join public.eco_tasks t on t.id=c.task_id where c.status='approved'),0),'feed','[]'::jsonb) $$;
-- Only totals are public; no photos, exact place, or identities.
create function public.eco_redeem(p_reward text) returns void language plpgsql security definer set search_path='' as $$ declare uid uuid:=auth.uid(); r public.eco_rewards%rowtype; bal bigint; begin
if uid is null then raise exception 'Нэвтэрнэ үү'; end if;
perform pg_advisory_xact_lock(hashtextextended(uid::text,0));
select * into r from public.eco_rewards where id=p_reward; if not found then raise exception 'Урамшуулал олдсонгүй'; end if;
select coalesce(sum(amount),0) into bal from public.eco_ledger where user_id=uid; if bal<r.cost then raise exception 'Оноо хүрэлцэхгүй'; end if;
insert into public.eco_ledger(user_id,amount,description) values(uid,-r.cost,r.title||' −'||r.cost||' EP (туршилт)'); end $$;
revoke all on function public.eco_submit(text,text,text,text,text,numeric,text,boolean),public.eco_issue_ticket(text),public.eco_review(uuid,text,text),public.eco_me(),public.eco_review_queue(),public.eco_public_stats(),public.eco_redeem(text) from public,anon,authenticated;
grant execute on function public.eco_submit(text,text,text,text,text,numeric,text,boolean),public.eco_issue_ticket(text),public.eco_review(uuid,text,text),public.eco_me(),public.eco_review_queue(),public.eco_redeem(text) to authenticated;
grant execute on function public.eco_public_stats() to anon,authenticated;
commit;
-- After creating a separate reviewer account, run this separately with its actual email:
-- insert into public.eco_admins(user_id) select id from auth.users where email='reviewer@example.com';
