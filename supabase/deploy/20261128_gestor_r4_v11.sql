-- Gestor R4 | Pacote consolidado de implantação V11
-- ATENÇÃO: executar somente após backup e revisão em ambiente de homologação.
-- Ordem: compra agrupada -> fundação multi-família -> convites -> hardening -> auditoria.
-- Este arquivo reúne as migrações versionadas; executar como uma única transação.
-- Não concede automaticamente o papel de Platform Master.

begin;


-- =====================================================================
-- supabase/migrations/20261127_purchase_groups.sql
-- =====================================================================

-- Compra conjunta: vincula listas individuais a uma mesma compra.
-- Seguro para bases existentes: adiciona apenas colunas novas e um índice.
alter table public.purchase_lists
  add column if not exists purchase_group_id uuid,
  add column if not exists purchase_group_name text;

create index if not exists idx_purchase_lists_group
  on public.purchase_lists(user_id, purchase_group_id)
  where purchase_group_id is not null;

comment on column public.purchase_lists.purchase_group_id is
  'Identificador compartilhado por listas que pertencem à mesma compra.';
comment on column public.purchase_lists.purchase_group_name is
  'Nome exibido para a compra conjunta.';



-- =====================================================================
-- supabase/migrations/20261128_multi_family_foundation.sql
-- =====================================================================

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



-- =====================================================================
-- supabase/migrations/20261128_family_invitations.sql
-- =====================================================================

-- Gestor R4 | Convites seguros para participação em famílias
-- O token em texto puro existe somente no navegador de quem cria o convite.
-- O banco armazena apenas o SHA-256 do token.

begin;

create table if not exists public.family_invitations (
  id uuid primary key default gen_random_uuid(),
  family_id uuid not null references public.families(id) on delete cascade,
  email text not null,
  role text not null check (role in ('admin','editor','member','viewer')),
  token_hash text not null unique,
  invited_by uuid not null references auth.users(id) on delete restrict,
  created_at timestamptz not null default now(),
  expires_at timestamptz not null,
  accepted_at timestamptz,
  accepted_by uuid references auth.users(id) on delete set null,
  constraint family_invitation_email_normalized check (email = lower(trim(email))),
  constraint family_invitation_expiry check (expires_at > created_at)
);

create index if not exists idx_family_invitations_family_created
  on public.family_invitations(family_id, created_at desc);
create index if not exists idx_family_invitations_pending_email
  on public.family_invitations(email, expires_at)
  where accepted_at is null;

alter table public.family_invitations enable row level security;

drop policy if exists "family admins read invitations" on public.family_invitations;
create policy "family admins read invitations"
  on public.family_invitations for select
  using (public.has_family_admin_access(family_id));

drop policy if exists "family admins create invitations" on public.family_invitations;
create policy "family admins create invitations"
  on public.family_invitations for insert
  with check (
    invited_by = auth.uid()
    and public.has_family_admin_access(family_id)
    and role in ('admin','editor','member','viewer')
    and (
      role <> 'admin'
      or exists (
        select 1 from public.family_members fm
        where fm.family_id = family_invitations.family_id
          and fm.user_id = auth.uid()
          and fm.role = 'owner'
      )
    )
  );

drop policy if exists "family admins cancel invitations" on public.family_invitations;
create policy "family admins cancel invitations"
  on public.family_invitations for delete
  using (public.has_family_admin_access(family_id));

revoke all on public.family_invitations from anon, authenticated;
grant select, insert, delete on public.family_invitations to authenticated;

create or replace function public.accept_family_invitation(p_token_hash text)
returns uuid
language plpgsql
security definer
set search_path = public, auth
as $$
declare
  v_user_id uuid := auth.uid();
  v_email text := lower(trim(coalesce(auth.jwt() ->> 'email', '')));
  v_invitation public.family_invitations%rowtype;
begin
  if v_user_id is null or v_email = '' then
    raise exception 'Entre na sua conta para aceitar o convite.';
  end if;

  if p_token_hash is null or length(p_token_hash) <> 64
     or p_token_hash !~ '^[0-9a-f]{64}$' then
    raise exception 'Convite inválido.';
  end if;

  select * into v_invitation
  from public.family_invitations
  where token_hash = p_token_hash
  for update;

  if not found then
    raise exception 'Convite não encontrado ou já utilizado.';
  end if;

  if v_invitation.accepted_at is not null then
    raise exception 'Este convite já foi utilizado.';
  end if;

  if v_invitation.expires_at <= now() then
    raise exception 'Este convite expirou. Solicite um novo link.';
  end if;

  if v_invitation.email <> v_email then
    raise exception 'O convite foi enviado para outro e-mail. Entre com a conta correspondente.';
  end if;

  if exists (
    select 1 from public.family_members fm
    where fm.family_id = v_invitation.family_id
      and fm.user_id = v_user_id
  ) then
    update public.family_invitations
      set accepted_at = now(), accepted_by = v_user_id
      where id = v_invitation.id;
    return v_invitation.family_id;
  end if;

  perform set_config('app.family_invitation_id', v_invitation.id::text, true);

  insert into public.family_members(family_id, user_id, role)
  values (v_invitation.family_id, v_user_id, v_invitation.role);

  update public.family_invitations
    set accepted_at = now(), accepted_by = v_user_id
    where id = v_invitation.id;

  return v_invitation.family_id;
end;
$$;

revoke all on function public.accept_family_invitation(text) from public, anon;
grant execute on function public.accept_family_invitation(text) to authenticated;

commit;

-- Homologação obrigatória:
-- 1) Owner cria convite admin; admin não pode criar convite admin.
-- 2) Admin cria convite editor/member/viewer.
-- 3) E-mail diferente não consegue aceitar o convite.
-- 4) Convite expirado ou já aceito é recusado.
-- 5) Token em texto puro não fica armazenado no banco.
-- 6) Verificar RLS e trigger guard_family_membership_changes em duas sessões.



-- =====================================================================
-- supabase/migrations/20261128_family_membership_hardening.sql
-- =====================================================================

-- Gestor R4 | Endurecimento das permissões de membros da família
-- Corrige a possibilidade de administradores elevarem o próprio papel.
-- Executar somente após revisar e homologar a fundação multi-família.

begin;

-- O primeiro vínculo owner continua sendo criado pelo trigger da família.
-- Depois disso, apenas owner (ou Platform Master) administra os vínculos.
drop policy if exists "family admins manage memberships" on public.family_members;

drop policy if exists "family admins insert memberships" on public.family_members;
create policy "family admins insert memberships"
  on public.family_members for insert
  with check (public.has_family_admin_access(family_id));

drop policy if exists "family admins update memberships" on public.family_members;
create policy "family admins update memberships"
  on public.family_members for update
  using (public.has_family_admin_access(family_id))
  with check (public.has_family_admin_access(family_id));

drop policy if exists "family admins delete memberships" on public.family_members;
create policy "family admins delete memberships"
  on public.family_members for delete
  using (public.has_family_admin_access(family_id));

create or replace function public.guard_family_membership_changes()
returns trigger
language plpgsql
security definer
set search_path = public, auth
as $$
declare
  v_actor uuid := auth.uid();
  v_actor_role text;
  v_target_role text;
  v_owner_count integer;
begin
  -- Operações administrativas confiáveis do banco podem manter a gestão global.
  if public.is_platform_admin() then
    if tg_op = 'DELETE' then return old; end if;
    return new;
  end if;

  if tg_op = 'INSERT' then
    -- Aceite controlado de convite: somente a RPC valida token, e-mail, prazo e uso único.
    -- O identificador de convite é definido localmente pela RPC na mesma transação.
    if current_setting('app.family_invitation_id', true) is not null
       and exists (
         select 1 from public.family_invitations fi
         where fi.id::text = current_setting('app.family_invitation_id', true)
           and fi.family_id = new.family_id
           and fi.role = new.role
           and fi.email = lower(trim(coalesce(auth.jwt() ->> 'email', '')))
           and fi.accepted_at is null
           and fi.expires_at > now()
       ) then
      return new;
    end if;

    -- Bootstrap: o trigger de criação da família insere seu criador como primeiro owner.
    if new.role = 'owner'
       and new.user_id = v_actor
       and exists (
         select 1 from public.families f
         where f.id = new.family_id and f.created_by = v_actor
       )
       and not exists (
         select 1 from public.family_members fm
         where fm.family_id = new.family_id
       ) then
      return new;
    end if;

    select fm.role into v_actor_role
    from public.family_members fm
    where fm.family_id = new.family_id and fm.user_id = v_actor;

    if v_actor_role not in ('owner','admin') or v_actor_role is null then
      raise exception 'Somente owner/admin pode incluir membros nesta família.';
    end if;

    if new.role in ('owner','admin') and v_actor_role <> 'owner' then
      raise exception 'Somente o owner pode conceder papel de administrador.';
    end if;

    if new.role = 'owner' then
      raise exception 'Transferência de propriedade deve ser realizada por fluxo próprio.';
    end if;

    return new;
  elsif tg_op = 'UPDATE' then
    if new.family_id <> old.family_id or new.user_id <> old.user_id then
      raise exception 'Não é permitido mover ou substituir a identidade de um vínculo.';
    end if;

    select fm.role into v_actor_role
    from public.family_members fm
    where fm.family_id = old.family_id and fm.user_id = v_actor;

    if v_actor_role not in ('owner','admin') or v_actor_role is null then
      raise exception 'Somente owner/admin pode alterar vínculos nesta família.';
    end if;

    if v_actor_role = 'admin' then
      if old.role in ('owner','admin') or new.role in ('owner','admin') then
        raise exception 'Administradores não podem alterar papéis de owner/admin.';
      end if;
    end if;

    if new.role = 'owner' and old.role <> 'owner' then
      raise exception 'Transferência de propriedade deve ser realizada por fluxo próprio.';
    end if;

    if old.role = 'owner' and new.role <> 'owner' then
      select count(*) into v_owner_count
      from public.family_members fm
      where fm.family_id = old.family_id and fm.role = 'owner'
        and fm.user_id <> old.user_id;
      if v_owner_count = 0 then
        raise exception 'A família precisa manter ao menos um owner.';
      end if;
    end if;

    return new;
  elsif tg_op = 'DELETE' then
    select fm.role into v_actor_role
    from public.family_members fm
    where fm.family_id = old.family_id and fm.user_id = v_actor;

    if v_actor_role not in ('owner','admin') or v_actor_role is null then
      raise exception 'Somente owner/admin pode remover membros desta família.';
    end if;

    if v_actor_role = 'admin' and old.role in ('owner','admin') then
      raise exception 'Administradores não podem remover owner/admin.';
    end if;

    if old.role = 'owner' then
      select count(*) into v_owner_count
      from public.family_members fm
      where fm.family_id = old.family_id and fm.role = 'owner'
        and fm.user_id <> old.user_id;
      if v_owner_count = 0 then
        raise exception 'Não é permitido remover o último owner da família.';
      end if;
    end if;

    return old;
  end if;

  return null;
end;
$$;

drop trigger if exists trg_guard_family_membership_changes on public.family_members;
create trigger trg_guard_family_membership_changes
  before insert or update or delete on public.family_members
  for each row execute function public.guard_family_membership_changes();

grant execute on function public.guard_family_membership_changes() to authenticated;

commit;

-- Observações:
-- 1) O papel owner inicial é criado pelo trigger add_family_creator_as_owner().
-- 2) Administradores podem convidar/incluir editor, member e viewer.
-- 3) Somente owner pode conceder papel admin.
-- 4) Transferência de propriedade exige fluxo próprio, ainda não implementado no frontend.
-- 5) Homologar INSERT/UPDATE/DELETE com sessões autenticadas distintas antes de produção.



-- =====================================================================
-- supabase/migrations/20261128_audit_trail.sql
-- =====================================================================

-- Gestor R4 | Fase 2: trilha de auditoria por família
-- Registra inclusões, alterações e exclusões nas entidades operacionais.
-- A leitura fica restrita a owner/admin da família; gravação ocorre somente pelos triggers.

begin;

create table if not exists public.audit_events (
  id bigint generated always as identity primary key,
  family_id uuid not null references public.families(id) on delete restrict,
  actor_id uuid references auth.users(id) on delete set null,
  entity_table text not null,
  entity_id uuid not null,
  action text not null check (action in ('INSERT','UPDATE','DELETE')),
  old_data jsonb,
  new_data jsonb,
  created_at timestamptz not null default now()
);

create index if not exists idx_audit_events_family_created
  on public.audit_events(family_id, created_at desc);
create index if not exists idx_audit_events_entity
  on public.audit_events(entity_table, entity_id, created_at desc);
create index if not exists idx_audit_events_actor
  on public.audit_events(actor_id, created_at desc);

alter table public.audit_events enable row level security;

drop policy if exists "family admins read audit events" on public.audit_events;
create policy "family admins read audit events"
  on public.audit_events for select
  using (public.has_family_admin_access(family_id));

-- Não permitir que clientes fabriquem, alterem ou apaguem eventos de auditoria.
revoke all on public.audit_events from anon, authenticated;
grant select on public.audit_events to authenticated;

create or replace function public.capture_family_audit_event()
returns trigger
language plpgsql
security definer
set search_path = public, auth
as $$
declare
  v_data jsonb;
  v_old jsonb;
  v_new jsonb;
  v_family_id uuid;
  v_entity_id uuid;
  v_action text := tg_op;
begin
  -- Exclusões em cascata são representadas pelo evento do registro-pai.
  -- Evita falha quando o registro-pai já foi removido pela própria cascata.
  if tg_op = 'DELETE' and pg_trigger_depth() > 1 then
    return old;
  end if;

  if tg_op = 'DELETE' then
    v_data := to_jsonb(old);
    v_old := v_data;
  else
    v_data := to_jsonb(new);
    if tg_op = 'UPDATE' then v_old := to_jsonb(old); end if;
    v_new := v_data;
  end if;

  v_entity_id := (v_data ->> 'id')::uuid;

  if tg_table_name = 'purchase_lists' then
    v_family_id := (v_data ->> 'family_id')::uuid;
  elsif tg_table_name = 'items' then
    select pl.family_id into v_family_id
    from public.purchase_lists pl
    where pl.id = (v_data ->> 'list_id')::uuid;
  elsif tg_table_name in ('offers','purchases') then
    select pl.family_id into v_family_id
    from public.items i
    join public.purchase_lists pl on pl.id = i.list_id
    where i.id = (v_data ->> 'item_id')::uuid;
  elsif tg_table_name = 'payments' then
    select pl.family_id into v_family_id
    from public.purchases pu
    join public.items i on i.id = pu.item_id
    join public.purchase_lists pl on pl.id = i.list_id
    where pu.id = (v_data ->> 'purchase_id')::uuid;
  else
    raise exception 'Tabela não habilitada para auditoria: %', tg_table_name;
  end if;

  if v_family_id is null then
    raise exception 'Não foi possível determinar a família do registro auditado (%).', tg_table_name;
  end if;

  insert into public.audit_events(
    family_id, actor_id, entity_table, entity_id, action, old_data, new_data
  ) values (
    v_family_id, auth.uid(), tg_table_name, v_entity_id, v_action, v_old, v_new
  );

  if tg_op = 'DELETE' then return old; end if;
  return new;
end;
$$;

drop trigger if exists trg_audit_purchase_lists on public.purchase_lists;
create trigger trg_audit_purchase_lists
  after insert or update or delete on public.purchase_lists
  for each row execute function public.capture_family_audit_event();

drop trigger if exists trg_audit_items on public.items;
create trigger trg_audit_items
  after insert or update or delete on public.items
  for each row execute function public.capture_family_audit_event();

drop trigger if exists trg_audit_offers on public.offers;
create trigger trg_audit_offers
  after insert or update or delete on public.offers
  for each row execute function public.capture_family_audit_event();

drop trigger if exists trg_audit_purchases on public.purchases;
create trigger trg_audit_purchases
  after insert or update or delete on public.purchases
  for each row execute function public.capture_family_audit_event();

drop trigger if exists trg_audit_payments on public.payments;
create trigger trg_audit_payments
  after insert or update or delete on public.payments
  for each row execute function public.capture_family_audit_event();

commit;

-- Pós-implantação:
-- Execute supabase/validation/20261128_post_migration_diagnostics.sql.
-- Em seguida, execute os testes documentados em docs/IMPLANTACAO_V11.md.
