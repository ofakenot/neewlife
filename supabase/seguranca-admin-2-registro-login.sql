-- =====================================================================
-- newlife.system — Registro completo das tentativas de login
--
-- Rode depois de seguranca-admin.sql. Pode rodar mais de uma vez.
--
--   - Toda tentativa (certa ou errada) guarda: IP, país, navegador,
--     dados do dispositivo, cabeçalhos da requisição, localização
--     (latitude/longitude/precisão) e a versão do termo aceito.
--   - O login só é aceito com o termo aceito e a localização enviada.
--   - Admin consulta pelo painel (página "Tentativas de Login").
-- =====================================================================

alter table nl_private.login_attempts
  add column if not exists reason        text,
  add column if not exists user_agent    text,
  add column if not exists country       text,
  add column if not exists latitude      double precision,
  add column if not exists longitude     double precision,
  add column if not exists accuracy_m    double precision,
  add column if not exists terms_version text,
  add column if not exists device        jsonb,
  add column if not exists headers       jsonb;
create index if not exists login_attempts_created_idx on nl_private.login_attempts (created_at desc);

-- ---------------------------------------------------------------------
-- Grava uma tentativa com tudo que dá para saber de quem tentou
-- ---------------------------------------------------------------------
create or replace function nl_private.log_attempt(
  p_ip text, p_username text, p_success boolean, p_reason text,
  p_device jsonb, p_lat double precision, p_lng double precision,
  p_acc double precision, p_terms text)
returns void
language plpgsql security definer set search_path = '' as $$
declare
  h jsonb := nl_private.request_headers()::jsonb;
begin
  insert into nl_private.login_attempts
    (ip, username, success, reason, user_agent, country,
     latitude, longitude, accuracy_m, terms_version, device, headers)
  values (
    p_ip, left(p_username, 120), p_success, p_reason,
    left(h->>'user-agent', 500),
    nullif(h->>'cf-ipcountry', ''),
    p_lat, p_lng, p_acc, left(p_terms, 40),
    case when p_device is null then null
         when length(p_device::text) > 8000 then jsonb_build_object('aviso', 'dados do dispositivo grandes demais')
         else p_device end,
    -- Cabeçalhos da requisição, sem chaves e tokens
    h - 'apikey' - 'authorization' - 'cookie' - 'x-nl-session'
  );
end $$;

-- Conta o erro e bloqueia o IP quando passa do limite.
create or replace function nl_private.register_failure(
  p_ip text, p_username text, p_reason text,
  p_device jsonb, p_lat double precision, p_lng double precision,
  p_acc double precision, p_terms text)
returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  c_window       constant interval := interval '15 minutes';
  c_max_ip_fails constant int := 5;
  v_fails int;
  v_until timestamptz;
begin
  perform nl_private.log_attempt(p_ip, p_username, false, p_reason, p_device, p_lat, p_lng, p_acc, p_terms);

  select count(*) into v_fails
  from nl_private.login_attempts
  where ip = p_ip and not success
    and (reason is null or reason in ('senha_errada', 'sem_localizacao', 'termo_nao_aceito',
                                      'usuario_inexistente', 'usuario_travado'))
    and created_at > now() - c_window;

  if v_fails >= c_max_ip_fails then
    insert into nl_private.ip_blocks as b (ip, blocked_until, strikes, last_username, updated_at)
    values (p_ip, now() + interval '30 minutes', 1, p_username, now())
    on conflict (ip) do update set
      strikes       = case when b.updated_at > now() - interval '24 hours' then b.strikes + 1 else 1 end,
      blocked_until = now() + case when b.updated_at > now() - interval '24 hours'
                                   then interval '24 hours' else interval '30 minutes' end,
      last_username = excluded.last_username,
      updated_at    = now()
    returning blocked_until into v_until;
    return jsonb_build_object('blocked', true, 'blocked_until', v_until);
  end if;

  return jsonb_build_object('blocked', false, 'attempts_left', greatest(c_max_ip_fails - v_fails, 0));
end $$;

-- ---------------------------------------------------------------------
-- Login: exige termo aceito + localização, registra tudo
-- ---------------------------------------------------------------------
drop function if exists public.nl_login(text, text);

create or replace function public.nl_login(
  p_username  text,
  p_password  text,
  p_device    jsonb            default null,
  p_latitude  double precision default null,
  p_longitude double precision default null,
  p_accuracy  double precision default null,
  p_terms     text             default null)
returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  c_window        constant interval := interval '15 minutes';
  c_max_usr_fails constant int := 10;
  v_ip       text := nl_private.client_ip();
  v_username text := lower(trim(coalesce(p_username, '')));
  v_password text := trim(coalesce(p_password, ''));
  v_has_loc  boolean := p_latitude between -90 and 90 and p_longitude between -180 and 180;
  v_until    timestamptz;
  v_user     public.system_users%rowtype;
  v_found    boolean := false;
  v_hash     text;
  v_ok       boolean := false;
  v_fails    int;
  v_fail     jsonb;
  v_token    text;
  v_expires  timestamptz;
begin
  delete from nl_private.sessions where expires_at < now();

  -- IP bloqueado: registra (no máximo 1 vez por minuto por IP) e recusa
  select blocked_until into v_until
  from nl_private.ip_blocks where ip = v_ip and blocked_until > now();
  if found then
    if not exists (select 1 from nl_private.login_attempts
                   where ip = v_ip and reason = 'ip_bloqueado' and created_at > now() - interval '1 minute') then
      perform nl_private.log_attempt(v_ip, v_username, false, 'ip_bloqueado', p_device,
                                     p_latitude, p_longitude, p_accuracy, p_terms);
    end if;
    return jsonb_build_object('ok', false, 'error', 'ip_blocked', 'blocked_until', v_until);
  end if;

  if v_username = '' or v_password = '' then
    perform nl_private.log_attempt(v_ip, v_username, false, 'campos_vazios', p_device,
                                   p_latitude, p_longitude, p_accuracy, p_terms);
    return jsonb_build_object('ok', false, 'error', 'missing');
  end if;

  -- Sem aceite do termo ou sem localização: nem confere a senha
  if coalesce(trim(p_terms), '') = '' or not coalesce(v_has_loc, false) then
    v_fail := nl_private.register_failure(
      v_ip, v_username,
      case when coalesce(trim(p_terms), '') = '' then 'termo_nao_aceito' else 'sem_localizacao' end,
      p_device, p_latitude, p_longitude, p_accuracy, p_terms);
    if (v_fail->>'blocked')::boolean then
      return jsonb_build_object('ok', false, 'error', 'ip_blocked', 'blocked_until', v_fail->'blocked_until');
    end if;
    return jsonb_build_object('ok', false,
      'error', case when coalesce(trim(p_terms), '') = '' then 'terms_required' else 'location_required' end);
  end if;

  -- Usuário com erros demais (protege contra ataque trocando de IP)
  select count(*) into v_fails
  from nl_private.login_attempts
  where username = v_username and not success
    and coalesce(reason, 'senha_errada') in ('senha_errada', 'usuario_travado', 'usuario_inexistente')
    and created_at > now() - c_window;

  if v_fails < c_max_usr_fails then
    select * into v_user from public.system_users
    where lower(trim(username)) = v_username
    limit 1;
    v_found := found;

    if v_found then
      select password_hash into v_hash from nl_private.credentials where user_id = v_user.id;
    end if;

    if v_hash is not null then
      v_ok := extensions.crypt(v_password, v_hash) = v_hash;
    else
      perform extensions.crypt(v_password, extensions.gen_salt('bf', 10));
    end if;
  end if;

  if not v_ok then
    v_fail := nl_private.register_failure(
      v_ip, v_username,
      case when v_fails >= c_max_usr_fails then 'usuario_travado'
           when not v_found then 'usuario_inexistente'
           else 'senha_errada' end,
      p_device, p_latitude, p_longitude, p_accuracy, p_terms);
    if (v_fail->>'blocked')::boolean then
      return jsonb_build_object('ok', false, 'error', 'ip_blocked', 'blocked_until', v_fail->'blocked_until');
    end if;
    return jsonb_build_object('ok', false, 'error', 'invalid', 'attempts_left', v_fail->'attempts_left');
  end if;

  if v_user.active = false then
    perform nl_private.log_attempt(v_ip, v_username, false, 'conta_desativada', p_device,
                                   p_latitude, p_longitude, p_accuracy, p_terms);
    return jsonb_build_object('ok', false, 'error', 'inactive');
  end if;

  -- Sucesso: zera os erros desse IP (o histórico continua guardado) e cria a sessão
  update nl_private.login_attempts set reason = coalesce(reason, 'senha_errada') || '_zerado'
  where ip = v_ip and not success and created_at > now() - c_window
    and coalesce(reason, 'senha_errada') in ('senha_errada', 'sem_localizacao', 'termo_nao_aceito', 'usuario_inexistente', 'usuario_travado');
  perform nl_private.log_attempt(v_ip, v_username, true, 'ok', p_device,
                                 p_latitude, p_longitude, p_accuracy, p_terms);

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

-- ---------------------------------------------------------------------
-- Consultas do admin (só funcionam com sessão de administrador)
-- ---------------------------------------------------------------------
create or replace function public.nl_admin_login_log(p_limit int default 300)
returns setof jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  if not nl_private.session_is_admin() then
    raise exception 'Apenas administradores.' using errcode = '42501';
  end if;
  return query
    select to_jsonb(a)
    from nl_private.login_attempts a
    order by a.created_at desc
    limit least(greatest(coalesce(p_limit, 300), 1), 2000);
end $$;

create or replace function public.nl_admin_ip_blocks()
returns setof jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  if not nl_private.session_is_admin() then
    raise exception 'Apenas administradores.' using errcode = '42501';
  end if;
  return query
    select to_jsonb(b) from nl_private.ip_blocks b
    where b.blocked_until > now()
    order by b.blocked_until desc;
end $$;

create or replace function public.nl_admin_unblock_ip(p_ip text)
returns boolean
language plpgsql security definer set search_path = '' as $$
begin
  if not nl_private.session_is_admin() then
    raise exception 'Apenas administradores.' using errcode = '42501';
  end if;
  delete from nl_private.ip_blocks where ip = p_ip;
  update nl_private.login_attempts set reason = coalesce(reason, 'senha_errada') || '_zerado'
  where ip = p_ip and not success
    and coalesce(reason, 'senha_errada') in ('senha_errada', 'sem_localizacao', 'termo_nao_aceito', 'usuario_inexistente', 'usuario_travado');
  return true;
end $$;

-- ---------------------------------------------------------------------
-- Permissões
-- ---------------------------------------------------------------------
revoke all on function public.nl_login(text, text, jsonb, double precision, double precision, double precision, text) from public;
revoke all on function public.nl_admin_login_log(int)  from public;
revoke all on function public.nl_admin_ip_blocks()     from public;
revoke all on function public.nl_admin_unblock_ip(text) from public;
grant execute on function public.nl_login(text, text, jsonb, double precision, double precision, double precision, text) to anon, authenticated;
grant execute on function public.nl_admin_login_log(int)   to anon, authenticated;
grant execute on function public.nl_admin_ip_blocks()      to anon, authenticated;
grant execute on function public.nl_admin_unblock_ip(text) to anon, authenticated;

revoke all on all functions in schema nl_private from public, anon, authenticated;
grant execute on function nl_private.request_headers()    to anon, authenticated;
grant execute on function nl_private.session_token_hash() to anon, authenticated;
grant execute on function nl_private.session_user_id()    to anon, authenticated;
grant execute on function nl_private.session_role()       to anon, authenticated;
grant execute on function nl_private.session_is_admin()   to anon, authenticated;

select 'Registro de tentativas ativado' as status,
       (select count(*) from nl_private.login_attempts) as tentativas_guardadas;
