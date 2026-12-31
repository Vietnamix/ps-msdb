# Guide : migrer msdb vers SQL Server 2025, version en un seul fichier

Pour l'administrateur. De SQL Server 2014, 2016 ou 2022 vers une instance 2025 neuve. Un seul script, `Msdb-ToutEnUn.ps1`, avec trois fonctions : `Export-Msdb`, `Import-Msdb`, `Compare-Msdb`. C'est le code de la version 1.7, réuni sans changer sa logique.

## Démarrage rapide

**Sur chaque serveur**, ouvrir **Windows PowerShell 5.1 en administrateur** (pas PowerShell 7), dans un dossier réservé aux administrateurs, puis charger le fichier. Noter le point, puis l'espace, devant le chemin :

```powershell
Unblock-File .\Msdb-ToutEnUn.ps1
Set-ExecutionPolicy -Scope Process -ExecutionPolicy RemoteSigned
. .\Msdb-ToutEnUn.ps1
```

**Chronologie**

| Quand | Où | Ce que l'on fait | SQL Server Agent |
|---|---|---|---|
| Avant, des jours avant si l'on veut | ancien serveur | 1. exporter | reste **démarré** |
| Avant, des jours avant si l'on veut | nouveau serveur | 2. sauvegarder msdb, simuler, importer, saisir les mots de passe, comparer | reste **démarré** ; les travaux importés sont désactivés |
| Jour de la bascule | ancien serveur | 3. arrêter l'Agent, à la main | **arrêté et désactivé** |
| Jour de la bascule | nouveau serveur | 4. réactiver les travaux | reste **démarré** |

Tout peut aussi se faire le même jour, dans le même ordre.

**1. Ancien serveur : exporter.** Rien n'y change. Ne pas arrêter l'Agent.

```powershell
Export-Msdb -Dossier D:\Migration
```

Noter l'empreinte affichée à la fin. Lire `A-REFAIRE-A-LA-MAIN.md`. Copier le dossier daté sur le nouveau serveur.

**2. Nouveau serveur : importer.** Ne pas arrêter l'Agent : l'import ne pourrait pas écrire ses réglages. Aucun travail importé ne part, ils sont tous créés désactivés. Sauvegarder d'abord la msdb de ce serveur (précaution 3), puis :

```powershell
$export    = 'D:\Migration\msdb_SRV1_20261231_080000'
$empreinte = '...'                                                      # celle de l'export
Import-Msdb -Dossier $export -Empreinte $empreinte                      # simule, ne change rien
Import-Msdb -Dossier $export -Empreinte $empreinte -Executer            # importe, tout reste désactivé
Import-Msdb -Dossier $export -Empreinte $empreinte -SaisirSecrets -Executer
Compare-Msdb -Dossier $export -Empreinte $empreinte
```

**3. Ancien serveur, le jour de la bascule : arrêter SQL Server Agent et le désactiver.** À la main : ces scripts ne modifient jamais l'ancien serveur. Ne pas désactiver les travaux un par un. Sans ce geste, les mêmes travaux partiraient des deux côtés.

**4. Nouveau serveur, juste après : réactiver les travaux.** Ceux qui étaient actifs sur l'ancien serveur le redeviennent, et eux seuls. Sans ce geste, rien ne tourne sur le nouveau serveur.

```powershell
Import-Msdb -Dossier $export -Empreinte $empreinte -Reactiver -Executer
```

**Revenir en arrière** : `Import-Msdb -Dossier $export -Empreinte $empreinte -Annuler` montre, `-Executer` en plus le fait.

Après chaque commande, `$LASTEXITCODE` vaut **0** (tout est bon), **1** (terminé, des points restent à la main) ou **2** (refusé ou échoué). La console reste ouverte, et rien ne reste en mémoire d'une commande à l'autre.

**Dans une tâche planifiée**, écrire un petit script et le lancer avec `-File` :

```powershell
# D:\Outils\Export-Quotidien.ps1
$ErrorActionPreference = 'Stop'
$global:LASTEXITCODE = 2                       # échec par défaut, tant que rien n'a réussi
try { . 'D:\Outils\Msdb-ToutEnUn.ps1'; Export-Msdb -Dossier 'D:\Migration' } catch { "$_"; exit 2 }
exit $global:LASTEXITCODE
```

**Pièges connus de la 1.7**, trouvés par une relecture le 31/12/2026, à corriger dans la prochaine version :

- **`$LASTEXITCODE` peut garder le 0 d'avant** si un paramètre est mal écrit, si l'on arrête la commande avec Ctrl+C, ou si sa sortie est coupée par `Select-Object -First`. Se fier à la ligne `FIN`, et mettre `$global:LASTEXITCODE = 2` avant chaque appel dans un script.
- **`-Seulement` avec une liste vide réactive tout.** Vérifier que la liste contient des noms.
- **`-Seulement 'Purge'` prend tout ce qui porte ce nom** : travail, alerte et stratégie.
- **`-NomAncienne` ou `-FichierSauvegarde` sans `-RestaurerAncienne`** : ces options sont ignorées, et `-Executer` fait un import normal.
- **`-Rapport` écrase le fichier donné**, quel qu'il soit. Ne jamais lui donner un fichier du dossier d'export : perdre `import_<serveur>.etat` empêche tout retour en arrière.
- **Lancer le fichier avec `-File ... Export-Msdb`** n'exporte rien et rend 0. Employer le petit script ci-dessus.

## Essais, version par version

`Msdb-ToutEnUn.ps1` 1.7, sur de vrais SQL Server, vers SQL Server 2025. Série finie le 31/12/2026 à 10:57 : 1 029 contrôles bons, 8 en défaut, de 4 causes.

✅ bon · ❌ défaut trouvé · ➖ pas joué sur ce chemin

| Essai | 2014 → 2025 | 2016 → 2025 | 2022 → 2025 |
|---|:---:|:---:|:---:|
| Export, et l'ancien serveur ne change pas | ✅ | ✅ | ✅ |
| Import simulé : rien ne bouge | ➖ | ✅ | ✅ |
| Import : tout est repris ou nommé | ✅ | ✅ | ✅ |
| Import relancé : aucun doublon | ➖ | ✅ | ✅ |
| Comparaison | ✅ | ✅ | ✅ |
| Ancienne msdb restaurée à côté | ✅ | ✅ | ✅ |
| Saisie des mots de passe | ➖ | ✅ | ✅ |
| Réactivation des travaux | ✅ | ✅ | ✅ |
| Retour en arrière | ✅ | ✅ | ✅ |
| Commande avec `/P` après `sqlcmd` ou `bcp` gardée intacte (1) | ➖ | ❌ | ❌ |
| Nouveau serveur qui a déjà des travaux | ➖ | ✅ | ➖ |
| Import tué en route, puis repris | ➖ | ✅ | ➖ |
| Connexion coupée, SQL Server redémarré en plein import | ➖ | ✅ | ➖ |
| Disque plein à l'export, à la sauvegarde, à l'import | ➖ | ✅ | ➖ |
| 500 travaux, commandes et paquets très longs | ➖ | ✅ | ➖ |
| Import avec droits forts, publics et objets ajoutés | ➖ | ✅ | ➖ |
| 35 différences provoquées, toutes vues par la comparaison | ➖ | ✅ | ➖ |
| Comptes, lecteurs et serveurs remplacés | ➖ | ✅ | ➖ |
| Instance nommée, serveur sensible à la casse | ➖ | ✅ | ➖ |
| Réactivation avec un export plus récent | ➖ | ✅ | ➖ |
| Export incomplet refusé | ➖ | ✅ | ➖ |
| Agent arrêté : dit clairement, import complet une fois l'Agent démarré | ➖ | ✅ | ➖ |
| Mauvais ordre, dossiers abîmés, deux imports à la fois | ➖ | ✅ | ➖ |
| Compte sans droits | ➖ | ✅ | ➖ |
| Tables de msdb piégées : refus de les lire | ➖ | ✅ | ➖ |
| Windows réglé en français, en anglais et en turc | ➖ | ✅ | ➖ |
| Retour en arrière après une msdb restaurée entre-temps (2) | ➖ | ❌ | ➖ |
| Retour en arrière après suppression à la main du dernier travail importé (3) | ➖ | ❌ | ➖ |

Aucun de ces défauts ne perd un travail :

1. La commande abîmée est signalée, et son travail reste coupé (précaution 2).
2. L'opérateur de secours de l'Agent reste en place, et le script le dit.
3. Le proxy, le credential et l'opérateur importés restent en place, et le script les nomme.

La quatrième cause n'est pas dans le script : sur le banc, une alerte SQL Server n'a pas lancé un travail désactivé, alors que l'essai s'attendait à l'inverse.

Pas encore essayé : les fonctions appelées l'une après l'autre dans la même fenêtre sur un vrai serveur. Au banc, chaque commande a sa propre fenêtre.

## Précautions, à lire avant de commencer

Trouvées par une vérification indépendante, et vraies pour cette version. Chacune a son geste.

1. **Le dossier d'export peut contenir des mots de passe en clair, même si rien ne le dit** : une valeur qui commence par `$` ou `@`, une commande qui a `sqlcmd -E` sur la même ligne, un commentaire, par exemple. Le laisser sur les deux serveurs, réservé aux administrateurs. Ne jamais l'envoyer. Le supprimer après la bascule. Avant de le copier, lancer cette commande et relire chaque ligne, même celles qui portent `MOT_DE_PASSE_A_SAISIR` : un autre mot de passe peut être à côté. Elle ne trouve pas un mot de passe que rien n'annonce, ni ceux d'Oracle ou de DB2.

```powershell
Select-String -Path 'D:\Migration\msdb_SRV1_20261230_180000\*.sql' -Encoding UTF8 -Pattern '["\s](-h?p|/p|-a |-k |[-/]u(ser)?[ :=])|pass|pwd|_pw|mdp|jeton|token|secret|--user|-key|[its]key|-cl[eé]|cred|authenticate|plaintext|\bftp|://'
```

2. **Une commande saine peut être coupée si `sqlcmd` ou `bcp` la précède sur la même ligne** : une option qui commence par `P` est prise pour un mot de passe. `sqlcmd ... & forfiles /P D:\Sauvegardes /S` devient `... forfiles /P MOT_DE_PASSE_A_SAISIR /S`. Rien ne part de travers : le travail est cité et reste coupé. À l'étape 8, la question montre le texte avant et après : comparer avec l'ancien serveur. Si ce n'est pas un mot de passe, taper ce qui manque : le chemin, ou `URGE` pour `/PURGE`, `ath` pour `-Path`, `assword` pour `-Password`. **Garder l'ancien serveur lisible jusque-là.**
3. **Avant chaque commande avec `-Executer`, sauvegarder la msdb du nouveau serveur.** Si l'import ne vous convient pas, vous pourrez revenir à cette copie. Dans SSMS, sur le nouveau serveur, en mettant votre dossier :

```sql
BACKUP DATABASE [msdb] TO DISK = N'D:\Sauvegardes\msdb_avant.bak' WITH COPY_ONLY, CHECKSUM;
```

   **Ne pas arrêter SQL Server Agent pour cette sauvegarde** : elle se fait à chaud. Il ne s'arrête que si l'on restaure un jour cette copie, car il tient msdb ouverte.
4. **Avant `-Annuler -Executer`**, lancer `-Annuler` seul et lire la liste « À RETIRER ». Un opérateur ou un compte changé depuis l'import part avec le reste. Un rôle, un utilisateur ou un droit supprimé, puis refait à la main sous le même nom, part aussi : le noter pour le refaire.
5. **`-SaisirSecrets` se lance après l'import, avec le même dossier d'export.** Sans import noté, il demande aussi le mot de passe de comptes qui existaient déjà, et le remplace : pour ne pas toucher à un compte, laisser vide. Deux anciens serveurs vers le même nouveau : saisir tous les mots de passe du premier avant d'importer le second.
6. **Si le nouveau serveur a déjà ses travaux** : l'import y remet les réglages de l'Agent de l'ancien, dont la taille de l'historique. Plus petite, elle peut faire effacer les lignes les plus anciennes, et `-Annuler` ne les rend pas. Au besoin, copier d'abord `msdb.dbo.sysjobhistory`.
7. **Mettre l'export dans un dossier dont le parent est lui aussi réservé aux administrateurs.** Noter ailleurs l'empreinte affichée à la fin de l'export, et la donner à chaque commande avec `-Empreinte`.
8. **Un export fait par une version d'avant** contient peut-être plus de mots de passe en clair : le refaire avec celle-ci, puis supprimer les anciens dossiers.

## Ce qui n'est pas prouvé

**Pas encore essayé sur un vrai serveur**

| Situation | Ce que l'on sait |
|---|---|
| SQL Server 2014 en édition Standard ou Enterprise | essayé en 2014 Express, qui n'a pas l'Agent. Log Shipping, capture de données (CDC) et compteur de performance d'une base : essayés en 2016 seulement |
| SQL Server 2017 et 2019 comme ancien serveur | jamais essayés |
| SQL Server 2025 avec une mise à jour cumulative, ou en édition Standard | essayé sur la version d'origine 17.0.1000.7, Enterprise Developer |
| Comptes d'un domaine Windows | essayé avec des comptes et groupes locaux |
| SQL Server installé en français | Windows réglé en français : essayé. Messages de SQL Server en français : non |
| Commande lancée depuis une autre machine (`-Serveur`), certificat, chiffrement strict | toujours lancée sur le serveur lui-même |
| Plan de maintenance créé dans SSMS | essayé avec des plans fabriqués par programme |
| Paquet SSIS qui déplace des lignes | essayé avec une requête, un flux vide et les sept tâches de maintenance |
| Envoi réel d'un courriel | comptes et profils recréés à l'identique, aucun message envoyé |
| Mots de passe tapés à la main | essayé avec un clavier simulé |
| T-SQL de `99-annexe-non-rejoue.sql` | relu, jamais joué |
| Distributeur de réplication, moniteur Log Shipping, sauvegarde managée Azure | seulement cités dans la liste à refaire à la main |

**Limites connues**

- **Un mot de passe que rien n'annonce reste en clair dans l'export, sans être signalé.** Par exemple `EXEC dbo.EnvoyerFtp 'srv', 'bob', 'x'`. D'où un dossier fermé, puis supprimé.
- **Une commande peut perdre un morceau** si une option qui commence par `P` suit `sqlcmd` ou `bcp` sur la même ligne (précaution 2).
- **Chaîne ODBC** : un mot de passe écrit entre accolades se retape avec ses accolades (étape 8).
- **`-Annuler` peut laisser quelque chose, et le dit** : l'opérateur de secours de l'Agent si msdb a été restaurée entre-temps ; ce qui reste de l'import si son dernier travail a été supprimé à la main.

**Conséquence** : l'export ne fait que lire, et la simulation (étape 4) ne change rien. Les lancer en premier sur vos vrais serveurs, bien avant la bascule, dira si l'un d'eux pose un problème nouveau.

## Ce qu'il faut

- `Msdb-ToutEnUn.ps1` sur chacun des deux serveurs, **le même fichier**. Aucun autre fichier à côté. Vérifier qu'il n'a pas changé : `Get-FileHash .\Msdb-ToutEnUn.ps1` doit rendre `EDA4A7988DA3B9327D3A2D00A05E7546547F07D92A7DE8B2EF0D30EEA4407386`. Contrairement à la version en 42 fichiers, il ne se contrôle pas lui-même.
- **Windows PowerShell 5.1**, c'est-à-dire `powershell.exe`, ouvert en administrateur. Avec PowerShell 7 (`pwsh.exe`), les commandes refusent : rien n'y a été essayé.
- Être `sysadmin` sur chaque instance. Ni module à installer, ni Internet.
- Ce fichier posé dans un dossier **que seuls les administrateurs peuvent modifier** : il s'exécute avec vos droits. Dans un dossier créé à la racine d'un disque, Windows laisse souvent écrire tout compte connecté ; les commandes le disent (`ATTENTION : ... peut modifier ces scripts`) et donnent l'ordre qui le ferme. Recopier ensuite le fichier d'origine.
- Un dossier de travail **réservé aux administrateurs** : l'export décrit votre serveur (commandes, adresses, noms de comptes), et l'import joue ce qu'il contient avec vos droits. Le script réserve lui-même le dossier daté qu'il crée ; réserver aussi le dossier qui le contient.

**Windows bloque les scripts copiés d'une autre machine ?** Dans la fenêtre PowerShell, une fois :

```powershell
Unblock-File D:\Outils\Msdb-ToutEnUn.ps1
Set-ExecutionPolicy -Scope Process -ExecutionPolicy RemoteSigned
```

La seconde ligne ne vaut que pour cette fenêtre. Si une règle de votre entreprise exige des scripts signés, les faire signer.

**Ancien serveur en Windows Server 2012 R2 ?** Il est livré avec PowerShell 4.0. Le plus simple : lancer l'export **depuis une autre machine**. Installer Windows Management Framework 5.1 marche aussi, mais demande de redémarrer l'ancien serveur.

```powershell
Export-Msdb -Dossier D:\Migration -Serveur SRV1 -Sauvegarde -DossierSauvegarde '\\NAS\migration'
```

`-DossierSauvegarde` est vu par le serveur SQL, pas par vous. Un partage que les deux machines voient est le plus simple. Certificat du serveur non reconnu : ajouter `-AccepterCertificat`.

### Comment lire les réponses

Chaque commande finit par une ligne `FIN : ...` et rend un code :

| Code | Sens |
|---|---|
| **0** | tout est bon |
| **1** | terminé ; des points restent à la main, chacun est nommé entre « » |
| **2** | refusé, interrompu ou incomplet ; la ligne `ÉCHEC` dit pourquoi et quoi faire |

L'aide complète est dans chaque fonction, une fois le fichier chargé : `Get-Help Import-Msdb -Full`.

**Durée**, mesurée au banc sur une petite machine virtuelle, pour une cinquantaine de travaux : export 1 minute, import 1 minute et demie, retour en arrière 1 minute. Pour l'export, compter en plus environ une seconde par mégaoctet de paquets SSIS : chacun est examiné pour y chercher un mot de passe.

## Avant

### 1. Préparer le nouveau serveur

- [ ] SQL Server 2025 avec sa **dernière mise à jour cumulative** ([liste de Microsoft](https://support.microsoft.com/servicing/sql/sql-server-2025/kb5005684-build-versions) ; au 31/12/2026, 17.0.5075.4). Il faut au moins 17.0.4060.2 (cumulative) ou 17.0.1125.2 (GDR), qui corrigent la [CVE-2026-47295](https://msrc.microsoft.com/update-guide/vulnerability/CVE-2026-47295) : une injection SQL qui donne plus de droits à un compte ordinaire. Sans ce correctif, la copie de l'ancienne msdb est refusée (étape 10). Le vérifier : `SELECT SERVERPROPERTY('ProductVersion');`
- [ ] **Integration Services, dès que vous avez un plan de maintenance ou un paquet SSIS.** Sans lui, SQL Server 2025 accepte tout et ne dit rien, puis **les sept tâches des plans de maintenance échouent toutes, sauvegardes comprises**. Installé, elles passent toutes (essayé au banc). Installé après coup : `EXEC msdb.dbo.sp_verify_subsystems 1;`
- [ ] SQL Server Agent **en marche** et en démarrage automatique, avec un compte de service qui a accès à vos partages. Arrêté, ses réglages ne peuvent pas s'écrire. L'édition Express n'a pas l'Agent.
- [ ] Le nom définitif du serveur peut attendre : renommer la machine à la bascule ne gêne ni la réactivation, ni le retour en arrière. L'import est reconnu à l'identifiant de msdb et aux travaux qu'il a créés, pas au nom.
- [ ] Un certificat reconnu, installé dans SQL Server : en 2025, `sqlcmd`, `bcp` et les serveurs liés exigent par défaut une liaison chiffrée.

### 2. Migrer d'abord ce dont msdb dépend

Dans cet ordre, avec votre outil habituel :

- [ ] les **logins, avec leur SID d'origine**, et le rôle `sysadmin` de ceux qui l'avaient : le propriétaire d'un travail qui le perd voit ses étapes de commande refusées ;
- [ ] les **bases**, avec leurs utilisateurs ;
- [ ] les **comptes Windows** locaux employés par les proxys et par les travaux ;
- [ ] les **serveurs liés** ;
- [ ] ce que vos équipes ont ajouté **dans `master`** : procédures (une solution de maintenance, souvent) et unités de sauvegarde. Aucune migration de bases ne les recopie. L'export nomme celles que des travaux emploient, si l'étape les appelle avec `EXEC` ;
- [ ] les **messages d'erreur personnels**, s'il y en a : `SELECT * FROM sys.messages WHERE message_id > 50000;`. Le T-SQL de ceux qu'une alerte cite est prêt dans `99-annexe-non-rejoue.sql`.

Un travail dont la base ou le propriétaire manque n'est pas créé, et l'import dit pourquoi. On peut le relancer ensuite autant de fois que l'on veut.

### 3. Exporter

Sur l'**ancien** serveur :

```powershell
Export-Msdb -Dossier D:\Migration -Sauvegarde
```

- **Ne pas arrêter SQL Server Agent** : l'export et la sauvegarde se font pendant qu'il tourne.
- **Rien ne change** sur l'ancien serveur. Seule trace, due à `-Sauvegarde` : SQL Server note cette sauvegarde dans son historique. Elle est `COPY_ONLY` et ne dérange pas vos sauvegardes.
- **`msdb.bak` ne masque rien** : si un mot de passe est écrit en clair dans une commande de travail, il y est lisible. Aucune sauvegarde de SQL Server ne peut l'éviter. Protéger ce fichier comme un mot de passe, ou se passer de `-Sauvegarde`.
- Un mot de passe écrit dans une commande est reconnu à sa forme, et **aucune liste de formes n'est complète**. Une étape qui cite un compte ou une clé, sans mot de passe reconnu, est listée « cite un compte, une clé ou un jeton » : la relire. S'il y en a un, il est en clair dans l'export. Chaque table ajoutée dont les lignes sont écrites est citée aussi : y chercher ce qu'un nom de colonne n'annonce pas.
- Pas assez de place pour `msdb.bak` : l'export s'arrête avant d'avoir rien lu, et dit combien il en faut.
- Si une table de msdb a été remplacée ou modifiée, le script **s'arrête sans la lire** et la nomme. Même conduite avant une sauvegarde, s'il trouve des objets aux noms réservés à la réplication ou à CDC. Ne pas forcer : les lire ou les restaurer exécuterait du code avec vos droits. Chercher d'abord qui est `db_owner` de msdb.
- `FIN : export incomplet` : une partie de msdb n'a pas pu être lue, le plus souvent parce qu'une table était verrouillée. **Refaire l'export.** L'import refuse un export incomplet.
- **Noter ailleurs l'empreinte** affichée à la fin (64 caractères). Donnée ensuite à `-Empreinte`, elle fait refuser le dossier si quoi que ce soit y a changé. Elle ne couvre ni `CORRESPONDANCES.csv`, que vous remplissez, ni les journaux de l'import.

Le dossier daté contient :

| Fichier | À quoi il sert |
|---|---|
| `10-...sql` à `97-...sql` | un fichier par famille, dans l'ordre de rejeu. `90` et `97` portent le code ajouté par vos équipes : à relire |
| `99-annexe-non-rejoue.sql` | pour lecture : ce qu'il faut refaire soi-même, avec le T-SQL prêt |
| **`A-REFAIRE-A-LA-MAIN.md`** | **à lire en entier**. Il commence par ce que ces scripts ne regardent pas, puis « Avant tout ». Pour y écrire vos notes, en faire une copie : l'import refuse un dossier où ce fichier a changé |
| `CORRESPONDANCES.csv` | comptes, lecteurs, partages et serveurs à remplacer au besoin. Seul fichier fait pour être modifié |
| `inventaire.json` | chaque élément, ses réglages, son état d'origine, les comptes |
| `msdb.bak` | la sauvegarde de l'ancienne msdb, mots de passe des commandes compris |
| `EMPREINTES-SHA256.txt` | écrit en dernier : sans lui, l'export n'est pas terminé, et l'import le refuse |

Copier ce dossier sur le nouveau serveur, dans un dossier réservé aux administrateurs lui aussi.

## Pendant

### 4. Simuler

Sur le **nouveau** serveur :

```powershell
$export    = 'D:\Migration\msdb_SRV1_20261230_180000'
$empreinte = '...'      # celle que vous avez notée en exportant
Import-Msdb -Dossier $export -Empreinte $empreinte
```

Rien n'est changé. Si le dossier a été modifié depuis l'export, le script refuse. Lire chaque ligne :

| Début de ligne | Ce que cela veut dire | Que faire |
|---|---|---|
| `À FAIRE` | sera créé | rien |
| `À RÉGLER` | un réglage de ce serveur sera remplacé par celui de l'ancien ; les deux valeurs sont montrées | rien, ou refaire votre réglage après l'import : il ne sera plus touché |
| `IMPOSSIBLE` | il manque quelque chose, ou un élément de même nom n'est pas le même ici : proxy, credential, utilisateur, schéma, procédure, profil de courriel. Rien ne lui est ajouté ; la raison est écrite | créer ce qui manque, ou le remplacer (étape 5) |
| `NON REPRIS sans votre accord` | droit fort, droit public ou objet ajouté | décider (étape 6) |
| `NON REPRIS` | ne se reprend pas par script | suivre `A-REFAIRE-A-LA-MAIN.md` |
| `DIFFÉRENT, laissé tel quel` | existe déjà avec un autre contenu, ou sous un nom que SQL Server tient pour le même (`Purge` et `purge`) ; importé, puis renommé par vous ; droit que ce serveur refuse ou dont il a été privé ; réglage que vous avez changé depuis l'import, ou messagerie que l'ancien serveur n'avait pas | le script n'écrase jamais : à vous de choisir |
| `INUTILE` | accès à un proxy pour un compte qui est administrateur ici : il les emploie déjà tous | rien |
| `DÉJÀ ACTIF` | ce travail existait avant, et part déjà ici | le désactiver tant que l'ancien serveur tourne |
| `ACTIFS ICI` | actifs des deux côtés | les mêmes traitements partent deux fois : en couper un |
| `À PRÉVOIR` | hors de msdb : chemin, serveur lié, procédure ou unité de sauvegarde absente, option coupée, service, propriétaire qui n'est plus administrateur ou qui l'est devenu, fuseau horaire ou classement différent | le faire avant la bascule, sinon des travaux échoueront |
| `ÉTAT CHANGÉ` | activé ou coupé sur l'ancien serveur depuis l'export précédent | réactiver avec l'export le plus récent |
| `ATTENTION` | un fait à connaître avant de continuer | lire la phrase |
| `EXPORT INCOMPLET` | une famille n'a pas pu être lue sur l'ancien serveur | **refaire l'export** |

### 5. Remplacer un compte, un lecteur, un serveur

Ouvrir `CORRESPONDANCES.csv`, remplir la colonne `Nouveau` des seules lignes utiles, enregistrer en **CSV UTF-8, avec des points-virgules** (le Bloc-notes convient ; un tableur réglé en anglais met des virgules, et l'import refuse alors le fichier) :

```
Genre;Ancien;Nouveau;Emplois
compte;"ANCIEN\sqlproxy";"NOUVEAU\sqlproxy";1
compte;"SID 0x0105...";"DOMAINE\exploitation";2
texte;"D:\Sauvegardes\";"E:\Sauvegardes\";14
texte;"ANCIENSRV";"NOUVEAUSRV";3
```

- `compte` : propriétaire, login d'un utilisateur de msdb ou d'un proxy, identité d'un credential. `SID 0x...` désigne un propriétaire qui n'existe plus.
- `texte` : remplacé dans les commandes, les fichiers de sortie et le serveur des étapes. Tout se fait en une passe, la valeur la plus longue d'abord, et sur des noms entiers : `D:` vers `E:` puis `E:` vers `F:` ne se suivent pas, `PROD` ne touche pas `Produits`. On peut ajouter des lignes.
- Donner « sa » ou un autre administrateur comme propriétaire donne au travail tous les droits sur le serveur. L'import vous le rappelle.

Puis ajouter `-Correspondances "$export\CORRESPONDANCES.csv"` à l'import **et** à la comparaison. Chaque remplacement est affiché : `Compte remplacé`, `REMPLACÉ`. Une ligne qui ne sert à rien est dite aussi. **Relire ces lignes** : aucune empreinte ne protège ce fichier, puisqu'il est fait pour être rempli.

### 6. Décider des accords

Aucun n'est donné par défaut.

| Option | Ce qu'elle rend | Le danger |
|---|---|---|
| `-AvecDroitsForts` | membres de `db_owner`, `db_ssisadmin` et rôles semblables ; droits directs qui valent autant (`CONTROL`, `ALTER`, écrire dans une table de Microsoft, exécuter une de ses procédures qui ne vérifie pas qui l'appelle) | dans msdb, **ils mènent à l'administration de tout le serveur** |
| `-AvecDroitsPublics` | ce qui est ouvert à `public` et à `guest` : droits, profils de courriel, proxys, paquets SSIS modifiables | ouvert à tout le monde. Un droit fort donné à tous demande **les deux** accords. Un refus (`DENY`), lui, est remis sans accord |
| `-AvecObjetsAjoutes` | tables, procédures, vues, déclencheurs ajoutés dans msdb | c'est du code, parfois avec les droits de `sa` : relire `90-objets-ajoutes.sql` et `97-declencheurs-ddl.sql` avant. Un déclencheur DDL est recréé **coupé**. Jamais recréés, mais cités : une procédure `EXECUTE AS SELF`, une table dont une contrainte appelle une fonction |
| `-AvecJetonsAlerte` | jetons remplacés dans les travaux lancés par une alerte | un texte du journal Windows entre dans une commande |
| `-AvecExportIncomplet` | importe, réactive ou saisit malgré une famille illisible | ce qui manque ne se verra qu'à l'usage. Mieux vaut refaire l'export |

### 7. Importer

```powershell
Import-Msdb -Dossier $export -Empreinte $empreinte -Executer
```

**Toujours donner `-Empreinte` avec `-Executer`** : le script compare les 64 caractères à votre place. L'œil n'en compare que quelques-uns, et ceux-là s'imitent.

- **Laisser SQL Server Agent démarré sur ce serveur.** Arrêté, ses réglages ne peuvent pas s'écrire. Sur l'ancien serveur, il continue de tourner jusqu'au jour de la bascule.
- Travaux, alertes et stratégies sont créés **désactivés**. Rien ne part. Un déclencheur DDL ajouté dans msdb aussi : la ligne `À PRÉVOIR` donne l'ordre qui l'active, une fois son texte lu.
- Chaque élément est créé en entier ou pas du tout. **Coupure de courant, connexion perdue, fenêtre fermée : relancer la même commande.** Elle reprend où elle en était, sans doublon.
- Un seul import à la fois : le second est refusé.
- Relancer l'import ne touche ni à ce qui existe, ni à un réglage que vous avez changé depuis.
- À la fin, le script relit la cible et signale par `À VÉRIFIER` ce qui ne serait pas comme demandé.
- **Redémarrer SQL Server Agent** si l'import le demande (`À PRÉVOIR service « SQL Server Agent »`) : il ne lit ses réglages, messagerie comprise, qu'à son démarrage.
- Le journal est dans le dossier de l'export : `import_<serveur>.log`. **Garder aussi `import_<serveur>.etat`** : la reprise, la réactivation et le retour en arrière en dépendent. Il est réservé aux administrateurs ; s'il ne l'est plus (dossier copié ailleurs), `-Annuler` et `-Reactiver` refusent et donnent les trois commandes qui le réparent. N'importe quel administrateur du serveur peut poursuivre l'import d'un collègue.

### 8. Saisir les mots de passe

Ceux des credentials, des comptes de courriel, et ceux qui étaient écrits en clair dans une commande, remplacés par `MOT_DE_PASSE_A_SAISIR` :

```powershell
Import-Msdb -Dossier $export -Empreinte $empreinte -SaisirSecrets -Executer
```

- Ils sont demandés au clavier. Le script ne les affiche pas et ne les écrit ni dans le journal, ni dans le dossier d'export. Entrée vide : passer.
- Pour une commande, la question montre le texte qui précède et celui qui suit : on voit quel mot de passe est demandé. **L'écran dit aussi à qui appartient le travail** : s'il n'est pas administrateur, il pourra relire ce que vous tapez. Ne pas donner le mot de passe d'un compte plus puissant que lui.
- Un mot de passe déjà saisi est proposé de nouveau ; entrée vide : le garder. Un credential ou un compte qui **existait avant l'import** n'est pas demandé (`GARDÉ, existait avant l'import`) : celui de l'ancien serveur couperait ce qui s'en sert ici. SQL Server ne dit pas s'il a un mot de passe : **le vérifier**, et le lui donner dans SSMS s'il n'en a jamais reçu. La commande rend 1 tant que l'export en compte un, même une fois le mot de passe donné dans SSMS : ces scripts ne peuvent pas le voir.
- Dans une commande, taper le mot de passe **tel qu'il doit y être écrit** : avec ses guillemets s'il contient une espace ou un signe comme `&`, sans eux si la question en montre déjà de part et d'autre ; dans du T-SQL, chaque apostrophe doublée. **Regarder ce qui suit dans la question** : si la fin du mot de passe y est déjà, ne pas la retaper. Dans une chaîne de connexion ODBC (`Driver={...}`), un mot de passe écrit entre accolades se retape **avec ses accolades** : la question ne les montre pas.
- Compte de courriel : 128 caractères au plus, sans espace au début ni à la fin. Database Mail les couperait sans le dire ; le script refuse avant.
- Credential et compte de courriel : SQL Server les garde chiffrés. **Étape d'un travail : le mot de passe retourne en clair dans la commande**, comme sur l'ancien serveur, lisible par tout lecteur de msdb. Mieux vaut un proxy.
- Pendant la saisie, arrêter les traces (Profiler, événements étendus) : elles pourraient noter ces mots de passe (supposé, non essayé). Refermer la fenêtre ensuite.

Ne jamais supprimer puis recréer un credential : le proxy serait coupé sans un mot. Toujours `ALTER CREDENTIAL ... WITH IDENTITY = ..., SECRET = ...`.

### 9. Comparer

```powershell
Compare-Msdb -Dossier $export -Empreinte $empreinte -Rapport D:\Migration\comparaison.md
```

L'ancien serveur peut être éteint : la référence est l'export. Chaque écart est une ligne : `MANQUE`, `DIFFÈRE`, `EN TROP`, `MOT DE PASSE`, `DÉSACTIVÉ`. Un `MANQUE` sans mention entre parenthèses est à comprendre avant d'aller plus loin. `ACTIFS ICI` n'est pas un écart : c'est un rappel, tant que l'ancien serveur tourne. Si un mot de passe tapé à l'étape 8 contient un signe spécial, son étape peut être dite `DIFFÈRE` alors que rien n'y a changé d'autre : la regarder une fois.

### 10. Restaurer l'ancienne msdb à côté

```powershell
Import-Msdb -Dossier $export -Empreinte $empreinte -RestaurerAncienne -Executer
```

Elle s'appelle `msdb_ancienne`. Elle est réservée aux administrateurs, en lecture seule, et ne remplace jamais la vraie msdb. Ses déclencheurs sont coupés avant tout autre ordre : un piège laissé dans l'ancienne msdb ne s'exécute pas. Seule la sauvegarde faite par cet export est acceptée, ou sa copie exacte. Si l'export a été fait avec `-DossierSauvegarde`, elle n'est pas dans le dossier : ajouter `-FichierSauvegarde` et son chemin. Sur une 2025 sans le correctif de CVE-2026-47295 (étape 1), le script refuse ; `-AccepterSansCorrectif` passe outre, en connaissance de cause. Si le service SQL Server ne peut pas lire `msdb.bak`, le script lui donne ce droit de lecture, sur ce seul fichier, et le dit.

> **Piège** : y lire les **tables** (`sysjobs`, `sysjobsteps`, `backupset`), **jamais les vues**. 38 vues de Microsoft y montrent la **nouvelle** msdb : au banc, `sysjobs_view` y rend 1 travail au lieu de 34.

Quelques lectures utiles :

```sql
-- Les commandes d'un travail
SELECT j.name, s.step_id, s.command FROM msdb_ancienne.dbo.sysjobs AS j JOIN msdb_ancienne.dbo.sysjobsteps AS s ON s.job_id = j.job_id WHERE j.name = N'...' ORDER BY s.step_id;
-- Durée et résultat des derniers passages
SELECT j.name, h.run_date, h.run_time, h.run_status, h.run_duration FROM msdb_ancienne.dbo.sysjobhistory AS h JOIN msdb_ancienne.dbo.sysjobs AS j ON j.job_id = h.job_id WHERE h.step_id = 0 ORDER BY h.instance_id DESC;
-- Dernière sauvegarde de chaque base
SELECT database_name, type, MAX(backup_finish_date) AS derniere FROM msdb_ancienne.dbo.backupset GROUP BY database_name, type;
```

## Le jour de la bascule

1. **Sur l'ancien serveur, arrêter et désactiver SQL Server Agent.** Regarder d'abord ce qui y tourne : `EXEC msdb.dbo.sp_help_job @execution_status = 1;`. Sans cet arrêt, les mêmes traitements partiront deux fois. L'arrêt coupe un travail en cours au bout de 15 secondes, sauvegarde comprise.
   **Ne pas couper les travaux un à un** : le nouvel export les noterait inactifs, et `-Reactiver` n'en rallumerait aucun. Arrêter l'Agent suffit.
2. Des travaux ont-ils changé sur l'ancien serveur depuis l'export ? Pour le savoir, refaire l'export sur l'**ancien** serveur, le copier sur le nouveau **à côté du premier**, dans le même dossier parent, puis simuler l'import avec lui, avec les mêmes accords et le même fichier de correspondances. Rien de `DIFFÉRENT` ni `À FAIRE` : continuer avec ce **nouvel** export. Sinon, le plus simple est de repartir propre.

   **Noter avant ce que vous avez changé ici** : `-Annuler` retire aussi l'opérateur, le profil ou le compte de courriel que vous avez modifié, un nouveau relais SMTP par exemple, et l'import le recrée comme sur l'ancien. Refaire ces changements après.

   Redonner à l'import les mêmes accords, et **le même fichier de correspondances** : celui du nouvel export est vide (`-Correspondances "$ancienExport\CORRESPONDANCES.csv"`).

```powershell
$ancienExport      = $export
$ancienneEmpreinte = $empreinte
$nouvelExport      = 'D:\Migration\msdb_SRV1_20261231_200000'
$nouvelleEmpreinte = '...'      # celle que le nouvel export a affichée
Import-Msdb -Dossier $ancienExport -Empreinte $ancienneEmpreinte -Annuler -Executer
Import-Msdb -Dossier $nouvelExport -Empreinte $nouvelleEmpreinte -Executer
Import-Msdb -Dossier $nouvelExport -Empreinte $nouvelleEmpreinte -SaisirSecrets -Executer
$export    = $nouvelExport      # la suite se fait avec le nouveau
$empreinte = $nouvelleEmpreinte
```

   Si vous continuez avec le nouvel export sans repartir propre : jouer seulement les quatre premières lignes et les deux dernières.

   Si vous avez importé le nouvel export **par-dessus** l'ancien, `-Annuler` ne défait que l'import du dossier donné : commencer par le plus récent, puis l'ancien. Le script refuse l'autre ordre si les deux ont posé un même réglage, et cite chaque dossier dont l'import est encore en place.

3. **Comparer encore une fois** (étape 9), avec l'export que vous allez réactiver : c'est là que se voit un travail absent ou un mot de passe qui manque.
4. **Avant de réactiver** : la dernière copie de vos bases est faite, et elles sont en ligne et en écriture ici. Un travail rallumé plus tôt tournerait sur une base qui va être écrasée. Si l'import a demandé de redémarrer SQL Server Agent, le faire maintenant : après, cela couperait des travaux.
5. Réactiver, **toujours avec l'export le plus récent** :

```powershell
Import-Msdb -Dossier $export -Empreinte $empreinte -Reactiver              # montre
Import-Msdb -Dossier $export -Empreinte $empreinte -Reactiver -Executer    # fait
```

Seul ce qui était actif sur l'ancien serveur l'est de nouveau. Restent coupés, avec la raison écrite :

- un travail où il manque un mot de passe ;
- un travail qui a changé sur l'ancien serveur depuis l'import, ou dont le paquet vise encore l'ancien serveur ;
- l'alerte qui lance un travail resté coupé, **par prudence** : la documentation de Microsoft ne dit pas si une alerte lance un travail désactivé. Au banc, SQL Server 2025 ne le fait pas (la même alerte lance ce travail quand il est actif) ;
- ce que vous avez coupé vous-même après une première réactivation ;
- ce que l'import n'a pas créé, ou que vous avez supprimé puis recréé.

Sauf le premier et le dernier cas, un élément se réactive en le nommant, une fois vérifié : la ligne donne la commande exacte. Pour commencer doucement aussi : `-Seulement 'Sauvegarde du soir','Purge'`.

**`À PRÉVOIR`**, redit ici : ce travail est réactivé, mais il échouera tant que ce que la ligne nomme manque sur ce serveur (procédure, unité de sauvegarde, option, droits du propriétaire, mot de passe d'un credential dont aucune saisie n'est notée).

**`À LANCER`** : ce travail ne part qu'au démarrage de SQL Server Agent, qui tourne déjà. Jouer l'ordre `sp_start_job` que la ligne donne ; sinon il attendra des semaines. Redémarrer l'Agent couperait les travaux déjà partis.

**Bascule abandonnée ?** Le plus simple : **arrêter et désactiver SQL Server Agent sur le nouveau serveur, sans toucher aux travaux**, puis rendre à celui de l'ancien son démarrage automatique, et le démarrer. Ce que vos applications ont écrit dans les bases depuis la bascule reste ici. À la seconde bascule, une fois l'ancien arrêté, remettre l'Agent d'ici en démarrage automatique et le démarrer. Si vous avez coupé les travaux un à un, `-Reactiver` donne à la fin la commande qui les rallume, `-Reactiver -Seulement ...`, sauf une alerte dont le travail reste coupé : elle pourrait le lancer.

Garder côte à côte les exports d'un même serveur. Celui d'un autre serveur, rangé là aussi, ne gêne pas : il n'est pas pris en compte.

## Après

- [ ] Envoyer un courriel d'essai : `EXEC msdb.dbo.sp_send_dbmail @profile_name = N'...', @recipients = N'...', @subject = N'Essai';` puis lire `msdb.dbo.sysmail_event_log`.
- [ ] Lancer à la main un travail de chaque genre : T-SQL, commande, PowerShell, SSIS, et un par proxy.
- [ ] Ouvrir chaque plan de maintenance dans SSMS : sa connexion ne doit plus citer l'ancien serveur. Le lancer une fois.
- [ ] Déclencher une alerte : `RAISERROR(N'Essai', 17, 1) WITH LOG;`
- [ ] Vérifier la première sauvegarde de chaque base.
- [ ] **Changer** les mots de passe qui étaient écrits en clair dans les commandes : tout lecteur de l'ancienne msdb a pu les voir.
- [ ] **Fixer trois dates de suppression** : `msdb.bak`, dès que `msdb_ancienne` est restaurée ; le dossier d'export, une fois sûr de ne plus revenir en arrière, car il emporte `import_<serveur>.etat`, sans lequel ni `-Reactiver` ni `-Annuler` ne marchent ; `msdb_ancienne`, au plus tard dans six mois : elle garde vos courriels envoyés et vos commandes en clair.

## Retour en arrière

```powershell
Import-Msdb -Dossier $export -Empreinte $empreinte -Annuler              # montre
Import-Msdb -Dossier $export -Empreinte $empreinte -Annuler -Executer    # fait
```

- `-Annuler` ne touche qu'à msdb. **Ce que vos applications ont écrit dans les bases depuis la bascule reste sur le nouveau serveur** : l'ancien ne l'a pas.
- Retire **seulement ce que ce script a créé**, reconnu à son identifiant, même renommé, et remet les réglages à leur valeur d'avant, les deux valeurs montrées.
- **Ce que vous avez changé depuis l'import reste** : travail, alerte, stratégie, paquet SSIS et plan de maintenance, procédure, vue, fonction ou table ajoutée, réglage. Un travail gardé l'est avec ce qu'il emploie, droits de son proxy compris. C'est dit, et la ligne prévient s'il est actif : le couper avant de relancer l'ancien serveur. **Un opérateur, un profil ou un compte modifié, lui, est retiré.** Renommer un opérateur, un proxy ou une catégorie ne compte pas comme un changement.
- **Import coupé, jamais terminé** : chaque travail est comparé à l'export. S'il en diffère, ou s'il a été renommé, il reste, et c'est dit. Un compte ou un chemin remplacé par `CORRESPONDANCES.csv` suffit : le regarder, et le supprimer à la main s'il vient de l'import.
- **Serveur remis à un instantané, msdb restaurée, serveur cloné** : les numéros que SQL Server donne resservent, et l'opérateur n° 1 n'est peut-être plus celui de l'import. Sans preuve, seuls ses horaires sont retirés, reconnus à un identifiant unique au monde : `ATTENTION : aucun des travaux que cet import a créés n'est sur ce serveur`, puis chaque élément laissé est cité. L'opérateur de secours de l'Agent est rangé dans le registre, pas dans msdb : une msdb restaurée le garde, et `-Annuler` peut alors le laisser en place, en le disant (vu au banc).
- `PLUS LÀ` : l'élément n'est plus sur le serveur. Quand SQL Server ne permet pas de savoir s'il a été supprimé ou renommé, la ligne vous demande de regarder.
- Deux imports, deux dossiers : annuler le plus récent d'abord. L'autre ordre est refusé s'ils ont posé un même réglage. Le remplacement des jetons d'alerte n'est jamais réactivé sans `-AvecJetonsAlerte`.
- `RESTE` : ce que cette commande ne retire jamais, la copie `msdb_ancienne` et le dossier d'export. Si la migration est abandonnée, les supprimer à la main.
- Ne touche ni à ce qui existait déjà, ni à `msdb_ancienne`, ni à ce que vous avez ajouté depuis. Si l'un de vos travaux emploie un opérateur, une catégorie ou un proxy importé, celui-ci est `LAISSÉ EN PLACE`, et c'est dit. Pour le retirer aussi : supprimer d'abord votre ajout, puis relancer la même commande. Exception : si vous supprimez à la main le **dernier** travail de l'import, la preuve est perdue ; `-Annuler` cite alors ce qui reste (proxy, credential, opérateur...), à retirer à la main dans SSMS. La simulation ne voit pas ce cas : elle annonce `À RETIRER`.
- L'historique des travaux déjà lancés sur le nouveau serveur est perdu avec eux.
- **En dernier**, quand plus aucun travail n'est actif ici : sur l'ancien serveur, msdb n'a pas changé, mais l'étape 1 de la bascule a désactivé son Agent : **remettre SQL Server Agent en démarrage automatique, puis le démarrer**.

## Si cela bloque

Chercher un mot de la ligne `ÉCHEC`, `IMPOSSIBLE` ou `NON ...` dans la première colonne.

| Message | Cause | Geste |
|---|---|---|
| `Les lancer avec powershell.exe` | fenêtre PowerShell 7 | ouvrir Windows PowerShell 5.1 |
| `Export-Msdb : Le terme ... n'est pas reconnu` | le fichier n'est pas chargé dans cette fenêtre, ou il a été lancé sans le point | `. .\Msdb-ToutEnUn.ps1`, avec le point et l'espace |
| `is not digitally signed`, `n'est pas signé numériquement` | Windows a marqué les fichiers venus d'un courriel ou d'Internet | jouer les deux lignes de « Windows bloque les scripts copiés d'une autre machine ? », au début de ce guide |
| `peut modifier ces scripts` | le dossier des scripts est ouvert à d'autres | jouer la commande `icacls` du message, recopier le fichier |
| `Choisir un dossier au chemin plus court` | plus de 259 caractères | un dossier proche de la racine, `D:\Migration` |
| `tables de msdb ont été modifiées` | table remplacée ou piégée | faire examiner le serveur, ne pas forcer |
| `nom réservé à la réplication ou à CDC` | objet qui s'exécuterait pendant la restauration | faire examiner le serveur ; l'export sans `-Sauvegarde` reste possible |
| `pas assez de place pour la sauvegarde` | disque trop plein | libérer de la place, ou `-DossierSauvegarde` sur un autre disque |
| `SAUVEGARDE NON FAITE` | le compte du service SQL Server, nommé dans la ligne, n'écrit pas dans ce dossier | lui en donner le droit, ou un autre dossier. L'export T-SQL, lui, est bon |
| `cet export est INCOMPLET` | une famille n'a pas pu être lue | refaire l'export |
| `a changé depuis l'export`, `une ligne que l'export n'a pas écrite`, `ne correspond pas à l'inventaire` | un fichier du dossier a été modifié | retrouver l'original, ou refaire l'export |
| `ce n'est pas l'export dont vous avez noté l'empreinte` | mauvais dossier, ou dossier modifié | reprendre l'original. Ne rien importer de celui-ci |
| `vient de la version ..., que celle-ci ne sait pas rejouer` | export fait par une autre version des scripts | refaire l'export avec cette livraison |
| `le journal de l'import ... ne peut pas être suivi` | `import_<serveur>.etat` peut être modifié par d'autres que les administrateurs, souvent après une copie du dossier | vérifier que c'est le vôtre, jouer les trois commandes `icacls` du message dans l'ordre, relancer |
| `tiré du même modèle. Il n'est pas suivi` | journal d'un autre serveur, cloné de la même machine | rien : c'est voulu. Pour annuler l'import de l'autre, se placer sur lui |
| `rien ne prouve qu'il vienne de l'import` | serveur revenu à un état d'avant, ou cloné, ou tous les travaux de l'import supprimés à la main | regarder l'élément, et le retirer à la main s'il vient de l'import |
| `un import plus récent est encore en place` | `-Annuler` avec le premier de deux exports | annuler d'abord celui que le message cite |
| `contrôle « ... » impossible sur ce serveur`, `impossible à vérifier ici` | SQL Server a refusé une question : lecteur pas prêt, verrou, droit | rien n'est perdu : vérifier ce point à la main, ou relancer la même commande |
| `SQL Server Agent est arrêté sur ce serveur` | ses réglages ne peuvent pas s'écrire | le démarrer, relancer l'import : il ne fera que ce qui manque. Après une bascule abandonnée, ne le démarrer qu'une fois l'Agent de l'ancien serveur arrêté : les travaux déjà réactivés partiraient des deux côtés |
| `n'est pas celui de l'ancien` | credential, proxy ou utilisateur de même nom, mais pour un autre compte | si c'est voulu, le dire dans `CORRESPONDANCES.csv` ; sinon renommer l'un des deux |
| `la première ligne doit être « Genre;Ancien;Nouveau;Emplois »` | `CORRESPONDANCES.csv` enregistré avec des virgules | le corriger dans le Bloc-notes |
| `ce dossier contient des exports` | dossier parent donné à la place du dossier daté | reprendre le chemin que le message propose |
| `elle n'est pas plus récente` | vous êtes sur l'ancien serveur, qui porte souvent le même nom | changer de machine |
| `un autre import est en cours` | deux fenêtres, ou deux personnes | attendre la fin de l'autre |
| `le journal ... ne peut pas s'écrire` | disque plein, ou dossier en lecture seule | libérer de la place, puis relancer. Rien n'a été changé |
| `connexion perdue`, `SQL Server ne peut plus écrire` | réseau, redémarrage, disque du serveur plein | corriger, puis relancer la même commande |
| `le login ... manque`, `le compte Windows ... est inconnu` | compte de l'ancienne machine | le créer, ou le remplacer dans `CORRESPONDANCES.csv` |
| `il n'a pas de login à lui ici` | propriétaire connu de Windows seulement | créer son login, ou vérifier qu'il entre par un groupe |
| `ce serveur a déjà ... qu'il tient pour le même nom` | même nom à la casse ou aux accents près | renommer l'un des deux, puis relancer l'import |
| `REFUSÉ par SQL Server ... 14516` | le propriétaire n'a pas accès au proxy | vérifier que son login existe, relancer l'import |
| `déjà réactivé le ..., puis coupé` | vous l'avez coupé après une première réactivation | rien, ou le nommer avec `-Seulement` |
| `0 réactivé(s), 0 à revoir` | tout est déjà actif ici, ou les travaux étaient coupés un à un sur l'ancien serveur lors de l'export | dans le second cas : si le nouvel export n'a pas été importé, déplacer son dossier et réactiver avec celui d'avant ; s'il l'a été, ne pas le déplacer, et activer les travaux dans SSMS |
| `le travail qu'elle lance ... reste coupé` | par prudence : l'alerte pourrait lancer un travail qui ne doit pas partir | régler d'abord ce travail, puis relancer `-Reactiver` |
| `n'est pas la sauvegarde faite par cet export` | autre fichier donné à `-FichierSauvegarde` | donner la `msdb.bak` de cet export, ou une copie exacte |
| `ce poste ne lit pas ce fichier` | `-FichierSauvegarde` donne un chemin que seul le serveur voit | lancer la commande sur le nouveau serveur lui-même |
| `Un export plus récent existe` | vous réactivez avec un vieil export | reprendre la commande avec celui que le message cite, empreinte vérifiée |
| `éléments avaient été réactivés, puis coupés` | bascule abandonnée, puis refaite | copier la commande que la ligne donne |
| `aucune saisie notée` | mot de passe d'un credential jamais saisi par ces scripts | `-SaisirSecrets`, ou SSMS ; s'il est déjà bon, rien |
| `GARDÉ, existait avant l'import` | credential ou compte de courriel qui n'est pas à l'import | vérifier qu'il a son mot de passe ; sinon le lui donner dans SSMS |
| `encore employé par` | l'élément sert à un travail, une alerte ou un proxy à vous | rien, ou supprimer d'abord ce qui l'emploie, puis relancer `-Annuler` |
| `aucun import noté de cet ancien serveur ne l'a créé` | l'élément existait avant l'import, ou `import_<serveur>.etat` n'est plus à côté | remettre ce fichier à sa place ; sinon, activer l'élément à la main dans SSMS |
| `il a changé sur l'ancien serveur depuis l'import` | travail modifié entre les deux exports | corriger ici, ou annuler et réimporter ; sinon le nommer avec `-Seulement` |
| `ABSENT de ce serveur` à la saisie des mots de passe | l'élément n'a pas été importé | relancer l'import, lire sa raison, puis recommencer la saisie |
| `n'a pas le correctif de CVE-2026-47295` | SQL Server 2025 pas à jour | installer la dernière mise à jour cumulative ; sinon `-AccepterSansCorrectif`, en connaissance de cause |
| `restée « en cours de restauration »` | restauration de la copie coupée | `DROP DATABASE [msdb_ancienne];` puis relancer |
| `certificat` à la connexion | certificat du serveur non reconnu | en installer un, ou `-AccepterCertificat` en connaissance de cause |
| `chiffrement strict` | l'instance n'accepte que TDS 8.0, que Windows PowerShell 5.1 ne parle pas | lever cette option le temps de la migration |
| `@@SERVERNAME vaut ...` | machine renommée après l'installation de SQL Server | `sp_dropserver`, `sp_addserver ..., 'local'`, redémarrer SQL Server |

### Si la copie est refusée (erreur 3168)

Microsoft écrit qu'une msdb d'une version antérieure ne se restaure pas, sans parler du cas d'un autre nom. Au banc, 2016 SP3 et 2022 vers 2025 passent, et `DBCC CHECKDB` ne trouve rien. 2014 SP3 passe aussi. Si votre version est refusée :

1. sur l'**ancien** serveur, créer une base ordinaire `msdb_ancienne` et y copier les tables utiles : `SELECT * INTO msdb_ancienne.dbo.sysjobs FROM msdb.dbo.sysjobs;` puis `sysjobsteps`, `sysschedules`, `sysjobschedules`, `sysjobhistory`, `backupset`, `backupmediafamily` ;
2. sauvegarder cette base et la restaurer sur le nouveau : c'est une base ordinaire, cas pris en charge ;
3. la passer en `RESTRICTED_USER`, puis en `READ_ONLY`.

Cela écrit sur l'ancien serveur : à décider, pas à faire en silence.

## Rejouer un fichier à la main

Les fichiers `10-` à `97-` se jouent dans SSMS, dans l'ordre des numéros. **Jamais `99-annexe-non-rejoue.sql` en entier** : c'est un carnet de morceaux à lire et à choisir un par un.

> **Joué à la main, un fichier ne demande aucun accord.** `20`, `40`, `50`, `80`, `90`, `95`, `96` et `97` portent aussi ce que l'import ne donne qu'avec votre oui : `db_owner`, `CONTROL`, un proxy ouvert à tous, du code. Chaque lot concerné commence par `ATTENTION : l'import demande -Avec...` : retirer ceux dont vous ne voulez pas avant de jouer le fichier.

Avec `sqlcmd`, les options comptent :

```
sqlcmd -S SERVEUR -E -b -x -f 65001 -i 61-travaux.sql
```

`-x` empêche `sqlcmd` de prendre les jetons de l'Agent pour ses variables, `-f 65001` garde les accents. Ajouter `-C` si le certificat du serveur n'est pas reconnu. Ce qui est joué à la main n'est pas noté : `-Reactiver` et `-Annuler` ne le connaîtront pas.

## Ce que les scripts font, et ne font jamais

- Une seule écriture directe dans une table de Microsoft, faute de procédure : le propriétaire et la marque « chiffré » d'un paquet SSIS (`sysssispackages`). Tout le reste passe par les procédures de msdb.
- Jamais de suppression, sauf `-Annuler`, et seulement de ce qu'ils ont créé.
- Jamais « sa » à la place d'un propriétaire, jamais une étape sans son proxy, jamais un ActiveX converti.
- Jamais un mot de passe reconnu à l'écran, dans un journal ou dans un fichier. **Limite** : ceux des commandes et des paquets SSIS sont reconnus à leur forme (`-P`, `password=`, `PASSWORD = '...'`...). Un mot de passe écrit autrement, sans aucun mot qui l'annonce, passerait en clair. C'est pourquoi les étapes douteuses sont listées à relire, et le dossier doit rester fermé, puis être supprimé.
- Pas repris, mais toujours nommés dans `A-REFAIRE-A-LA-MAIN.md` : réplication, Log Shipping, CDC, serveurs maîtres et cibles, objets Service Broker, clés étrangères des tables ajoutées, assemblies, certificats. Le T-SQL est prêt dans `99-annexe-non-rejoue.sql` quand il existe.
