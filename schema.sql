-- =====================================================================
-- Space KO Pool v0.9.3 - bilan de l'historique (relecture par l'agent, ou import des fichiers depuis le site)
--                      + v0.8 : e-mails (récupération de compte par lien, bienvenue, consentement newsletter)
--                      + v0.7 : installation simplifiée (appairage de l'agent, pseudos détectés automatiquement)
-- Supabase > SQL Editor > New query : coller ce fichier et cliquer Run (une seule fois).
--
-- Principe : chaque joueur installe l'agent une fois ; ses KO sont stockés une seule fois.
-- Il peut appartenir à plusieurs groupes privés (5 à 30 amis), chacun avec ses règles.
-- Le logiciel calcule et suit les règlements ; il ne touche jamais l'argent.
-- Toutes les tables sont fermées : accès uniquement via les fonctions, avec un jeton.
-- =====================================================================

create schema if not exists extensions;
create extension if not exists pgcrypto with schema extensions;
-- pg_net : envoi des e-mails depuis la base (fourni par Supabase ; ignoré ailleurs)
do $$ begin create extension if not exists pg_net; exception when others then raise notice 'pg_net indisponible : e-mails désactivés'; end $$;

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
insert into settings values ('cgu_version', '2026-11-30') on conflict (key) do update set value = excluded.value;
-- e-mail : obligatoire à l'inscription (v0.8), jamais visible des autres membres
alter table players add column if not exists email text;
alter table players add column if not exists email_verified_at timestamptz;      -- a cliqué un lien reçu
alter table players add column if not exists newsletter boolean not null default false;
alter table players add column if not exists newsletter_at timestamptz;          -- date du consentement (preuve RGPD)
create unique index if not exists players_email_key on players (lower(email)) where email is not null;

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
-- Envoi d'e-mails (v0.8) : clé du prestataire, jamais lisible via l'API
create table if not exists secrets (key text primary key, value text not null);
-- Liens de connexion envoyés par e-mail (30 min, usage unique)
create table if not exists login_codes (
  code_hash text primary key,
  player_id uuid not null references players(id) on delete cascade,
  created_at timestamptz not null default now(),
  expires_at timestamptz not null default now() + interval '30 minutes',
  used_at timestamptz
);
-- Journal des e-mails (limite d'envoi, suivi)
create table if not exists mail_log (
  id bigserial primary key,
  player_id uuid references players(id) on delete cascade,
  kind text not null, to_email text not null, statut text not null,
  request_id bigint, created_at timestamptz not null default now()
);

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
-- v0.9 : bilan de l'historique
alter table kos add column if not exists hist boolean not null default false;   -- envoyé par la relecture de l'historique
-- v0.9.3 : importé depuis le site (fichiers déposés par le joueur) : bilan personnel uniquement, jamais dans les règlements
alter table kos add column if not exists web boolean not null default false;
alter table players add column if not exists backfill_requested_at timestamptz;
alter table players add column if not exists backfill jsonb;                       -- avancement envoyé par l'agent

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
alter table secrets enable row level security;
alter table login_codes enable row level security;
alter table mail_log enable row level security;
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

-- Réglages prêts à l'emploi. Plafond par KO = 100 x buy-in moyen du groupe (v0.8.1, avant : 20 x).
drop function if exists _preset(text, numeric);
create or replace function _preset(p_preset text, p_abi numeric, p_sans_plafond boolean default false) returns jsonb
language plpgsql immutable as $$
declare base jsonb; cap numeric := case when p_abi > 0 and not coalesce(p_sans_plafond, false) then round(100 * p_abi) end;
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
    (select count(*) from kos x where x.reporter_id = m.player_id and not x.observed and not x.web
       and x.hand_ts >= greatest(d0, m.joined_at) and x.hand_ts < least(d1, m.left_at)
       and _owner(x.joueur) is distinct from m.player_id)::int as en_attente,
    coalesce(sum(k.cash), 0) as cash,
    coalesce(sum(k.ev) filter (where k.mult is not null), 0) as ev,
    count(k.mult) filter (where k.mult >= p.seuil)::int as n_hits,
    coalesce(sum(least(k.cash, coalesce(p.plafond, k.cash))) filter (where k.mult >= p.seuil), 0) as hits_cash,
    coalesce(sum(least(k.cash, k.ev + coalesce(p.plafond, k.cash))), 0) as eff_cash
  from m cross join p
  left join kos k on k.reporter_id = m.player_id and not k.observed and not k.web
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
drop function if exists register(text, text[], text, text);
create or replace function register(p_name text, p_pseudos text[], p_invite text default null, p_cgu text default null,
  p_email text default null, p_newsletter boolean default false) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare tok text := encode(gen_random_bytes(24), 'hex'); pid uuid; gid uuid; ps text; em text := _clean_email(p_email);
begin
  if p_cgu is distinct from (select value from settings where key = 'cgu_version') then
    raise exception 'il faut accepter les conditions d''utilisation (version %)', (select value from settings where key = 'cgu_version');
  end if;
  if length(trim(coalesce(p_name, ''))) < 2 then raise exception 'nom trop court'; end if;
  if em is null then raise exception 'adresse e-mail invalide'; end if;
  if exists(select 1 from players where lower(email) = em) then
    raise exception 'cet e-mail a déjà un compte : utilise « J''ai déjà un compte » pour recevoir un lien de connexion';
  end if;
  if p_invite is not null and p_invite <> '' then
    select id into gid from groups where invite_code = upper(trim(p_invite));
    if gid is null then raise exception 'code d''invitation inconnu'; end if;
  end if;
  foreach ps in array coalesce(p_pseudos, '{}') loop
    if exists(select 1 from pseudos where pseudo = trim(ps) and witness_at is not null) then
      raise exception 'le pseudo % appartient déjà à un joueur confirmé par témoin', trim(ps);
    end if;
  end loop;
  insert into players(name, token_hash, cgu_version, cgu_accepted_at, email, newsletter, newsletter_at)
    values (trim(p_name), _hash(tok), p_cgu, now(), em, coalesce(p_newsletter, false), case when p_newsletter then now() end)
    returning id into pid;
  insert into pseudos(pseudo, player_id) select distinct trim(x), pid from unnest(coalesce(p_pseudos, '{}')) x where trim(x) <> '';
  if gid is not null then insert into group_members(group_id, player_id, joined_at) values (gid, pid, _next_day()); end if;
  perform _mail_welcome(pid);
  return jsonb_build_object('jeton', tok, 'groupe', (select name from groups where id = gid));
end $$;

-- ---------------------------------------------------------------- e-mails (v0.8)
-- Configuration (une fois, dans le SQL Editor) :
--   insert into secrets values ('brevo_key', 'xkeysib-...') on conflict (key) do update set value = excluded.value;
--   insert into settings values ('mail_from', 'contact@...'), ('mail_from_name', 'Space KO Pool'),
--     ('web_url', 'https://....github.io/spaceko-pool') on conflict (key) do update set value = excluded.value;
-- Sans clé, tout fonctionne sauf l'envoi (journalisé « non configuré »).

create or replace function _clean_email(p text) returns text
language sql immutable as $$
  select case when lower(trim(coalesce(p, ''))) ~ '^[a-z0-9._%+''-]+@[a-z0-9.-]+\.[a-z]{2,}$' and length(trim(p)) <= 254
         then lower(trim(p)) end
$$;

create or replace function _esc(p text) returns text
language sql immutable as $$
  select replace(replace(replace(replace(coalesce(p, ''), '&', '&amp;'), '<', '&lt;'), '>', '&gt;'), '"', '&quot;')
$$;

create or replace function _setting(k text) returns text
language sql stable security definer set search_path = public as $$ select value from settings where key = k $$;

create or replace function _mail_html(p_title text, p_body text) returns text
language sql stable security definer set search_path = public as $$
  select '<!doctype html><html><body style="margin:0;padding:0;background:#f3f4f6">'
    || '<div style="max-width:560px;margin:0 auto;padding:24px;font-family:Arial,Helvetica,sans-serif;color:#111827;font-size:15px;line-height:1.55">'
    || '<div style="font-size:13px;color:#6b7280;margin-bottom:12px">' || coalesce(_setting('mail_from_name'), 'Space KO Pool') || '</div>'
    || '<div style="background:#ffffff;border-radius:10px;padding:24px">'
    || '<h1 style="font-size:20px;margin:0 0 16px">' || p_title || '</h1>' || p_body || '</div>'
    || '<p style="font-size:12px;color:#6b7280;margin-top:16px">Tu reçois cet e-mail parce qu''un compte Space KO Pool utilise cette adresse. '
    || 'Le jeu comporte des risques : dépendance, isolement, endettement. Joueurs Info Service : 09 74 75 13 13 (appel non surtaxé).</p>'
    || '</div></body></html>'
$$;

-- Envoi via l'API Brevo (asynchrone : parti après la fin de la transaction)
create or replace function _send_mail(p_player uuid, p_to text, p_kind text, p_subject text, p_html text) returns boolean
language plpgsql security definer set search_path = public as $$
declare k text := (select value from secrets where key = 'brevo_key'); rid bigint;
begin
  if k is null or _setting('mail_from') is null or to_regproc('net.http_post') is null then
    insert into mail_log(player_id, kind, to_email, statut) values (p_player, p_kind, p_to, 'non configuré');
    return false;
  end if;
  execute 'select net.http_post(url := $1, body := $2, headers := $3, timeout_milliseconds := 10000)' into rid
    using 'https://api.brevo.com/v3/smtp/email',
          jsonb_build_object('sender', jsonb_build_object('name', coalesce(_setting('mail_from_name'), 'Space KO Pool'), 'email', _setting('mail_from')),
                             'to', jsonb_build_array(jsonb_build_object('email', p_to)),
                             'subject', p_subject, 'htmlContent', p_html, 'tags', jsonb_build_array(p_kind)),
          jsonb_build_object('api-key', k, 'Content-Type', 'application/json', 'Accept', 'application/json');
  insert into mail_log(player_id, kind, to_email, statut, request_id) values (p_player, p_kind, p_to, 'envoyé', rid);
  return true;
end $$;

create or replace function _btn(p_url text, p_label text) returns text
language sql immutable as $$
  select '<p style="margin:22px 0"><a href="' || p_url || '" style="background:#16a34a;color:#ffffff;text-decoration:none;'
    || 'padding:12px 20px;border-radius:8px;font-weight:bold;display:inline-block">' || p_label || '</a></p>'
$$;

create or replace function _mail_welcome(p_player uuid) returns boolean
language plpgsql security definer set search_path = public as $$
declare pl players; w text := coalesce(_setting('web_url'), '');
begin
  select * into pl from players where id = p_player;
  if pl.email is null then return false; end if;
  return _send_mail(pl.id, pl.email, 'bienvenue', 'Bienvenue sur Space KO Pool',
    _mail_html('Bienvenue ' || _esc(pl.name) || ' !',
      '<p>Ton compte est créé. Il reste une seule étape si ce n''est pas déjà fait : <b>installer l''agent</b> sur le PC où tu joues. '
      || 'Il détecte tes pseudos tout seul et envoie tes KO pendant que tu grindes.</p>'
      || _btn(w, 'Ouvrir mon espace')
      || '<p><b>Si tu changes de navigateur ou d''ordinateur</b>, clique sur « J''ai déjà un compte » puis « Recevoir un lien de connexion » : '
      || 'un lien arrive sur cette adresse en quelques secondes. Aucun mot de passe à retenir.</p>'
      || '<p style="color:#6b7280">Le logiciel calcule et suit les accords de ton groupe ; il ne touche jamais l''argent. '
      || 'Les paiements se font entre membres.</p>'));
end $$;

-- Demande de lien de connexion : réponse identique que le compte existe ou non (pas d'information sur les inscrits)
create or replace function request_login(p_email text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare em text := _clean_email(p_email); pl players; c text; w text := _setting('web_url');
begin
  if em is null then raise exception 'adresse e-mail invalide'; end if;
  if (select value from secrets where key = 'brevo_key') is null or w is null then
    raise exception 'l''envoi d''e-mails n''est pas encore activé : utilise ton jeton, ou demande à l''éditeur du service';
  end if;
  select * into pl from players where lower(email) = em;
  if pl.id is not null
     and (select count(*) from mail_log where player_id = pl.id and kind = 'connexion' and created_at > now() - interval '1 hour') < 3 then
    c := encode(gen_random_bytes(16), 'hex');
    insert into login_codes(code_hash, player_id) values (_hash(c), pl.id);
    perform _send_mail(pl.id, pl.email, 'connexion', 'Ton lien de connexion Space KO Pool',
      _mail_html('Ton lien de connexion',
        '<p>Clique sur le bouton pour te connecter à ton espace sur cet appareil.</p>'
        || _btn(rtrim(w, '/') || '/#connexion-' || c, 'Me connecter')
        || '<p style="color:#6b7280">Le lien est valable 30 minutes et ne fonctionne qu''une fois. '
        || 'Si tu n''as rien demandé, ignore cet e-mail : personne ne peut accéder à ton compte sans ce lien.</p>'));
  end if;
  return jsonb_build_object('ok', true);
end $$;

-- Lien cliqué : nouveau jeton pour ce navigateur (les autres appareils restent connectés)
create or replace function redeem_login(p_code text, p_host text default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare lc login_codes; tok text := encode(gen_random_bytes(24), 'hex');
begin
  select * into lc from login_codes where code_hash = _hash(coalesce(p_code, '')) for update;
  if lc.code_hash is null or lc.used_at is not null or lc.expires_at < now() then
    raise exception 'lien expiré ou déjà utilisé : demande un nouveau lien';
  end if;
  update login_codes set used_at = now() where code_hash = lc.code_hash;
  insert into agent_tokens(token_hash, player_id, host) values (_hash(tok), lc.player_id, coalesce(left(p_host, 60), 'navigateur (lien e-mail)'));
  update players set email_verified_at = coalesce(email_verified_at, now()) where id = lc.player_id;
  return jsonb_build_object('jeton', tok, 'joueur', (select name from players where id = lc.player_id));
end $$;

-- Ajout ou modification de l'e-mail et du consentement newsletter (comptes créés avant la v0.8)
create or replace function set_email(p_token text, p_email text, p_newsletter boolean default false) returns jsonb
language plpgsql security definer set search_path = public as $$
declare pid uuid := _player(p_token); em text := _clean_email(p_email); old text;
begin
  if em is null then raise exception 'adresse e-mail invalide'; end if;
  if exists(select 1 from players where lower(email) = em and id <> pid) then raise exception 'cet e-mail est déjà utilisé par un autre compte'; end if;
  select email into old from players where id = pid;
  update players set email = em,
    email_verified_at = case when lower(coalesce(old, '')) = em then email_verified_at end,
    newsletter_at = case when coalesce(p_newsletter, false) and not newsletter then now() when coalesce(p_newsletter, false) then newsletter_at end,
    newsletter = coalesce(p_newsletter, false)
  where id = pid;
  if old is null then perform _mail_welcome(pid); end if;
  return jsonb_build_object('email', em, 'newsletter', coalesce(p_newsletter, false));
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
  delete from pairing_codes where expires_at < now() - interval '7 days';   -- v0.8.1 : les codes encore valides restent utilisables (re-téléchargement)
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
    'email', (select email from players where id = _player(p_token)),
    'newsletter', (select newsletter from players where id = _player(p_token)),
    'pseudos', (select coalesce(jsonb_agg(jsonb_build_object('pseudo', c.pseudo, 'verifie', c.verified_at is not null,
                   'temoin', c.witness_at is not null, 'proprietaire', coalesce(_owner(c.pseudo) = c.player_id, false),
                   'conteste', exists(select 1 from pseudos o where o.pseudo = c.pseudo and o.player_id <> c.player_id))
                   order by c.pseudo), '[]')
                from pseudos c where c.player_id = _player(p_token)),
    'agent_vu', (select last_seen from agents where player_id = _player(p_token)),
    'bilan', (select jsonb_build_object('demande', backfill_requested_at, 'avancement', backfill,
                'ko', (select count(*) from kos k where k.reporter_id = pl.id and not k.observed and k.hist))
              from players pl where pl.id = _player(p_token)),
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
    when 'backfill' then
      update players set backfill = (e - 'type') || jsonb_build_object('maj', now()) where id = pid;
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
                      prime, part, mult, cash, ev, statut, hand_ts, hist)
      values (pid, e->>'joueur', not mine, e->>'tid', e->>'main', e->>'victim', e->>'tournoi', e->>'buyin',
              (e->>'prime')::numeric, (e->>'part')::numeric, (e->>'mult')::numeric, (e->>'cash')::numeric,
              (e->>'ev')::numeric, e->>'statut', (e->>'ts')::timestamptz, coalesce((e->>'hist')::boolean, false))
      on conflict (reporter_id, joueur, tid, hand_id, victim_hash) do update set
        mult = coalesce(kos.mult, excluded.mult), cash = coalesce(kos.cash, excluded.cash),
        statut = case when kos.mult is null then excluded.statut else kos.statut end,
        web = false;                                  -- KO importé depuis le site puis confirmé par l'agent
      n_ko := n_ko + 1;
    else
      n_rej := n_rej + 1;
    end case;
  end loop;
  return jsonb_build_object('ok', true, 'kos', n_ko, 'tournois', n_t, 'rejetes', n_rej,
    'backfill', (select backfill_requested_at from players where id = pid));
end $$;

-- ---------------------------------------------------------------- bilan de l'historique (v0.9)
-- Le joueur demande la relecture ; son agent la voit dans la réponse d'ingest (au plus 1 min) et relit tout.
create or replace function request_backfill(p_token text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare pid uuid := _player(p_token);
begin
  update players set backfill_requested_at = now(),
    backfill = jsonb_build_object('etat', 'demande', 'maj', now()) where id = pid;
  return jsonb_build_object('demande', now());
end $$;

create or replace function _buyin_total(b text) returns numeric
language sql immutable as $$
  select round(sum(x[1]::numeric), 2) from regexp_matches(coalesce(b, ''), '([0-9]+(?:\.[0-9]+)?)', 'g') x
$$;

-- v0.9.3 : import depuis le site. Le navigateur du joueur analyse ses fichiers et n'envoie que ses KO
-- (jamais les mains ni les pseudos des adversaires, seulement leur empreinte). Ces KO servent au bilan
-- personnel, pas aux règlements des groupes (colonne web, exclue de _calc).
create or replace function import_history(p_token text, p_pseudos text[], p_kos jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare pid uuid := _player(p_token); ok text[]; n int := 0; nv int := 0; x text;
begin
  if jsonb_typeof(p_kos) <> 'array' or jsonb_array_length(p_kos) > 2000 then
    raise exception 'lot invalide (2000 KO au plus par envoi)';
  end if;
  foreach x in array coalesce(p_pseudos, '{}') loop
    perform _auto_claim(pid, x);
  end loop;
  select array_agg(pseudo) into ok from pseudos where player_id = pid and pseudo = any(coalesce(p_pseudos, '{}'));
  with ins as (
    insert into kos(reporter_id, joueur, observed, tid, hand_id, victim_hash, tournoi, buyin,
                    prime, part, mult, cash, ev, statut, hand_ts, hist, web)
    select pid, e->>'joueur', false, e->>'tid', e->>'main', e->>'victim', left(e->>'tournoi', 120), left(e->>'buyin', 40),
           (e->>'prime')::numeric, (e->>'part')::numeric, (e->>'mult')::numeric, (e->>'cash')::numeric,
           (e->>'ev')::numeric, e->>'statut', (e->>'ts')::timestamptz, true, true
    from jsonb_array_elements(p_kos) e
    where e->>'joueur' = any(coalesce(ok, '{}'))
      and ((e->>'mult') is null or (e->>'mult')::numeric in (0.4, 1, 2, 3, 10, 100))
    on conflict (reporter_id, joueur, tid, hand_id, victim_hash) do update set
      mult = coalesce(kos.mult, excluded.mult), cash = coalesce(kos.cash, excluded.cash),
      statut = case when kos.mult is null then excluded.statut else kos.statut end
    returning (xmax = 0) as nouveau)
  select count(*), count(*) filter (where nouveau) into n, nv from ins;
  return jsonb_build_object('ok', true, 'kos', n, 'nouveaux', nv, 'pseudos', coalesce(to_jsonb(ok), '[]'));
end $$;

-- Bilan personnel : uniquement les KO que l'agent du joueur a envoyés pour ses propres pseudos
create or replace function my_stats(p_token text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare pid uuid := _player(p_token);
begin
  return (with k as (
    select k.* from kos k
    where k.reporter_id = pid and not k.observed
      and k.joueur in (select pseudo from pseudos where player_id = pid)
  ), r as (select * from k where mult is not null)
  select jsonb_build_object(
    'demande', (select backfill_requested_at from players where id = pid),
    'avancement', (select backfill from players where id = pid),
    'total', (select jsonb_build_object('ko', count(*), 'cash', coalesce(round(sum(cash), 2), 0),
                'ev', coalesce(round(sum(ev), 2), 0), 'abi', round(avg(_buyin_total(buyin)), 2),
                'tournois', count(distinct tid), 'du', min(hand_ts), 'au', max(hand_ts)) from r),
    'sans_mult', (select count(*) from k where mult is null),
    'mults', (select coalesce(jsonb_agg(jsonb_build_object('mult', mult, 'n', n, 'cash', cash, 'ev', ev) order by mult), '[]')
              from (select mult, count(*) n, round(sum(cash), 2) cash, round(sum(ev), 2) ev from r group by mult) m),
    'mois', (select coalesce(jsonb_agg(jsonb_build_object('mois', mois, 'n', n, 'cash', cash, 'ev', ev) order by mois), '[]')
             from (select to_char(hand_ts at time zone 'Europe/Paris', 'YYYY-MM') mois, count(*) n,
                          round(sum(cash), 2) cash, round(sum(ev), 2) ev from r group by 1) m),
    'buyins', (select coalesce(jsonb_agg(jsonb_build_object('buyin', bi, 'n', n, 'tournois', nt, 'cash', cash, 'ev', ev) order by bi), '[]')
               from (select _buyin_total(buyin) bi, count(*) n, count(distinct tid) nt,
                            round(sum(cash), 2) cash, round(sum(ev), 2) ev from r group by 1) b),
    'evs', (select coalesce(jsonb_agg(round(ev, 2)), '[]')
            from (select ev from r order by hand_ts desc limit 50000) e)
  ));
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
             and not k.hist and k.hand_ts >= d0 and k.hand_ts < d1 and k.received_at - k.hand_ts > interval '30 minutes') as envois_tardifs,
          (select jsonb_build_object('dus', count(*), 'payes', count(paid_at), 'confirmes', count(confirmed_at),
                  'en_retard', count(*) filter (where paid_at is null and now() > p.closed_at
                     + make_interval(hours => coalesce((p.rule->>'delai_h')::int, 72)))
                     + count(*) filter (where paid_at > p.closed_at + make_interval(hours => coalesce((p.rule->>'delai_h')::int, 72))),
                  'delai_h', round(avg(extract(epoch from paid_at - p.closed_at) / 3600)::numeric, 1))
             from transfers t join periods p on p.id = t.period_id
             where t.from_player = c.player_id and t.group_id = p_group) as fiabilite
        from (
          -- v0.8.4 : tous les membres actuels sont listés, même ceux dont l'arrivée compte à partir de demain
          select m.player_id, pl.name, m.role, m.joined_at as depuis,
                 coalesce(k.kos, 0) as kos, coalesce(k.non_resolus, 0) as non_resolus, coalesce(k.en_attente, 0) as en_attente,
                 coalesce(k.cash, 0) as cash, coalesce(k.ev, 0) as ev, coalesce(k.n_hits, 0) as n_hits,
                 coalesce(k.base_pool, 0) as base_pool, coalesce(k.verse, 0) as verse, coalesce(k.recu, 0) as recu,
                 coalesce(k.net, 0) as net
          from group_members m join players pl on pl.id = m.player_id
          left join _calc(p_group, d0, d1) k on k.player_id = m.player_id
          where m.group_id = p_group and (m.left_at is null or m.left_at > d0)
        ) c left join agents a on a.player_id = c.player_id) c),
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
        left join kos d on d.reporter_id = o.id and not d.observed and not d.web and d.joueur = w.joueur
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


-- v0.8.1 : les groupes restés au plafond par défaut (20 x buy-in) passent à 100 x
update groups set rule = jsonb_set(rule, '{plafond}', to_jsonb(round(100 * (rule->>'abi')::numeric)))
where rule ? 'abi' and (rule->>'abi')::numeric > 0 and rule->>'plafond' is not null
  and (rule->>'plafond')::numeric = round(20 * (rule->>'abi')::numeric);

-- ---------------------------------------------------------------- droits
-- nécessaire pour appeler les fonctions via l'API (sans danger : les tables restent fermées)
grant usage on schema public to anon, authenticated;
revoke all on all tables in schema public from anon, authenticated;
revoke execute on all functions in schema public from public, anon, authenticated;
grant execute on function register(text, text[], text, text, text, boolean), cgu_version(),
  request_login(text), redeem_login(text, text), set_email(text, text, boolean), request_backfill(text), my_stats(text), import_history(text, text[], jsonb), add_pseudo(text, text),
  create_pairing(text), pair(text, text),
  create_group(text, text, text, numeric, boolean),
  join_group(text, text), leave_group(text, uuid), admin_group(text, uuid, text, jsonb), my_groups(text),
  pool_config(text), ingest(text, jsonb), group_report(text, uuid, date, date),
  close_period(text, uuid, date, date), mark_transfer(text, bigint, text) to anon, authenticated;
