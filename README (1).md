# Space KO Pool

Pool de variance entre amis pour les tournois Space KO (Winamax).

```
supabase/schema.sql             base de données (à exécuter dans Supabase)
agent/spaceko_live.py           agent Windows (lit les historiques et envoie les KO)
agent/installer.iss             installateur (Inno Setup), sans droits administrateur
agent/icon.ico                  icône
web/index.html                  application web (comptes, groupes, règlements)
.github/workflows/release.yml   fabrication et mise en ligne automatiques
CGU.md                          conditions d'utilisation (brouillon)
```

## Ce que vivent tes joueurs

1. Ils cliquent sur ton **lien d'invitation**.
2. Ils saisissent un **prénom**, cochent les **conditions**, puis cliquent sur **Créer le compte**.
3. Ils cliquent sur **Télécharger et installer l'agent**, puis **double-cliquent** sur le fichier.

C'est tout :
- l'agent est relié à leur compte automatiquement ;
- leurs pseudos Winamax sont détectés tout seuls ;
- l'agent démarre avec Windows, avec un point vert près de l'horloge ;
- les mises à jour se font toutes seules.

---

## Mise en ligne (une seule fois, environ 30 minutes)

### 1. Mettre à jour la base Supabase

Dans ton projet Supabase existant : **SQL Editor**, puis **New query**. Colle tout `supabase/schema.sql` et clique sur **Run**.

Tu peux le lancer sur la base actuelle : elle est mise à jour sans perte de données, et ton compte et ton groupe sont conservés.

### 2. Créer le dépôt GitHub

1. Crée un compte sur **github.com**.
2. Clique sur **New repository** et nomme-le `spaceko-pool`.
   - **Public** : gratuit, mais le code est visible par tous.
   - **Private** : le code reste privé, mais la mise en ligne du site (GitHub Pages) depuis un dépôt privé demande l'offre **GitHub Pro**, environ 4 $/mois.
3. Sur la page du dépôt vide, clique sur **uploading an existing file**. Glisse **tout le contenu** du dossier (y compris le dossier `.github`), puis clique sur **Commit changes**.
4. Vérifie que le fichier `.github/workflows/release.yml` apparaît bien dans le dépôt. S'il manque, clique sur **Add file**, puis **Create new file**, tape le nom `.github/workflows/release.yml`, colle son contenu et valide.

### 3. Activer le site

Dans le dépôt : **Settings**, puis **Pages**. Dans **Source**, choisis **GitHub Actions**.

### 4. Renseigner les trois réglages

Dans le dépôt : **Settings**, puis **Secrets and variables**, puis **Actions**, onglet **Variables**, puis **New repository variable**. Crée ces trois variables :

| Nom | Valeur |
|---|---|
| `SERVER_URL` | `https://njkfersxcsqpqjfvhqfa.supabase.co` |
| `PUBLIC_KEY` | ta clé publique Supabase (`sb_publishable_…`) |
| `WEB_URL` | `https://TON-PSEUDO-GITHUB.github.io/spaceko-pool` |

### 5. Publier la première version

1. Dans le dépôt, clique sur **Releases**, puis **Draft a new release**.
2. **Choose a tag** : tape `v0.7.0`, puis **Create new tag**.
3. Clique sur **Publish release**.
4. L'onglet **Actions** montre la fabrication en cours (environ 5 minutes) :
   - compilation du programme ;
   - création de l'installateur ;
   - mise en ligne du site.

Une coche verte signifie que c'est en ligne.

### 6. Vérifier

1. Ouvre `WEB_URL` dans ton navigateur, clique sur **J'ai déjà un compte** et colle ton jeton actuel.
2. Arrête l'ancien agent : dans une invite de commande, tape `taskkill /IM SpaceKO_Live.exe /F`.
3. Dans ton espace, clique sur **Installer l'agent sur un autre PC**, puis lance le fichier téléchargé.
4. Le point vert apparaît près de l'horloge. Tu peux supprimer l'ancien dossier `Documents\Space Ko`.
5. Dans ton groupe, partie **Admin**, copie le **lien d'invitation** et envoie-le à ton collègue.

---

## Publier une mise à jour

1. Modifie le code, par exemple `agent/spaceko_live.py`, directement sur GitHub (icône crayon), puis **Commit changes**.
2. Crée une nouvelle **Release** avec un numéro plus élevé, par exemple `v0.7.1`.
3. Les agents de tous les joueurs se mettent à jour d'eux-mêmes dans les 6 heures. Le site est mis à jour en même temps.

Si tu modifies `supabase/schema.sql`, relance-le aussi dans Supabase (**SQL Editor**, puis **Run**).

## Bilan de l'historique (v0.9)

Dans son espace, chaque joueur peut cliquer sur **Analyser mon historique**. Son agent reçoit la demande en moins d'une minute, relit en arrière-plan tous ses fichiers Space KO, quelle que soit leur date (dossiers Winamax, PokerTracker 4 « Processed » et dossiers ajoutés), puis envoie uniquement les KO et les tournois. Une barre d'avancement s'affiche, et le bilan se remplit au fur et à mesure.

Le bilan, visible par le joueur seul, contient : ce que ses multiplicateurs lui ont rapporté ou coûté par rapport à leur moyenne (en € et en buy-ins), son rang de chance (ses KO rejoués des milliers de fois avec la table Winamax), ses multiplicateurs tirés face à ceux attendus, la courbe mois par mois et le détail par buy-in.

Les KO anciens ne comptent dans aucune pool : seuls ceux joués après l'arrivée dans un groupe y entrent. La relecture ne crée jamais de doublon, même relancée. Les KO de la toute dernière main d'un tournoi gagné restent sans multiplicateur tant que le token du vainqueur n'est pas traité.

## E-mails (v0.8)

L'e-mail est demandé à l'inscription. Il sert à trois choses : le **lien de connexion** (plus besoin de jeton pour changer d'appareil), le **mail de bienvenue** automatique et, pour ceux qui ont coché la case, les **nouveautés**. Les anciens comptes voient un bandeau « Ajoute ton e-mail » dans leur espace.

Les e-mails partent par **Brevo** (société française, gratuit jusqu'à 300 e-mails par jour).

1. Crée un compte sur **brevo.com**.
2. Va dans **Expéditeurs, domaines et IP dédiées**, puis **Expéditeurs**, et ajoute l'adresse qui enverra les e-mails. Brevo t'envoie un code pour la vérifier. Plus tard, avec un nom de domaine à toi (environ 10 € par an), tu pourras l'authentifier au même endroit : les e-mails arriveront moins souvent dans les indésirables.
3. Va dans **SMTP et API**, onglet **Clés API**, puis **Générer une nouvelle clé API**. Copie la clé (`xkeysib-...`) : elle ne s'affiche qu'une fois.
4. Dans Supabase, **SQL Editor**, puis **New query** : colle ce bloc avec tes valeurs, puis **Run**.

```sql
insert into secrets values ('brevo_key', 'xkeysib-COLLE-TA-CLE-ICI')
  on conflict (key) do update set value = excluded.value;
insert into settings values
  ('mail_from', 'ton-adresse-verifiee@exemple.fr'),
  ('mail_from_name', 'Space KO Pool'),
  ('web_url', 'https://spaceko-pool.github.io/spaceko-pool')
  on conflict (key) do update set value = excluded.value;
```

La clé reste dans la base, dans une table fermée : ni le site ni les joueurs ne peuvent la lire. Ne la mets jamais dans GitHub.

**Tester :** sur le site, clique sur « J'ai déjà un compte », puis saisis ton e-mail et clique sur « Recevoir un lien de connexion ». Le journal des envois est visible avec :

```sql
select created_at, kind, to_email, statut from mail_log order by id desc limit 20;
```

Le statut « non configuré » signifie que la clé ou l'adresse d'expédition manque. Si l'e-mail n'arrive pas alors que le statut est « envoyé », regarde dans Brevo, **Transactionnel**, puis **Logs**.

Si Supabase refuse d'activer l'extension d'envoi, va dans **Database**, puis **Extensions**, cherche **pg_net**, active-la et relance `schema.sql`.

### Envoyer une newsletter

1. Dans Supabase, lance la requête ci-dessous, puis clique sur **Export**, puis **CSV**. Seuls les joueurs qui ont coché la case y figurent.

```sql
select email as "EMAIL", name as "PRENOM", to_char(newsletter_at, 'YYYY-MM-DD') as "CONSENTEMENT"
from players where newsletter and email is not null order by created_at;
```

2. Dans Brevo, va dans **Contacts**, puis **Importer des contacts**, et importe le CSV dans une liste « Inscrits newsletter ». Un contact déjà désinscrit dans Brevo reste désinscrit, même s'il est réimporté.
3. Va dans **Campagnes**, puis **Créer une campagne e-mail**, et colle le contenu de `emails/newsletter_type.html` (éditeur, option « Coller votre code »). Objet et pré-en-tête conseillés sont notés en haut du fichier. Le lien de désinscription obligatoire est déjà dans le modèle.

Ne mets jamais dans une newsletter un joueur qui n'a pas coché la case : c'est interdit sans consentement.

## Signature du programme (avant d'ouvrir à des inconnus)

Sans signature, Windows affiche « Windows a protégé votre ordinateur » au premier lancement. L'utilisateur doit cliquer sur **Informations complémentaires**, puis **Exécuter quand même**, et certains antivirus peuvent bloquer le programme.

Pour supprimer ce message :
1. Souscris un certificat de signature de code, par exemple un service de signature en ligne compatible avec GitHub Actions, ou un certificat OV ou EV d'un fournisseur reconnu.
2. Ajoute l'étape de signature à l'endroit marqué dans `release.yml`.

## Limites connues

- Windows uniquement.
- Winamax uniquement : le Smash KO de Betclic n'est pas encore pris en charge.
- Les conditions d'utilisation (`CGU.md`, intégrées à `web/index.html`) sont un brouillon. Complète les mentions entre crochets, puis fais-les relire par un juriste.
