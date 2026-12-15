-- =====================================================================
-- Budget Tracker — notificações, fase 1 (dentro da app)
--
-- Correr no SQL Editor do Supabase DEPOIS de contas.sql, equipamentos.sql
-- e orcamento.sql. Pode ser corrido mais do que uma vez.
--
-- Para a verificação diária às 8h00 (garantias, eventos próximos,
-- ordenados por registar, mês por fechar), ative antes a extensão pg_cron:
-- Database > Extensions > pg_cron. Sem ela, a app faz a mesma verificação
-- quando é aberta (uma vez por dia em cada navegador).
-- =====================================================================


-- 1) Tabelas ---------------------------------------------------------------
create table if not exists public.notificacoes (
  id            text primary key default gen_random_uuid()::text,
  utilizador_id uuid not null references auth.users(id) on delete cascade,
  tipo          text not null,
  modulo        text not null check (modulo in ('partilha','eventos','equipamentos','orcamento')),
  titulo        text not null,
  detalhe       text not null default '',
  ligacao       text not null default '',
  tom           text not null default 'normal' check (tom in ('normal','aviso')),
  chave         text not null,
  contagem      integer not null default 1,
  autor_id      uuid references auth.users(id) on delete set null,
  lida_em       timestamptz,
  resolvida_em  timestamptz,
  criada_em     timestamptz not null default now(),
  unique (utilizador_id, chave)
);
create index if not exists notificacoes_utilizador_idx on public.notificacoes (utilizador_id, criada_em desc);

create table if not exists public.notificacao_preferencias (
  utilizador_id         uuid primary key default auth.uid() references auth.users(id) on delete cascade,
  tipos_desligados      text[] not null default '{}',
  silencio_ativo        boolean not null default false,
  silencio_inicio       time not null default '22:00',
  silencio_fim          time not null default '08:00',
  dia_lembrete_ordenado integer not null default 1 check (dia_lembrete_ordenado between 1 and 28),
  atualizado_em         timestamptz not null default now()
);


-- 2) Regras de acesso --------------------------------------------------------
-- Cada pessoa só vê as suas notificações. Pode marcá-las como lidas e apagá-las;
-- quem as cria são as funções da base de dados, nunca a app.
alter table public.notificacoes enable row level security;
alter table public.notificacao_preferencias enable row level security;

drop policy if exists notificacoes_ver on public.notificacoes;
drop policy if exists notificacoes_ler on public.notificacoes;
drop policy if exists notificacoes_apagar on public.notificacoes;
create policy notificacoes_ver    on public.notificacoes for select to authenticated using (utilizador_id = auth.uid());
create policy notificacoes_ler    on public.notificacoes for update to authenticated using (utilizador_id = auth.uid()) with check (utilizador_id = auth.uid());
create policy notificacoes_apagar on public.notificacoes for delete to authenticated using (utilizador_id = auth.uid());
revoke insert, update on public.notificacoes from anon, authenticated;
grant select, delete on public.notificacoes to authenticated;
grant update (lida_em) on public.notificacoes to authenticated;

drop policy if exists notif_pref_ver on public.notificacao_preferencias;
drop policy if exists notif_pref_criar on public.notificacao_preferencias;
drop policy if exists notif_pref_alterar on public.notificacao_preferencias;
create policy notif_pref_ver     on public.notificacao_preferencias for select to authenticated using (utilizador_id = auth.uid());
create policy notif_pref_criar   on public.notificacao_preferencias for insert to authenticated with check (utilizador_id = auth.uid());
create policy notif_pref_alterar on public.notificacao_preferencias for update to authenticated using (utilizador_id = auth.uid()) with check (utilizador_id = auth.uid());
grant select, insert, update on public.notificacao_preferencias to authenticated;


-- 3) Funções de apoio ---------------------------------------------------------
create or replace function public.bt_nome(p uuid) returns text
language sql stable security definer set search_path = public as $$
  select coalesce((select coalesce(nullif(nome,''), nullif(split_part(email,'@',1),'')) from public.perfis where id = p), 'Alguém')
$$;

create or replace function public.bt_eur(v numeric) returns text
language sql immutable as $$
  select replace(replace(to_char(coalesce(v,0), 'FM999G999G990D00'), ',', ' '), '.', ',') || ' €'
$$;

create or replace function public.bt_mes_nome(p_mes text) returns text
language sql immutable as $$
  select (array['janeiro','fevereiro','março','abril','maio','junho','julho','agosto','setembro','outubro','novembro','dezembro'])[split_part(p_mes,'-',2)::int]
$$;

create or replace function public.bt_hoje() returns date
language sql stable as $$ select (now() at time zone 'Europe/Lisbon')::date $$;

-- Quem tem acesso a cada item (dono e participantes).
create or replace function public.bt_membros_evento(p text) returns setof uuid
language sql stable security definer set search_path = public as $$
  select dono_id from public.eventos where id::text = p
  union select utilizador_id from public.evento_participantes where evento_id::text = p
$$;
create or replace function public.bt_membros_equipamento(p text) returns setof uuid
language sql stable security definer set search_path = public as $$
  select dono_id from public.equipamentos where id = p
  union select utilizador_id from public.equipamento_participantes where equipamento_id = p
$$;
create or replace function public.bt_membros_orcamento(p text) returns setof uuid
language sql stable security definer set search_path = public as $$
  select dono_id from public.orcamentos where id = p
  union select utilizador_id from public.orcamento_membros where orcamento_id = p
$$;

-- Cria (ou reabre) uma notificação.
--  * Ninguém é notificado do que ele próprio fez (p_autor).
--  * Respeita os tipos que a pessoa desligou.
--  * A chave evita duplicados: com a mesma chave, só volta a aparecer se estava
--    resolvida, se é para agrupar (p_titulo_n com %n%), ou se passaram p_repetir_dias.
create or replace function public.bt_notificar(
  p_dest uuid, p_tipo text, p_modulo text, p_titulo text, p_detalhe text, p_ligacao text,
  p_chave text, p_autor uuid default null, p_tom text default 'normal',
  p_titulo_n text default null, p_repetir_dias integer default null)
returns void language plpgsql security definer set search_path = public as $$
declare v_agrupar boolean := p_titulo_n is not null;
begin
  if p_dest is null or (p_autor is not null and p_dest = p_autor) then return; end if;
  if exists (select 1 from public.notificacao_preferencias
             where utilizador_id = p_dest and p_tipo = any(tipos_desligados)) then return; end if;
  insert into public.notificacoes as n (utilizador_id, tipo, modulo, titulo, detalhe, ligacao, tom, chave, autor_id)
  values (p_dest, p_tipo, p_modulo, p_titulo, coalesce(p_detalhe,''), coalesce(p_ligacao,''), p_tom, p_chave, p_autor)
  on conflict (utilizador_id, chave) do update set
    contagem     = case when v_agrupar and n.resolvida_em is null then n.contagem + 1 else 1 end,
    titulo       = excluded.titulo,
    detalhe      = excluded.detalhe,
    tom          = excluded.tom,
    lida_em      = null,
    resolvida_em = null,
    criada_em    = now()
  where v_agrupar or n.resolvida_em is not null
     or (p_repetir_dias is not null and n.criada_em < now() - make_interval(days => p_repetir_dias));
  if v_agrupar then
    update public.notificacoes
       set titulo = case when contagem > 1 then replace(p_titulo_n, '%n%', contagem::text) else p_titulo end
     where utilizador_id = p_dest and chave = p_chave;
  end if;
end $$;

-- Um aviso que deixou de fazer sentido fica resolvido (sai do contador).
create or replace function public.bt_resolver(p_chave_like text, p_dest uuid default null) returns void
language sql security definer set search_path = public as $$
  update public.notificacoes set resolvida_em = now()
   where chave like p_chave_like and resolvida_em is null
     and (p_dest is null or utilizador_id = p_dest)
$$;


-- 4) Partilhas ------------------------------------------------------------------
create or replace function public.bt_notif_partilha() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  v_tab text := tg_table_name;
  v_item text; v_user uuid; v_nome text; v_dono uuid; v_noun text; v_lig text; v_k text;
begin
  if tg_op = 'INSERT' then v_user := new.utilizador_id; else v_user := old.utilizador_id; end if;
  if v_tab = 'evento_participantes' then
    v_item := (case when tg_op = 'INSERT' then new.evento_id else old.evento_id end)::text;
    select nome, dono_id into v_nome, v_dono from public.eventos where id::text = v_item;
    v_noun := 'o evento'; v_lig := 'evento:' || v_item; v_k := 'ev';
  elsif v_tab = 'equipamento_participantes' then
    v_item := case when tg_op = 'INSERT' then new.equipamento_id else old.equipamento_id end;
    select nome, dono_id into v_nome, v_dono from public.equipamentos where id = v_item;
    v_noun := 'o equipamento'; v_lig := 'equipamento:' || v_item; v_k := 'eq';
  else
    v_item := case when tg_op = 'INSERT' then new.orcamento_id else old.orcamento_id end;
    select nome, dono_id into v_nome, v_dono from public.orcamentos where id = v_item;
    v_noun := 'o orçamento'; v_lig := 'orcamento:' || v_item; v_k := 'orc';
  end if;
  if v_nome is null or v_user = v_dono then return null; end if;   -- item apagado, ou o próprio dono

  if tg_op = 'INSERT' then
    perform public.bt_notificar(v_user, 'partilha_nova', 'partilha',
      public.bt_nome(auth.uid()) || ' partilhou ' || v_noun || ' «' || v_nome || '» consigo', '',
      v_lig, 'partilha:' || v_k || ':' || v_item, auth.uid());
  else
    perform public.bt_resolver('partilha:' || v_k || ':' || v_item, v_user);
    perform public.bt_notificar(v_dono, 'partilha_saida', 'partilha',
      case when auth.uid() = v_user then public.bt_nome(v_user) || ' saiu d' || v_noun || ' «' || v_nome || '»'
           else public.bt_nome(v_user) || ' deixou de ter acesso a' || v_noun || ' «' || v_nome || '»' end,
      '', v_lig, 'saida:' || v_k || ':' || v_item || ':' || v_user || ':' || extract(epoch from clock_timestamp())::bigint, auth.uid());
  end if;
  return null;
end $$;

do $$
declare t text;
begin
  foreach t in array array['evento_participantes','equipamento_participantes','orcamento_membros'] loop
    execute format('drop trigger if exists bt_notif_partilha on public.%I', t);
    execute format('create trigger bt_notif_partilha after insert or delete on public.%I for each row execute function public.bt_notif_partilha()', t);
  end loop;
end $$;


-- 5) Eventos ----------------------------------------------------------------------
-- Estado do orçamento do evento e dos pagamentos, depois de cada mudança nos custos.
create or replace function public.bt_verificar_evento(p_evento text, p_autor uuid) returns void
language plpgsql security definer set search_path = public as $$
declare v_nome text; v_orc numeric; v_total numeric; v_por_pagar numeric; m uuid;
begin
  select nome, orcamento_previsto into v_nome, v_orc from public.eventos where id::text = p_evento;
  if v_nome is null then return; end if;
  select coalesce(sum(valor),0),
         coalesce(sum(case when pagamento = 'pago' then 0
                           when pagamento = 'parcial' then greatest(valor - coalesce(valor_pago,0), 0)
                           else valor end),0)
    into v_total, v_por_pagar
    from public.custos where evento_id::text = p_evento;

  if coalesce(v_orc,0) > 0 and v_total > v_orc then
    for m in select public.bt_membros_evento(p_evento) loop
      perform public.bt_notificar(m, 'evento_orcamento', 'eventos',
        'O orçamento do evento «' || v_nome || '» foi ultrapassado',
        'Custos ' || public.bt_eur(v_total) || ' para ' || public.bt_eur(v_orc) || ' de orçamento',
        'evento:' || p_evento, 'orc_ult:' || p_evento, p_autor, 'aviso');
    end loop;
  else
    perform public.bt_resolver('orc_ult:' || p_evento);
  end if;
  if v_por_pagar <= 0 then perform public.bt_resolver('evento7:' || p_evento); end if;
end $$;

create or replace function public.bt_notif_custos() returns trigger
language plpgsql security definer set search_path = public as $$
declare v_ev text; v_nome text; v_total numeric; m uuid;
begin
  v_ev := (case when tg_op = 'DELETE' then old.evento_id else new.evento_id end)::text;
  select nome into v_nome from public.eventos where id::text = v_ev;
  if v_nome is null then return null; end if;
  if tg_op = 'INSERT' and auth.uid() is not null then
    select coalesce(sum(valor),0) into v_total from public.custos where evento_id::text = v_ev;
    for m in select public.bt_membros_evento(v_ev) loop
      perform public.bt_notificar(m, 'evento_custos', 'eventos',
        public.bt_nome(auth.uid()) || ' acrescentou um custo ao «' || v_nome || '»',
        'Total do evento: ' || public.bt_eur(v_total),
        'evento:' || v_ev,
        'custos:' || v_ev || ':' || auth.uid() || ':' || to_char(date_trunc('hour', now()), 'YYYYMMDDHH24'),
        auth.uid(), 'normal',
        public.bt_nome(auth.uid()) || ' acrescentou %n% custos ao «' || v_nome || '»');
    end loop;
  end if;
  perform public.bt_verificar_evento(v_ev, auth.uid());
  return null;
end $$;
drop trigger if exists bt_notif_custos on public.custos;
create trigger bt_notif_custos after insert or update or delete on public.custos
  for each row execute function public.bt_notif_custos();

create or replace function public.bt_notif_evento() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.orcamento_previsto is distinct from old.orcamento_previsto then
    perform public.bt_verificar_evento(new.id::text, auth.uid());
  end if;
  if new.estado is distinct from old.estado and new.estado <> 'ativo' then
    perform public.bt_resolver('evento7:' || new.id::text);
  end if;
  return null;
end $$;
drop trigger if exists bt_notif_evento on public.eventos;
create trigger bt_notif_evento after update on public.eventos
  for each row execute function public.bt_notif_evento();


-- 6) Equipamentos -------------------------------------------------------------------
create or replace function public.bt_garantia_fim(q public.equipamentos) returns date
language sql immutable as $$
  select greatest((q.data_compra + make_interval(months => q.garantia_meses))::date, q.garantia_comercial_ate)
$$;

create or replace function public.bt_notif_avaria() returns trigger
language plpgsql security definer set search_path = public as $$
declare v_nome text; m uuid;
begin
  select nome into v_nome from public.equipamentos where id = new.equipamento_id;
  if v_nome is null or auth.uid() is null then return null; end if;
  for m in select public.bt_membros_equipamento(new.equipamento_id) loop
    perform public.bt_notificar(m, 'avaria', 'equipamentos',
      public.bt_nome(auth.uid()) || ' registou uma avaria em «' || v_nome || '»',
      new.descricao, 'equipamento:' || new.equipamento_id, 'avaria:' || new.id, auth.uid());
  end loop;
  return null;
end $$;
drop trigger if exists bt_notif_avaria on public.equipamento_reparacoes;
create trigger bt_notif_avaria after insert on public.equipamento_reparacoes
  for each row execute function public.bt_notif_avaria();

-- Garantia prolongada, equipamento vendido ou abatido: os avisos da garantia ficam resolvidos.
create or replace function public.bt_notif_equipamento() returns trigger
language plpgsql security definer set search_path = public as $$
declare v_left integer := public.bt_garantia_fim(new) - public.bt_hoje();
begin
  if new.estado not in ('em_uso','avariado') or v_left < 0 then
    perform public.bt_resolver('garantia:' || new.id || ':%');
  else
    update public.notificacoes set resolvida_em = now()
     where chave like 'garantia:' || new.id || ':%' and resolvida_em is null
       and split_part(chave, ':', 3)::int < v_left;
  end if;
  return null;
end $$;
drop trigger if exists bt_notif_equipamento on public.equipamentos;
create trigger bt_notif_equipamento after update on public.equipamentos
  for each row execute function public.bt_notif_equipamento();


-- 7) Orçamento ---------------------------------------------------------------------
-- Despesas fixas (equivalente mensal) acima do rendimento do mês.
create or replace function public.bt_verificar_orcamento(p_orc text, p_mes text, p_autor uuid) returns void
language plpgsql security definer set search_path = public as $$
declare v_nome text; v_rend numeric; v_desp numeric; m uuid;
begin
  select nome into v_nome from public.orcamentos where id = p_orc;
  if v_nome is null then return; end if;
  select coalesce(sum(coalesce(o.valor, mb.ordenado_habitual)),0) into v_rend
    from public.orcamento_membros mb
    left join public.orcamento_ordenados o
      on o.orcamento_id = mb.orcamento_id and o.utilizador_id = mb.utilizador_id and o.mes = p_mes
   where mb.orcamento_id = p_orc;
  select coalesce(sum(valor / periodicidade),0) into v_desp
    from public.orcamento_despesas where orcamento_id = p_orc and ativa;
  if v_rend > 0 and v_desp > v_rend then
    for m in select public.bt_membros_orcamento(p_orc) loop
      perform public.bt_notificar(m, 'orcamento_despesas_acima', 'orcamento',
        'As despesas fixas de ' || public.bt_mes_nome(p_mes) || ' estão acima do rendimento',
        'Orçamento «' || v_nome || '»: despesas ' || public.bt_eur(v_desp) || ', rendimento ' || public.bt_eur(v_rend),
        'orcamento:' || p_orc || ':mes:' || p_mes, 'desp_acima:' || p_orc || ':' || p_mes, p_autor, 'aviso');
    end loop;
  else
    perform public.bt_resolver('desp_acima:' || p_orc || ':' || p_mes);
  end if;
end $$;

create or replace function public.bt_notif_ordenado() returns trigger
language plpgsql security definer set search_path = public as $$
declare v_nome text; m uuid;
begin
  if tg_op = 'DELETE' then
    perform public.bt_verificar_orcamento(old.orcamento_id, old.mes, auth.uid());
    return null;
  end if;
  select nome into v_nome from public.orcamentos where id = new.orcamento_id;
  if v_nome is null then return null; end if;
  perform public.bt_resolver('ordenado:' || new.orcamento_id || ':' || new.mes, new.utilizador_id);
  if tg_op = 'INSERT' then
    for m in select public.bt_membros_orcamento(new.orcamento_id) loop
      if m <> new.utilizador_id then
        perform public.bt_notificar(m, 'ordenado_registado', 'orcamento',
          public.bt_nome(new.utilizador_id) || ' registou o ordenado de ' || public.bt_mes_nome(new.mes),
          'Orçamento «' || v_nome || '»: a divisão do mês foi recalculada',
          'orcamento:' || new.orcamento_id || ':mes:' || new.mes,
          'ordenado_reg:' || new.orcamento_id || ':' || new.utilizador_id || ':' || new.mes, auth.uid());
      end if;
    end loop;
  end if;
  perform public.bt_verificar_orcamento(new.orcamento_id, new.mes, auth.uid());
  return null;
end $$;
drop trigger if exists bt_notif_ordenado on public.orcamento_ordenados;
create trigger bt_notif_ordenado after insert or update or delete on public.orcamento_ordenados
  for each row execute function public.bt_notif_ordenado();

create or replace function public.bt_notif_despesa() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  perform public.bt_verificar_orcamento(case when tg_op = 'DELETE' then old.orcamento_id else new.orcamento_id end,
                                        to_char(public.bt_hoje(), 'YYYY-MM'), auth.uid());
  return null;
end $$;
drop trigger if exists bt_notif_despesa on public.orcamento_despesas;
create trigger bt_notif_despesa after insert or update or delete on public.orcamento_despesas
  for each row execute function public.bt_notif_despesa();

create or replace function public.bt_notif_membro_orc() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.ordenado_habitual is distinct from old.ordenado_habitual then
    perform public.bt_verificar_orcamento(new.orcamento_id, to_char(public.bt_hoje(), 'YYYY-MM'), auth.uid());
  end if;
  return null;
end $$;
drop trigger if exists bt_notif_membro_orc on public.orcamento_membros;
create trigger bt_notif_membro_orc after update on public.orcamento_membros
  for each row execute function public.bt_notif_membro_orc();

create or replace function public.bt_notif_orcamento() returns trigger
language plpgsql security definer set search_path = public as $$
declare m uuid; v_txt text;
begin
  if new.metodo is not distinct from old.metodo and new.poupanca_tipo is not distinct from old.poupanca_tipo
     and new.poupanca_valor is not distinct from old.poupanca_valor then return null; end if;
  v_txt := 'Divisão: ' || case new.metodo when 'proporcional' then 'proporcional ao ordenado'
                                          when 'iguais' then 'partes iguais' else 'percentagem fixa' end
        || ' · poupança: ' || case when new.poupanca_tipo = 'percentagem' then replace(rtrim(to_char(new.poupanca_valor, 'FM990D99'), '.'), '.', ',') || '% do rendimento'
                                   else public.bt_eur(new.poupanca_valor) end;
  for m in select public.bt_membros_orcamento(new.id) loop
    perform public.bt_notificar(m, 'orcamento_definicoes', 'orcamento',
      public.bt_nome(auth.uid()) || ' alterou as definições do orçamento «' || new.nome || '»', v_txt,
      'orcamento:' || new.id || ':mes:', 'orc_def:' || new.id || ':' || to_char(date_trunc('hour', now()), 'YYYYMMDDHH24'),
      auth.uid(), 'normal', public.bt_nome(auth.uid()) || ' alterou as definições do orçamento «' || new.nome || '»');
  end loop;
  perform public.bt_verificar_orcamento(new.id, to_char(public.bt_hoje(), 'YYYY-MM'), auth.uid());
  return null;
end $$;
drop trigger if exists bt_notif_orcamento on public.orcamentos;
create trigger bt_notif_orcamento after update on public.orcamentos
  for each row execute function public.bt_notif_orcamento();

create or replace function public.bt_notif_mes_fechado() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  perform public.bt_resolver('fechar:' || new.orcamento_id || ':' || new.mes);
  return null;
end $$;
drop trigger if exists bt_notif_mes_fechado on public.orcamento_meses;
create trigger bt_notif_mes_fechado after insert on public.orcamento_meses
  for each row execute function public.bt_notif_mes_fechado();


-- 8) Verificação diária (8h00) ------------------------------------------------------
-- p_utilizador: só para essa pessoa (quando é a app a pedir); null: para todos (pg_cron).
create or replace function public.bt_notificacoes_diarias(p_utilizador uuid default null) returns void
language plpgsql security definer set search_path = public as $$
declare
  v_hoje date := public.bt_hoje();
  v_mes text := to_char(public.bt_hoje(), 'YYYY-MM');
  v_ant text := to_char(public.bt_hoje() - interval '1 month', 'YYYY-MM');
  r record; m uuid; v_left integer; v_lim integer;
begin
  -- Garantias a terminar: avisos aos 60, 30 e 7 dias.
  for r in select q.id, q.nome, public.bt_garantia_fim(q) as fim from public.equipamentos q
            where q.estado in ('em_uso','avariado') loop
    v_left := r.fim - v_hoje;
    if v_left < 0 or v_left > 60 then continue; end if;
    v_lim := case when v_left <= 7 then 7 when v_left <= 30 then 30 else 60 end;
    update public.notificacoes set resolvida_em = now()
     where chave like 'garantia:' || r.id || ':%' and resolvida_em is null
       and split_part(chave, ':', 3)::int > v_lim
       and (p_utilizador is null or utilizador_id = p_utilizador);
    for m in select public.bt_membros_equipamento(r.id) loop
      if p_utilizador is not null and m <> p_utilizador then continue; end if;
      perform public.bt_notificar(m, 'garantia', 'equipamentos',
        'A garantia de «' || r.nome || '» ' || case when v_left = 0 then 'termina hoje'
             when v_left = 1 then 'termina amanhã' else 'termina em ' || v_left || ' dias' end,
        'Garantia até ' || to_char(r.fim, 'DD/MM/YYYY'),
        'equipamento:' || r.id, 'garantia:' || r.id || ':' || v_lim, null, 'aviso');
    end loop;
  end loop;

  -- Eventos daqui a 7 dias ou menos, com custos por pagar.
  for r in select e.id::text as id, e.nome, e.data_inicio,
                  (select coalesce(sum(case when c.pagamento = 'pago' then 0
                                            when c.pagamento = 'parcial' then greatest(c.valor - coalesce(c.valor_pago,0),0)
                                            else c.valor end),0)
                     from public.custos c where c.evento_id = e.id) as por_pagar
             from public.eventos e
            where coalesce(e.estado,'ativo') = 'ativo' and e.data_inicio between v_hoje and v_hoje + 7 loop
    if r.por_pagar <= 0 then continue; end if;
    v_left := r.data_inicio - v_hoje;
    for m in select public.bt_membros_evento(r.id) loop
      if p_utilizador is not null and m <> p_utilizador then continue; end if;
      perform public.bt_notificar(m, 'evento_proximo', 'eventos',
        'O evento «' || r.nome || '» ' || case when v_left = 0 then 'é hoje' when v_left = 1 then 'é amanhã'
                                             else 'é daqui a ' || v_left || ' dias' end,
        public.bt_eur(r.por_pagar) || ' ainda por pagar',
        'evento:' || r.id, 'evento7:' || r.id, null, 'aviso');
    end loop;
  end loop;
  update public.notificacoes n set resolvida_em = now()
   where n.chave like 'evento7:%' and n.resolvida_em is null
     and not exists (select 1 from public.eventos e where 'evento7:' || e.id::text = n.chave
                       and coalesce(e.estado,'ativo') = 'ativo' and e.data_inicio >= v_hoje);

  -- Ordenado do mês por registar: a partir do dia escolhido, de 3 em 3 dias.
  for r in select mb.orcamento_id, mb.utilizador_id, o.nome,
                  coalesce(p.dia_lembrete_ordenado, 1) as dia
             from public.orcamento_membros mb
             join public.orcamentos o on o.id = mb.orcamento_id
             left join public.notificacao_preferencias p on p.utilizador_id = mb.utilizador_id
            where (p_utilizador is null or mb.utilizador_id = p_utilizador)
              and not exists (select 1 from public.orcamento_ordenados x
                               where x.orcamento_id = mb.orcamento_id and x.utilizador_id = mb.utilizador_id and x.mes = v_mes) loop
    if extract(day from v_hoje) < r.dia then continue; end if;
    perform public.bt_notificar(r.utilizador_id, 'ordenado_falta', 'orcamento',
      'O seu ordenado de ' || public.bt_mes_nome(v_mes) || ' ainda não está registado',
      'Orçamento «' || r.nome || '»: até lá, a divisão usa o ordenado habitual',
      'orcamento:' || r.orcamento_id || ':ordenados:' || v_mes, 'ordenado:' || r.orcamento_id || ':' || v_mes,
      null, 'normal', null, 3);
  end loop;

  -- Mês anterior por fechar (a partir do dia 3), para o dono.
  if extract(day from v_hoje) >= 3 then
    for r in select o.id, o.nome, o.dono_id from public.orcamentos o
              where (p_utilizador is null or o.dono_id = p_utilizador)
                and o.criado_em < date_trunc('month', v_hoje)
                and not exists (select 1 from public.orcamento_meses x where x.orcamento_id = o.id and x.mes = v_ant) loop
      perform public.bt_notificar(r.dono_id, 'orcamento_mes_fechar', 'orcamento',
        initcap(public.bt_mes_nome(v_ant)) || ' ainda não foi fechado',
        'Orçamento «' || r.nome || '»: feche o mês para guardar a divisão',
        'orcamento:' || r.id || ':mes:' || v_ant, 'fechar:' || r.id || ':' || v_ant, null);
    end loop;
  end if;

  -- Despesas acima do rendimento no mês que começa.
  for r in select o.id from public.orcamentos o
            where p_utilizador is null or o.id in (select orcamento_id from public.orcamento_membros where utilizador_id = p_utilizador) loop
    perform public.bt_verificar_orcamento(r.id, v_mes, null);
  end loop;

  -- Limpeza: lidas ou resolvidas há mais de 90 dias.
  delete from public.notificacoes
   where (p_utilizador is null or utilizador_id = p_utilizador)
     and (lida_em < now() - interval '90 days' or resolvida_em < now() - interval '90 days');
end $$;

-- A app pede a verificação só para quem está com sessão iniciada.
create or replace function public.verificar_notificacoes() returns void
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'Sessão inválida.'; end if;
  perform public.bt_notificacoes_diarias(auth.uid());
end $$;

-- Só a verificação para a própria pessoa fica disponível à app.
do $$
declare f text;
begin
  foreach f in array array[
    'bt_notificar(uuid,text,text,text,text,text,text,uuid,text,text,integer)', 'bt_resolver(text,uuid)',
    'bt_notificacoes_diarias(uuid)', 'bt_verificar_evento(text,uuid)', 'bt_verificar_orcamento(text,text,uuid)',
    'bt_membros_evento(text)', 'bt_membros_equipamento(text)', 'bt_membros_orcamento(text)', 'bt_nome(uuid)',
    'bt_notif_partilha()', 'bt_notif_custos()', 'bt_notif_evento()', 'bt_notif_avaria()', 'bt_notif_equipamento()',
    'bt_notif_ordenado()', 'bt_notif_despesa()', 'bt_notif_membro_orc()', 'bt_notif_orcamento()', 'bt_notif_mes_fechado()'] loop
    execute 'revoke all on function public.' || f || ' from public, anon, authenticated';
  end loop;
end $$;
revoke all on function public.verificar_notificacoes() from public, anon;
grant execute on function public.verificar_notificacoes() to authenticated;


-- 9) Agendamento às 8h00 (precisa da extensão pg_cron) --------------------------------
-- O pg_cron usa a hora UTC: 8h00 UTC é 8h00 em Lisboa no inverno e 9h00 no verão.
do $$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    if exists (select 1 from cron.job where jobname = 'bt-notificacoes-diarias') then
      perform cron.unschedule('bt-notificacoes-diarias');
    end if;
    perform cron.schedule('bt-notificacoes-diarias', '0 8 * * *', 'select public.bt_notificacoes_diarias()');
  else
    raise notice 'pg_cron não está ativo: a verificação diária só corre quando a app é aberta.';
  end if;
end $$;


-- 10) Tempo real ---------------------------------------------------------------------
do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime')
     and not exists (select 1 from pg_publication_tables
                     where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'notificacoes') then
    alter publication supabase_realtime add table public.notificacoes;
  end if;
end $$;

notify pgrst, 'reload schema';
