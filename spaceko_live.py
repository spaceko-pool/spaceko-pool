#!/usr/bin/env python3
"""
Space KO Pool - agent (v0.7)

Tourne en arrière-plan pendant le grind, comme l'import automatique d'un tracker :
  - surveille les historiques Winamax (et les archives PokerTracker 4 / dossiers ajoutés) ;
  - lit chaque nouvelle main dès qu'elle est écrite ;
  - calcule les KO Space KO (multiplicateur, cash, EV) du membre, et ceux des autres membres
    du pool observés à ses tables ;
  - envoie les résultats au serveur du pool dans les secondes qui suivent.

Rien n'est affiché pendant le jeu. Aucune main brute n'est envoyée : seulement les résultats
de KO, avec les pseudos des joueurs éliminés remplacés par une empreinte.

Installé par SpaceKO_Setup.exe : relié au compte automatiquement (code d'installation),
démarre avec Windows, icône près de l'horloge, mises à jour automatiques.

Options : --pair CODE (appairage), --console (journal à l'écran)
"""
import hashlib
import itertools
import json
import logging
import os
import re
import socket
import subprocess
import tempfile
import threading
import webbrowser
import sys
import time
import urllib.error
import urllib.request
from collections import defaultdict
from datetime import datetime, timezone
from logging.handlers import RotatingFileHandler
from pathlib import Path

VERSION = '0.7.0'
PAYTABLE = {100: 0.001, 10: 0.005, 3: 0.045, 2: 0.126, 1: 0.223, 0.4: 0.600}
MULTS = sorted(PAYTABLE)
TOL = 0.011
SCAN_FAST, SCAN_FULL, FLUSH_EVERY, HELLO_EVERY, CONFIG_EVERY = (
    float(os.environ.get('SPACEKO_FAST', 2)), float(os.environ.get('SPACEKO_FULL', 15)), 5, 60, 600)
FIRST_RUN_LOOKBACK_H = 48        # fichier découvert : relu en entier s'il a été modifié dans les 48 dernières heures
PENDING_TIMEOUT_H = 12          # KO sans main suivante ni summary : envoyé tel quel après 12 h
FORGET_TOURNAMENT_DAYS = 3

log = logging.getLogger('spaceko')


def now_utc():
    return datetime.now(timezone.utc)


def app_dir():
    return Path(sys.executable).parent if getattr(sys, 'frozen', False) else Path(__file__).resolve().parent


# =============================================================== parsing Winamax
RE_HEADER = re.compile(
    r'^Winamax Poker - Tournament "(?P<name>[^"]+)" buyIn: (?P<buyin>.+?) level: (?P<level>\d+) - '
    r'HandId: #(?P<handid>[\d-]+) - (?P<game>.+?) - (?P<ts>\d{4}/\d{2}/\d{2} \d{2}:\d{2}:\d{2}) UTC')
RE_TABLE = re.compile(r"^Table: '.*\((?P<tid>\d+)\)#(?P<table>\d+)'")
RE_SEAT = re.compile(r'^Seat \d+: (?P<name>.+?) \((?P<stack>\d+), (?P<bounty>[\d.]+)€ bounty\)$')
RE_DEALT = re.compile(r'^Dealt to (?P<name>.+?) \[(?P<cards>[^\]]+)\]')
RE_ALLIN = re.compile(r'^(?P<name>.+?) (?:calls|raises|bets|posts).* and is all-in')
RE_COLLECT = re.compile(r'^(?P<name>.+?) collected (?P<amt>\d+) from (?P<pot>main pot|pot|side pot \d+)')
RE_SUM_ID = re.compile(r'Tournament summary : .*\((?P<tid>\d+)\)')
RE_SUM_BOUNTY = re.compile(r'You won Bounty (?P<b>[\d.]+)€')
RE_SUM_PLAYER = re.compile(r'^Player : (?P<p>.+)$', re.M)
HAND_SPLIT = re.compile(r'\n(?=Winamax Poker - Tournament ")')


def parse_hand(block):
    lines = block.lstrip('\ufeff').strip().splitlines()
    m = RE_HEADER.match(lines[0]) if lines else None
    if not m or 'MYSTER' in m['name'].upper():
        return None
    h = dict(name=m['name'], buyin=m['buyin'].strip(), handid=m['handid'],
             ts=datetime.strptime(m['ts'], '%Y/%m/%d %H:%M:%S').strftime('%Y-%m-%dT%H:%M:%SZ'),
             seats={}, allin=set(), collect=defaultdict(list), hero=None, tid=None)
    for l in lines[1:]:
        l = l.rstrip('\r')
        if (t := RE_TABLE.match(l)):
            h['tid'] = t['tid']
        elif (s := RE_SEAT.match(l)):
            h['seats'][s['name']] = float(s['bounty'])
        elif (d := RE_DEALT.match(l)) and not d['cards'].startswith('X'):
            h['hero'] = d['name']
        elif (a := RE_ALLIN.match(l)):
            h['allin'].add(a['name'])
        elif (c := RE_COLLECT.match(l)):
            h['collect'][c['pot']].append(c['name'])
    return h if h['seats'] and h['tid'] and h['hero'] else None


def knockouts(h):
    winners = {n for pots in h['collect'].values() for n in pots}
    main = h['collect'].get('main pot') or h['collect'].get('pot') or []
    return [(p, h['seats'][p], sorted(set(main)))
            for p in h['allin'] if p not in winners and p in h['seats'] and main]


def solve(delta, shares):
    sols = [c for c in itertools.product(MULTS, repeat=len(shares))
            if abs(sum(s * m / 2 for s, m in zip(shares, c)) - delta) <= TOL]
    if not sols:
        return None, 0
    best = max(sols, key=lambda c: _prod(PAYTABLE[m] for m in c))
    return best, len(sols)


def _prod(xs):
    r = 1.0
    for x in xs:
        r *= x
    return r


def split_complete(text):
    """Sépare les mains complètes du texte lu ; renvoie (mains, nb_caractères_consommés).
    Une main est complète quand la suivante a commencé, ou qu'elle a son résumé suivi d'une ligne vide."""
    blocks = HAND_SPLIT.split(text)
    if not blocks:
        return [], 0
    done, consumed = blocks[:-1], sum(len(b) + 1 for b in blocks[:-1])
    last = blocks[-1]
    if '*** SUMMARY ***' in last and re.search(r'\n\s*\n\s*$', last):
        done.append(last)
        consumed += len(last)
    return done, consumed


# =============================================================== moteur KO (état sérialisable)
class Engine:
    """Suit, tournoi par tournoi, la prime du héros et des autres membres présents,
    et transforme chaque hausse de prime en KO avec multiplicateur."""

    def __init__(self, state, emit):
        self.t = state.setdefault('tournaments', {})
        self._send = emit
        self.salt = ''
        self.members = set()
        self._cur = None

    # Format du tournoi : 'space' (multiplicateurs aléatoires), 'pko' (KO progressif classique) ou None (pas encore su).
    # Tant qu'il est inconnu, les événements du tournoi attendent ; ceux d'un KO classique sont abandonnés.
    def emit(self, ev):
        t = self.t.get(ev.get('tid')) if ev.get('tid') else None
        fmt = t.get('fmt') if t else 'space'
        if fmt == 'space':
            self._send(ev)
        elif fmt is None and len(t.setdefault('buf', [])) < 3000:
            t['buf'].append(ev)

    def _classify(self, tid, t, h):
        """Observe les hausses de prime de tous les joueurs de la table : en KO classique, l'éliminateur
        gagne toujours la moitié de la prime (multiplicateur 1) ; en Space KO, le plus souvent 0,4x, 2x, 3x..."""
        last = t.setdefault('all', {})
        for winner, prime in t.pop('obs', []):
            if winner in h['seats'] and winner in last and prime > 0:
                m = 2 * (h['seats'][winner] - last[winner]) / prime
                if abs(m - 1) <= 0.03:
                    t['ones'] = t.get('ones', 0) + 1
                elif any(abs(m - x) <= 0.03 * x for x in MULTS if x != 1):
                    t['fmt'] = 'space'
        if t['fmt'] is None and t.get('ones', 0) >= 12:
            t['fmt'] = 'pko'
        last.update(h['seats'])
        obs = []
        for victim, prime, winners in knockouts(h):
            if len(winners) == 1:
                obs.append((winners[0], prime))
        if len({w for w, _ in obs}) == len(obs):     # un seul KO par éliminateur dans la main
            t['obs'] = obs
        if t['fmt'] == 'space' and t.get('buf'):
            for ev in t.pop('buf'):
                self._send(ev)
        elif t['fmt'] == 'pko':
            t.pop('buf', None)

    def vhash(self, name):
        return hashlib.sha256((self.salt + '|' + name).encode()).hexdigest()[:16]

    def process(self, h):
        t = self.t.setdefault(h['tid'], dict(hero=h['hero'], name=h['name'], buyin=h['buyin'],
                                             first_ts=h['ts'], hands=0, seen=[], players={},
                                             cash=0.0, unexplained=0.0, summary=None, touched=now_utc().isoformat(),
                                             fmt='space' if 'SPACE KO' in h['name'].upper() else None))
        t.setdefault('fmt', 'space')     # tournois suivis par une version précédente (toujours des Space KO)
        if h['handid'] in t['seen']:
            return
        if t['fmt'] != 'pko':
            self._classify(h['tid'], t, h)
        if t['fmt'] == 'pko':
            t['seen'].append(h['handid'])
            return
        t['seen'].append(h['handid'])
        t['hands'] += 1
        t['last_ts'] = h['ts']
        t['touched'] = now_utc().isoformat()
        if t['hands'] == 1 or t['hands'] % 25 == 0:
            self._tournament_event(h['tid'], t)

        tracked = ({t['hero']} | self.members) & set(h['seats'])
        # preuve pour la vérification des pseudos : pseudos de membres assis à cette main
        seen = sorted((self.members & set(h['seats'])) - {h['hero']})
        if seen:
            self.emit(dict(type='hand_obs', main=h['handid'], tid=h['tid'], hero=h['hero'], seen=seen, ts=h['ts']))
        alive = None
        for p in tracked:
            ps = t['players'].setdefault(p, dict(last=None, pending=[]))
            cur = h['seats'][p]
            if ps['last'] is not None:
                delta = round(cur - ps['last'], 2)
                if ps['pending']:
                    # Faux KO : l'adversaire « à tapis » couvrait le joueur et a récupéré l'excédent :
                    # il est encore assis à la main suivante. Ce n'était pas une élimination.
                    if alive is None:
                        alive = {self.vhash(n) for n in h['seats']}
                    ps['pending'] = [k for k in ps['pending'] if k['victim'] not in alive]
                if ps['pending'] and delta <= 0:
                    ps['pending'] = []           # aucune prime touchée : pas un KO (victime changée de table)
                elif ps['pending']:
                    self._resolve(h['tid'], t, p, ps['pending'], delta)
                    ps['pending'] = []
                elif delta > 0 and p == t['hero']:
                    t['unexplained'] += delta
            ps['last'] = cur
        for victim, prime, winners in knockouts(h):
            for p in winners:
                if p in tracked:
                    t['players'][p]['pending'].append(dict(
                        victim=self.vhash(victim), prime=prime, part=round(prime / len(winners), 2),
                        main=h['handid'], ts=h['ts']))

    def _resolve(self, tid, t, p, pending, delta):
        shares = [k['part'] for k in pending]
        combo, nsol = solve(delta, shares) if delta > 0 else (None, 0)
        for k, m in zip(pending, combo or [None] * len(pending)):
            statut = 'ok' if combo and nsol == 1 else ('ambigu' if combo else 'non_resolu')
            self._ko_event(tid, t, p, k, m, statut)
        if p == t['hero']:
            if combo:
                t['cash'] += delta
            elif delta > 0:
                t['unexplained'] += delta

    def _ko_event(self, tid, t, p, k, m, statut):
        self.emit(dict(type='ko', joueur=p, tid=tid, main=k['main'], victim=k['victim'],
                       tournoi=t['name'], buyin=t['buyin'], prime=k['prime'], part=k['part'], mult=m,
                       cash=round(k['part'] * m / 2, 2) if m else None, ev=round(k['part'] / 2, 2),
                       statut=statut, ts=k['ts']))

    def _tournament_event(self, tid, t):
        t['reported'] = t['hands']
        self.emit(dict(type='tournament', tid=tid, pseudo=t['hero'], name=t['name'], buyin=t['buyin'],
                       first_hand_ts=t['first_ts'], last_hand_ts=t.get('last_ts', t['first_ts']),
                       hands=t['hands']))

    def summary(self, tid, player, bounty):
        """Fichier summary : total des bounties du héros -> résout son dernier KO sans main suivante."""
        t = self.t.get(tid)
        if not t or t['hero'] != player:
            return
        if t['summary'] == bounty:
            return
        t['summary'] = bounty
        self._tournament_event(tid, t)
        self.emit(dict(type='summary', tid=tid, pseudo=player, bounty=bounty))
        ps = t['players'].get(player)
        if ps and ps['pending']:
            pend = ps['pending']
            resid = round(bounty - t['cash'], 2)
            m = None
            if len(pend) == 1 and abs(t['unexplained']) < 0.005:
                m = next((x for x in MULTS if abs(pend[0]['part'] * x / 2 - resid) <= TOL), None)
            for k in pend:
                self._ko_event(tid, t, player, k, m, 'ok_via_summary' if m else 'sans_main_suivante')
            if m:
                t['cash'] += resid
            ps['pending'] = []

    def housekeeping(self):
        now = now_utc()
        for tid in list(self.t):
            t = self.t[tid]
            age_h = (now - datetime.fromisoformat(t['touched'])).total_seconds() / 3600
            if age_h > 0.2 and t.get('reported') != t['hands']:
                self._tournament_event(tid, t)     # nombre de mains final du tournoi
            if age_h > PENDING_TIMEOUT_H:
                for p, ps in t['players'].items():
                    for k in ps['pending']:
                        self._ko_event(tid, t, p, k, None, 'sans_main_suivante')
                    ps['pending'] = []
            if age_h > FORGET_TOURNAMENT_DAYS * 24:
                del self.t[tid]


# =============================================================== surveillance des fichiers
def watch_roots(cfg):
    roots = []
    la, ra = os.environ.get('LOCALAPPDATA'), os.environ.get('APPDATA')
    if ra:
        roots.append(Path(ra) / 'winamax' / 'documents' / 'accounts')
    if la:
        roots.append(Path(la) / 'PokerTracker 4' / 'Processed')
    roots.append(Path.home() / 'Documents' / 'Winamax Poker' / 'accounts')
    roots += [Path(p) for p in cfg.get('extra_folders', [])]
    return [r for r in roots if r.exists()]


RE_TOURNEY_FILE = re.compile(r'\d{6,}\)?[_ ]+real_', re.I)   # « OUTERSPACE(1211044610)_real_… » (avec ou sans parenthèses)


def is_spaceko(name):
    """Historique de tournoi en argent réel (ex. ..._OUTERSPACE1211044610_real_holdem_no-limit.txt).
    Beaucoup de Space KO n'ont pas « Space KO » dans leur nom : le format est reconnu dans les mains."""
    return name.lower().endswith('.txt') and (bool(RE_TOURNEY_FILE.search(name))
                                              or 'SPACE KO' in name.upper().replace('_', ' '))


def _norm(p):
    return os.path.normcase(os.path.abspath(str(p)))


def scan(roots, loose=()):
    """Tous les fichiers Space KO des dossiers surveillés, sous-dossiers compris.
    Dans les dossiers ajoutés par le joueur (loose), tous les .txt sont lus : un export de tracker
    (ex. Pokstats : WINAMAX_1.txt, WINAMAX_2.txt…) mélange plusieurs tournois dans un même fichier.
    (On ne filtre pas sur la date des dossiers : sous Windows, un dossier ne change pas de date
    quand un fichier qu'il contient est modifié.)"""
    loose = {_norm(x) for x in loose}
    found = {}
    stack = [(str(r), _norm(r) in loose) for r in roots]
    while stack:
        d, lz = stack.pop()
        try:
            with os.scandir(d) as it:
                for e in it:
                    if e.is_dir(follow_symlinks=False):
                        stack.append((e.path, lz))
                    elif lz and e.name.lower().endswith('.txt'):
                        found[e.path] = e.path       # clé = chemin : deux exports peuvent avoir les mêmes noms
                    elif is_spaceko(e.name):
                        found[e.name] = e.path
        except OSError:
            continue
    return found


class Watcher:
    def __init__(self, state, engine, first_run, loose=()):
        self.f = state.setdefault('files', {})
        self.loose = loose
        self.engine = engine
        self.paths = {}
        self.first_run = first_run

    def full_scan(self, roots):
        found = scan(roots, self.loose)
        for name, path in found.items():
            if name not in self.f:
                try:
                    st = os.stat(path)
                except OSError:
                    continue
                recent = time.time() - st.st_mtime < FIRST_RUN_LOOKBACK_H * 3600
                # Fichier découvert : lu en entier s'il a été modifié dans les dernières heures
                # (tournoi en cours ou récent), sinon ignoré (vieil historique).
                self.f[name] = dict(offset=0 if recent else st.st_size, size=0)
            self.paths[name] = path
        self.first_run = False

    def poll(self):
        for name, path in list(self.paths.items()):
            fs = self.f[name]
            try:
                size = os.path.getsize(path)
            except OSError:
                del self.paths[name]          # déplacé (ex. archivé par PT4) : retrouvé au prochain scan
                continue
            if size == fs['size'] and size == fs['offset']:
                continue
            fs['size'] = size
            if size < fs['offset']:
                fs['offset'] = 0              # fichier remplacé : relu, les mains déjà vues sont ignorées
            if 'summary' in name.lower():
                self._summary(path)
                fs['offset'] = size
                continue
            with open(path, 'rb') as fh:
                fh.seek(fs['offset'])
                raw = fh.read()
            text = raw.decode('utf-8', errors='replace')
            hands, consumed = split_complete(text)
            for blk in hands:
                h = parse_hand(blk)
                if h:
                    self.engine.process(h)
            fs['offset'] += len(text[:consumed].encode('utf-8', errors='replace'))

    def _summary(self, path):
        text = Path(path).read_text(encoding='utf-8', errors='replace')
        for tid, (player, tot) in parse_summary(text).items():
            self.engine.summary(tid, player, tot)


def parse_summary(text):
    """Fichier summary -> {tid: (pseudo du héros, total des primes gagnées)}."""
    totals = defaultdict(float)
    player = {}
    for blk in text.split('Winamax Poker - Tournament summary')[1:]:
        if (i := RE_SUM_ID.search('Tournament summary' + blk)):
            b = RE_SUM_BOUNTY.search(blk)
            p = RE_SUM_PLAYER.search(blk)
            totals[i['tid']] += float(b['b']) if b else 0.0
            if p:
                player[i['tid']] = p['p'].strip()
    return {tid: (player[tid], round(tot, 2)) for tid, tot in totals.items() if tid in player}


RE_TS = re.compile(rb'(\d{4})/(\d{2})/(\d{2}) (\d{2}):(\d{2}):(\d{2})')


def first_hand_time(path):
    """Date de la première main d'un fichier (sinon date de modification), pour trier l'historique."""
    with open(path, 'rb') as fh:
        m = RE_TS.search(fh.read(600))
    if m:
        try:
            return datetime(*map(int, m.groups()), tzinfo=timezone.utc).timestamp()
        except ValueError:
            pass
    return os.stat(path).st_mtime


# =============================================================== bilan : relecture de tout l'historique
class Backfill:
    """À la demande du joueur (bouton « Analyser mon historique »), relit tous ses fichiers Space KO,
    quelle que soit leur date, par petites tranches pour ne pas gêner son grind. Seuls les KO et les
    tournois sont envoyés (marqués « historique ») ; le serveur ignore les doublons."""

    def __init__(self, state, up, live):
        self.s = state.setdefault('backfill', {})
        self.up, self.live = up, live
        self.files = None

    def wanted(self, req):
        return bool(req) and self.files is None and req != self.s.get('fait')

    def start(self, req, roots, loose=()):
        lst = []
        for name, path in scan(roots, loose).items():
            try:
                lst.append(('summary' in Path(path).name.lower(), first_hand_time(path), path))
            except OSError:
                continue
        # Mains dans l'ordre chronologique (un export de tracker répartit un même tournoi sur plusieurs
        # fichiers : l'ordre compte), puis tous les summaries, quand chaque tournoi est déjà connu.
        lst.sort()
        self.files = [p for _, _, p in lst]
        self.req, self.total, self.done, self.ko, self.buf = req, len(self.files), 0, 0, []
        self.eng = Engine({}, self._collect)
        self.eng.salt = self.live.salt               # même empreinte des victimes que l'agent en direct
        self.debut, self.last_prog = now_utc().isoformat(), 0
        log.info("relecture de l'historique : %d fichiers", self.total)
        self._progress('en_cours')

    def _collect(self, ev):
        if ev['type'] == 'hand_obs':
            return
        if ev['type'] == 'ko':
            ev['hist'] = True
            self.ko += 1
        self.buf.append(ev)

    def _progress(self, etat):
        self.last_prog = time.time()
        self.up.push(dict(type='backfill', etat=etat, total=self.total, done=self.done, ko=self.ko, debut=self.debut))

    def step(self, budget=0.4):
        if self.files is None:
            return
        t0 = time.time()
        while self.files and time.time() - t0 < budget and len(self.up.queue) < 5000:
            path = self.files.pop(0)
            try:
                text = Path(path).read_text(encoding='utf-8', errors='replace')
            except OSError:
                text = ''
            if 'summary' in Path(path).name.lower():
                for tid, (player, tot) in parse_summary(text).items():
                    self.eng.summary(tid, player, tot)
            else:
                for blk in split_complete(text + '\n\n\n')[0]:
                    h = parse_hand(blk)
                    if h:
                        self.eng.process(h)
                for t in self.eng.t.values():
                    t['seen'] = []                   # chaque fichier n'est lu qu'une fois : on libère la mémoire
            self.done += 1
        if self.buf:
            self.up.push_many(self.buf)
            self.buf = []
        if not self.files:
            self._finish()
        elif time.time() - self.last_prog > 5:
            self._progress('en_cours')

    def _finish(self):
        for tid, t in self.eng.t.items():
            for p, ps in t['players'].items():
                for k in ps['pending']:
                    self.eng._ko_event(tid, t, p, k, None, 'sans_main_suivante')
                ps['pending'] = []
            if t.get('reported') != t['hands']:
                self.eng._tournament_event(tid, t)
        if self.buf:
            self.up.push_many(self.buf)
            self.buf = []
        self._progress('fini')
        log.info("relecture de l'historique terminée : %d fichiers, %d KO", self.total, self.ko)
        self.s['fait'] = self.req
        self.files, self.eng = None, None


# =============================================================== envoi au serveur
class Uplink:
    def __init__(self, cfg, queue_path):
        self.url = cfg['supabase_url'].rstrip('/') + '/rest/v1/rpc/'
        self.key = cfg['supabase_anon_key']
        # clé "anon" (JWT, eyJ...) : aussi en Bearer ; clé "publishable" (sb_publishable_...) : apikey seul
        self.headers = {'apikey': self.key, 'Content-Type': 'application/json'}
        if self.key.startswith('eyJ'):
            self.headers['Authorization'] = 'Bearer ' + self.key
        self.token = cfg.get('jeton') or cfg.get('member_token') or ''
        self.qpath = queue_path
        self.queue = json.loads(queue_path.read_text(encoding='utf-8')) if queue_path.exists() else []
        self.fail = 0
        self.next_try = 0
        self.status = {'phase': 'demarrage', 'last_send': None}
        self.backfill_req = None          # demande de relecture de l'historique (réponse du serveur)

    def rpc(self, fn, payload, timeout=15):
        req = urllib.request.Request(self.url + fn, data=json.dumps(payload).encode(), method='POST',
                                     headers=self.headers)
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return json.loads(r.read() or b'null')

    def push(self, ev):
        self.queue.append(ev)
        self.save()

    def push_many(self, evs):
        self.queue.extend(evs)
        self.save()

    def save(self):
        tmp = self.qpath.with_suffix('.tmp')
        tmp.write_text(json.dumps(self.queue, ensure_ascii=False), encoding='utf-8')
        os.replace(tmp, self.qpath)

    def flush(self):
        if not self.queue or time.time() < self.next_try:
            return
        batch = self.queue[:200 if len(self.queue) < 1000 else 500]
        try:
            res = self.rpc('ingest', {'p_token': self.token, 'p_events': batch}, timeout=30)
            self.backfill_req = (res or {}).get('backfill')
            self.queue = self.queue[len(batch):]
            self.save()
            self.fail = 0
            self.status.update(phase='ok', last_send=time.time())
            if any(e['type'] == 'ko' for e in batch):
                log.info('envoyé : %s', res)
        except (urllib.error.URLError, OSError, ValueError) as e:
            self.fail += 1
            self.status['phase'] = 'hors_ligne'
            self.next_try = time.time() + min(300, 5 * 2 ** self.fail)
            log.warning('envoi impossible (%s), %d événements en attente', e, len(self.queue))


# =============================================================== démarrage auto / instance unique

# =============================================================== installation, appairage, statut, mises à jour
def resource_path(name):
    base = Path(getattr(sys, '_MEIPASS', Path(__file__).resolve().parent))
    return base / name


def load_build_info():
    """Adresse du serveur, clé publique et adresse de l'application : intégrées au programme à la compilation."""
    p = resource_path('build_info.json')
    return json.loads(p.read_text(encoding='utf-8')) if p.exists() else {}


def winamax_accounts():
    """Pseudos Winamax présents sur ce PC (dossiers de comptes qui contiennent des historiques)."""
    ra = os.environ.get('APPDATA')
    out = []
    if ra:
        try:
            for d in (Path(ra) / 'winamax' / 'documents' / 'accounts').iterdir():
                if d.is_dir() and (d / 'history').is_dir():
                    out.append(d.name)
        except OSError:
            pass
    return sorted(out)


def ver_tuple(v):
    return tuple(int(x) for x in re.findall(r'\d+', str(v))[:3])


def http_error_message(e):
    try:
        return json.loads(e.read()).get('message') or str(e)
    except Exception:
        return str(e)


def gui_ask_code(web_url):
    try:
        import tkinter as tk
        from tkinter import simpledialog
    except Exception:
        return None
    try:
        root = tk.Tk()
        root.withdraw()
        code = simpledialog.askstring(
            'Space KO Pool',
            "Code d'installation (6 caractères) affiché dans ton espace :\n" + (web_url or ''), parent=root)
        root.destroy()
        return code
    except Exception:
        return None


def gui_message(text, error=False):
    try:
        import tkinter as tk
        from tkinter import messagebox
        root = tk.Tk()
        root.withdraw()
        (messagebox.showerror if error else messagebox.showinfo)('Space KO Pool', text, parent=root)
        root.destroy()
    except Exception:
        pass


def ensure_paired(cfg, cfg_path, code):
    """Premier lancement : échange le code d'installation contre un jeton d'agent."""
    if cfg.get('jeton'):
        return True
    for _ in range(3):
        code = (code or gui_ask_code(cfg.get('web_url')) or '').strip()
        if not code:
            log.error("aucun code d'installation : agent non relié à un compte")
            return False
        try:
            res = Uplink(dict(cfg, jeton=''), Path(tempfile.gettempdir()) / 'skp_pair_queue.json').rpc(
                'pair', {'p_code': code, 'p_host': socket.gethostname()})
        except urllib.error.HTTPError as e:
            msg = http_error_message(e)
            log.error('appairage refusé : %s', msg)
            gui_message(msg, error=True)
            code = None
            continue
        except (urllib.error.URLError, OSError) as e:
            log.error('appairage impossible (%s)', e)
            gui_message("Impossible de joindre le serveur. Vérifie ta connexion internet puis relance Space KO Pool.", error=True)
            return False
        cfg['jeton'] = res['jeton']
        saved = {k: v for k, v in cfg.items() if k in ('jeton', 'extra_folders')}
        cfg_path.write_text(json.dumps(saved, indent=2), encoding='utf-8')
        log.info('agent relié au compte %s', res['joueur'])
        cfg['_vient_d_etre_appaire'] = res['joueur']
        return True
    return False


def single_instance(lock_path):
    fh = open(lock_path, 'w')
    try:
        if os.name == 'nt':
            import msvcrt
            msvcrt.locking(fh.fileno(), msvcrt.LK_NBLCK, 1)
        else:
            import fcntl
            fcntl.flock(fh, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        return None
    return fh


def clean_env():
    """Environnement sans les variables internes de PyInstaller : sinon le nouvel agent lancé par
    l'installateur croit être un sous-processus de l'ancien et cherche python311.dll dans son dossier
    temporaire, déjà supprimé (« Failed to load Python DLL »)."""
    env = {k: v for k, v in os.environ.items() if not k.upper().startswith(('_MEI', '_PYI'))}
    env['PYINSTALLER_RESET_ENVIRONMENT'] = '1'
    return env


def update_loop(web_url, stop_evt, first_delay=120, every=6 * 3600):
    """Vérifie {web_url}/version.json ; si une version plus récente existe, lance l'installateur
    en mode silencieux (il remplace le programme puis le relance) et arrête l'agent."""
    if not web_url or not getattr(sys, 'frozen', False):
        return
    delay = first_delay
    while not stop_evt.wait(delay):
        delay = every
        try:
            with urllib.request.urlopen(web_url.rstrip('/') + '/version.json', timeout=20) as r:
                info = json.loads(r.read())
            if ver_tuple(info.get('version', '0')) <= ver_tuple(VERSION):
                continue
            dst = Path(tempfile.gettempdir()) / 'SpaceKO_Setup_maj.exe'
            with urllib.request.urlopen(web_url.rstrip('/') + '/' + info.get('installer', 'SpaceKO_Setup.exe'), timeout=300) as r, \
                    open(dst, 'wb') as f:
                f.write(r.read())
            log.info('mise à jour vers la version %s', info['version'])
            flags = 0x00000008 if os.name == 'nt' else 0   # DETACHED_PROCESS
            subprocess.Popen([str(dst), '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART'], close_fds=True,
                             creationflags=flags, env=clean_env())
            stop_evt.set()
            return
        except Exception as e:
            log.warning('vérification de mise à jour impossible (%s)', e)


def status_text(up, engine):
    st = up.status
    if st['phase'] == 'demarrage':
        return 'Démarrage…'
    if st['phase'] == 'hors_ligne':
        return f'Hors ligne · {len(up.queue)} envoi(s) en attente'
    recent = [t for t in engine.t.values()
              if (now_utc() - datetime.fromisoformat(t['touched'])).total_seconds() < 20 * 60]
    if recent:
        t = max(recent, key=lambda x: x['touched'])
        return f"Connecté · {t['name']} ({t['hands']} mains)"
    return "Connecté · en attente d'un Space KO"


def gui_pick_folder():
    try:
        import tkinter as tk
        from tkinter import filedialog
        root = tk.Tk()
        root.withdraw()
        root.attributes('-topmost', True)
        d = filedialog.askdirectory(parent=root, mustexist=True,
                                    title="Dossier qui contient tes historiques (ex. export Pokstats)")
        root.destroy()
        return str(Path(d)) if d else None
    except Exception:
        log.exception('choix du dossier impossible')
        return None


def run_tray(up, engine, web_url, log_path, stop_evt, welcome=None, add_folder=None):
    """Icône près de l'horloge (Windows). Renvoie False si l'icône n'est pas disponible."""
    try:
        import pystray
        from PIL import Image, ImageDraw
    except Exception:
        return False
    colors = {'ok': (46, 160, 67), 'hors_ligne': (230, 140, 0), 'erreur': (232, 37, 26), 'demarrage': (130, 130, 130)}

    def img(phase):
        im = Image.new('RGBA', (64, 64), (0, 0, 0, 0))
        d = ImageDraw.Draw(im)
        d.ellipse((2, 2, 62, 62), fill=(20, 22, 25))
        d.ellipse((14, 14, 50, 50), fill=colors.get(phase, colors['erreur']))
        return im

    def quit_(icon, _item):
        stop_evt.set()
        icon.stop()

    icon = pystray.Icon('SpaceKOPool', img('demarrage'), 'Space KO Pool', menu=pystray.Menu(
        pystray.MenuItem(lambda _i: status_text(up, engine), None, enabled=False),
        pystray.MenuItem('Ouvrir mon espace', lambda: webbrowser.open(web_url), default=True),
        pystray.MenuItem("Ajouter un dossier d'historiques…",
                         lambda: threading.Thread(target=add_folder, daemon=True).start() if add_folder else None),
        pystray.MenuItem('Ouvrir le journal', lambda: os.startfile(log_path) if os.name == 'nt' else None),
        pystray.MenuItem('Quitter', quit_)))

    def refresher():
        if welcome:
            try:
                icon.notify(f'Installation terminée : agent relié au compte {welcome}. Joue normalement, tout est automatique.',
                            'Space KO Pool')
            except Exception:
                pass
        while not stop_evt.wait(5):
            try:
                icon.icon = img(up.status['phase'])
                icon.title = 'Space KO Pool · ' + status_text(up, engine)[:100]
                icon.update_menu()
            except Exception:
                pass
        icon.stop()

    icon.run(setup=lambda i: (setattr(i, 'visible', True), threading.Thread(target=refresher, daemon=True).start()))
    return True


def main():
    base = app_dir()
    args = sys.argv[1:]
    handlers = [RotatingFileHandler(base / 'agent.log', maxBytes=1_000_000, backupCount=2, encoding='utf-8')]
    if '--console' in args:
        handlers.append(logging.StreamHandler(sys.stdout))
    logging.basicConfig(level=logging.INFO, format='%(asctime)s %(levelname)s %(message)s', handlers=handlers)

    lock = single_instance(base / 'agent.lock')
    if not lock:
        log.info('agent déjà en cours, arrêt de cette copie')
        return

    build = load_build_info()
    cfg_path = base / 'config.json'
    local = json.loads(cfg_path.read_text(encoding='utf-8')) if cfg_path.exists() else {}
    cfg = {'supabase_url': build.get('server_url') or local.get('supabase_url'),
           'supabase_anon_key': build.get('public_key') or local.get('supabase_anon_key'),
           'web_url': build.get('web_url') or local.get('web_url', ''),
           'jeton': local.get('jeton') or local.get('member_token'),
           'extra_folders': local.get('extra_folders', [])}
    if not cfg['supabase_url'] or not cfg['supabase_anon_key']:
        log.error('adresse du serveur absente : programme mal compilé (build_info.json manquant)')
        return
    code = args[args.index('--pair') + 1] if '--pair' in args and args.index('--pair') + 1 < len(args) else None
    if not ensure_paired(cfg, cfg_path, code):
        return

    stop_evt = threading.Event()
    state_path = base / 'state.json'
    first_run = not state_path.exists()
    state = json.loads(state_path.read_text(encoding='utf-8')) if not first_run else {}
    up = Uplink(cfg, base / 'queue.json')
    engine = Engine(state, up.push)
    watcher = Watcher(state, engine, first_run, cfg['extra_folders'])

    def add_folder():
        """Menu de l'icône : le joueur ajoute un dossier (export Pokstats, archive de tracker…)."""
        d = gui_pick_folder()
        if not d:
            return
        if _norm(d) not in {_norm(x) for x in cfg['extra_folders']}:
            cfg['extra_folders'].append(d)
            saved = {k: v for k, v in cfg.items() if k in ('jeton', 'extra_folders')}
            cfg_path.write_text(json.dumps(saved, indent=2, ensure_ascii=False), encoding='utf-8')
        log.info('dossier ajouté : %s', d)
        deja = state.setdefault('backfill', {}).pop('fait', None)   # bilan déjà fait : relancé avec ce dossier
        gui_message("Dossier ajouté : " + d + "\n\n" + (
            "Ton bilan est relancé automatiquement avec ce dossier : l'avancement s'affiche dans ton espace "
            "d'ici une minute." if deja else
            "Pour y relire ton historique, clique sur « Analyser mon historique » dans ton espace."))

    def load_config():
        try:
            pc = up.rpc('pool_config', {'p_token': up.token})
            state['pool'] = pc
            log.info('joueur %s (%s), %d pseudos suivis dans ses groupes', pc['membre'],
                     ', '.join(pc['mes_pseudos']) or 'pseudos pas encore détectés', len(pc['pseudos']))
        except urllib.error.HTTPError as e:
            msg = http_error_message(e)
            log.warning('serveur : %s', msg)
            if 'jeton invalide' in msg:
                up.status['phase'] = 'erreur'
        except Exception as e:
            log.warning('config du pool indisponible (%s), utilisation du cache', e)
        pc = state.get('pool') or {}
        engine.salt = pc.get('salt', '')
        engine.members = set(pc.get('pseudos', []))
        return bool(pc)

    def agent_loop():
        while not load_config():
            log.error('impossible de joindre le serveur du pool : nouvel essai dans 60 s')
            if stop_evt.wait(60):
                return
        roots = watch_roots(cfg)
        log.info('agent v%s démarré, dossiers : %s', VERSION, ', '.join(map(str, roots)) or 'aucun')
        t_full = t_flush = t_hello = 0
        t_cfg = time.time()
        backfill = Backfill(state, up, engine)
        max_loops = int(os.environ.get('SPACEKO_MAX_LOOPS', '0'))  # pour les tests
        loops = 0
        while not stop_evt.is_set():
            now = time.time()
            try:
                if now - t_full >= SCAN_FULL:
                    roots = watch_roots(cfg)
                    watcher.full_scan(roots)
                    engine.housekeeping()
                    t_full = now
                watcher.poll()
                if now - t_hello >= HELLO_EVERY:
                    up.push(dict(type='hello', version=VERSION, host=socket.gethostname(),
                                 info=dict(dossiers=[str(r) for r in roots], fichiers=len(watcher.paths),
                                           comptes=winamax_accounts())))
                    t_hello = now
                if now - t_cfg >= CONFIG_EVERY:
                    load_config()
                    t_cfg = now
                if now - t_flush >= FLUSH_EVERY or len(up.queue) > 1000:
                    up.flush()
                    t_flush = now
                if backfill.wanted(up.backfill_req):
                    backfill.start(up.backfill_req, watch_roots(cfg), cfg['extra_folders'])   # dossiers à jour (ajout récent)
                backfill.step()
                tmp = state_path.with_suffix('.tmp')
                tmp.write_text(json.dumps(state, ensure_ascii=False), encoding='utf-8')
                os.replace(tmp, state_path)
            except Exception:
                log.exception('erreur inattendue (l\'agent continue)')
            loops += 1
            if max_loops and loops >= max_loops:
                break
            stop_evt.wait(SCAN_FAST)
        up.flush()

    worker = threading.Thread(target=agent_loop, daemon=True)
    worker.start()
    threading.Thread(target=update_loop, args=(cfg['web_url'], stop_evt), daemon=True).start()
    if '--console' in args or not run_tray(up, engine, cfg['web_url'], base / 'agent.log', stop_evt,
                                           welcome=cfg.get('_vient_d_etre_appaire'), add_folder=add_folder):
        if cfg.get('_vient_d_etre_appaire') and os.name == 'nt':
            gui_message(f"Installation terminée : agent relié au compte {cfg['_vient_d_etre_appaire']}.")
        worker.join()
    stop_evt.set()
    worker.join(timeout=10)


if __name__ == '__main__':
    main()
