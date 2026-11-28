-- Gestor R4 | Fase 1: arquitetura multi-família
-- Revisar e executar no SQL Editor do Supabase em janela controlada.
-- Esta migração preserva os registros existentes e cria uma família inicial
-- para cada usuário que já possui perfil ou listas.

begin;

create extension if not exists pgcrypto;

-- 1) Administração global da plataforma (não confundir com administrador da família).
create table if not exists public.platform_admins (
  user_id uuid primary key references auth.users(id) on delete cascade,
  created_at timestamptz not null default now()
);

alter table public.platform_admins enable row level security;
drop policy if exists "platform admin reads own grant" on public.platform_admins;
create policy "platform admin reads own grant"
  on public.platform_admins for select
  using (user_id = auth.uid());

-- 2) Famílias e vínculos de usuários.
create table if not exists public.families (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  created_by uuid not null references auth.users(id),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table if not exists public.family_members (
  family_id uuid not null references public.families(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  role text not null default 'member'
    check (role in ('owner','admin','editor','member','viewer')),
  joined_at timestamptz not null default now(),
  primary key (family_id, user_id)
);

create index if not exists idx_family_members_user on public.family_members(user_id);
alter table public.families enable row level security;
alter table public.family_members enable row level security;

-- Ao criar uma família, o criador recebe automaticamente o papel de owner.
create or replace function public.add_family_creator_as_owner()
returns trigger
language plpgsql security definer
set search_path = public, auth
as $$
begin
  insert into public.family_members(family_id, user_id, role)
  values (new.id, new.created_by, 'owner')
  on conflict (family_id, user_id) do nothing;
  return new;
end;
$$;

drop trigger if exists trg_family_creator_owner on public.families;
create trigger trg_family_creator_owner
  after insert on public.families
  for each row execute function public.add_family_creator_as_owner();

-- Novas contas também recebem uma família inicial automaticamente.
create or replace function public.create_default_family_for_new_user()
returns trigger
language plpgsql security definer
set search_path = public, auth
as $$
declare
  family_label text;
begin
  family_label := coalesce(
    nullif(trim(new.raw_user_meta_data ->> 'full_name'), ''),
    nullif(split_part(coalesce(new.email, ''), '@', 1), ''),
    'Minha família'
  );
  insert into public.families(name, created_by)
  values ('Família ' || family_label, new.id);
  return new;
end;
$$;

drop trigger if exists trg_auth_user_default_family on auth.users;
create trigger trg_auth_user_default_family
  after insert on auth.users
  for each row execute function public.create_default_family_for_new_user();

-- Funções SECURITY DEFINER evitam recursão entre as políticas de RLS.
create or replace function public.is_platform_admin()
returns boolean
language sql stable security definer
set search_path = public, auth
as $$
  select exists (
    select 1 from public.platform_admins pa where pa.user_id = auth.uid()
  );
$$;

create or replace function public.has_family_access(p_family_id uuid)
returns boolean
language sql stable security definer
set search_path = public, auth
as $$
  select public.is_platform_admin()
    or exists (
      select 1 from public.family_members fm
      where fm.family_id = p_family_id and fm.user_id = auth.uid()
    );
$$;

create or replace function public.has_family_write_access(p_family_id uuid)
returns boolean
language sql stable security definer
set search_path = public, auth
as $$
  select public.is_platform_admin()
    or exists (
      select 1 from public.family_members fm
      where fm.family_id = p_family_id
        and fm.user_id = auth.uid()
        and fm.role in ('owner','admin','editor')
    );
$$;

create or replace function public.has_family_admin_access(p_family_id uuid)
returns boolean
language sql stable security definer
set search_path = public, auth
as $$
  select public.is_platform_admin()
    or exists (
      select 1 from public.family_members fm
      where fm.family_id = p_family_id
        and fm.user_id = auth.uid()
        and fm.role in ('owner','admin')
    );
$$;

drop policy if exists "family members can read family" on public.families;
create policy "family members can read family"
  on public.families for select
  using (public.has_family_access(id));

drop policy if exists "family admins can update family" on public.families;
create policy "family admins can update family"
  on public.families for update
  using (public.has_family_admin_access(id))
  with check (public.has_family_admin_access(id));

drop policy if exists "authenticated users can create family" on public.families;
create policy "authenticated users can create family"
  on public.families for insert
  with check (auth.uid() = created_by);

drop policy if exists "members can read own family memberships" on public.family_members;
create policy "members can read own family memberships"
  on public.family_members for select
  using (user_id = auth.uid() or public.has_family_access(family_id));

drop policy if exists "family admins manage memberships" on public.family_members;
create policy "family admins manage memberships"
  on public.family_members for all
  using (public.has_family_admin_access(family_id))
  with check (public.has_family_admin_access(family_id));

-- 3) Migração dos usuários atuais: uma família inicial por usuário.
do $$
declare
  u record;
  new_family_id uuid;
  family_label text;
begin
  for u in
    select distinct user_id
    from (
      select id as user_id from public.profiles
      union
      select user_id from public.purchase_lists
    ) existing_users
  loop
    if not exists (
      select 1 from public.family_members fm where fm.user_id = u.user_id
    ) then
      select coalesce(nullif(trim(p.display_name), ''), 'Minha família')
        into family_label
      from public.profiles p where p.id = u.user_id;

      insert into public.families(name, created_by)
      values (coalesce(family_label, 'Minha família'), u.user_id)
      returning id into new_family_id;

      -- O gatilho trg_family_creator_owner já cria o vínculo owner.
    end if;
  end loop;
end $$;

-- 4) Associar as listas existentes à família de seu proprietário.
alter table public.purchase_lists
  add column if not exists family_id uuid references public.families(id);

update public.purchase_lists pl
set family_id = fm.family_id
from public.family_members fm
where fm.user_id = pl.user_id
  and pl.family_id is null;

create index if not exists idx_purchase_lists_family_date
  on public.purchase_lists(family_id, reference_date desc);

-- Mantém user_id para compatibilidade com a versão atual do frontend.
-- Após a migração do frontend, family_id passa a ser a chave de escopo.
alter table public.purchase_lists alter column family_id set not null;

-- 5) RLS multi-família nas listas e tabelas dependentes.
drop policy if exists "owner manages own lists" on public.purchase_lists;
drop policy if exists "family members read lists" on public.purchase_lists;
drop policy if exists "family editors manage lists" on public.purchase_lists;
create policy "family members read lists"
  on public.purchase_lists for select
  using (public.has_family_access(family_id));
create policy "family editors manage lists"
  on public.purchase_lists for all
  using (public.has_family_write_access(family_id))
  with check (public.has_family_write_access(family_id));

drop policy if exists "owner manages items in own lists" on public.items;
drop policy if exists "family members read items" on public.items;
drop policy if exists "family editors manage items" on public.items;
create policy "family members read items"
  on public.items for select
  using (exists (
    select 1 from public.purchase_lists pl
    where pl.id = items.list_id and public.has_family_access(pl.family_id)
  ));
create policy "family editors manage items"
  on public.items for all
  using (exists (
    select 1 from public.purchase_lists pl
    where pl.id = items.list_id and public.has_family_write_access(pl.family_id)
  ))
  with check (exists (
    select 1 from public.purchase_lists pl
    where pl.id = items.list_id and public.has_family_write_access(pl.family_id)
  ));

drop policy if exists "owner manages offers for own items" on public.offers;
drop policy if exists "family members read offers" on public.offers;
drop policy if exists "family editors manage offers" on public.offers;
create policy "family members read offers"
  on public.offers for select
  using (exists (
    select 1 from public.items i
    join public.purchase_lists pl on pl.id = i.list_id
    where i.id = offers.item_id and public.has_family_access(pl.family_id)
  ));
create policy "family editors manage offers"
  on public.offers for all
  using (exists (
    select 1 from public.items i
    join public.purchase_lists pl on pl.id = i.list_id
    where i.id = offers.item_id and public.has_family_write_access(pl.family_id)
  ))
  with check (exists (
    select 1 from public.items i
    join public.purchase_lists pl on pl.id = i.list_id
    where i.id = offers.item_id and public.has_family_write_access(pl.family_id)
  ));

drop policy if exists "owner manages purchases for own items" on public.purchases;
drop policy if exists "family members read purchases" on public.purchases;
drop policy if exists "family editors manage purchases" on public.purchases;
create policy "family members read purchases"
  on public.purchases for select
  using (exists (
    select 1 from public.items i
    join public.purchase_lists pl on pl.id = i.list_id
    where i.id = purchases.item_id and public.has_family_access(pl.family_id)
  ));
create policy "family editors manage purchases"
  on public.purchases for all
  using (exists (
    select 1 from public.items i
    join public.purchase_lists pl on pl.id = i.list_id
    where i.id = purchases.item_id and public.has_family_write_access(pl.family_id)
  ))
  with check (exists (
    select 1 from public.items i
    join public.purchase_lists pl on pl.id = i.list_id
    where i.id = purchases.item_id and public.has_family_write_access(pl.family_id)
  ));

drop policy if exists "owner manages payments for own purchases" on public.payments;
drop policy if exists "family members read payments" on public.payments;
drop policy if exists "family editors manage payments" on public.payments;
create policy "family members read payments"
  on public.payments for select
  using (exists (
    select 1 from public.purchases p
    join public.items i on i.id = p.item_id
    join public.purchase_lists pl on pl.id = i.list_id
    where p.id = payments.purchase_id and public.has_family_access(pl.family_id)
  ));
create policy "family editors manage payments"
  on public.payments for all
  using (exists (
    select 1 from public.purchases p
    join public.items i on i.id = p.item_id
    join public.purchase_lists pl on pl.id = i.list_id
    where p.id = payments.purchase_id and public.has_family_write_access(pl.family_id)
  ))
  with check (exists (
    select 1 from public.purchases p
    join public.items i on i.id = p.item_id
    join public.purchase_lists pl on pl.id = i.list_id
    where p.id = payments.purchase_id and public.has_family_write_access(pl.family_id)
  ));

grant usage on schema public to authenticated;
grant select, insert, update, delete on public.families, public.family_members to authenticated;
grant select on public.platform_admins to authenticated;
grant execute on function public.is_platform_admin() to authenticated;
grant execute on function public.has_family_access(uuid) to authenticated;
grant execute on function public.has_family_write_access(uuid) to authenticated;
grant execute on function public.has_family_admin_access(uuid) to authenticated;

commit;

-- ATENÇÃO: não inserir o usuário em platform_admins automaticamente.
-- O primeiro administrador Master deve ser cadastrado manualmente por um operador
-- confiável no SQL Editor, usando o UUID do usuário autorizado.
-- Antes de liberar produção, validar RLS com duas contas de famílias distintas.
