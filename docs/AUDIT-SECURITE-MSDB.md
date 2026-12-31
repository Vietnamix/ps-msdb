# Audit de sécurité : export, import et comparaison de msdb, version 1.7

> Porte sur la version 1.7 en 42 fichiers, dont `Msdb-ToutEnUn.ps1` réunit le code. Pour le fichier unique, voir le tableau du guide.

| | |
|---|---|
| Version auditée | 1.7 : trois commandes et 39 fichiers de fonctions, 15 374 lignes |
| Empreinte | SHA-256 de `EMPREINTES.txt` : `BB876A0C59F1153B89314C8ECACDC4C0D7BB20BA388D6C7B06A8A3B877CE4C71`. Les 42 fichiers qu'il cite sont exacts |
| Date | 31/12/2026, mis à jour à 07 h 28 |
| Auditeur | claude-opus-5-6, indépendant : il n'a écrit aucun de ces scripts |
| **Avis** | **Utilisable. Aucun écart critique, élevé ni moyen. Douze faibles, chacun avec sa parade, partie 2** |

## 1. Pas prouvé

- **Le banc d'essai, sur de vrais serveurs, est fini.** État de 07 h 27, d'après `RESULTATS-BANC.md` : 656 contrôles bons avec la 1.7, 5 faux, de quatre causes. Joués avec elle : 2016 SP3, 2014 SP3 (édition Express, sans l'Agent) et 2022 vers 2025, de l'export au retour en arrière ; instance nommée ; serveur en français ; nouveau serveur déjà réglé, ou qui a déjà des éléments du même nom ; import coupé à 10, 50 et 90 %, connexion perdue, serveur redémarré ; deux imports en même temps, le second refusé ; import avec tous les accords ; 35 différences faites exprès ; gestes d'un administrateur après l'import, ses propres éléments gardés au retour en arrière ; saisie des mots de passe ; déclencheur caché ; service sous `LocalSystem` ; export incomplet ; deux exports du même serveur, et la réactivation avec le second ; commandes lancées dans le mauvais ordre, sans rien changer au serveur ; import lancé sur l'ancien serveur, export modifié, empreinte fausse ou compte sans droits, refusés ; tables de msdb falsifiées, nommées sans que leur code s'exécute.
- **Les quatre causes des cinq faux :**
  - une commande saine est abîmée si `sqlcmd` ou `bcp` la précède sur la même ligne : `forfiles /P D:\Sauvegardes` devient `forfiles /P MOT_DE_PASSE_A_SAISIR`. Rejoué, essai `28`. Le travail est cité et reste coupé ; à la saisie, taper ce qui manque, relevé sur l'ancien serveur ;
  - un mot de passe écrit entre accolades, dans une connexion ODBC, est à retaper avec ses accolades ; la question ne le montre pas ;
  - cas rare : si le dernier travail importé a été supprimé à la main, `-Annuler` laisse le proxy, ses accès et son credential, et les nomme. Les retirer à la main : sinon, des comptes de l'ancien serveur gardent l'accès à ce proxy ;
  - cas rare : si la msdb du nouveau serveur a été restaurée, puis l'import refait, `-Annuler` laisse l'opérateur de secours de l'Agent, que SQL Server refuse de supprimer, et le nomme. Le retirer à la main.
- **Pas rejoués avec la 1.7** : 500 travaux et disque plein, bons en 1.0 ; Windows en turc, bon en 1.4 ; import coupé depuis une source 2022, jamais joué.
- **S19** : montré par ce que le script envoie à un serveur simulé. Ni le défaut, ni sa correction ne sont joués sur un vrai serveur ; l'effet vient de la documentation de Microsoft.
- **S16, S17, S22, S23, S27, S28, S29 et la correction de S18** : lus dans le code, pas essayés par moi.
- **Droits minimaux** (partie 5) : lus dans le code et dans le script de Microsoft qui construit msdb. Aucun essai avec un compte limité, sauf le refus.
- **CVE-2026-47295** : les numéros des versions corrigées viennent des scripts. Je ne les ai pas vérifiés chez Microsoft.
- **Domaine Windows** : aucun essai avec un vrai compte de domaine, ni avec un domaine qui ne répond pas.
- **Attaques pendant l'export** : l'instant choisi par l'attaquant est simulé dans le même programme.
- **Formes de mots de passe** : 461 commandes et 37 paquets essayés, puis 181 commandes pour les derniers cas de S21. Aucune liste n'est complète. Les commandes qui ressemblent à des outils d'attaque n'ont pas été essayées : la protection de ce PC les refuse, je ne l'ai pas contournée.
- **Tableur** : le fichier `CORRESPONDANCES.csv` n'a pas été ouvert dans un vrai tableur.
- **Guide** : j'ai lu son projet, puis, dans son état de 06 h 43, ses précautions et sa liste de ce qui n'est pas prouvé. Pas le reste.

## 2. Les écarts qui restent

**Pourquoi c'est sensible.** L'import rejoue, avec les droits `sysadmin` du nouveau serveur, des textes venus de l'ancien. Un compte ordinaire de l'ancien serveur peut donc essayer d'y glisser son code. Et le dossier d'export décrit tout le serveur.

**Gravité.** Élevée : un compte ordinaire peut devenir administrateur si l'administrateur fait un geste normal. Moyenne : il faut en plus une condition peu courante, ou le gain est limité. Faible : il faut plusieurs conditions, ou il n'en sort qu'une gêne.

Les numéros S1 à S18 viennent de mon audit de la 1.2, S19 à S26 de ceux de la 1.4 à la 1.7. La partie 6 dit ce que chacun est devenu. S27, S28 et S29 viennent d'un autre relecteur, qui les a trouvés dans la 1.6 sous les noms B5, B6 et B8 : **tous trois touchent encore la 1.7**, je l'ai vérifié dans son code.

Partout dans ce document, `31:173` veut dire `fonctions\31-....ps1`, ligne 173.

| N° | Gravité | Écart | Parade, sans changer le script |
|---|---|---|---|
| S11 | faible | L'empreinte d'un export peut être imitée à l'œil ; `-Empreinte` reste facultatif | donner `-Empreinte` à chaque commande |
| S15 | faible | Quelques signes invisibles passent encore dans les noms affichés | voir le tableau |
| S16 | faible | Sur une clé USB, rien ne peut se vérifier ; le script avertit seulement | travailler sur un disque du serveur |
| S17 | faible | Une table de `dbo` qu'un simple compte peut modifier est lue avec vos droits | voir le tableau |
| S19 | faible | Une procédure déjà là, identique, dans un schéma qui a changé de propriétaire : son ancien utilisateur reçoit le droit de l'exécuter | créer le schéma avec son propriétaire : `CREATE SCHEMA app AUTHORIZATION bob;` |
| S21 | faible | Quelques écritures de mot de passe restent en clair dans l'export, sans être citées | contrôle 1, puis la commande donnée sous S21, avant toute copie du dossier |
| S22 | faible | Joués à la main, les fichiers `.sql` ne demandent aucun accord ; leur en-tête et le guide le disent | passer par `Importer-Msdb.ps1`, ou retirer chaque lot marqué `ATTENTION` |
| S23 | faible | Un login SQL du même nom, mais d'une autre équipe, reçoit les droits de l'ancien | contrôle 2 |
| S26 | faible | Un simple compte peut faire durer l'export des heures | chercher l'étape la plus longue |
| S27 | faible | `-Annuler` retire aussi ce que vous avez supprimé puis refait à la main sous le même nom : rôle, utilisateur, droit, accès à un proxy. Un opérateur ou un compte de courriel changé depuis l'import part aussi. `51:189-205`, `54:637-649` | sauvegarder msdb, lancer `-Annuler` seul et lire « À RETIRER » avant d'ajouter `-Executer` |
| S28 | faible | `-SaisirSecrets`, sans import noté dans ce dossier, propose aussi les comptes qui existaient déjà : le mot de passe que vous tapez remplace le leur. Il peut aussi écrire dans l'étape d'un travail du même nom, venu d'un autre ancien serveur. `56:194` | le lancer après l'import, avec le même dossier ; laisser vide ce qui ne doit pas changer ; finir la saisie d'un ancien serveur avant d'importer le suivant |
| S29 | faible | Seul le dossier d'export est contrôlé, pas son dossier parent. Qui peut y renommer un dossier peut remplacer tout l'export ; le script avertit si le nouveau appartient à un simple compte, sans le refuser. `31:295-321` | réserver aussi le dossier parent aux administrateurs, et donner `-Empreinte` à chaque commande : un export remplacé est alors refusé |

### Contrôles à jouer avant l'import

Ces requêtes ne changent rien. Toute ligne rendue est à lire.

```sql
USE msdb;
-- Contrôle 1. S21 : sur l'ancien serveur. Étapes qui donnent un texte à un programme ou à une procédure : est-ce un mot de passe ?
-- Celles qui portent une forme connue viennent en premier.
SELECT f.forme, j.name AS travail, s.step_id AS etape, s.subsystem AS genre, s.command AS commande
FROM dbo.sysjobs AS j
JOIN dbo.sysjobsteps AS s ON s.job_id = j.job_id
CROSS APPLY (SELECT s.command COLLATE Latin1_General_CI_AI AS t) AS c
CROSS APPLY (SELECT CASE
        WHEN c.t LIKE N'%ConvertTo-SecureString [^-$("'']%' THEN N'1. ConvertTo-SecureString sans guillemets'
        WHEN c.t LIKE N'%[-/]password[0-9]:%' OR c.t LIKE N'%[-/]p[0-9]:%' THEN N'2. /Password1:'
        ELSE N'3. à lire' END AS forme) AS f
WHERE s.subsystem NOT IN (N'TSQL', N'Distribution', N'LogReader', N'Merge', N'Snapshot', N'QueueReader')
    OR c.t LIKE N'%xp[_]cmdshell%' OR c.t LIKE N'%sp[_]OA%' OR c.t LIKE N'%EXEC%''%'
ORDER BY f.forme, j.name, s.step_id;
-- Contrôle 2. S23 : à jouer sur les DEUX serveurs, puis comparer. Même nom, autre identifiant : ce n'est pas le même compte.
SELECT l.name AS login_sql, CONVERT(varchar(100), l.sid, 1) AS identifiant, IS_SRVROLEMEMBER(N'sysadmin', l.name) AS administrateur
FROM sys.sql_logins AS l WHERE l.name NOT LIKE N'##%';
```

### S21, faible. Les mots de passe que l'export ne signale pas

Sur 461 commandes essayées, 370 voient leur mot de passe masqué et 59 sont citées « à relire ». Les 32 autres restent en clair dans `61-travaux.sql`, et rien ne le dit. S'y ajoutent les trois premiers cas ci-dessous, signalés par un autre relecteur sur la 1.6 et rejoués par moi sur la 1.7, hors de ce compte. Partout, `x` est le mot de passe.

- **Valeur qui commence par `$` ou `@`** : le script la prend pour une variable. Avec `$`, dans une option entre guillemets : `sqlcmd -U appli "-P$x"`, et de même `bcp`, `7z`, `rar`, `mysqldump`. Avec `$` ou `@`, derrière `/P` ou `/p:` : `dtexec /U appli /P $x`, l'étape SSIS du même genre, `envoi.exe /u:appli /p:$x`. Les écritures courantes restent masquées : `sqlcmd -P $x`, `-P "$x"`, `PASSWORD = '$x'`, `Invoke-Sqlcmd -Password '$x'`.
- **`sqlcmd -E` sur la même ligne** : le script y voit la preuve qu'aucun mot de passe n'est écrit. `envoi.exe /u:appli /p:x & sqlcmd -E ...` et `dtexec /U appli /P x && sqlcmd -E ...` ne sont donc pas cités. Seuls, ou sur une autre ligne, ils le sont.
- **Autres écritures** : `EXEC sp_password @new = 'x'`, un commentaire comme `-- mot de passe de sa = x`, `sshpass -p x`, `redis-cli -a x`, et `app.exe /password:*x`, une valeur qui commence par une étoile.
- **Étape PowerShell** : `ConvertTo-SecureString` suivi d'un mot de passe **sans guillemets** n'est pas cité. Entre guillemets ou apostrophes, il est masqué.
- **Outils qui comparent deux serveurs** : `/Password1:x`, `/p1:x`.
- **Programme ou procédure de vos équipes** qui reçoit le mot de passe sans un mot pour l'annoncer : `cscript x.vbs bob x`, `EXEC dbo.Envoyer 'bob', 'x'`.
- **Rares** : `isql -v Source bob x`, `bitsadmin /setcredentials`, `sqllitespeed -K x`, `wzzip -sx`, `<add key="Password" value="x"/>` et `$secret = @'x'@` en PowerShell, `WinSCP /parameter bob x`, `curl` avec `?code=x` ou `apikey: x`, `sp_OAMethod @o, 'Connect', NULL, 'srv', 'bob', 'x'`, connexion FTP de SSIS `srv:21.bob.x`.

Un cas voisin est annoncé : dans `sqlcmd ... & envoi.exe -Password x`, la marque se pose au mauvais endroit et `x` reste à côté, mais la liste demande de relire toute l'étape. Les enchaînements les plus courants, `bcp` ou `sqlcmd` puis 7-Zip, `curl`, WinSCP ou `net use`, sont bien masqués.

- *Gravité* : faible. Il faut à la fois une de ces écritures et quelqu'un qui lise un dossier réservé aux administrateurs.
- *Où* : `03-Masquage-Commandes.ps1`, le filet « à relire », dont `03:400-401` pour `$`, `@` et `-E` ; `02-Masquage-Regles.ps1`, lignes 111 et 116, pour les options entre guillemets. Essais `01`, `16`, `18`, `20`, `21`, `23`, `24`, `28` et `29`.
- *Correction* : dans une ligne de commande, `$x` et `@x` ne sont pas des variables : citer l'étape. Juger à part chaque commande d'une même ligne. `ConvertTo-SecureString` et `/Password1:` se règlent d'une ligne chacun. Pour le reste, aucune liste n'y peut rien ; l'aide et le guide l'écrivent.
- *Parade* : contrôle 1 sur l'ancien serveur. Puis, avant toute copie du dossier d'export, cette commande, avec le chemin de votre export. Relire chaque ligne rendue, même celles qui portent `MOT_DE_PASSE_A_SAISIR`. Un mot de passe trouvé là est à changer, et le dossier à traiter comme un mot de passe.

```powershell
Select-String -Path 'D:\Migration\msdb_SRV1_20261230_180000\*.sql' -Encoding UTF8 -Pattern '["\s](-h?p|/p|-a |-k |[-/]u(ser)?[ :=])|pass|pwd|_pw|mdp|jeton|token|secret|--user|-key|[its]key|-cl[eé]|cred|authenticate|plaintext|\bftp|://'
```

Je l'ai jouée sur trois petits exports faits par la vraie 1.7, devant un serveur simulé (essais `27`, `serie12` et `serie13`) :

- 28 commandes dont l'export ne dit rien : elle en retrouve 24. Les quatre autres n'ont aucun signe : `cscript x.vbs bob x`, `EXEC dbo.Envoyer 'bob', 'x'`, `isql -v Source bob x`, `wzzip -sx`. Le contrôle 1 montre ces étapes-là.
- 5 mots de passe dans des commandes enchaînées : elle retrouve les 5.
- Aucun mot de passe : 12 lignes à relire pour rien, dont une seule dans `61-travaux.sql`.

### Le détail

| N° | Écart et scénario | Où | Correction, ou parade |
|---|---|---|---|
| S11 | Qui peut écrire dans le dossier d'export peut essayer des millions de listes, jusqu'à imiter le début et la fin de l'empreinte notée. Une ligne `msdb.bak` au choix est encore acceptée si l'export a été fait sans `-Sauvegarde` : l'auteur la garde exprès, une règle plus stricte refusait des dossiers sains. Essai `15`, partie D | `31:84` | parade : `-Empreinte` compare les 64 caractères de la liste entière, avec chaque commande |
| S15 | Toute la catégorie « format » d'Unicode est remplacée, sauf U+00AD. Passent aussi U+034F, U+FE0F et quelques espaces : deux noms différents peuvent encore paraître identiques. Essais `04` et `16` | `01:43` | ajouter ces signes à la liste. Parade : en cas de doute, comparer l'identifiant du travail |
| S16 | Corrigé pour `ALL SERVICES` et les comptes inconnus. Sur une clé USB sans droits, un journal d'état est encore suivi ; l'écran avertit | `08:183` | parade : un disque du serveur, dans un dossier réservé. Et ne jouer les trois commandes qui réparent un journal que s'il s'appelle bien `import_<serveur>.etat` |
| S17 | Laissé tel quel, et dit par l'auteur. Un simple compte qui a `ALTER` sur une table de `dbo` peut y mettre, entre le contrôle et la lecture, une colonne calculée qui appelle sa fonction. Lu | `23:365-371` | relire les colonnes juste avant, sous verrou. Parade : exporter quand personne d'autre ne travaille dans msdb |
| S19 | Corrigé quand les deux objets diffèrent : rien n'est créé ni donné. Reste un cas étroit : la procédure `app.p` de bob est déjà sur le nouveau serveur, au mot près, mais le schéma `app` y appartient à `dbo`. C'est ce qui arrive si vous l'avez recréé à la main par `CREATE SCHEMA app;`. L'import redonne à bob le droit de l'exécuter, et ce qu'il y a écrit agit alors avec les droits de `dbo`. La ligne `DIFFÉRENT` du schéma le laisse voir. `serie11` | `52:336-340` | refuser aussi le droit sur un objet quand son schéma diffère. Parade : dans la simulation, lire chaque ligne `DIFFÉRENT` qui cite un schéma, et lui rendre son propriétaire avant d'importer |
| S22 | Joués dans SSMS, `20`, `40`, `50`, `80`, `90`, `95`, `96` et `97` rendent `db_owner`, ouvrent un proxy à tous ou créent du code, sans rien demander. L'en-tête de chaque fichier et le guide demandent de retirer d'abord les lots marqués `ATTENTION`. Lu | `07:42-45` | parade : `Importer-Msdb.ps1`, qui demande chaque accord |
| S23 | L'import reconnaît un login à son nom. Si `appli` est, sur le nouveau serveur, le login SQL d'une autre équipe, il reçoit les droits de l'ancien `appli`. Sans objet pour un compte Windows. Laissé, et dit par l'auteur. Le script dit au moins quand ce login est administrateur ici et ne l'était pas là-bas. Lu, et `serie10` | `51:109-128` | comparer l'identifiant. Parade : contrôle 2, ou migrer les logins avec leur identifiant, comme le guide le demande |
| S26 | Chaque texte entre guillemets d'une étape est examiné. Un membre de `SQLAgentUserRole` peut créer une étape qui en porte des milliers : mesuré, 100 s pour 30 000 caractères ; la durée suit la taille, un million demanderait une heure (calculé). L'export n'est pas faussé, seulement long ; l'interrompre ne laisse rien sur le serveur. Essai `22` | `03:147-220` | limiter le temps passé par étape, et citer celle qui le dépasse. Parade : `SELECT TOP (5) job_id, step_id, LEN(command) FROM msdb.dbo.sysjobsteps ORDER BY LEN(command) DESC;` |

## 3. La grille A à G

**49 contrôles : 46 conformes, 2 écarts, 1 à contrôler au banc.** Preuves : **L** lu dans le code de la 1.7 ; **H** essai hors serveur, joué par moi sur la 1.7 ; **Banc** essai sur de vrais serveurs, avec la version des scripts qui y a été jouée.

### A. Droits, connexion, bon serveur

| N° | Contrôle | Verdict | Preuve |
|---|---|---|---|
| A1 | L'export ne fait que lire l'ancien serveur | CONFORME | L `05:196-240`, `40:363-388`. Banc 1.7 : sources 2016 et 2014 inchangées ; 206 instructions tracées, 0 écriture |
| A2 | L'import refuse l'ancien serveur | CONFORME | L `50:117-140`. H : code 2, 0 lot envoyé. Banc 1.7 : refusé, 0 changement |
| A3 | Droits exigés, vérifiés au départ | CONFORME, avec réserve | L `40:108`, `50:137`, `Comparer-Msdb.ps1:92`. H et banc 1.7 : refus, code 2. Réserve : `sysadmin` n'est indispensable qu'à l'import (partie 5) |
| A4 | Aucun mot de passe en paramètre, ni dans la chaîne de connexion | CONFORME | L `04:46-57`, `56:261-282`. H : 0 témoin dans le texte SQL, 3 en paramètre |
| A5 | Liaison chiffrée ; certificat non vérifié seulement sur demande, et dit | CONFORME | L `04:9-20`, `:48-51`, `Importer-Msdb.ps1`. H : 10 adresses |
| A6 | Chaque table de msdb est vérifiée par le catalogue avant d'être lue | CONFORME, avec réserve | L `05:129-240`, `40:100-121`. Le script le fait aussi avant de lire la cible. H : objet piégé, export refusé. Banc 1.7 : tables nommées, code du piège non exécuté. Réserve : S17 |

### B. Injection : aucun texte de l'ancien serveur ne devient du code

| N° | Contrôle | Verdict | Preuve |
|---|---|---|---|
| B1 | Apostrophes doublées, ou paramètres SQL | CONFORME | L `06:24-83`. H : 605 textes hostiles, 0 changé |
| B2 | Noms entre crochets, `]` doublé | CONFORME | L `06:150-163`. H : 14 noms, 896 lots, 588 textes dynamiques, 658 retraits, 0 faute ; comptes coupés compris |
| B3 | Aucun nom dans un commentaire | CONFORME | L `07:54-55` : seuls le genre et l'accord, écrits par le script, y sont. H, même essai |
| B4 | `GO`, `:r`, `!!` et `$(...)` restent du texte | CONFORME | L `06:20-44`. H, même essai. Banc 1.7 : noms piégés, rien d'exécuté. Non rejoué à la main dans SSMS ni avec sqlcmd |
| B5 | Commandes longues, ni coupées ni tronquées | CONFORME | L `06:46-83`. H : jusqu'à 300 000 caractères |
| B6 | UTF-8 avec BOM ; aucun passage par ANSI | CONFORME | L `01:11`, `06:34-37`. H : U+02BC, U+2019 et U+FF07 intacts. BOM sur 42 fichiers sur 42. Banc 1.7 : export identique en français et en anglais ; en turc, banc 1.4 |
| B7 | Un nom ne choisit jamais un chemin de fichier | CONFORME | L `01:260-268`, `40:160`, `33:62` |
| B8 | Aucun bloc de script fabriqué avec des données | CONFORME | S2 est fermé : L `01:59-69`. H, essais `09`, `09b` et `15` : noms, dossiers et déclencheurs piégés, aucun code exécuté. Ni `Invoke-Expression`, ni `Import-Clixml` |
| B9 | Modèles `{nom}` remplacés en une passe | CONFORME | H : nom `{0}{1}{name}${x}$1`, 0 faute |

### C. Montée de droits sur le nouveau serveur

| N° | Contrôle | Verdict | Preuve |
|---|---|---|---|
| C1 | Propriétaire absent : travail non créé, jamais donné à `sa` | CONFORME | L `06:192-209`, `51:109-128` |
| C2 | Travaux, alertes et stratégies créés désactivés | CONFORME | L `15:548`, `16:77`, `18:237` ; déclencheur DDL aussi, `22:552-572`. H : 0 activation envoyée. Banc 1.7 : 0 actif après import, aucun travail parti seul |
| C3 | Aucun membre ni droit qui mène à `sysadmin` sans un oui | CONFORME, avec réserve | S7 est fermé. Les rôles forts et 18 droits directs demandent l'accord : H, essais `04` et `15`. Homonymes différents : rien n'est créé ni donné, H, `serie8` à `serie10`. Banc 1.7 : `CONTROL`, `ALTER ANY ROLE` et `UPDATE` sur `sysjobsteps` attendent l'accord, personne n'est remis dans `db_owner`. Réserves : S19, et S22 pour les fichiers joués à la main |
| C4 | `db_ssisadmin`, `dc_admin`, etc. listés avant d'être rendus | CONFORME | L `11:10-20`. `SQLAgentOperatorRole` est rendu, mais cité |
| C5 | Droits de `public` et `guest`, profils et proxys publics : signalés, pas remis en silence | CONFORME | S9 et S13 sont fermés : L `11:300-328`, `52:379-384`. H, essais `04`, `10` et `15` : deux accords pour un droit fort. Banc 1.7 : proxy ouvert à `public` en attente, refus sur `guest` et sur `public` remis, droit retiré à `public` cité |
| C6 | Procédures et déclencheurs ajoutés : montrés, jamais sur une table de Microsoft | CONFORME, avec réserve | S1 et S3 sont fermés : L `22:406-464`, `:535-551`, `23:147-172`. H, essai `16` : `EXECUTE AS SELF` sous quatre écritures, refusé. Banc 1.7 : tous les accords donnés, 0 déclencheur sur une table de Microsoft. Réserve : ce code est à relire avant `-AvecObjetsAjoutes`, un script ne juge pas ce qu'il fait |
| C7 | Proxy : même login, mêmes sous-systèmes ; absent, travail non créé | CONFORME | S6 est fermé : L `12:141-148`, `51:36-39`, `52:409-479`. H : homonyme à la casse près, rien n'est donné. Banc 1.7 : proxy, credential et rôle homonymes, rien n'est donné |
| C8 | Étapes sans proxy listées | CONFORME | L `15:738-743` |
| C9 | Travaux d'un serveur maître pas recréés en silence | CONFORME | L `15:21-34` |
| C10 | Jetons dans les alertes : signalés, sous accord | CONFORME | L `12:343-369`, `54:463-470` : même le retour en arrière demande l'accord |

### D. Mots de passe et données personnelles

| N° | Contrôle | Verdict | Preuve |
|---|---|---|---|
| D1 | Mots de passe SMTP et de credential jamais dans un fichier, un journal ou à l'écran | CONFORME | L `10:58-78`, `13:86-100`. H : 3 saisies, 0 témoin à l'écran, 0 dans le dossier. Banc 1.7 : 25 saisies, rien à l'écran ni sur le disque ; aucun de ces mots de passe dans l'export |
| D2 | Mots de passe écrits dans une commande : signalés, jamais affichés | **ÉCART** | S21, faible, où passe aussi ce qui reste de S5. S4, S24 et S25 sont fermés. H : 461 commandes, 370 masquées, 59 « à relire », 32 ni l'un ni l'autre ; 151 mots de passe à signe spécial : 149 masqués en entier, 2 cités. Banc 1.7 : un seul témoin en clair, celui de S25, et il est cité |
| D3 | Le guide dit ce que contient le dossier d'export et quand le supprimer | CONFORME | Projet de guide, étape 3 et partie « Après » |
| D4 | Aucun mot de passe envoyé au serveur avant la sauvegarde de msdb | CONFORME | L : l'export n'en envoie aucun |
| D5 | Paquets SSIS et plans : protection dite, contenu jamais affiché, mot de passe en clair écarté | CONFORME, avec réserve | L `17:49-116`. H, essai `01` : 37 paquets sur 37 écartés, 4 sans secret repris. Réserve : aucune liste de formes n'est complète |

### E. La copie de l'ancienne msdb

| N° | Contrôle | Verdict | Preuve |
|---|---|---|---|
| E1 | `guest` retiré, accès réservé, puis lecture seule | CONFORME | L `57:329-361`. Banc 1.7 : `RESTRICTED_USER`, `guest` n'entre pas |
| E2 | `TRUSTWORTHY` et `DB_CHAINING` coupés | CONFORME | L `57:340`, `:396`. Banc 1.7 |
| E3 | Service Broker coupé | CONFORME | L `57:340`. Banc 1.7 |
| E4 | Jamais la vraie msdb, jamais d'écrasement | CONFORME | L `57:99-122`, `:314`. H : nom `msdb` refusé. Banc 1.7 : la vraie msdb n'a pas bougé |
| E5 | Correctif de CVE-2026-47295 exigé | CONFORME | L `57:11-23`, `:139-153`. H et banc 1.7 : 17.0.1000.7 refusée, code 2 |
| E6 | Date de suppression de la copie demandée | CONFORME | L `57:93-95`. Projet de guide : six mois au plus |
| E7 | Restauration sous un autre nom prouvée | CONFORME | Banc 1.7 : 2016 SP3, 2014 SP3 et 2022 |
| E8 | Objets piégés cherchés avant et après la sauvegarde | CONFORME | L `40:56-59`, `:250-262`. S12 est fermé : la sauvegarde appartient aux administrateurs, son empreinte est comparée à celle de l'inventaire (`40:301-317`, `31:82-88`). Les déclencheurs de la copie sont coupés avant tout autre ordre, `57:339`. H : piège posé pendant la sauvegarde, elle n'est pas retenue. Banc 1.7 : déclencheur caché, 0 exécution à l'export et à la restauration. Sur un vrai serveur 2025, l'ordre qui coupe les déclencheurs n'en fait partir aucun |

### F. Intégrité entre les deux serveurs

| N° | Contrôle | Verdict | Preuve |
|---|---|---|---|
| F1 | Un `.sql` ajouté n'est jamais joué | CONFORME | L `31:453-502`. H : lot ajouté, jamais envoyé |
| F2 | Empreintes vérifiées, et c'est le contenu vérifié qui est joué | **ÉCART** | S11, faible. Le texte joué est toujours celui de l'inventaire : L `31:504-533`. H : `.sql` changé d'un signe, refusé ; `msdb.bak` changée, refusée. Banc 1.7 : fichier changé, refusé ; empreinte fausse donnée à `-Empreinte`, refusée |
| F3 | L'empreinte est à noter ailleurs | CONFORME | L `40:578-581`. Projet de guide : étape 3, puis `-Empreinte` dans chaque commande de l'import et de la bascule |

### G. Sûreté d'exécution

| N° | Contrôle | Verdict | Preuve |
|---|---|---|---|
| G1 | Rien d'existant n'est supprimé ni écrasé | CONFORME, avec réserve | L : suppressions dans `54` seulement (`-Annuler`) ; `52:563-612`. Banc 1.2 : droits, réglages et profil choisis par l'administrateur, gardés. Banc 1.7 : cible non vide, rien n'est changé ; après le retour en arrière, 0 différence avec l'état d'avant. Réserves : S27 et S28 |
| G2 | Un travail est créé en entier ou pas du tout | CONFORME | L `06:257-266`. Banc 1.7 : tué à 10, 50 et 90 %, 0 travail à moitié créé, et la reprise donne le même résultat |
| G3 | La simulation n'écrit rien | CONFORME | H : 0 lot envoyé, 0 fichier créé. Banc 1.7 : 0 différence |
| G4 | Une erreur n'est jamais avalée | CONFORME | H : famille illisible, export code 2, import refusé. Banc 1.7 : export incomplet, 8 contrôles bons ; connexion perdue ou serveur redémarré, code 2 |
| G5 | L'export ne bloque pas la production | à contrôler au banc | L `04:78` : 15 s de verrou au plus, priorité la plus basse. Jamais mesuré sous charge |
| G6 | La comparaison regarde le contenu, et dit ce qu'elle n'a pas pu lire | CONFORME | L `30:61-161`. H : cible vide, 55 écarts. Banc 1.7 : 35 différences faites exprès, 35 vues |
| G7 | Fonctionne depuis 2014 et 2016, avec PowerShell 5.1 | CONFORME | Banc 1.7 : 2016 SP3, 2014 SP3 en édition Express, et 2022, de l'export au retour en arrière ; instance nommée. H : 135 requêtes en grammaire 2014, 0 faute |
| G8 | Pas d'écriture directe dans une table de Microsoft sans raison écrite | CONFORME | L `17:482` : un seul `UPDATE`, faute de procédure, dit dans le guide |

## 4. Les six thèmes

**Injection par un nom : bon.** J'ai reconstitué ce que SQL Server exécuterait vraiment, à deux niveaux, pour toutes les familles : 0 faute. Les commandes PowerShell que l'administrateur copie sont sûres : quatre noms de travaux et cinq dossiers essayés, piégés pour la plupart, aucun code n'est parti.

**Secrets : bon, avec une limite.** Les mots de passe SMTP et ceux des credentials ne sortent jamais. La saisie ne laisse rien à l'écran ni sur le disque. Les formes signalées par AUD-1, AUD-3, S4, S24 et S25 sont toutes masquées ou citées. Restent des écritures rares, et ce qu'aucune liste ne couvrira (S21). **Traiter le dossier d'export comme un mot de passe.**

**Droits minimaux : voir la partie 5.**

**Tables piégées : bon.** Les tables de Microsoft sont contrôlées par le seul catalogue avant chaque lecture, sur l'ancien serveur comme sur le nouveau. Une table ajoutée est lue sous l'identité de son propriétaire. Reste un cas étroit (S17).

**Fichiers d'export et leurs droits : bon.** Le dossier naît réservé, d'un seul geste. Il appartient au groupe des administrateurs, comme la sauvegarde et le journal d'état ; celui qui lance le script n'a en propre que la lecture. Un journal que d'autres peuvent écrire est refusé, et les trois commandes qui le réparent marchent. Le dossier des scripts est contrôlé à chaque lancement. Le dossier parent de l'export, lui, ne l'est pas (S29).

**Empreintes : la chaîne tient si l'on donne `-Empreinte`.** Sans elle, tout repose sur l'œil de l'administrateur (S11). Même chose pour les scripts : avant de les débloquer, comparer `Get-FileHash EMPREINTES.txt` à l'empreinte écrite en tête de ce document.

### Ce que les nouveautés, depuis la 1.3, pouvaient ouvrir

| Nouveauté | Ce que j'ai essayé | Résultat |
|---|---|---|
| Ordre `ENABLE TRIGGER` donné à copier | 19 noms, dont `x] ON DATABASE; DROP TABLE t; --` | 6 ordres, tous justes ; 13 refusés, SSMS conseillé à la place |
| `97-declencheurs-ddl.sql` | le lot, et `EXECUTE AS SELF` dans un déclencheur | coupé dans la transaction qui le crée ; `SELF` refusé |
| Recherche des procédures appelées, sur l'ancien serveur | noms de bases et de procédures piégés dans des étapes | 11 requêtes, un seul `SELECT` chacune, 0 faute |
| Opérateur de secours (`sp_update_operator`) | les 14 noms piégés | 0 faute |
| Compte recréé coupé (`REVOKE CONNECT`) | les 14 noms piégés | 0 faute. Banc 1.7 : il n'entre pas |
| Journal d'état aux administrateurs | droits du fichier neuf, puis les trois commandes `icacls`, dans quatre dossiers dont trois piégés | bon ; journal accepté ensuite |
| Preuve par les travaux (`34-Preuves.ps1`) | lu ; `serie2` et `serie3` | un journal falsifié est refusé, sans changement |
| Lignes `À PRÉVOIR` | textes qui portent le caractère Échap | bon : tout ce qui va à l'écran et au journal est nettoyé |
| Règle des homonymes | schéma, table, profil de courriel, droit sur un schéma entier | rien n'est créé ni donné sur ce qui diffère, un refus est remis. Reste **S19**, un cas étroit |
| Commande `-Seulement` à plusieurs noms | cinq noms piégés | bon : une seule commande, cinq noms exacts |
| Règles de masquage récrites | textes ordinaires, sans aucun mot de passe : les 1 651 lots du script de Microsoft qui construit msdb, et 42 fichiers PowerShell | 2 lots et 6 fichiers touchés à tort : du code qui fabrique ou cherche un mot de passe. C'est dit, jamais tu. 98 s pour 2,3 Mo |
| Empreinte relevée après la saisie, garde des proxys au retour en arrière | lu | aucun texte du serveur n'y devient du code ; seul un journal réservé est écrit |

## 5. Droits minimaux de chaque commande

Le script exige `sysadmin` partout. Voici ce que chaque geste demande vraiment.

| Commande | `sysadmin` indispensable ? | Pourquoi |
|---|---|---|
| `Exporter-Msdb.ps1` | **Non**, d'après la documentation | Dans msdb : lire toutes les tables, `VIEW DEFINITION`, et `IMPERSONATE` sur chaque utilisateur qui possède une table ajoutée. Sur le serveur : `VIEW ANY DEFINITION`, `VIEW SERVER STATE`, `ALTER ANY CREDENTIAL` (voir les credentials), exécuter `xp_instance_regread`, et `CONNECT ANY DATABASE` (chercher les procédures que les étapes appellent). Avec `-Sauvegarde` : `BACKUP DATABASE` dans msdb et `CREATE ANY DATABASE` (relire la sauvegarde) |
| `Importer-Msdb.ps1`, import | **Oui** | Microsoft le réserve à `sysadmin` : travail au nom d'un autre (`instmsdb.sql` 2025, ligne 14421), opérateur (18964), alerte (18283), notification (19644). Les procédures des proxys et de la messagerie ne sont données à aucun rôle |
| `-Annuler` | **Oui** | Supprimer un opérateur (6748) ou une alerte (18540) |
| `-SaisirSecrets` | **Oui** | Modifier l'étape du travail d'un autre (12237) et un compte de courriel. Un credential seul : `ALTER ANY CREDENTIAL` |
| `-Reactiver` | **Oui**, pour les alertes (6083) | Travaux seuls : `SQLAgentOperatorRole` suffirait ; stratégies : `PolicyAdministratorRole` |
| `-RestaurerAncienne` | **Oui**, ou `CONTROL SERVER`, qui le vaut | Couper `TRUSTWORTHY` et `DB_CHAINING` |
| `Comparer-Msdb.ps1` | **Non** | La même lecture que l'export |

**Dans Windows** : écrire dans le dossier de travail et en changer les droits. Une console élevée est conseillée : sans elle, le journal appartient à celui qui lance, pas au groupe des administrateurs (`08:88-111`).

**À savoir** : lire en `sysadmin` une msdb peut-être piégée donne au piège tous les droits. Les contrôles A6 sont là pour cela.

## 6. Ce que deviennent les écarts d'avant

### Ceux trouvés depuis la 1.4

S19 à S23, S25 et S26 existaient déjà dans la 1.2 : je ne les avais pas vus. S24 a été trouvé par un autre relecteur ; je l'ai rejoué avec mes propres formes. S27, S28 et S29 aussi ; ils ne sont que dans la partie 2.

| N° | Gravité | Sujet | Dans la 1.7 | Preuve, ou reste |
|---|---|---|---|---|
| S19 | moyenne | Le schéma `app` du nouveau serveur, à `dbo`, recevait la procédure de bob, qui prenait alors les droits de `dbo`. Une table, un code ou un profil de courriel de même nom donnait à bob les droits de l'ancien | en partie : sur ce qui diffère, rien n'est créé ni donné, et c'est dit. Sans effet sur une instance neuve où rien n'a été recréé à la main | H, `serie8` à `serie11`. Reste un cas étroit, faible : partie 2 |
| S20 | faible | Des textes de l'ancien serveur arrivaient bruts à l'écran, commandes de console comprises | **fermé** | H, `serie8` : 0 ligne ; `01:95` |
| S21 | faible | Mots de passe que rien n'annonce | en partie : bien moins de formes, et un second mot de passe est dit à chercher | la limite écrite dans l'aide |
| S22 | faible | Joués à la main, les `.sql` rendaient `db_owner` sans que rien ne prévienne | en partie : l'en-tête de chaque fichier et le guide le disent | un fichier joué à la main ne peut rien demander |
| S23 | faible | Login homonyme | en partie : un propriétaire devenu administrateur est dit | l'identifiant n'est pas comparé |
| S24 | moyenne | Un mot de passe avec une espace, « ; », « , » ou « & » : sa fin restait en clair | **fermé** : 151 essais, 149 masqués en entier, 2 cités | H, essai `18` |
| S25 | moyenne | Un mot de passe posé dans une variable PowerShell au nom neutre, `$p = 'x'; Invoke-Sqlcmd -Username sa -Password $p`, restait en clair sans être cité | **fermé** : l'étape est citée « à relire ». Le mot de passe reste en clair dans l'export, et c'est dit | H, essai `20`. Banc 1.7 |
| S26 | faible | Étape faite pour ralentir l'export | laissé : voir la partie 2 | |

### Les 18 écarts de la 1.2

**Fermés : 13. Fermés en partie : 4. Laissé : 1.** Je n'ai trouvé qu'un défaut de sécurité ouvert par une correction, dans S21 : `/password:*x` était masqué en 1.2 et ne l'est plus (essai `31`).

| N° | Gravité en 1.2 | Sujet | Dans la 1.7 | Preuve, ou reste |
|---|---|---|---|---|
| S1 | élevée | `EXECUTE AS SELF` donnait les droits de `sa` | **fermé** : jamais recréé, cité | H, essai `16` et `serie7` ; `22:445-464`. Banc 1.7 : non recréé |
| S2 | élevée | Commande à copier qui exécute le code d'un nom | **fermé** : tout est entre apostrophes doublées | H, essais `09`, `09b`, `15` |
| S3 | moyenne | Contrainte qui appelle la fonction d'un autre | **fermé** : table citée, jamais recréée ; colonne calculée aussi | H, essai `16`, partie D. Banc 1.7 : 0 exécution |
| S4 | moyenne | Clés dans une variable d'environnement | **fermé** : 29 formes sur 29 masquées | H, essais `05`, `12`, `12b` |
| S5 | moyenne | Mots de passe pris pour des variables | en partie : masqués dans les écritures courantes ; `$` ou `@` en tête passe encore dans une option entre guillemets ou derrière `/P` | H, essais `01b` et `23`. Banc 1.7 : aucune des formes du jeu d'essai en clair. Reste dans S21, faible |
| S6 | moyenne | Proxy ou rôle homonyme | **fermé** | H, `serie1`. Banc 1.7 |
| S7 | moyenne | Droit d'employer tout proxy, rendu sans accord | **fermé** : accord demandé, sauvegarde vers Azure comprise | H, essais `04` et `15` |
| S8 | moyenne | Dossier des scripts pas protégé | **fermé** : averti à chaque lancement, avec la commande | H, vu sur le PC d'essai |
| S9 | faible | Refus posé à `public` pas remis | **fermé** | H, essai `10`. Banc 1.7 |
| S10 | faible | Faux export voisin aux droits illisibles | **fermé** : dit, pas suivi | H, essai `03b` |
| S11 | faible | Empreinte imitée | en partie | `-Empreinte` facultatif ; ligne `msdb.bak`, gardée exprès |
| S12 | faible | `msdb.bak` changée après son empreinte | **fermé** | H, essai `02`, partie B |
| S13 | faible | `guest` dans `db_owner` avec un seul accord | **fermé** : deux accords | H, essais `04` et `15` |
| S14 | faible | Nom qui imite une consigne dans la liste à lire | **fermé** : gras, lien, image et balise neutralisés | H, essais `04` et `16` |
| S15 | faible | Caractères invisibles | en partie | U+00AD, U+034F, U+FE0F |
| S16 | faible | Journal suivi malgré des droits douteux | en partie | clé USB |
| S17 | faible | Table de `dbo` modifiable par un autre | laissé, et dit | |
| S18 | faible | Verrou que tout login pouvait prendre | **fermé** : réservé à `db_owner` | L `50:76-80` |

**Un défaut que j'avais manqué.** Dans mon audit de la 1.2, j'avais écarté les déclencheurs DDL : il faut déjà des droits forts dans msdb pour en poser un. C'était une erreur : ces droits valaient sur l'ancien serveur, pas sur le nouveau. Un autre relecteur l'a montré, et le banc l'a confirmé sur de vrais serveurs, avec la 1.2 : un déclencheur caché s'exécutait en administrateur, 3 fois pendant la restauration et 22 fois pendant l'import. C'était critique. **C'est fermé** : dans la copie, les déclencheurs sont coupés par le tout premier ordre (`57:339`) ; à l'import, chacun est coupé dans la transaction qui le crée (`22:552-572`). Banc 1.7 : 0 exécution à l'export, à la restauration et à l'import. Sur un vrai serveur 2025, l'ordre qui coupe les déclencheurs n'en fait partir aucun, et les ordres suivants non plus.

### Les 19 écarts de la 1.1

**Fermés : 15. Fermés en partie : 4.**

| N° | Gravité en 1.1 | Sujet | Dans la 1.7 | Reste |
|---|---|---|---|---|
| AUD-1 | critique | Mots de passe de paquets SSIS en clair | **fermé** : 13 formes sur 13 écartées, et mes 24 autres | |
| AUD-2 | critique | Droit direct qui vaut `db_owner`, remis sans accord | **fermé** : 18 droits sur 18 attendent l'accord | |
| AUD-3 | élevée | Mots de passe de commandes en clair | en partie : 43 commandes sur 43 masquées ou listées | S21 |
| AUD-4 | élevée | Déclencheur recréé sur la vraie `sysjobs` | **fermé** | |
| AUD-5 | élevée | Le service SQL Server pouvait réécrire l'export | **fermé**, sauvegarde comprise | |
| AUD-6 | élevée | Empreinte montrée autre que celle du contenu joué | en partie : liste lue une fois, `-Empreinte` ajouté | S11 |
| AUD-7 | moyenne | Journal d'état falsifié | **fermé** : refusé, code 2 | S16, clé USB |
| AUD-8 | moyenne | Dossier laissé ouvert sous `LocalSystem` | **fermé** : 7 formes de compte essayées. Banc 1.7 | |
| AUD-9 | moyenne | Faux export conseillé | **fermé** | |
| AUD-10 | moyenne | Nom qui imite une consigne ; formule dans le CSV | **fermé** | |
| AUD-11 | moyenne | Saisie sans dire à qui est le travail | **fermé** | |
| AUD-12 | moyenne | Oublis sur `public` et `guest` | **fermé** | |
| AUD-13 | moyenne | Table contrôlée, puis lue plus tard en `sysadmin` | en partie : lue sous l'identité de son propriétaire | S17 |
| AUD-14 | moyenne | Restauration sans le correctif | **fermé** : refusée, sauf option écrite | |
| AUD-15 | moyenne | Homonyme qui reçoit les accès de l'ancien | **fermé** pour les comptes, les profils et ce qui diffère | S19 et S23, cas étroits |
| AUD-16 | faible | Adresse `np:\\` prise pour locale | **fermé** | |
| AUD-17 | faible | Remplaçant impossible à juger, sans message | **fermé** | |
| AUD-18 | faible | Mot de passe dans un nom ; caractères invisibles | en partie : nom cité | S15 |
| AUD-19 | faible | Deux phrases fausses du guide | **fermé** dans le projet de guide | |

## 7. Essais joués

Tous hors serveur, sur les fichiers figés de la 1.7, avec une msdb simulée en mémoire. Ils sont dans `essais\`, à côté de l'original de ce fichier. **Ne jamais importer un dossier de `sorties\`** : certains sont piégés exprès.

| Essai | Ce qu'il fait |
|---|---|
| `01`, `01b`, `16`, `18`, `20`, `21` | 37 paquets SSIS et 461 commandes ; 151 mots de passe à signe spécial ; objets et tables ajoutés |
| `02-Dossier`, `15` partie D | droits du dossier, export modifié pendant et après sa création, ligne au choix |
| `03`, `03b` | journal d'état et faux exports voisins, selon leurs droits |
| `04` | droits directs, objets et tables ajoutés, noms hostiles, adresses |
| `05` | règle AWS, saisie, remplaçants, sauvegarde piégée |
| `07`, `02-Noms`, `09-AllerRetour`, `17` | grammaire 2014, 14 noms piégés, 605 textes relus comme par SQL Server, comptes coupés |
| `09-Copier-Coller`, `09b`, `15` | chaque commande que le script fait copier |
| `10` | refus posé sur `public` |
| `12`, `12b` | clés dans une variable d'environnement |
| `13`, `14` | parade de S8 et syntaxe des contrôles ; lecture d'un export réel du banc |
| `15` | les nouveautés depuis la 1.3 |
| `19`, `22` | textes ordinaires, sans mot de passe : le masquage les laisse-t-il intacts, et en combien de temps ? Étape faite pour ralentir |
| `23`, `24`, `28`, `29`, `31` | derniers cas de S21 : valeur à signe, commandes enchaînées, autres écritures, comparaison avec la 1.2 |
| `27`, `serie12`, `serie13` | la commande `Select-String`, sur trois petits exports |
| `serie1` à `serie11` | commandes entières : droits, homonymes, journal falsifié, mauvais serveur, saisie, restauration, S1 à S3, S19, S20 et S23 de bout en bout |
