-- =====================================================================
-- Budget Tracker: contas de utilizador e partilha de eventos
--
-- Correr UMA vez no Supabase: SQL Editor > New query > colar tudo > Run.
-- Pode ser corrido de novo sem problema (não duplica nada).
--
-- ANTES DE CORRER:
--   1. Faça uma cópia de segurança: na app, #dados > Exportar para ficheiro.
--   2. Preencha os dois emails logo abaixo (passo 0).
--
-- O que faz:
--   * cria a tabela "perfis" (nome de cada utilizador) e a tabela
--     "evento_participantes" (quem tem acesso a cada evento);
--   * cada evento, fornecedor e tipo de custo passa a ter um dono (dono_id);
--   * os dados que já existem ficam do DONO indicado abaixo, e todos os
--     eventos atuais ficam partilhados com a pessoa indicada em PARTILHA;
--   * troca as regras de acesso: cada pessoa só vê os seus eventos e os que
--     foram partilhados consigo;
--   * cria as funções usadas pela app para partilhar, sair e eliminar conta.
-- =====================================================================

-- 0) >>> PREENCHER: email do dono dos dados atuais e email com quem os partilhar <<<
select set_config('bt.dono',     'COLOQUE_AQUI_O_SEU_EMAIL',          false),
       set_config('bt.partilha', 'COLOQUE_AQUI_O_EMAIL_DA_SUA_ESPOSA', false);
-- (para não partilhar com ninguém, deixe o segundo email como está)


-- 1) Perfis ------------------------------------------------------------
create table if not exists public.perfis (
  id        uuid primary key references auth.users(id) on delete cascade,
  nome      text not null default '',
  email     text not null default '',
  criado_em timestamptz not null default now()
);
insert into public.perfis (id, nome, email)
select u.id,
       coalesce(nullif(u.raw_user_meta_data->>'nome',''), split_part(u.email,'@',1)),
       coalesce(u.email,'')
from auth.users u
on conflict (id) do nothing;


-- 2) Dono em eventos, fornecedores e tipos de custo -------------------
do $$
declare
  v_dono uuid;
  t text;
begin
  select id into v_dono from auth.users where lower(email) = lower(current_setting('bt.dono'));
  if v_dono is null then
    raise exception 'Não encontrei nenhuma conta com o email "%". Preencha o passo 0 com o email com que entra na aplicação.', current_setting('bt.dono');
  end if;

  foreach t in array array['eventos','fornecedores','tipos_custo'] loop
    execute format('alter table public.%I add column if not exists dono_id uuid references auth.users(id) on delete cascade', t);
    execute format('update public.%I set dono_id = %L where dono_id is null', t, v_dono);
    execute format('alter table public.%I alter column dono_id set default auth.uid()', t);
    execute format('alter table public.%I alter column dono_id set not null', t);
    execute format('create index if not exists %I on public.%I (dono_id)', t || '_dono_idx', t);
  end loop;
end $$;

-- Nomes e NIF passam a ser únicos por dono (cada pessoa tem o seu catálogo):
-- os índices únicos que existiam em fornecedores e tipos_custo ganham o dono_id.
do $$
declare r record; def text;
begin
  for r in
    select c.relname as tabela, i.indexrelid::regclass as idx, con.conname,
           pg_get_indexdef(i.indexrelid) as def
    from pg_index i
    join pg_class c on c.oid = i.indrelid
    join pg_namespace n on n.oid = c.relnamespace
    left join pg_constraint con on con.conindid = i.indexrelid
    where n.nspname = 'public' and c.relname in ('fornecedores','tipos_custo')
      and i.indisunique and not i.indisprimary
      and pg_get_indexdef(i.indexrelid) not like '%dono_id%'
  loop
    def := regexp_replace(r.def, 'USING (\w+) \(', 'USING \1 (dono_id, ');
    def := regexp_replace(def, 'INDEX (\S+) ON', 'INDEX \1_dono ON');
    if r.conname is not null then
      execute format('alter table public.%I drop constraint %I', r.tabela, r.conname);
    else
      execute format('drop index %s', r.idx);
    end if;
    execute def;
  end loop;
end $$;

-- O dono de um registo nunca muda depois de criado.
create or replace function public.bt_manter_dono() returns trigger
language plpgsql as $$
begin
  new.dono_id := old.dono_id;
  return new;
end $$;
do $$
declare t text;
begin
  foreach t in array array['eventos','fornecedores','tipos_custo'] loop
    execute format('drop trigger if exists bt_manter_dono on public.%I', t);
    execute format('create trigger bt_manter_dono before update on public.%I for each row execute function public.bt_manter_dono()', t);
  end loop;
end $$;


-- 3) Participantes de cada evento --------------------------------------
do $$
declare t text;
begin
  select format_type(a.atttypid, a.atttypmod) into t
  from pg_attribute a
  where a.attrelid = 'public.eventos'::regclass and a.attname = 'id';

  execute format($f$
    create table if not exists public.evento_participantes (
      evento_id      %1$s not null references public.eventos(id) on delete cascade,
      utilizador_id  uuid not null references auth.users(id) on delete cascade,
      adicionado_por uuid references auth.users(id) on delete set null,
      criado_em      timestamptz not null default now(),
      primary key (evento_id, utilizador_id)
    )$f$, t);
end $$;
create index if not exists evento_participantes_utilizador_idx on public.evento_participantes (utilizador_id);

-- Todos os eventos atuais ficam partilhados com a pessoa indicada no passo 0.
insert into public.evento_participantes (evento_id, utilizador_id, adicionado_por)
select e.id, u.id, e.dono_id
from public.eventos e
join auth.users u on lower(u.email) = lower(current_setting('bt.partilha'))
where u.id <> e.dono_id
on conflict do nothing;


-- 4) Funções de apoio às regras de acesso -----------------------------
-- (security definer: consultam as tabelas sem passar pelas próprias regras, para não entrar em ciclo)

-- O utilizador atual pode ver este evento? (é dono ou participante)
create or replace function public.bt_ve_evento(p_evento text) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.eventos e
    where e.id::text = p_evento
      and (e.dono_id = auth.uid()
           or exists (select 1 from public.evento_participantes p
                      where p.evento_id = e.id and p.utilizador_id = auth.uid()))
  );
$$;

-- O utilizador atual pode usar o catálogo (fornecedores, tipos) deste dono?
-- Sim se for o próprio, ou se participar num evento desse dono.
create or replace function public.bt_ve_catalogo(p_dono uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select p_dono = auth.uid() or exists (
    select 1 from public.eventos e
    join public.evento_participantes p on p.evento_id = e.id
    where e.dono_id = p_dono and p.utilizador_id = auth.uid()
  );
$$;

-- O utilizador atual partilha algum evento com esta pessoa?
create or replace function public.bt_partilha_com(p_outro uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select p_outro = auth.uid() or exists (
    select 1 from public.eventos e
    where (e.dono_id = auth.uid() or exists (select 1 from public.evento_participantes a where a.evento_id = e.id and a.utilizador_id = auth.uid()))
      and (e.dono_id = p_outro   or exists (select 1 from public.evento_participantes b where b.evento_id = e.id and b.utilizador_id = p_outro))
  );
$$;


-- 5) Regras de acesso (RLS) --------------------------------------------
-- Remove as regras antigas ("qualquer utilizador autenticado vê tudo").
do $$
declare r record;
begin
  for r in select schemaname, tablename, policyname from pg_policies
           where schemaname = 'public'
             and tablename in ('eventos','custos','fornecedores','tipos_custo','perfis','evento_participantes')
  loop
    execute format('drop policy %I on %I.%I', r.policyname, r.schemaname, r.tablename);
  end loop;
end $$;

alter table public.eventos              enable row level security;
alter table public.custos               enable row level security;
alter table public.fornecedores         enable row level security;
alter table public.tipos_custo          enable row level security;
alter table public.perfis               enable row level security;
alter table public.evento_participantes enable row level security;

grant select, insert, update, delete on public.eventos, public.custos, public.fornecedores, public.tipos_custo to authenticated;
grant select, update on public.perfis to authenticated;
grant select on public.evento_participantes to authenticated;

-- eventos: vê e edita quem é dono ou participante; só o dono elimina
create policy eventos_ver      on public.eventos for select to authenticated using (dono_id = auth.uid() or public.bt_ve_evento(id::text));
create policy eventos_criar    on public.eventos for insert to authenticated with check (dono_id = auth.uid());
create policy eventos_alterar  on public.eventos for update to authenticated using (dono_id = auth.uid() or public.bt_ve_evento(id::text)) with check (dono_id = auth.uid() or public.bt_ve_evento(id::text));
create policy eventos_eliminar on public.eventos for delete to authenticated using (dono_id = auth.uid());

-- custos: seguem o evento
create policy custos_ver      on public.custos for select to authenticated using (public.bt_ve_evento(evento_id::text));
create policy custos_criar    on public.custos for insert to authenticated with check (public.bt_ve_evento(evento_id::text));
create policy custos_alterar  on public.custos for update to authenticated using (public.bt_ve_evento(evento_id::text)) with check (public.bt_ve_evento(evento_id::text));
create policy custos_eliminar on public.custos for delete to authenticated using (public.bt_ve_evento(evento_id::text));

-- fornecedores e tipos de custo: catálogo do dono, usado também por quem participa nos seus eventos
create policy fornecedores_ver      on public.fornecedores for select to authenticated using (public.bt_ve_catalogo(dono_id));
create policy fornecedores_criar    on public.fornecedores for insert to authenticated with check (public.bt_ve_catalogo(dono_id));
create policy fornecedores_alterar  on public.fornecedores for update to authenticated using (public.bt_ve_catalogo(dono_id)) with check (public.bt_ve_catalogo(dono_id));
create policy fornecedores_eliminar on public.fornecedores for delete to authenticated using (dono_id = auth.uid());

create policy tipos_ver      on public.tipos_custo for select to authenticated using (public.bt_ve_catalogo(dono_id));
create policy tipos_criar    on public.tipos_custo for insert to authenticated with check (public.bt_ve_catalogo(dono_id));
create policy tipos_alterar  on public.tipos_custo for update to authenticated using (public.bt_ve_catalogo(dono_id)) with check (public.bt_ve_catalogo(dono_id));
create policy tipos_eliminar on public.tipos_custo for delete to authenticated using (dono_id = auth.uid());

-- perfis: cada um altera o seu; vê o nome de quem partilha eventos consigo
create policy perfis_ver     on public.perfis for select to authenticated using (public.bt_partilha_com(id));
create policy perfis_alterar on public.perfis for update to authenticated using (id = auth.uid()) with check (id = auth.uid());

-- participantes: visíveis a quem vê o evento; alterações só pelas funções abaixo
create policy participantes_ver on public.evento_participantes for select to authenticated using (public.bt_ve_evento(evento_id::text));


-- 6) Funções chamadas pela aplicação ------------------------------------

-- Partilhar um evento com a conta que tem este email.
create or replace function public.partilhar_evento(p_evento text, p_email text) returns json
language plpgsql security definer set search_path = public as $$
declare v_user uuid; v_ev record;
begin
  if not public.bt_ve_evento(p_evento) then
    raise exception 'Não tem acesso a este evento.';
  end if;
  select id, dono_id into v_ev from public.eventos where id::text = p_evento;
  select id into v_user from auth.users where lower(email) = lower(trim(p_email));
  if v_user is null then
    raise exception 'Não há nenhuma conta com este email. A pessoa tem de se registar primeiro.';
  end if;
  if v_user = v_ev.dono_id then
    raise exception 'Esta pessoa já é a dona do evento.';
  end if;
  insert into public.evento_participantes (evento_id, utilizador_id, adicionado_por)
  values (v_ev.id, v_user, auth.uid())
  on conflict do nothing;
  return (select json_build_object('id', p.id, 'nome', p.nome, 'email', p.email) from public.perfis p where p.id = v_user);
end $$;

-- O dono retira uma pessoa do evento.
create or replace function public.remover_participante(p_evento text, p_utilizador uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from public.eventos where id::text = p_evento and dono_id = auth.uid()) then
    raise exception 'Só o dono do evento pode remover participantes.';
  end if;
  delete from public.evento_participantes where evento_id::text = p_evento and utilizador_id = p_utilizador;
end $$;

-- Um participante sai do evento.
create or replace function public.sair_evento(p_evento text) returns void
language plpgsql security definer set search_path = public as $$
begin
  delete from public.evento_participantes where evento_id::text = p_evento and utilizador_id = auth.uid();
end $$;

-- Apaga a conta do utilizador atual e os seus dados.
-- (os ficheiros dos anexos são apagados antes, pela aplicação)
create or replace function public.eliminar_conta() returns void
language plpgsql security definer set search_path = public as $$
declare v_me uuid := auth.uid();
begin
  if v_me is null then raise exception 'Sessão inválida.'; end if;
  delete from public.custos where evento_id in (select id from public.eventos where dono_id = v_me);
  delete from public.eventos where dono_id = v_me;
  delete from public.evento_participantes where utilizador_id = v_me;
  -- custos de eventos de outras pessoas que usem o catálogo deste utilizador ficam sem fornecedor
  update public.custos set fornecedor_id = null where fornecedor_id in (select id from public.fornecedores where dono_id = v_me);
  delete from public.fornecedores where dono_id = v_me;
  delete from public.tipos_custo  where dono_id = v_me
    and id not in (select tipo_id from public.custos where tipo_id is not null);
  delete from auth.users where id = v_me;
end $$;

revoke all on function public.partilhar_evento(text, text), public.remover_participante(text, uuid),
                       public.sair_evento(text), public.eliminar_conta() from public, anon;
grant execute on function public.partilhar_evento(text, text), public.remover_participante(text, uuid),
                          public.sair_evento(text), public.eliminar_conta() to authenticated;


-- 7) Novas contas: perfil e tipos de custo base --------------------------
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
  return new;
end $$;
drop trigger if exists bt_nova_conta on auth.users;
create trigger bt_nova_conta after insert on auth.users for each row execute function public.bt_nova_conta();


-- 8) Tempo real para as tabelas novas ----------------------------------
do $$
declare t text;
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    foreach t in array array['evento_participantes','perfis'] loop
      if not exists (select 1 from pg_publication_tables
                     where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = t) then
        execute format('alter publication supabase_realtime add table public.%I', t);
      end if;
    end loop;
  end if;
end $$;

notify pgrst, 'reload schema';

-- Fim. Depois de correr:
--   * Authentication > Sign In / Providers > Email: ative "Allow new users to sign up".
--   * Authentication > URL Configuration: Site URL = https://jaypeter87.github.io/Budget_tracker/
--     e acrescente o mesmo endereço em Redirect URLs (para os emails de confirmação e recuperação).
