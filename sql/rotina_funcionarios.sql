-- ============ Rotina dos funcionários (questionário inicial + relatório diário) ============
-- Rodar uma vez no SQL Editor do Supabase (depois do adm_tudomix.sql). Pode rodar de novo sem perder dados.

-- Link individual de cada funcionário (só o gestor master vê os links)
create table if not exists rot_links(
  funcionario_id bigint primary key references adm_funcionarios(id) on delete cascade,
  token uuid not null unique default gen_random_uuid(),
  whatsapp text, ativo boolean not null default true,
  criado_em timestamptz not null default now(), alterado_em timestamptz);

-- Questionário inicial: o papel de cada funcionário (alimenta o modelo do relatório diário)
create table if not exists rot_perfis(
  funcionario_id bigint primary key references adm_funcionarios(id) on delete cascade,
  respostas jsonb not null default '{}'::jsonb,   -- cargo, jornada, sistemas, rotina etc.
  tarefas jsonb not null default '[]'::jsonb,     -- [{id,nome,quando,comprova}]
  numeros jsonb not null default '[]'::jsonb,     -- [{id,nome,tipo}] tipo: valor | qtd
  status text not null default 'enviado' check (status in ('enviado','aprovado','devolvido')),
  obs_gestor text, enviado_em timestamptz not null default now(), revisado_em timestamptz);

-- Relatório diário
create table if not exists rot_relatorios(
  id bigserial primary key,
  funcionario_id bigint not null references adm_funcionarios(id) on delete cascade,
  empresa_id bigint references adm_empresas(id), unidade_id bigint references adm_unidades(id),
  data date not null,
  entrada time, saida_intervalo time, retorno time, saida time, sem_expediente boolean not null default false,
  tarefas jsonb not null default '[]'::jsonb,     -- [{id,nome,status:feito|parcial|nao,obs}]
  numeros jsonb not null default '{}'::jsonb,     -- {id_do_numero: valor}
  extras text, pendencias text, problemas text,
  enviado_em timestamptz not null default now(), alterado_em timestamptz,
  unique(funcionario_id, data));
create index if not exists rot_rel_data on rot_relatorios(data);

-- Conferência diária feita pela IA (gravada pelo n8n)
create table if not exists rot_conferencias(
  id bigserial primary key, data date not null, empresa_id bigint not null references adm_empresas(id),
  texto text, alertas jsonb not null default '[]'::jsonb, gerado_em timestamptz not null default now(),
  unique(data, empresa_id));

-- Chave secreta usada pelo n8n
create table if not exists rot_config(id int primary key default 1 check (id=1),
  chave_n8n text not null default md5(random()::text||clock_timestamp()::text)||md5(clock_timestamp()::text||random()::text));
insert into rot_config(id) values (1) on conflict do nothing;

-- Cria o link de quem já está cadastrado (e de quem for cadastrado depois)
insert into rot_links(funcionario_id) select id from adm_funcionarios on conflict do nothing;
create or replace function rot_link_auto() returns trigger language plpgsql security definer set search_path to 'public' as $$
begin insert into rot_links(funcionario_id) values (new.id) on conflict do nothing; return new; end $$;
drop trigger if exists rot_link_auto on adm_funcionarios;
create trigger rot_link_auto after insert on adm_funcionarios for each row execute function rot_link_auto();

-- ============ RLS: leitura só do master; gravação só pelas funções ============
do $$ declare t text; begin
  foreach t in array array['rot_links','rot_perfis','rot_relatorios','rot_conferencias','rot_config'] loop
    execute format('alter table %I enable row level security', t);
    execute format('revoke all on %I from anon', t);
    execute format('revoke insert, update, delete, truncate on %I from authenticated', t);
    execute format('grant select on %I to authenticated', t);
    execute format('drop policy if exists ler on %I', t);
  end loop; end $$;
create policy ler on rot_links for select to authenticated using (adm_master());
create policy ler on rot_perfis for select to authenticated using (adm_master());
create policy ler on rot_relatorios for select to authenticated using (adm_master());
create policy ler on rot_conferencias for select to authenticated using (adm_master());
-- rot_config: sem política de leitura (a chave só sai pela função rot_chave)

-- ============ Utilitários ============
create or replace function rot_hoje() returns date language sql stable as $$ select (now() at time zone 'America/Sao_Paulo')::date $$;

create or replace function rot_func_token(p_token uuid) returns adm_funcionarios language plpgsql stable security definer set search_path to 'public' as $$
declare f adm_funcionarios;
begin
  select a.* into f from adm_funcionarios a join rot_links l on l.funcionario_id=a.id
   where l.token=p_token and l.ativo and a.ativo;
  if f.id is null then raise exception 'Link inválido ou desativado. Peça um novo link ao gestor.'; end if;
  return f;
end $$;

create or replace function rot_t(p text) returns text language sql immutable as $$ select nullif(left(trim(coalesce(p,'')),2000),'') $$;
create or replace function rot_hora(p text) returns time language sql immutable as $$ select case when coalesce(p,'') ~ '^\d{1,2}:\d{2}' then p::time end $$;

-- ============ Funções do funcionário (link público) ============
create or replace function rot_abrir(p_token uuid) returns jsonb language plpgsql stable security definer set search_path to 'public' as $$
declare f adm_funcionarios; h date := rot_hoje();
begin
  f := rot_func_token(p_token);
  return jsonb_build_object(
    'hoje', h,
    'funcionario', jsonb_build_object('nome', f.nome,
        'empresa', (select nome from adm_empresas where id=f.empresa_id),
        'unidade', (select nome from adm_unidades where id=f.unidade_id)),
    'perfil', (select to_jsonb(p) - 'funcionario_id' from rot_perfis p where p.funcionario_id=f.id),
    'relatorios', coalesce((select jsonb_object_agg(r.data, to_jsonb(r) - 'funcionario_id' - 'empresa_id' - 'unidade_id')
                   from rot_relatorios r where r.funcionario_id=f.id and r.data between h-1 and h), '{}'::jsonb));
end $$;

create or replace function rot_salvar_perfil(p_token uuid, p_dados jsonb) returns void language plpgsql security definer set search_path to 'public' as $$
declare f adm_funcionarios; v_tar jsonb; v_num jsonb;
begin
  f := rot_func_token(p_token);
  select coalesce(jsonb_agg(jsonb_build_object('id', 't'||o, 'nome', rot_t(x->>'nome'), 'quando', rot_t(x->>'quando'), 'comprova', rot_t(x->>'comprova')) order by o), '[]')
    into v_tar from jsonb_array_elements(coalesce(p_dados->'tarefas','[]')) with ordinality as e(x,o) where rot_t(x->>'nome') is not null;
  select coalesce(jsonb_agg(jsonb_build_object('id', rot_t(x->>'id'), 'nome', rot_t(x->>'nome'), 'tipo', case when x->>'tipo'='valor' then 'valor' else 'qtd' end)), '[]')
    into v_num from jsonb_array_elements(coalesce(p_dados->'numeros','[]')) x where rot_t(x->>'id') is not null and rot_t(x->>'nome') is not null;
  if jsonb_array_length(v_tar)=0 then raise exception 'Informe pelo menos uma tarefa que você faz todos os dias.'; end if;
  if rot_t(p_dados->'respostas'->>'cargo') is null then raise exception 'Informe o seu cargo ou função.'; end if;
  insert into rot_perfis(funcionario_id, respostas, tarefas, numeros, status, enviado_em)
    values (f.id, coalesce(p_dados->'respostas','{}'), v_tar, v_num, 'enviado', now())
  on conflict (funcionario_id) do update set respostas=excluded.respostas, tarefas=excluded.tarefas, numeros=excluded.numeros,
    status='enviado', enviado_em=now();
  update rot_links set whatsapp=coalesce(rot_t(p_dados->'respostas'->>'whatsapp'), whatsapp), alterado_em=now() where funcionario_id=f.id;
  insert into adm_historico(ref_tipo, ref_id, campo, depois) values ('rot_perfil', f.id, 'questionário enviado pelo funcionário', null);
end $$;

create or replace function rot_salvar_relatorio(p_token uuid, p_data date, p_dados jsonb) returns timestamptz language plpgsql security definer set search_path to 'public' as $$
declare f adm_funcionarios; h date := rot_hoje(); v_tar jsonb; v_em timestamptz := now();
begin
  f := rot_func_token(p_token);
  if p_data is null or p_data not between h-1 and h then raise exception 'Só dá para enviar o relatório de hoje ou de ontem.'; end if;
  if not exists(select 1 from rot_perfis where funcionario_id=f.id) then raise exception 'Responda primeiro o questionário inicial.'; end if;
  select coalesce(jsonb_agg(jsonb_build_object('id', rot_t(x->>'id'), 'nome', rot_t(x->>'nome'),
           'status', case when x->>'status' in ('feito','parcial','nao') then x->>'status' end, 'obs', rot_t(x->>'obs'))), '[]')
    into v_tar from jsonb_array_elements(coalesce(p_dados->'tarefas','[]')) x;
  if not coalesce((p_dados->>'sem_expediente')::boolean,false) then
    if exists(select 1 from jsonb_array_elements(v_tar) x where x->>'status' is null) then raise exception 'Marque como ficou cada tarefa (feito, parcial ou não feito).'; end if;
    if exists(select 1 from jsonb_array_elements(v_tar) x where x->>'status' in ('parcial','nao') and x->>'obs' is null) then raise exception 'Explique o motivo das tarefas parciais ou não feitas.'; end if;
    if rot_hora(p_dados->>'entrada') is null then raise exception 'Informe o horário de entrada.'; end if;
  end if;
  insert into rot_relatorios(funcionario_id, empresa_id, unidade_id, data, entrada, saida_intervalo, retorno, saida, sem_expediente, tarefas, numeros, extras, pendencias, problemas, enviado_em)
    values (f.id, f.empresa_id, f.unidade_id, p_data, rot_hora(p_dados->>'entrada'), rot_hora(p_dados->>'saida_intervalo'), rot_hora(p_dados->>'retorno'), rot_hora(p_dados->>'saida'),
      coalesce((p_dados->>'sem_expediente')::boolean,false), v_tar, coalesce(p_dados->'numeros','{}'), rot_t(p_dados->>'extras'), rot_t(p_dados->>'pendencias'), rot_t(p_dados->>'problemas'), v_em)
  on conflict (funcionario_id, data) do update set entrada=excluded.entrada, saida_intervalo=excluded.saida_intervalo, retorno=excluded.retorno, saida=excluded.saida,
    sem_expediente=excluded.sem_expediente, tarefas=excluded.tarefas, numeros=excluded.numeros, extras=excluded.extras, pendencias=excluded.pendencias,
    problemas=excluded.problemas, alterado_em=v_em;
  return v_em;
end $$;

-- ============ Funções do gestor (master) ============
create or replace function rot_revisar_perfil(p_func bigint, p_tarefas jsonb, p_numeros jsonb, p_status text, p_obs text) returns void language plpgsql security definer set search_path to 'public' as $$
begin
  if not adm_master() then raise exception 'Só o gestor revisa os questionários.'; end if;
  if p_status not in ('enviado','aprovado','devolvido') then raise exception 'Situação inválida.'; end if;
  if p_status='devolvido' and rot_t(p_obs) is null then raise exception 'Escreva o que o funcionário precisa ajustar.'; end if;
  update rot_perfis set tarefas=coalesce(p_tarefas,tarefas), numeros=coalesce(p_numeros,numeros), status=p_status, obs_gestor=rot_t(p_obs), revisado_em=now()
   where funcionario_id=p_func;
  if not found then raise exception 'Este funcionário ainda não respondeu o questionário.'; end if;
  insert into adm_historico(ref_tipo, ref_id, campo, depois, justificativa) values ('rot_perfil', p_func, 'revisão do gestor: '||p_status, p_tarefas::text, p_obs);
end $$;

create or replace function rot_link(p_func bigint, p_novo boolean, p_whatsapp text default null, p_ativo boolean default null) returns uuid language plpgsql security definer set search_path to 'public' as $$
declare v uuid;
begin
  if not adm_master() then raise exception 'Só o gestor gerencia os links.'; end if;
  insert into rot_links(funcionario_id) values (p_func) on conflict do nothing;
  update rot_links set token=case when p_novo then gen_random_uuid() else token end,
    whatsapp=coalesce(rot_t(p_whatsapp), whatsapp), ativo=coalesce(p_ativo, ativo), alterado_em=now()
   where funcionario_id=p_func returning token into v;
  return v;
end $$;

create or replace function rot_chave(p_nova boolean default false) returns text language plpgsql security definer set search_path to 'public' as $$
declare v text;
begin
  if not adm_master() then raise exception 'Só o gestor vê a chave do n8n.'; end if;
  if p_nova then update rot_config set chave_n8n=md5(random()::text||clock_timestamp()::text)||md5(clock_timestamp()::text||random()::text) where id=1; end if;
  select chave_n8n into v from rot_config where id=1; return v;
end $$;

-- ============ Funções do n8n (protegidas pela chave) ============
create or replace function rot_chave_ok(p_chave text) returns void language plpgsql stable security definer set search_path to 'public' as $$
begin if p_chave is null or not exists(select 1 from rot_config where chave_n8n=p_chave) then raise exception 'Chave do n8n inválida.'; end if; end $$;

-- Conta registros do dia numa tabela do estoque sem depender do nome exato das colunas
create or replace function rot_conta_dia(p_tabela text, p_data date) returns int language plpgsql stable security definer set search_path to 'public' as $$
declare n int;
begin
  if to_regclass('public.'||p_tabela) is null then return null; end if;
  execute format($q$ select count(*) from %I t where coalesce(nullif(to_jsonb(t)->>'data',''), left(to_jsonb(t)->>'criado_em',10))::date = $1
     and coalesce(to_jsonb(t)->>'cancelada','false') <> 'true' and coalesce(to_jsonb(t)->>'status','') not in ('cancelada','cancelado') $q$, p_tabela) into n using p_data;
  return n;
exception when others then return null;
end $$;

create or replace function rot_n8n_dados(p_chave text, p_data date default null) returns jsonb language plpgsql stable security definer set search_path to 'public' as $$
declare d date := coalesce(p_data, rot_hoje());
begin
  perform rot_chave_ok(p_chave);
  return jsonb_build_object('data', d, 'dia_semana', (array['dom','seg','ter','qua','qui','sex','sab'])[extract(dow from d)::int+1],
   'sistema_estoque', jsonb_build_object('saidas_registradas', rot_conta_dia('saidas', d), 'entradas_registradas', rot_conta_dia('entradas', d)),
   'empresas', coalesce((select jsonb_agg(jsonb_build_object(
      'empresa_id', e.id, 'empresa', e.nome,
      'sistema_adm', jsonb_build_object(
         'notas_lancadas', (select count(*) from adm_notas n where n.empresa_id=e.id and n.data_operacao=d and n.status<>'cancelado'),
         'despesas_movimentacoes_lancadas', (select count(*) from adm_movs m where m.empresa_id=e.id and m.data_operacao=d and m.status<>'cancelado'),
         'valor_despesas_movimentacoes', (select coalesce(sum(m.valor),0) from adm_movs m where m.empresa_id=e.id and m.data_operacao=d and m.status<>'cancelado'),
         'ponto', (select coalesce(jsonb_agg(jsonb_build_object('funcionario', a.nome, 'entrada', p.entrada, 'saida_intervalo', p.saida_intervalo, 'retorno', p.retorno, 'saida', p.saida)), '[]')
                   from adm_ponto p join adm_funcionarios a on a.id=p.funcionario_id where p.empresa_id=e.id and p.data_operacao=d and p.tipo='marcacao' and p.status<>'cancelado')),
      'funcionarios', coalesce((select jsonb_agg(jsonb_build_object(
          'nome', a.nome, 'unidade', (select nome from adm_unidades where id=a.unidade_id),
          'questionario', case when pf.funcionario_id is null then 'nao_respondido' else pf.status end,
          'cargo', pf.respostas->>'cargo', 'jornada', pf.respostas->'jornada',
          'tarefas_do_dia', pf.tarefas, 'numeros_que_informa', pf.numeros,
          'relatorio', (select to_jsonb(r) - 'id' - 'funcionario_id' - 'empresa_id' - 'unidade_id' from rot_relatorios r where r.funcionario_id=a.id and r.data=d),
          'pendencias_do_dia_anterior', (select r.pendencias from rot_relatorios r where r.funcionario_id=a.id and r.data<d order by r.data desc limit 1)
        ) order by a.nome) from adm_funcionarios a left join rot_perfis pf on pf.funcionario_id=a.id where a.ativo and a.empresa_id=e.id and exists(select 1 from rot_links l where l.funcionario_id=a.id and l.ativo)), '[]')
    ) order by e.nome) from adm_empresas e where e.ativa and exists(select 1 from adm_funcionarios a join rot_links l on l.funcionario_id=a.id and l.ativo where a.ativo and a.empresa_id=e.id)), '[]'));
end $$;

create or replace function rot_n8n_salvar(p_chave text, p_data date, p_empresa bigint, p_texto text, p_alertas jsonb) returns void language plpgsql security definer set search_path to 'public' as $$
begin
  perform rot_chave_ok(p_chave);
  insert into rot_conferencias(data, empresa_id, texto, alertas) values (p_data, p_empresa, p_texto, coalesce(p_alertas,'[]'))
  on conflict (data, empresa_id) do update set texto=excluded.texto, alertas=excluded.alertas, gerado_em=now();
end $$;

-- ============ Permissões de execução ============
revoke execute on function rot_func_token(uuid), rot_link_auto(), rot_conta_dia(text,date), rot_chave_ok(text) from public, anon, authenticated;
grant execute on function rot_abrir(uuid), rot_salvar_perfil(uuid,jsonb), rot_salvar_relatorio(uuid,date,jsonb),
  rot_n8n_dados(text,date), rot_n8n_salvar(text,date,bigint,text,jsonb), rot_hoje(), rot_t(text), rot_hora(text) to anon, authenticated;
grant execute on function rot_revisar_perfil(bigint,jsonb,jsonb,text,text), rot_link(bigint,boolean,text,boolean), rot_chave(boolean) to authenticated;
revoke execute on function rot_revisar_perfil(bigint,jsonb,jsonb,text,text), rot_link(bigint,boolean,text,boolean), rot_chave(boolean) from anon;
