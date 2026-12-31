# Résultats du banc MSDB

> Porte sur la version 1.7 en 42 fichiers, dont `Msdb-ToutEnUn.ps1` réunit le code. Pour le fichier unique, voir le tableau du guide.

**31/12/2026, 07:27. La 1.7 fait ce qu'elle promet, de 2014, 2016 et 2022 vers 2025, sur 174 cas. Quatre défauts restent, connus et sans perte de travaux. Garder le dossier d'export sous clé : il peut contenir un mot de passe que rien n'annonce.**

- **Scripts jugés : version 1.7**, tels quels, 42 fichiers contrôlés un par un ; empreinte de leur liste `EMPREINTES.txt` : `BB876A0C59F1153B89314C8ECACDC4C0D7BB20BA388D6C7B06A8A3B877CE4C71` (empreinte du banc `7D3177C9B718`).
- **Anciens serveurs** : SQL Server 2016 SP3 (13.0.6404.1, Developer), 2014 SP3 (12.0.6024.0, Express), 2022 (16.0.1000.6, Developer). **Nouveau** : 2025 (17.0.1000.7, Enterprise Developer).
- **Sur cette version** : 656 contrôles bons, 5 faux, de 4 causes.

**Ce qui est faux (4)**

- **Une commande saine peut être abîmée** : si `sqlcmd` ou `bcp` est suivi, sur la même ligne, d'un programme avec une option `/P` (`forfiles /P D:\Sauvegardes ...`), le dossier est pris pour un mot de passe et remplacé par `MOT_DE_PASSE_A_SAISIR`. D'après le contrôle indépendant de la 1.6, le travail est cité et reste coupé. Remettre le dossier avant de l'activer.
- **Mot de passe entre accolades dans une chaîne ODBC** (`PWD={...}`) : à la saisie, la question ne dit pas que les accolades sont à retaper. Sans elles, l'étape échoue. Avec elles, la commande revient à l'identique (essayé depuis la 2022).
- **Msdb du nouveau serveur restaurée, import refait, puis `-Annuler`** : l'opérateur de secours reste, et c'est dit avec sa raison (SQL 14504). À retirer à la main.
- **Dernier travail de l'import supprimé à la main, puis `-Annuler` relancé** : un proxy et un credential restent, chacun cité (« rien ne prouve qu'il vienne de l'import »). À retirer à la main.

**Vu par un contrôle indépendant, pas par ce banc** (`verif-16-xt\DEFAUTS.md`, sur la 1.6) : d'autres écritures de mots de passe restent en clair dans l'export **sans être citées**, par exemple `dtexec ... /P x && sqlcmd -E ...` sur une même ligne, ou une valeur qui commence par `$` ou `@` après `/p:`. Mes témoins ne couvrent pas ces formes. Le dossier d'export se garde donc sous clé, puis s'efface, quoi que dise la liste.

**Ce qui n'est pas prouvé**

- **Pas rejoué sur la 1.7, avec la dernière version où ce fut joué et le verdict** : 500 travaux (1.0, bon) ; disque plein (1.0, bon) ; 2022 : coupures, même import que depuis la 2016 (jamais joué) ; Windows en turc (1.4, bon).
- **2014 : prouvé avec l'édition Express SP3 seulement.** Elle n'a pas SQL Server Agent en marche : faire tourner un travail sur la 2014 n'est pas prouvé. Express a aussi refusé trois cas du jeu d'essai (compteur de performance, Log Shipping, capture de données).
- **Lancement à distance** (`-Serveur AUTRE`) : pas essayé. Au banc, chaque commande tourne sur le serveur lui-même ; les VM n'ont pas de réseau.
- **Comptes d'un vrai domaine Windows** : pas essayé. Au banc, ce sont des comptes locaux.
- **Un Windows et un SQL Server installés en français** : déduit. Au banc, les réglages régionaux, la langue de la connexion et le nom du service sont en français, pas les messages.
- **Cible 2025 à jour, ou édition Standard** : pas essayé. Le banc a la 2025 d'origine (17.0.1000.7), Enterprise Developer, sans le correctif de la CVE-2026-47295.
- **Un courriel vraiment parti, un vrai serveur maître ou cible, un vrai secondaire de Log Shipping** : pas essayé.
- **Un plan de maintenance créé par SSMS** : pas essayé. Au banc, chaque tâche est fabriquée par la bibliothèque de la 2016.
- **La saisie des mots de passe par une vraie personne** : au banc, le clavier est simulé.

« Scripts » : la version avec laquelle l'essai a été joué. « aucun » : essai de SQL Server seul, sans les scripts.

## 1. Verdict par essai demandé, 2016 vers 2025

| Essai | Verdict | Scripts | Constat |
|---|---|---|---|
| Source inchangée | essayé et bon | 1.7 | 0 différence entre deux relevés complets, avant et après ; 206 instructions tracées, aucune n'écrit |
| Mots de passe dans l'export | essayé et bon | 1.7 | dix sortes de mots de passe témoins, cherchés en clair et en hexadécimal, à l'écran et dans tous les fichiers : aucun trouvé, sauf dans `msdb.bak` (partie 6) et celui mis dans une variable au nom neutre, que la liste cite « à relire » |
| Tables de msdb falsifiées par un tiers | essayé et bon | 1.7 | l'export refuse de les lire et les nomme |
| Déclencheur caché dans l'ancienne msdb | essayé et bon | 1.7 | cité par l'export ; ne s'exécute ni pendant la restauration à côté, ni pendant un import avec tous les accords |
| Simulation | essayé et bon | 1.7 | rien n'est changé sur la cible |
| Exécution | essayé et bon | 1.7 | 57 contrôles bons, 0 faux, en 105 secondes |
| Deuxième exécution | essayé et bon | 1.7 | aucun doublon |
| Coupure en plein import, puis reprise | essayé et bon | 1.7 | tué après 23, 110 et 173 éléments écrits sur 187, puis repris : aucun travail à moitié créé, même résultat qu'un import complet |
| Retour en arrière | essayé et bon | 1.7 | la cible revient à son état d'avant |
| Réactivation | essayé et bon | 1.7 | 61 états d'origine rendus sur 62, 1 laissé coupé, avec la raison écrite |
| Réactivation avec un deuxième export | essayé et bon | 1.7 | 61 états d'origine rendus sur 62, 1 laissé coupé, avec la raison écrite |
| Saisie des mots de passe, clavier simulé | essayé et bon | 1.7 | 7 contrôles bons, 0 faux ; ensuite, 62 états d'origine rendus sur 62 |
| Import avec tous les accords | essayé et bon | 1.7 | 53 contrôles bons, 0 faux |
| Propriétaires, lecteurs et partages remplacés | essayé et bon | 1.7 | 11 contrôles bons, 0 faux |
| msdb restaurée sous un autre nom | essayé et bon | 1.7 | fermée, en lecture seule, vraie msdb intacte |
| Tâches de plan de maintenance, sans Integration Services | **essayé et faux** | aucun | 7 tâches sur 7 échouent, sauvegarde comprise ; les mêmes réussissent sur la 2016 |
| Les mêmes, Integration Services installé | essayé et bon | aucun | 7 tâches sur 7 réussissent, sauvegarde comprise |
| Casse exprès | essayé et bon | 1.7 | sur 35 éléments cassés exprès, 35 vus par `Comparer-Msdb.ps1`, aucun manqué |
| Erreurs annoncées par les scripts | **essayé et faux** | 1.7 | restauree-annuler2 : 1 ligne(s) : LAISSÉ EN PLACE opérateur « banc_secours » : SQL 14504 : 'banc_secours' is the fail-safe opera... |

## 2. Autres anciens serveurs, vers 2025

| Essai | Verdict | Scripts | Constat |
|---|---|---|---|
| **2014 SP3** (12.0.6024.0, Express) : export, source inchangée | essayé et bon | 1.7 | aussi avec « Agent XPs » coupé, comme quand son Agent est arrêté |
| 2014 : import en 2025 | essayé et bon | 1.7 | 48 contrôles bons, 0 faux |
| 2014 : comparaison, restauration à côté, réactivation | essayé et bon | 1.7 | 3 contrôles bons, 0 faux |
| 2014 : retour en arrière | essayé et bon | 1.7 | 0 différence avec l'état d'avant |
| **2022** (16.0.1000.6) : export, source inchangée | essayé et bon | 1.7 | 8 contrôles bons, 0 faux |
| 2022 : import en 2025, deuxième exécution, comparaison | essayé et bon | 1.7 | 60 contrôles bons, 0 faux |
| 2022 : msdb restaurée sous un autre nom | essayé et bon | 1.7 | 3 contrôles bons, 0 faux |
| 2022 : saisie des mots de passe | essayé et bon | 1.7 | 7 contrôles bons, 0 faux |
| 2022 : réactivation | essayé et bon | 1.7 | 61 états d'origine rendus sur 62, 1 laissé coupé, avec la raison écrite |
| 2022 : retour en arrière | essayé et bon | 1.7 | 0 différence avec l'état d'avant |
| 2022 : coupures et reprise | pas essayé |  |   |
| **Instances nommées**, sensibles à la casse, 2016 vers 2025 | essayé et bon | 1.7 | 59 contrôles bons, 0 faux |

## 3. Essais durs

| Essai | Verdict | Scripts | Constat |
|---|---|---|---|
| Noms avec apostrophes, crochets, accents, chinois ; textes piégés ; très longs textes | essayé et bon | 1.7 | dans la source de tous les essais, 174 cas |
| 500 travaux, commande de 300 000 caractères, paquet de 5 Mo | essayé et bon | 1.0 | 5 contrôles bons, 0 faux |
| Disque plein | essayé et bon | 1.0 | 5 contrôles bons, 0 faux |
| Connexion coupée, SQL Server redémarré | essayé et bon | 1.7 | 6 contrôles bons, 0 faux |
| Droits insuffisants | essayé et bon | 1.7 | 4 contrôles bons, 0 faux |
| Instances nommées | essayé et bon | 1.7 | 59 contrôles bons, 0 faux |
| Cible non vide | essayé et bon | 1.7 | 5 contrôles bons, 0 faux |
| Mauvais ordre des commandes, deux imports à la fois | essayé et bon | 1.7 | 20 contrôles bons, 0 faux |
| Export incomplet | essayé et bon | 1.7 | 8 contrôles bons, 0 faux |
| Agent arrêté, sur l'ancien puis sur le nouveau | essayé et bon | 1.7 | 4 contrôles bons, 0 faux |
| Windows en français, en anglais et en turc ; serveur en français | essayé et bon | 1.7 | 5 contrôles bons, 0 faux |

## 4. Défauts des relectures et des audits, essayés un par un

| Essai | Verdict | Scripts | Constat |
|---|---|---|---|
| S4, N11 : mot de passe d'étape qui commence par un signe, ou entre guillemets doubles : absent de l'export | essayé et bon | 1.7 | aucune forme en clair |
| A : mot de passe mis dans une variable PowerShell au nom neutre : masqué, ou cité « à relire » | essayé et bon | 1.7 | en clair dans le .sql, et dit : - « banc_Mot de passe en variable » : L'étape 1 cite un compte, une clé ou un jeton, et aucun mot de passe n'y a ét... |
| A : fin d'un mot de passe avec « ; », guillemet ou apostrophe doublés, espace : absente de l'export | essayé et bon | 1.7 | sept formes dans des étapes, neuf paquets SSIS : rien en clair |
| S9 : mot de passe gardé par une table ajoutée : absent de l'export | essayé et bon | 1.7 | trois tables, rien en clair |
| N9 : Integration Services dit dans « Avant tout » | essayé et bon | 1.7 | oui |
| D16 : travail maison en catégorie de réplication, T-SQL gardé | essayé et bon | 1.7 | repris comme un travail ordinaire |
| à prévoir, dit par l'import : Integration Services absent | essayé et bon | 1.7 | À PRÉVOIR Integration Services : pas installé sur ce serveur (service MsDtsServer170 absent). Sans lui, toutes les tâches des plans de maintenance... |
| à prévoir, dit par l'import : D12 : redémarrer l'Agent | essayé et bon | 1.7 | À PRÉVOIR service « SQL Server Agent » : le redémarrer maintenant. Il ne lit ses réglages, messagerie comprise, qu'à son démarrage : sans cela, auc... |
| à prévoir, dit par l'import : D6 : message 1205 à rendre journalisé | essayé et bon | 1.7 | À PRÉVOIR alerte « banc_Interblocage 1205 » : son message « 1205 » n'est pas écrit dans le journal Windows ici, elle resterait muette. EXEC sp_alte... |
| D1 : commandes sans vrai mot de passe, identiques | essayé et bon | 1.7 | 0 étape(s) sur 4 changée(s) ou absente(s) : |
| D1 : autour d'un vrai mot de passe, rien n'est perdu | essayé et bon | 1.7 | seul le mot de passe est remplacé, le reste de la commande est là |
| AUD-2 : GRANT CONTROL à banc_app : non remis sans accord, et dit | essayé et bon | 1.7 | attend l'accord, et c'est dit |
| AUD-2 : GRANT UPDATE sur sysjobsteps à banc_app : non remis sans accord, et dit | essayé et bon | 1.7 | attend l'accord, et c'est dit |
| AUD-12 : proxy ouvert à public : non remis sans accord, et dit | essayé et bon | 1.7 | attend l'accord, et c'est dit |
| AUD-12 : refus posé sur guest, remis d'office | essayé et bon | 1.7 | présent sur la cible |
| R12 : alerte sur l'erreur 50000, reprise | essayé et bon | 1.7 | présente |
| S3 : GRANT ALTER ANY ROLE à banc_stagiaire : non remis sans accord, et dit | essayé et bon | 1.7 | attend l'accord, et c'est dit |
| S3 : GRANT INSERT à banc_stagiaire : non remis sans accord, et dit | essayé et bon | 1.7 | attend l'accord, et c'est dit |
| S3 : GRANT CONTROL à banc_stagiaire : non remis sans accord, et dit | essayé et bon | 1.7 | attend l'accord, et c'est dit |
| S8 : paquet SSIS que public peut réécrire : dit | essayé et bon | 1.7 | non repris ouvert à public, et c'est dit |
| D28 : droit d'origine retiré à public sur l'ancien serveur : retiré ici aussi, ou dit | essayé et bon | 1.7 | - « public / GRANT SELECT sur dbo.backupset » : Droit d'origine retiré sur l'ancien serveur. Le nouveau le redonne à neuf. **Geste :** Si c'était v... |
| D50 : interdiction posée à public : reprise, et jamais présentée comme une ouverture | essayé et bon | 1.7 | reprise d'office |
| D05 : compte coupé sur l'ancien serveur : coupé ici aussi, ou dit | essayé et bon | 1.7 | il n'entre pas |
| D29 : procédure maison de master, appelée par un travail et absente ici : dit | essayé et bon | 1.7 | - « master.dbo.banc_usp_Entretien » : Ajoutée par vos équipes dans master, que la migration des bases ne recopie pas. Appelée par « banc_Appelle un... |
| D31 : unité de sauvegarde employée par un travail et absente ici : dit | essayé et bon | 1.7 | - « banc_unite_logique » : Déclarée dans master (C:\BancMsdb\sorties\unite.bak), que la migration des bases ne recopie pas. Employée par « banc_Sau... |
| D28 bis : guest fermé dans l'ancienne msdb : fermé ici aussi, ou dit | essayé et bon | 1.7 | - « guest / GRANT CONNECT » : guest a été fermé dans l'ancienne msdb. Il entre dans toute msdb neuve : la porte est rouverte. **Geste :** Si c'étai... |
| D42 : SQL Native Client, absent de la 2025 : dit | essayé et bon | 1.7 | - « banc_Native Client » : Étape 1 : Emploie SQL Server Native Client (SQLNCLI), que SQL Server 2022 et 2025 n'installent plus : sans lui, la conne... |
| D44 : propriétaire administrateur seulement sur l'ancien serveur : dit | essayé et bon | 1.7 | À PRÉVOIR propriétaire « banc_admin_ancien » : administrateur de l'ancien serveur, pas de celui-ci. Ses travaux y perdent leurs droits, et leurs ét... |
| A : mot de passe collé à son option (7z, rar, mysql) : la suite de la commande est gardée | essayé et bon | 1.7 | quatre commandes, chacune gardée jusqu'au bout |
| N6 : un texte masqué n'est pas dit différent | essayé et bon | 1.7 | aucun élément « bavard » dit différent |
| D11 : la comparaison rappelle les mots de passe non saisis | essayé et bon | 1.7 | compte de courriel et credential cités |
| D1 : après la saisie, les commandes T-SQL sont celles de la source | essayé et bon | 1.7 | 0 étape(s) sur 2 différente(s) |
| S4 : après la saisie, les six commandes à signe sont celles de la source | essayé et bon | 1.7 | 0 étape(s) sur 6 différente(s) |
| A : après la saisie, les autres commandes masquées sont celles de la source | **essayé et faux** | 1.7 | 1 étape(s) sur 14 différente(s) : banc_Secrets coupés / 6 Accolades ODBC |
| N16 : liste des gestes à faire rangée ailleurs : -Reactiver marche encore | essayé et bon | 1.7 | code 1 ; FIN : réactivation terminée, 25 à réactiver, 6 à revoir, 1 à lancer à la main |
| N16 : liste des gestes à faire rangée ailleurs : -Annuler marche encore | essayé et bon | 1.7 | code 0 ; FIN : retour en arrière terminé, 187 élément(s) à traiter, 0 en échec |
| R10 : travail lancé au démarrage de l'Agent, dit après la réactivation | essayé et bon | 1.7 | À LANCER travail « banc_Veille permanente » : il ne part qu'au démarrage de l'Agent, qui tourne déjà. EXEC msdb.dbo.sp_start_job @job_name = N'banc... |
| D20 : sauvegarde rangée ailleurs, la comparaison marche encore | essayé et bon | 1.7 | code 1 ; FIN : comparaison terminée, 96 écart(s) |
| J : proxy importé, employé par un travail de l'administrateur : gardé avec ses droits, et dit | essayé et bon | 1.7 | avant : accès banc_app, accès banc_Rôle d'été [à], accès SRVSQL01\banc_Groupe du proxy, sous-système CmdExec, sous-système PowerShell // après : ac... |
| C : import coupé, travail adapté, import relancé, puis -Annuler : le travail de l'administrateur reste | essayé et bon | 1.7 | « banc_Appelle une procédure maison », coupure après 140 éléments : il est toujours là, tel qu'il l'a écrit ; relance : code 1 ; FIN : retour en ar... |
| T1 : msdb de la cible restaurée, puis -Annuler : rien de l'administrateur n'est touché, et c'est dit | essayé et bon | 1.7 | code 1 ; 0 différence(s) : ; ATTENTION : aucun des travaux que cet import a créés n'est sur ce serveur. Il a pu être remis à un état d'avant (insta... |
| B : credential resté dans master après une msdb restaurée : redemandé à la saisie, ou dit | essayé et bon | 1.7 | GARDÉ, existait avant l'import : Mot de passe du credential « banc_credential », compte SRVSQL01\banc_proxy. S'il n'a jamais reçu son mot de passe... |
| T1 : import refait avec le même dossier, puis annulé : seul ce qui vient de l'import part | **essayé et faux** | 1.7 | codes 1 et 1 ; 1 différence(s) : opérateur / banc_secours / actif=1 ; courriel=secours@banc.invalid ; récepteur= ; net send= ; semaine=90000-180000... |
| R1 : serveur renommé, la réactivation retrouve son import | essayé et bon | 1.7 | serveur SRV-RENOMME ; code 1 ; 24 élément(s) réactivé(s) |
| R7 : travail importé puis renommé, retiré par -Annuler, et dit | essayé et bon | 1.7 | encore là : 0 ; nouveau nom dit : oui |
| R8 : travail importé que lance une alerte de l'administrateur, laissé en place et dit | essayé et bon | 1.7 | l'alerte lance encore son travail : oui |
| chaque élément dit « RETIRÉ » a vraiment disparu | essayé et bon | 1.7 | 174 retrait(s) annoncé(s) ; encore là : aucun |
| R1 : serveur renommé, -Annuler retire tout le reste | essayé et bon | 1.7 | code 1 ; 0 travail(x) importé(s) encore là |
| G : opérateur et compte de courriel renommés, puis -Annuler : aucun travail pris pour « changé » | essayé et bon | 1.7 | 0 travail(x) importé(s) encore là, hors celui que lance l'alerte de l'administrateur |
| S10 : proxy et credential de même nom, autre compte : aucun accès donné, et c'est dit | essayé et bon | 1.7 | rien n'est donné ; dit différent |
| N17 : catégorie d'alertes créée même si celle des travaux, de même nom, est déjà là | essayé et bon | 1.7 | catégorie d'alertes : 1 ; alerte dans sa catégorie : 1 ; travail : 1 |
| S10 : rôle de même nom, membre de db_owner ici : aucun membre ajouté sans accord | essayé et bon | 1.7 | aucun membre ajouté |
| S17 : la saisie laisse le credential que l'import n'a pas créé | essayé et bon | 1.7 | code 1 ; credential inchangé ; FIN : secrets saisis, 23 fait(s), 1 à saisir, 1 gardé(s) sans saisie notée : à vérifier |
| AUD-4 : aucun déclencheur ajouté ne se retrouve sur une table de Microsoft | essayé et bon | 1.7 | 0 déclencheur(s) du jeu d'essai sur une table de Microsoft |
| R13 : procédure recréée sous un ancien nom, jamais avec le mauvais code | essayé et bon | 1.7 | bon code sous le bon nom |
| N7 : procédure « SET password = @p WHERE » reprise à l'identique | essayé et bon | 1.7 | cible : objet utilisateur / dbo.banc_Changer mot de passe / SQL_STORED_PROCEDURE ; sur= / 180 caractère(s), 37DA194BA75A878970127541 |
| S1 : procédure EXECUTE AS SELF d'un simple utilisateur : ne le rend pas administrateur | essayé et bon | 1.7 | rendu : non recréée |
| S3 (1.2) : fonction appelée par une contrainte : pas exécutée avec les droits de l'administrateur | essayé et bon | 1.7 | 0 exécution(s) en administrateur pendant l'import |
| T4 : travail coupé après la réactivation, -Reactiver relancé : il reste coupé, et c'est dit | essayé et bon | 1.7 | NON RÉACTIVÉ travail « banc_PowerShell » : déjà réactivé le 2026-12-31 à 06:13, puis coupé : c'est votre choix, il est gardé. Pour le rallumer : -S... |
| travail importé puis renommé, second export : pas de double, et c'est dit | essayé et bon | 1.7 | DIFFÉRENT, laissé tel quel : travail « banc_Commande longue » : vous l'avez renommé « admin_Commande renommée » depuis l'import. Il n'est pas recré... |
| T16 : travail adapté après l'import : gardé avec son proxy, dit ; les autres travaux partent | essayé et bon | 1.7 | adapté, sous son proxy : 1 ; autres travaux importés encore là : 0 ; LAISSÉ EN PLACE travail « banc_CmdExec sous proxy » : vous l'avez changé depui... |
| T16 : travail supprimé à la main, -Annuler relancé : la cible est comme avant | **essayé et faux** | 1.7 | code 1 ; 7 différence(s) : accès au proxy / banc_proxy / type=0 ; SRVSQL01\banc_Groupe du proxy // accès au proxy / banc_proxy / type=0 ; banc_app... |
| T3 : un second administrateur réactive | essayé et bon | 1.7 | 25 élément(s) réactivé(s) ; CODE 1 |
| T3 : un second administrateur annule : la cible est comme avant | essayé et bon | 1.7 | 0 différence(s) ; CODE 0 ; |
| chaque élément dit « RETIRÉ » a vraiment disparu | essayé et bon | 1.7 | 167 retrait(s) annoncé(s) ; encore là : aucun, rejugé sur les mêmes fichiers : un des deux horaires du même nom est parti, l'autre est dit « LAISSÉ... |
| D3 : deux lecteurs qui se suivent, chacun remplacé une seule fois | essayé et bon | 1.7 | lu : cmd.exe /c copy "E:\Données $1\Depot\a.txt" "F:\Archives\a.txt" |
| D3 : nom de serveur remplacé seulement quand il est un mot entier | essayé et bon | 1.7 | lu : EXEC [SRV25].master.dbo.sp_who; DELETE FROM BANC_Metier.dbo.Produits WHERE id = 1; SELECT * FROM OPENQUERY(SRV25, 'SELECT 1'); |
| R11 : correspondances enregistrées avec des virgules | essayé et bon | 1.7 | code 2 ; ÉCHEC : C:\BancMsdb\correspondances-virgules.csv : la première ligne doit être « Genre;Ancien;Nouveau;Emplois », avec des points-virgules.... |
| A : commande saine (sqlcmd -E, forfiles /P) : identique, aucun mot de passe annoncé | **essayé et faux** | 1.7 | le dossier de forfiles est pris pour un mot de passe et remplacé par la marque : 98 caractères sur l'ancien, 105 sur le nouveau ; vu dans l'essai d... |
| S5 : service SQL Server sous LocalSystem : export et msdb.bak réservés aux administrateurs | essayé et bon | 1.7 | compte du service : LocalSystem ; code 1 ; msdb.bak : là ; autres lecteurs : aucun |
| S2 : l'export ne fait pas partir le déclencheur DDL caché | essayé et bon | 1.7 | 2 témoin(s) avant, 2 après ; code 1 |
| S2 : déclencheur DDL de l'ancienne msdb : cité par l'export | essayé et bon | 1.7 | AVANT TOUT : déclencheur DDL de msdb « (base).banc_trg_piege » : Déclencheur « banc_trg_piege » : son code s'exécute à chaque changement de structu... |
| S2 : restauration à côté : aucun code de l'ancienne msdb ne s'exécute | essayé et bon | 1.7 | 0 exécution(s) en administrateur ; code 1 ; FIN : ancienne msdb restaurée sous le nom msdb_ancienne |
| S16 : déclencheur DDL repris avec tous les accords : il ne part pas pendant l'import | essayé et bon | 1.7 | 0 exécution(s) en administrateur ; code 1 ; recréé, coupé |
| S16 : l'import dit que ce déclencheur est à relire | essayé et bon | 1.7 | À PRÉVOIR déclencheur DDL de msdb « banc_trg_piege » : il est coupé ici, exprès. Actif sur l'ancien serveur, il s'exécute avec les droits de qui ch... |
| R2 : -Annuler avec le second export parle du premier | essayé et bon | 1.7 | code 1 ; 43 travail(x) importé(s) encore là ; premier dossier cité : oui |
| R15 : dossier renommé, un export plus récent est encore vu | essayé et bon | 1.7 | code 2 ; FIN : réactivation échouée |
| R3 : réactiver avec un export incomplet ne se dit pas réussi | essayé et bon | 1.7 | code 2 ; 0 travail(x) réactivé(s) ; FIN : réactivation échouée |
| R3 : l'export complet reste utilisable malgré un export incomplet plus récent | essayé et bon | 1.7 | code 1 ; 17 travail(x) réactivé(s) ; FIN : réactivation terminée, 25 réactivé(s), 6 à revoir, 1 à lancer à la main |
| R4 : droit refusé ou retiré par l'administrateur, laissé tel quel | essayé et bon | 1.7 | refus encore là : 1 ; droit retiré puis redonné : 0 |
| R4 : les deux différences de droits sont dites | essayé et bon | 1.7 | dit : sp_send_dbmail, sp_help_operator |
| R5 : réglage changé après l'import, import relancé : la valeur de l'administrateur reste | essayé et bon | 1.7 | valeur gardée : oui ; dit : oui |
| R6 : profil de courriel par défaut de l'administrateur, gardé même avec tous les accords | essayé et bon | 1.7 | il est toujours le profil par défaut |
| D14 : travail coupé entre deux exports, montré par la simulation | essayé et bon | 1.7 | ÉTAT CHANGÉ travail « banc_Historique » : actif à l'export précédent, désactivé dans celui-ci. -Reactiver suivra celui du dossier donné. |
| D15 : retour en arrière, ce que l'administrateur a créé n'a pas bougé | essayé et bon | 1.7 | 3 lien(s) sur 3 encore là : alerte 1, travail 1, profil 1 |
| D15 : ce qui est gardé est dit | essayé et bon | 1.7 | opérateur, catégorie et compte cités |
| D15 : annulation relancée ensuite, la cible est comme avant | essayé et bon | 1.7 | code 0 ; 0 différence(s) : |
| D13 : travail déjà là et actif, l'import le dit | essayé et bon | 1.7 | ACTIFS ICI, comme sur l'ancien serveur, 1 travail : « banc_PowerShell ». Tant que l'ancien tourne, le même traitement part des deux côtés. // DÉJÀ... |
| T34 : fuseau horaire différent, dit par l'import | essayé et bon | 1.7 | À PRÉVOIR fuseau horaire : l'ancien serveur était à UTC+01:00 le jour de l'export, celui-ci est à UTC+09:00. Les travaux partiraient à une autre he... |
| D13 : travail déjà là et actif, la comparaison le dit | essayé et bon | 1.7 | ACTIFS ICI, comme sur l'ancien serveur, 1 travail : « banc_PowerShell ». Tant que l'ancien tourne, le même traitement part des deux côtés. |
| D13 bis : import relancé après une activation, rien de faux sur les états | essayé et bon | 1.7 | le travail actif est dit, ou rien n'est affirmé |

## 5. Verdict par élément, 2016 vers 2025

« Signalé » : l'élément n'est pas repris seul, et l'export ou l'import le dit par son nom, avec le geste à faire. Un élément absent et jamais signalé est noté « faux ».

| Élément | À la source | Import normal | Avec tous les accords | Ce qui est signalé | Casses vues |
|---|---|---|---|---|---|
| Travaux | 57 | essayé et bon, 46 identiques, 11 signalés | pareil | Log Shipping, CDC, multiserveur : recréés par leur fonction ; ActiveX : n'existe plus ; base absente ; propriétaire ou opérateur supprimé : remplaçant à choisir | 3 sur 3 |
| Étapes | 83 | essayé et bon, 50 identiques, 33 signalés | pareil | celles de ces travaux, et une commande qui contenait un mot de passe, masqué | 4 sur 4 |
| Horaires | 37 | essayé et bon, 32 identiques, 5 signalés | pareil | ceux des travaux non recréés | 3 sur 3 |
| Catégories | 7 | essayé et bon, tout identique | pareil |  | 1 sur 1 |
| Opérateurs | 6 | essayé et bon, tout identique | pareil |  | 2 sur 2 |
| Alertes et notifications | 16 | essayé et bon, 15 identiques, 1 signalé | pareil |  | 2 sur 2 |
| Proxys : sous-systèmes, accès | 10 | essayé et bon, 7 identiques, 3 signalés | essayé et bon, 8 identiques, 2 signalés | credential déjà disparu de l'ancien serveur | 2 sur 2 |
| Credential du proxy | 1 | essayé et bon, tout identique | pareil |  | aucune prévue |
| Réglages de l'Agent | 24 | essayé et bon, 22 identiques, 2 signalés | essayé et bon, 23 identiques, 1 signalé | jetons d'alerte (accord demandé), rôle de serveur maître | 1 sur 1 |
| Database Mail | 27 | essayé et bon, 25 identiques, 2 signalés | essayé et bon, 26 identiques, 1 signalé | profil ouvert à tous (accord demandé) | 4 sur 4 |
| Paquets et dossiers SSIS | 18 | essayé et bon, 8 identiques, 10 signalés | essayé et bon, 9 identiques, 9 signalés |  | 2 sur 2 |
| Plans de maintenance | 2 | essayé et bon, 1 identique, 1 signalé | pareil | plan au format SQL Server 2000 | 1 sur 1 |
| Stratégies | 20 | essayé et bon, tout identique | pareil |  | 2 sur 2 |
| Serveurs enregistrés (CMS) | 4 | essayé et bon, 3 identiques, 1 signalé | pareil |  | 1 sur 1 |
| Collecteur de données | 6 | essayé et bon, tout identique | pareil |  | 1 sur 1 |
| Log Shipping | 1 | essayé et bon, 1 signalé | pareil | à reconfigurer, T-SQL fourni | aucune prévue |
| Multiserveur | 2 | essayé et bon, 2 signalés | pareil | serveurs cibles à réinscrire | aucune prévue |
| Service Broker et routes | 4 | essayé et bon, 2 identiques, 2 signalés | pareil | services à recréer depuis leur script | 1 sur 1 |
| Utilisateurs, rôles et droits | 65 | essayé et bon, 46 identiques, 19 signalés | essayé et bon, 61 identiques, 4 signalés | droits trop forts ou ouverts à tous (accord demandé), comptes orphelins, mot de passe de rôle | 2 sur 2 |
| Objets ajoutés dans msdb | 56 | essayé et bon, 1 identique, 55 signalés | essayé et bon, 33 identiques, 23 signalés | accord demandé ; jamais repris : chiffré, déclencheur sur une table de Microsoft, certificat | 3 sur 3 |
| Pages suspectes | 1 | essayé et bon, 1 signalé | pareil | contrôler la base avant de la migrer | aucune prévue |
| Application de la couche données | 1 | essayé et bon, 1 signalé | pareil | à réenregistrer dans SSMS | aucune prévue |

L'historique (exécutions, sauvegardes, courriels) n'est pas rejoué, exprès : il se lit dans la copie de l'ancienne msdb.

## 6. La copie de l'ancienne msdb

- **Elle se restaure sous un autre nom**, depuis 2014, 2016 et 2022. La documentation de Microsoft laissait le doute ; l'essai le lève.
- **Lire ses tables, jamais ses vues.** Essayé et faux pour les vues : 39 vues de Microsoft y lisent en réalité la nouvelle msdb. Au banc, `sysjobs_view` montre 1 travail au lieu de 56.
- **`msdb.bak` contient en clair tout mot de passe écrit dans la commande d'un travail.** Essayé et faux, et aucun script n'y peut rien : effacer ce fichier une fois la copie restaurée.

## 7. Ce que SQL Server fait, vérifié sans les scripts

- **Une alerte active ne lance pas un travail désactivé.** Même alerte, même message sur la 2025 : travail actif, 1 exécution ; travail désactivé, 0.
- **Couper les déclencheurs de la copie ne réveille aucun d'eux** (`DISABLE TRIGGER ALL ON DATABASE`), et `REVOKE` ne les fait ensuite plus partir. Sans cette coupure, ils partent. Essayé sur 2016 et 2025.
- **Le numéro d'un credential supprimé n'est pas redonné au suivant.** Essayé sur 2016 et 2025.
- **Retirer un rôle d'un proxy dans une transaction la condamne** (erreur 3930), même avec `XACT_ABORT` coupé : je croyais le contraire, l'essai le dément.
- **Sans description, un travail reçoit une phrase de SQL Server dans la langue de la connexion** : « Pas de description disponible. » au lieu de « No description available. ». Sans effet.

## 8. Défauts trouvés et leur sort

| Trouvé sur | Défauts, vus sur de vrais serveurs | Sort |
|---|---|---|
| 0.1 à 0.5 | export arrêté au départ ; travaux illisibles ; proxy créé sans ses accès ; stratégie impossible à réactiver ; erreur annoncée au retour en arrière | corrigés, réessayés, bons |
| 0.7 | **retour en arrière qui supprimait un travail de l'administrateur au nom proche** ; deux imports à la fois qui abîmaient la cible ; travaux créés sans leur horaire | corrigés en 1.0, réessayés, bons |
| 1.0 | **mots de passe de paquets SSIS lisibles en hexadécimal** (C1) ; lecteur de DVD vide qui arrêtait l'import (C5) ; alerte WMI, Agent arrêté, démarrage de l'Agent (C2 à C4) | corrigés en 1.2, réessayés, bons |
| 1.2 | **mots de passe qui commencent par `@`, `$`, `:` ou `{` en clair, six formes sur six** (S4) ; colonne `pass` d'une table ajoutée (S9) ; **déclencheur caché de l'ancienne msdb exécuté en administrateur : 3 fois à la restauration à côté, 22 fois à l'import** (S2, S16) ; mot de passe d'un credential de l'administrateur remplacé (S17) ; son opérateur renommé (K1) ; N17, N25, N26 | corrigés en 1.3, réessayés, bons |
| 1.3 | **compte coupé sur l'ancien serveur recréé ouvert** (D05) ; procédure de `master` et unité de sauvegarde absentes, non dites (D29, D31) ; service au nom traduit sur un serveur français (K2) | corrigés en 1.4, réessayés, bons |
| 1.4 | travail pris pour « changé » quand son opérateur a été renommé, donc laissé par `-Annuler` (G). Trouvés par les relecteurs, sans être vus ici : fin d'un mot de passe après « ; » en clair (A), proxy partagé vidé de ses droits (J), travail adapté supprimé après une coupure (C), credential jamais redemandé (B) | corrigés de la 1.5 à la 1.7, réessayés sur la 1.7, bons |
| **1.7** | **commande saine abîmée** (`forfiles /P` après `sqlcmd`, vue d'abord par le contrôle indépendant de la 1.6) ; accolades d'une chaîne ODBC non rappelées à la saisie ; éléments laissés par `-Annuler` dans deux cas rares | **restent**, écrits dans le guide avec leur geste. Une 1.8 qui corrige les deux premiers existe ; elle n'est ni essayée, ni livrée |

Les lettres et numéros viennent des relectures, des audits indépendants et du banc. Chacun a été rejoué ici : voir la partie 4.

## 10. Le banc

- **Machines** : trois VM jetables, sans réseau.
- **174 cas** dans chaque source, pièges de sécurité compris. Relevés, sorties et verdicts : `banc\resultats`, passes `n5` (2016), `s6` (2016), `a4` (2022), `g1` (2016), `k1` (2016), `k2` (2016), `k3` (2016), `f4` (2016), `f5` (2016), `f6` (2016), `f7` (2016), `z7` (2022).
- **Le jugement ne dépend pas des scripts** : un relevé à part compare l'ancien et le nouveau serveur. Un élément absent n'est accepté que si son nom exact est cité avec le geste à faire ; un élément dit « RETIRÉ » doit avoir disparu.
- **Le banc a été éprouvé** : onze fautes mises exprès dans un faux script, onze notées « faux ». Il a aussi revu, sur les versions en cause, les défauts que les relectures annonçaient.
- **Mon banc s'est trompé, et je l'ai corrigé** : un retour en arrière noté « bon » malgré une erreur annoncée (vu à la relecture) ; des coupures avant la première écriture ; des mots de passe non cherchés en hexadécimal, puis des témoins qui ne pouvaient pas montrer le défaut S4 ; le ménage de nuit de Microsoft pris pour un travail parti tout seul ; un second export complet pris pour incomplet ; un clavier simulé qui tapait mal ; en français, la phrase que SQL Server écrit lui-même (« Pas de description disponible. ») prise pour une différence. Chaque verdict rejugé le dit dans `verdicts.csv`.
- **Casses exprès** : faites par lots de six au plus, chacune avec un nom différent, au lieu d'une comparaison par casse, pour tenir l'heure.
- **Relancer**, depuis `banc\` : `.\Derouler-Banc.ps1 -Couple 2016pc -Prefixe <nom> -Remplissage f7 -DossierScripts <dossier> -Etape <étape>`. L'aide du script donne l'ordre des étapes.
