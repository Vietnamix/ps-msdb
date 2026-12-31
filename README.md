# ps-msdb

Migrer **msdb** d'un SQL Server 2014, 2016 ou 2022 vers une instance **SQL Server 2025** neuve, avec un seul script PowerShell.

Travaux de l'Agent, planifications, alertes, opérateurs, proxys, credentials, Database Mail, paquets SSIS, plans de maintenance, stratégies, rôles et droits : tout est exporté en scripts T-SQL lisibles, simulé, importé **désactivé**, comparé, puis réactivé le jour de la bascule. Ce qui ne peut pas être repris est nommé dans une liste à refaire à la main.

L'ancien serveur n'est jamais modifié.

## État des essais

`Msdb-ToutEnUn.ps1` 1.7, sur de vrais SQL Server, 31/12/2026 : 1 029 contrôles bons, 8 en défaut, de 4 causes connues. Aucun travail perdu.

| Essai | 2014 → 2025 | 2016 → 2025 | 2022 → 2025 |
|---|:---:|:---:|:---:|
| Export, import, comparaison, réactivation, retour en arrière | ✅ | ✅ | ✅ |
| Coupures, disque plein, droits, langues, 500 travaux | ➖ | ✅ | ➖ |
| Commande avec `/P` après `sqlcmd` ou `bcp` gardée intacte | ➖ | ❌ | ❌ |

➖ : pas joué sur ce chemin. Le détail, essai par essai, est dans le [guide](GUIDE.md#essais-version-par-version), avec ce qui n'est [pas prouvé](GUIDE.md#ce-qui-nest-pas-prouvé). La source 2014 est une édition Express, sans SQL Server Agent.

## Ce qu'il faut

- Windows PowerShell **5.1**, ouvert en administrateur. PowerShell 7 est refusé.
- Être `sysadmin` sur les deux instances.
- Un dossier réservé aux administrateurs, pour le script et pour l'export.
- Ni module à installer, ni accès à Internet.

## Démarrage rapide

Sur chaque serveur, charger le fichier. Noter le point, puis l'espace, devant le chemin :

```powershell
Unblock-File .\Msdb-ToutEnUn.ps1
Set-ExecutionPolicy -Scope Process -ExecutionPolicy RemoteSigned
. .\Msdb-ToutEnUn.ps1
```

**1. Ancien serveur : exporter.** SQL Server Agent reste démarré. Noter l'empreinte affichée à la fin.

```powershell
Export-Msdb -Dossier D:\Migration
```

**2. Nouveau serveur : importer.** SQL Server Agent reste démarré, les travaux importés sont désactivés. Copier le dossier daté, sauvegarder la msdb de ce serveur, puis :

```powershell
$export    = 'D:\Migration\msdb_SRV1_20261231_080000'
$empreinte = '...'

Import-Msdb  -Dossier $export -Empreinte $empreinte                          # simule, ne change rien
Import-Msdb  -Dossier $export -Empreinte $empreinte -Executer                # importe, tout reste désactivé
Import-Msdb  -Dossier $export -Empreinte $empreinte -SaisirSecrets -Executer # demande les mots de passe
Compare-Msdb -Dossier $export -Empreinte $empreinte                          # dit ce qui manque ou diffère
```

**3. Ancien serveur, le jour de la bascule :** arrêter SQL Server Agent et le désactiver, à la main.

**4. Nouveau serveur, juste après : réactiver** ce qui était actif sur l'ancien.

```powershell
Import-Msdb -Dossier $export -Empreinte $empreinte -Reactiver -Executer
```

**Retour en arrière** : `-Annuler` montre ce qui serait retiré, `-Annuler -Executer` le fait.

## Les trois fonctions

| Fonction | Où | Ce qu'elle fait |
|---|---|---|
| `Export-Msdb` | ancien serveur | écrit l'export, ne change rien |
| `Import-Msdb` | nouveau serveur | simule ; avec `-Executer`, importe, réactive ou annule |
| `Compare-Msdb` | nouveau serveur | liste chaque écart avec l'export |

`$LASTEXITCODE` vaut ensuite **0** (tout est bon), **1** (terminé, des points restent à la main) ou **2** (refusé ou échoué). Aide complète : `Get-Help Import-Msdb -Full`.

> **Avant d'automatiser la 1.7**, lire les [pièges connus](GUIDE.md#démarrage-rapide) : dans certains cas, un échec peut garder le code 0, et une liste `-Seulement` vide réactive tout.

## Sécurité

- **Traiter le dossier d'export comme un mot de passe.** Les mots de passe reconnus sont remplacés par une marque, mais aucune liste de formes n'est complète : certains peuvent rester en clair.
- `msdb.bak`, créé avec `-Sauvegarde`, ne masque rien.
- Les droits forts, les droits publics et le code ajouté dans msdb ne sont repris qu'avec votre accord explicite.
- Ne joindre ni export, ni journal, ni `msdb.bak` à un ticket public.

Lire les [précautions](GUIDE.md#précautions-à-lire-avant-de-commencer) avant de commencer.

## Fichiers

- [`Msdb-ToutEnUn.ps1`](Msdb-ToutEnUn.ps1) : le script complet.
- [`GUIDE.md`](GUIDE.md) : le mode d'emploi, étape par étape, avec la bascule, le retour en arrière et les messages d'erreur.
- [`docs/RESULTATS-BANC.md`](docs/RESULTATS-BANC.md) : chaque essai sur de vrais serveurs, avec son verdict.
- [`docs/AUDIT-SECURITE-MSDB.md`](docs/AUDIT-SECURITE-MSDB.md) : l'audit de sécurité.
- [`docs/AUDIT-FONCTIONNEL.md`](docs/AUDIT-FONCTIONNEL.md) : ce qui est repris de msdb, élément par élément.
