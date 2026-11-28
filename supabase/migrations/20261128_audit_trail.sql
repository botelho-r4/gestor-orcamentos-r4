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
