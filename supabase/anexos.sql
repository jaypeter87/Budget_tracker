-- =====================================================================
-- Anexos dos custos: orçamentos, faturas e comprovativos de pagamento
-- Correr UMA vez no Supabase: SQL Editor > New query > colar > Run.
-- Pode ser corrido de novo sem problema (não duplica nada).
-- =====================================================================

-- 1) Tabela "anexos" (o tipo do id acompanha o tipo do id da tabela custos)
do $$
declare t text;
begin
  select format_type(a.atttypid, a.atttypmod) into t
  from pg_attribute a
  where a.attrelid = 'public.custos'::regclass and a.attname = 'id';

  execute format($f$
    create table if not exists public.anexos (
      id               %1$s primary key,
      custo_id         %1$s not null references public.custos(id) on delete cascade,
      tipo             text not null check (tipo in ('orcamento','fatura','comprovativo')),
      nome             text not null,
      caminho          text not null unique,
      mime             text not null default 'application/octet-stream',
      tamanho_original bigint not null check (tamanho_original >= 0),
      tamanho          bigint not null check (tamanho >= 0),
      compactacao      text not null default 'nenhuma' check (compactacao in ('nenhuma','imagem','gzip')),
      criado_em        timestamptz not null default now()
    )$f$, t);
end $$;

create index if not exists anexos_custo_id_idx on public.anexos (custo_id);

-- 2) Regras de acesso: quem pode ver o custo pode ver e gerir os seus anexos
--    (herda as regras que já existem na tabela custos).
alter table public.anexos enable row level security;
grant select, insert, update, delete on public.anexos to authenticated;

drop policy if exists anexos_ver       on public.anexos;
drop policy if exists anexos_inserir   on public.anexos;
drop policy if exists anexos_alterar   on public.anexos;
drop policy if exists anexos_eliminar  on public.anexos;

create policy anexos_ver on public.anexos for select to authenticated
  using (exists (select 1 from public.custos c where c.id = anexos.custo_id));
create policy anexos_inserir on public.anexos for insert to authenticated
  with check (exists (select 1 from public.custos c where c.id = anexos.custo_id));
create policy anexos_alterar on public.anexos for update to authenticated
  using (exists (select 1 from public.custos c where c.id = anexos.custo_id))
  with check (exists (select 1 from public.custos c where c.id = anexos.custo_id));
create policy anexos_eliminar on public.anexos for delete to authenticated
  using (exists (select 1 from public.custos c where c.id = anexos.custo_id));

-- 3) Tempo real (para a outra pessoa ver logo os anexos novos)
do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime')
     and not exists (select 1 from pg_publication_tables
                     where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'anexos') then
    alter publication supabase_realtime add table public.anexos;
  end if;
end $$;

-- 4) Espaço de ficheiros privado "anexos" (máximo 25 MB por ficheiro)
insert into storage.buckets (id, name, public, file_size_limit)
values ('anexos', 'anexos', false, 26214400)
on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit;

-- Os ficheiros ficam numa pasta com o id do custo: <custo_id>/<anexo_id>.<ext>
drop policy if exists anexos_ficheiros_ver      on storage.objects;
drop policy if exists anexos_ficheiros_inserir  on storage.objects;
drop policy if exists anexos_ficheiros_eliminar on storage.objects;

create policy anexos_ficheiros_ver on storage.objects for select to authenticated
  using (bucket_id = 'anexos'
         and exists (select 1 from public.custos c where c.id::text = (storage.foldername(name))[1]));
create policy anexos_ficheiros_inserir on storage.objects for insert to authenticated
  with check (bucket_id = 'anexos'
              and exists (select 1 from public.custos c where c.id::text = (storage.foldername(name))[1]));
create policy anexos_ficheiros_eliminar on storage.objects for delete to authenticated
  using (bucket_id = 'anexos'
         and exists (select 1 from public.custos c where c.id::text = (storage.foldername(name))[1]));
