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
