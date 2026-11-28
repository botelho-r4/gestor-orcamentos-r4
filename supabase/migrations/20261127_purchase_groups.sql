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
