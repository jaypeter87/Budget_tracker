-- =====================================================================
-- Budget Tracker: módulo Orçamento (ordenados e conta conjunta)
--
-- Correr UMA vez no Supabase: SQL Editor > New query > colar tudo > Run.
-- Precisa que o contas.sql e o equipamentos.sql já tenham sido corridos.
-- Pode ser corrido de novo sem problema (não duplica nada).
--
-- O que faz:
--   * cria as tabelas orcamentos, orcamento_membros, orcamento_despesas,
--     orcamento_ordenados e orcamento_meses;
--   * quem cria um orçamento fica logo como membro; os outros entram por
--     partilha (email de uma conta existente), como nos eventos;
--   * todos os membros veem e editam o orçamento; só o dono o elimina ou
--     remove pessoas.
-- =====================================================================

-- 1) Tabelas ---------------------------------------------------------------
create table if not exists public.orcamentos (
  id             text primary key default gen_random_uuid()::text,
  nome           text not null,
  metodo         text not null default 'proporcional' check (metodo in ('proporcional','iguais','fixa')),
  poupanca_tipo  text not null default 'percentagem' check (poupanca_tipo in ('percentagem','valor')),
  poupanca_valor numeric(12,2) not null default 0 check (poupanca_valor >= 0),
  dono_id        uuid not null default auth.uid() references auth.users(id) on delete cascade,
  criado_em      timestamptz not null default now()
);
create index if not exists orcamentos_dono_idx on public.orcamentos (dono_id);

create table if not exists public.orcamento_membros (
  orcamento_id      text not null references public.orcamentos(id) on delete cascade,
  utilizador_id     uuid not null references auth.users(id) on delete cascade,
  ordenado_habitual numeric(12,2) not null default 0 check (ordenado_habitual >= 0),
  percentagem       numeric(5,2) check (percentagem between 0 and 100),
  adicionado_por    uuid references auth.users(id) on delete set null,
  criado_em         timestamptz not null default now(),
  primary key (orcamento_id, utilizador_id)
);
create index if not exists orcamento_membros_utilizador_idx on public.orcamento_membros (utilizador_id);

create table if not exists public.orcamento_despesas (
  id            text primary key default gen_random_uuid()::text,
  orcamento_id  text not null references public.orcamentos(id) on delete cascade,
  nome          text not null,
  categoria     text not null default '',
  valor         numeric(12,2) not null check (valor >= 0),
  periodicidade integer not null default 1 check (periodicidade in (1,2,3,6,12)),
  ativa         boolean not null default true,
  criado_em     timestamptz not null default now()
);
create index if not exists orcamento_despesas_orc_idx on public.orcamento_despesas (orcamento_id);

create table if not exists public.orcamento_ordenados (
  id            text primary key default gen_random_uuid()::text,
  orcamento_id  text not null references public.orcamentos(id) on delete cascade,
  utilizador_id uuid not null references auth.users(id) on delete cascade,
  mes           text not null check (mes ~ '^\d{4}-\d{2}$'),
  valor         numeric(12,2) not null check (valor >= 0),
  data_rececao  date,
  nota          text not null default '',
  criado_em     timestamptz not null default now(),
  unique (orcamento_id, utilizador_id, mes)
);

create table if not exists public.orcamento_meses (
  orcamento_id text not null references public.orcamentos(id) on delete cascade,
  mes          text not null check (mes ~ '^\d{4}-\d{2}$'),
  resumo       jsonb not null,
  fechado_por  uuid references auth.users(id) on delete set null,
  fechado_em   timestamptz not null default now(),
  primary key (orcamento_id, mes)
);

-- O dono não muda; quem cria o orçamento fica logo como membro.
drop trigger if exists bt_manter_dono on public.orcamentos;
create trigger bt_manter_dono before update on public.orcamentos for each row execute function public.bt_manter_dono();

create or replace function public.bt_orcamento_dono_membro() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into public.orcamento_membros (orcamento_id, utilizador_id, adicionado_por)
  values (new.id, new.dono_id, new.dono_id)
  on conflict do nothing;
  return new;
end $$;
drop trigger if exists bt_orcamento_dono_membro on public.orcamentos;
create trigger bt_orcamento_dono_membro after insert on public.orcamentos for each row execute function public.bt_orcamento_dono_membro();


-- 2) Funções de apoio -------------------------------------------------------
create or replace function public.bt_ve_orcamento(p_orcamento text) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.orcamentos o where o.id = p_orcamento and o.dono_id = auth.uid())
      or exists (select 1 from public.orcamento_membros m where m.orcamento_id = p_orcamento and m.utilizador_id = auth.uid());
$$;

-- Perfis visíveis: quem partilha um evento, um equipamento ou um orçamento comigo.
create or replace function public.bt_partilha_com(p_outro uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select p_outro = auth.uid()
    or exists (
      select 1 from public.eventos e
      where (e.dono_id = auth.uid() or exists (select 1 from public.evento_participantes a where a.evento_id = e.id and a.utilizador_id = auth.uid()))
        and (e.dono_id = p_outro   or exists (select 1 from public.evento_participantes b where b.evento_id = e.id and b.utilizador_id = p_outro)))
    or exists (
      select 1 from public.equipamentos q
      where (q.dono_id = auth.uid() or exists (select 1 from public.equipamento_participantes a where a.equipamento_id = q.id and a.utilizador_id = auth.uid()))
        and (q.dono_id = p_outro   or exists (select 1 from public.equipamento_participantes b where b.equipamento_id = q.id and b.utilizador_id = p_outro)))
    or exists (
      select 1 from public.orcamento_membros a
      join public.orcamento_membros b on b.orcamento_id = a.orcamento_id
      where a.utilizador_id = auth.uid() and b.utilizador_id = p_outro);
$$;


-- 3) Regras de acesso -------------------------------------------------------
do $$
declare r record;
begin
  for r in select schemaname, tablename, policyname from pg_policies
           where schemaname = 'public'
             and tablename in ('orcamentos','orcamento_membros','orcamento_despesas','orcamento_ordenados','orcamento_meses')
  loop
    execute format('drop policy %I on %I.%I', r.policyname, r.schemaname, r.tablename);
  end loop;
end $$;

alter table public.orcamentos          enable row level security;
alter table public.orcamento_membros   enable row level security;
alter table public.orcamento_despesas  enable row level security;
alter table public.orcamento_ordenados enable row level security;
alter table public.orcamento_meses     enable row level security;

grant select, insert, update, delete on public.orcamentos, public.orcamento_despesas,
  public.orcamento_ordenados, public.orcamento_meses to authenticated;
grant select, update on public.orcamento_membros to authenticated;

-- (o "dono_id = auth.uid()" deixa gravar um orçamento novo com upsert, antes de existir)
create policy orcamentos_ver      on public.orcamentos for select to authenticated using (dono_id = auth.uid() or public.bt_ve_orcamento(id));
create policy orcamentos_criar    on public.orcamentos for insert to authenticated with check (dono_id = auth.uid());
create policy orcamentos_alterar  on public.orcamentos for update to authenticated
  using (dono_id = auth.uid() or public.bt_ve_orcamento(id)) with check (dono_id = auth.uid() or public.bt_ve_orcamento(id));
create policy orcamentos_eliminar on public.orcamentos for delete to authenticated using (dono_id = auth.uid());

create policy orc_membros_ver     on public.orcamento_membros for select to authenticated using (public.bt_ve_orcamento(orcamento_id));
create policy orc_membros_alterar on public.orcamento_membros for update to authenticated
  using (public.bt_ve_orcamento(orcamento_id)) with check (public.bt_ve_orcamento(orcamento_id));

do $$
declare t text;
begin
  foreach t in array array['orcamento_despesas','orcamento_ordenados','orcamento_meses'] loop
    execute format('create policy %I on public.%I for select to authenticated using (public.bt_ve_orcamento(orcamento_id))', t || '_ver', t);
    execute format('create policy %I on public.%I for insert to authenticated with check (public.bt_ve_orcamento(orcamento_id))', t || '_criar', t);
    execute format('create policy %I on public.%I for update to authenticated using (public.bt_ve_orcamento(orcamento_id)) with check (public.bt_ve_orcamento(orcamento_id))', t || '_alterar', t);
    execute format('create policy %I on public.%I for delete to authenticated using (public.bt_ve_orcamento(orcamento_id))', t || '_eliminar', t);
  end loop;
end $$;


-- 4) Funções chamadas pela aplicação ----------------------------------------
create or replace function public.partilhar_orcamento(p_orcamento text, p_email text) returns json
language plpgsql security definer set search_path = public as $$
declare v_user uuid;
begin
  if not public.bt_ve_orcamento(p_orcamento) then
    raise exception 'Não tem acesso a este orçamento.';
  end if;
  select id into v_user from auth.users where lower(email) = lower(trim(p_email));
  if v_user is null then
    raise exception 'Não há nenhuma conta com este email. A pessoa tem de se registar primeiro.';
  end if;
  insert into public.orcamento_membros (orcamento_id, utilizador_id, adicionado_por)
  values (p_orcamento, v_user, auth.uid())
  on conflict do nothing;
  return (select json_build_object('id', p.id, 'nome', p.nome, 'email', p.email) from public.perfis p where p.id = v_user);
end $$;

create or replace function public.remover_membro_orcamento(p_orcamento text, p_utilizador uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from public.orcamentos where id = p_orcamento and dono_id = auth.uid()) then
    raise exception 'Só o dono do orçamento pode remover pessoas.';
  end if;
  if p_utilizador = auth.uid() then
    raise exception 'O dono não pode sair do próprio orçamento.';
  end if;
  delete from public.orcamento_membros where orcamento_id = p_orcamento and utilizador_id = p_utilizador;
end $$;

create or replace function public.sair_orcamento(p_orcamento text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if exists (select 1 from public.orcamentos where id = p_orcamento and dono_id = auth.uid()) then
    raise exception 'O dono não pode sair do próprio orçamento; pode eliminá-lo.';
  end if;
  delete from public.orcamento_membros where orcamento_id = p_orcamento and utilizador_id = auth.uid();
end $$;

-- Eliminar conta passa a apagar também os orçamentos de que é dono.
create or replace function public.eliminar_conta() returns void
language plpgsql security definer set search_path = public as $$
declare v_me uuid := auth.uid();
begin
  if v_me is null then raise exception 'Sessão inválida.'; end if;
  delete from public.orcamentos where dono_id = v_me;
  delete from public.orcamento_membros where utilizador_id = v_me;
  delete from public.equipamentos where dono_id = v_me;
  delete from public.equipamento_participantes where utilizador_id = v_me;
  delete from public.categorias_equipamento where dono_id = v_me;
  delete from public.custos where evento_id in (select id from public.eventos where dono_id = v_me);
  delete from public.eventos where dono_id = v_me;
  delete from public.evento_participantes where utilizador_id = v_me;
  update public.custos set fornecedor_id = null where fornecedor_id in (select id from public.fornecedores where dono_id = v_me);
  delete from public.fornecedores where dono_id = v_me;
  delete from public.tipos_custo  where dono_id = v_me
    and id not in (select tipo_id from public.custos where tipo_id is not null);
  delete from auth.users where id = v_me;
end $$;

revoke all on function public.partilhar_orcamento(text, text), public.remover_membro_orcamento(text, uuid),
                       public.sair_orcamento(text), public.eliminar_conta() from public, anon;
grant execute on function public.partilhar_orcamento(text, text), public.remover_membro_orcamento(text, uuid),
                          public.sair_orcamento(text), public.eliminar_conta() to authenticated;


-- 5) Tempo real ---------------------------------------------------------------
do $$
declare t text;
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    foreach t in array array['orcamentos','orcamento_membros','orcamento_despesas','orcamento_ordenados','orcamento_meses'] loop
      if not exists (select 1 from pg_publication_tables
                     where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = t) then
        execute format('alter publication supabase_realtime add table public.%I', t);
      end if;
    end loop;
  end if;
end $$;

notify pgrst, 'reload schema';
