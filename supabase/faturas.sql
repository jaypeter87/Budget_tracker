-- =====================================================================
-- Budget Tracker: criar custos e equipamentos a partir de uma fatura
--
-- Correr UMA vez no Supabase: SQL Editor > New query > colar tudo > Run.
-- Precisa que o supabase/contas.sql e o supabase/equipamentos.sql já
-- tenham sido corridos. Pode ser corrido de novo sem problema.
--
-- O que faz:
--   * custos e equipamentos ganham o nº do documento e o NIF do emitente
--     da fatura (para avisar quando a mesma fatura entra duas vezes);
--   * o perfil ganha um NIF opcional (para não confundir o NIF do próprio
--     utilizador, que aparece como cliente, com o do fornecedor);
--   * cria a tabela fatura_regras, com o que a app aprende quando o
--     utilizador corrige um valor lido. As regras são de cada utilizador:
--     só quem as criou as vê e altera.
-- Sem este ficheiro a leitura de faturas funciona na mesma, mas sem
-- aprendizagem nem aviso de fatura repetida.
-- =====================================================================

-- 1) Colunas novas ---------------------------------------------------------
alter table public.custos       add column if not exists documento_ref text;
alter table public.custos       add column if not exists documento_nif text;
alter table public.equipamentos add column if not exists documento_ref text;
alter table public.equipamentos add column if not exists documento_nif text;
alter table public.perfis       add column if not exists nif text;

create index if not exists custos_documento_idx       on public.custos (documento_nif, documento_ref);
create index if not exists equipamentos_documento_idx on public.equipamentos (documento_nif, documento_ref);

-- 2) Regras aprendidas: uma por utilizador, fornecedor, campo e valor -------
-- fornecedor_id acompanha o tipo do id de fornecedores
do $$
declare t text;
begin
  select format_type(a.atttypid, a.atttypmod) into t
  from pg_attribute a
  where a.attrelid = 'public.fornecedores'::regclass and a.attname = 'id';

  execute format($f$
    create table if not exists public.fatura_regras (
      id            text primary key default gen_random_uuid()::text,
      fornecedor_id %1$s not null references public.fornecedores(id) on delete cascade,
      campo         text not null check (campo in ('total','data','descricao','nome_fatura')),
      valor         text not null,
      acertos       integer not null default 0,
      falhas        integer not null default 0,
      dono_id       uuid not null default auth.uid() references auth.users(id) on delete cascade,
      atualizado_em timestamptz not null default now()
    )$f$, t);
end $$;
create unique index if not exists fatura_regras_unica on public.fatura_regras (dono_id, fornecedor_id, campo, valor);
create index if not exists fatura_regras_fornecedor_idx on public.fatura_regras (fornecedor_id);

-- 3) Regras de acesso: cada utilizador só vê e altera as suas regras --------
alter table public.fatura_regras enable row level security;
drop policy if exists fatura_regras_proprias on public.fatura_regras;
create policy fatura_regras_proprias on public.fatura_regras for all to authenticated
  using (dono_id = auth.uid()) with check (dono_id = auth.uid());

grant select, insert, update, delete on public.fatura_regras to authenticated;

-- 4) Tempo real (a app recarrega quando as regras mudam noutro dispositivo) --
do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime')
     and not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'fatura_regras') then
    execute 'alter publication supabase_realtime add table public.fatura_regras';
  end if;
end $$;

-- Para confirmar: deve mostrar as 3 colunas novas em custos/equipamentos/perfis e a tabela
-- select table_name, column_name from information_schema.columns
--  where table_schema = 'public' and column_name in ('documento_ref','documento_nif','nif') order by 1,2;
