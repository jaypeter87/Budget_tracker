-- =====================================================================
-- Budget Tracker: orçamentos por rubrica nos eventos (tab Orçamentos)
--
-- Correr UMA vez no Supabase: SQL Editor > New query > colar tudo > Run.
-- Precisa do supabase/contas.sql e do supabase/anexos.sql.
-- Pode ser corrido de novo sem problema (não duplica nada).
--
-- O que faz:
--   * evento_rubricas: as rubricas de cada evento (ex.: Catering);
--   * evento_pedidos: os pedidos de orçamento de cada rubrica. Sem valor =
--     a aguardar resposta; com custo_id = já convertido em custo;
--   * evento_pedido_anexos: os ficheiros de cada pedido.
-- Os custos e os eventos que já existem não mudam.
-- =====================================================================

-- 1) Tabelas (o tipo dos ids acompanha o das tabelas que já existem) ------
do $$
declare t_ev text; t_cu text; t_fo text;
begin
  select format_type(atttypid, atttypmod) into t_ev from pg_attribute where attrelid = 'public.eventos'::regclass      and attname = 'id';
  select format_type(atttypid, atttypmod) into t_cu from pg_attribute where attrelid = 'public.custos'::regclass       and attname = 'id';
  select format_type(atttypid, atttypmod) into t_fo from pg_attribute where attrelid = 'public.fornecedores'::regclass and attname = 'id';

  execute format($f$
    create table if not exists public.evento_rubricas (
      id         %1$s primary key,
      evento_id  %1$s not null references public.eventos(id) on delete cascade,
      nome       text not null check (length(trim(nome)) > 0),
      criado_em  timestamptz not null default now()
    )$f$, t_ev);

  -- Se o custo for eliminado, custo_id volta a vazio e o pedido fica de novo por converter.
  execute format($f$
    create table if not exists public.evento_pedidos (
      id            %1$s primary key,
      rubrica_id    %1$s not null references public.evento_rubricas(id) on delete cascade,
      descricao     text not null check (length(trim(descricao)) > 0),
      fornecedor_id %3$s references public.fornecedores(id) on delete set null,
      valor         numeric(12,2) check (valor is null or valor > 0),
      notas         text not null default '',
      custo_id      %2$s unique references public.custos(id) on delete set null,
      criado_em     timestamptz not null default now()
    )$f$, t_ev, t_cu, t_fo);

  execute format($f$
    create table if not exists public.evento_pedido_anexos (
      id               %1$s primary key,
      pedido_id        %1$s not null references public.evento_pedidos(id) on delete cascade,
      nome             text not null,
      caminho          text not null unique,
      mime             text not null default 'application/octet-stream',
      tamanho_original bigint not null check (tamanho_original >= 0),
      tamanho          bigint not null check (tamanho >= 0),
      compactacao      text not null default 'nenhuma' check (compactacao in ('nenhuma','imagem','gzip')),
      criado_em        timestamptz not null default now()
    )$f$, t_ev);
end $$;

create index if not exists evento_rubricas_evento_idx     on public.evento_rubricas (evento_id);
create index if not exists evento_pedidos_rubrica_idx     on public.evento_pedidos (rubrica_id);
create index if not exists evento_pedidos_fornecedor_idx  on public.evento_pedidos (fornecedor_id);
create index if not exists evento_pedido_anexos_idx       on public.evento_pedido_anexos (pedido_id);


-- 2) Regras de acesso: quem vê o evento vê e gere os seus orçamentos -------
alter table public.evento_rubricas      enable row level security;
alter table public.evento_pedidos       enable row level security;
alter table public.evento_pedido_anexos enable row level security;
grant select, insert, update, delete on public.evento_rubricas, public.evento_pedidos, public.evento_pedido_anexos to authenticated;

drop policy if exists rubricas_acesso      on public.evento_rubricas;
drop policy if exists pedidos_acesso       on public.evento_pedidos;
drop policy if exists pedido_anexos_acesso on public.evento_pedido_anexos;

create policy rubricas_acesso on public.evento_rubricas for all to authenticated
  using (public.bt_ve_evento(evento_id::text))
  with check (public.bt_ve_evento(evento_id::text));

-- (as consultas abaixo herdam as regras das tabelas de cima)
-- Um pedido só pode ser ligado a um custo do mesmo evento.
create policy pedidos_acesso on public.evento_pedidos for all to authenticated
  using (exists (select 1 from public.evento_rubricas r where r.id = evento_pedidos.rubrica_id))
  with check (
    exists (select 1 from public.evento_rubricas r where r.id = evento_pedidos.rubrica_id)
    and (evento_pedidos.custo_id is null or exists (
      select 1 from public.custos c
      join public.evento_rubricas r on r.evento_id = c.evento_id
      where c.id = evento_pedidos.custo_id and r.id = evento_pedidos.rubrica_id)));

create policy pedido_anexos_acesso on public.evento_pedido_anexos for all to authenticated
  using (exists (select 1 from public.evento_pedidos p where p.id = evento_pedido_anexos.pedido_id))
  with check (exists (select 1 from public.evento_pedidos p where p.id = evento_pedido_anexos.pedido_id));


-- 3) Ficheiros: espaço "anexos", pasta orc/<pedido>/ -----------------------
drop policy if exists orc_ficheiros_ver      on storage.objects;
drop policy if exists orc_ficheiros_inserir  on storage.objects;
drop policy if exists orc_ficheiros_eliminar on storage.objects;
create policy orc_ficheiros_ver on storage.objects for select to authenticated
  using (bucket_id = 'anexos' and (storage.foldername(name))[1] = 'orc'
         and exists (select 1 from public.evento_pedidos p where p.id::text = (storage.foldername(name))[2]));
create policy orc_ficheiros_inserir on storage.objects for insert to authenticated
  with check (bucket_id = 'anexos' and (storage.foldername(name))[1] = 'orc'
         and exists (select 1 from public.evento_pedidos p where p.id::text = (storage.foldername(name))[2]));
create policy orc_ficheiros_eliminar on storage.objects for delete to authenticated
  using (bucket_id = 'anexos' and (storage.foldername(name))[1] = 'orc'
         and exists (select 1 from public.evento_pedidos p where p.id::text = (storage.foldername(name))[2]));


-- 4) Tempo real ------------------------------------------------------------
do $$
declare t text;
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    foreach t in array array['evento_rubricas','evento_pedidos','evento_pedido_anexos'] loop
      if not exists (select 1 from pg_publication_tables
                     where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = t) then
        execute format('alter publication supabase_realtime add table public.%I', t);
      end if;
    end loop;
  end if;
end $$;

notify pgrst, 'reload schema';

-- Para confirmar: deve mostrar as 3 tabelas novas
-- select tablename from pg_tables where schemaname = 'public'
--  and tablename in ('evento_rubricas','evento_pedidos','evento_pedido_anexos');
