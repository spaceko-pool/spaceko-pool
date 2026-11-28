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

## Signature du programme (avant d'ouvrir à des inconnus)

Sans signature, Windows affiche « Windows a protégé votre ordinateur » au premier lancement. L'utilisateur doit cliquer sur **Informations complémentaires**, puis **Exécuter quand même**, et certains antivirus peuvent bloquer le programme.

Pour supprimer ce message :
1. Souscris un certificat de signature de code, par exemple un service de signature en ligne compatible avec GitHub Actions, ou un certificat OV ou EV d'un fournisseur reconnu.
2. Ajoute l'étape de signature à l'endroit marqué dans `release.yml`.

## Limites connues

- Windows uniquement.
- Winamax uniquement : le Smash KO de Betclic n'est pas encore pris en charge.
- Les conditions d'utilisation (`CGU.md`, intégrées à `web/index.html`) sont un brouillon. Complète les mentions entre crochets, puis fais-les relire par un juriste.
