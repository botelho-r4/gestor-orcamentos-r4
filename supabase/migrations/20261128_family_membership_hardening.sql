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
