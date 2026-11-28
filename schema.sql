-- =====================================================================
-- Space KO Pool v0.7 - installation simplifiée (appairage de l'agent, pseudos détectés automatiquement)
-- Supabase > SQL Editor > New query : coller ce fichier et cliquer Run (une seule fois).
--
-- Principe : chaque joueur installe l'agent une fois ; ses KO sont stockés une seule fois.
-- Il peut appartenir à plusieurs groupes privés (5 à 30 amis), chacun avec ses règles.
-- Le logiciel calcule et suit les règlements ; il ne touche jamais l'argent.
-- Toutes les tables sont fermées : accès uniquement via les fonctions, avec un jeton.
-- =====================================================================

create schema if not exists extensions;
create extension if not exists pgcrypto with schema extensions;

-- ---------------------------------------------------------------- tables
create table if not exists settings (key text primary key, value text not null);
insert into settings values ('salt', encode(extensions.gen_random_bytes(16), 'hex')) on conflict do nothing;

create table if not exists players (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  token_hash text not null unique,
  cgu_version text,                    -- version des conditions d'utilisation acceptées
  cgu_accepted_at timestamptz,
  created_at timestamptz not null default now()
);
alter table players add column if not exists cgu_version text;
alter table players add column if not exists cgu_accepted_at timestamptz;
insert into settings values ('cgu_version', '2026-11-28') on conflict (key) do update set value = excluded.value;

-- Revendications de pseudos : plusieurs comptes peuvent revendiquer le même pseudo.
-- Propriétaire (fonction _owner) : le compte vérifié par un témoin ; à défaut, le seul compte vérifié.
create table if not exists pseudos (
  pseudo text not null,
  player_id uuid not null references players(id) on delete cascade,
  created_at timestamptz not null default now(),
  verified_at timestamptz,          -- l'agent du joueur a des historiques où ce pseudo reçoit ses cartes
  witness_at timestamptz,           -- confirmé par l'agent d'un autre membre assis à la même table
  primary key (pseudo, player_id)
);

-- Jetons des agents (un par PC appairé) : distincts du jeton du compte, révocables
create table if not exists agent_tokens (
  token_hash text primary key,
  player_id uuid not null references players(id) on delete cascade,
  host text,
  created_at timestamptz not null default now()
);

-- Codes d'appairage à usage unique (24 h) : mis dans le nom de l'installateur téléchargé
create table if not exists pairing_codes (
  code text primary key,
  player_id uuid not null references players(id) on delete cascade,
  created_at timestamptz not null default now(),
  expires_at timestamptz not null default now() + interval '24 hours',
  used_at timestamptz
);

-- Observations de mains où des pseudos de membres sont assis (preuves pour la vérification par témoin)
create table if not exists hand_obs (
  reporter_id uuid not null references players(id) on delete cascade,
  hand_id text not null,
  tid text not null,
  hero text not null,
  seen text[] not null,
  hand_ts timestamptz,
  primary key (reporter_id, hand_id)
);
create index if not exists hand_obs_hand on hand_obs(hand_id);

create table if not exists groups (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  invite_code text not null unique,
  rule jsonb not null default '{"preset":"equilibre","type":"jackpot","seuil":10,"part":1,"abi":20,"plafond":400,"frequence":"hebdo","delai_h":72,"report_min":10}',
  created_at timestamptz not null default now()
);

create table if not exists group_members (
  group_id uuid not null references groups(id) on delete cascade,
  player_id uuid not null references players(id) on delete cascade,
  role text not null default 'membre' check (role in ('admin', 'membre')),
  joined_at timestamptz not null default now(),
  left_at timestamptz,
  leave_requested_at timestamptz,     -- départ demandé : effectif à la prochaine clôture
  primary key (group_id, player_id)
);
alter table group_members add column if not exists leave_requested_at timestamptz;

-- Petits virements reportés d'une période à l'autre (la somme des reports d'un groupe vaut toujours 0)
create table if not exists group_carry (
  group_id uuid not null references groups(id) on delete cascade,
  player_id uuid not null references players(id) on delete cascade,
  amount numeric not null default 0,
  primary key (group_id, player_id)
);

create table if not exists agents (
  player_id uuid primary key references players(id) on delete cascade,
  last_seen timestamptz not null default now(),
  agent_version text, host text, info jsonb
);

create table if not exists tournaments (
  player_id uuid not null references players(id) on delete cascade,
  tid text not null, pseudo text not null,
  name text, buyin text,
  first_hand_ts timestamptz, last_hand_ts timestamptz,
  hands int default 0, summary_bounty numeric,
  first_seen_at timestamptz not null default now(),
  primary key (player_id, tid, pseudo)
);

create table if not exists kos (
  id bigserial primary key,
  reporter_id uuid not null references players(id) on delete cascade,
  joueur text not null,               -- pseudo de l'éliminateur
  observed boolean not null,          -- true : KO d'un autre joueur vu à la table du reporter
  tid text not null, hand_id text not null, victim_hash text not null,
  tournoi text, buyin text,
  prime numeric, part numeric, mult numeric, cash numeric, ev numeric, statut text,
  hand_ts timestamptz not null,
  received_at timestamptz not null default now(),
  unique (reporter_id, joueur, tid, hand_id, victim_hash)
);
create index if not exists kos_reporter_ts on kos(reporter_id, hand_ts);

create table if not exists periods (
  id bigserial primary key,
  group_id uuid not null references groups(id) on delete cascade,
  du date not null, au date not null,
  rule jsonb not null,
  resultats jsonb not null,
  reports jsonb,
  closed_at timestamptz not null default now(),
  closed_by uuid references players(id)
);

create table if not exists transfers (
  id bigserial primary key,
  period_id bigint not null references periods(id) on delete cascade,
  group_id uuid not null references groups(id) on delete cascade,
  from_player uuid not null references players(id),
  to_player uuid not null references players(id),
  amount numeric not null,
  paid_at timestamptz,
  confirmed_at timestamptz
);

alter table settings enable row level security;
alter table players enable row level security;
alter table pseudos enable row level security;
alter table hand_obs enable row level security;
alter table agent_tokens enable row level security;
alter table pairing_codes enable row level security;
alter table groups enable row level security;
alter table group_members enable row level security;
alter table agents enable row level security;
alter table tournaments enable row level security;
alter table kos enable row level security;
alter table periods enable row level security;
alter table transfers enable row level security;
alter table group_carry enable row level security;
alter table periods add column if not exists reports jsonb;

-- ---------------------------------------------------------------- outils internes
create or replace function _hash(t text) returns text
language sql immutable set search_path = public, extensions as
$$ select encode(digest(t, 'sha256'), 'hex') $$;

create or replace function _player(p_token text) returns uuid
language plpgsql stable security definer set search_path = public, extensions as $$
declare pid uuid;
begin
  select id into pid from players where token_hash = _hash(p_token);
  if pid is null then select player_id into pid from agent_tokens where token_hash = _hash(p_token); end if;
  if pid is null then raise exception 'jeton invalide'; end if;
  return pid;
end $$;

create or replace function _owner(p_pseudo text) returns uuid
language sql stable security definer set search_path = public as $$
  select coalesce(
    (select player_id from pseudos where pseudo = p_pseudo and witness_at is not null limit 1),
    (select min(player_id::text)::uuid from pseudos where pseudo = p_pseudo and verified_at is not null
       having count(*) = 1))
$$;

-- Vérification par témoin : le revendicateur a cette main avec ce pseudo en « héros » (ses propres cartes),
-- et un AUTRE joueur voit ce pseudo assis à la même main, sans y voir un autre pseudo du revendicateur
-- (on ne peut pas occuper deux sièges). Si un seul revendicateur passe le test, il devient propriétaire
-- et les autres revendications sont supprimées.
create or replace function _resolve_pseudo(p_pseudo text) returns void
language plpgsql security definer set search_path = public as $$
declare winners uuid[];
begin
  if exists(select 1 from pseudos where pseudo = p_pseudo and witness_at is not null) then return; end if;
  select array_agg(distinct c.player_id) into winners
  from pseudos c
  join hand_obs mine on mine.reporter_id = c.player_id and mine.hero = p_pseudo
  join hand_obs w on w.hand_id = mine.hand_id and w.reporter_id <> c.player_id and p_pseudo = any(w.seen)
  where c.pseudo = p_pseudo
    and not exists(select 1 from pseudos o where o.player_id = c.player_id and o.pseudo <> p_pseudo
                   and (o.pseudo = any(w.seen) or o.pseudo = w.hero));
  if coalesce(array_length(winners, 1), 0) = 1 then
    update pseudos set witness_at = now(), verified_at = coalesce(verified_at, now())
      where pseudo = p_pseudo and player_id = winners[1];
    delete from pseudos where pseudo = p_pseudo and player_id <> winners[1];
  end if;
end $$;

create or replace function _role(p_player uuid, p_group uuid) returns text
language sql stable security definer set search_path = public as
$$ select role from group_members where group_id = p_group and player_id = p_player and left_at is null $$;

-- minuit (heure de Paris) du jour en cours : rien d'après n'est jamais montré
create or replace function _cutoff() returns timestamptz
language sql stable as
$$ select date_trunc('day', now() at time zone 'Europe/Paris') at time zone 'Europe/Paris' $$;

create or replace function _ts(d date) returns timestamptz
language sql immutable as $$ select d::timestamp at time zone 'Europe/Paris' $$;

-- Les KO d'un nouveau membre ne comptent qu'à partir du lendemain de son arrivée
create or replace function _next_day() returns timestamptz
language sql stable as $$ select _ts((now() at time zone 'Europe/Paris')::date + 1) $$;

-- Réglages prêts à l'emploi. Plafond par KO = 20 x buy-in moyen du groupe.
drop function if exists _preset(text, numeric);
create or replace function _preset(p_preset text, p_abi numeric, p_sans_plafond boolean default false) returns jsonb
language plpgsql immutable as $$
declare base jsonb; cap numeric := case when p_abi > 0 and not coalesce(p_sans_plafond, false) then round(20 * p_abi) end;
begin
  base := jsonb_build_object('preset', p_preset, 'abi', p_abi, 'plafond', cap, 'sans_plafond', coalesce(p_sans_plafond, false),
                             'frequence', 'hebdo', 'delai_h', 72, 'report_min', 10);
  return base || case coalesce(p_preset, 'equilibre')
    when 'equilibre' then '{"type":"jackpot","seuil":10,"part":1}'::jsonb
    when 'leger'     then '{"type":"jackpot","seuil":100,"part":0.5}'::jsonb
    when 'lissage'   then '{"type":"swap","seuil":10,"part":1}'::jsonb
    else null end;
end $$;

-- Calcul du pool d'un groupe sur [d0, d1[ selon sa règle.
-- jackpot : chacun verse `part` x cash de ses KO >= seuil (plafonné par KO), redistribué au prorata de l'EV.
-- swap    : chacun reçoit son EV + sa part de l'écart total ; le cash au-delà de EV + plafond par KO reste au joueur.
drop function if exists _calc(uuid, timestamptz, timestamptz, jsonb);
create or replace function _calc(p_group uuid, d0 timestamptz, d1 timestamptz, p_rule jsonb default null)
returns table(player_id uuid, name text, role text, kos int, non_resolus int, en_attente int, cash numeric, ev numeric,
              n_hits int, base_pool numeric, verse numeric, recu numeric, net numeric)
language sql stable security definer set search_path = public as $$
with r as (
  select coalesce(p_rule, g.rule) as rule from groups g where g.id = p_group
), p as (
  select rule->>'type' as typ,
         coalesce((rule->>'seuil')::numeric, 10) as seuil,
         coalesce((rule->>'part')::numeric, 1) as part,
         nullif(rule->>'plafond', '')::numeric as plafond
  from r
), m as (
  select gm.player_id, pl.name, gm.role, gm.joined_at, coalesce(gm.left_at, 'infinity') as left_at
  from group_members gm join players pl on pl.id = gm.player_id
  where gm.group_id = p_group and gm.joined_at < d1 and coalesce(gm.left_at, 'infinity') > d0
), s as (
  select m.player_id, m.name, m.role,
    count(k.mult)::int as kos,
    (count(k.id) - count(k.mult))::int as non_resolus,
    (select count(*) from kos x where x.reporter_id = m.player_id and not x.observed
       and x.hand_ts >= greatest(d0, m.joined_at) and x.hand_ts < least(d1, m.left_at)
       and _owner(x.joueur) is distinct from m.player_id)::int as en_attente,
    coalesce(sum(k.cash), 0) as cash,
    coalesce(sum(k.ev) filter (where k.mult is not null), 0) as ev,
    count(k.mult) filter (where k.mult >= p.seuil)::int as n_hits,
    coalesce(sum(least(k.cash, coalesce(p.plafond, k.cash))) filter (where k.mult >= p.seuil), 0) as hits_cash,
    coalesce(sum(least(k.cash, k.ev + coalesce(p.plafond, k.cash))), 0) as eff_cash
  from m cross join p
  left join kos k on k.reporter_id = m.player_id and not k.observed
                 and k.hand_ts >= greatest(d0, m.joined_at) and k.hand_ts < least(d1, m.left_at)
                 and _owner(k.joueur) = m.player_id
  group by m.player_id, m.name, m.role, m.joined_at, m.left_at
), t as (
  select sum(ev) as tev, sum(hits_cash) as thits, sum(eff_cash) as teff from s
)
select s.player_id, s.name, s.role, s.kos, s.non_resolus, s.en_attente, round(s.cash, 2), round(s.ev, 2), s.n_hits,
  round(case when p.typ = 'swap' then s.eff_cash else p.part * s.hits_cash end, 2),
  round(v.verse, 2), round(v.recu, 2), round(v.recu - v.verse, 2)
from s cross join t cross join p
cross join lateral (
  select
    case when p.typ = 'swap' then s.eff_cash else p.part * s.hits_cash end as verse,
    case when coalesce(t.tev, 0) = 0 then 0
         when p.typ = 'swap' then s.ev + (t.teff - t.tev) * s.ev / t.tev
         else p.part * t.thits * s.ev / t.tev end as recu
) v
$$;

-- Virements minimaux à partir des soldes nets
create or replace function _settle(p_nets jsonb) returns jsonb
language plpgsql immutable as $$
declare
  pay jsonb := (select coalesce(jsonb_agg(x order by (x->>'v')::numeric), '[]') from jsonb_array_elements(p_nets) x where (x->>'v')::numeric < -0.005);
  rec jsonb := (select coalesce(jsonb_agg(x order by (x->>'v')::numeric desc), '[]') from jsonb_array_elements(p_nets) x where (x->>'v')::numeric > 0.005);
  i int := 0; j int := 0; a numeric; pv numeric; rv numeric; out jsonb := '[]';
begin
  if jsonb_array_length(pay) = 0 or jsonb_array_length(rec) = 0 then return out; end if;
  pv := -(pay->0->>'v')::numeric; rv := (rec->0->>'v')::numeric;
  while i < jsonb_array_length(pay) and j < jsonb_array_length(rec) loop
    a := least(pv, rv);
    if round(a, 2) > 0 then
      out := out || jsonb_build_object('de', pay->i->>'id', 'vers', rec->j->>'id', 'montant', round(a, 2));
    end if;
    pv := pv - a; rv := rv - a;
    if pv < 0.005 then i := i + 1; if i < jsonb_array_length(pay) then pv := -(pay->i->>'v')::numeric; end if; end if;
    if rv < 0.005 then j := j + 1; if j < jsonb_array_length(rec) then rv := (rec->j->>'v')::numeric; end if; end if;
  end loop;
  return out;
end $$;

-- ---------------------------------------------------------------- compte et groupes
-- Créer son compte (avec ou sans code d'invitation). Renvoie le jeton personnel : à garder.
drop function if exists register(text, text[], text);
create or replace function register(p_name text, p_pseudos text[], p_invite text default null, p_cgu text default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare tok text := encode(gen_random_bytes(24), 'hex'); pid uuid; gid uuid; ps text;
begin
  if p_cgu is distinct from (select value from settings where key = 'cgu_version') then
    raise exception 'il faut accepter les conditions d''utilisation (version %)', (select value from settings where key = 'cgu_version');
  end if;
  if length(trim(coalesce(p_name, ''))) < 2 then raise exception 'nom trop court'; end if;
  if p_invite is not null and p_invite <> '' then
    select id into gid from groups where invite_code = upper(trim(p_invite));
    if gid is null then raise exception 'code d''invitation inconnu'; end if;
  end if;
  foreach ps in array coalesce(p_pseudos, '{}') loop
    if exists(select 1 from pseudos where pseudo = trim(ps) and witness_at is not null) then
      raise exception 'le pseudo % appartient déjà à un joueur confirmé par témoin', trim(ps);
    end if;
  end loop;
  insert into players(name, token_hash, cgu_version, cgu_accepted_at) values (trim(p_name), _hash(tok), p_cgu, now())
    returning id into pid;
  insert into pseudos(pseudo, player_id) select distinct trim(x), pid from unnest(coalesce(p_pseudos, '{}')) x where trim(x) <> '';
  if gid is not null then insert into group_members(group_id, player_id, joined_at) values (gid, pid, _next_day()); end if;
  return jsonb_build_object('jeton', tok, 'groupe', (select name from groups where id = gid));
end $$;

-- Revendication automatique d'un pseudo détecté par l'agent (sauf s'il appartient déjà à un autre, confirmé par témoin)
create or replace function _auto_claim(p_player uuid, p_pseudo text) returns boolean
language plpgsql security definer set search_path = public as $$
begin
  if p_pseudo is null or length(trim(p_pseudo)) = 0 then return false; end if;
  if exists(select 1 from pseudos where pseudo = p_pseudo and witness_at is not null and player_id <> p_player) then
    return false;
  end if;
  insert into pseudos(pseudo, player_id) values (p_pseudo, p_player) on conflict do nothing;
  return true;
end $$;

-- Code d'appairage pour installer l'agent (6 caractères sans ambiguïté, valable 24 h)
create or replace function create_pairing(p_token text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare pid uuid := _player(p_token); c text; alphabet text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789'; b bytea; i int;
begin
  loop
    b := gen_random_bytes(6); c := '';
    for i in 0..5 loop c := c || substr(alphabet, (get_byte(b, i) % 32) + 1, 1); end loop;
    exit when not exists(select 1 from pairing_codes where code = c);
  end loop;
  delete from pairing_codes where player_id = pid and used_at is null;   -- un seul code actif par joueur
  insert into pairing_codes(code, player_id) values (c, pid);
  return jsonb_build_object('code', c, 'expire', now() + interval '24 hours');
end $$;

-- Appelé par l'agent au premier lancement : échange le code contre un jeton d'agent
create or replace function pair(p_code text, p_host text default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare pc record; tok text := encode(gen_random_bytes(24), 'hex');
begin
  select * into pc from pairing_codes where code = upper(trim(p_code));
  if pc is null or pc.used_at is not null or pc.expires_at < now() then
    raise exception 'code d''installation invalide ou expiré : génère-en un nouveau dans l''application';
  end if;
  update pairing_codes set used_at = now() where code = pc.code;
  insert into agent_tokens(token_hash, player_id, host) values (_hash(tok), pc.player_id, p_host);
  return jsonb_build_object('jeton', tok, 'joueur', (select name from players where id = pc.player_id));
end $$;

create or replace function add_pseudo(p_token text, p_pseudo text) returns void
language plpgsql security definer set search_path = public as $$
declare pid uuid := _player(p_token);
begin
  if length(trim(coalesce(p_pseudo, ''))) = 0 then raise exception 'pseudo vide'; end if;
  if exists(select 1 from pseudos where pseudo = trim(p_pseudo) and witness_at is not null and player_id <> pid) then
    raise exception 'le pseudo % appartient déjà à un joueur confirmé par témoin', trim(p_pseudo);
  end if;
  insert into pseudos(pseudo, player_id) values (trim(p_pseudo), pid) on conflict do nothing;
end $$;

drop function if exists create_group(text, text, jsonb);
drop function if exists create_group(text, text, text, numeric);
create or replace function create_group(p_token text, p_name text, p_preset text default 'equilibre', p_abi numeric default 20,
                                        p_sans_plafond boolean default false)
returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare pid uuid := _player(p_token); gid uuid; code text; r jsonb := _preset(p_preset, p_abi, p_sans_plafond);
begin
  if r is null then raise exception 'réglage inconnu'; end if;
  if length(trim(coalesce(p_name, ''))) < 2 then raise exception 'nom de groupe trop court'; end if;
  code := upper(substr(encode(gen_random_bytes(6), 'hex'), 1, 8));
  insert into groups(name, invite_code, rule) values (trim(p_name), code, r) returning id into gid;
  insert into group_members(group_id, player_id, role, joined_at) values (gid, pid, 'admin', _next_day());
  return jsonb_build_object('id', gid, 'invitation', code);
end $$;

create or replace function join_group(p_token text, p_invite text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare pid uuid := _player(p_token); gid uuid;
begin
  select id into gid from groups where invite_code = upper(trim(p_invite));
  if gid is null then raise exception 'code d''invitation inconnu'; end if;
  insert into group_members(group_id, player_id, joined_at) values (gid, pid, _next_day())
    on conflict (group_id, player_id) do update set
      leave_requested_at = null,
      joined_at = case when group_members.left_at is null then group_members.joined_at else _next_day() end,
      left_at = null;
  return jsonb_build_object('id', gid, 'nom', (select name from groups where id = gid));
end $$;

create or replace function leave_group(p_token text, p_group uuid) returns void
language sql security definer set search_path = public as $$
  update group_members set leave_requested_at = coalesce(leave_requested_at, now())
  where group_id = p_group and player_id = _player(p_token) and left_at is null
$$;

-- Actions d'admin
create or replace function admin_group(p_token text, p_group uuid, p_action text, p_value jsonb default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare pid uuid := _player(p_token);
begin
  if _role(pid, p_group) is distinct from 'admin' then raise exception 'réservé à l''admin du groupe'; end if;
  case p_action
  when 'regle' then
    if p_value->>'type' not in ('jackpot', 'swap') then raise exception 'règle inconnue'; end if;
    update groups set rule = rule || p_value || jsonb_build_object('preset', 'perso',
                              'sans_plafond', nullif(p_value->>'plafond', '') is null) where id = p_group;
  when 'nouveau_code' then
    update groups set invite_code = upper(substr(encode(gen_random_bytes(6), 'hex'), 1, 8)) where id = p_group;
  when 'retirer' then
    update group_members set leave_requested_at = coalesce(leave_requested_at, now())
    where group_id = p_group and player_id = (p_value->>'joueur')::uuid and left_at is null;
  when 'preset' then
    if _preset(p_value->>'preset', (p_value->>'abi')::numeric) is null then raise exception 'réglage inconnu'; end if;
    update groups set rule = _preset(p_value->>'preset', (p_value->>'abi')::numeric,
                                     coalesce((p_value->>'sans_plafond')::boolean, false)) where id = p_group;
  when 'admin' then
    update group_members set role = 'admin' where group_id = p_group and player_id = (p_value->>'joueur')::uuid;
  else raise exception 'action inconnue';
  end case;
  return jsonb_build_object('ok', true);
end $$;

create or replace function cgu_version() returns text
language sql stable security definer set search_path = public as $$ select value from settings where key = 'cgu_version' $$;

create or replace function my_groups(p_token text) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'joueur', (select name from players where id = _player(p_token)),
    'pseudos', (select coalesce(jsonb_agg(jsonb_build_object('pseudo', c.pseudo, 'verifie', c.verified_at is not null,
                   'temoin', c.witness_at is not null, 'proprietaire', coalesce(_owner(c.pseudo) = c.player_id, false),
                   'conteste', exists(select 1 from pseudos o where o.pseudo = c.pseudo and o.player_id <> c.player_id))
                   order by c.pseudo), '[]')
                from pseudos c where c.player_id = _player(p_token)),
    'agent_vu', (select last_seen from agents where player_id = _player(p_token)),
    'groupes', (select coalesce(jsonb_agg(jsonb_build_object('id', g.id, 'nom', g.name, 'role', gm.role,
                   'membres', (select count(*) from group_members x where x.group_id = g.id and x.left_at is null),
                   'depart_demande', gm.leave_requested_at is not null)
                   order by g.name), '[]')
                from group_members gm join groups g on g.id = gm.group_id
                where gm.player_id = _player(p_token) and gm.left_at is null))
$$;

-- ---------------------------------------------------------------- API agent
create or replace function pool_config(p_token text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare pid uuid := _player(p_token);
begin
  return jsonb_build_object(
    'pool_id', 'multi-groupes',
    'salt', (select value from settings where key = 'salt'),
    'membre', (select name from players where id = pid),
    'mes_pseudos', (select coalesce(jsonb_agg(pseudo), '[]') from pseudos where player_id = pid),
    -- pseudos à observer : ceux de tous les joueurs qui partagent un groupe avec moi
    'pseudos', (select coalesce(jsonb_agg(distinct ps.pseudo), '[]')
                from group_members me
                join group_members co on co.group_id = me.group_id and co.left_at is null
                join pseudos ps on ps.player_id = co.player_id
                where me.player_id = pid and me.left_at is null));
end $$;

create or replace function ingest(p_token text, p_events jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare pid uuid := _player(p_token); e jsonb; n_ko int := 0; n_t int := 0; n_rej int := 0; mine boolean;
begin
  insert into agents(player_id, last_seen) values (pid, now())
    on conflict (player_id) do update set last_seen = now();
  for e in select * from jsonb_array_elements(p_events) loop
    case e->>'type'
    when 'hello' then
      update agents set agent_version = e->>'version', host = e->>'host', info = e->'info' where player_id = pid;
      perform _auto_claim(pid, x) from jsonb_array_elements_text(coalesce(e->'info'->'comptes', '[]')) x;
    when 'tournament' then
      if not _auto_claim(pid, e->>'pseudo') then
        n_rej := n_rej + 1; continue;
      end if;
      update pseudos set verified_at = coalesce(verified_at, now()) where pseudo = e->>'pseudo' and player_id = pid;
      insert into tournaments(player_id, tid, pseudo, name, buyin, first_hand_ts, last_hand_ts, hands)
      values (pid, e->>'tid', e->>'pseudo', e->>'name', e->>'buyin',
              (e->>'first_hand_ts')::timestamptz, (e->>'last_hand_ts')::timestamptz, coalesce((e->>'hands')::int, 0))
      on conflict (player_id, tid, pseudo) do update set
        last_hand_ts = greatest(tournaments.last_hand_ts, excluded.last_hand_ts),
        hands = greatest(tournaments.hands, excluded.hands);
      n_t := n_t + 1;
    when 'hand_obs' then
      insert into hand_obs(reporter_id, hand_id, tid, hero, seen, hand_ts)
      values (pid, e->>'main', e->>'tid', e->>'hero',
              array(select jsonb_array_elements_text(coalesce(e->'seen', '[]'))), (e->>'ts')::timestamptz)
      on conflict (reporter_id, hand_id) do nothing;
      if found then
        perform _resolve_pseudo(e->>'hero');
        perform _resolve_pseudo(x) from jsonb_array_elements_text(coalesce(e->'seen', '[]')) x;
      end if;
    when 'summary' then
      update tournaments set summary_bounty = (e->>'bounty')::numeric
      where player_id = pid and tid = e->>'tid' and pseudo = e->>'pseudo';
    when 'ko' then
      mine := exists(select 1 from pseudos where pseudo = e->>'joueur' and player_id = pid);
      if not mine and not exists(
          select 1 from pseudos ps
          join group_members co on co.player_id = ps.player_id and co.left_at is null
          join group_members me on me.group_id = co.group_id and me.player_id = pid and me.left_at is null
          where ps.pseudo = e->>'joueur') then
        n_rej := n_rej + 1; continue;
      end if;
      insert into kos(reporter_id, joueur, observed, tid, hand_id, victim_hash, tournoi, buyin,
                      prime, part, mult, cash, ev, statut, hand_ts)
      values (pid, e->>'joueur', not mine, e->>'tid', e->>'main', e->>'victim', e->>'tournoi', e->>'buyin',
              (e->>'prime')::numeric, (e->>'part')::numeric, (e->>'mult')::numeric, (e->>'cash')::numeric,
              (e->>'ev')::numeric, e->>'statut', (e->>'ts')::timestamptz)
      on conflict (reporter_id, joueur, tid, hand_id, victim_hash) do update set
        mult = coalesce(kos.mult, excluded.mult), cash = coalesce(kos.cash, excluded.cash),
        statut = case when kos.mult is null then excluded.statut else kos.statut end;
      n_ko := n_ko + 1;
    else
      n_rej := n_rej + 1;
    end case;
  end loop;
  return jsonb_build_object('ok', true, 'kos', n_ko, 'tournois', n_t, 'rejetes', n_rej);
end $$;

-- ---------------------------------------------------------------- vue d'un groupe (tous les membres la voient)
create or replace function group_report(p_token text, p_group uuid, p_du date, p_au date) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare pid uuid := _player(p_token); myrole text := _role(pid, p_group); d0 timestamptz; d1 timestamptz;
begin
  if myrole is null then raise exception 'tu ne fais pas partie de ce groupe'; end if;
  d0 := coalesce(_ts(p_du), '-infinity');
  d1 := least(coalesce(_ts(p_au + 1), 'infinity'), _cutoff());
  return jsonb_build_object(
    'groupe', (select jsonb_build_object('id', id, 'nom', name, 'regle', rule,
                 'invitation', case when myrole = 'admin' then invite_code end) from groups where id = p_group),
    'mon_role', myrole, 'moi', pid,
    'jusqu_au', d1,
    'membres', (select coalesce(jsonb_agg(row_to_json(c) order by c.name), '[]') from (
        select c.*, a.last_seen as agent_vu,
          (select amount from group_carry gc where gc.group_id = p_group and gc.player_id = c.player_id) as report,
          (select leave_requested_at is not null from group_members x where x.group_id = p_group and x.player_id = c.player_id) as depart_demande,
          (select coalesce(jsonb_agg(jsonb_build_object('pseudo', ps.pseudo, 'verifie', ps.verified_at is not null,
                   'temoin', ps.witness_at is not null, 'proprietaire', coalesce(_owner(ps.pseudo) = ps.player_id, false)) order by ps.pseudo), '[]')
             from pseudos ps where ps.player_id = c.player_id) as pseudos,
          (select count(*) from kos k where k.reporter_id = c.player_id and not k.observed
             and k.hand_ts >= d0 and k.hand_ts < d1 and k.received_at - k.hand_ts > interval '30 minutes') as envois_tardifs,
          (select jsonb_build_object('dus', count(*), 'payes', count(paid_at), 'confirmes', count(confirmed_at),
                  'en_retard', count(*) filter (where paid_at is null and now() > p.closed_at
                     + make_interval(hours => coalesce((p.rule->>'delai_h')::int, 72)))
                     + count(*) filter (where paid_at > p.closed_at + make_interval(hours => coalesce((p.rule->>'delai_h')::int, 72))),
                  'delai_h', round(avg(extract(epoch from paid_at - p.closed_at) / 3600)::numeric, 1))
             from transfers t join periods p on p.id = t.period_id
             where t.from_player = c.player_id and t.group_id = p_group) as fiabilite
        from _calc(p_group, d0, d1) c left join agents a on a.player_id = c.player_id) c),
    'verifications', (select coalesce(jsonb_agg(row_to_json(v) order by v.hand_ts desc), '[]') from (
        select o.name as membre, w.joueur as pseudo, r.name as vu_par, w.tournoi, w.hand_id as main,
               w.mult as mult_observe, d.mult as mult_declare, w.hand_ts,
               case
                 when not exists(select 1 from tournaments t where t.player_id = o.id and t.tid = w.tid) then 'TOURNOI NON SUIVI'
                 when d.id is null then 'NON DÉCLARÉ'
                 when w.mult is not null and d.mult is not null and w.mult <> d.mult then 'INCOHÉRENT'
                 else 'confirmé' end as statut
        from kos w
        join players o on o.id = _owner(w.joueur)
        join group_members go on go.group_id = p_group and go.player_id = o.id
        join group_members gr on gr.group_id = p_group and gr.player_id = w.reporter_id
        join players r on r.id = w.reporter_id
        left join kos d on d.reporter_id = o.id and not d.observed and d.joueur = w.joueur
                       and d.tid = w.tid and d.hand_id = w.hand_id and d.victim_hash = w.victim_hash
        where w.observed and w.hand_ts >= d0 and w.hand_ts < d1
          and w.hand_ts >= go.joined_at and w.hand_ts < coalesce(go.left_at, 'infinity')) v),
    'periodes', (select coalesce(jsonb_agg(jsonb_build_object(
        'id', p.id, 'du', p.du, 'au', p.au, 'regle', p.rule, 'cloture_le', p.closed_at, 'reports', p.reports,
        'virements', (select coalesce(jsonb_agg(jsonb_build_object('id', t.id, 'de', f.name, 'de_id', t.from_player,
                        'vers', v.name, 'vers_id', t.to_player, 'montant', t.amount,
                        'paye_le', t.paid_at, 'confirme_le', t.confirmed_at,
                        'limite', p.closed_at + make_interval(hours => coalesce((p.rule->>'delai_h')::int, 72)),
                        'en_retard', t.paid_at is null and now() > p.closed_at + make_interval(hours => coalesce((p.rule->>'delai_h')::int, 72)))
                        order by t.amount desc), '[]')
                      from transfers t join players f on f.id = t.from_player join players v on v.id = t.to_player
                      where t.period_id = p.id)) order by p.au desc), '[]')
      from periods p where p.group_id = p_group));
end $$;

-- Clôture d'une période par l'admin : calcul figé, report des petits montants, virements, départs effectifs
create or replace function close_period(p_token text, p_group uuid, p_du date, p_au date) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  pid uuid := _player(p_token); res jsonb; nets jsonb; per bigint; v jsonb; rule jsonb; mini numeric;
  carry jsonb := '{}'; forced uuid[]; n int := 0; de text; vers text; amt numeric;
begin
  if _role(pid, p_group) is distinct from 'admin' then raise exception 'réservé à l''admin du groupe'; end if;
  if p_du is null or p_au is null or p_au < p_du then raise exception 'période invalide'; end if;
  if _ts(p_au + 1) > _cutoff() then raise exception 'on ne peut clôturer que des journées terminées (au plus tard hier)'; end if;
  if exists(select 1 from periods where group_id = p_group and du <= p_au and au >= p_du) then
    raise exception 'cette période chevauche une période déjà clôturée';
  end if;
  select g.rule into rule from groups g where g.id = p_group;
  mini := coalesce((rule->>'report_min')::numeric, 0);
  select array_agg(player_id) into forced from group_members
    where group_id = p_group and left_at is null and leave_requested_at is not null;

  select coalesce(jsonb_agg(row_to_json(c)), '[]') into res from _calc(p_group, _ts(p_du), _ts(p_au + 1)) c;
  -- solde de la période + report de la période précédente
  select coalesce(jsonb_object_agg(player_id::text, amount), '{}') into carry from group_carry where group_id = p_group;
  select coalesce(jsonb_agg(jsonb_build_object('id', x->>'player_id',
           'v', (x->>'net')::numeric + coalesce((carry->>(x->>'player_id'))::numeric, 0))), '[]')
    into nets from jsonb_array_elements(res) x;

  insert into periods(group_id, du, au, rule, resultats, closed_by) values (p_group, p_du, p_au, rule, res, pid)
    returning id into per;
  carry := '{}';
  for v in select * from jsonb_array_elements(_settle(nets)) loop
    de := v->>'de'; vers := v->>'vers'; amt := (v->>'montant')::numeric;
    if amt < mini and not (de::uuid = any(coalesce(forced, '{}')) or vers::uuid = any(coalesce(forced, '{}'))) then
      -- petit montant : reporté sur la période suivante
      carry := jsonb_set(carry, array[de], to_jsonb(coalesce((carry->>de)::numeric, 0) - amt));
      carry := jsonb_set(carry, array[vers], to_jsonb(coalesce((carry->>vers)::numeric, 0) + amt));
    else
      insert into transfers(period_id, group_id, from_player, to_player, amount) values (per, p_group, de::uuid, vers::uuid, amt);
      n := n + 1;
    end if;
  end loop;
  delete from group_carry where group_id = p_group;
  insert into group_carry(group_id, player_id, amount)
    select p_group, key::uuid, value::numeric from jsonb_each_text(carry) where abs(value::numeric) >= 0.005;
  update periods set reports = carry where id = per;
  -- départs demandés : effectifs à la fin de la période clôturée
  update group_members set left_at = greatest(_ts(p_au + 1), joined_at)
    where group_id = p_group and left_at is null and leave_requested_at is not null;
  return jsonb_build_object('periode', per, 'virements', n,
                            'reportes', (select count(*) from jsonb_object_keys(carry)) / 2);
end $$;

create or replace function mark_transfer(p_token text, p_transfer bigint, p_action text) returns void
language plpgsql security definer set search_path = public as $$
declare pid uuid := _player(p_token);
begin
  if p_action = 'paye' then
    update transfers set paid_at = coalesce(paid_at, now()) where id = p_transfer and from_player = pid;
  elsif p_action = 'recu' then
    update transfers set confirmed_at = coalesce(confirmed_at, now()), paid_at = coalesce(paid_at, now())
    where id = p_transfer and to_player = pid;
  else raise exception 'action inconnue'; end if;
  if not found then raise exception 'virement introuvable ou ne te concernant pas'; end if;
end $$;

-- ---------------------------------------------------------------- droits
-- nécessaire pour appeler les fonctions via l'API (sans danger : les tables restent fermées)
grant usage on schema public to anon, authenticated;
revoke all on all tables in schema public from anon, authenticated;
revoke execute on all functions in schema public from public, anon, authenticated;
grant execute on function register(text, text[], text, text), cgu_version(), add_pseudo(text, text),
  create_pairing(text), pair(text, text),
  create_group(text, text, text, numeric, boolean),
  join_group(text, text), leave_group(text, uuid), admin_group(text, uuid, text, jsonb), my_groups(text),
  pool_config(text), ingest(text, jsonb), group_report(text, uuid, date, date),
  close_period(text, uuid, date, date), mark_transfer(text, bigint, text) to anon, authenticated;
