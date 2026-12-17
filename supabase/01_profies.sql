create table public.profiles (
  id uuid not null references auth.users on delete cascade primary key,
  email text,
  display_name text,
  role text not null default 'user' check (role in ('user', 'admin')),
  avatar_url text,
  created_at timestamptz not null default now()
);

comment on table public.profiles is '使用者資料, id 與 Supabase Auth 的使用者相同';
comment on column public.profiles.role is '角色: user 一般使用者 / admin 管理員';


-- ============================================================
-- 2. 新使用者註冊時, 自動在 profiles 建立一列
-- ============================================================
create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer set search_path = ''
as $$
begin
  insert into public.profiles (id, email)
  values (new.id, new.email);
  return new;
end;
$$;

create trigger on_auth_user_created
after insert on auth.users
for each row execute function public.handle_new_user();


-- ============================================================
-- 3. 權限與行級安全規則 (RLS)
-- ============================================================
alter table public.profiles enable row level security;

-- 收回預設開放給前端的權限, 再依需要逐一開放
revoke all on table public.profiles from anon, authenticated;

-- 已登入的前端使用者: 可讀取自己的資料, 只能修改暱稱與頭像 (role 不能自己改)
grant select (id, email, display_name, role, avatar_url) on table public.profiles to authenticated;
grant update (display_name, avatar_url) on table public.profiles to authenticated;

-- 後端使用的服務金鑰 (secret key), 用來管理角色等資料
grant select, insert, update, delete on table public.profiles to service_role;

create policy "Users can view their own profile"
on public.profiles for select
to authenticated
using ((select auth.uid()) = id);

create policy "Users can update their own profile"
on public.profiles for update
to authenticated
using ((select auth.uid()) = id)
with check ((select auth.uid()) = id);