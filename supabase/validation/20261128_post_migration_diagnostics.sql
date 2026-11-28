-- Gestor R4 | Diagnóstico pós-migração (somente leitura)
-- Execute no SQL Editor do Supabase APÓS aplicar as migrações.
-- Este roteiro verifica estrutura e integridade. Não substitui testes de RLS
-- autenticados com duas contas reais e famílias distintas.

-- 1) Estrutura multi-família: tabelas e colunas esperadas.
select
  to_regclass('public.families') as families_table,
  to_regclass('public.family_members') as family_members_table,
  to_regclass('public.platform_admins') as platform_admins_table,
  to_regclass('public.audit_events') as audit_events_table,\n  to_regclass('public.family_invitations') as family_invitations_table;

select
  table_name,
  column_name,
  data_type,
  is_nullable
from information_schema.columns
where table_schema = 'public'
  and (
    (table_name = 'purchase_lists' and column_name = 'family_id')
    or (table_name = 'audit_events' and column_name in
      ('family_id','actor_id','entity_table','entity_id','action','created_at'))
  )
order by table_name, ordinal_position;

-- 2) Listas sem família: o resultado esperado é zero.
select count(*) as purchase_lists_without_family
from public.purchase_lists
where family_id is null;

-- 3) Usuários com listas, mas sem vínculo familiar: esperado zero.
select count(*) as users_with_lists_without_membership
from (
  select distinct pl.user_id
  from public.purchase_lists pl
  where not exists (
    select 1 from public.family_members fm where fm.user_id = pl.user_id
  )
) missing;

-- 4) Listas cujo proprietário não pertence à família atribuída.
-- Pode retornar linhas legítimas se a lista tiver sido compartilhada e
-- seu criador tiver sido removido da família; revisar caso a caso.
select pl.id, pl.name, pl.user_id, pl.family_id
from public.purchase_lists pl
where not exists (
  select 1 from public.family_members fm
  where fm.family_id = pl.family_id
    and fm.user_id = pl.user_id
)
order by pl.created_at desc
limit 100;

-- 5) Verificar RLS habilitado nas tabelas sensíveis: esperado true em todas.
select
  c.relname as table_name,
  c.relrowsecurity as rls_enabled,
  c.relforcerowsecurity as rls_forced
from pg_class c
join pg_namespace n on n.oid = c.relnamespace
where n.nspname = 'public'
  and c.relname in (
    'families','family_members','platform_admins',
    'purchase_lists','items','offers','purchases','payments','audit_events','family_invitations'
  )
order by c.relname;

-- 6) Listar políticas efetivamente instaladas.
select schemaname, tablename, policyname, permissive, roles, cmd, qual, with_check
from pg_policies
where schemaname = 'public'
  and tablename in (
    'families','family_members','platform_admins',
    'purchase_lists','items','offers','purchases','payments','audit_events'
  )
order by tablename, policyname;

-- 7) Triggers de auditoria: esperado um por tabela operacional.
select
  event_object_table as table_name,
  trigger_name,
  action_timing,
  event_manipulation
from information_schema.triggers
where trigger_schema = 'public'
  and trigger_name like 'trg_audit_%'
order by event_object_table, trigger_name, event_manipulation;

-- 8) Resumo da auditoria existente.
select
  entity_table,
  action,
  count(*) as events,
  max(created_at) as latest_event
from public.audit_events
group by entity_table, action
order by entity_table, action;

-- 9) Quantidade de usuários por família e papel.
select
  f.id as family_id,
  f.name as family_name,
  fm.role,
  count(*) as members
from public.families f
left join public.family_members fm on fm.family_id = f.id
group by f.id, f.name, fm.role
order by f.name, fm.role;

-- 10) Convites: verificar RLS, índices e RPC de aceite.
select
  c.relname as table_name,
  c.relrowsecurity as rls_enabled,
  c.relforcerowsecurity as rls_forced
from pg_class c
join pg_namespace n on n.oid = c.relnamespace
where n.nspname = 'public'
  and c.relname = 'family_invitations';

select schemaname, tablename, policyname, cmd, qual, with_check
from pg_policies
where schemaname = 'public'
  and tablename = 'family_invitations'
order by policyname;

select
  p.proname as function_name,
  pg_get_function_identity_arguments(p.oid) as arguments,
  p.prosecdef as security_definer
from pg_proc p
join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'public'
  and p.proname in ('accept_family_invitation','guard_family_membership_changes')
order by p.proname;

-- 11) Convites: conferir pendências, aceitos e expirados sem exibir hashes.
select
  count(*) filter (where accepted_at is null and expires_at > now()) as pending,
  count(*) filter (where accepted_at is not null) as accepted,
  count(*) filter (where accepted_at is null and expires_at <= now()) as expired
from public.family_invitations;
