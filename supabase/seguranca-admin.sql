-- =====================================================================
-- newlife.system — Segurança do painel /admin
--
-- Rode UMA vez no Supabase: SQL Editor → New query → cole tudo → Run.
-- Não use BEGIN/COMMIT: o editor já roda o script inteiro numa transação.
--
-- O que este script faz:
--   1. Tira as senhas em texto puro da tabela system_users e passa a
--      guardar só o hash (bcrypt) num schema privado (nl_private).
--   2. Gera uma senha NOVA e aleatória para cada usuário (as antigas
--      estão públicas no histórico do GitHub). A lista sai no final.
--   3. Cria o login pelo servidor (função nl_login) com bloqueio:
--        - 5 erros do mesmo IP em 15 min  → IP bloqueado por 30 min
--        - IP que volta a errar em 24 h   → bloqueado por 24 h
--        - 10 erros no mesmo usuário em 15 min → usuário travado por 15 min
--   4. Liga RLS nas tabelas do sistema: sem sessão válida, a chave pública
--      do app.js não lê nem grava mais nada.
--   5. Avisos de "dados mudaram" por Realtime Broadcast (sem dados dentro),
--      para o painel continuar atualizando ao vivo.
-- =====================================================================

create schema if not exists extensions;
create extension if not exists pgcrypto with schema extensions;

-- ---------------------------------------------------------------------
-- 1. Schema privado (não é exposto pela API do Supabase)
-- ---------------------------------------------------------------------
create schema if not exists nl_private;
revoke all on schema nl_private from public;
grant usage on schema nl_private to anon, authenticated;

create table if not exists nl_private.credentials (
  user_id       text primary key,
  password_hash text not null,
  updated_at    timestamptz not null default now()
);

create table if not exists nl_private.login_attempts (
  id         bigserial primary key,
  ip         text not null,
  username   text,
  success    boolean not null,
  created_at timestamptz not null default now()
);
create index if not exists login_attempts_ip_idx   on nl_private.login_attempts (ip, created_at desc);
create index if not exists login_attempts_user_idx on nl_private.login_attempts (username, created_at desc);

create table if not exists nl_private.ip_blocks (
  ip            text primary key,
  blocked_until timestamptz not null,
  strikes       int not null default 1,
  last_username text,
  updated_at    timestamptz not null default now()
);

create table if not exists nl_private.sessions (
  token_hash text primary key,
  user_id    text not null,
  ip         text,
  created_at timestamptz not null default now(),
  expires_at timestamptz not null
);
alter table nl_private.sessions add column if not exists role text;
create index if not exists sessions_user_idx on nl_private.sessions (user_id);

revoke all on all tables    in schema nl_private from public, anon, authenticated;
revoke all on all sequences in schema nl_private from public, anon, authenticated;

-- ---------------------------------------------------------------------
-- 2. Funções auxiliares
-- ---------------------------------------------------------------------
create or replace function nl_private.request_headers() returns json
language sql stable set search_path = '' as $$
  select coalesce(nullif(current_setting('request.headers', true), ''), '{}')::json;
$$;

-- IP real do cliente. cf-connecting-ip vem do Cloudflare do Supabase e não
-- pode ser forjado pelo navegador; x-forwarded-for fica só como reserva.
create or replace function nl_private.client_ip() returns text
language sql stable set search_path = '' as $$
  select coalesce(
    nullif(trim(h->>'cf-connecting-ip'), ''),
    nullif(trim(h->>'x-real-ip'), ''),
    nullif(trim(split_part(h->>'x-forwarded-for', ',', 1)), ''),
    'desconhecido')
  from (select nl_private.request_headers() as h) s;
$$;

create or replace function nl_private.session_token_hash() returns text
language sql stable set search_path = '' as $$
  select case
    when coalesce(nl_private.request_headers()->>'x-nl-session', '') = '' then null
    else encode(extensions.digest(nl_private.request_headers()->>'x-nl-session', 'sha256'), 'hex')
  end;
$$;

-- Lê só nl_private.sessions (sem RLS), então não entra em loop com as
-- políticas de system_users. Cargo e status ficam sincronizados por trigger.
create or replace function nl_private.session_user_id() returns text
language sql stable security definer set search_path = '' as $$
  select s.user_id
  from nl_private.sessions s
  where s.token_hash = nl_private.session_token_hash()
    and s.expires_at > now()
  limit 1;
$$;

create or replace function nl_private.session_role() returns text
language sql stable security definer set search_path = '' as $$
  select s.role
  from nl_private.sessions s
  where s.token_hash = nl_private.session_token_hash()
    and s.expires_at > now()
  limit 1;
$$;

create or replace function nl_private.session_is_admin() returns boolean
language sql stable security definer set search_path = '' as $$
  select coalesce(nl_private.session_role() in ('ADMIN', 'ADMIN_SUPERVISOR', 'ADMIN_SELLER'), false);
$$;

create or replace function nl_private.new_password() returns text
language sql volatile set search_path = '' as $$
  select translate(encode(extensions.gen_random_bytes(12), 'base64'), '+/=', 'kQz');
$$;

revoke all on all functions in schema nl_private from public, anon, authenticated;
grant execute on function nl_private.request_headers()    to anon, authenticated;
grant execute on function nl_private.session_token_hash() to anon, authenticated;
grant execute on function nl_private.session_user_id()    to anon, authenticated;
grant execute on function nl_private.session_role()       to anon, authenticated;
grant execute on function nl_private.session_is_admin()   to anon, authenticated;

-- ---------------------------------------------------------------------
-- 3. Senhas: troca todas, guarda só o hash, limpa a coluna antiga
-- ---------------------------------------------------------------------
alter table public.system_users alter column password drop not null;

drop table if exists nl_new_passwords;
create temp table nl_new_passwords as
  select id, username, nl_private.new_password() as nova_senha
  from public.system_users;

insert into nl_private.credentials (user_id, password_hash, updated_at)
select id, extensions.crypt(nova_senha, extensions.gen_salt('bf', 10)), now()
from nl_new_passwords
on conflict (user_id) do update
  set password_hash = excluded.password_hash, updated_at = now();

update public.system_users set password = null where password is not null;
delete from nl_private.sessions;

-- Quando o painel salvar uma senha (cadastro/edição de usuário), o banco
-- transforma em hash na hora e nunca guarda o texto.
create or replace function nl_private.system_users_password_guard() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if new.password is not null and length(trim(new.password)) > 0 then
    if length(trim(new.password)) < 10 then
      raise exception 'A senha precisa ter pelo menos 10 caracteres.' using errcode = '22023';
    end if;
    insert into nl_private.credentials (user_id, password_hash, updated_at)
    values (new.id, extensions.crypt(trim(new.password), extensions.gen_salt('bf', 10)), now())
    on conflict (user_id) do update
      set password_hash = excluded.password_hash, updated_at = now();
    -- Senha trocada: derruba as outras sessões desse usuário.
    delete from nl_private.sessions
    where user_id = new.id
      and token_hash is distinct from nl_private.session_token_hash();
  end if;
  new.password := null;
  return new;
end $$;

drop trigger if exists nl_password_guard on public.system_users;
create trigger nl_password_guard
  before insert or update on public.system_users
  for each row execute function nl_private.system_users_password_guard();

-- Usuário apagado: some com o hash e as sessões dele.
create or replace function nl_private.system_users_cleanup() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  delete from nl_private.credentials where user_id = old.id;
  delete from nl_private.sessions    where user_id = old.id;
  return old;
end $$;

drop trigger if exists nl_users_cleanup on public.system_users;
create trigger nl_users_cleanup
  after delete on public.system_users
  for each row execute function nl_private.system_users_cleanup();

-- Conta desativada derruba as sessões; cargo alterado vale na hora.
create or replace function nl_private.system_users_session_sync() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if new.active = false then
    delete from nl_private.sessions where user_id = new.id;
  elsif new.role is distinct from old.role then
    update nl_private.sessions set role = new.role where user_id = new.id;
  end if;
  return null;
end $$;

drop trigger if exists nl_users_session_sync on public.system_users;
create trigger nl_users_session_sync
  after update on public.system_users
  for each row execute function nl_private.system_users_session_sync();

-- ---------------------------------------------------------------------
-- 4. Login, logout e sessão (chamados pelo app.js via RPC)
-- ---------------------------------------------------------------------
create or replace function public.nl_login(p_username text, p_password text)
returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  c_window        constant interval := interval '15 minutes';
  c_max_ip_fails  constant int := 5;
  c_max_usr_fails constant int := 10;
  v_ip       text := nl_private.client_ip();
  v_username text := lower(trim(coalesce(p_username, '')));
  v_password text := trim(coalesce(p_password, ''));
  v_until    timestamptz;
  v_user     public.system_users%rowtype;
  v_hash     text;
  v_ok       boolean := false;
  v_fails    int;
  v_token    text;
  v_expires  timestamptz;
begin
  -- Limpeza leve
  delete from nl_private.login_attempts where created_at < now() - interval '7 days';
  delete from nl_private.sessions where expires_at < now();

  -- IP bloqueado?
  select blocked_until into v_until
  from nl_private.ip_blocks where ip = v_ip and blocked_until > now();
  if found then
    return jsonb_build_object('ok', false, 'error', 'ip_blocked', 'blocked_until', v_until);
  end if;

  if v_username = '' or v_password = '' then
    return jsonb_build_object('ok', false, 'error', 'missing');
  end if;

  -- Usuário com erros demais (protege contra ataque trocando de IP)
  select count(*) into v_fails
  from nl_private.login_attempts
  where username = v_username and not success and created_at > now() - c_window;

  if v_fails < c_max_usr_fails then
    select * into v_user from public.system_users
    where lower(trim(username)) = v_username
    limit 1;

    if found then
      select password_hash into v_hash from nl_private.credentials where user_id = v_user.id;
    end if;

    if v_hash is not null then
      v_ok := extensions.crypt(v_password, v_hash) = v_hash;
    else
      -- Mesmo custo de tempo quando o usuário não existe
      perform extensions.crypt(v_password, extensions.gen_salt('bf', 10));
    end if;
  end if;

  if not v_ok then
    insert into nl_private.login_attempts (ip, username, success) values (v_ip, v_username, false);

    select count(*) into v_fails
    from nl_private.login_attempts
    where ip = v_ip and not success and created_at > now() - c_window;

    if v_fails >= c_max_ip_fails then
      insert into nl_private.ip_blocks as b (ip, blocked_until, strikes, last_username, updated_at)
      values (v_ip, now() + interval '30 minutes', 1, v_username, now())
      on conflict (ip) do update set
        strikes       = case when b.updated_at > now() - interval '24 hours' then b.strikes + 1 else 1 end,
        blocked_until = now() + case when b.updated_at > now() - interval '24 hours'
                                     then interval '24 hours' else interval '30 minutes' end,
        last_username = excluded.last_username,
        updated_at    = now()
      returning blocked_until into v_until;
      return jsonb_build_object('ok', false, 'error', 'ip_blocked', 'blocked_until', v_until);
    end if;

    return jsonb_build_object('ok', false, 'error', 'invalid',
                              'attempts_left', greatest(c_max_ip_fails - v_fails, 0));
  end if;

  if v_user.active = false then
    return jsonb_build_object('ok', false, 'error', 'inactive');
  end if;

  -- Sucesso: zera os erros desse IP e cria a sessão (12 h)
  delete from nl_private.login_attempts where ip = v_ip and not success;
  insert into nl_private.login_attempts (ip, username, success) values (v_ip, v_username, true);

  v_token   := encode(extensions.gen_random_bytes(32), 'hex');
  v_expires := now() + interval '12 hours';
  insert into nl_private.sessions (token_hash, user_id, role, ip, expires_at)
  values (encode(extensions.digest(v_token, 'sha256'), 'hex'), v_user.id, v_user.role, v_ip, v_expires);

  return jsonb_build_object(
    'ok', true,
    'token', v_token,
    'expires_at', v_expires,
    'user', to_jsonb(v_user) - 'password'
  );
end $$;

create or replace function public.nl_logout() returns void
language sql security definer set search_path = '' as $$
  delete from nl_private.sessions where token_hash = nl_private.session_token_hash();
$$;

create or replace function public.nl_session_me() returns jsonb
language sql stable security definer set search_path = '' as $$
  select to_jsonb(u) - 'password'
  from public.system_users u
  where u.id = nl_private.session_user_id();
$$;

-- Confirma a senha do usuário logado (usado no "Zerar sistema")
create or replace function public.nl_verify_password(p_password text) returns boolean
language plpgsql security definer set search_path = '' as $$
declare
  v_id   text := nl_private.session_user_id();
  v_hash text;
  v_ok   boolean;
begin
  if v_id is null then return false; end if;
  select password_hash into v_hash from nl_private.credentials where user_id = v_id;
  v_ok := v_hash is not null and extensions.crypt(trim(coalesce(p_password, '')), v_hash) = v_hash;
  if not v_ok then
    insert into nl_private.login_attempts (ip, username, success)
    values (nl_private.client_ip(), 'verify:' || v_id, false);
  end if;
  return v_ok;
end $$;

revoke all on function public.nl_login(text, text)         from public;
revoke all on function public.nl_logout()                  from public;
revoke all on function public.nl_session_me()              from public;
revoke all on function public.nl_verify_password(text)     from public;
grant execute on function public.nl_login(text, text)      to anon, authenticated;
grant execute on function public.nl_logout()               to anon, authenticated;
grant execute on function public.nl_session_me()           to anon, authenticated;
grant execute on function public.nl_verify_password(text)  to anon, authenticated;

-- ---------------------------------------------------------------------
-- 5. Aviso de mudança via Realtime Broadcast (só o nome da tabela)
-- ---------------------------------------------------------------------
create or replace function nl_private.broadcast_change() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  begin
    perform realtime.send(jsonb_build_object('table', tg_table_name, 'op', tg_op), 'changed', 'nl-sync', false);
  exception when others then
    null; -- Realtime indisponível: o painel cai no modo de atualização periódica
  end;
  return null;
end $$;

-- ---------------------------------------------------------------------
-- 6. RLS: só quem tem sessão válida acessa as tabelas do sistema
-- ---------------------------------------------------------------------
do $$
declare
  t   text;
  pol record;
  tables text[] := array[
    'system_users', 'warehouses', 'motoboys', 'seller_products', 'sales', 'orders',
    'warehouse_inventory', 'transfers', 'wg_ik_shipments', 'ik_seller_allocations',
    'seller_payment_ledger', 'seller_payment_sheets', 'seller_payment_sheet_lines',
    'product_catalog', 'wg_ik_messages', 'seller_balance_payments', 'wg_notes',
    'wg_private_product_values', 'wg_note_products', 'wg_ik_price_alerts'
  ];
begin
  foreach t in array tables loop
    if to_regclass('public.' || t) is null then
      raise notice 'Tabela public.% não existe, pulando.', t;
      continue;
    end if;

    execute format('alter table public.%I enable row level security', t);

    -- Remove as políticas antigas (as que deixavam tudo aberto)
    for pol in select policyname from pg_policies where schemaname = 'public' and tablename = t loop
      execute format('drop policy %I on public.%I', pol.policyname, t);
    end loop;

    if t <> 'system_users' then
      execute format(
        'create policy nl_sessao_valida on public.%I for all to anon, authenticated
           using ((select nl_private.session_user_id()) is not null)
           with check ((select nl_private.session_user_id()) is not null)', t);
    end if;

    execute format('drop trigger if exists nl_broadcast_change on public.%I', t);
    execute format(
      'create trigger nl_broadcast_change after insert or update or delete on public.%I
         for each statement execute function nl_private.broadcast_change()', t);
  end loop;
end $$;

-- system_users: todos logados leem; admin gerencia todos; supervisor só
-- gerencia vendedores; cada um pode editar o próprio perfil sem mudar o cargo.
create policy nl_users_select on public.system_users for select to anon, authenticated
  using ((select nl_private.session_user_id()) is not null);

create policy nl_users_insert on public.system_users for insert to anon, authenticated
  with check (
    (select nl_private.session_is_admin())
    or ((select nl_private.session_role()) = 'SUPERVISOR' and role = 'SELLER')
  );

create policy nl_users_update on public.system_users for update to anon, authenticated
  using (
    (select nl_private.session_is_admin())
    or ((select nl_private.session_role()) = 'SUPERVISOR' and role = 'SELLER')
    or id = (select nl_private.session_user_id())
  )
  with check (
    (select nl_private.session_is_admin())
    or ((select nl_private.session_role()) = 'SUPERVISOR' and role = 'SELLER')
    or (id = (select nl_private.session_user_id()) and role = (select nl_private.session_role()))
  );

create policy nl_users_delete on public.system_users for delete to anon, authenticated
  using (
    (select nl_private.session_is_admin())
    or ((select nl_private.session_role()) = 'SUPERVISOR' and role = 'SELLER')
  );

-- Exportação completa do banco não fica aberta para a chave pública.
do $$
begin
  if to_regprocedure('public.exportar_tudo_para_json()') is not null then
    revoke execute on function public.exportar_tudo_para_json() from public, anon;
  end if;
end $$;

-- Nenhuma função privada fica executável por fora, exceto as usadas nas políticas.
revoke all on all functions in schema nl_private from public, anon, authenticated;
grant execute on function nl_private.request_headers()    to anon, authenticated;
grant execute on function nl_private.session_token_hash() to anon, authenticated;
grant execute on function nl_private.session_user_id()    to anon, authenticated;
grant execute on function nl_private.session_role()       to anon, authenticated;
grant execute on function nl_private.session_is_admin()   to anon, authenticated;

-- ---------------------------------------------------------------------
-- 7. NOVAS SENHAS — copie esta lista e entregue a cada pessoa.
--    Ela só aparece agora; o banco guarda apenas o hash.
-- ---------------------------------------------------------------------
select username as usuario, nova_senha
from nl_new_passwords
order by username;
