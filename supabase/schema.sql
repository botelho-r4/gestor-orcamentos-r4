-- Gestor de Orçamentos R4 | esquema inicial do banco
-- Execute no SQL Editor do projeto Supabase após revisar as políticas.
create extension if not exists pgcrypto;

create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  display_name text,
  created_at timestamptz not null default now()
);

create table if not exists public.purchase_lists (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  name text not null,
  purpose text,
  reference_date date,
  status text not null default 'planning' check (status in ('planning','quoting','in_progress','completed','archived')),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  purchase_group_id uuid,
  purchase_group_name text
);

create index if not exists idx_purchase_lists_group
  on public.purchase_lists(user_id, purchase_group_id)
  where purchase_group_id is not null;

create table if not exists public.items (
  id uuid primary key default gen_random_uuid(),
  list_id uuid not null references public.purchase_lists(id) on delete cascade,
  description text not null,
  brand text,
  specifications text,
  quantity numeric(12,3) not null default 1 check (quantity > 0),
  unit text default 'unidade',
  category text,
  status text not null default 'pending' check (status in ('pending','quoted','selected','purchased','cancelled')),
  selected_offer_id uuid,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table if not exists public.offers (
  id uuid primary key default gen_random_uuid(),
  item_id uuid not null references public.items(id) on delete cascade,
  store_name text not null,
  product_name text,
  product_url text,
  unit_price numeric(12,2) not null check (unit_price >= 0),
  shipping_cost numeric(12,2) check (shipping_cost is null or shipping_cost >= 0),
  checked_at timestamptz not null default now(),
  notes text
);
alter table public.items drop constraint if exists items_selected_offer_id_fkey;
alter table public.items add constraint items_selected_offer_id_fkey foreign key (selected_offer_id) references public.offers(id) on delete set null;

create table if not exists public.purchases (
  id uuid primary key default gen_random_uuid(),
  item_id uuid not null references public.items(id) on delete restrict,
  store_name text not null,
  purchased_quantity numeric(12,3) not null check (purchased_quantity > 0),
  unit_price_paid numeric(12,2) not null check (unit_price_paid >= 0),
  purchased_at date not null default current_date,
  receipt_path text,
  notes text,
  created_at timestamptz not null default now()
);

create table if not exists public.payments (
  id uuid primary key default gen_random_uuid(),
  purchase_id uuid not null references public.purchases(id) on delete cascade,
  method text not null check (method in ('credit','debit','pix','cash','bank_transfer','other')),
  amount numeric(12,2) not null check (amount > 0),
  installments integer not null default 1 check (installments > 0),
  paid_at date not null default current_date,
  notes text
);

create index if not exists idx_lists_user_date on public.purchase_lists(user_id, reference_date desc);
create index if not exists idx_items_list on public.items(list_id);
create index if not exists idx_offers_item on public.offers(item_id, checked_at desc);
create index if not exists idx_purchases_item_date on public.purchases(item_id, purchased_at desc);

alter table public.profiles enable row level security;
alter table public.purchase_lists enable row level security;
alter table public.items enable row level security;
alter table public.offers enable row level security;
alter table public.purchases enable row level security;
alter table public.payments enable row level security;

create policy "profile owner can read own profile" on public.profiles for select using (auth.uid() = id);
create policy "profile owner can update own profile" on public.profiles for update using (auth.uid() = id) with check (auth.uid() = id);
create policy "owner manages own lists" on public.purchase_lists for all using (auth.uid() = user_id) with check (auth.uid() = user_id);
create policy "owner manages items in own lists" on public.items for all using (exists (select 1 from public.purchase_lists l where l.id = list_id and l.user_id = auth.uid())) with check (exists (select 1 from public.purchase_lists l where l.id = list_id and l.user_id = auth.uid()));
create policy "owner manages offers for own items" on public.offers for all using (exists (select 1 from public.items i join public.purchase_lists l on l.id = i.list_id where i.id = item_id and l.user_id = auth.uid())) with check (exists (select 1 from public.items i join public.purchase_lists l on l.id = i.list_id where i.id = item_id and l.user_id = auth.uid()));
create policy "owner manages purchases for own items" on public.purchases for all using (exists (select 1 from public.items i join public.purchase_lists l on l.id = i.list_id where i.id = item_id and l.user_id = auth.uid())) with check (exists (select 1 from public.items i join public.purchase_lists l on l.id = i.list_id where i.id = item_id and l.user_id = auth.uid()));
create policy "owner manages payments for own purchases" on public.payments for all using (exists (select 1 from public.purchases p join public.items i on i.id = p.item_id join public.purchase_lists l on l.id = i.list_id where p.id = purchase_id and l.user_id = auth.uid())) with check (exists (select 1 from public.purchases p join public.items i on i.id = p.item_id join public.purchase_lists l on l.id = i.list_id where p.id = purchase_id and l.user_id = auth.uid()));

-- Permissões SQL para que usuários autenticados acessem as tabelas via PostgREST.
-- A segurança por usuário continua sendo aplicada pelas políticas RLS acima.
grant usage on schema public to authenticated;
grant select, insert, update, delete on public.profiles to authenticated;
grant select, insert, update, delete on public.purchase_lists to authenticated;
grant select, insert, update, delete on public.items to authenticated;
grant select, insert, update, delete on public.offers to authenticated;
grant select, insert, update, delete on public.purchases to authenticated;
grant select, insert, update, delete on public.payments to authenticated;

-- Próxima etapa: configurar Storage privado para comprovantes e conectar o frontend.