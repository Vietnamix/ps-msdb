# Audit fonctionnel : chaque élément de msdb, de l'export à l'essai

> Porte sur la version 1.7 en 42 fichiers, dont `Msdb-ToutEnUn.ps1` réunit le code. Pour le fichier unique, voir le tableau du guide.

Version 1.7 des scripts. Produit par `essais-hors-serveur\Generer-Audit.py` : les verdicts sont recopiés du banc, aucun n'est écrit à la main.

**Pas prouvé**, une ligne par point :

- **Pas rejoué sur la version livrée, 1.7**, mais bon sur une version d'avant : en 1.0, « disque plein », « volume ».
- **Vu en défaut sur la version livrée, sans danger** : après une msdb restaurée puis un import refait, `-Annuler` laisse l'opérateur de secours de l'Agent, et le dit (« Retour en arrière ») ; quand le dernier travail de l'import a été supprimé à la main, `-Annuler` relancé laisse ce qui reste, proxy et credential compris, et le cite ; dans une chaîne de connexion ODBC, un mot de passe écrit entre accolades se retape avec elles, et la question ne le montre pas (étape 8) ; une commande saine placée après `sqlcmd` ou `bcp` sur la même ligne perd un morceau, et le travail reste coupé (précaution 2).
- **Windows en turc** : bon en 1.4, pas rejoué depuis. **Import coupé depuis une source 2022** : jamais joué ; c'est le même import que depuis la 2016, où il est bon.
- **SQL Server 2014 avec l'Agent en marche** : une vraie source 2014 SP3 a été migrée de bout en bout, mais en édition Express. Elle n'a pas le service SQL Server Agent, et elle refuse trois cas du jeu d'essai sur 171 : Log Shipping, travaux de capture de données (CDC), compteur de performance d'une base. Pour ces trois cas, et pour une édition Standard ou Enterprise, le résultat est déduit de l'essai sur 2016.
- **Domaine Windows** : au banc, comptes et groupes locaux seulement.
- **SQL Server 2025 à jour, ou en édition Standard** : le banc emploie la 17.0.1000.7, version d'origine, Enterprise Developer, sans mise à jour cumulative.
- **Windows et SQL Server installés en français** : au banc, les réglages régionaux, la langue de la connexion et le nom du service sont en français ; les messages de SQL Server, non.
- **Plan de maintenance créé par SSMS** : au banc, chaque tâche est fabriquée par la bibliothèque de la 2016.
- **Courriel** : comptes et profils sont recréés à l'identique, mais aucun serveur de courriel n'a reçu de message.
- **Flux de données SSIS** : ont tourné une tâche « requête SQL », un flux de données vide et les sept tâches des plans de maintenance. Aucun flux qui déplace des lignes.
- **Saisie des mots de passe** : prouvée sur de vrais serveurs, mais avec un clavier simulé.
- **T-SQL de l'annexe** (Log Shipping, travaux de réplication, de CDC ou multiserveur) : analysé, jamais joué.
- **Distributeur de réplication, moniteur Log Shipping, point de contrôle, sauvegarde managée Azure** : cités d'après des essais hors serveur, jamais vus sur un vrai serveur.
- **Lancement depuis une autre machine** (`-Serveur`), certificat de serveur, chiffrement strict : au banc, chaque commande tourne sur le serveur lui-même.
- **Mot de passe qu'aucun mot n'annonce** : il ne peut pas être reconnu, il passe en clair dans l'export sans être cité. Par exemple `EXEC dbo.EnvoyerFtp 'srv', 'bob', 'x'`, ou `cscript envoi.vbs bob x`. De même, sans guillemets, un mot de passe qui contient une espace, ou celui qui suit `ConvertTo-SecureString` dans une étape PowerShell. Le dossier doit donc rester fermé. Pour chercher ces étapes sur l'ancien serveur : les requêtes d'`AUDIT-SECURITE-MSDB.md`, partie 2.

## Comment lire

- **N°** et **Élément** : la ligne d'`INVENTAIRE-MSDB.md`, où sont écrits l'importance, le risque et ce qui change en 2025.
- **Exporté par** : la fonction, et entre parenthèses le numéro de son fichier dans `fonctions\`.
- **Importé** : oui, avec accord (une option à donner), à la main (nommé dans `A-REFAIRE-A-LA-MAIN.md`), ou non. Pour ces deux derniers, la raison est écrite.
- **Comparé** : ce que `Comparer-Msdb.ps1` vérifie.
- **Banc** : « identique » veut dire que le relevé indépendant du banc est le même sur les deux serveurs ; « N non repris ou changé(s), tous nommés », que chacun des N écarts est dit par les scripts, avec sa raison. « vu en 1.4 » : ce contrôle a été joué pour la dernière fois sur cette version ; il n'a pas été rejoué sur celle qui est livrée.
- **Hors serveur** : l'essai de `essais-hors-serveur\` (préfixe `Essayer-`), avec une fausse msdb.

## 1. Les 79 éléments de l'inventaire

| N° | Élément | Exporté par | Importé | Comparé | Essai au banc | Hors serveur |
|---|---|---|---|---|---|---|
| 1 | Travaux | Read-FamilleTravaux, Read-Travail (15) | oui, désactivé | chaque réglage | travail : 2016, 11 non repris ou changé(s), tous nommés ; 2014, 7 non repris ou changé(s), tous nommés // travaux et alertes créés désactivés : bon // états d'origine rendus : bon // tout est identique : bon, vu en 1.0 | Execution, Volume (500 travaux) |
| 2 | Étapes | Add-EtapeTravail (15) | oui, avec le travail | commande par longueur et empreinte | étape : 2016, 33 non repris ou changé(s), tous nommés ; 2014, 29 non repris ou changé(s), tous nommés // D1 : autour d'un vrai mot de passe : bon // D1 : après la saisie : bon | Lots, Masquage, Volume (2 000 étapes), Final3 (à relire) |
| 3 | Horaires, partagés, non partagés ou sans travail | Read-FamilleHoraires (14) | oui | chaque heure et fréquence | horaire : 1 non repris ou changé(s), tous nommés (2016 et 2014) // horaire du travail : 2016, 4 non repris ou changé(s), tous nommés ; 2014, 1 non repris ou changé(s), tous nommés | Execution, Relecture2 (S3) |
| 4 | Rattachement au serveur | Add-EnTeteTravail (15) | oui, avec le travail | serveur local du travail | travail : 2016, 11 non repris ou changé(s), tous nommés ; 2014, 7 non repris ou changé(s), tous nommés | Lots |
| 5 | Catégories de travaux, d'alertes, d'opérateurs | Read-Categories (12) | oui | nom, classe, genre | catégorie : identique (2016 et 2014) | Execution, Final4 et Final5 (N17) |
| 6 | Propriétaires des travaux et des horaires | Add-Proprietaire (06), Read-Travail (15) | oui si le login existe | propriétaire du travail et de l'horaire | travail : 2016, 11 non repris ou changé(s), tous nommés ; 2014, 7 non repris ou changé(s), tous nommés // horaire : 1 non repris ou changé(s), tous nommés (2016 et 2014) // travail au propriétaire disparu : bon | Correspondances, Final |
| 7 | Notifications des travaux | Get-TexteNotification (15) | oui, avec le travail | opérateur et condition de chaque envoi | travail : 2016, 11 non repris ou changé(s), tous nommés ; 2014, 7 non repris ou changé(s), tous nommés | Lots |
| 8 | Opérateurs | Read-Operateurs (12) | oui | adresses, horaires, état | opérateur : identique (2016 et 2014) | Execution |
| 9 | Alertes sur message, gravité, compteur de performance ou WMI | Read-FamilleAlertes (16) | oui, désactivée | message, gravité, base, travail lancé | alerte : 2016, 1 non repris ou changé(s), tous nommés ; 2014, 2 non repris ou changé(s), tous nommés // message d'une alerte : 1 non repris ou changé(s), tous nommés (2016 et 2014) | Execution, Relecture2 (D6), Final3 (WMI, 50000) |
| 10 | Destinataires des alertes | Read-Alerte (16) | oui, avec l'alerte | une ligne par destinataire | notification : identique (2016 et 2014) | Relecture (D24) |
| 11 | Proxys, leurs sous-systèmes et leurs utilisateurs | Read-Proxys, Read-SousSystemesProxy, Read-AccesProxy (12) | oui | credential, état, sous-systèmes, accès | proxy : 2 non repris ou changé(s), tous nommés (2016 et 2014) // sous-système du proxy : identique (2016 et 2014) // accès au proxy : 1 non repris ou changé(s), tous nommés (2016 et 2014) | Execution, Relecture (S2), Rejeu (AUD-12, AUD-15) |
| 12 | Sous-systèmes installés | contrôlé avant chaque travail : Test-Besoin (51) | non. Livrés par chaque version de SQL Server ; la cible a les siens. | sans objet | exécution : bon | Execution |
| 13 | Réglages de l'Agent | Read-FamilleReglagesAgent (12), depuis le registre | oui ; jetons d'alerte avec accord | chaque réglage | réglage de l'Agent : 2016, 2 non repris ou changé(s), tous nommés ; 2014, 3 non repris ou changé(s), tous nommés | Execution (agent neuf), Final3 (R14, C4), Final4 (T10, T23), Final5 (K1) |
| 14 | Historique des travaux, journaux d'étapes, activité | Read-Historique (21) : compté | non. Microsoft ne donne aucun moyen de le rejouer. Lisible dans la copie de l'ancienne msdb. | sans objet | en ligne, lecture seule : bon | Tout |
| 15 | Travaux multiserveurs | Read-Multiserveur (19) | à la main, cité. Un maître 2025 n'accepte que des cibles 2019 et plus ; recréé local, le travail tournerait sans contrôle. | oui, dit « à refaire » | serveur cible (multiserveur) : 1 non repris ou changé(s), tous nommés (2016 et 2014) // groupe de serveurs cibles : 1 non repris ou changé(s), tous nommés (2016 et 2014) | Relecture2 (D22) |
| 16 | Tables internes de l'Agent | aucun | non. Tables internes que l'Agent remplit lui-même. | sans objet | pas d'essai propre | sans objet |
| 17 | ActiveX (`ActiveScripting`) | Read-Travail (15) ; T-SQL dans 61-travaux.sql | non, travail cité. ActiveX retiré depuis 2016 : à réécrire, jamais converti en silence. | oui, dit « manque » | travail : 2016, 11 non repris ou changé(s), tous nommés ; 2014, 7 non repris ou changé(s), tous nommés | Execution |
| 18 | SSIS | Add-EtapeTravail (15) | oui | commande et paramètres | étape : 2016, 33 non repris ou changé(s), tous nommés ; 2014, 29 non repris ou changé(s), tous nommés | Lots |
| 19 | Analysis Services (requête, commande) | Add-EtapeTravail (15) | oui si le serveur est remplacé ou présent | commande et serveur | étape : 2016, 33 non repris ou changé(s), tous nommés ; 2014, 29 non repris ou changé(s), tous nommés | Relecture (D19) |
| 20 | Réplication (instantané, lecture du journal, distribution, fusion, file) | Get-NatureTravail (15) ; T-SQL dans l'annexe | à la main, cité. La réplication recrée ses travaux elle-même. | oui, dit « à refaire » | travail : 2016, 11 non repris ou changé(s), tous nommés ; 2014, 7 non repris ou changé(s), tous nommés | Relecture (D16) |
| 21 | PowerShell | Add-EtapeTravail (15) | oui | commande | étape : 2016, 33 non repris ou changé(s), tous nommés ; 2014, 29 non repris ou changé(s), tous nommés | Masquage (PowerShell) |
| 22 | Commande Windows (`CmdExec`) | Add-EtapeTravail (15) | oui | commande | étape : 2016, 33 non repris ou changé(s), tous nommés ; 2014, 29 non repris ou changé(s), tous nommés | Masquage (lignes de commande) |
| 23 | Comptes SMTP | Read-ComptesCourriel (13) | oui, sans mot de passe | chaque réglage ; mot de passe rappelé | compte de courriel : 1 non repris ou changé(s), tous nommés (2016 et 2014) // mot de passe de messagerie enregistré : bon // mot de passe du compte de courriel : bon | Secrets |
| 24 | Profils et ordre de leurs comptes | Read-ProfilsCourriel, Read-ComptesDesProfils (13) | oui | profil, comptes et leur ordre | profil de courriel : identique (2016 et 2014) // compte du profil : identique (2016 et 2014) | Execution |
| 25 | Accès aux profils | Read-AccesAuxProfils (13) | oui ; public avec accord | bénéficiaire et profil par défaut | accès au profil : 1 non repris ou changé(s), tous nommés (2016 et 2014) | Final (rôle), Rejeu (R6) |
| 26 | Réglages | Read-ReglagesCourriel (13) | oui | chaque valeur | réglage du courriel : identique (2016 et 2014) | Execution |
| 27 | Courriels envoyés, pièces jointes, journal, files internes | Read-Historique (21) : compté | non. Rejouer renverrait les courriels. Lisible dans la copie de l'ancienne msdb. | sans objet | en ligne, lecture seule : bon | Tout |
| 28 | Dossiers de paquets | Read-DossiersSsis (17) | oui | chemin et identifiant | dossier SSIS : identique (2016 et 2014) | Execution |
| 29 | Paquets, à l'octet près, avec rôles de lecture et d'écriture | Read-PaquetsSsis (17) | oui ; à la main, cité s'il porte un mot de passe | à l'octet près | paquet SSIS : 10 non repris ou changé(s), tous nommés (2016 et 2014) | SecretPaquet, SecretPaquet2 (36 formes, 19 vrais paquets), Volume |
| 30 | Plans de maintenance | Read-SousPlans (17) | oui | plan, travail et horaire | sous-plan de maintenance : identique (2016 et 2014) // étape SSIS avec Integration Services : 11 sur 11 bons, vu en 0.5 | Relecture2 (D7, D22) |
| 31 | Journaux des plans et des paquets | Read-Historique (21) : compté | non. Journaux de l'ancien serveur, sans objet sur le nouveau. | sans objet | pas d'essai propre | Final2 |
| 32 | Anciens plans, format SQL Server 2000 | Read-AnciensPlans (17) | à la main, cité. Format SQL Server 2000 : aucune procédure ne le recrée proprement. | oui, dit « à refaire » | ancien plan de maintenance : 1 non repris ou changé(s), tous nommés (2016 et 2014) | Tout |
| 33 | Stratégies (PBM) | Read-FamilleStrategies (18) | oui, désactivée | condition, cible, mode, horaire, état | stratégie : identique (2016 et 2014) // condition : identique (2016 et 2014) // cible de stratégie : identique (2016 et 2014) // catégorie de stratégies : identique (2016 et 2014) // abonnement à une catégorie de stratégies : identique (2016 et 2014) // réglage des stratégies : identique (2016 et 2014) | Execution |
| 34 | Facettes et événements | aucun | non. Livrées par Microsoft avec chaque version. | sans objet | pas d'essai propre | sans objet |
| 35 | Historique des stratégies et état de santé | Read-Historique (21) : compté | non. Se reconstruit à la première évaluation. | sans objet | pas d'essai propre | Tout |
| 36 | Serveurs enregistrés (CMS) | Read-FamilleServeursCentraux (19) | oui | arborescence et description | groupe de serveurs centraux : identique (2016 et 2014) // serveur central : 1 non repris ou changé(s), tous nommés (2016 et 2014) | Execution |
| 37 | Collecteur de données | Read-ReglagesCollecteur, Read-TypesCollecteur, Read-EnsemblesCollecte (20) | oui, arrêté ; type maison à la main, cité | réglages, éléments, horaires | réglage du collecteur : identique (2016 et 2014) // ensemble de collecte : identique (2016 et 2014) | Execution, Final2 (type maison) |
| 38 | Journaux du collecteur | aucun | non. Journaux et paquets livrés par Microsoft. | sans objet | pas d'essai propre | sans objet |
| 39 | Utilitaire SQL Server (UCP) | Get-NatureTravail (15), Read-RolesServeur (21) : cités | non. Lié à l'identité de l'ancienne instance : se réinscrire auprès du point de contrôle. | sans objet | pas d'essai propre | Final2 |
| 40 | Applications de la couche données (DAC) | Read-ApplicationsDonnees (21) | à la main, cité. La base doit être réenregistrée depuis son paquet. | oui, dit « à refaire » | application de la couche données : 1 non repris ou changé(s), tous nommés (2016 et 2014) | Tout |
| 41 | Historique des sauvegardes et restaurations | Read-Historique (21) : compté | non. Aucun rejeu possible par script. Lisible dans la copie de l'ancienne msdb. | sans objet | en ligne, lecture seule : bon | Tout |
| 42 | Pages suspectes | Read-PagesSuspectes (21) | non, cité en premier. Une page abîmée se répare avant la migration ; la recopier n'aurait pas de sens. | oui, dit « à refaire » | page suspecte : 1 non repris ou changé(s), tous nommés (2016 et 2014) | Tout |
| 43 | Sauvegarde managée vers Azure | Read-RolesServeur (21) : cité si des bases y sont inscrites | à la main, cité. Lié à un compte Azure : à reconfigurer. Aucun compte Azure au banc. | sans objet | pas d'essai propre | Final2 |
| 44 | Log Shipping | Read-LogShippingPrincipal, Read-LogShippingSecondaire, Read-LogShippingMoniteur (19) | à la main, cité, T-SQL dans l'annexe. Se remonte des deux côtés à la fois, avec ses partages. | oui, dit « à refaire » | Log Shipping, principale : 2016, 1 non repris ou changé(s), tous nommés | Relecture2 (D22), Final2 (moniteur) |
| 45 | Capture de données (CDC) | Read-ReglagesCdc (21) | à la main, cité. Se recrée dans la base restaurée avec KEEP_CDC : `sys.sp_cdc_add_job`. | non : cité par l'export | pas d'essai propre | Relecture2 (D22) |
| 46 | Miroir et groupes de disponibilité | Get-NatureTravail (15) : le travail du moniteur est cité | non. Historique et seuils propres à l'ancienne instance. | sans objet | pas d'essai propre | sans objet |
| 47 | Réplication | Read-RolesServeur (21) : un distributeur est cité | non. Correspondances livrées par Microsoft ; un distributeur se recrée par les scripts de réplication. | sans objet | pas d'essai propre | Final2 |
| 48 | Bibliothèques R et Python | aucun | non. Tenu par le moteur. | sans objet | pas d'essai propre | sans objet |
| 49 | Routes Service Broker | Read-Routes (19) | oui, citée avec son adresse | service, adresse, miroir | route : identique (2016 et 2014) | Execution |
| 50 | Files, services, contrats, types de message, liaisons, priorités ajoutés | Read-ServiceBrokerAjoute (22) | à la main, cité. Objets d'une application : à recréer avec elle. | oui, dit « à refaire » | service Broker : 2 non repris ou changé(s), tous nommés (2016 et 2014) | Tout |
| 51 | Notifications d'événement | Read-ServiceBrokerAjoute (22) | à la main, cité. Dépendent d'un service Broker de l'application. | oui, dit « à refaire » | service Broker : 2 non repris ou changé(s), tous nommés (2016 et 2014) | Tout |
| 52 | Utilisateurs de msdb | Read-Utilisateurs (10) | oui si le login existe ; coupé s'il l'était | login, schéma, genre, accès | utilisateur de msdb : 2 non repris ou changé(s), tous nommés (2016 et 2014) // D05 : compte coupé : bon | Execution, Final6 (D05) |
| 53 | Rôles ajoutés et leurs membres | Read-Utilisateurs (10), Read-MembresRoles (11) | oui | rôle, propriétaire, membres | utilisateur de msdb : 2 non repris ou changé(s), tous nommés (2016 et 2014) // membre de rôle : 4 non repris ou changé(s), tous nommés (2016 et 2014) | Final (propriétaire) |
| 54 | Membres des rôles de msdb | Read-MembresRoles (11) | oui ; rôles forts avec accord | chaque appartenance | membre de rôle : 4 non repris ou changé(s), tous nommés (2016 et 2014) | Relecture (D4) |
| 55 | Droits accordés ou refusés | Read-DroitsDonnes (11) | oui ; public, guest et droits forts avec accord | chaque droit donné ou refusé | droit : 13 non repris ou changé(s), tous nommés (2016 et 2014) // D28 : droit d'origine retiré à public : bon // D50 : interdiction posée à public : bon | Relecture (D4), Final (colonnes), Final4 (S7, T11), Rejeu (R4, AUD-2) |
| 56 | Rôle d'application | Read-Utilisateurs (10) | à la main, cité. Son mot de passe ne peut pas être lu. | oui, dit « à refaire » | utilisateur de msdb : 2 non repris ou changé(s), tous nommés (2016 et 2014) | Tout |
| 57 | Certificats et clés ajoutés | Read-CertificatsAssemblies (22), Read-ObjetsSecurite (21) | à la main, cité. Une clé privée ne sort pas en T-SQL. | oui, dit « à refaire » | certificat : 1 non repris ou changé(s), tous nommés (2016 et 2014) | Relecture2 (D22) |
| 58 | Tables ajoutées, contraintes, index, données | Read-TablesAjoutees (23) | avec accord | colonnes, contraintes, index, données | objet utilisateur : 36 non repris ou changé(s), tous nommés (2016 et 2014) // données de table utilisateur : 8 non repris ou changé(s), tous nommés (2016 et 2014) | Relecture (D23), Final2 (réglages), Final3 (AUD-13), Final4 (S3, S9) |
| 59 | Vues, procédures, fonctions ajoutées | Read-ModulesAjoutes (22) | avec accord | texte par longueur et empreinte | objet utilisateur : 36 non repris ou changé(s), tous nommés (2016 et 2014) | Relecture (N7), Final3 (R13), Final4 (S1), Rejeu (AUD-4) |
| 60 | Déclencheurs ajoutés | Read-ModulesAjoutes (22) | avec accord ; déclencheur DDL recréé coupé ; sur une table de Microsoft, jamais | texte ; état dit à part | objet utilisateur : 36 non repris ou changé(s), tous nommés (2016 et 2014) // déclencheur DDL de msdb : 1 non repris ou changé(s), tous nommés (2016 et 2014) | Relecture (D23), Final4 (S2), Final5 (S16) |
| 61 | Index ajoutés sur les tables de Microsoft | Read-IndexAjoutes (22) | à la main, cité. Toucher à une table de Microsoft se décide, version par version. | oui, dit « à refaire » | index du banc : 7 non repris ou changé(s), tous nommés (2016 et 2014) | Tout |
| 62 | Schémas, types, séquences, synonymes | Read-SchemasAjoutes, Read-TypesAjoutes, Read-SequencesAjoutees, Read-SynonymesAjoutes (22) | avec accord | définition | objet utilisateur : 36 non repris ou changé(s), tous nommés (2016 et 2014) | Relecture (D10, D23) |
| 63 | Assemblies .NET | Read-CertificatsAssemblies (22) | à la main, cité. Sécurité CLR stricte depuis 2017 : signature exigée. Aucune assembly au banc. | oui, dit « à refaire » | pas d'essai propre | Tout |
| 64 | Propriétés étendues | Read-ProprietesEtendues (22) | avec accord pour celles de msdb | nom et valeur | propriété étendue : 2 non repris ou changé(s), tous nommés (2016 et 2014) | Execution, Final2 |
| 65 | Réglages de la base msdb | Read-ReglagesBase (21) : mode de récupération et options | non, signalé. La msdb neuve garde les siens. | oui | pas d'essai propre | Tout |
| 66 | Credentials des proxys | Read-Credentials (10) | oui, sans mot de passe | identité ; mot de passe rappelé | credential : identique (2016 et 2014) // proxy toujours actif : bon // secret du credential du proxy : bon | Secrets |
| 67 | Logins et comptes Windows | cité dans CORRESPONDANCES.csv | non. Se migrent avant, avec leur SID, par l'outil habituel. | présence : Test-BesoinLogin (51) | travail au propriétaire disparu : bon | Correspondances, Final |
| 68 | Messages d'erreur personnels | Read-MessagesUtilisateur (16) ; T-SQL dans l'annexe | à la main, cité. Ils sont dans master, pas dans msdb. | présence : Test-Besoin (51) | message d'une alerte : 1 non repris ou changé(s), tous nommés (2016 et 2014) | Relecture2 (D6) |
| 69 | Bases et leurs utilisateurs | cité par le travail | non. Se migrent avant. | présence : Test-Besoin, Test-BesoinUtilisateurBase (51) | exécution : bon | Execution |
| 70 | Serveurs liés cités par les commandes | Get-ServeurCite (15) | non. À recréer ; le chiffrement est obligatoire par défaut en 2025. | présence : Show-CheminsAbsents (53) | serveur lié : bon | Correspondances |
| 71 | Chemins, lecteurs, partages, scripts sur disque | Get-CheminCite (15) | non, remplaçables. Des fichiers, pas des données de msdb : à copier. | présence : Get-EtatChemin (53) | lecteur dans une commande T-SQL : bon // partage : bon | Relecture (D3), Correspondances |
| 72 | Nom du serveur (`@@SERVERNAME`) | Get-ServeurCite (15), Add-ReservePaquet (17) | remplaçable. Un nom de machine ne se migre pas ; il est cherché partout où il est écrit. | @@SERVERNAME contrôlé : Invoke-Import (52) | D3 : nom de serveur remplacé : bon | Relecture (D3) |
| 73 | Compte de service de l'Agent | Add-AlertesEtape (15) : étapes sans proxy citées | non. Se choisit sur le nouveau serveur. | état du service : Show-ServiceAgent (53) | D12 : redémarrer l'Agent : bon | Execution |
| 74 | Options `Database Mail XPs`, `Agent XPs`, `xp_cmdshell`, `Ole Automation Procedures`, `Ad Hoc Distributed Queries` | Add-AlertesEtape (15) : options dont un travail se sert | non. Réglages du serveur, hors de msdb : dits, avec l'ordre à lancer. | Show-CourrielCoupe, Show-OptionsCoupees, Show-ServiceAgent (53), Test-AgentArrete (52) | pas d'essai propre | Execution, Final3 (R26, C4) |
| 75 | Integration Services | Add-PointIntegrationServices (07) | non. Un composant à installer, pas une donnée. | Show-IntegrationServices (53) | Integration Services absent : bon | Relecture2 (N9) |
| 76 | Repères de plan (plan guides) | Read-ReperesPlan (22) | à la main, cité. Vise une requête précise de l'ancienne version : à refaire si elle est encore lente. Aucun au banc. | oui, dit « à refaire » | pas d'essai propre | Final3 (R24) |
| 77 | Démarrage du service de l'Agent (`auto_start`) | Read-DemarrageAgent (12) | non, cité. Réglage de Windows, pas de msdb. | valeur des deux côtés ; Show-ServiceAgent (53) | réglage de l'Agent : 2016, 2 non repris ou changé(s), tous nommés ; 2014, 3 non repris ou changé(s), tous nommés | Final3 (banc C3) |
| 78 | Procédures à vous, dans `master` ou une autre base, qu'une étape appelle | Get-ProceduresCitees, Add-PointsMaster (15) | non, citée. Une base se recopie, master non : à installer avant de réactiver. | présence : Show-ProceduresAbsentes (53) | D29 : procédure maison de master : bon | Final6 (D29) |
| 79 | Unités de sauvegarde qu'une étape emploie | Add-CitationsMaster, Add-PointsMaster (15) | non, citée. Rangée dans master : à recréer avec sp_addumpdevice. | présence : Show-UnitesAbsentes (53) | D31 : unité de sauvegarde : bon | Final6 (D31) |

Total : 32 repris ; 5 repris avec un accord ; 15 à la main, nommé ; 27 non repris, raison écrite.

## 2. Toutes les tables de msdb, relevées par le banc

Relevé direct sur de vrais serveurs, sans passer par les scripts jugés : 2016 SP3 (154 tables), 2014 SP3 (152 tables), et 2025 (145 tables).

« Lue » : le script lit la table et reprend ou cite ce qu'elle contient. « Comptée » : seul son nombre de lignes est lu, dans le catalogue. « Non lue » : la raison est à la ligne citée.

| Table | Lignes en 2016 SP3 | Lignes en 2014 SP3 | Lignes en 2025 neuve | Ligne de l'inventaire | Par les scripts |
|---|---|---|---|---|---|
| `autoadmin_managed_databases` | 0 | 0 | 0 | 43, Sauvegarde managée vers Azure | comptée |
| `autoadmin_master_switch` | 0 | 0 | 0 | 43, Sauvegarde managée vers Azure | non lue |
| `autoadmin_system_flags` | 0 | 0 | 0 | 43, Sauvegarde managée vers Azure | non lue |
| `autoadmin_task_agent_metadata` | 1 | 0 | 1 | 43, Sauvegarde managée vers Azure | non lue |
| `autoadmin_task_agents` | 1 | 1 | 1 | 43, Sauvegarde managée vers Azure | non lue |
| `backupfile` | 2 | 0 | 0 | 41, Historique des sauvegardes et restaurations | non lue |
| `backupfilegroup` | 1 | 0 | 0 | 41, Historique des sauvegardes et restaurations | non lue |
| `backupmediafamily` | 1 | 0 | 0 | 41, Historique des sauvegardes et restaurations | non lue |
| `backupmediaset` | 1 | 0 | 0 | 41, Historique des sauvegardes et restaurations | non lue |
| `backupset` | 1 | 0 | 0 | 41, Historique des sauvegardes et restaurations | comptée |
| `dbo.banc_Journal_travaux` | 40 | 40 | absente | 58, Tables ajoutées, contraintes, index, données | ajoutée par le jeu d'essai |
| `dbo.banc_par_defaut` | 0 | 0 | absente | 58, Tables ajoutées, contraintes, index, données | ajoutée par le jeu d'essai |
| `dbo.banc_reglages` | 2 | 2 | absente | 58, Tables ajoutées, contraintes, index, données | ajoutée par le jeu d'essai |
| `dbo.banc_serveurs_ftp` | 1 | 1 | absente | 58, Tables ajoutées, contraintes, index, données | ajoutée par le jeu d'essai |
| `dbo.banc_Suivi d'été` | 2 | 2 | absente | 58, Tables ajoutées, contraintes, index, données | ajoutée par le jeu d'essai |
| `dbo.banc_Table au type piégé` | 1 | 1 | absente | 58, Tables ajoutées, contraintes, index, données | ajoutée par le jeu d'essai |
| `cdc_jobs` | 2 | absente | absente | 45, Capture de données (CDC) | lue |
| `dm_hadr_automatic_seeding_history` | 0 | absente | 0 | 46, Miroir et groupes de disponibilité | non lue |
| `external_libraries_installed` | absente | absente | 0 | 48, Bibliothèques R et Python | non lue |
| `log_shipping_monitor_alert` | 1 | 0 | 0 | 44, Log Shipping | non lue |
| `log_shipping_monitor_error_detail` | 0 | 0 | 0 | 44, Log Shipping | non lue |
| `log_shipping_monitor_history_detail` | 0 | 0 | 0 | 44, Log Shipping | non lue |
| `log_shipping_monitor_primary` | 1 | 0 | 0 | 44, Log Shipping | lue |
| `log_shipping_monitor_secondary` | 0 | 0 | 0 | 44, Log Shipping | lue |
| `log_shipping_primaries` | 0 | 0 | 0 | 44, Log Shipping | non lue |
| `log_shipping_primary_databases` | 1 | 0 | 0 | 44, Log Shipping | lue |
| `log_shipping_primary_secondaries` | 1 | 0 | 0 | 44, Log Shipping | lue |
| `log_shipping_secondaries` | 0 | 0 | 0 | 44, Log Shipping | non lue |
| `log_shipping_secondary` | 0 | 0 | 0 | 44, Log Shipping | lue |
| `log_shipping_secondary_databases` | 0 | 0 | 0 | 44, Log Shipping | lue |
| `logmarkhistory` | 0 | 0 | 0 | 41, Historique des sauvegardes et restaurations | non lue |
| `msdb_version` | 1 | 1 | 1 | 16, Tables internes de l'Agent | non lue |
| `MSdbms` | 8 | 8 | 8 | 47, Réplication | non lue |
| `MSdbms_datatype` | 180 | 180 | 180 | 47, Réplication | non lue |
| `MSdbms_datatype_mapping` | 493 | 493 | 493 | 47, Réplication | non lue |
| `MSdbms_map` | 374 | 374 | 374 | 47, Réplication | non lue |
| `restorefile` | 0 | 0 | 0 | 41, Historique des sauvegardes et restaurations | non lue |
| `restorefilegroup` | 0 | 0 | 0 | 41, Historique des sauvegardes et restaurations | non lue |
| `restorehistory` | 0 | 0 | 0 | 41, Historique des sauvegardes et restaurations | comptée |
| `smart_backup_files` | 0 | 0 | 0 | 43, Sauvegarde managée vers Azure | non lue |
| `sqlagent_info` | 0 | 0 | 0 | 16, Tables internes de l'Agent | non lue |
| `dbo.SSIS Configurations` | 2 | 2 | absente | 58, Tables ajoutées, contraintes, index, données | ajoutée par le jeu d'essai |
| `suspect_pages` | 1 | 1 | 0 | 42, Pages suspectes | lue |
| `sysalerts` | 12 | 9 | 0 | 9, Alertes sur message, gravité, compteur de performance ou WMI | lue |
| `syscachedcredentials` | 0 | 0 | 0 | 16, Tables internes de l'Agent | non lue |
| `syscategories` | 28 | 28 | 21 | 5, Catégories de travaux, d'alertes, d'opérateurs | lue |
| `syscollector_blobs_internal` | 1 | 1 | 0 | 38, Journaux du collecteur | non lue |
| `syscollector_collection_items_internal` | 7 | 7 | 6 | 37, Collecteur de données | lue |
| `syscollector_collection_sets_internal` | 5 | 5 | 4 | 37, Collecteur de données | lue |
| `syscollector_collector_types_internal` | 4 | 4 | 4 | 37, Collecteur de données | lue |
| `syscollector_config_store_internal` | 5 | 5 | 5 | 37, Collecteur de données | lue |
| `syscollector_execution_log_internal` | 0 | 0 | 0 | 38, Journaux du collecteur | non lue |
| `syscollector_execution_stats_internal` | 0 | 0 | 0 | 38, Journaux du collecteur | non lue |
| `syscollector_tsql_query_collector` | 0 | 0 | 0 | 37, Collecteur de données | non lue |
| `sysdac_history_internal` | 0 | 0 | 0 | 40, Applications de la couche données (DAC) | non lue |
| `sysdac_instances_internal` | 1 | 1 | 0 | 40, Applications de la couche données (DAC) | lue |
| `sysdbmaintplan_databases` | 0 | 0 | 0 | 32, Anciens plans, format SQL Server 2000 | non lue |
| `sysdbmaintplan_history` | 0 | 0 | 0 | 32, Anciens plans, format SQL Server 2000 | non lue |
| `sysdbmaintplan_jobs` | 0 | 0 | 0 | 32, Anciens plans, format SQL Server 2000 | non lue |
| `sysdbmaintplans` | 2 | 2 | 1 | 32, Anciens plans, format SQL Server 2000 | lue |
| `sysdownloadlist` | 1 | 1 | 0 | 15, Travaux multiserveurs | non lue |
| `sysjobactivity` | 56 | 0 | 3 | 14, Historique des travaux, journaux d'étapes, activité | non lue |
| `sysjobhistory` | 38 | 0 | 4 | 14, Historique des travaux, journaux d'étapes, activité | comptée |
| `sysjobs` | 58 | 54 | 1 | 1, Travaux | lue |
| `sysjobschedules` | 19 | 16 | 1 | 3, Horaires, partagés, non partagés ou sans travail | lue |
| `sysjobservers` | 57 | 53 | 1 | 4, Rattachement au serveur | lue |
| `sysjobsteps` | 86 | 81 | 3 | 2, Étapes | lue |
| `sysjobstepslogs` | 2 | 0 | 0 | 14, Historique des travaux, journaux d'étapes, activité | comptée |
| `sysmail_account` | 4 | 4 | 0 | 23, Comptes SMTP | lue |
| `sysmail_attachments` | 0 | 0 | 0 | 27, Courriels envoyés, pièces jointes, journal, files internes | non lue |
| `sysmail_attachments_transfer` | 0 | 0 | 0 | 27, Courriels envoyés, pièces jointes, journal, files internes | non lue |
| `sysmail_configuration` | 7 | 7 | 7 | 26, Réglages | lue |
| `sysmail_log` | 5 | 0 | 0 | 27, Courriels envoyés, pièces jointes, journal, files internes | non lue |
| `sysmail_mailitems` | 1 | 0 | 0 | 27, Courriels envoyés, pièces jointes, journal, files internes | comptée |
| `sysmail_principalprofile` | 4 | 4 | 0 | 25, Accès aux profils | lue |
| `sysmail_profile` | 6 | 6 | 0 | 24, Profils et ordre de leurs comptes | lue |
| `sysmail_profileaccount` | 6 | 6 | 0 | 24, Profils et ordre de leurs comptes | lue |
| `sysmail_query_transfer` | 0 | 0 | 0 | 27, Courriels envoyés, pièces jointes, journal, files internes | non lue |
| `sysmail_send_retries` | 1 | 0 | 0 | 27, Courriels envoyés, pièces jointes, journal, files internes | non lue |
| `sysmail_server` | 4 | 4 | 0 | 23, Comptes SMTP | lue |
| `sysmail_servertype` | 1 | 1 | 1 | 23, Comptes SMTP | non lue |
| `sysmaintplan_log` | 1 | 1 | 0 | 31, Journaux des plans et des paquets | comptée |
| `sysmaintplan_logdetail` | 0 | 0 | 0 | 31, Journaux des plans et des paquets | non lue |
| `sysmaintplan_subplans` | 1 | 1 | 0 | 30, Plans de maintenance | lue |
| `sysmanagement_shared_registered_servers_internal` | 2 | 2 | 0 | 36, Serveurs enregistrés (CMS) | lue |
| `sysmanagement_shared_server_groups_internal` | 7 | 7 | 5 | 36, Serveurs enregistrés (CMS) | lue |
| `sysnotifications` | 4 | 4 | 0 | 10, Destinataires des alertes | lue |
| `sysoperators` | 6 | 6 | 0 | 8, Opérateurs | lue |
| `sysoriginatingservers` | 1 | 1 | 0 | 15, Travaux multiserveurs | non lue |
| `syspolicy_conditions_internal` | 18 | 18 | 17 | 33, Stratégies (PBM) | lue |
| `syspolicy_configuration_internal` | 4 | 4 | 4 | 33, Stratégies (PBM) | lue |
| `syspolicy_execution_internal` | 0 | 0 | 0 | 35, Historique des stratégies et état de santé | non lue |
| `syspolicy_facet_events` | 100 | 95 | 100 | 34, Facettes et événements | non lue |
| `syspolicy_management_facets` | 96 | 93 | 96 | 34, Facettes et événements | lue |
| `syspolicy_object_sets_internal` | 18 | 18 | 16 | 33, Stratégies (PBM) | lue |
| `syspolicy_policies_internal` | 18 | 18 | 16 | 33, Stratégies (PBM) | lue |
| `syspolicy_policy_categories_internal` | 11 | 11 | 10 | 33, Stratégies (PBM) | lue |
| `syspolicy_policy_category_subscriptions_internal` | 1 | 1 | 0 | 33, Stratégies (PBM) | lue |
| `syspolicy_policy_execution_history_details_internal` | 0 | 0 | 0 | 35, Historique des stratégies et état de santé | non lue |
| `syspolicy_policy_execution_history_internal` | 0 | 0 | 0 | 35, Historique des stratégies et état de santé | comptée |
| `syspolicy_system_health_state_internal` | 0 | 0 | 0 | 35, Historique des stratégies et état de santé | non lue |
| `syspolicy_target_set_levels_internal` | 24 | 24 | 22 | 33, Stratégies (PBM) | lue |
| `syspolicy_target_sets_internal` | 18 | 18 | 16 | 33, Stratégies (PBM) | lue |
| `sysproxies` | 4 | 4 | 0 | 11, Proxys, leurs sous-systèmes et leurs utilisateurs | lue |
| `sysproxylogin` | 4 | 4 | 0 | 11, Proxys, leurs sous-systèmes et leurs utilisateurs | lue |
| `sysproxysubsystem` | 2 | 2 | 0 | 11, Proxys, leurs sous-systèmes et leurs utilisateurs | lue |
| `sysschedules` | 27 | 24 | 8 | 3, Horaires, partagés, non partagés ou sans travail | lue |
| `syssessions` | 1 | 0 | 3 | 14, Historique des travaux, journaux d'étapes, activité | non lue |
| `sysssislog` | 0 | 0 | 0 | 31, Journaux des plans et des paquets | comptée |
| `sysssispackagefolders` | 7 | 7 | 4 | 28, Dossiers de paquets | lue |
| `sysssispackages` | 23 | 23 | 8 | 29, Paquets, à l'octet près, avec rôles de lecture et d'écriture | lue |
| `syssubsystems` | 11 | 12 | 11 | 12, Sous-systèmes installés | lue |
| `systargetservergroupmembers` | 1 | 1 | 0 | 15, Travaux multiserveurs | lue |
| `systargetservergroups` | 1 | 1 | 0 | 15, Travaux multiserveurs | lue |
| `systargetservers` | 1 | 1 | 0 | 15, Travaux multiserveurs | lue |
| `systaskids` | 0 | 0 | 0 | 16, Tables internes de l'Agent | non lue |
| `sysutility_mi_configuration_internal` | 0 | 0 | 0 | 39, Utilitaire SQL Server (UCP) | non lue |
| `sysutility_mi_cpu_stage_internal` | 0 | 0 | 0 | 39, Utilitaire SQL Server (UCP) | non lue |
| `sysutility_mi_dac_execution_statistics_internal` | 0 | 0 | 0 | 39, Utilitaire SQL Server (UCP) | non lue |
| `sysutility_mi_session_statistics_internal` | 0 | 0 | 0 | 39, Utilitaire SQL Server (UCP) | non lue |
| `sysutility_mi_smo_objects_to_collect_internal` | 5 | 5 | 5 | 39, Utilitaire SQL Server (UCP) | non lue |
| `sysutility_mi_smo_properties_to_collect_internal` | 84 | 84 | 84 | 39, Utilitaire SQL Server (UCP) | non lue |
| `sysutility_mi_smo_stage_internal` | 0 | 0 | 0 | 39, Utilitaire SQL Server (UCP) | non lue |
| `sysutility_mi_volumes_stage_internal` | 0 | 0 | 0 | 39, Utilitaire SQL Server (UCP) | non lue |
| `sysutility_ucp_aggregated_dac_health_internal` | 0 | 0 | 0 | 39, Utilitaire SQL Server (UCP) | non lue |
| `sysutility_ucp_aggregated_mi_health_internal` | 0 | 0 | 0 | 39, Utilitaire SQL Server (UCP) | non lue |
| `sysutility_ucp_computer_cpu_health_internal` | 0 | 0 | 0 | 39, Utilitaire SQL Server (UCP) | non lue |
| `sysutility_ucp_computers_stub` | 0 | 0 | 0 | 39, Utilitaire SQL Server (UCP) | non lue |
| `sysutility_ucp_configuration_internal` | 13 | 13 | 13 | 39, Utilitaire SQL Server (UCP) | non lue |
| `sysutility_ucp_cpu_utilization_stub` | 0 | 0 | 0 | 39, Utilitaire SQL Server (UCP) | non lue |
| `sysutility_ucp_dac_file_space_health_internal` | 0 | 0 | 0 | 39, Utilitaire SQL Server (UCP) | non lue |
| `sysutility_ucp_dac_health_internal` | 0 | 0 | 0 | 39, Utilitaire SQL Server (UCP) | non lue |
| `sysutility_ucp_dacs_stub` | 0 | 0 | 0 | 39, Utilitaire SQL Server (UCP) | non lue |
| `sysutility_ucp_databases_stub` | 0 | 0 | 0 | 39, Utilitaire SQL Server (UCP) | non lue |
| `sysutility_ucp_datafiles_stub` | 0 | 0 | 0 | 39, Utilitaire SQL Server (UCP) | non lue |
| `sysutility_ucp_filegroups_stub` | 0 | 0 | 0 | 39, Utilitaire SQL Server (UCP) | non lue |
| `sysutility_ucp_filegroups_with_policy_violations_internal` | 0 | 0 | 0 | 39, Utilitaire SQL Server (UCP) | non lue |
| `sysutility_ucp_health_policies_internal` | 0 | 0 | 0 | 39, Utilitaire SQL Server (UCP) | non lue |
| `sysutility_ucp_logfiles_stub` | 0 | 0 | 0 | 39, Utilitaire SQL Server (UCP) | non lue |
| `sysutility_ucp_managed_instances_internal` | 0 | 0 | 0 | 39, Utilitaire SQL Server (UCP) | comptée |
| `sysutility_ucp_mi_database_health_internal` | 0 | 0 | 0 | 39, Utilitaire SQL Server (UCP) | non lue |
| `sysutility_ucp_mi_file_space_health_internal` | 0 | 0 | 0 | 39, Utilitaire SQL Server (UCP) | non lue |
| `sysutility_ucp_mi_health_internal` | 0 | 0 | 0 | 39, Utilitaire SQL Server (UCP) | non lue |
| `sysutility_ucp_mi_volume_space_health_internal` | 0 | 0 | 0 | 39, Utilitaire SQL Server (UCP) | non lue |
| `sysutility_ucp_policy_check_conditions_internal` | 12 | 12 | 12 | 39, Utilitaire SQL Server (UCP) | non lue |
| `sysutility_ucp_policy_target_conditions_internal` | 24 | 24 | 24 | 39, Utilitaire SQL Server (UCP) | non lue |
| `sysutility_ucp_policy_violations_internal` | 0 | 0 | 0 | 39, Utilitaire SQL Server (UCP) | non lue |
| `sysutility_ucp_processing_state_internal` | 1 | 1 | 1 | 39, Utilitaire SQL Server (UCP) | non lue |
| `sysutility_ucp_smo_servers_stub` | 0 | 0 | 0 | 39, Utilitaire SQL Server (UCP) | non lue |
| `sysutility_ucp_snapshot_partitions_internal` | 0 | 0 | 0 | 39, Utilitaire SQL Server (UCP) | non lue |
| `sysutility_ucp_space_utilization_stub` | 0 | 0 | 0 | 39, Utilitaire SQL Server (UCP) | non lue |
| `sysutility_ucp_supported_object_types_internal` | 8 | 8 | 8 | 39, Utilitaire SQL Server (UCP) | non lue |
| `sysutility_ucp_volumes_stub` | 0 | 0 | 0 | 39, Utilitaire SQL Server (UCP) | non lue |
| `banc_bob.banc_t_controlee` | 1 | 1 | absente | 58, Tables ajoutées, contraintes, index, données | ajoutée par le jeu d'essai |
| `banc_bob.sysjobs` | 0 | 0 | absente | 58, Tables ajoutées, contraintes, index, données | ajoutée par le jeu d'essai |

**155 tables, aucune sans ligne** : 10 comptées, 86 non lues, 9 ajoutées par le jeu d'essai, 50 lues.

Le filet pour une version que le banc n'a pas vue : `Read-TablesInconnues` (21) cite dans « Avant tout » toute table de Microsoft non vide qui n'est pas dans cette liste.

## 3. Ce que msdb ne contient pas, mais dont elle dépend

Lignes 66 à 75 et 77 à 79 : credentials, logins, messages, bases, serveurs liés, chemins, nom du serveur, compte de service, options, Integration Services. L'import contrôle chacun depuis la cible avant de créer un élément, ou le dit par une ligne `À PRÉVOIR`.
