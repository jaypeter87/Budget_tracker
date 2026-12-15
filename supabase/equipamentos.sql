-- =====================================================================
-- Budget Tracker: módulo Equipamentos (compras, lojas e garantias)
--
-- Correr UMA vez no Supabase: SQL Editor > New query > colar tudo > Run.
-- Precisa que o supabase/contas.sql já tenha sido corrido.
-- Pode ser corrido de novo sem problema (não duplica nada).
--
-- O que faz:
--   * cria as tabelas categorias_equipamento, equipamentos,
--     equipamento_participantes, equipamento_reparacoes e equipamento_anexos;
--   * cada conta recebe 8 categorias base (as contas novas também);
--   * regras de acesso iguais às dos eventos: dono e participantes;
--   * as lojas são fornecedores do catálogo que já existe, e quem participa
--     num equipamento vê a loja e a categoria do dono;
--   * os ficheiros ficam no mesmo espaço "anexos", na pasta eq/<equipamento>/.
-- =====================================================================

-- 1) Tabelas ---------------------------------------------------------------
create table if not exists public.categorias_equipamento (
  id        text primary key default gen_random_uuid()::text,
  nome      text not null,
  ativo     boolean not null default true,
  dono_id   uuid not null default auth.uid() references auth.users(id) on delete cascade,
  criado_em timestamptz not null default now()
);
create unique index if not exists categorias_equipamento_dono_nome on public.categorias_equipamento (dono_id, nome);

-- a loja aponta para fornecedores(id); o tipo da coluna acompanha o tipo do id de fornecedores
do $$
declare t text;
begin
  select format_type(a.atttypid, a.atttypmod) into t
  from pg_attribute a
  where a.attrelid = 'public.fornecedores'::regclass and a.attname = 'id';

  execute format($f$
    create table if not exists public.equipamentos (
      id                      text primary key default gen_random_uuid()::text,
      nome                    text not null,
      categoria_id            text references public.categorias_equipamento(id) on delete set null,
      marca                   text not null default '',
      modelo                  text not null default '',
      numero_serie            text not null default '',
      fornecedor_id           %1$s references public.fornecedores(id) on delete set null,
      data_compra             date not null,
      preco                   numeric(12,2) not null check (preco >= 0),
      condicao                text not null default 'novo' check (condicao in ('novo','recondicionado','usado')),
      garantia_meses          integer not null default 36 check (garantia_meses between 0 and 240),
      garantia_comercial_ate  date,
      estado                  text not null default 'em_uso' check (estado in ('em_uso','avariado','vendido','abatido')),
      foto                    text,
      notas                   text not null default '',
      dono_id                 uuid not null default auth.uid() references auth.users(id) on delete cascade,
      criado_em               timestamptz not null default now()
    )$f$, t);
end $$;
create index if not exists equipamentos_dono_idx on public.equipamentos (dono_id);
create index if not exists equipamentos_fornecedor_idx on public.equipamentos (fornecedor_id);

create table if not exists public.equipamento_participantes (
  equipamento_id text not null references public.equipamentos(id) on delete cascade,
  utilizador_id  uuid not null references auth.users(id) on delete cascade,
  adicionado_por uuid references auth.users(id) on delete set null,
  criado_em      timestamptz not null default now(),
  primary key (equipamento_id, utilizador_id)
);
create index if not exists equipamento_participantes_utilizador_idx on public.equipamento_participantes (utilizador_id);

create table if not exists public.equipamento_reparacoes (
  id             text primary key default gen_random_uuid()::text,
  equipamento_id text not null references public.equipamentos(id) on delete cascade,
  data           date not null,
  descricao      text not null,
  onde           text not null default '',
  custo          numeric(12,2) not null default 0 check (custo >= 0),
  resultado      text not null default 'pendente' check (resultado in ('pendente','reparado','substituido','reembolsado','sem_solucao')),
  notas          text not null default '',
  criado_em      timestamptz not null default now()
);
create index if not exists equipamento_reparacoes_eq_idx on public.equipamento_reparacoes (equipamento_id);

create table if not exists public.equipamento_anexos (
  id               text primary key,
  equipamento_id   text not null references public.equipamentos(id) on delete cascade,
  tipo             text not null check (tipo in ('fatura','garantia','manual')),
  nome             text not null,
  caminho          text not null unique,
  mime             text not null default 'application/octet-stream',
  tamanho_original bigint not null check (tamanho_original >= 0),
  tamanho          bigint not null check (tamanho >= 0),
  compactacao      text not null default 'nenhuma' check (compactacao in ('nenhuma','imagem','gzip')),
  criado_em        timestamptz not null default now()
);
create index if not exists equipamento_anexos_eq_idx on public.equipamento_anexos (equipamento_id);

-- O dono de um equipamento ou categoria nunca muda.
do $$
declare t text;
begin
  foreach t in array array['equipamentos','categorias_equipamento'] loop
    execute format('drop trigger if exists bt_manter_dono on public.%I', t);
    execute format('create trigger bt_manter_dono before update on public.%I for each row execute function public.bt_manter_dono()', t);
  end loop;
end $$;


-- 2) Funções de apoio às regras -------------------------------------------
create or replace function public.bt_ve_equipamento(p_equipamento text) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.equipamentos q
    where q.id = p_equipamento
      and (q.dono_id = auth.uid()
           or exists (select 1 from public.equipamento_participantes p
                      where p.equipamento_id = q.id and p.utilizador_id = auth.uid()))
  );
$$;

-- O catálogo (fornecedores, tipos, categorias) de um dono pode ser usado por quem
-- participa num evento ou num equipamento desse dono.
create or replace function public.bt_ve_catalogo(p_dono uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select p_dono = auth.uid()
    or exists (select 1 from public.eventos e
               join public.evento_participantes p on p.evento_id = e.id
               where e.dono_id = p_dono and p.utilizador_id = auth.uid())
    or exists (select 1 from public.equipamentos q
               join public.equipamento_participantes p on p.equipamento_id = q.id
               where q.dono_id = p_dono and p.utilizador_id = auth.uid());
$$;

-- Perfis visíveis: quem partilha um evento OU um equipamento comigo.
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
        and (q.dono_id = p_outro   or exists (select 1 from public.equipamento_participantes b where b.equipamento_id = q.id and b.utilizador_id = p_outro)));
$$;


-- 3) Regras de acesso -----------------------------------------------------
do $$
declare r record;
begin
  for r in select schemaname, tablename, policyname from pg_policies
           where schemaname = 'public'
             and tablename in ('categorias_equipamento','equipamentos','equipamento_participantes','equipamento_reparacoes','equipamento_anexos')
  loop
    execute format('drop policy %I on %I.%I', r.policyname, r.schemaname, r.tablename);
  end loop;
end $$;

alter table public.categorias_equipamento    enable row level security;
alter table public.equipamentos              enable row level security;
alter table public.equipamento_participantes enable row level security;
alter table public.equipamento_reparacoes    enable row level security;
alter table public.equipamento_anexos        enable row level security;

grant select, insert, update, delete on public.categorias_equipamento, public.equipamentos,
  public.equipamento_reparacoes, public.equipamento_anexos to authenticated;
grant select on public.equipamento_participantes to authenticated;

create policy categorias_ver      on public.categorias_equipamento for select to authenticated using (public.bt_ve_catalogo(dono_id));
create policy categorias_criar    on public.categorias_equipamento for insert to authenticated with check (public.bt_ve_catalogo(dono_id));
create policy categorias_alterar  on public.categorias_equipamento for update to authenticated using (public.bt_ve_catalogo(dono_id)) with check (public.bt_ve_catalogo(dono_id));
create policy categorias_eliminar on public.categorias_equipamento for delete to authenticated using (dono_id = auth.uid());

create policy equipamentos_ver      on public.equipamentos for select to authenticated using (dono_id = auth.uid() or public.bt_ve_equipamento(id));
create policy equipamentos_criar    on public.equipamentos for insert to authenticated with check (dono_id = auth.uid());
create policy equipamentos_alterar  on public.equipamentos for update to authenticated using (dono_id = auth.uid() or public.bt_ve_equipamento(id)) with check (dono_id = auth.uid() or public.bt_ve_equipamento(id));
create policy equipamentos_eliminar on public.equipamentos for delete to authenticated using (dono_id = auth.uid());

create policy eq_participantes_ver on public.equipamento_participantes for select to authenticated using (public.bt_ve_equipamento(equipamento_id));

create policy reparacoes_ver      on public.equipamento_reparacoes for select to authenticated using (public.bt_ve_equipamento(equipamento_id));
create policy reparacoes_criar    on public.equipamento_reparacoes for insert to authenticated with check (public.bt_ve_equipamento(equipamento_id));
create policy reparacoes_alterar  on public.equipamento_reparacoes for update to authenticated using (public.bt_ve_equipamento(equipamento_id)) with check (public.bt_ve_equipamento(equipamento_id));
create policy reparacoes_eliminar on public.equipamento_reparacoes for delete to authenticated using (public.bt_ve_equipamento(equipamento_id));

create policy eq_anexos_ver      on public.equipamento_anexos for select to authenticated using (public.bt_ve_equipamento(equipamento_id));
create policy eq_anexos_criar    on public.equipamento_anexos for insert to authenticated with check (public.bt_ve_equipamento(equipamento_id));
create policy eq_anexos_alterar  on public.equipamento_anexos for update to authenticated using (public.bt_ve_equipamento(equipamento_id)) with check (public.bt_ve_equipamento(equipamento_id));
create policy eq_anexos_eliminar on public.equipamento_anexos for delete to authenticated using (public.bt_ve_equipamento(equipamento_id));

-- Ficheiros dos equipamentos: espaço "anexos", pasta eq/<equipamento_id>/<ficheiro>
do $$
begin
  if exists (select 1 from pg_namespace where nspname = 'storage')
     and exists (select 1 from pg_class c join pg_namespace n on n.oid = c.relnamespace where n.nspname = 'storage' and c.relname = 'objects') then
    execute 'drop policy if exists eq_ficheiros_ver on storage.objects';
    execute 'drop policy if exists eq_ficheiros_inserir on storage.objects';
    execute 'drop policy if exists eq_ficheiros_eliminar on storage.objects';
    execute $p$create policy eq_ficheiros_ver on storage.objects for select to authenticated
      using (bucket_id = 'anexos' and (storage.foldername(name))[1] = 'eq' and public.bt_ve_equipamento((storage.foldername(name))[2]))$p$;
    execute $p$create policy eq_ficheiros_inserir on storage.objects for insert to authenticated
      with check (bucket_id = 'anexos' and (storage.foldername(name))[1] = 'eq' and public.bt_ve_equipamento((storage.foldername(name))[2]))$p$;
    execute $p$create policy eq_ficheiros_eliminar on storage.objects for delete to authenticated
      using (bucket_id = 'anexos' and (storage.foldername(name))[1] = 'eq' and public.bt_ve_equipamento((storage.foldername(name))[2]))$p$;
  end if;
end $$;


-- 4) Funções chamadas pela aplicação ---------------------------------------
create or replace function public.partilhar_equipamento(p_equipamento text, p_email text) returns json
language plpgsql security definer set search_path = public as $$
declare v_user uuid; v_dono uuid;
begin
  if not public.bt_ve_equipamento(p_equipamento) then
    raise exception 'Não tem acesso a este equipamento.';
  end if;
  select dono_id into v_dono from public.equipamentos where id = p_equipamento;
  select id into v_user from auth.users where lower(email) = lower(trim(p_email));
  if v_user is null then
    raise exception 'Não há nenhuma conta com este email. A pessoa tem de se registar primeiro.';
  end if;
  if v_user = v_dono then
    raise exception 'Esta pessoa já é a dona do equipamento.';
  end if;
  insert into public.equipamento_participantes (equipamento_id, utilizador_id, adicionado_por)
  values (p_equipamento, v_user, auth.uid())
  on conflict do nothing;
  return (select json_build_object('id', p.id, 'nome', p.nome, 'email', p.email) from public.perfis p where p.id = v_user);
end $$;

create or replace function public.remover_participante_equipamento(p_equipamento text, p_utilizador uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from public.equipamentos where id = p_equipamento and dono_id = auth.uid()) then
    raise exception 'Só o dono do equipamento pode remover participantes.';
  end if;
  delete from public.equipamento_participantes where equipamento_id = p_equipamento and utilizador_id = p_utilizador;
end $$;

create or replace function public.sair_equipamento(p_equipamento text) returns void
language plpgsql security definer set search_path = public as $$
begin
  delete from public.equipamento_participantes where equipamento_id = p_equipamento and utilizador_id = auth.uid();
end $$;

-- Eliminar conta passa a apagar também os equipamentos (os ficheiros são apagados antes, pela aplicação).
create or replace function public.eliminar_conta() returns void
language plpgsql security definer set search_path = public as $$
declare v_me uuid := auth.uid();
begin
  if v_me is null then raise exception 'Sessão inválida.'; end if;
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

revoke all on function public.partilhar_equipamento(text, text), public.remover_participante_equipamento(text, uuid),
                       public.sair_equipamento(text), public.eliminar_conta() from public, anon;
grant execute on function public.partilhar_equipamento(text, text), public.remover_participante_equipamento(text, uuid),
                          public.sair_equipamento(text), public.eliminar_conta() to authenticated;


-- 5) Categorias base: para as contas que já existem e para as novas ---------
create or replace function public.bt_categorias_base(p_dono uuid) returns void
language sql security definer set search_path = public as $$
  insert into public.categorias_equipamento (nome, dono_id)
  select n, p_dono
  from unnest(array['Eletrodomésticos','Informática','Telemóveis e tablets','Imagem e som',
                    'Ferramentas','Mobiliário','Veículos e mobilidade','Outros']) as n
  on conflict (dono_id, nome) do nothing;
$$;
select public.bt_categorias_base(u.id) from auth.users u
where not exists (select 1 from public.categorias_equipamento c where c.dono_id = u.id);

create or replace function public.bt_nova_conta() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into public.perfis (id, nome, email)
  values (new.id, coalesce(nullif(new.raw_user_meta_data->>'nome',''), split_part(new.email,'@',1)), coalesce(new.email,''))
  on conflict (id) do nothing;
  insert into public.tipos_custo (id, nome, ativo, dono_id)
  select gen_random_uuid(), n, true, new.id
  from unnest(array['Espaço e aluguer','Alimentação e catering','Comunicação e publicidade','Equipamentos',
                    'Logística e transporte','Alojamento','Serviços externos','Outros']) as n;
  perform public.bt_categorias_base(new.id);
  return new;
end $$;


-- 6) Tempo real -------------------------------------------------------------
do $$
declare t text;
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    foreach t in array array['categorias_equipamento','equipamentos','equipamento_participantes','equipamento_reparacoes','equipamento_anexos'] loop
      if not exists (select 1 from pg_publication_tables
                     where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = t) then
        execute format('alter publication supabase_realtime add table public.%I', t);
      end if;
    end loop;
  end if;
end $$;

notify pgrst, 'reload schema';
