<#
    Msdb-ToutEnUn.ps1 : migrer msdb vers SQL Server 2025, en un seul fichier.
    Même code que la version 1.7 en 42 fichiers, réuni sans changer la logique.

    Charger les fonctions, dans Windows PowerShell 5.1 ouvert en administrateur (noter le point, puis l'espace) :

        . .\Msdb-ToutEnUn.ps1

    CHRONOLOGIE

      Avant la bascule, des jours avant si l'on veut. SQL Server Agent reste DÉMARRÉ sur les deux serveurs.

        1. ANCIEN serveur    Export-Msdb -Dossier D:\Migration
                             Ne change rien. Noter l'empreinte affichée, puis copier le dossier daté sur le nouveau serveur.
        2. NOUVEAU serveur   Sauvegarder msdb (à chaud, sans arrêter l'Agent), puis :
                             Import-Msdb -Dossier ... -Empreinte ...                            simule, ne change rien
                             Import-Msdb -Dossier ... -Empreinte ... -Executer                  importe, tous les travaux DÉSACTIVÉS
                             Import-Msdb -Dossier ... -Empreinte ... -SaisirSecrets -Executer   demande les mots de passe
                             Compare-Msdb -Dossier ... -Empreinte ...                           dit ce qui manque ou diffère

      Le jour de la bascule, pour que les mêmes travaux ne partent pas des deux côtés :

        3. ANCIEN serveur    ARRÊTER SQL Server Agent et le désactiver, à la main. Ne pas toucher aux travaux un par un.
        4. NOUVEAU serveur   Import-Msdb -Dossier ... -Empreinte ... -Reactiver -Executer
                             Rallume ce qui était actif sur l'ancien serveur, et rien d'autre.

      Retour en arrière :    Import-Msdb -Dossier ... -Empreinte ... -Annuler, puis -Annuler -Executer

    Aide complète : Get-Help Export-Msdb -Full, et de même pour les deux autres. Mode d'emploi : GUIDE.md.
    Chaque commande rend son code dans $LASTEXITCODE : 0 tout est bon, 1 des points restent à la main, 2 refus ou échec.

    Organisation : le bloc $script:CodeMsdb porte tout le code, une région par ancien fichier. Les trois fonctions publiques sont à
    la fin. Chaque appel charge ce bloc dans un module neuf, jeté ensuite : rien ne reste d'un appel à l'autre, et vos propres
    variables et fonctions ne sont pas touchées.

    Abréviations employées partout :
      $l  lot T-SQL en cours         $n   nom de l'élément, déjà écrit en T-SQL    $pr  réglages comparés
      $b  besoins de l'élément       $e   élément de l'inventaire                  $s   suivi de l'import

    « (relecture, D12) », « (3e relecture, R4) », « (relecture 1.2, T1) », « (audit de sécurité, AUD-5) » ou « (banc, C5) », à la fin
    d'une phrase, disent quel défaut a fait écrire cette règle : trouvé par un relecteur indépendant, ou par un essai sur de vrais
    SQL Server. Ces rapports ne sont pas nécessaires pour comprendre le code.
#>

$script:CodeMsdb = {
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 1.0

# Le même résultat quelle que soit la langue de Windows. Avec un Windows turc, « i » et « I » ne sont pas la même lettre : un mot
# de passe écrit PASSWORD ne serait plus reconnu. Remis à la fin par Restore-Langue.
$script:LangueAvant = [System.Threading.Thread]::CurrentThread.CurrentCulture
[System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::InvariantCulture

$script:VersionMsdb = '1.7'
# Ce qui remplace un mot de passe dans un texte à lire : écran, journal, rapport, inventaire.
$script:Masque = '********'
# Ce qui le remplace dans un texte rejoué (commande d'étape, procédure). Une marque unique, et lisible dans SSMS : un commentaire
# « /********/ » en tête d'une étape passait sinon pour un mot de passe manquant, pour toujours (2e relecture, N3).
$script:Marque = 'MOT_DE_PASSE_A_SAISIR'
# Identifiant du dossier racine des paquets SSIS.
$script:Racine = '00000000-0000-0000-0000-000000000000'


function Restore-Langue {
    <# Rend à la session PowerShell la langue qu'elle avait avant le chargement. Appelée à la fin de chaque commande. #>
    [System.Threading.Thread]::CurrentThread.CurrentCulture = $script:LangueAvant
}


function Show-DroitsScripts {
    <#
       Dit si un autre qu'un administrateur peut modifier ces scripts, avec la commande qui les protège.
       Pourquoi : ils s'exécutent avec vos droits. Dans un dossier créé à la racine d'un disque, Windows laisse souvent tout compte
                  connecté écrire (audit de sécurité 1.2, S8). Averti seulement : c'est à vous de voir.
    #>
    if (-not $PSScriptRoot) { return }  # code collé dans la console : aucun fichier à contrôler
    $racine = $PSScriptRoot
    try { $autres = @(Get-AutresEcrivains $racine) } catch { return }
    if (-not $autres.Count) { return }
    Write-Ligne (
        ('ATTENTION : {0} peut modifier ces scripts, qui s''exécutent avec vos droits. Les réserver aux administrateurs, une fois : icacls {1} ' +
            '/inheritance:r /grant:r ''*S-1-5-32-544:(OI)(CI)F'' ''*S-1-5-18:(OI)(CI)F'' ; puis recopier la livraison d''origine.') -f
            (@($autres | Select-Object -Unique) -join ', '), (ConvertTo-Argument $racine)
    )
}

#region 01-Outils
<#
    01-Outils.ps1 : Affichage, journal, empreintes.

    Petites fonctions dont tout le reste se sert. Aucune ne parle à SQL Server.

    Chargé par 00-Charger.ps1. Ce fichier ne fait rien seul.
#>

# Outils
$script:Sha = [System.Security.Cryptography.SHA256]::Create()
$script:Utf8Bom = New-Object System.Text.UTF8Encoding($true)
$script:Journal = ''

function Test-VersionPowerShell {
    <#
       Rend '' si ce PowerShell convient, sinon la phrase à afficher.
       Lit      : la version du PowerShell qui exécute le script.
       Pourquoi : Windows Server 2012 R2 est livré avec PowerShell 4.0. Le dire en clair vaut mieux qu'une erreur de
                  syntaxe. Et rien ici n'a été essayé avec PowerShell 7, dont le client SQL Server est un autre.
    #>
    if ([string]$PSVersionTable['PSEdition'] -eq 'Core') {
        return ('Ces scripts ne sont essayés qu''avec Windows PowerShell 5.1. Les lancer avec powershell.exe, pas avec pwsh.exe ' +
            '(PowerShell {0}).' -f $PSVersionTable.PSVersion)
    }
    if ($PSVersionTable.PSVersion -ge [version]'5.1') { return '' }
    return (
        ('Windows PowerShell 5.1 est nécessaire, ce serveur a la version {0}. ' +
            'L''installer (Windows Management Framework 5.1), ou lancer ce script depuis une autre machine avec ' +
            '-Serveur.') -f
            $PSVersionTable.PSVersion
    )
}

function ConvertTo-Affichage {
    <#
       Rend un texte sur une seule ligne, sans caractère de commande, mots de passe masqués : pour l'écran, le
       journal, les rapports. Un caractère invisible, ou qui retourne le sens de lecture, y devient un losange : sans cela, deux
       noms différents pourraient paraître identiques (audit de sécurité, AUD-18). Toute la catégorie « format » d'Unicode est prise,
       et six blancs qui n'en ont pas l'air.
    #>
    param([AllowNull()][AllowEmptyString()][string]$Texte)
    $t = ([string]$Texte) -replace '[\x00-\x1F\x7F-\x9F\u2028\u2029]+', ' '
    return (Hide-Secret ($t -replace '[\p{Cf}\u115F\u1160\u180E\u2800\u3164\uFFA0]', [string][char]0xFFFD))
}

function ConvertTo-NomCite {
    <#
       Rend un nom venu du serveur, prêt à être mis entre « » dans une phrase.
       Pourquoi : un simple utilisateur choisit le nom de ses travaux. Nommé « x » : rien. **Geste :** exécuter... », le sien se lirait
                  comme une consigne de ce script (audit de sécurité, AUD-10). Guillemets français et astérisques doublés y sont donc
                  remplacés par des signes voisins.
    #>
    param([AllowNull()][AllowEmptyString()][string]$Nom)
    $t = ConvertTo-Affichage $Nom
    $t = $t.Replace([string][char]0xAB, [string][char]0x2039).Replace([string][char]0xBB, [string][char]0x203A)
    return (ConvertTo-SansGras $t)
}

function ConvertTo-Argument {
    <#
       Rend un texte entre apostrophes, prêt à être copié dans PowerShell comme argument d'une commande.
       Pourquoi : un simple utilisateur choisit le nom de ses travaux. Copié tel quel, « Copie'; commande; 'x » lancerait cette
                  commande avec les droits de l'administrateur (audit de sécurité 1.2, S2). Les apostrophes, droites et courbes, sont
                  donc doublées par la fonction de Microsoft faite pour cela.
    #>
    param([AllowNull()][AllowEmptyString()][string]$Texte)
    $t = ConvertTo-Affichage $Texte
    return ("'" + [System.Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($t) + "'")
}

function ConvertTo-SansGras {
    <#
       Rend un texte où « **mot** », « __mot__ », « [texte](adresse) » et « ![image](adresse) » ne se lisent plus comme du gras, un lien
       ou une image. Le masque d'un mot de passe, huit astérisques, est gardé.
    #>
    param([AllowEmptyString()][string]$Texte)
    $Texte = $Texte.Replace('](', '] (') -replace '(?<=^|\W)__(?=\S[^\r\n]*__)', '_ _'
    if (-not $Texte.Contains('**')) { return $Texte }
    return [regex]::Replace($Texte, '(?<!\*)\*{2,7}(?!\*)', [System.Text.RegularExpressions.MatchEvaluator] {
            param($m)
            [string]::new([char]0x2217, $m.Length)
        })
}

function Write-Ligne {
    <#
       Écrit une ligne à l'écran, et dans le journal s'il y en a un ($script:Journal). Mots de passe masqués.
       Pourquoi : toujours une seule ligne. Un nom d'élément qui contient une fin de ligne pourrait sinon écrire une
                  fausse ligne de journal, « FIN : ... » par exemple. Ni commande de console, ni signe invisible : un chemin écrit
                  dans une étape pourrait sinon effacer ou retourner la ligne (audit de la 1.4).
       Échoue   : jamais. Si le journal ne s'écrit plus (disque plein, dossier retiré), c'est dit une fois et l'écran
                  continue : la dernière ligne, « FIN : ... », doit toujours paraître.
    #>
    param([AllowEmptyString()][string]$Texte)
    $t = ConvertTo-Affichage $Texte
    Write-Output $t
    if (-not $script:Journal) { return }
    try {
        $ligne = '{0} {1}{2}' -f (Get-Date).ToString('HH:mm:ss'), $t, "`r`n"
        [System.IO.File]::AppendAllText($script:Journal, $ligne, $script:Utf8Bom)
    }
    catch {
        $quoi = $_.Exception.GetBaseException().Message
        $script:Journal = ''
        Write-Output ('ATTENTION : le journal ne s''écrit plus ({0}). La suite n''est qu''à l''écran.' -f $quoi)
    }
}

function Test-ErreurFichier {
    <#
       Dit si une erreur vient d'un fichier qui ne s'écrit pas ou ne se lit pas : disque plein, dossier retiré, droits.
       Pourquoi : une famille illisible sur le serveur n'arrête pas l'export, un disque plein si. Continuer donnerait des
                  fichiers coupés.
    #>
    param([Parameter(Mandatory = $true)]$Erreur)
    $e = $Erreur.Exception.GetBaseException()
    return ($e -is [System.IO.IOException] -or $e -is [System.UnauthorizedAccessException])
}

function Get-ConseilFichier {
    <# Rend quoi faire quand un fichier ne s'écrit pas, selon la vraie cause : chemin trop long, droits, ou place. #>
    param([Parameter(Mandatory = $true)]$Erreur)
    $e = $Erreur.Exception.GetBaseException()
    if ($e -is [System.IO.PathTooLongException] -or $e -is [System.IO.DirectoryNotFoundException]) {
        return 'Choisir un dossier au chemin plus court (Windows s''arrête à 259 caractères), ou vérifier que ce dossier est encore là'
    }
    if ($e -is [System.UnauthorizedAccessException]) { return 'Donner le droit d''écrire dans ce dossier' }
    return 'Libérer de la place'
}

function Get-NomAffiche {
    <# Rend « genre « nom » » pour l'écran et le journal. #>
    param($E)
    return ('{0} « {1} »' -f $E.Type, (ConvertTo-NomCite $E.Nom))
}

# Refus que nos propres lots lèvent (THROW 50001 à 50008). Leur phrase se suffit : ce ne sont pas des erreurs de SQL Server.
$script:NosRefus = 50001 .. 50008

function Get-MessageErreur {
    <#
       Rend une phrase courte pour une erreur : numéros et textes de SQL Server, sinon le message .NET le plus profond.
       Pourquoi : PowerShell enveloppe chaque erreur SQL dans « Exception calling ... », qui cache la vraie cause. SQL Server, lui, met
                  parfois une erreur Windows sous la sienne : c'est la sienne qui explique (3e relecture, R17).
    #>
    param([Parameter(Mandatory = $true)]$Erreur)
    $e = Get-ErreurSql $Erreur
    if (-not $e) {
        $e = $Erreur
        if ($Erreur -is [System.Management.Automation.ErrorRecord]) { $e = $Erreur.Exception }
        while ($e.InnerException) { $e = $e.InnerException }
    }
    if ($e -is [System.Data.SqlClient.SqlException]) {
        $t = (
            @(
                $e.Errors |
                    Where-Object { $_.Class -gt 10 -or $_.Number -ge 50000 } |
                    ForEach-Object {
                        if ($script:NosRefus -contains $_.Number) { $_.Message }
                        else { 'SQL {0} : {1}' -f $_.Number, $_.Message }
                    }
            ) -join ' ; '
        )
        if (-not $t) { $t = $e.Message }
    }
    else { $t = $e.Message }
    return (ConvertTo-Affichage $t)
}

function Write-Echec {
    <#
       Écrit la raison d'un arrêt, et l'endroit du script où il a eu lieu : de quoi nous le signaler sans rien chercher.
    #>
    param([Parameter(Mandatory = $true)]$Erreur)
    Write-Ligne ('ÉCHEC : {0}' -f (Get-MessageErreur $Erreur))
    $ou = $Erreur.InvocationInfo
    if ($ou -and $ou.ScriptName) {
        Write-Ligne ('  à la ligne {0} de {1}, version {2}' -f $ou.ScriptLineNumber, (Split-Path -Leaf $ou.ScriptName), $script:VersionMsdb)
    }
}

function Test-Place {
    <#
       Dit si un fichier peut grandir de tant d'octets : il est agrandi, puis remis aussitôt à sa taille.
       Pourquoi : demander la place à Windows est plus sûr que la calculer. Cela vaut aussi pour un quota, un partage, ou un
                  disque monté dans un dossier.
       Écrit    : crée le fichier, vide, s'il n'existe pas.
       Échoue   : jamais. Tout refus de Windows, faute de place ou de droits, veut dire non.
    #>
    param([Parameter(Mandatory = $true)][string]$Fichier, [Parameter(Mandatory = $true)][int64]$Octets)
    try {
        $f = [System.IO.File]::Open($Fichier, 'OpenOrCreate', 'ReadWrite', 'Read')
        try {
            $taille = $f.Length
            $f.SetLength($taille + $Octets)
            $f.SetLength($taille)
        }
        finally { $f.Dispose() }
        return $true
    }
    catch { return $false }
}

function Get-EmpreinteOctets {
    <# Rend l'empreinte SHA-256 d'une suite d'octets, en hexadécimal. #>
    param([byte[]]$Octets)
    return ([BitConverter]::ToString($script:Sha.ComputeHash($Octets)).Replace('-', ''))
}

function Get-EmpreinteTexte {
    <# Rend l'empreinte SHA-256 d'un texte (UTF-16, comme SQL Server le garde). #>
    param([AllowEmptyString()][string]$Texte)
    return (Get-EmpreinteOctets ([System.Text.Encoding]::Unicode.GetBytes($Texte)))
}

function Get-EmpreinteFichier {
    <#
       Rend l'empreinte SHA-256 d'un fichier, lu par morceaux : une sauvegarde de plusieurs gigaoctets n'entre pas
       en mémoire.
       Échoue   : fichier absent, ou ouvert par un autre programme sans partage.
    #>
    param([Parameter(Mandatory = $true)][string]$Chemin)
    $f = [System.IO.File]::OpenRead($Chemin)
    try { return ([BitConverter]::ToString($script:Sha.ComputeHash($f)).Replace('-', '')) } finally { $f.Dispose() }
}

function Get-ResumeTexte {
    <#
       Rend « longueur, empreinte » d'un long texte, après masquage : ce que garde inventaire.json pour pouvoir
       comparer.
       Pourquoi : l'empreinte du texte d'origine n'est jamais donnée. Elle permettrait d'essayer des mots de passe
                  hors ligne.
    #>
    param([AllowNull()]$Texte)
    if ($null -eq $Texte) { return '(absent)' }
    $t = Hide-Secret ([string]$Texte)
    return ('{0} caractère(s), {1}' -f $t.Length, (Get-EmpreinteTexte $t).Substring(0, 32))
}

function Get-ResumeOctets {
    <# Rend « longueur, empreinte » d'un contenu binaire, un paquet SSIS par exemple. #>
    param([AllowNull()]$Octets)
    if ($null -eq $Octets) { return '(absent)' }
    return ('{0} octet(s), {1}' -f $Octets.Length, (Get-EmpreinteOctets $Octets).Substring(0, 32))
}

function Get-CheminComplet {
    <#
       Rend le chemin complet d'un fichier ou d'un dossier, qu'il existe ou non.
       Pourquoi : pour Windows, « comparaison.md » est dans le dossier où PowerShell a démarré, souvent C:\Windows\System32. Pour celui
                  qui tape la commande, c'est dans le dossier courant (3e relecture, R19).
    #>
    param([Parameter(Mandatory = $true)][string]$Chemin)
    if (-not [System.IO.Path]::IsPathRooted($Chemin)) {
        $Chemin = Join-Path (Get-Location -PSProvider FileSystem).ProviderPath $Chemin
    }
    return [System.IO.Path]::GetFullPath($Chemin)
}

function Get-NomDossierSur {
    <#
       Rend un nom de dossier sans danger à partir d'un nom de serveur : lettres, chiffres, tiret et souligné
       seulement.
       Pourquoi : « SRV\INSTANCE » ou « ..\x » ne doit jamais choisir un autre chemin que celui demandé.
    #>
    param([string]$Nom)
    return (($Nom -replace '[^A-Za-z0-9_-]+', '_').Trim('_'))
}

function Read-Json {
    <#
       Lit un texte JSON de toute taille et rend ses tables et ses listes.
       Pourquoi : ConvertFrom-Json de Windows PowerShell 5.1 refuse un texte de plus de 2 Mo ; l'inventaire peut en
                  faire 10.
       Échoue   : JSON coupé ou modifié.
    #>
    param([Parameter(Mandatory = $true)][string]$Texte)
    if (-not ('System.Web.Script.Serialization.JavaScriptSerializer' -as [type])) {
        Add-Type -AssemblyName System.Web.Extensions
    }
    $j = New-Object System.Web.Script.Serialization.JavaScriptSerializer
    $j.MaxJsonLength = [int]::MaxValue
    $j.RecursionLimit = 100
    return , $j.DeserializeObject($Texte.TrimStart([char]0xFEFF))
}
#endregion 01-Outils

#region 02-Masquage-Regles
<#
    02-Masquage-Regles.ps1 : Mots de passe dans un texte destiné à être LU.

    Les règles qui reconnaissent un mot de passe écrit dans un texte, et Hide-Secret, qui le remplace par ********.
    Règles d'un outil de migration antérieur, éprouvé au banc, plus celles marquées « relecture, D9 ». Ce
    fichier sert à l'écran, au journal et aux rapports. Un texte qui sera REJOUÉ passe par
    03-Masquage-Commandes.ps1.

    Chargé par 00-Charger.ps1. Ce fichier ne fait rien seul.
#>

# Secrets écrits dans les textes : règles d'un outil de migration antérieur, plus celles marquées « relecture, D9 »
# Mots qui annoncent un secret possible : un texte qui n'en a aucun n'est pas examiné plus avant.
$script:MotsSecrets = 'pass|pwd|secret|securestring|accountkey|accesskey|sharedaccess|api[_-]?key|token|bearer|credential|cl[ée][ _-]?api|[?&]sig=|sqlcmd|osql|isql|bcp|\bnet1?(?:\.exe)?\s+use|schtasks|psexec|curl|sp_addlinkedsrvlogin|change_users_login|openrowset|://|[/-]de(?:crypt)?\s|mdp|[/-]pw[\s:=]|addlogin|approle|authorization|\bnet1?(?:\.exe)?\s+user|mysql|7z|rar(?:\.exe)?\s|x-[\w-]*(?:key|token)|sqlplus|expdp|impdp|sqlldr|\brman\b|\b(?:exp|imp)(?:\.exe)?\s|openssl|plink|psftp|(?:account|access|shared|storage|private|encryption|master)[_-]?key|jeton|/(?:dest|source)(?:key|sas):|dtutil|sqlpackage|storagecontext|smbclient|\becho[ \t]+\(?user\b|(?<![\w-])--?u(?:ser(?:name)?)?[ \t=]|[/-]set[ \t]|(?<![a-z])pw(?![a-z])|rasdial|lftp|sendemail|\b(?:un)?zip(?:\.exe)?\s|cmdshell_proxy'
# Compilée : elle passe sur chaque texte de msdb, et sur des mégaoctets de paquets SSIS.
$script:RegexMotsSecrets = New-Object System.Text.RegularExpressions.Regex (
    ('(?i)' + $script:MotsSecrets), [System.Text.RegularExpressions.RegexOptions]::Compiled
)

# Valeur entre apostrophes, à toute profondeur : un texte T-SQL repris dans une chaîne a ses apostrophes doublées, puis
# quadruplées ('x', ''x'', ''''x''''). Le groupe q garde la profondeur ; une chaîne coupée est masquée jusqu'au bout.
$script:ValeurApostrophes = '(?:(?<q>''{32}|''{16}|''{8}|''{4}|'''')(?=(?:\k<q>\k<q>)*(?!''))(?>(?:[^''\r\n]|\k<q>\k<q>)+)(?:\k<q>|\z)|(?<q>'')(?>(?:[^'']|'''')*)(?:''|\z))'

# Valeur entre guillemets, simples, doublés ou échappés (\" `" ^"), ou entre guillemets eux-mêmes échappés ("\"x\"").
$script:ValeurGuillemets = '(?:"+\\"+[^"\r\n]*"*|[\\`^]*(?<d>"{4}|"")(?!")(?:[^"\r\n]|\k<d>\k<d>)*(?:\k<d>|"|(?=[\r\n])|\z)|[\\`^]*"(?!")(?:[^"\r\n]|"")*(?:"|(?=[\r\n])|\z))'

# Mots qui nomment un mot de passe dans une option, une variable ou une propriété.
$script:NomMotDePasse = '(?:password|passwd|passphrase|pwd|(?<![a-z])pass|mdp|mot_?de_?passe)'

# Ce qui peut suivre ce mot dans un nom : PWD_PROD, PASSWORD_SQL, MdpSa, PasswordProd (relecture 1.2, T2). Laissés : les noms qui
# parlent d'un mot de passe sans le contenir, comme PasswordFile, PasswordNeverExpires ou SecretName.
$script:SuiteNomSecret = ('(?:(?![_-]?(?:file|path|url|uri|name|nom|expir|polic|length|min|max|age|date|day|type|hint|reset|chang|check|count|' +
    'user|login|fichier|chemin|dossier|i?dir|jour|never|last|require|enabl|encod|format|store|vault|prompt|col|field|label|ar(?:iat|y)|' +
    'char|mask|mode|option|level|strength|manag|servic|provid|attempt|rule|info|propert|' +
    '(?:id|set|ok|len|text|box|ir)(?![a-z])))[_-]?[a-z0-9]{1,20}(?:[_-][a-z0-9]{1,20}){0,3})?')
# Un nom entier qui annonce un mot de passe : préfixe, mot, suite. « pass » seul ne prend qu'une suite séparée : FTP_PASS_PROD, pas passage.
$script:NomSecretEntier = ('(?:[\w.-]*?(?:password|passwd|pwd|passphrase|mdp|mot_?de_?passe|secret|(?:token|jeton)(?![a-z]))' + $script:SuiteNomSecret +
    '|(?:[\w.-]*[_.\-\d])?pass(?:[_-]\w{1,30}|\d{1,4})?|(?:[\w.-]*[_.-])?pw(?:[_-]\w{1,30}|\d{1,4})?|' +
    '[\w.-]*(?:sql|ftp|smtp|db|user|admin|svc)pass)(?!\w)')

# Les mêmes dans un champ libre (description de travail, note, commentaire), où ils sont écrits à la main : « mdp : x »,
# « mot de passe = x », « SMTP_PASSWORD: x ». GestionMDP, nom d'objet, n'en est pas un.
$script:NomSecretLibre = '(?<![\w@$.-])(?:[\w.]*(?:password|passwd|passphrase)|(?:[\w.-]*[_.-])?(?:pwd|mdp|pass|secret)|mots?[ _-]?de[ _-]?passe|passe|code[ _-]secret|cl[ée][ _-]?api|credentials|(?:login|compte|user|utilisateur)[ ]?/[ ]?(?:mdp|pwd|pass|password|mot de passe))'

# Règles de masquage, dans l'ordre ; @A, @G et @N y valent ces trois formes. Elles visent large : un texte masqué à tort se
# relit sur la source, un mot de passe laissé en clair ouvre un autre serveur.
$script:ReglesMasquage = @(
    # Hachage de login, puis littéral T-SQL (PASSWORD = N'...', SECRET = N'...', @rmtpassword = N'...').
    @{ M = '(?i)(PASSWORD\s*=\s*)0x[0-9A-F]+'; R = '${1}0x********' }
    @{
        M = '(?i)((?:PASSWORD|PWD|SECRET|PASSPHRASE|MDP|MOT_?DE_?PASSE|@rmtpassword|@password|@secret)@Z\s*=\s*N?)(?!''<(?:secret|A SAISIR)>'')@A'
        R = '${1}${q}********${q}'
    }
    @{
        M = '(?i)([@$](?:env:)?\w*?(?:pass(?:word|wd|phrase|e)?|pwd|mdp|secret|token|jeton|(?:api|access|account|storage|shared|private)_?key|(?<=[$_])pw(?![a-z]))\w*(?:\s+(?:AS\s+)?n?(?:var)?char\s*\(\s*(?:\d+|max)\s*\))?\s*=\s*N?)(?!''<(?:secret|A SAISIR)>'')@A'
        R = '${1}${q}********${q}'
    }
    @{
        M = '(?i)(\$(?:env:)?\w*?(?:pass(?:word|wd|phrase|e)?|pwd|mdp|secret|token|jeton|(?:api|access|account|storage|shared|private)_?key|(?<=[$_])pw(?![a-z]))\w*\s*=\s*)(?!"+\$)@G'
        R = '${1}"********"'
    }
    # SET NOM=valeur, dans un lot de commandes : la valeur va jusqu'au bout de la ligne, espaces et signes compris, ou jusqu'au dernier
    # guillemet de SET "NOM=valeur". Entier : elle n'est pas coupée à la première espace (relecture 1.4, A).
    @{
        M = '(?im)((?:^|[&|])[ \t]*@?set[ \t]+"@E[ \t]*=)(?!\*{8}|\$\()([^\r\n]+)(?="[ \t]*(?:[\r\n&|)]|\z))'
        R = '${1}********'
        Entier = $true
    }
    @{
        M = '(?im)((?:^|[&|])[ \t]*@?set[ \t]+@E[ \t]*=)(?!["\s]|\*{8}|\$\()((?:\^[^\r\n]|[^\r\n&|^])+?)(?=[ \t]*(?:[\r\n&|]|\z))'
        R = '${1}********'
        Entier = $true
    }
    # Chaîne de connexion ou variable : clé = valeur, entre accolades, entre guillemets ou nue, espaces permis. Laissés :
    # variable sqlcmd des hachages du paquet et repères « <...> » des commandes proposées.
    @{
        M = '(?i)(?<![@\w.-])((?:[\w.-]*(?:password|passwd|pwd|passphrase|account[_-]?key|access[_-]?key|sharedaccesskey|sharedaccesssignature|api[_-]?key|(?:storage|private|encryption|master)[_-]?key|token|jeton|client[_-]?secret))\s*=\s*)(?:\{(?:[^}]|\}\})*\}|&(?:quot|apos);.*?&(?:quot|apos);|@G|(?!\s|N?''|\$\(PSMIG_|0x|@R|\*{8})(?:[^;''"\r\n]|''''|''(?=[^\s,;)''"]))+)'
        R = '${1}********'
    }
    # Le même nom avec une suite, variable de lot le plus souvent : SET PWD_PROD=x, sqlcmd -v MDP_PROD="x", setx PASSWORD_SQL x.
    @{
        M = '(?i)(?<![@$\w.-])(@E\s*=\s*)(?:(?!"\*?")@G|(?!\s|N?''|\$\(PSMIG_|0x|@R|\*{8}|(?:true|false|null|yes|no|oui|non|on|off|\d{1,4})(?!\w))(?:[^;''"\r\n]|''''|''(?=[^\s,;)''"]))+)'
        R = '${1}********'
    }
    @{ M = '(?i)(\bsetx(?:\.exe)?\s+["'']?@E["'']?\s+)(?![/-])(?:@G|@A|[^\s"'']+)'; R = '${1}********' }
    @{ M = '(?i)\b(Password|Pwd)=(?!''?\*{8}|0x\*|N?''+\*{8}|\$\(PSMIG_|@R)[^;\r\n]+'; R = '${1}=********' }
    @{ M = '(?i)(?<![@\w.-])([\w.-]*@N=)(?!\*{8}|\$\(PSMIG_|0x|@R|\s|["''])[^\s;,"'']+'; R = '${1}********' }
    # Propriété JSON, balise XML, ligne « password: x ».
    @{ M = '(?i)((?<![\\"''])[\\"'']{1,8}@N[\\"'']{1,8}\s*:\s*)(?:@G|@A)'; R = '${1}"********"' }
    @{ M = '(?i)(<[\w:.-]*@N>)[^<\r\n]+(?=</)'; R = '${1}********' }
    @{ M = '(?i)(?<![\w.@/-])((?:password|passwd|pwd)\s*:\s*)(?!\*{8}|[\s<$({\["''])[^\s;,"'']+'; R = '${1}********' }
    # Mots de passe donnés par position : serveur lié, OPENROWSET, phrases de chiffrement, anciennes procédures de logins.
    @{ M = '(?i)(\bsp_(?:setapprole|addlogin|addapprole|approlepassword)\s+N?@A\s*,\s*(?:N\s*)?)@A'; R = '${1}${q}********${q}' }
    @{ M = '(?i)(\bsp_change_users_login\s+N?@A\s*,\s*N?@A\s*,\s*(?:NULL|N?@A)\s*,\s*N?)@A'; R = '${1}${q}********${q}' }
    @{ M = '(?i)(\bsp_password\s+N?)@A'; R = '${1}${q}********${q}' }
    @{ M = '(?i)(\bsp_password\s+(?:NULL|N?@A)\s*,\s*N?)@A'; R = '${1}${q}********${q}' }
    @{
        M = '(?i)(sp_addlinkedsrvlogin\s+(?:N?@A|\w+)\s*(?:,\s*(?:N?@A|\w+)\s*){3},\s*N?)@A'
        R = '${1}${q}********${q}'
    }
    @{ M = '(?i)(OPENROWSET\s*\(\s*N?@A\s*,\s*N?@A\s*;\s*N?@A\s*;\s*N?)@A'; R = '${1}${q}********${q}' }
    @{ M = '(?i)((?:En|De)cryptByPassPhrase\s*\(\s*N?)@A'; R = '${1}${q}********${q}' }
    # Lignes de commande : -P de sqlcmd, osql, isql et bcp (P majuscule), -Password et ses semblables, net use, etc.
    @{
        M = '([-/]P)(?<=(?:^|[\s"''&|;(\\/])(?i:sqlcmd|osql|isql|bcp)(?i:\.exe)?["'']*\s(?:[^\r\n]{0,2000}?\s)?[-/]P)(\s*)(?:@G|@A|[^\s"'']+)'
        R = '${1}${2}********'
    }
    # Option entière entre guillemets ou apostrophes : 7z a "-pmot de passe", rar "-hpx", sqlcmd "-Px". La valeur va jusqu'au guillemet
    # (relecture 1.5).
    @{
        M = '((?<=(?i:\b(?:mysql|mysqldump|mysqladmin|7z|7za|7zr|rar|unrar|winrar)\b)[^\r\n]{0,1000}?)(?<c>["''])-h?p)(?![\s"''$%])((?:(?!\k<c>)[^\r\n])+)(?=\k<c>)'
        R = '${1}********'
        Entier = $true
    }
    @{
        M = '((?<=(?i:\b(?:sqlcmd|osql|isql|bcp)\b)[^\r\n]{0,1000}?)(?<c>["''])[-/]P)(?![\s"''$%])((?:(?!\k<c>)[^\r\n])+)(?=\k<c>)'
        R = '${1}********'
        Entier = $true
    }
    # Mot de passe collé à l'option : 7z -pPassword1, rar -hpSecret2. Avant les suivantes, qui y liraient un nom d'option et masqueraient
    # l'argument d'après (relecture 1.5).
    @{
        M = '(-p)(?<=(?i:\b(?:mysql|mysqldump|mysqladmin|7z|7za|7zr|rar|unrar)(?:\.exe)?)["'']*\s(?:[^\r\n]{0,1000}?\s)?-p)(?:@G|@A|[^\s"'']+)'
        R = '${1}********'
    }
    @{
        M = '(-hp)(?<=(?i:\b(?:rar|unrar|winrar)(?:\.exe)?)["'']*\s(?:[^\r\n]{0,1000}?\s)?-hp)(?:@G|@A|[^\s"'']+)'
        R = '${1}********'
    }
    @{
        # « ( » : une expression PowerShell, comme (ConvertTo-SecureString 'x' ...). Sa valeur est prise par une autre règle.
        M = '(?i)(?<=^|[\s"''(])(-(?:password|passwd|pwd|passphrase|apikey|token|secret|clientsecret|accountkey|accesskey)(?:\s+|:|=))(?!\()(?![\\`^"'']*[$<*])(?:@G|@A|@V)'
        R = '${1}********'
    }
    # Relecture 1.1, AUD-3 : option dont le nom finit comme celui d'un secret (-StorageAccountKey, --account-key, -SmtpPassword).
    @{
        M = '(?i)(?<=^|[\s"''(])(--?(?:[a-z][\w-]{0,40}?)?(?:(?:password|passwd|pwd|passphrase|mdp|secret)@Z|(?<=-)pass|api[_-]?key|token|account[_-]?key|access[_-]?key|storage[_-]?key|secret[_-]?key|shared[_-]?key)(?:\s+|:|=))(?![-/(])(?![\\`^"'']*[$<*])(?:@G|@A|@V)'
        R = '${1}********'
    }
    @{
        M = '(?i)((?<=^|[\s"''(])(?:--?|/)(?:@N|pw)(?:\s*[:=]\s*|\s+))(?![-/$*<(])(?:@G|@A|@V)'
        R = '${1}********'
    }
    # Dans une ligne de commande, « $ » n'ouvre pas une variable : --password $ecret.2024. Ligne : pas dans du PowerShell, ni à l'écran.
    @{
        M = '(?i)((?<=^|[\s"''(])(?:--?|/)(?:[a-z][\w-]{0,40}?)?(?:(?:password|passwd|pwd|passphrase|mdp|secret)@Z|(?<=[-/])(?:pass|pw))(?:\s*[:=]\s*|\s+))(\$(?!\()[^\s"'']+)'
        R = '${1}********'
        Ligne = $true
    }
    # Relecture 1.1, AUD-3 : AzCopy, dtutil, sqlpackage, aws, smbclient, compte et mot de passe d'un script ftp.
    @{ M = '(?i)((?<=^|[\s"''(])/(?:dest|source)(?:key|sas):)(?:@G|@A|[^\s"'']+)'; R = '${1}********' }
    @{
        M = '(?i)(\s[/-](?:source|dest)p(?:assword)?\s+)(?<=\bdtutil(?:\.exe)?\b[^\r\n]{0,1000}?)(?:@G|@A|[^\s"'']+)'
        R = '${1}********'
    }
    @{
        M = '(?i)([/-](?:tp|sp|at|targetpassword|sourcepassword|accesstoken):)(?<=\bsqlpackage(?:\.exe)?\b[^\r\n]{0,2000}?)(?:@G|@A|[^\s"'']+)'
        R = '${1}********'
    }
    # « = » n'est pas la valeur : $env:AWS_SECRET_ACCESS_KEY = 'x' est pris par la règle des variables (audit 1.2, S4).
    @{ M = '(?i)(\baws_(?:secret_access_key|session_token)["'']?\s+)(?![-/$%*<(=:+|&;,)])(?:@G|@A|[^\s;|&"'']+)'; R = '${1}********' }
    # Relecture 1.2, T2 : autres programmes où rien n'annonce le mot de passe, sauf sa place.
    @{ M = '(?i)(\brasdial(?:\.exe)?\s+(?:"[^"\r\n]*"|[^\s"/]+)\s+(?:"[^"\r\n]*"|[^\s"/*]+)\s+)(?![/*])(?:@G|[^\s"]+)'; R = '${1}********' }
    @{ M = '((?<=(?i:\b(?:un)?zip(?:\.exe)?)["'']*\s(?:[^\r\n]{0,1000}?\s)?)-P\s*)(?:@G|@A|[^\s"'']+)'; R = '${1}********' }
    @{ M = '(?i)(\blftp\b[^\r\n]{0,500}?\s-u\s*["'']?[^\s,"'']+,)([^\s"'']+)'; R = '${1}********' }
    @{ M = '(?i)(\bsendemail(?:\.exe)?\b[^\r\n]{0,2000}?\s-xp\s+)(?:@G|@A|[^\s"'']+)'; R = '${1}********' }
    @{
        M = '(?i)(\breg(?:\.exe)?\s+add\b[^\r\n]{0,500}?\s/v\s+["'']?@E["'']?[^\r\n]{0,200}?\s/d\s+)(?:@G|@A|[^\s"'']+)'
        R = '${1}********'
    }
    @{ M = '(?i)(\bsmbclient(?:\.exe)?\s+["'']?(?://|\\\\)[^\s"'']+["'']?\s+)(?!-)(?:@G|@A|[^\s"'']+)'; R = '${1}********' }
    @{ M = '(?i)(\bsmbclient\b[^\r\n]{0,1000}?\s-U\s*["'']?[^\s"''%]+%)([^\s"'']+)'; R = '${1}********' }
    @{ M = '(?i)(\becho[ \t]+\(?user[ \t]+[^\s>|&]+[ \t]+)([^\s>|&]+)(?=[ \t]*>)'; R = '${1}********' }
    @{ M = '(?i)(\bquote[ \t]+pass[ \t]+)([^\s>|&"'']+)'; R = '${1}********' }
    # Compte et mot de passe donnés ensemble à un programme quelconque : -u appli -p secret, dans les deux ordres. Un nombre est un
    # port, un lecteur ou un partage est un chemin : laissés, et l'étape est alors listée « à relire » (Test-CommandeARelire).
    @{
        M = '(?i)((?<=^|[\s"''(])--?p[ \t]+)(?<=[\s"''(]--?(?:u|user|username)(?:[ \t]+|=)(?![-/])(?:"[^"\r\n]*"|[^\s"'']+)[ \t](?:[^\r\n]{0,500}?[ \t])??--?p[ \t]+)(?![-/%*<(]|\d+(?:[:\s]|\z)|["'']?(?:[a-z]:[\\/]|\\\\))(?:@G|@A|[^\s;|&"'']+)'
        R = '${1}********'
    }
    @{
        M = '(?i)((?<=^|[\s"''(])--?p[ \t]+)(?![-/%*<(]|\d+(?:[:\s]|\z)|["'']?(?:[a-z]:[\\/]|\\\\))(?:@G|@A|[^\s;|&"'']+)(?=(?:[ \t][^\r\n]{0,500}?)?[ \t]--?(?:u|user|username)(?:[ \t]+|=)(?![-/])[^\s])'
        R = '${1}********'
    }
    @{ M = '(?i)(\bnet1?(?:\.exe)?\s+user\s+(?:"[^"]*"|[^\s"''/]+)\s+)(?![/*])(?:@G|@A|[^\s"'']+)'; R = '${1}********' }
    # Entre apostrophes, « $ » n'ouvre pas une variable : '$ecret2024' est la valeur (vérification de la 1.2, rang 2).
    @{ M = '(?i)(ConvertTo-SecureString\s+(?:-String\s+)?)(?![\\`^"]*\$)(?:@G|@A)'; R = '${1}''********''' }
    # Relecture, D9 : -AsPlainText avant la valeur, NetworkCredential, outils Oracle, openssl -k, mot de passe envoyé par echo.
    @{ M = '(?i)(ConvertTo-SecureString\b[^\r\n|;''"]{0,200}?\s)(?![\\`^"]*\$)(?:@G|@A)'; R = '${1}''********''' }
    @{
        M = '(?i)(\bNetworkCredential\b["'']?\]?\s*(?:::new\s*\(|\(|-ArgumentList\s*@?\(?)?\s*(?:@G|@A|\$[\w.:]+)\s*,\s*)(?![\\`^"]*\$)(?:@G|@A)'
        R = '${1}"********"'
    }
    # Relecture 1.1, AUD-3 : valeur envoyée à ConvertTo-SecureString par « | », ancienne clé de stockage Azure donnée par position.
    @{ M = '(?i)(?![\\`^"]*\$)(?:@G|@A)(?=\s*\|\s*ConvertTo-SecureString\b)'; R = '''********''' }
    @{
        M = '(?i)(\bNew-Az(?:ure)?StorageContext\s+(?!-)(?:@G|@A|[\w$.-]+)\s+)(?![-\\`^]*[$])(?:@G|@A)'
        R = '${1}''********'''
    }
    @{
        M = '(?i)(\b(?:sqlplus|expdp|impdp|sqlldr|rman|exp|imp)(?:\.exe)?\s(?:[^\r\n]{0,300}?\s)??["'']?(?:userid=)?[\w$#.]+/)([^\s@"''/]+)'
        R = '${1}********'
    }
    @{ M = '(\b(?i:openssl)(?i:\.exe)?\s[^\r\n]{0,1000}?\s-[kK]\s+)(?:@G|@A|[^\s"'']+)'; R = '${1}********' }
    @{
        M = '(?i)(\becho[ \t]+)([^\s|&<>]+)(?=[ \t]*\|[ \t]*"?(?:[a-z]:\\[^"|]*\\)?(?:sqlcmd|osql|isql|sqlplus|plink|psftp|runas|openssl|gpg|mysql|net)\b)'
        R = '${1}********'
    }
    @{
        M = '(?i)(\bnet1?(?:\.exe)?\s+use\s+(?:[a-z]:\s+|\*\s+)?["'']*\\\\[^\s"'']+["'']*\s+)(?![/*])(?:@G|@A|[^\s"'']+)'
        R = '${1}********'
    }
    @{
        M = '(?i)(\bnet1?(?:\.exe)?\s+use\b[^\r\n]{0,1000}?/user:(?:"[^"]*"|[^\s"'']+)\s+)(?![/*])(?:@G|@A|[^\s"'']+)'
        R = '${1}********'
    }
    # Le nom du programme est cherché en arrière : deux mots de passe sur la même ligne (/p et /rp) sont pris tous les deux.
    @{ M = '(?i)(\s/r?p\s+)(?<=\bschtasks(?:\.exe)?\b[^\r\n]{0,1000}?)(?:@G|@A|[^\s"'']+)'; R = '${1}********' }
    @{ M = '(?i)(\bpsexec(?:64)?(?:\.exe)?\b[^\r\n]{0,1000}?\s-p\s+)(?:@G|@A|[^\s"'']+)'; R = '${1}********' }
    # curl -u "compte:mot de passe" : entre guillemets, la valeur va jusqu'au bout.
    @{
        M = '(?i)(\s(?:-[a-z]{0,8}u\s*|--(?:proxy-)?user(?:\s+|=))"[^\s:"/\\]+(?:\\[^\s:"]+)?:)(?<=\bcurl(?:\.exe)?\b[^\r\n]{0,2000}?)([^"\r\n]+)(?=")'
        R = '${1}********'
        Entier = $true
    }
    @{
        M = '(?i)(\s(?:-[a-z]{0,8}u\s*|--(?:proxy-)?user(?:\s+|=))["'']*[^\s:"''/\\]+(?:\\[^\s:"'']+)?:)(?<=\bcurl(?:\.exe)?\b[^\r\n]{0,2000}?)([^\s"'']+)'
        R = '${1}********'
    }
    # Étape SSIS : mot de passe du paquet, puis valeur donnée à une variable ou à un paramètre qui a un nom de secret.
    @{
        M = '(?i)((?:/FILE|/SQL|/DTS|/ISSERVER|\bdtexec)\b[^\r\n]{0,2000}?\s[/-]de(?:crypt)?\s+)(?![/-])(?:@G|@A|[^\s"'']+)'
        R = '${1}********'
    }
    @{
        M = '(?i)(\s[/-](?:set|par(?:ameter)?)\s+[^;\r\n]{0,300}?(?:password|passwd|pwd|passphrase|secret|mdp|mot_?de_?passe|token|(?<![a-z])(?:pass|cl[ée]|key)(?![a-z]))[^;\r\n]{0,200};)(?:@G|@A|[^\s"'']+)'
        R = '${1}********'
    }
    # Compte dans une adresse, signature SAS, jeton.
    @{ M = '(://[^\s/:@"'']+:)([^\s@/"'']+)(?=@)'; R = '${1}********' }
    @{ M = '(?i)([?&]sig=)[^&\s"'']+'; R = '${1}********' }
    @{ M = '(?i)(\bBearer\s+)[A-Za-z0-9._~+/=-]{8,}'; R = '${1}********' }
    @{ M = '(?i)(\bAuthorization["'']?\s*[:=]\s*["'']?(?:Basic|Token|ApiKey)\s+)[^\s"'',;]+'; R = '${1}********' }
    @{ M = '(?i)(\bx-[\w-]*(?:key|token|secret)["'']?\s*[:=]\s*["'']?)(?!\*{8})[^\s"'',;]+'; R = '${1}********' }
    # Champ libre, en dernier : valeur entre apostrophes, entre guillemets ou nue, après « : », « = » ou « -> ». Laissés : repères
    # « <...> », variables, fonctions, et les phrases du script lui-même (« mot de passe : à ressaisir »).
    @{ M = '(?i)(@L[ \t]*(?::(?!:)|=>?|->)[ \t]*N?)(?!''+(?:<|\*{8}))@A'; R = '${1}${q}********${q}' }
    @{ M = '(?i)(@L[ \t]*(?::(?!:)|=>?|->)[ \t]*)(?!"+(?:<|\*{8}|\$))@G'; R = '${1}"********"' }
    @{
        M = '(?i)(@L[ \t]*(?::(?!:)|=>?|->)[ \t]*)(?![*<$@({\["''|&]|N''|0x|\.{3}|(?:à|a|au|aux|le|la|les|un|une|des|du|de|en|non|oui|voir|aucun|aucune|absent|absente|inconnu|donné|jamais|toujours|null|true|false|\d+)(?![\w]))[^\s;,"''<]+(?:[ ]/[ ][^\s;,"''<]+)?'
        R = '${1}********'
    }
    @{
        M = '(?i)((?<![\w@$./-])(?:mdp|password|passwd|pwd|mots?[ _-]?de[ _-]?passe)[ \t]+(?:(?:is|est)[ \t]+)?)(?=[^\s;,"'']*\d)(?=[^\s;,"'']*[a-z])(?!0x)[^\s;,"''<>()]{4,}'
        R = '${1}********'
    }
) |
    ForEach-Object {
        [pscustomobject]@{
            Motif = (
                New-Object System.Text.RegularExpressions.Regex -ArgumentList $_.M.Replace(
                    '@A',
                    $script:ValeurApostrophes
                ).Replace('@G', $script:ValeurGuillemets).Replace('@N', $script:NomMotDePasse).Replace(
                    '@E', $script:NomSecretEntier
                ).Replace('@Z', $script:SuiteNomSecret).Replace(
                    '@L',
                    $script:NomSecretLibre
                ).Replace('@V', '(?:[^\s;|"'']|;(?=[^\s;|"'']))+').Replace('@R', '<[^<>\r\n]{0,60}>(?![^\s;"''&|<>])'),
                ([System.Text.RegularExpressions.RegexOptions]::None),
                ([timespan]::FromSeconds(20))
            )
            Par = $_.R
            Entier = [bool]$_.Entier
            Ligne = [bool]$_.Ligne
        }
    }

function Hide-Secret {
    <#
       Masque mots de passe, hachages et secrets dans un texte destiné à l'écran, au journal ou à un rapport. Vise
       large : un mot masqué à tort se relit sur l'ancien serveur, un mot de passe laissé en clair ouvre un autre
       serveur.
       Échoue   : jamais. Un texte bâti pour bloquer les règles est masqué en entier au bout de 20 secondes par
                  règle.
       Limite   : ces règles reconnaissent des formes connues. Un mot de passe concaténé ou codé leur échappe.
       Ne sert PAS aux textes rejoués : voir Hide-Commande.
    #>
    param([AllowNull()][AllowEmptyString()][string]$Texte)
    if ([string]::IsNullOrEmpty($Texte) -or -not $script:RegexMotsSecrets.IsMatch($Texte)) { return $Texte }
    $t = $Texte
    # Un texte bâti pour bloquer ces règles ne doit ni arrêter l'export ni passer en clair : au bout du délai, tout est masqué.
    try {
        foreach ($r in $script:ReglesMasquage) { if (-not $r.Ligne) { $t = $r.Motif.Replace($t, $r.Par) } }
    }
    catch { return '******** (texte trop long à examiner, masqué en entier)' }
    return $t
}

function Test-Secret {
    <# Dit si Hide-Secret masquerait quelque chose dans ce texte. #>
    param([AllowNull()]$Texte)
    $t = [string]$Texte
    return [bool]($t -and (Hide-Secret $t) -cne $t)
}

# Nom qui annonce un secret, quand la valeur est écrite à part (attribut ou variable d'un paquet SSIS, propriété étendue, ligne
# d'une table de réglages) : ServerPassword, MotDePasse, SmtpPass, AccountKey...
$script:NomSecret = New-Object System.Text.RegularExpressions.Regex (
    ('(?i)password|passwd|passphrase|pwd|mdp|mots?[ _.-]?de[ _.-]?passe|secret|(?:account|access|shared|api)[ _.-]?key|' +
        '(?:access|auth|bearer|sas|api)[ _.-]?token|jeton|cl[ée]s?[ _.-]?(?:api|acc[èe]s|stockage|priv[ée]e?|secr[èe]te)|' +
        'code[ _.-]?acc[èe]s|(?:storage|private|encryption|master)[ _.-]?key|(?<!by|com|sur|tres|im)passe?(?![a-z])')
)
# Valeur qui n'en est pas un : vide, oui ou non, masquée, prise dans une variable, ou déjà chiffrée par Windows (AQAAAN...).
# « $ecret2024! » n'est pas une variable : un paquet SSIS n'en connaît que ces formes (audit de sécurité 1.2, S5).
$script:ValeurSansSecret = New-Object System.Text.RegularExpressions.Regex (
    '(?i)^(?:|0|1|-1|true|false|yes|no|\*+|@\[[^\]]*\]|\$(?:\([^)]*\)|\{\w+\}|(?:Package|Project)::\w+)|%[a-z_]+%|AQAAAN[\s\S]*)$'
)
#endregion 02-Masquage-Regles

#region 03-Masquage-Commandes
<#
    03-Masquage-Commandes.ps1 : Mots de passe dans un texte destiné à être REJOUÉ.

    Commandes des étapes, procédures ajoutées, expressions : ne masquer que la valeur du mot de passe, jamais ce qui
    la suit. Pour un journal, trop masquer ne coûte rien. Dans une commande rejouée, « SET password = @p WHERE id =
    3 » y perdait son WHERE (relecture, D1). Tout passe par Hide-Commande, qui prouve son résultat avant de le
    rendre.

    Chargé par 00-Charger.ps1. Ce fichier ne fait rien seul.
#>

# Textes REJOUÉS (étapes, procédures) : ne masquer que la valeur du mot de passe, jamais ce qui la suit
# Hide-Secret vise large : pour un journal, trop masquer ne coûte rien. Dans une commande rejouée, « SET password = @p WHERE
# id = 3 » y perdait son WHERE (relecture, D1). Ici, le T-SQL est découpé en jetons : hors d'une chaîne ou d'un commentaire,
# rien n'est touché, car une valeur nue y est toujours du code (variable, colonne, fonction).
$script:JetonsSql = New-Object System.Text.RegularExpressions.Regex (
    '(?<c>--[^\r\n]*|/\*(?>[^/*]+|\*(?!/)|/(?!\*)|/\*(?<p>)|\*/(?<-p>))*(?(p)(?!))\*/|/\*[\s\S]*\z)|(?<s>''(?:[^'']|'''')*(?:''|\z))|(?<q>"(?:[^"]|"")*(?:"|\z))|(?<b>\[(?:[^\]]|\]\])*(?:\]|\z))'
),
([System.Text.RegularExpressions.RegexOptions]::None),
([timespan]::FromSeconds(20))

$script:NomSecretSql = '(?:password|passwd|passphrase|pwd|mdp|mot_?de_?passe|secret|account_?key|access_?key|api_?key|token|(?<![a-z])passe?(?![a-z])|(?<![a-z])pw(?![a-z]))'

# Ce qui, juste avant une chaîne T-SQL, dit qu'elle est un mot de passe. Les chaînes d'avant y sont réduites à '§'.
$script:AvantSecretSql = @(
    '(?i)(?:^|[^\w#])(?:\[[^\]]*@S[^\]]*\]|"[^"]*@S[^"]*"|[@$]?[\w.]*@S\w*)(?:\s+(?:AS\s+)?(?:n?(?:var)?char\s*\(\s*(?:\d+|max)\s*\)|sysname))?\s*(?:=|<>|!=)\s*N?$'
    '(?i)\bsp_(?:setapprole|addlogin|addapprole|approlepassword|xp_cmdshell_proxy_account)\s+N?''§''\s*,\s*(?:N|\{\s*Encrypt\s+N?)?\s*$'
    '(?i)\bsp_change_users_login\s+N?''§''\s*,\s*N?''§''\s*,\s*(?:NULL|N?''§'')\s*,\s*N?$'
    '(?i)\bsp_changereplicationserverpasswords\s+[^,;]*,\s*N?''§''\s*,\s*N?$'
    '(?i)\bsp_password\s+(?:(?:NULL|N?''§'')\s*,\s*)?N?$'
    '(?i)\bsp_addlinkedsrvlogin\s+(?:[^,;]*,){4}\s*N?$'
    '(?i)\bOPENROWSET\s*\(\s*N?''§''\s*,\s*N?''§''\s*;\s*N?''§''\s*;\s*N?$'
    '(?i)\b(?:En|De)cryptByPassPhrase\s*\(\s*N?$'
    # Objet COM : le mot de passe est le cinquième paramètre de « open » (MSXML2), après méthode, adresse, asynchrone et compte.
    '(?i)\bsp_OAMethod\s+(?:[^,;]*,){7}\s*N?$'
) |
    ForEach-Object {
        # Un premier paramètre entre guillemets, sp_addlogin "u", 'x', compte comme une chaîne.
        New-Object System.Text.RegularExpressions.Regex (
            $_.Replace('@S', $script:NomSecretSql).Replace('N?''§''', '(?:N?''§''|"[^"]*")')
        ),
        ([System.Text.RegularExpressions.RegexOptions]::None), ([timespan]::FromSeconds(10))
    }

# Une chaîne qui NOMME un secret, suivie de sa valeur, dans les paramètres d'une procédure ou une ligne insérée :
# EXEC sp_OASetProperty @o, 'Password', 'x' ; EXEC dbo.Regler @cle = 'SmtpPassword', @valeur = 'x' ; VALUES ('SmtpPassword', 'x') ;
# en-tête 'Authorization', 'Basic ...'.
$script:ChaineNommeSecret = New-Object System.Text.RegularExpressions.Regex (
    ('(?i)^\s*[\w .\-\[\]]{0,60}?(?:password|passwd|passphrase|pwd|mdp|mots?[ _-]?de[ _-]?passe|secret|token|authorization|' +
        '(?:api|access|account|shared)[ _-]?key|(?<![a-z])pass)\s*$')
)
$script:AvantValeurNommee = New-Object System.Text.RegularExpressions.Regex (
    '(?i)(?:\bEXEC(?:UTE)?\s+(?!(?:[\w\[\]]*\.)*\[?sp_rename\b)|\bsp_OA\w+\s|\bVALUES\s*\()[\w@.\[\],=\s''§$#-]*''§''\s*,\s*(?:@\w+\s*=\s*)?N?$',
    [System.Text.RegularExpressions.RegexOptions]::None, [timespan]::FromSeconds(10)
)

# Du T-SQL dans une chaîne ou entre guillemets : son premier mot le dit, ou un ordre reconnu plus loin quand le texte ne
# commence pas comme une ligne de commande. Le SQL qu'une commande porte entre guillemets est examiné à part.
$script:MotifDebutSql = New-Object System.Text.RegularExpressions.Regex '(?i)^[\s;(]*(?:--|/\*|(?:SELECT|UPDATE|INSERT|DELETE|MERGE|EXEC|EXECUTE|DECLARE|ALTER|CREATE|DROP|BACKUP|RESTORE|GRANT|DENY|REVOKE|TRUNCATE|WHERE|AND|OR|FROM|WITH|BEGIN|USE|RAISERROR|DBCC|OPEN\s+(?:SYMMETRIC|MASTER)|SET\s+(?:@|NOCOUNT|XACT|ANSI|QUOTED|ROWCOUNT|TRANSACTION|LANGUAGE|DATEFORMAT|IDENTITY|DEADLOCK|LOCK|ARITH|CONCAT)|IF\s+(?:NOT\s+)?(?:EXISTS\b|@|\(|OBJECT_ID|DB_ID))(?![\w.]))'
$script:MotifOrdreSql = New-Object System.Text.RegularExpressions.Regex '(?i)[\s;(](?:SELECT\s+[\w@\[#(*'']|UPDATE\s+[\w\[#.\]]+\s+SET\s|INSERT\s+(?:INTO\s)?|DELETE\s+FROM\s|WHERE\s+[\w@\[(])'
$script:MotifDebutCommande = New-Object System.Text.RegularExpressions.Regex '(?i)^\s*(?:&\s*)?["'']?(?:[a-z]:\\|\\\\|[\w.-]+\.(?:exe|cmd|bat|com|ps1|vbs)\b|(?:sqlcmd|osql|isql|bcp|cmd|powershell|pwsh|net|net1|xcopy|robocopy|copy|move|del|start|call|echo|set|cscript|wscript|dtexec|sqlplus|expdp|impdp|sqlldr|rman|openssl|gpg|7z|rar|winscp|curl|wget|psexec|schtasks|forfiles|for|if|cd|pushd|type|plink|psftp|mysql|mysqldump)\b)'

# Une valeur qui n'en est jamais une : jeton de l'Agent ou variable sqlcmd, trou d'un message ({0}, %s), variable SSIS (@[User::x]), NULL.
$script:MotifJamaisSecret = '^(?:\$\([^)]*\)|\{\d+\}|\?|%[sdiuxX]|%\d+!\w+!|@\[[^\]]+\]|NULL|DEFAULT)$'
# Un nom de variable ou un repère qui annonce lui-même un mot de passe, sans chiffre : @password, {mdp}, :pwd.
$script:MotifNomDeVariable = '(?i)^[$@:{!%][a-z_]*(?:pass|pwd|mdp|secret|token|jeton|key|cl[ée])[a-z_]*[}!%]?$'
# Vrai si le dernier texte examiné par Hide-Commande porte une valeur laissée telle quelle, faute de savoir si c'est un secret.
$script:ValeurDouteuse = $false
# Vrai si ce texte est un lot où « !x! » est une variable.
$script:VariablesDifferees = $false

function Test-ValeurVariable {
    <#
       Dit si une valeur trouvée à la place d'un mot de passe est une variable, et non le mot de passe lui-même.
       Pourquoi : « $ecret2024 » est une variable dans PowerShell, hors des apostrophes ; dans une ligne de commande ou une chaîne
                  T-SQL, c'est un mot de passe. Pris pour une variable, il partait en clair sans être cité (audit 1.2, S5).
       -Ou      : où elle est écrite, donc quelles variables y vivent :
                    sql          contenu d'une chaîne T-SQL, ou entre apostrophes dans PowerShell : aucune
                    nu           hors des guillemets dans PowerShell : $x, @x
                    interpole    entre guillemets dans PowerShell, T-SQL compris : $x
                    ligne        ligne de commande de Windows, T-SQL qu'elle porte compris : %x%, et !x! si le lot l'a demandé
                    commentaire  commentaire T-SQL : @x, le paramètre d'une ancienne instruction
       Dans le doute, un nom qui annonce un mot de passe (@password) est laissé, et l'étape sera citée « à relire ».
    #>
    param([string]$Valeur, [string]$Ou)
    if ($Valeur -match $script:MotifJamaisSecret) { return $true }
    if ('nu', 'interpole' -contains $Ou -and $Valeur -match '^\$\{?[\w:.]+\}?$') { return $true }
    if ('nu', 'commentaire' -contains $Ou -and $Valeur -match '^@[A-Za-z_]\w*$') {
        # Dans un commentaire, « @dm1n2024 » peut aussi être le mot de passe lui-même.
        if ($Ou -eq 'commentaire' -and $Valeur -match '\d' -and $Valeur.Length -ge 7) { $script:ValeurDouteuse = $true }
        return $true
    }
    if ('sql', 'commentaire' -notcontains $Ou -and $Valeur -match '^(?:%[^%\s]+%|%~?\d|%%~?\w)$') { return $true }
    if ($Ou -eq 'ligne' -and $script:VariablesDifferees -and $Valeur -match '^!\w+!$') { return $true }
    if ($Valeur -notmatch $script:MotifNomDeVariable) { return $false }
    $script:ValeurDouteuse = $true
    return $true
}

function Test-EstSql {
    <# Dit si un texte trouvé entre guillemets ou apostrophes est du T-SQL plutôt qu'une ligne de commande. #>
    param([AllowEmptyString()][string]$Texte)
    $t = [regex]::Replace($Texte, '"[^"]*"', ' ')
    return (
        $script:MotifDebutSql.IsMatch($t) -or
        ($script:MotifOrdreSql.IsMatch(' ' + $t) -and -not $script:MotifDebutCommande.IsMatch($Texte))
    )
}

# Chaînes et commentaires d'un script PowerShell, dans l'ordre où il les lit.
$script:ChainesPowerShell = New-Object System.Text.RegularExpressions.Regex (
    '@"\r?\n[\s\S]*?\r?\n"@|@''\r?\n[\s\S]*?\r?\n''@|"(?:[^"`]|`[\s\S]|"")*"|''(?:[^'']|'''')*''|#[^\r\n]*'),
([System.Text.RegularExpressions.RegexOptions]::None),
([timespan]::FromSeconds(20))

function Get-ContextePowerShell {
    <#
       Dit où se trouve une position d'un script PowerShell : « sql » entre apostrophes, où rien n'est remplacé ; « interpole » entre
       guillemets ; « nu » ailleurs.
       Pourquoi : dans 'Server=x;Password=$ecret2024;...', « $ecret2024 » est le mot de passe lui-même (vu au banc).
       -Avant   : le caractère juste avant la valeur. Il suffit quand powershell.exe est lancé par une ligne de commande, dont les
                  guillemets entourent tout.
    #>
    param([string]$Texte, [int]$Position, [string]$Avant, [bool]$Script)
    if ($Avant -eq "'") { return 'sql' }
    if ($Script) {
        foreach ($m in $script:ChainesPowerShell.Matches($Texte)) {
            if ($m.Index -gt $Position) { break }
            if ($m.Index + $m.Length -le $Position -or $m.Value.StartsWith('#')) { continue }
            return $(if ($m.Value.StartsWith("'") -or $m.Value.StartsWith("@'")) { 'sql' } else { 'interpole' })
        }
    }
    return $(if ($Avant -eq '"') { 'interpole' } else { 'nu' })
}

function Test-VariableVide {
    <#
       Dit si une variable PowerShell n'est remplie nulle part dans ce texte.
       Pourquoi : « -Password $ecret2024 » est alors peut-être le mot de passe, écrit sans apostrophes. L'étape est à relire.
    #>
    param([string]$Variable, [string]$Texte)
    $m = [regex]::Match($Variable, '^\$\{?(\w+)\}?$')
    if (-not $m.Success) { return $false }
    return ($Texte -notmatch ('(?i)\$\{?(?:\w+:)?' + $m.Groups[1].Value + '\}?\s*(?:[=,)]|\+=|in\s)'))
}

function Hide-Sql {
    <#
       Masque les mots de passe d'un T-SQL qui sera rejoué. Le texte est découpé en mots : seuls le contenu d'une
       chaîne et un commentaire peuvent changer. Une chaîne entre guillemets compte aussi : l'Agent joue les étapes avec
       QUOTED_IDENTIFIER coupé, et les vieux travaux s'écrivent ainsi (3e relecture, N11).
       Pourquoi : « SET password = @p WHERE id = 3 » perdait son WHERE avec les règles larges (relecture, D1). Hors
                  d'une chaîne, une valeur nue est toujours du code : variable, colonne ou fonction.
       Échoue   : lève une erreur si un commentaire serait abîmé ; Hide-Commande la prend et n'écrit pas la
                  commande.
       -Ou      : les variables qui vivent dans ses chaînes (Test-ValeurVariable) : celles du programme qui porte ce T-SQL.
    #>
    param([AllowEmptyString()][string]$Texte, [int]$Profondeur = 0, [string]$Ou = 'sql')
    if (-not $Texte -or -not $script:RegexMotsSecrets.IsMatch($Texte)) { return $Texte }
    $s = New-Object System.Text.StringBuilder
    $gauche = New-Object System.Text.StringBuilder
    $precedente = ''
    $i = 0
    # Hachage de mot de passe : seul secret qui s'écrit sans apostrophes.
    $code = {
        param([string]$C)
        if (-not $C) { return }
        $x = [regex]::Replace($C, '(?i)(\bPASSWORD\s*=\s*0x)[0-9A-F]+', ('${1}' + $script:Marque))
        [void]$s.Append($x)
        [void]$gauche.Append($C)
    }
    foreach ($m in $script:JetonsSql.Matches($Texte)) {
        & $code $Texte.Substring($i, $m.Index - $i)
        $i = $m.Index + $m.Length
        $v = $m.Value
        if ($m.Groups['c'].Success) {
            # Commentaire : ses bornes doivent rester en place, sans quoi la suite de l'instruction changerait de sens.
            $fin = $(if ($v.Length -ge 4 -and $v.EndsWith('*/')) { '*/' } else { '' })
            $dedans = $v.Substring(2, $v.Length - 2 - $fin.Length)
            $neuf = Hide-Ligne $dedans -Cite -Ou 'commentaire'
            if ([regex]::Matches($neuf, '\*/|/\*').Count -ne [regex]::Matches($dedans, '\*/|/\*').Count) {
                throw 'commentaire abîmé'
            }
            [void]$s.Append($v.Substring(0, 2)).Append($neuf).Append($fin)
            [void]$gauche.Append(' ')
            continue
        }
        $guillemet = [string]$v[0]
        # Un nom entre guillemets, « "mot de passe" = », reste du code. À la place d'un mot de passe, c'en est peut-être un : à relire.
        $nom = $guillemet -eq '"' -and $v -match '^"[\w ]*"?$' -and $v -notmatch '\d'
        if ($nom -and @($script:AvantSecretSql | Where-Object { $_.IsMatch($gauche.ToString()) }).Count) { $script:ValeurDouteuse = $true }
        if ($guillemet -eq '[' -or $nom) {
            & $code $v
            continue
        }
        $double = $guillemet + $guillemet
        $ferme = $(if ($v.Length -ge 2 -and $v.EndsWith($guillemet)) { $guillemet } else { '' })
        $dedans = $v.Substring(1, $v.Length - 1 - $ferme.Length).Replace($double, $guillemet)
        $neuf = $dedans
        if ($dedans -and $script:RegexMotsSecrets.IsMatch($Texte)) {
            $g = $gauche.ToString()
            if ($g.Length -gt 1500) { $g = $g.Substring($g.Length - 1500) }
            $secret = $script:ChaineNommeSecret.IsMatch($precedente) -and $script:AvantValeurNommee.IsMatch($g)
            foreach ($r in $script:AvantSecretSql) {
                if ($secret) { break }
                $secret = $r.IsMatch($g)
            }
            if ($secret) {
                if ($dedans.Trim() -and -not (Test-ValeurVariable $dedans $Ou)) { $neuf = $script:Marque }
            }
            elseif ((Test-EstSql $dedans) -and $Profondeur -lt 6) { $neuf = Hide-Sql $dedans ($Profondeur + 1) $Ou }
            else { $neuf = Hide-Ligne $dedans -Cite }
        }
        [void]$s.Append($guillemet).Append($neuf.Replace($guillemet, $double)).Append($ferme)
        [void]$gauche.Append("'§'")
        $precedente = $dedans
    }
    & $code $Texte.Substring($i)
    return $s.ToString()
}

function Hide-Ligne {
    <#
       Masque les mots de passe d'une ligne de commande, d'une chaîne de connexion ou d'un script PowerShell qui
       sera rejoué. Mêmes règles que Hide-Secret, mais chaque valeur est bornée : une valeur nue s'arrête à la
       première espace, sauf dans une chaîne de connexion entre guillemets. Du T-SQL entre guillemets est confié à
       Hide-Sql.
       -Cite       : le texte est lui-même le contenu d'une chaîne.
       -PowerShell : « $x = valeur » est du code, pas une valeur écrite.
       -Ou         : les variables qui vivent hors de PowerShell (Test-ValeurVariable).
    #>
    param([AllowEmptyString()][string]$Texte, [switch]$Cite, [switch]$PowerShell, [string]$Ou = 'ligne')
    if (-not $Texte -or -not $script:RegexMotsSecrets.IsMatch($Texte)) { return $Texte }
    $o = [string][char]0xE000
    $f = [string][char]0xE001
    if ($Texte.Contains($o) -or $Texte.Contains($f)) { throw 'caractère réservé' }
    $cotes = New-Object System.Collections.Generic.List[string]
    $delai = [timespan]::FromSeconds(20)
    $sans = [System.Text.RegularExpressions.RegexOptions]::None
    $motifs = @('"(?:[^"\r\n]|"")*"')
    if ($PowerShell) {
        $motifs = @(
            '@"\r?\n[\s\S]*?\r?\n"@', '@''\r?\n[\s\S]*?\r?\n''@', '"(?:[^"`]|`[\s\S]|"")*"', '''(?:[^'']|'''')*'''
        )
    }
    $t = $Texte
    # powershell.exe lancé par une ligne de commande : ses variables sont celles de PowerShell.
    $motifPowerShell = '(?i)\b(?:powershell|pwsh)(?:\.exe)?\b'
    foreach ($p in $motifs) {
        $t = [regex]::Replace(
            $t,
            $p,
            [System.Text.RegularExpressions.MatchEvaluator] {
                param($m)
                $n = $(if ($m.Value.StartsWith('@')) { 2 } else { 1 })
                $d = $m.Value.Substring($n, $m.Value.Length - 2 * $n)
                if ($d.Contains($o) -or -not (Test-EstSql $d)) { return $m.Value }
                $simple = $m.Value.EndsWith("'") -or $m.Value.EndsWith("'@")
                $porteur = $(
                    if ($simple) { 'sql' }
                    elseif ($PowerShell -or $t.Substring(0, $m.Index) -match $motifPowerShell) { 'interpole' }
                    else { $Ou }
                )
                $simple = ($n -eq 1 -and $simple)
                if ($simple) { $d = $d.Replace("''", "'") }
                $d = Hide-Sql $d 1 $porteur
                if ($simple) { $d = $d.Replace("'", "''") }
                $cotes.Add($m.Value.Substring(0, $n) + $d + $m.Value.Substring($m.Value.Length - $n))
                return ($o + ($cotes.Count - 1) + $f)
            },
            $sans,
            $delai
        )
    }
    foreach ($r in $script:ReglesMasquage) {
        if ($r.Ligne -and $PowerShell) { continue }
        $t = $r.Motif.Replace(
            $t,
            [System.Text.RegularExpressions.MatchEvaluator] {
                param($m)
                $v = $m.Value
                if ($m.Result($r.Par) -ceq $v) { return $v }
                # Le masque prend ici un signe à part : un mot de passe qui commence ou finit par une étoile lui ressemblerait, et y
                # laisserait la sienne (relecture 1.6).
                $res = $m.Result($r.Par.Replace($script:Masque, [string][char]0xE002))
                $i = 0
                while ($i -lt $v.Length -and $i -lt $res.Length -and $v[$i] -ceq $res[$i]) { $i++ }
                $j = 0
                while ($j -lt $v.Length - $i -and
                    $j -lt $res.Length - $i -and
                    $v[$v.Length - 1 - $j] -ceq $res[$res.Length - 1 - $j]) { $j++ }
                # Une règle ne passe jamais à la ligne suivante pour y prendre sa valeur.
                if ($v.Substring(0, $i) -match '[\r\n]\s*$') { return $v }
                $piece = $v.Substring($i, $v.Length - $i - $j)
                $reste = ''
                $debut = $m.Index + $i
                # Guillemets et échappements autour de la valeur : gardés tels quels.
                $tete = [regex]::Match($piece, '^[\\`^"'']+').Value
                $piece = $piece.Substring($tete.Length)
                $queue = [regex]::Match($piece, '[\\`^"'']+$').Value
                $piece = $piece.Substring(0, $piece.Length - $queue.Length)
                $avant = $(if ($tete) { $tete[-1] } elseif ($debut -gt 0) { $t[$debut - 1] } else { [char]0 })
                $finPiece = $debut + $tete.Length + $piece.Length
                $apres = $(
                    if ($queue) { $queue[0] } elseif ($finPiece -lt $t.Length) { $t[$finPiece] } else { [char]0 }
                )
                $bornee = (
                    ('"', "'" -contains [string]$avant -and $avant -eq $apres) -or
                    ($avant -eq '>' -and $apres -eq '<') -or
                    ($Cite -and $debut -eq 0 -and $finPiece -eq $t.Length)
                )
                if (-not $bornee -and -not $r.Entier) {
                    $g = $t.Substring(0, $m.Index)
                    $cle = $g.TrimEnd()
                    $ligne = $g.Substring($g.LastIndexOf("`n") + 1)
                    # Une étape SSIS échappe ses guillemets, "\"Data Source=S;Password=x;\"" : on compte aussi sans ceux-là (relecture 1.4, A).
                    # Dans cette seule forme : un chemin comme "E:\Depot\" finit aussi par ces deux signes.
                    $dansGuillemets = ($Cite -or ($ligne.Length - $ligne.Replace('"', '').Length) % 2 -eq 1 -or
                        ($ligne.Contains('"\"') -and [regex]::Matches($ligne, '(?<!\\)"').Count % 2 -eq 1))
                    $connexion = (
                        $dansGuillemets -and
                        (($Cite -and -not $cle) -or ($cle -and ';', '"', "'" -contains [string]$cle[-1]))
                    )
                    if (-not $connexion) {
                        # « ; » sépare deux ordres dans du PowerShell, même lancé par une étape CmdExec. Ailleurs, il est de la valeur.
                        $code = $PowerShell -or $t.Substring(0, $debut) -match $motifPowerShell
                        $k = $piece.IndexOfAny([char[]]$(if ($code) { " `t`r`n&|<>;" } else { " `t`r`n&|<>" }))
                        if ($k -ge 0) {
                            $reste = $piece.Substring($k) + $queue
                            $queue = ''
                            $piece = $piece.Substring(0, $k)
                        }
                        # PowerShell : « $x = valeur » et « Cle = valeur » sont du code, pas une valeur écrite.
                        if ($PowerShell -and
                            $v.Substring(0, $i) -match '=\s*$' -and
                            (
                                ($cle -and '$', '.' -contains [string]$g[-1]) -or
                                $v.Substring(0, $i) -match '\s=\s*$|=\s+$|^\$'
                            )) { return $v }
                    }
                }
                $vivent = $Ou
                if ($PowerShell -or $t.Substring(0, $debut) -match $motifPowerShell) {
                    $vivent = Get-ContextePowerShell $t $debut ([string]$avant) ([bool]$PowerShell)
                    if ($vivent -ne 'sql' -and (Test-VariableVide $piece $t)) { $script:ValeurDouteuse = $true }
                }
                if (-not $piece -or
                    (Test-ValeurVariable $piece $vivent) -or
                    $piece.Contains($script:Masque) -or
                    $piece.Contains($script:Marque) -or
                    $piece.Contains($o)) { return $v }
                return ($v.Substring(0, $i) + $tete + $script:Marque + $queue + $reste + $v.Substring($v.Length - $j))
            }
        )
    }
    for ($n = $cotes.Count - 1; $n -ge 0; $n--) { $t = $t.Replace($o + $n + $f, $cotes[$n]) }
    return $t
}

function Hide-Commande {
    <#
       Masque les mots de passe d'une étape selon son sous-système. C'est la seule porte par où passe un texte qui
       sera rejoué.
       Rend     : le texte, masqué au besoin, ou $null s'il n'a pas pu être examiné jusqu'au bout. L'élément est
                  alors cité « à la main » : il n'est ni écrit, ni rejoué.
       Pourquoi : le résultat est prouvé avant d'être rendu. Hors des trous, il doit être l'original, dans l'ordre.
    #>
    param([AllowNull()][AllowEmptyString()][string]$Texte, [string]$SousSysteme = 'TSQL')
    $script:ValeurDouteuse = $false
    if ([string]::IsNullOrEmpty($Texte) -or -not $script:RegexMotsSecrets.IsMatch($Texte)) { return $Texte }
    $script:VariablesDifferees = $Texte -match '(?i)enabledelayedexpansion|\bcmd(?:\.exe)?\b[^\r\n]{0,80}?/v'
    try {
        $t = $(
            if ($SousSysteme -eq 'TSQL') { Hide-Sql $Texte }
            elseif ($SousSysteme -eq 'PowerShell') { Hide-Ligne $Texte -PowerShell }
            else { Hide-Ligne $Texte }
        )
        if ($t -ceq $Texte) { return $Texte }
        # Preuve : chaque trou tient sur une ligne et reste court ; tout le reste est l'original, dans l'ordre.
        $morceaux = @($t -split [regex]::Escape($script:Marque) | ForEach-Object { [regex]::Escape($_) })
        $preuve = New-Object System.Text.RegularExpressions.Regex ('\A' + ($morceaux -join '[^\r\n]{1,400}?') + '\z'),
        ([System.Text.RegularExpressions.RegexOptions]::None), ([timespan]::FromSeconds(20))
        if (-not $preuve.IsMatch($Texte)) { return $null }
        return $t
    }
    catch { return $null }
}

# Ce qui laisse penser qu'une commande porte un compte ou une clé. Les options d'un programme, puis ftp, les clés et jetons par nom.
$script:MotifCompteCite = New-Object System.Text.RegularExpressions.Regex (
    ('(?i)(?:(?<=^|[\s"''(])(?:--?|/)(?:u|uid|user|username|usr|login|compte)(?:[ \t]*[:=][ \t]*|[ \t]+)(?![-/])["'']?[^\s"'']|' +
        '\bftp(?:\.exe)?["'']?\s[^\r\n]*-s:|\bAuthorization\b|\brunas\b[^\r\n]*/user:|' +
        '\bsp_OA(?:Method|SetProperty)\b[^;]*(?:user|pass|login|auth|key|token)|' +
        '[@$]\w*(?:cl[ée]|key|token|jeton|auth)\w*\s*(?:(?:AS\s+)?n?(?:var)?char\s*\([^)]*\)\s*)?=\s*N?["''][^"''\s]{6,}["'']|' +
        '''[\w .-]{0,60}(?:password|passwd|pwd|mdp|mot[ _-]?de[ _-]?passe|secret|token|api[ _-]?key)'')'),
    [System.Text.RegularExpressions.RegexOptions]::None, [timespan]::FromSeconds(10)
)
# Un mot de passe pris ailleurs : variable, jeton, invite, compte Windows. La commande n'en porte alors pas.
$script:MotifSecretAilleurs = New-Object System.Text.RegularExpressions.Regex (
    ('(?i)(?<=^|[\s"''(])(?:--?|/)(?:p|pw|pass|pwd|password)(?:[ \t]*[:=][ \t]*|[ \t]*)["'']?(?:%\w+%|!\w+!|\$|@)|' +
        '(?<=^|\s)-E(?=\s|$)|\bGet-Credential\b|\bGet-Secret\b|\bcmdkey\b'),
    [System.Text.RegularExpressions.RegexOptions]::None, [timespan]::FromSeconds(10)
)

# Un nom qui annonce un secret, suivi d'une valeur entre guillemets, après le masquage : ce qu'aucune règle n'a reconnu.
$script:MotifNomEtValeur = New-Object System.Text.RegularExpressions.Regex (
    ('(?i)(?:password|passwd|passphrase|pwd|mdp|mot_?de_?passe|secret|token|jeton|(?:api|access|account|shared|storage|priv(?:ate|[ée]e?))[ _-]?key|' +
        '(?<![a-z])(?:pass|pw)(?![a-z]))[\w.-]{0,30}["''\]]?\s*(?:=>?|:|,)\s*N?(?:"(?<v>[^"\r\n]{3,200})"|''(?<v>[^''\r\n]{3,200})'')'),
    [System.Text.RegularExpressions.RegexOptions]::None, [timespan]::FromSeconds(10)
)

# Une valeur qui a tout d'un mot de passe : huit caractères au moins, avec minuscule, majuscule, chiffre et signe. Entre guillemets ou
# apostrophes dans du code ; nue dans une ligne de commande. Un chemin, une adresse ou une variable n'en sont pas.
$script:MotifRessembleSecret = @{
    Citee = '(?<q>["''])(?=[^"'']*[a-z])(?=[^"'']*[A-Z])(?=[^"'']*\d)(?=[^"'']*[!#$^&*?+=@])(?![^"'']*@[\w-]+\.)[^\s"''\\/:%<>()\[\]{},;]{8,64}\k<q>'
    Nue = '(?<=[ \t])(?![-/@%$])(?=\S*[a-z])(?=\S*[A-Z])(?=\S*\d)(?=\S*[!#^*?+])[^\s"''\\/:%<>()\[\]{},;=@]{8,64}(?=\s|$)'
}

# Colonnes d'un INSERT, puis la première ligne de valeurs.
$script:MotifColonneSecrete = New-Object System.Text.RegularExpressions.Regex (
    '(?i)\bINSERT\s+(?:INTO\s+)?[\w\[\].#" ]{1,300}\((?<c>[^()]{1,4000})\)\s*(?:VALUES\s*\(|SELECT\s)(?<v>[^;)]{1,4000})',
    [System.Text.RegularExpressions.RegexOptions]::None, [timespan]::FromSeconds(10)
)

# Ce qui suit la marque et pourrait être la fin du même mot de passe, Abc;Wxyz12 ou Abc&Wxyz12 : un signe puis autre chose que
# « nom = », une fin ou un guillemet ; et sur une ligne SET, quoi que ce soit (relecture 1.4, A).
$script:MotifSuiteMarque = New-Object System.Text.RegularExpressions.Regex (
    ('(?im)@M(?:[;,](?!\s|\z|["''\\;,)]|[$@]?[a-z][\w .]{0,40}=)|&(?!\s|\z|["''&]|(?:quot|apos|amp|lt|gt);|\w{1,60}=)|\|(?!\s|\z|["''|])|' +
        '<(?![\s/]|\z)|>(?!\s|\z)|[`^\\]?["'']{1,4}[a-z0-9]|[a-z0-9])|' +
        '^[ \t]*@?set[ \t]+"?[^\r\n=]{1,80}=[^\r\n]*?@M(?!["'']?[ \t]*(?:[\r\n&|)]|\z))').Replace('@M', $script:Marque),
    [System.Text.RegularExpressions.RegexOptions]::None, [timespan]::FromSeconds(10)
)

# Ce que les règles n'ont pas pris, et qu'il faut citer (relecture 1.5) : une option entre guillemets puis sa valeur, "--password" "x" ; un
# compte curl, "-u" "bob:x" ; une option qui finit par « pass », -storepass x ; une valeur coupée avant le guillemet,
# "/password:MOT_DE_PASSE_A_SAISIR suite".
$script:MotifOptionRestante = New-Object System.Text.RegularExpressions.Regex (
    ('(?:["''](?i:(?:--?|/)[\w-]*(?:password|passwd|passphrase|pwd|pass|mdp|secret|token|key))["'']\s*,?\s*["'']?(?!@M)(?![-/$%@(\s"'']|\z)|' +
        '(?i:(?<=^|[\s"''(])--?[\w-]{1,30}pass(?:\s+|[:=])|\bsigntool(?:\.exe)?\b[^\r\n]{0,1000}?\s/p\s+)["'']?(?!@M)(?![-/$%(\s"'']|\z)|' +
        '(?i:\bcurl(?:\.exe)?\b)[^\r\n]{0,2000}?(?:(?<![-\w])-[a-zA-Z]{0,8}u|--(?:proxy-)?user)["'']?[\s=]*["'']?[^\s:"''/\\$%]+:(?!@M|//)[^\s"''$%]|' +
        '["''](?:--?|/)[\w-]+[:=]@M[ \t]+[^"''\r\n]+["''])').Replace('@M', $script:Marque),
    [System.Text.RegularExpressions.RegexOptions]::None, [timespan]::FromSeconds(10)
)
# Programmes qui veulent leur mot de passe collé à l'option, -pX ou -hpX : l'option qui reste, où que soit le nom du programme.
$script:MotifProgrammeColle = '(?i)\b(?:7z[ar]?|(?:un|win)?rar|mysql\w*)(?:\.exe)?\b'
$script:MotifOptionCollee = ('(?<=^|[\s"''(,=])-h?p(?!' + $script:Marque + '|(?:ath|assthru|attern|rocess|roperty|arent|ort|rofile|id)(?=[\s:"'')]|\z))[^\s"''$%:=(,;)]')

# Formes où aucun mot n'annonce le mot de passe : courriel par CDO, lecteur réseau d'un script, en-tête Basic, options entre guillemets,
# WinSCP, ADO, outils Oracle, ftp, db2 ; puis la fin d'un mot de passe à espace dans une chaîne de connexion (audit et relecture 1.6).
$script:MotifFormeCitee = New-Object System.Text.RegularExpressions.Regex (
    ('(?i)\bsendpassword\b(?![^\r\n]{0,80}@M)|\bMapNetworkDrive\b(?:[^,\r\n]*,){4}\s*["''](?!@M|["''])|' +
        '\bGetBytes\s*\(\s*["''][^"'':\r\n]{1,60}:(?!@M)[^"''\r\n]+["'']|["'']--?(?:P|pw)["'']\s*[, ]\s*["''](?!@M|[-/$%"''])|' +
        '\bopen\s+["'']?[^\s"''/:@]+:(?!@M|//)[^\s"''@]+@|\.Open\s*\(?\s*"[^"\r\n]*"\s*,\s*"[^"\r\n]+"\s*,\s*"(?!@M|")|' +
        '\b(?:sqlplus|sqlldr|expdp|impdp|exp|imp|rman)(?:\.exe)?\b[^\r\n]{0,1000}?[\s=\\"'']\w+/\\?["'']?(?!@M)[^\s"''/\\@]+\\?["'']?@|' +
        '\becho\s+user\s+\S+\s+(?!@M)\S[^\r\n]*\bftp\b|\bdb2\b[^\r\n]*\busing\s+(?!@M)\S|' +
        ';[ \t]*(?:password|pwd)[ \t]*=[ \t]*@M[ \t]+[^;"''\r\n]{1,60}[;"'']').Replace('@M', $script:Marque),
    [System.Text.RegularExpressions.RegexOptions]::None, [timespan]::FromSeconds(10)
)
# Hors de PowerShell, un signe en tête n'annonce pas une variable : --passphrase $ecret, pass:(x.
$script:MotifSigneEnTete = ('(?i)(?:(?<![\w-])--?(?:passphrase|storepass|keypass)\s+["'']?|\bpass:|["''](?:--?|/)(?:password|pwd)[:=])(?!' +
    $script:Marque + ')[$(*/@<-]')

# Une variable donnée comme mot de passe : -Password $p, -P %P%, '-P ' + @p. Puis l'endroit où la même étape écrit sa valeur ; {0} : son nom.
$script:MotifVariableSecrete = New-Object System.Text.RegularExpressions.Regex (
    ('(?i)(?:(?<=^|[\s"''(,])(?:--?|/)(?:p|pw|pass|pwd|password|passwd|passphrase|mdp|secret|token|key)["'']?(?:[ \t]*[:=,][ \t]*|[ \t]+|(?=[$%!@]))|' +
        '\bConvertTo-SecureString\s+(?:-String\s+)?|\bNetworkCredential\b[^\r\n;]{0,200}?,\s*|(?:password|pwd|secret)\w*\s*=\s*N?)' +
        '["'']?\s*(?:\+\s*)?["'']?(?:\$\{?(?:env:|script:|global:)?(?<n>\w+)|[%!](?<n>\w+)[%!]|@(?<n>\w+))'),
    [System.Text.RegularExpressions.RegexOptions]::None, [timespan]::FromSeconds(10)
)
$script:ValeurDeVariable = ('(?im)(?:\$\{{?(?:env:|script:|global:)?{0}\}}?\s*=\s*(?:\[\w+\]\s*)?|@{0}\b[^;=\r\n]{{0,60}}=\s*N?)' +
    '(?:''(?!@M|[a-z]:\\|\\\\|\d+'')[^''\r\n]{{3,}}''|"(?!@M|[a-z]:\\|\\\\|\d+")[^"$\r\n]{{3,}}")|' +
    '(?:^|[&|(])[ \t]*@?set[ \t]+"?{0}=(?!@M|[%!"\s]|[a-z]:\\|\\\\|\d+[ \t]*(?:[\r\n&|"]|\z))[^\r\n&|"]{{3,}}').Replace('@M', $script:Marque)

function Test-VariableEcrite {
    <#
       Dit si une étape donne une variable comme mot de passe et écrit elle-même sa valeur, sous un nom qui n'annonce rien :
       $p = 'x'; Invoke-Sqlcmd -Username sa -Password $p.
       Pourquoi : la commande semble prendre le mot de passe ailleurs, alors qu'il est à la ligne d'avant (audit de la 1.6).
       Un chemin ou un nombre n'en est pas un.
    #>
    param([string]$Texte)
    foreach ($m in $script:MotifVariableSecrete.Matches($Texte)) {
        if ([regex]::IsMatch($Texte, ($script:ValeurDeVariable -f [regex]::Escape($m.Groups['n'].Value)))) { return $true }
    }
    return $false
}

function Test-ValeurRestante {
    <#
       Dit si, une fois une étape masquée, il y reste une valeur qui pourrait être un mot de passe : prise pour une variable sans
       certitude, ou écrite entre guillemets derrière un nom qui annonce un secret.
    #>
    param([AllowNull()][AllowEmptyString()][string]$Texte, [string]$SousSysteme = 'TSQL')
    if ([string]::IsNullOrEmpty($Texte)) { return $false }
    try {
        $masque = Hide-Commande $Texte $SousSysteme
        if ($script:ValeurDouteuse -or $script:MotifSuiteMarque.IsMatch([string]$masque)) { return $true }
        if ($script:MotifOptionRestante.IsMatch([string]$masque) -or $script:MotifFormeCitee.IsMatch([string]$masque)) { return $true }
        if ($SousSysteme -ne 'PowerShell' -and [regex]::IsMatch([string]$masque, $script:MotifSigneEnTete)) { return $true }
        if (Test-VariableEcrite ([string]$masque)) { return $true }
        if ([regex]::IsMatch([string]$masque, $script:MotifProgrammeColle) -and [regex]::IsMatch([string]$masque, $script:MotifOptionCollee)) {
            return $true
        }
        # La règle large, celle de l'écran, y voit encore un secret : quelqu'un doit la lire (vérification de la 1.2, rang 2).
        if (Test-Secret ([string]$masque).Replace($script:Marque, $script:Masque)) { return $true }
        foreach ($m in $script:MotifNomEtValeur.Matches([string]$masque)) {
            $v = $m.Groups['v'].Value
            if (-not $v.Contains($script:Marque) -and $v -notmatch $script:MotifJamaisSecret -and $v -notmatch '^\s*[$@%]') { return $true }
        }
        if ($SousSysteme -eq 'PowerShell' -or $Texte -match '(?i)\b(?:powershell|pwsh)(?:\.exe)?\b') {
            foreach ($m in [regex]::Matches($Texte, '(?i)(?<=^|\s)-\w*(?:pass|pwd|mdp|secret|token|key)\w*(?:\s+|:|=)(?<v>\$\{?\w+\}?)(?![\w.:(\[])')) {
                if (Test-VariableVide $m.Groups['v'].Value $Texte) { return $true }
            }
        }
        # INSERT INTO t (Login, Mdp) VALUES ('bob', 'x') : le nom est dans la liste des colonnes, la valeur ailleurs.
        foreach ($m in $script:MotifColonneSecrete.Matches([string]$masque)) {
            if ($script:NomSecret.IsMatch($m.Groups['c'].Value) -and $m.Groups['v'].Value -match "N?'[^']{3,}'") { return $true }
        }
        return $false
    }
    catch { return $true }
}

function Test-CommandeARelire {
    <#
       Dit si une étape où aucun mot de passe n'a été reconnu cite pourtant un compte, une clé ou un jeton, ou porte une valeur qui
       ressemble à un mot de passe : quelqu'un doit la lire.
       Pourquoi : aucune liste de formes n'est complète (EXEC dbo.Envoyer 'bob', 'x'). C'est le filet sous les règles de
                  02-Masquage-Regles.ps1 (relecture 1.1, AUD-3).
       Dans le doute, oui : une étape relue pour rien coûte une minute.
    #>
    param([AllowNull()][AllowEmptyString()][string]$Texte, [string]$SousSysteme = 'TSQL')
    if ([string]::IsNullOrEmpty($Texte)) { return $false }
    if (Test-ValeurRestante $Texte $SousSysteme) { return $true }
    try {
        # En T-SQL, « --user » ouvre un commentaire, sauf dans une chaîne, où se trouvent les commandes de xp_cmdshell. Le signe du
        # commentaire est retiré, son texte reste, sur sa propre ligne : un ancien appel y est souvent gardé.
        $t = $Texte
        if ($SousSysteme -eq 'TSQL') {
            $t = $script:JetonsSql.Replace($Texte, [System.Text.RegularExpressions.MatchEvaluator] {
                    param($j)
                    if ($j.Groups['c'].Success) { "`n" + ($j.Value -replace '^(?:--+|/\*+)', '') + "`n" } else { $j.Value }
                })
        }
        $code = 'TSQL', 'PowerShell' -contains $SousSysteme
        if ([regex]::IsMatch($t, $script:MotifRessembleSecret[$(if ($code) { 'Citee' } else { 'Nue' })])) { return $true }
        # Ligne par ligne : un « sqlcmd -E » ailleurs dans l'étape ne dit rien de ce compte-ci (vérification de la 1.2, rang 8).
        foreach ($l in ($t -split '\r\n|\r|\n')) {
            if ($script:MotifCompteCite.IsMatch($l) -and -not $script:MotifSecretAilleurs.IsMatch($l)) { return $true }
        }
        # Un mot de passe de paquet qui commence comme une option n'est pas masqué : /DECRYPT -Abc.
        if ([regex]::IsMatch($t, '(?i)(?:/FILE|/SQL|/DTS|/ISSERVER|\bdtexec)\b[^\r\n]{0,2000}?\s[/-]de(?:crypt)?\s+[/-]\S')) { return $true }
        # Un appel d'objet OLE s'écrit souvent sur plusieurs lignes.
        return [regex]::IsMatch($t, '(?i)\bsp_OA(?:Method|SetProperty)\b[^;]*(?:user|pass|login|auth|key|token)')
    }
    catch { return $true }
}

function Get-ResumeCommande {
    <#
       Comme Get-ResumeTexte, pour un texte rejoué : le masquage précis laisse voir tout ce qui change autour du mot
       de passe.
    #>
    param([AllowNull()]$Texte, [string]$SousSysteme = 'TSQL')
    if ($null -eq $Texte) { return '(absent)' }
    $t = Hide-Commande ([string]$Texte) $SousSysteme
    if ($null -eq $t) { return '(trop complexe à examiner)' }
    return ('{0} caractère(s), {1}' -f $t.Length, (Get-EmpreinteTexte $t).Substring(0, 32))
}

function Test-ValeurClaire {
    <# Dit si une valeur nommée comme un secret peut en être un. Dans le doute, oui. #>
    param([AllowEmptyString()][string]$Valeur)
    $v = [System.Net.WebUtility]::HtmlDecode($Valeur).Trim().Trim('"').Trim()
    return -not $script:ValeurSansSecret.IsMatch($v)
}
#endregion 03-Masquage-Commandes

#region 04-Connexion
<#
    04-Connexion.ps1 : Connexion à SQL Server et requêtes.

    Le client est celui de Windows (System.Data.SqlClient) : aucun module à installer.

    Chargé par 00-Charger.ps1. Ce fichier ne fait rien seul.
#>

function Test-ServeurLocal {
    <#
       Dit si un nom de serveur désigne la machine qui exécute le script (., localhost, (local), son nom...).
       Pourquoi : np:\\SRV2\pipe\sql\query désigne SRV2. Pris pour la machine locale, il aurait ouvert une liaison non chiffrée
                  (audit de sécurité, AUD-16).
    #>
    param([AllowEmptyString()][string]$Serveur)
    $h = [regex]::Replace(([string]$Serveur).Trim(), '^(?i)(tcp|np|lpc|admin):', '')
    if ($h.StartsWith('\\')) { $h = $h.Substring(2) }
    $h = ($h -split '[\\,]')[0].Trim()
    return [bool](@('', '.', '(local)', 'localhost', '127.0.0.1', '::1', '(localdb)', $env:COMPUTERNAME) -contains $h)
}

function Open-Connexion {
    <#
       Ouvre une connexion à SQL Server et la rend.
       Pourquoi : liaison chiffrée et certificat vérifié dès que le serveur est une autre machine. Sur la machine
                  elle-même, rien ne passe par le réseau : le chiffrement n'est pas exigé.
       Lit      : rien. Fixe pour sa session un délai de verrou de 15 s et la priorité la plus basse en cas
                  d'interblocage : c'est ce script qui cède, jamais la production. Et une coupure doit se voir : sans
                  cela, Windows se reconnecterait en silence, et la session perdrait son verrou et ses correspondances.
       Échoue   : serveur injoignable, compte refusé, certificat inconnu, chiffrement strict. Le message dit quoi
                  faire.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Serveur,
        [string]$Base = 'msdb',
        [System.Management.Automation.PSCredential]$Identifiant,
        [switch]$AccepterCertificat,
        [string]$Application = 'Migration-MSDB'
    )
    $b = New-Object System.Data.SqlClient.SqlConnectionStringBuilder
    $b['Data Source'] = $Serveur
    $b['Initial Catalog'] = $Base
    $b['Pooling'] = $false
    $b['Connect Timeout'] = 20
    $b['ConnectRetryCount'] = 0
    $b['Application Name'] = $Application
    $b['Integrated Security'] = (-not $Identifiant)
    if (-not (Test-ServeurLocal $Serveur) -or $AccepterCertificat -or $Identifiant) {
        $b['Encrypt'] = $true
        $b['TrustServerCertificate'] = [bool]$AccepterCertificat
    }
    $cn = New-Object System.Data.SqlClient.SqlConnection $b.ConnectionString
    if ($Identifiant) {
        $s = $Identifiant.Password.Copy()
        $s.MakeReadOnly()
        $cn.Credential = New-Object System.Data.SqlClient.SqlCredential ($Identifiant.UserName, $s)
    }
    try { $cn.Open() }
    catch {
        # Toute la chaîne d'erreurs est regardée : la plus profonde, celle de Windows, ne dit pas pourquoi (3e relecture, R17).
        $textes = @()
        for ($e = $_.Exception; $e; $e = $e.InnerException) { $textes += [string]$e.Message }
        $sql = Get-ErreurSql $_
        $m = $(if ($sql) { ConvertTo-Affichage $sql.Message } else { Get-MessageErreur $_ })
        $tout = $textes -join ' '
        if ($tout -match '(?i)strict|TDS 8|pre-login|handshake|négociation') {
            $m += (' Si cette instance impose le chiffrement strict (Force Strict Encryption), ' +
                'le client livré avec Windows PowerShell 5.1 ne sait pas s''y connecter : le lever le temps de la ' +
                'migration.')
        }
        if ($tout -match '(?i)certificat') {
            $m += (' Installer sur ce serveur un certificat reconnu, ou accepter le sien en connaissance de cause avec ' +
                '-AccepterCertificat.')
        }
        throw ('Connexion à {0} impossible : {1}' -f $Serveur, $m)
    }
    $c = $cn.CreateCommand()
    $c.CommandText = 'SET LOCK_TIMEOUT 15000; SET DEADLOCK_PRIORITY LOW; SET NOCOUNT ON;'
    [void]$c.ExecuteNonQuery()
    $c.Dispose()
    return $cn
}

function Invoke-Requete {
    <#
       Exécute une requête et rend ses lignes sous forme d'objets ; NULL devient $null.
       -Valeurs : paramètres SQL. Un nom venu du serveur passe par là, jamais collé dans le texte de la requête.
       Échoue   : lève l'erreur de SQL Server ; l'appelant décide.
    #>
    param(
        [Parameter(Mandatory = $true)]$Connexion,
        [Parameter(Mandatory = $true)][string]$Sql,
        [hashtable]$Valeurs = @{},
        [int]$Delai = 300
    )
    $cmd = $Connexion.CreateCommand()
    $cmd.CommandText = $Sql
    $cmd.CommandTimeout = $Delai
    foreach ($k in $Valeurs.Keys) {
        $v = $Valeurs[$k]
        if ($v -is [byte[]]) { $p = $cmd.Parameters.Add('@' + $k, [System.Data.SqlDbType]::VarBinary, -1) }
        elseif ($v -is [int]) { $p = $cmd.Parameters.Add('@' + $k, [System.Data.SqlDbType]::Int) }
        else { $p = $cmd.Parameters.Add('@' + $k, [System.Data.SqlDbType]::NVarChar, -1) }
        if ($null -eq $v) { $p.Value = [System.DBNull]::Value } else { $p.Value = $v }
    }
    $r = $null
    try {
        $r = $cmd.ExecuteReader()
        while ($r.Read()) {
            $o = [ordered]@{}
            for ($i = 0; $i -lt $r.FieldCount; $i++) {
                $nom = $r.GetName($i)
                if (-not $nom) { $nom = "colonne$i" }
                if ($r.IsDBNull($i)) { $o[$nom] = $null } else { $o[$nom] = $r.GetValue($i) }
            }
            [pscustomobject]$o
        }
    }
    finally {
        if ($r) { $r.Close() }
        $cmd.Dispose()
    }
}

function Get-Scalaire {
    <# Rend la première colonne de la première ligne d'une requête, ou $null s'il n'y en a pas. #>
    param($Connexion, [string]$Sql, [hashtable]$Valeurs = @{})
    $l = @(Invoke-Requete -Connexion $Connexion -Sql $Sql -Valeurs $Valeurs)
    if ($l.Count) { return @($l[0].PSObject.Properties)[0].Value }
    return $null
}

function Get-InfosServeur {
    <#
       Rend l'identité du serveur : nom, version, édition, classement, dossiers par défaut, heure, et le droit de
       celui qui lance.
       Lit      : SERVERPROPERTY et sys.databases. Rien dans les tables de msdb.
    #>
    param([Parameter(Mandatory = $true)]$Connexion)
    $p = { param($Nom, $Type = 'nvarchar(128)') 'CONVERT({0}, SERVERPROPERTY(''{1}''))' -f $Type, $Nom }
    $sql = (
        'SELECT {0} AS serveur, {1} AS machine, @@SERVERNAME AS nom_interne, ISNULL({2}, N''MSSQLSERVER'') AS instance,
            {3} AS version, CONVERT(int, PARSENAME({3}, 4)) AS majeure, {4} AS edition, {5} AS collation_serveur,
            ISNULL(IS_SRVROLEMEMBER(N''sysadmin''), 0) AS administrateur, SUSER_SNAME() AS moi,
            (SELECT CONVERT(varchar(36), d.service_broker_guid)
                FROM sys.databases AS d WHERE d.database_id = DB_ID()) AS identifiant,
            (SELECT d.compatibility_level FROM sys.databases AS d WHERE d.database_id = DB_ID()) AS compatibilite,
            {6} AS dossier_donnees, {7} AS dossier_journaux, CONVERT(varchar(40), SYSDATETIMEOFFSET(), 126) AS heure;' -f
            (& $p 'ServerName'), (& $p 'MachineName'), (& $p 'InstanceName'), (& $p 'ProductVersion'), (& $p 'Edition'),
            (& $p 'Collation'), (& $p 'InstanceDefaultDataPath' 'nvarchar(512)'),
            (& $p 'InstanceDefaultLogPath' 'nvarchar(512)')
    )
    return @(Invoke-Requete -Connexion $Connexion -Sql $sql)[0]
}

function Get-ErreurSql {
    <# Rend l'exception SQL Server cachée sous une erreur PowerShell, ou $null si l'erreur vient d'ailleurs. #>
    param([Parameter(Mandatory = $true)]$Erreur)
    $e = $Erreur
    if ($Erreur -is [System.Management.Automation.ErrorRecord]) { $e = $Erreur.Exception }
    while ($e.InnerException -and $e -isnot [System.Data.SqlClient.SqlException]) { $e = $e.InnerException }
    if ($e -is [System.Data.SqlClient.SqlException]) { return $e }
    return $null
}

function Test-ConnexionVive {
    <#
       Dit si la connexion répond encore.
       Pourquoi : après une coupure, on ne sait pas si SQL Server a validé le dernier élément. Il ne faut alors ni le noter
                  « échec » (le retour en arrière l'oublierait), ni continuer.
    #>
    param($Connexion)
    if ([string]$Connexion.State -ne 'Open') { return $false }
    try { return ([int](Get-Scalaire $Connexion 'SELECT 1 AS n;') -eq 1) } catch { return $false }
}
#endregion 04-Connexion

#region 05-Lecture-Sure
<#
    05-Lecture-Sure.ps1 : Lire msdb sans exécuter le code d'un autre.

    Un propriétaire de msdb peut remplacer une table de Microsoft par une vue, ou lui ajouter une colonne calculée.
    La lire exécuterait alors son code, avec les droits de l'administrateur qui migre (audit de sécurité, A6).
    Chaque table est donc vérifiée par le seul catalogue avant d'être lue. Aucune vue ni procédure de msdb n'est
    appelée sur l'ancien serveur.

    Chargé par 00-Charger.ps1. Ce fichier ne fait rien seul.
#>

# Toutes les tables que Microsoft livre dans msdb, relevées dans des msdb 2016, 2022 et 2025. Une table d'historique remplacée
# par une vue piégerait l'administrateur qui la lirait dans la copie (relecture, D5). Sept d'entre elles ont des colonnes
# calculées d'origine (instmsdb.sql) ; leur nombre est noté, une de plus est suspecte.
$script:TablesMsdb = @'
MSdbms MSdbms_datatype MSdbms_datatype_mapping MSdbms_map autoadmin_managed_databases autoadmin_master_switch
autoadmin_system_flags autoadmin_task_agent_metadata autoadmin_task_agents backupfile backupfilegroup
backupmediafamily backupmediaset backupset cdc_jobs dm_hadr_automatic_seeding_history external_libraries_installed
log_shipping_monitor_alert log_shipping_monitor_error_detail log_shipping_monitor_history_detail
log_shipping_monitor_primary log_shipping_monitor_secondary log_shipping_primaries log_shipping_primary_backupserver
log_shipping_primary_databases log_shipping_primary_secondaries log_shipping_secondaries log_shipping_secondary
log_shipping_secondary_databases logmarkhistory msdb_version restorefile restorefilegroup restorehistory
smart_backup_files sqlagent_info suspect_pages sysalerts syscachedcredentials syscategories
syscollector_blobs_internal syscollector_collection_items_internal syscollector_collection_sets_internal
syscollector_collector_types_internal syscollector_config_store_internal syscollector_execution_log_internal
syscollector_execution_stats_internal syscollector_tsql_query_collector sysdac_history_internal
sysdac_instances_internal sysdbmaintplan_databases sysdbmaintplan_history sysdbmaintplan_jobs sysdbmaintplans
sysdownloadlist sysjobactivity sysjobhistory sysjobs sysjobschedules sysjobservers sysjobsteps sysjobstepslogs
sysmail_account sysmail_attachments sysmail_attachments_transfer sysmail_configuration sysmail_log sysmail_mailitems
sysmail_principalprofile sysmail_profile sysmail_profileaccount sysmail_query_transfer sysmail_send_retries
sysmail_server sysmail_servertype sysmaintplan_log sysmaintplan_logdetail sysmaintplan_subplans
sysmanagement_shared_registered_servers_internal sysmanagement_shared_server_groups_internal sysnotifications
sysoperators sysoriginatingservers syspolicy_conditions_internal syspolicy_configuration_internal
syspolicy_execution_internal syspolicy_facet_events syspolicy_management_facets syspolicy_object_sets_internal
syspolicy_policies_internal syspolicy_policy_categories_internal syspolicy_policy_category_subscriptions_internal
syspolicy_policy_execution_history_details_internal syspolicy_policy_execution_history_internal
syspolicy_system_health_state_internal syspolicy_target_set_levels_internal syspolicy_target_sets_internal sysproxies
sysproxylogin sysproxysubsystem sysschedules syssessions sysssislog sysssispackagefolders sysssispackages
syssubsystems systargetservergroupmembers systargetservergroups systargetservers systaskids
sysutility_mi_configuration_internal sysutility_mi_cpu_stage_internal sysutility_mi_dac_execution_statistics_internal
sysutility_mi_session_statistics_internal sysutility_mi_smo_objects_to_collect_internal
sysutility_mi_smo_properties_to_collect_internal sysutility_mi_smo_stage_internal sysutility_mi_volumes_stage_internal
sysutility_ucp_aggregated_dac_health_internal sysutility_ucp_aggregated_mi_health_internal
sysutility_ucp_computer_cpu_health_internal sysutility_ucp_computers_stub sysutility_ucp_configuration_internal
sysutility_ucp_cpu_utilization_stub sysutility_ucp_dac_file_space_health_internal sysutility_ucp_dac_health_internal
sysutility_ucp_dacs_stub sysutility_ucp_databases_stub sysutility_ucp_datafiles_stub sysutility_ucp_filegroups_stub
sysutility_ucp_filegroups_with_policy_violations_internal sysutility_ucp_health_policies_internal
sysutility_ucp_logfiles_stub sysutility_ucp_managed_instances_internal sysutility_ucp_mi_database_health_internal
sysutility_ucp_mi_file_space_health_internal sysutility_ucp_mi_health_internal
sysutility_ucp_mi_volume_space_health_internal sysutility_ucp_policy_check_conditions_internal
sysutility_ucp_policy_target_conditions_internal sysutility_ucp_policy_violations_internal
sysutility_ucp_processing_state_internal sysutility_ucp_smo_servers_stub sysutility_ucp_snapshot_partitions_internal
sysutility_ucp_space_utilization_stub sysutility_ucp_supported_object_types_internal sysutility_ucp_volumes_stub
MSdistributiondbs MSdistpublishers MSdistributor MSagent_profiles MSagent_parameters MSagentparameterlist
MSreplmonthresholdmetrics sysreplicationalerts
dbm_monitor_alerts dbm_monitor_data
'@ -split '\s+' | Where-Object { $_ }

$script:CalculeesOrigine = @{
    'sysdbmaintplan_history' = 1
    'sysdac_history_internal' = 3
    'sysutility_mi_configuration_internal' = 1
    'sysutility_mi_volumes_stage_internal' = 3
    'sysutility_mi_cpu_stage_internal' = 5
    'sysutility_mi_smo_stage_internal' = 2
    'sysutility_ucp_processing_state_internal' = 1
}

# Lecture complète, comparaison, fichiers
$script:TablesLues = @(
    'sysjobs', 'sysjobsteps', 'sysjobservers', 'sysjobschedules', 'sysschedules', 'syscategories', 'sysoperators',
    'sysalerts', 'sysnotifications', 'sysproxies', 'sysproxylogin', 'sysproxysubsystem', 'syssubsystems',
    'sysmail_account', 'sysmail_server', 'sysmail_profile', 'sysmail_profileaccount', 'sysmail_principalprofile',
    'sysmail_configuration', 'sysssispackages', 'sysssispackagefolders', 'sysmaintplan_subplans', 'sysdbmaintplans',
    'syspolicy_configuration_internal', 'syspolicy_policy_categories_internal', 'syspolicy_conditions_internal',
    'syspolicy_management_facets', 'syspolicy_target_set_levels_internal', 'syspolicy_target_sets_internal',
    'syspolicy_object_sets_internal', 'syspolicy_policies_internal',
    'syspolicy_policy_category_subscriptions_internal', 'sysmanagement_shared_server_groups_internal',
    'sysmanagement_shared_registered_servers_internal', 'syscollector_config_store_internal',
    'syscollector_collection_sets_internal', 'syscollector_collection_items_internal',
    'syscollector_collector_types_internal', 'log_shipping_monitor_secondary',
    'log_shipping_primary_databases', 'log_shipping_primary_secondaries', 'log_shipping_monitor_primary', 'cdc_jobs',
    'log_shipping_secondary', 'log_shipping_secondary_databases', 'systargetservers', 'systargetservergroups',
    'systargetservergroupmembers', 'sysdac_instances_internal', 'suspect_pages'
)

# Noms que RESTORE, la mise à niveau, la réplication et CDC lisent avec les droits d'un sysadmin. Un objet piégé qui en porte
# un s'exécuterait sur le NOUVEAU serveur pendant la restauration (prouvé par un essai sur un vrai serveur). Liste de
# noms réservés. msdb ne se publie pas et CDC ne s'y active pas : aucun de ces noms n'y a sa place
# (aucun trouvé dans des msdb 2016, 2022 et 2025). Tout objet qui en porte un est donc suspect, quelle que soit sa forme.
$script:NomsReplication = @(
    'MSreplication_subscriptions', 'MSreplication_objects', 'MSsubscription_agents', 'MSsubscription_properties',
    'MSsnapshot_history', 'MSsnapshotdeliveryprogress', 'MSlogreader_history', 'MSdistribution_history',
    'MSrepl_commands', 'MSrepl_transactions', 'MSrepl_errors', 'MSreplication_monitordata', 'MSrepl_identity_range',
    'MSpub_identity_range', 'MSsub_identity_range', 'MSpeer_lsns', 'MSpeer_request', 'MSpeer_response',
    'MSmerge_contents', 'MSmerge_genhistory', 'MSmerge_tombstone', 'MSmerge_history', 'MSmerge_replinfo',
    'MSmerge_identity_range', 'MSmerge_altsyncpartners', 'MSmerge_partition_groups',
    'MSmerge_current_partition_mappings', 'sysarticles', 'sysarticlecolumns', 'sysarticleupdates', 'syssubscriptions',
    'syspublications', 'systranschemas', 'sysschemaarticles', 'sysextendedarticlesview', 'sysreplservers',
    'sysmergearticles', 'sysmergepublications', 'sysmergesubscriptions', 'sysmergesubscriptions_tmp_name',
    'sysmergeschemaarticles', 'sysmergeschemachange', 'sysmergesubsetfilters', 'sysmergepartitioninfo'
)

$script:ChampsLibres = @(
    'description', 'vercomments', 'help_text', 'help_link', 'message', 'email_address', 'pager_address',
    'netsend_address', 'display_name', 'replyto_address'
)

$script:GenresTables = [ordered]@{
    'sysalerts' = 'alerte'
    'sysjobs' = 'travail'
    'sysmaintplan_subplans' = 'sous-plan de maintenance'
    'sysssispackages' = 'paquet SSIS'
    'sysmail_account' = 'compte de courriel'
    'sysmail_profile' = 'profil de courriel'
    'syspolicy_policies_internal' = 'stratégie'
    'syspolicy_conditions_internal' = 'condition'
    'sysmanagement_shared_registered_servers_internal' = 'serveur central'
    'sysmanagement_shared_server_groups_internal' = 'groupe de serveurs centraux'
    'syscollector_collection_sets_internal' = 'ensemble de collecte'
    'sysproxies' = 'proxy'
    'sysoperators' = 'opérateur'
}

# Cette version de SQL Server connaît-elle les filtres de sécurité ? Ils sont arrivés avec 2016.
$script:CompterFiltres = '
    SELECT COUNT(*) FROM sys.all_objects WHERE name = N''security_predicates'' AND schema_id = SCHEMA_ID(N''sys'');'

function Get-TableFalsifiee {
    <#
       Rend les tables de msdb qui ne sont plus celles de Microsoft : remplacées par une vue ou un synonyme, munies
       d'une colonne calculée, ou couvertes par un filtre de sécurité.
       Lit      : le seul catalogue (sys.all_objects, sys.all_columns, sys.security_predicates). Jamais la table
                  elle-même.
       Pourquoi : lire une telle table exécuterait le code d'un autre, avec les droits de l'administrateur qui
                  migre.
       -Douteuses : rend au contraire les vraies tables qui ont seulement perdu la marque « livrée par Microsoft ».
                    Les lire n'exécute rien : elles sont signalées, pas refusées.
       Une table absente de cette version de SQL Server n'est pas une anomalie.
    #>
    param([Parameter(Mandatory = $true)]$Connexion, [Parameter(Mandatory = $true)][string[]]$Tables, [switch]$Douteuses)
    $noms = @($Tables | Where-Object { $_ -match '^\w+$' } | Sort-Object -Unique)
    if ($noms.Count -eq 0) { return }
    $filtres = '0'
    if ([int](Get-Scalaire $Connexion $script:CompterFiltres) -gt 0) {
        $filtres = '(SELECT COUNT(*) FROM sys.security_predicates AS p WHERE p.target_object_id = o.object_id)'
    }
    $liste = ($noms | ForEach-Object { "N'" + $_ + "'" }) -join ', '
    $sql = "
        SELECT o.name, RTRIM(o.type) AS genre, o.is_ms_shipped AS livre,
            (SELECT COUNT(*) FROM sys.all_columns AS c WHERE c.object_id = o.object_id
            AND (c.is_computed = 1 OR c.system_type_id = 240)) AS calculees, $filtres AS filtres
        FROM sys.all_objects AS o
        WHERE o.schema_id = 1 AND o.name IN ($liste);"
    foreach ($t in @(Invoke-Requete -Connexion $Connexion -Sql $sql)) {
        $quoi = @()
        if ($t.genre -ne 'U') { $quoi += ('ce n''est plus une table (genre {0})' -f $t.genre) }
        if ([int]$t.calculees -gt [int]$script:CalculeesOrigine[[string]$t.name]) {
            $quoi += 'une colonne calculée y a été ajoutée'
        }
        if ([int]$t.filtres -gt 0) { $quoi += 'un filtre de sécurité y a été posé' }
        if ($Douteuses) {
            if (-not $quoi.Count -and -not $t.livre) {
                [pscustomobject]@{ Nom = [string]$t.name; Quoi = 'elle n''est plus marquée « livrée par Microsoft »' }
            }
            continue
        }
        if ($quoi.Count) { [pscustomobject]@{ Nom = [string]$t.name; Quoi = ($quoi -join ', ') } }
    }
}

function Get-FauxObjetSysteme {
    <#
       Rend les objets de msdb qui portent un nom réservé à la réplication ou à la capture de données (CDC).
       Lit      : le seul catalogue. Aucun de ces objets n'est jamais lu.
       Pourquoi : RESTORE les lirait sur le nouveau serveur avec les droits d'un sysadmin. Le piège voyagerait avec
                  la copie.
    #>
    param([Parameter(Mandatory = $true)]$Connexion)
    $liste = ($script:NomsReplication | ForEach-Object { "N'" + $_ + "'" }) -join ', '
    foreach ($o in @(
            Invoke-Requete -Connexion $Connexion -Sql "
                SELECT SCHEMA_NAME(o.schema_id) AS schema_nom, o.name AS nom, o.type_desc AS genre
                FROM sys.objects AS o
                WHERE o.schema_id = SCHEMA_ID(N'cdc') OR OBJECT_SCHEMA_NAME(o.parent_object_id) = N'cdc'
                    OR o.name IN ($liste)
                ORDER BY o.schema_id, o.name;"
        )) {
        [pscustomobject]@{
            Nom = ('{0}.{1}' -f $o.schema_nom, $o.nom)
            Quoi = ('nom réservé à la réplication ou à CDC, qui n''ont rien à faire dans msdb (genre {0})' -f $o.genre)
        }
    }
}

function Read-Msdb {
    <#
       Seul chemin de lecture des tables de msdb. Vérifie d'abord, par le catalogue, chaque table citée (dbo.nom),
       puis lit.
       Écrit    : un point « à refaire » pour chaque mot de passe trouvé dans un champ libre (description,
                  adresse...), qu'il masque.
       Échoue   : une table n'est plus celle de Microsoft. Rien n'est lu, et l'erreur la nomme.
       -SiPresente : table absente de cette version, ne rien rendre au lieu d'échouer.
    #>
    param(
        [Parameter(Mandatory = $true)]$Connexion,
        [Parameter(Mandatory = $true)][string]$Sql,
        [switch]$SiPresente,
        [hashtable]$Valeurs = @{}
    )
    $tables = @(
        [regex]::Matches($Sql, '(?i)\bdbo\.(\w+)') | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique
    )
    $fausses = @(Get-TableFalsifiee -Connexion $Connexion -Tables $tables)
    if ($fausses.Count) {
        throw (
            'Table de msdb modifiée, non lue : {0}.' -f
                (($fausses | ForEach-Object { '« {0} » ({1})' -f $_.Nom, $_.Quoi }) -join ' ; ')
        )
    }
    if ($SiPresente) {
        foreach ($t in $tables) {
            if ($null -eq (Get-Scalaire $Connexion 'SELECT OBJECT_ID(@t);' @{ t = ('dbo.' + $t) })) { return }
        }
    }
    # Champs libres : un mot de passe noté dans une description ne sort ni dans les .sql, ni dans l'inventaire (relecture, D9).
    # Masqués ici, sur l'ancien serveur comme sur le nouveau, ils restent comparables.
    foreach ($l in @(Invoke-Requete -Connexion $Connexion -Sql $Sql -Valeurs $Valeurs)) {
        if ($null -eq $l) { continue }
        foreach ($c in $script:ChampsLibres) {
            $p = $l.PSObject.Properties[$c]
            if ($null -eq $p -or $p.Value -isnot [string] -or -not $p.Value) { continue }
            $neuf = Hide-Secret $p.Value
            if ($neuf -ceq $p.Value) { continue }
            $p.Value = $neuf
            Add-LigneMasquee $l $c $tables
        }
        $l
    }
}

# Lignes où un champ libre a été masqué. Citées à la fin de la lecture, par Add-PointsMasques.
$script:LignesMasquees = New-Object System.Collections.Generic.List[object]

function Add-LigneMasquee {
    <# Retient qu'un champ libre d'une ligne de msdb portait un mot de passe, avec le meilleur nom connu à cet instant. #>
    param($Ligne, [string]$Champ, [string[]]$Tables)
    $qui = $Ligne.PSObject.Properties['name']
    if ($null -eq $qui) { $qui = $Ligne.PSObject.Properties['nom'] }
    $genre = 'champ libre'
    foreach ($k in $script:GenresTables.Keys) {
        if ($Tables -contains $k) {
            $genre = $script:GenresTables[$k]
            break
        }
    }
    $nom = $(if ($qui) { [string]$qui.Value } else { $Tables[0] })
    $script:LignesMasquees.Add([pscustomobject]@{ Ligne = $Ligne; Champ = $Champ; Genre = $genre; Nom = $nom })
}

function Set-NomMasque {
    <#
       Donne à une ligne masquée le nom complet de son élément, quand il ne se réduit pas au nom de la ligne : chemin d'un paquet
       SSIS, groupe d'un serveur central.
       Pourquoi : ce qui a été changé doit être cité sous le nom que porte l'élément partout ailleurs (vu au banc).
    #>
    param($Ligne, [string]$Nom)
    foreach ($x in $script:LignesMasquees) {
        if ([object]::ReferenceEquals($x.Ligne, $Ligne)) { $x.Nom = $Nom }
    }
}

function Add-PointsMasques {
    <# Cite chaque élément dont un champ libre a été masqué, une seule fois même si sa table a été lue deux fois. #>
    $vus = @{}
    foreach ($x in $script:LignesMasquees) {
        $cle = '{0}|{1}|{2}' -f $x.Genre, $x.Nom, $x.Champ
        if ($vus.ContainsKey($cle)) { continue }
        $vus[$cle] = $true
        Add-Point 2 $x.Genre $x.Nom (
            'Un mot de passe est écrit dans un champ libre ({0}). Il est remplacé par {1}.' -f $x.Champ, $script:Masque
        ) 'Ne pas l''y remettre : le garder dans un coffre, puis le changer.'
    }
}
#endregion 05-Lecture-Sure

#region 06-Ecriture-Lots
<#
    06-Ecriture-Lots.ps1 : Écrire du T-SQL sans qu'un nom devienne du code.

    Un « lot » recrée un élément entier, dans sa transaction. Un texte venu du serveur n'y entre que par
    Get-TexteLot ou par QUOTENAME : aucune ligne du fichier produit ne peut valoir GO, :r, !! ni contenir $( ; aucun
    nom n'est écrit dans un commentaire.

    Chargé par 00-Charger.ps1. Ce fichier ne fait rien seul.
#>

function New-Lot {
    <# Rend un lot T-SQL vide : ses déclarations, son corps, et le nombre de variables déjà prises. #>
    return [pscustomobject]@{
        Declarations = (New-Object System.Collections.Generic.List[string])
        Corps = (New-Object System.Collections.Generic.List[string])
        N = 0
    }
}

$script:MotifMorceaux = New-Object System.Text.RegularExpressions.Regex (
    '(?:[^\x00-\x08\x0A-\x1F\x7F-\x9F\u2028\u2029\uFEFF\uD800-\uDFFF]|[\uD800-\uDBFF][\uDC00-\uDFFF]){1,1000}|[\s\S]'
)

function Get-Morceaux {
    <#
       Découpe un texte en littéraux T-SQL d'une seule ligne. Fins de ligne et caractères de commande deviennent
       NCHAR(n) ; « $( » est coupé en deux.
       Pourquoi : aucune ligne du fichier produit ne peut alors être lue comme GO, :r, !! ou $(jeton), ni par
                  sqlcmd, ni par SSMS. C'est ce qui empêche un nom d'élément de devenir du code.
    #>
    param([AllowEmptyString()][string]$Texte)
    foreach ($m in $script:MotifMorceaux.Matches($Texte)) {
        $v = $m.Value
        if ($v.Length -eq 1 -and $v -match '^[\x00-\x08\x0A-\x1F\x7F-\x9F\u2028\u2029\uFEFF\uD800-\uDFFF]$') {
            'NCHAR({0})' -f [int][char]$v
        }
        else { "N'" + $v.Replace("'", "''").Replace('$(', '$'' + N''(') + "'" }
    }
}

# Ce qui oblige à découper un texte. Sans rien de tel, un littéral suffit : c'est le cas de presque tous les noms.
$script:MotifParticulier = New-Object System.Text.RegularExpressions.Regex (
    '[\x00-\x08\x0A-\x1F\x7F-\x9F\u2028\u2029\uFEFF\uD800-\uDFFF]|\$\('
)

function Get-TexteLot {
    <#
       Rend un texte sous la forme voulue par un paramètre de procédure : un littéral s'il est simple, sinon une
       variable construite morceau par morceau et ajoutée aux déclarations du lot.
       Pourquoi : nvarchar(max) dès le premier morceau. Sans cela, SQL Server coupe à 4 000 caractères sans le dire.
    #>
    param([Parameter(Mandatory = $true)]$Lot, [AllowNull()]$Valeur, [string]$Type = 'nvarchar(max)')
    if ($null -eq $Valeur) { return 'NULL' }
    $t = [string]$Valeur
    if ($t.Length -eq 0) { return "N''" }
    if ($t.Length -le 1000 -and -not $script:MotifParticulier.IsMatch($t)) {
        return ("N'" + $t.Replace("'", "''") + "'")
    }
    $p = @(Get-Morceaux $t)
    if ($p.Count -eq 1 -and $p[0] -notmatch "' \+ N'" -and $p[0] -notlike 'NCHAR(*') { return $p[0] }
    $Lot.N++
    $v = '@t{0}' -f $Lot.N
    $Lot.Declarations.Add(('DECLARE {0} {1} = N'''';' -f $v, $Type))
    $s = New-Object System.Text.StringBuilder
    $ligne = 0
    [void]$s.Append(('SET {0} = {0}' -f $v))
    foreach ($x in $p) {
        [void]$s.Append(' + ').Append($x)
        if ($x -eq 'NCHAR(10)') {
            $ligne++
            if ($ligne % 40 -eq 0) { [void]$s.Append(";`r`n").Append(('SET {0} = {0}' -f $v)) }
            else { [void]$s.Append("`r`n   ") }
        }
        elseif ($x.Length -gt 900) { [void]$s.Append(";`r`n").Append(('SET {0} = {0}' -f $v)) }
    }
    $txt = $s.ToString()
    # Dernier SET vide (texte fini juste sur une coupure) : retiré.
    $txt = [regex]::Replace($txt, '\r\nSET (@t\d+) = \1\z', '')
    $txt = $txt.TrimEnd()
    if (-not $txt.EndsWith(';')) { $txt += ';' }
    $Lot.Declarations.Add($txt)
    return $v
}

function Get-OctetsLot {
    <#
       Rend un contenu binaire sous forme de variable varbinary(max), ajoutée par tranches de 32 Ko aux déclarations
       du lot.
       Pourquoi : un paquet SSIS de plusieurs mégaoctets ferait sinon une seule ligne qu'aucun éditeur n'ouvre.
    #>
    param([Parameter(Mandatory = $true)]$Lot, [AllowNull()]$Octets)
    if ($null -eq $Octets) { return 'NULL' }
    if ($Octets.Length -eq 0) { return '0x' }
    $Lot.N++
    $v = '@t{0}' -f $Lot.N
    $Lot.Declarations.Add(('DECLARE {0} varbinary(max) = 0x;' -f $v))
    for ($i = 0; $i -lt $Octets.Length; $i += 32768) {
        $Lot.Declarations.Add((
            'SET {0} = {0} + 0x{1};' -f
                $v, [BitConverter]::ToString($Octets, $i, [math]::Min(32768, $Octets.Length - $i)).Replace('-', '')
        ))
    }
    return $v
}

function Get-EntierLot {
    <# Rend un entier en T-SQL, ou NULL. Toujours sans séparateur de milliers, quelle que soit la langue de Windows. #>
    param([AllowNull()]$Valeur)
    if ($null -eq $Valeur) { return 'NULL' }
    return ([long]$Valeur).ToString([System.Globalization.CultureInfo]::InvariantCulture)
}

function Get-GuidLot {
    <#
       Rend un identifiant unique en T-SQL, ou NULL. Échoue si le texte n'en est pas un : rien d'autre ne peut
       passer.
    #>
    param([AllowNull()]$Valeur)
    if ($null -eq $Valeur) { return 'NULL' }
    return ("'" + ([guid]([string]$Valeur)).ToString().ToUpperInvariant() + "'")
}

function Get-HexaLot {
    <# Rend des octets en T-SQL (0x...), ou NULL. #>
    param([AllowNull()]$Octets)
    if ($null -eq $Octets) { return 'NULL' }
    return ('0x' + [BitConverter]::ToString([byte[]]$Octets).Replace('-', ''))
}

function Get-ExpressionTexte {
    <# Rend un texte sous forme d'une seule expression nvarchar(max), pour une valeur employée une seule fois. #>
    param([AllowEmptyString()][string]$Texte)
    return ('CAST(N'''' AS nvarchar(max)) + ' + (@(Get-Morceaux $Texte) -join ' + '))
}

function Get-VariableTexte {
    <#
       Comme Get-TexteLot, mais rend toujours une variable, jamais un littéral : sp_executesql n'accepte pas
       d'expression.
    #>
    param($Lot, [string]$Texte)
    $x = Get-TexteLot $Lot $Texte
    if ($x.StartsWith('@')) { return $x }
    $Lot.N++
    $v = '@t{0}' -f $Lot.N
    $Lot.Declarations.Add(('DECLARE {0} nvarchar(max) = {1};' -f $v, $x))
    return $v
}

function Add-OrdreDynamique {
    <#
       Ajoute au lot une instruction DDL assemblée sur le serveur, puis exécutée : CREATE, DROP, ALTER, REVOKE...
       -Debut   : début de l'instruction, écrit par ce script, jamais venu du serveur.
       -Suite   : morceaux déjà écrits en T-SQL, QUOTENAME(...) pour un nom.
       Pourquoi : ces instructions n'acceptent pas un nom en paramètre. QUOTENAME l'enferme entre crochets, ce qui l'empêche de
                  devenir du code.
    #>
    param($Lot, [string]$Debut, [string[]]$Suite)
    $Lot.Corps.Add((
            'DECLARE @sql nvarchar(max) = CAST(N''{0}'' AS nvarchar(max)) + {1};' -f $Debut, ($Suite -join ' + ')
        ))
    $Lot.Corps.Add('EXEC sys.sp_executesql @sql;')
}

function Add-Compte {
    <#
       Déclare dans le lot une variable qui porte un nom de compte (propriétaire, login, identité d'un credential),
       et rend son nom.
       Pourquoi : « sa » est désigné par son identifiant 0x01, car il a pu être renommé. Et CORRESPONDANCES.csv peut
                  remplacer un compte : l'import remplit alors la table temporaire #msdb_correspondances. Sans elle,
                  le lot garde le nom d'origine.
    #>
    param($Lot, [AllowNull()]$Nom, [AllowNull()]$Sid)
    $Lot.N++
    $v = '@compte{0}' -f $Lot.N
    if ($Sid -and $Sid.Length -eq 1 -and $Sid[0] -eq 1) {
        $Lot.Declarations.Add(('DECLARE {0} nvarchar(256) = SUSER_SNAME(0x01);' -f $v))
        return $v
    }
    $n = $Nom
    if ($null -eq $n) { $n = 'SID ' + (Get-HexaLot $Sid) }
    $x = Get-TexteLot $Lot $n 'nvarchar(256)'
    $Lot.Declarations.Add(('DECLARE {0} nvarchar(256) = {1};' -f $v, $x))
    $Lot.Declarations.Add((
        ('IF OBJECT_ID(N''tempdb..#msdb_correspondances'') IS NOT NULL SELECT {0} = c.nouveau FROM ' +
            '#msdb_correspondances AS c WHERE c.genre = N''compte'' AND c.ancien = {0};') -f
            $v
    ))
    return $v
}

function Add-Proprietaire {
    <#
       Comme Add-Compte, pour celui qui possédera un travail ou un horaire. Le lot échoue si ce compte est inconnu
       de la cible.
       Pourquoi : un propriétaire vide donnerait l'élément à celui qui importe, donc à un administrateur.
    #>
    param($Lot, [AllowNull()]$Nom, [AllowNull()]$Sid)
    $v = Add-Compte $Lot $Nom $Sid
    if (-not ($Sid -and $Sid.Length -eq 1 -and $Sid[0] -eq 1)) {
        $Lot.Declarations.Add((
            ('IF SUSER_SID({0}, 0) IS NULL AND {0} <> N''$'' + N''(SQLAgentAccount)'' THROW 50001, ' +
                'N''Propriétaire inconnu sur ce serveur : créer son login, ou donner un remplaçant dans ' +
                'CORRESPONDANCES.csv.'', 1;') -f
                $v
        ))
    }
    return $v
}

function Add-TexteAdaptable {
    <#
       Déclare un texte d'étape (commande, fichier de sortie, serveur) que CORRESPONDANCES.csv peut changer, et rend
       sa variable.
       Pourquoi : l'import calcule le texte final d'un seul tenant (Convert-Texte) ; le lot ne fait que le prendre,
                  s'il y en a un pour ce texte exact. Des REPLACE successifs relisaient ce qui venait d'être
                  remplacé : D: vers E:, puis E: vers F:, envoyait D: sur F: (relecture, D3).
       -LongueurMax : le lot échoue si le texte remplacé dépasse ce que msdb peut garder.
    #>
    param($Lot, [string]$Texte, [int]$LongueurMax = 0)
    $v = Get-TexteLot $Lot $Texte
    if (-not $v.StartsWith('@')) {
        $Lot.N++
        $x = '@t{0}' -f $Lot.N
        $Lot.Declarations.Add(('DECLARE {0} nvarchar(max) = {1};' -f $x, $v))
        $v = $x
    }
    $Lot.Declarations.Add((
        ('IF OBJECT_ID(N''tempdb..#msdb_correspondances'') IS NOT NULL SELECT {0} = c.nouveau FROM ' +
            '#msdb_correspondances AS c WHERE c.genre = N''commande'' AND DATALENGTH(c.ancien) = DATALENGTH({0}) ' +
            'AND c.ancien = {0} COLLATE Latin1_General_BIN2;') -f
            $v
    ))
    if ($LongueurMax) {
        $Lot.Declarations.Add((
            'IF LEN({0}) > {1} THROW 50005, N''Chemin trop long après remplacement.'', 1;' -f $v, $LongueurMax
        ))
    }
    return $v
}

function ConvertTo-TexteLot {
    <#
       Rend le T-SQL complet d'un lot : déclarations, puis corps, dans une transaction. Une erreur annule tout
       l'élément.
       -SansTransaction : pour les réglages, que certaines procédures de Microsoft refusent de poser dans une
                          transaction.
    #>
    param([Parameter(Mandatory = $true)]$Lot, [switch]$SansTransaction)
    $l = New-Object System.Collections.Generic.List[string]
    $l.Add('SET NOCOUNT ON; SET XACT_ABORT ON;')
    if ($SansTransaction) {
        $l.AddRange($Lot.Declarations)
        $l.AddRange($Lot.Corps)
        return ($l -join "`r`n")
    }
    $l.Add('BEGIN TRY')
    $l.Add('BEGIN TRANSACTION;')
    $l.AddRange($Lot.Declarations)
    $l.AddRange($Lot.Corps)
    $l.Add('COMMIT TRANSACTION;')
    $l.Add('END TRY')
    $l.Add('BEGIN CATCH')
    $l.Add('IF XACT_STATE() <> 0 ROLLBACK TRANSACTION;')
    $l.Add('THROW;')
    $l.Add('END CATCH;')
    return ($l -join "`r`n")
}

function New-LotReglage {
    <#
       Rend le lot qui pose un réglage à une valeur, ou $null si ce réglage n'a pas de procédure.
       Pourquoi : le même code sert à l'export (valeurs de l'ancien serveur) et au retour en arrière (valeurs
                  d'avant l'import). Le retour en arrière ne rejoue donc jamais un texte relu dans un fichier.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Type,
        [Parameter(Mandatory = $true)][string]$Nom,
        [Parameter(Mandatory = $true)]$P
    )
    $l = New-Lot
    switch ($Type) {
        'réglage du courriel' {
            $l.Corps.Add((
                'EXEC dbo.sysmail_configure_sp @parameter_name = {0}, @parameter_value = {1};' -f
                    (Get-TexteLot $l $Nom 'nvarchar(256)'), (Get-TexteLot $l $P['valeur'] 'nvarchar(256)')
            ))
        }
        'réglage des stratégies' {
            $l.Corps.Add((
                'EXEC dbo.sp_syspolicy_configure @name = {0}, @value = {1};' -f
                    (Get-TexteLot $l $Nom 'nvarchar(128)'), (Get-EntierLot $P['valeur'])
            ))
        }
        'réglage du collecteur' {
            $x = @{
                'MDWInstance' = @('sp_syscollector_set_warehouse_instance_name', '@instance_name')
                'MDWDatabase' = @('sp_syscollector_set_warehouse_database_name', '@database_name')
                'CacheDirectory' = @('sp_syscollector_set_cache_directory', '@cache_directory')
                'CacheWindow' = @('sp_syscollector_set_cache_window', '@cache_window')
            }[$Nom]
            if (-not $x) { return $null }
            $v = 'NULL'
            if ([string]$P['valeur'] -ne '') {
                $v = $(
                    if ($x[1] -eq '@cache_window') { Get-EntierLot $P['valeur'] }
                    else { Get-TexteLot $l $P['valeur'] 'nvarchar(255)' }
                )
            }
            $l.Corps.Add(('EXEC dbo.{0} {1} = {2};' -f $x[0], $x[1], $v))
        }
        'réglage de l''Agent' {
            $e = { param($c) Get-EntierLot $P[$c] }
            switch -Regex ($Nom) {
                '^jobhistory_max_rows' {
                    $l.Corps.Add((
                        'EXEC dbo.sp_set_sqlagent_properties @jobhistory_max_rows = {0}, @jobhistory_max_rows_per_job = {1};' -f
                            (& $e 'jobhistory_max_rows'), [math]::Max(1, [int]$P['jobhistory_max_rows_per_job'])
                    ))
                }
                '^cpu_poller_enabled' {
                    $l.Corps.Add((
                        ('EXEC dbo.sp_set_sqlagent_properties @cpu_poller_enabled = {0}, @idle_cpu_percent = {1}, ' +
                            '@idle_cpu_duration = {2};') -f
                            (& $e 'actif'), (& $e 'pourcentage'), (& $e 'secondes')
                    ))
                }
                '^(errorlogging_level|job_shutdown_timeout|login_timeout|sqlserver_restart|monitor_autostart|alert_replace_runtime_tokens)' {
                    $l.Corps.Add(('EXEC dbo.sp_set_sqlagent_properties @{0} = {1};' -f $Matches[1], (& $e 'valeur')))
                }
                '^DatabaseMailProfile' {
                    $l.Corps.Add((
                        'EXEC dbo.sp_set_sqlagent_properties @use_databasemail = {0}, @databasemail_profile = {1};' -f
                            (& $e 'actif'), (Get-TexteLot $l $P['profil'] 'nvarchar(128)')
                    ))
                }
                '^AlertFailSafeOperator' {
                    $o = Get-TexteLot $l $P['opérateur'] 'nvarchar(255)'
                    $l.Corps.Add((
                        'EXEC master.dbo.sp_MSsetalertinfo @failsafeoperator = {0}, @notificationmethod = {1};' -f
                            $o, (& $e 'méthode')
                    ))
                    # sp_MSsetalertinfo ne pose que le nom. L'Agent garde aussi les adresses de cet opérateur dans le registre,
                    # pour le prévenir même quand il ne lit plus msdb. sp_update_operator les y écrit, quand on lui donne
                    # l'opérateur de secours ; appelée avec son seul nom, elle ne change rien d'autre (instmsdb.sql, 19143-19273).
                    # Le nom exact est relu : elle réécrit celui qu'on lui donne, et « secours » renommerait votre « SECOURS » (banc, K1).
                    if ([string]$P['opérateur'] -ne '') {
                        $l.Corps.Add('DECLARE @secours nvarchar(128);')
                        $l.Corps.Add((
                            'SET @secours = ISNULL((SELECT TOP (1) o.name FROM dbo.sysoperators AS o WHERE o.name = {0}), {0});' -f $o
                        ))
                        $l.Corps.Add('EXEC dbo.sp_update_operator @name = @secours;')
                    }
                }
                default { return $null }
            }
        }
        default { return $null }
    }
    return $l
}
#endregion 06-Ecriture-Lots

#region 07-Inventaire
<#
    07-Inventaire.ps1 : La liste des éléments de msdb, et des gestes à faire.

    $script:Elements : tout ce qui a été trouvé. $script:Points : ce qui doit être dit à l'administrateur. L'export,
    l'import et la comparaison lisent msdb avec LE MÊME code, Read-Inventaire : une différence annoncée vient donc
    du serveur, pas de deux façons de lire.

    Chargé par 00-Charger.ps1. Ce fichier ne fait rien seul.
#>

# Inventaire
$script:Elements = New-Object System.Collections.Generic.List[object]
$script:Points = New-Object System.Collections.Generic.List[object]
$script:AvecScripts = $false
# Nom de l'instance lue en ce moment, MSSQLSERVER pour celle par défaut.
$script:InstanceLue = ''

# Fichiers .sql écrits au fil de la lecture, lot après lot : une msdb peut porter des centaines de mégaoctets de paquets
# SSIS, qu'il ne faut pas garder tous en mémoire. Sans dossier (essais hors serveur), le texte reste dans l'élément.
$script:DossierLots = ''
$script:TitresFamilles = @{}
$script:Ecrivains = @{}
$script:Reserves = @{}

function Write-LotFamille {
    <#
       Ajoute un lot au fichier .sql de sa famille, et rend son numéro et son empreinte. Un lot qui attend votre accord le dit : rejoué
       à la main, rien d'autre ne préviendrait.
       Écrit    : <famille>.sql dans le dossier d'export ; l'ouvre avec son en-tête au premier lot.
       Pourquoi : écrit au fil de la lecture. Une msdb peut porter des centaines de mégaoctets de paquets SSIS.
       Échoue   : disque plein, dossier devenu inaccessible.
    #>
    param([string]$Famille, [string]$Type, [string]$Texte, [string]$Mode = 'auto')
    if (-not $script:Ecrivains.ContainsKey($Famille)) {
        $f = New-Object System.IO.StreamWriter (
            (Join-Path $script:DossierLots ($Famille + '.sql')), $false, $script:Utf8Bom
        )
        foreach ($x in @(
                '/*'
                '    {0}' -f $script:TitresFamilles[$Famille]
                '    Produit par Export-Msdb {0}, le {1}.' -f $script:VersionMsdb, (Get-Date).ToString('dd/MM/yyyy HH:mm')
                '    Un lot par élément, dans une transaction ; le rejouer ne crée pas de doublon. Jouer les fichiers dans'
                '    l''ordre de leur numéro. Avec sqlcmd : -b -x -f 65001.'
                '    Joué à la main, ce fichier ne demande aucun accord : retirer d''abord chaque lot marqué ATTENTION dont vous'
                '    ne voulez pas. Il rend des droits forts, ouvre à tous, ou crée du code ajouté dans msdb.'
                '*/'
                'USE [msdb];'
            )) { $f.Write($x + "`r`n") }
        $script:Ecrivains[$Famille] = [pscustomobject]@{ Flux = $f; N = 0 }
    }
    $x = $script:Ecrivains[$Famille]
    $x.N++
    # Le genre et l'accord viennent de ce script, jamais du serveur : ce sont les seuls textes écrits en commentaire.
    $accord = $(if ($script:OptionsAccord.ContainsKey($Mode)) { '. ATTENTION : l''import demande ' + $script:OptionsAccord[$Mode] } else { '' })
    $t = ('-- Lot {0} : {1}{2}' -f $x.N, $Type, $accord) + "`r`n" + $Texte
    $x.Flux.Write("GO`r`n")
    $x.Flux.Write($t)
    $x.Flux.Write("`r`n")
    return [pscustomobject]@{ Lot = $x.N; Empreinte = (Get-EmpreinteTexte $t) }
}

function Close-LotsFamilles {
    <#
       Ferme les fichiers .sql ouverts et rend leurs noms, dans l'ordre où l'import les jouera.
       Pourquoi : tous sont fermés, même si l'un refuse. Sur un disque plein, un fichier resté ouvert lèverait une seconde
                  erreur à la sortie du script, et le code 2 serait perdu (vu au banc).
       Échoue   : disque plein. La première erreur est rendue, une fois tout fermé.
    #>
    $ouverts = $script:Ecrivains
    $script:Ecrivains = @{}
    $premiere = $null
    foreach ($k in @($ouverts.Keys | Sort-Object)) {
        try {
            try { $ouverts[$k].Flux.Write("GO`r`n") } finally { $ouverts[$k].Flux.Dispose() }
            $k + '.sql'
        }
        catch { if (-not $premiere) { $premiere = $_ } }
    }
    if ($premiere) { throw $premiere }
}

# Les catégories par défaut de Microsoft, par numéro. Leur nom est le même partout dans son script (instmsdb.sql 2025, lignes 1615 à 1624) ;
# s'il était traduit sur l'un des deux serveurs, chaque travail non rangé serait refusé : « la catégorie manque » (banc, K3).
$script:NomCategorieSql = ('CASE c.category_id WHEN 0 THEN N''[Uncategorized (Local)]'' WHEN 2 THEN N''[Uncategorized (Multi-Server)]'' ' +
    'WHEN 98 THEN N''[Uncategorized]'' WHEN 99 THEN N''[Uncategorized]'' ELSE c.name END')

# SQL Server Native Client, dans une connexion ou un OPENROWSET.
$script:MotifClientNatif = '(?i)\bSQLNCLI(?:1[01]|10)?\b|\bSQL (?:Server )?Native Client\b'
$script:PhraseClientNatif = 'Emploie SQL Server Native Client (SQLNCLI), que SQL Server 2022 et 2025 n''installent plus : sans lui, la ' +
    'connexion échoue.'

# Les noms sous lesquels l'ancien serveur peut être cité. Rempli par Read-Inventaire.
$script:NomsSource = @()

function Get-AncienNomCite {
    <# Rend le nom de l'ancien serveur que ce texte cite, en entier, ou ''. #>
    param([AllowNull()][AllowEmptyString()][string]$Texte)
    if (-not $Texte) { return '' }
    foreach ($s in $script:NomsSource) {
        if ([regex]::IsMatch($Texte, '(?i)(?<![\w-])' + [regex]::Escape($s) + '(?![\w-])')) { return $s }
    }
    return ''
}

function Add-PointAncienServeur {
    <#
       Cite un élément repris tel quel qui nomme l'ancien serveur.
       Pourquoi : CORRESPONDANCES.csv ne remplace un nom que dans les étapes des travaux. Ailleurs, l'élément continuerait de viser
                  l'ANCIEN serveur, et cesserait de marcher le jour où on l'éteint (audit fonctionnel, D51).
       -Quoi : ce qui le nomme, « Son texte », « Une de ses lignes »...
    #>
    param([string]$Type, [string]$Nom, [AllowNull()][AllowEmptyString()][string]$Texte, [string]$Quoi)
    $s = Get-AncienNomCite $Texte
    if (-not $s) { return }
    Add-Point 2 $Type $Nom (
        '{0} nomme l''ancien serveur, {1}. Repris tel quel : il viserait encore l''ancien, et ne marcherait plus une fois celui-ci éteint.' -f
            $Quoi, (ConvertTo-NomCite $s)
    ) 'Le corriger sur le nouveau serveur, sauf si celui-ci prend le même nom.'
}

function Get-CategorieLot {
    <#
       Rend le nom de catégorie à donner à SQL Server, ou $null pour la catégorie par défaut : ses procédures la prennent alors par son
       numéro, quel que soit son nom ici (instmsdb.sql 2025, lignes 14173, 18312 et 18968).
    #>
    param([AllowNull()][string]$Nom)
    if (-not $Nom -or '[Uncategorized (Local)]', '[Uncategorized]' -contains $Nom) { return $null }
    return $Nom
}

function Add-Element {
    <#
       Ajoute un élément à l'inventaire, et écrit son lot si l'on exporte.
       -Famille  : fichier .sql où va son lot ; vide si un autre élément le décrit déjà (une étape l'est par son
                   travail).
       -Mode     : « auto », ou l'accord à demander (voir $script:OptionsAccord), ou « manuel », jamais rejoué.
       -Besoins  : ce que la cible doit déjà avoir (login, base, proxy...). L'import le vérifie avant de jouer le
                   lot.
       -Parent   : élément dont celui-ci fait partie.
       -Origine  : ce qu'on garde sans le comparer (était-il actif ? chemins cités...).
       -Cles     : les morceaux de son nom, pour le retirer au retour en arrière.
       Cité     : un nom qui porte un mot de passe. Un nom ne se masque pas : l'élément ne serait plus le même.
    #>
    param(
        [string]$Type,
        [string]$Nom,
        $Proprietes,
        [string]$Famille = '',
        $Lot = $null,
        [object[]]$Besoins = @(),
        [string]$Mode = 'auto',
        [string]$Parent = '',
        [hashtable]$Origine = @{},
        [switch]$SansTransaction,
        [object[]]$Cles = @()
    )
    $texte = ''
    $n = 0
    $h = ''
    # Le nom d'une étape contient celui de son travail : ce dernier n'est cité qu'une fois.
    if ($script:AvecScripts -and (Test-Secret $Nom) -and -not ($Parent -and (Test-Secret $Parent))) {
        Add-Point 2 $Type $Nom (
            'Un mot de passe semble écrit dans son nom. Un nom ne se masque pas : il est en clair dans tout l''export.'
        ) 'Renommer cet élément sur l''ancien serveur, refaire l''export, puis changer ce mot de passe.'
    }
    if ($script:AvecScripts -and $Famille -and $Lot) {
        $texte = ConvertTo-TexteLot -Lot $Lot -SansTransaction:$SansTransaction
        if ($script:DossierLots) {
            $x = Write-LotFamille -Famille $Famille -Type $Type -Texte $texte -Mode $Mode
            $n = $x.Lot
            $h = $x.Empreinte
            $texte = ''
        }
    }
    $script:Elements.Add([pscustomobject]@{
        Type = $Type
        Nom = $Nom
        Famille = $Famille
        Mode = $Mode
        Parent = $Parent
        Proprietes = $Proprietes
        Besoins = @($Besoins | Where-Object { $_ })
        Origine = $Origine
        Texte = $texte
        Lot = $n
        Empreinte = $h
        Cles = $(if ($Cles.Count) { $Cles } else { , $Nom })
    })
}

function Add-Point {
    <#
       Note un geste à faire à la main, ou un fait à connaître, pour A-REFAIRE-A-LA-MAIN.md.
       -Gravite  : 1 « Avant tout », 2 « À refaire », 3 « À savoir ».
       Pourquoi : aucune phrase de ce script ne contient « ** ». Dans une phrase, il ne peut venir que d'un nom qui imite « **Geste :** »
                  (audit de sécurité, AUD-10).
    #>
    param([int]$Gravite, [string]$Type, [string]$Nom, [string]$Quoi, [string]$Geste = '')
    $script:Points.Add([pscustomobject]@{
        Gravite = $Gravite
        Type = $Type
        Nom = (ConvertTo-NomCite $Nom)
        Quoi = (ConvertTo-SansGras (ConvertTo-Affichage $Quoi))
        Geste = (ConvertTo-SansGras (ConvertTo-Affichage $Geste))
    })
}

function Add-PointSauvegarde {
    <#
       Note ce que contient msdb.bak et quand l'effacer.
       Pourquoi : une sauvegarde est une copie exacte. Les mots de passe masqués dans les scripts y restent lisibles
                  (vu au banc).
    #>
    param([string]$Fichier)
    $n = @($script:Points | Where-Object { $_.Quoi -match 'mot de passe (est écrit )?(en clair|dans un champ libre)' }).Count
    if ($n) {
        Add-Point 1 'sauvegarde' $Fichier (
            ('Elle contient en clair les mots de passe que cet export a masqués ou écartés ({0} élément(s)) : une ' +
                'sauvegarde ne masque rien.') -f
                $n
        ) ('La réserver aux administrateurs, la supprimer dès que la copie est restaurée, ' +
            'puis changer ces mots de passe. Pour s''en passer, refaire l''export sans -Sauvegarde.')
    }
    else {
        Add-Point 3 'sauvegarde' $Fichier (
            'Elle contient l''ancienne msdb telle quelle : commandes, courriels envoyés, historique.'
        ) 'La réserver aux administrateurs, et la supprimer dès que la copie est restaurée.'
    }
}

function New-Besoin {
    <# Rend un besoin (genre, nom, détail), ou rien si le nom est vide. #>
    param([string]$Genre, [AllowNull()]$Nom, [string]$Detail = '')
    if ($null -eq $Nom -or [string]$Nom -eq '') { return }
    return [pscustomobject]@{ Genre = $Genre; Nom = [string]$Nom; Detail = $Detail }
}

$script:NomProprio = "CASE WHEN {0} = 0xFFFFFFFF THEN N'$' + N'(SQLAgentAccount)' ELSE SUSER_SNAME({0}) END"

function Get-NomProprietaire {
    <#
       Rend le nom d'un propriétaire pour l'inventaire : « (sa) » par son identifiant, « (inconnu) 0x... » s'il a
       disparu.
    #>
    param([AllowNull()]$Nom, [AllowNull()]$Sid)
    if ($Sid -and $Sid.Length -eq 1 -and $Sid[0] -eq 1) { return '(sa)' }
    if ($null -ne $Nom) { return [string]$Nom }
    return ('(inconnu) ' + (Get-HexaLot $Sid))
}

function New-BesoinProprietaire {
    <# Rend le besoin « ce login existe » pour un propriétaire ; rien pour « sa », qui existe partout. #>
    param([AllowNull()]$Nom, [AllowNull()]$Sid)
    if ($Sid -and $Sid.Length -eq 1 -and $Sid[0] -eq 1) { return }
    if ($null -eq $Nom) { return (New-Besoin 'login' ('SID ' + (Get-HexaLot $Sid))) }
    return (New-Besoin 'login' $Nom)
}

function Read-Inventaire {
    <#
       Lit toute la msdb, famille par famille, et remplit $script:Elements et $script:Points.
       Rend     : la liste des familles illisibles, vide si tout va bien.
       -Scripts : écrit aussi les lots .sql. L'export le demande ; l'import et la comparaison ne font que lire.
       Pourquoi : une famille illisible n'arrête pas les autres, mais elle est dite, et le code de sortie n'est plus 0.
       Échoue   : disque plein, ou connexion perdue. Plus rien ne se lirait : mieux vaut s'arrêter tout de suite.
    #>
    param([Parameter(Mandatory = $true)]$Connexion, [Parameter(Mandatory = $true)]$Infos, [switch]$Scripts)
    $script:AvecScripts = [bool]$Scripts
    $script:InstanceLue = [string]$Infos.instance
    $script:NomsSource = @($Infos.serveur, $Infos.nom_interne, $Infos.machine | Where-Object { $_ } | Sort-Object -Unique)
    $script:Elements.Clear()
    $script:Points.Clear()
    $script:LignesMasquees.Clear()
    $script:TextesCites = @{}
    $script:AvecSsis = $false
    $script:Reserves = @{}
    $script:HorairesLus = @()

    # L'ordre est celui des dépendances : une famille peut se servir de ce qu'une précédente a noté. H : elle a besoin des
    # horaires. S'ils sont illisibles, elle n'est pas lue : un travail créé sans son horaire ne partirait jamais (2e relecture, N4).
    $lecture = 'horaires (lecture)'
    $echecs = @{}
    $familles = @(
        @{ N = $lecture; A = { $script:HorairesLus = @(Read-Horaires $Connexion) } }
        @{ N = 'utilisateurs, catégories, opérateurs, messagerie'; A = { Read-FamilleBase $Connexion } }
        @{ N = 'proxys'; A = { Read-FamilleProxys $Connexion } }
        @{ N = 'horaires'; H = $true; A = { Read-FamilleHoraires $Connexion $script:HorairesLus } }
        @{ N = 'travaux'; H = $true; A = { Read-FamilleTravaux $Connexion $script:HorairesLus $Infos } }
        @{ N = 'alertes'; A = { Read-FamilleAlertes $Connexion } }
        @{
            N = 'paquets SSIS et plans de maintenance'
            H = $true
            A = { Read-FamilleSsis $Connexion $script:HorairesLus $Infos }
        }
        @{ N = 'stratégies'; H = $true; A = { Read-FamilleStrategies $Connexion $script:HorairesLus } }
        @{ N = 'serveurs centraux'; A = { Read-FamilleServeursCentraux $Connexion } }
        @{ N = 'collecteur de données'; H = $true; A = { Read-FamilleCollecteur $Connexion $script:HorairesLus } }
        @{ N = 'Log Shipping, multiserveur, routes, historique'; A = { Read-FamilleDivers $Connexion } }
        @{ N = 'objets ajoutés'; A = { Read-FamilleObjets $Connexion } }
        @{ N = 'droits'; A = { Read-FamilleDroits $Connexion } }
        @{ N = 'réglages de l''Agent'; A = { Read-FamilleReglagesAgent $Connexion } }
    )
    foreach ($x in $familles) {
        $chrono = [System.Diagnostics.Stopwatch]::StartNew()
        try {
            if ($x.H -and $echecs.ContainsKey($lecture)) {
                throw 'non lue, car les horaires dont elle dépend n''ont pas pu l''être'
            }
            & $x.A
            Write-Verbose ('{0,6:N1} s : {1}' -f $chrono.Elapsed.TotalSeconds, $x.N)
        }
        catch {
            $m = Get-MessageErreur $_
            if (Test-ErreurFichier $_) {
                throw ('un fichier ne s''écrit plus : {0} {1}, puis recommencer. (famille « {2} »)' -f $m, (Get-ConseilFichier $_), $x.N)
            }
            if (-not (Test-ConnexionVive $Connexion)) {
                throw ('connexion perdue pendant la famille « {0} ». Relancer la même commande. ({1})' -f $x.N, $m)
            }
            Add-Point 1 'lecture impossible' $x.N $m ('Rien de cette famille n''est sûr d''être complet : corriger, puis ' +
                'refaire l''export.')
            $echecs[$x.N] = $true
            [pscustomobject]@{ Famille = $x.N; Message = $m }
        }
    }
    Add-PointsMasques
    Set-Reserves
    Test-NomsProches
    Add-PointIntegrationServices
}

function Set-Reserves {
    <#
       Marque les travaux dont le paquet vise l'ancien serveur, ou n'est pas repris.
       Pourquoi : -Reactiver ne les relance pas sans qu'on les nomme. Un plan de maintenance qui cite l'ancien serveur agirait
                  sur lui (relecture, D7).
    #>
    foreach ($e in $script:Elements) {
        if ($e.Type -ne 'travail') { continue }
        $r = $script:Reserves['travail|' + $e.Nom]
        if (-not $r -and $e.Origine -and $e.Origine.ContainsKey('paquets')) {
            foreach ($p in $e.Origine['paquets']) {
                if ($script:Reserves.ContainsKey($p)) {
                    $r = $script:Reserves[$p]
                    break
                }
            }
        }
        if ($r) { $e.Origine['reserve'] = $r }
    }
}

function Test-NomsProches {
    <# Dit dans « Avant tout » quand deux éléments ne diffèrent que par la casse : ces scripts les confondraient (relecture, S7). #>
    $vus = @{}
    foreach ($e in $script:Elements) {
        $k = $e.Type + '|' + $e.Nom
        if (-not $vus.ContainsKey($k)) { $vus[$k] = $e.Nom }
        elseif ($vus[$k] -cne $e.Nom) {
            Add-Point 1 $e.Type $e.Nom (
                ('Un autre élément s''appelle « {0} » : seule la casse les distingue, et ces scripts les ' +
                    'confondraient.') -f $vus[$k]
            ) 'Renommer l''un des deux sur l''ancien serveur, puis refaire l''export.'
        }
    }
}

function Add-PointIntegrationServices {
    <#
       Demande d'installer Integration Services s'il y a des paquets ou des plans de maintenance.
       Pourquoi : SQL Server 2025 les accepte sans lui, sans rien dire. Les sept tâches des plans de maintenance échouent alors
                  toutes ; avec lui, elles passent toutes (essayé au banc le 30/12/2026, 17.0.1000.7).
    #>
    $plans = @($script:Elements | Where-Object { $_.Type -eq 'sous-plan de maintenance' }).Count
    $n = 'Integration Services'
    if ($plans) {
        Add-Point 1 $n $n (
            ('{0} sous-plan(s) de maintenance : sans Integration Services, SQL Server 2025 les accepte sans rien dire, puis ' +
                'TOUTES leurs tâches échouent, sauvegardes comprises.') -f $plans
        ) ('L''installer sur le nouveau serveur avant la bascule, puis EXEC msdb.dbo.sp_verify_subsystems 1; et lancer ' +
            'chaque plan une fois à la main.')
    }
    elseif ($script:AvecSsis) {
        Add-Point 2 $n $n ('Des paquets ou des étapes SSIS sont repris. SQL Server 2025 les accepte même si Integration ' +
            'Services n''est pas installé : rien ne le dira avant leur premier lancement.') ('L''installer sur le ' +
            'nouveau serveur avant l''import. Installé après coup : EXEC msdb.dbo.sp_verify_subsystems 1; pour que ' +
            'l''Agent le voie.')
    }
}

function ConvertTo-DescriptionElement {
    <#
       Rend la forme d'un élément écrite dans inventaire.json. Jamais le T-SQL ni une commande : seulement de quoi
       comparer et vérifier.
    #>
    param($E, [int]$Numero)
    $p = [ordered]@{}
    foreach ($k in $E.Proprietes.Keys) { $p[$k] = Hide-Secret ([string]$E.Proprietes[$k]) }
    $o = [ordered]@{
        numero = $Numero
        type = $E.Type
        nom = $E.Nom
        famille = $E.Famille
        mode = $E.Mode
        parent = $E.Parent
        cles = @($E.Cles | ForEach-Object { [string]$_ })
        proprietes = $p
    }
    if ($E.Lot -gt 0) {
        $o.lot = $E.Lot
        $o.empreinte = $E.Empreinte
    }
    if ($E.Besoins.Count) {
        $o.besoins = @($E.Besoins | ForEach-Object { [ordered]@{ genre = $_.Genre; nom = $_.Nom; detail = $_.Detail } })
    }
    if ($E.Origine.Count) { $o.origine = $E.Origine }
    return $o
}
#endregion 07-Inventaire

#region 08-Droits-Fichiers
<#
    08-Droits-Fichiers.ps1 : Qui peut écrire dans un dossier ou un fichier.

    L'import joue ce que contient le dossier d'export, et le retour en arrière suit son journal, avec les droits d'un
    administrateur de SQL Server. Qui pourrait y écrire deviendrait administrateur à son tour : les droits sont donc réduits
    dès la création, d'un seul geste, puis relus avant de croire un fichier (audit de sécurité, AUD-5, AUD-7 et AUD-8).

    Chargé par 00-Charger.ps1. Ce fichier ne fait rien seul.
#>

function Get-ComptesSurs {
    <#
       Rend les identifiants (SID) des comptes qui peuvent écrire sans danger : administrateurs, système, propriétaire du fichier
       (contrôlé à part), installateur de Windows, et celui qui lance le script.
    #>
    'S-1-5-32-544', 'S-1-5-18', 'S-1-3-0', 'S-1-3-4', 'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464'
    [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
}

function Test-GroupeAdministrateurs {
    <#
       Dit si ce qui est créé là peut appartenir au groupe des administrateurs de ce serveur, et à lui seul.
       Pourquoi : il faut des droits élevés, et un disque d'ici : sur un partage, ce groupe est celui de l'autre machine.
    #>
    param([string]$Chemin)
    if ($Chemin -notmatch '^[A-Za-z]:') { return $false }
    try { if ((New-Object System.IO.DriveInfo ($Chemin.Substring(0, 1))).DriveType -eq 'Network') { return $false } }
    catch { return $false }
    $moi = New-Object System.Security.Principal.WindowsPrincipal ([System.Security.Principal.WindowsIdentity]::GetCurrent())
    return $moi.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
}

function New-DroitsReserves {
    <#
       Rend des droits qui n'ouvrent qu'aux administrateurs, au système et à celui qui lance le script. Rien n'est hérité du
       dossier parent.
       Pourquoi : sur un disque d'ici, tout appartient au groupe des administrateurs, et celui qui lance le script n'a en propre que la
                  lecture. Un collègue administrateur peut ainsi réactiver ou annuler l'import d'un autre (relecture 1.2, T3).
       -Dossier : pour un dossier ; sans lui, pour un fichier.
       -Ecrire  : comptes de plus, qui peuvent y créer et modifier des fichiers.
       -AuGroupe : donner au groupe des administrateurs (Test-GroupeAdministrateurs).
    #>
    param([switch]$Dossier, [System.Security.Principal.IdentityReference[]]$Ecrire = @(), [switch]$AuGroupe)
    $heritage = 'None'
    if ($Dossier) {
        $acl = New-Object System.Security.AccessControl.DirectorySecurity
        $heritage = 'ContainerInherit, ObjectInherit'
    }
    else { $acl = New-Object System.Security.AccessControl.FileSecurity }
    $acl.SetAccessRuleProtection($true, $false)
    $groupe = New-Object System.Security.Principal.SecurityIdentifier 'S-1-5-32-544'
    $regles = @(
        , @($groupe, 'FullControl')
        , @((New-Object System.Security.Principal.SecurityIdentifier 'S-1-5-18'), 'FullControl')
        , @([System.Security.Principal.WindowsIdentity]::GetCurrent().User, $(if ($AuGroupe) { 'ReadAndExecute' } else { 'FullControl' }))
        foreach ($c in $Ecrire) { , @($c, 'Modify') }
    )
    foreach ($x in $regles) {
        $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule ($x[0], $x[1], $heritage, 'None', 'Allow')))
    }
    if ($AuGroupe) { $acl.SetOwner($groupe) }
    return $acl
}

function New-DossierReserve {
    <#
       Crée un dossier réservé aux administrateurs, d'un seul geste : à aucun moment un autre ne peut y déposer un fichier.
       Rend     : '' si ses droits sont réduits, sinon ce qui l'a empêché (partage, disque sans droits).
       Échoue   : le dossier ne peut pas être créé du tout.
    #>
    param([string]$Chemin, [System.Security.Principal.IdentityReference[]]$Ecrire = @())
    $quoi = ''
    foreach ($auGroupe in $true, $false) {
        if ($auGroupe -and -not (Test-GroupeAdministrateurs $Chemin)) { continue }
        $quoi = ''
        try { [void][System.IO.Directory]::CreateDirectory($Chemin, (New-DroitsReserves -Dossier -Ecrire $Ecrire -AuGroupe:$auGroupe)) }
        catch { $quoi = Get-MessageErreur $_ }
        if (-not $quoi) { break }
    }
    if (-not [System.IO.Directory]::Exists($Chemin)) { [void][System.IO.Directory]::CreateDirectory($Chemin) }
    if ($quoi) { return $quoi }
    # Un disque sans droits (clé USB en FAT) accepte la demande sans rien faire : on relit.
    try { $autres = @(Get-AutresEcrivains $Chemin) } catch { return (Get-MessageErreur $_) }
    if ($autres.Count) { return ('il reste ouvert à {0}' -f ($autres -join ', ')) }
    return ''
}

function New-FichierReserve {
    <#
       Crée un fichier vide, réservé aux administrateurs, et qui leur appartient. Un fichier qui existe déjà n'est pas touché.
       Pourquoi : le propriétaire d'un fichier peut toujours en changer les droits. Le donner au groupe des administrateurs permet
                  aussi à un collègue administrateur de s'en servir. Sans droits élevés, ou sur un partage, il est à celui qui lance
                  le script.
       Échoue   : jamais. Si rien ne s'écrit, l'appelant le verra au premier essai d'écriture.
    #>
    param([string]$Chemin)
    foreach ($auGroupe in $true, $false) {
        if ([System.IO.File]::Exists($Chemin)) { return }
        if ($auGroupe -and -not (Test-GroupeAdministrateurs $Chemin)) { continue }
        try {
            $acl = New-DroitsReserves -AuGroupe:$auGroupe
            $f = New-Object System.IO.FileStream (
                $Chemin, [System.IO.FileMode]::CreateNew, [System.Security.AccessControl.FileSystemRights]::Write,
                [System.IO.FileShare]::None, 4096, [System.IO.FileOptions]::None, $acl
            )
            $f.Dispose()
            return
        }
        catch { $null = $_ }
    }
}

function Get-DroitsDe {
    <# Rend les droits d'un dossier ou d'un fichier. Échoue s'ils ne se lisent pas : partage, disque sans droits. #>
    param([string]$Chemin)
    if ([System.IO.Directory]::Exists($Chemin)) { return [System.IO.Directory]::GetAccessControl($Chemin) }
    return [System.IO.File]::GetAccessControl($Chemin)
}

function Get-NomCompte {
    <# Rend le nom d'un compte à partir de son identifiant, ou cet identifiant si Windows ne sait pas le nommer. #>
    param([string]$Sid)
    try {
        $compte = New-Object System.Security.Principal.SecurityIdentifier $Sid
        return $compte.Translate([System.Security.Principal.NTAccount]).Value
    }
    catch { return $Sid }
}

function Get-AutresEcrivains {
    <#
       Rend les comptes, autres que les comptes sûrs, qui peuvent écrire dans un dossier ou un fichier.
       Pourquoi : les empreintes empêchent de jouer un .sql changé, mais le journal d'état n'en a pas : il change à chaque
                  import. Qui l'écrirait déciderait de ce que -Annuler supprime.
       Hors de cause : un compte que Windows ne sait pas nommer ici. C'est celui qui a fait l'export sur l'ancienne machine ; il n'a
                  aucun pouvoir sur celle-ci. Et le compte du service SQL Server, qui écrit lui-même msdb.bak.
       Échoue   : droits illisibles. À l'appelant de le dire : « impossible à vérifier » n'est pas « personne ».
       -Inconnus : citer aussi un compte sans nom, par son numéro. Pour un journal, né ici : aucun n'a de raison d'y être.
    #>
    param([string]$Dossier, [switch]$Inconnus)
    $surs = @(Get-ComptesSurs)
    $ecrire = [System.Security.AccessControl.FileSystemRights]'WriteData, AppendData, Delete, ChangePermissions, TakeOwnership'
    $regles = (Get-DroitsDe $Dossier).GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier])
    $sids = @(
        foreach ($r in $regles) {
            $sid = $r.IdentityReference.Value
            if ($surs -contains $sid -or [string]$r.AccessControlType -ne 'Allow') { continue }
            if ([int]($r.FileSystemRights -band $ecrire) -ne 0) { $sid }
        }
    )
    foreach ($sid in @($sids | Select-Object -Unique)) {
        $compte = New-Object System.Security.Principal.SecurityIdentifier $sid
        try { $nom = $compte.Translate([System.Security.Principal.NTAccount]).Value }
        catch [System.Security.Principal.IdentityNotMappedException] { $nom = $(if ($Inconnus) { 'un compte inconnu ({0})' -f $sid } else { '' }) }
        catch { $nom = $sid }
        # Tout autre service, et « ALL SERVICES » qui les réunit, n'a rien à y écrire (audit de sécurité de la 1.2).
        if ($nom -and ($sid -notlike 'S-1-5-80-*' -or $nom -notmatch '\\MSSQL(SERVER$|\$)')) { $nom }
    }
}

function Get-ProprietaireEtranger {
    <#
       Rend le propriétaire d'un dossier ou d'un fichier s'il n'est pas un compte sûr, sinon ''.
       Pourquoi : il peut toujours en changer les droits, et donc le contenu.
       Échoue   : droits illisibles.
    #>
    param([string]$Chemin)
    $sid = (Get-DroitsDe $Chemin).GetOwner([System.Security.Principal.SecurityIdentifier]).Value
    if (@(Get-ComptesSurs) -contains $sid) { return '' }
    return (Get-NomCompte $sid)
}

function Get-DefautConfiance {
    <#
       Rend pourquoi un fichier ne peut pas être cru, ou '' : un autre qu'un administrateur l'a créé, ou peut le modifier.
       Hors de cause : un disque qui ne gère pas les droits. Rien ne s'y vérifie ; Show-Export l'a déjà dit.
    #>
    param([string]$Fichier)
    try {
        $proprietaire = Get-ProprietaireEtranger $Fichier
        $autres = @(Get-AutresEcrivains $Fichier -Inconnus)
    }
    catch { return '' }
    if ($proprietaire) { return ('il appartient à {0}' -f $proprietaire) }
    if ($autres.Count) { return ('{0} peut le modifier' -f ($autres -join ', ')) }
    return ''
}
#endregion 08-Droits-Fichiers

#region 10-Famille-Comptes
<#
    10-Famille-Comptes.ps1 : Credentials, utilisateurs et rôles de msdb.

    Lus en premier : presque tout le reste en dépend.

    Chargé par 00-Charger.ps1. Ce fichier ne fait rien seul.
#>

function Read-FamilleBase {
    <#
       Lit credentials, utilisateurs et rôles, catégories, opérateurs, puis messagerie : tout ce dont le reste
       dépend.
    #>
    param([Parameter(Mandatory = $true)]$Connexion)
    Read-Credentials $Connexion
    Read-Utilisateurs $Connexion
    Read-Categories $Connexion
    Read-Operateurs $Connexion
    Read-ReglagesCourriel $Connexion
    Read-ComptesCourriel $Connexion
    Read-ProfilsCourriel $Connexion
    Read-ComptesDesProfils $Connexion
    Read-AccesAuxProfils $Connexion
}

function Read-Credentials {
    <#
       Credentials que les proxys de l'Agent emploient.
       Lit      : sys.credentials (base master), sysproxies, sysmail_server.
       Écrit    : 10-credentials.sql. Le mot de passe ne se lit pas : le credential est créé sans lui, et cité « à
                  refaire ».
       Pourquoi : ceux qu'aucun proxy n'emploie ne sont pas de msdb (sauvegarde vers une URL, audit). Ils sont
                  cités, pas repris. Ceux de la messagerie sont écartés : SQL Server les recrée avec chaque compte
                  de courriel.
    #>
    param([Parameter(Mandatory = $true)]$Connexion)
    $credentials = @(
        Invoke-Requete $Connexion '
            SELECT c.credential_id, c.name, c.credential_identity AS identite, c.target_type
            FROM sys.credentials AS c
            WHERE c.name NOT LIKE N''##%''
            ORDER BY c.name;'
    )
    $duCourriel = @(
        Read-Msdb $Connexion 'SELECT s.credential_id FROM dbo.sysmail_server AS s WHERE s.credential_id IS NOT NULL;' |
            ForEach-Object { [int]$_.credential_id }
    )
    $proxys = @(
        Read-Msdb $Connexion '
            SELECT p.proxy_id, p.name, p.enabled, p.description, p.credential_id
            FROM dbo.sysproxies AS p
            ORDER BY p.name;'
    )
    foreach ($c in $credentials) {
        if ($duCourriel -contains [int]$c.credential_id) { continue }
        $utile = @($proxys | Where-Object { [int]$_.credential_id -eq [int]$c.credential_id }).Count
        $pr = [ordered]@{ 'identité' = [string]$c.identite; 'fournisseur' = [string]$c.target_type }
        if ($utile -and -not $c.target_type) {
            $l = New-Lot
            $n = Get-TexteLot $l $c.name 'nvarchar(128)'
            $i = Add-Compte $l $c.identite
            $l.Corps.Add(('IF NOT EXISTS (SELECT 1 FROM sys.credentials WHERE name = {0})' -f $n))
            $l.Corps.Add('BEGIN')
            $l.Corps.Add((
                ('DECLARE @sql nvarchar(max) = CAST(N''CREATE CREDENTIAL '' AS nvarchar(max)) + QUOTENAME({0}) + N'' ' +
                    'WITH IDENTITY = N'''''' + REPLACE({1}, N'''''''', N'''''''''''') + N'''''';'';') -f
                    $n, $i
            ))
            $l.Corps.Add('EXEC sys.sp_executesql @sql;')
            $l.Corps.Add('END;')
            Add-Element 'credential' $c.name $pr '10-credentials' $l
            Add-Point 2 'credential' $c.name (
                ('Son mot de passe ne peut pas être lu. L''import crée le credential sans mot de passe (identité {0}) ' +
                    ': les étapes qui passent par lui échouent tant qu''il manque.') -f
                    $c.identite
            ) ('Import-Msdb -SaisirSecrets, ou ALTER CREDENTIAL ... WITH IDENTITY = ..., SECRET = ... ' +
                '; jamais DROP puis CREATE, qui désactive le proxy sans le dire.')
        }
        else {
            Add-Element 'credential' $c.name $pr '' $null @() 'manuel'
            $q = 'Aucun proxy de l''Agent ne l''emploie : il est hors de msdb et n''est pas repris ici.'
            if ($c.target_type) { $q = 'Credential d''un fournisseur de clés externe : non repris.' }
            Add-Point 3 'credential' $c.name $q ('Le reprendre avec les logins et les bases s''il sert encore ' +
                '(sauvegarde vers une URL, audit, login).')
        }
    }
}

function Read-Utilisateurs {
    <#
       Utilisateurs et rôles ajoutés dans msdb.
       Lit      : sys.database_principals.
       Écrit    : 20-utilisateurs-roles.sql.
       Pas repris, mais cités : rôle d'application (son mot de passe ne se lit pas), utilisateur orphelin,
       utilisateur lié à un certificat. Les rôles que Microsoft livre sont déjà sur la cible.
    #>
    param([Parameter(Mandatory = $true)]$Connexion)
    $principaux = @(
        Invoke-Requete $Connexion '
            SELECT p.principal_id, p.name, RTRIM(p.type) AS genre, p.is_fixed_role,
                p.default_schema_name AS schema_defaut, p.sid, SUSER_SNAME(p.sid) AS login_nom,
                (SELECT o.name FROM sys.database_principals AS o
                WHERE o.principal_id = p.owning_principal_id) AS proprietaire,
                (SELECT COUNT(*) FROM sys.database_permissions AS d
                WHERE d.class = 0 AND d.grantee_principal_id = p.principal_id AND d.permission_name = N''CONNECT''
                    AND d.state IN (''G'', ''W'')) AS entre
            FROM sys.database_principals AS p
            WHERE p.principal_id > 4 AND p.is_fixed_role = 0 AND p.name NOT LIKE N''##%''
                AND p.name <> N''MS_DataCollectorInternalUser''
            ORDER BY p.name;'
    )
    $rolesMicrosoft = @(
        'SQLAgentUserRole', 'SQLAgentReaderRole', 'SQLAgentOperatorRole', 'DatabaseMailUserRole', 'db_ssisadmin',
        'db_ssisltduser', 'db_ssisoperator', 'dc_operator', 'dc_admin', 'dc_proxy', 'PolicyAdministratorRole',
        'ServerGroupAdministratorRole', 'ServerGroupReaderRole', 'TargetServersRole', 'UtilityCMRReader',
        'UtilityIMRWriter', 'UtilityIMRReader', 'dbm_monitor'
    )
    foreach ($p in $principaux) {
        $l = New-Lot
        $n = Get-TexteLot $l $p.name 'nvarchar(128)'
        if ($p.genre -eq 'R') {
            if ($rolesMicrosoft -contains $p.name) { continue }
            $l.Corps.Add(('IF DATABASE_PRINCIPAL_ID({0}) IS NULL' -f $n))
            $l.Corps.Add('BEGIN')
            $l.Corps.Add((
                'DECLARE @sql nvarchar(max) = CAST(N''CREATE ROLE '' AS nvarchar(max)) + QUOTENAME({0}) + N'';'';' -f $n
            ))
            $l.Corps.Add('EXEC sys.sp_executesql @sql;')
            $l.Corps.Add('END;')
            Add-Element 'rôle' $p.name ([ordered]@{
                'propriétaire' = [string]$p.proprietaire
            }) '20-utilisateurs-roles' $l
            if ($p.proprietaire -and [string]$p.proprietaire -ne 'dbo') {
                Add-Point 2 'rôle' $p.name (
                    'Il appartient à « {0} », qui peut y ajouter qui il veut. Il est recréé au nom de dbo.' -f $p.proprietaire
                ) 'Si c''est voulu : ALTER AUTHORIZATION ON ROLE::[le rôle] TO [ce propriétaire];'
            }
        }
        elseif ($p.genre -eq 'A') {
            Add-Element 'rôle d''application' $p.name ([ordered]@{
                'schéma' = [string]$p.schema_defaut
            }) '' $null @() 'manuel'
            Add-Point 2 'rôle d''application' $p.name (
                'Son mot de passe ne peut pas être lu.'
            ) 'CREATE APPLICATION ROLE avec un nouveau mot de passe, puis le donner à l''application.'
        }
        elseif ('S', 'U', 'G' -contains $p.genre) {
            $sansLogin = ($p.genre -eq 'S' -and $null -eq $p.login_nom -and $p.sid -and $p.sid.Length -gt 16)
            $pr = [ordered]@{
                'genre' = [string]$p.genre
                'login' = $(
                    if ($p.login_nom) { [string]$p.login_nom }
                    elseif ($sansLogin) { '(sans login)' }
                    else { '(login disparu)' }
                )
                'schéma' = [string]$p.schema_defaut
            }
            # REVOKE CONNECT est la façon courante de couper un compte sans le supprimer. CREATE USER le rouvrirait, avec ses rôles
            # (audit fonctionnel, D05).
            $coupe = [string]$p.entre -eq '0'
            if ($coupe) { $pr['accès'] = 'coupé' }
            if (-not $p.login_nom -and -not $sansLogin) {
                Add-Element 'utilisateur de msdb' $p.name $pr '' $null @() 'manuel'
                Add-Point 2 'utilisateur de msdb' $p.name (
                    'Orphelin sur l''ancien serveur : son login n''existe plus. Ni lui ni ses droits ne sont repris.'
                ) 'Rien à faire si le compte ne sert plus. Sinon, créer le login puis CREATE USER et ses rôles.'
                continue
            }
            $s = Get-TexteLot $l $(if ($p.schema_defaut) { $p.schema_defaut } else { 'dbo' }) 'nvarchar(128)'
            $l.Corps.Add(('IF DATABASE_PRINCIPAL_ID({0}) IS NULL' -f $n))
            $l.Corps.Add('BEGIN')
            if ($sansLogin) {
                $l.Corps.Add((
                    ('DECLARE @sql nvarchar(max) = CAST(N''CREATE USER '' AS nvarchar(max)) + QUOTENAME({0}) + N'' ' +
                        'WITHOUT LOGIN'';') -f
                        $n
                ))
            }
            else {
                $g = Add-Compte $l $p.login_nom
                $l.Corps.Add((
                    ('DECLARE @sql nvarchar(max) = CAST(N''CREATE USER '' AS nvarchar(max)) + QUOTENAME({0}) + N'' FOR ' +
                        'LOGIN '' + QUOTENAME({1});') -f
                        $n, $g
                ))
            }
            if ($p.genre -ne 'G' -or $p.schema_defaut) {
                $l.Corps.Add(('SET @sql = @sql + N'' WITH DEFAULT_SCHEMA = '' + QUOTENAME({0});' -f $s))
            }
            $l.Corps.Add('EXEC sys.sp_executesql @sql;')
            if ($coupe) {
                $l.Corps.Add(('SET @sql = CAST(N''REVOKE CONNECT FROM '' AS nvarchar(max)) + QUOTENAME({0}) + N'';'';' -f $n))
                $l.Corps.Add('EXEC sys.sp_executesql @sql;')
                Add-Point 3 'utilisateur de msdb' $p.name (
                    'Coupé sur l''ancien serveur : il n''a plus le droit d''entrer dans msdb (CONNECT). Il est recréé coupé, avec ses rôles.'
                ) 'S''il ne sert plus : DROP USER sur le nouveau serveur.'
            }
            $l.Corps.Add('END;')
            $b = @()
            if (-not $sansLogin) { $b = @(New-Besoin 'login' $p.login_nom) }
            Add-Element 'utilisateur de msdb' $p.name $pr '20-utilisateurs-roles' $l $b
        }
        else {
            Add-Element 'utilisateur de msdb' $p.name ([ordered]@{ 'genre' = [string]$p.genre }) '' $null @() 'manuel'
            Add-Point 2 'utilisateur de msdb' $p.name (
                'Lié à un certificat ou à une clé : non repris.'
            ) 'Le recréer avec sa clé s''il sert encore.'
        }
    }
}
#endregion 10-Famille-Comptes

#region 11-Famille-Droits
<#
    11-Famille-Droits.ps1 : Membres des rôles et droits dans msdb.

    La partie la plus sensible : dans msdb, certains rôles et certains droits mènent à l'administration de tout le serveur, car
    cette base est TRUSTWORTHY et appartient à sa.

    Chargé par 00-Charger.ps1. Ce fichier ne fait rien seul.
#>

# Rôles de msdb qui mènent à l'administration du serveur (audit de sécurité, C3 et C4) : jamais rendus sans un oui.
$script:RolesForts = @(
    'db_owner', 'db_securityadmin', 'db_ddladmin', 'db_datawriter', 'db_accessadmin', 'db_ssisadmin', 'dc_admin',
    'PolicyAdministratorRole'
)

# Rôles rendus, mais montrés.
$script:RolesMontres = @(
    'SQLAgentOperatorRole', 'dc_operator', 'dc_proxy', 'db_ssisoperator', 'db_ssisltduser',
    'ServerGroupAdministratorRole', 'TargetServersRole', 'db_backupoperator', 'db_datareader'
)

$script:MembresOrigine = @(
    'PolicyAdministratorRole|##MS_PolicyEventProcessingLogin##',
    'PolicyAdministratorRole|##MS_PolicyTsqlExecutionLogin##', 'SQLAgentOperatorRole|PolicyAdministratorRole',
    'SQLAgentReaderRole|SQLAgentOperatorRole', 'SQLAgentUserRole|MS_DataCollectorInternalUser',
    'SQLAgentUserRole|SQLAgentReaderRole', 'SQLAgentUserRole|dc_operator',
    'ServerGroupReaderRole|ServerGroupAdministratorRole', 'UtilityIMRReader|UtilityIMRWriter',
    'db_ssisltduser|dc_operator', 'db_ssisltduser|dc_proxy', 'db_ssisoperator|MS_DataCollectorInternalUser',
    'db_ssisoperator|dc_operator', 'db_ssisoperator|dc_proxy', 'dc_admin|MS_DataCollectorInternalUser',
    'dc_operator|dc_admin'
)

$script:RolesMicrosoft = @(
    'SQLAgentUserRole', 'SQLAgentReaderRole', 'SQLAgentOperatorRole', 'DatabaseMailUserRole', 'db_ssisadmin',
    'db_ssisltduser', 'db_ssisoperator', 'dc_operator', 'dc_admin', 'dc_proxy', 'PolicyAdministratorRole',
    'ServerGroupAdministratorRole', 'ServerGroupReaderRole', 'TargetServersRole', 'UtilityCMRReader',
    'UtilityIMRWriter', 'UtilityIMRReader', 'dbm_monitor'
)

# Droits qui ne donnent aucun pouvoir sur msdb : lire, voir. EXECUTE n'en est que sur un objet précis (voir Test-DroitFort).
$script:DroitsSansDanger = @(
    'SELECT', 'VIEW DEFINITION', 'REFERENCES', 'CONNECT', 'SHOWPLAN', 'VIEW CHANGE TRACKING', 'VIEW DATABASE STATE',
    'VIEW DATABASE PERFORMANCE STATE', 'VIEW DATABASE SECURITY STATE', 'SUBSCRIBE QUERY NOTIFICATIONS', 'SEND', 'RECEIVE'
)

function Read-FamilleDroits {
    <# Lit les membres des rôles de msdb, puis les droits donnés ou refusés dans msdb. #>
    param([Parameter(Mandatory = $true)]$Connexion)
    Read-MembresRoles $Connexion
    Read-DroitsDonnes $Connexion
    if ($script:AvecScripts) {
        Read-GuestFerme $Connexion
        Read-DroitsRetires $Connexion
    }
}

function Read-GuestFerme {
    <#
       Dit si guest a été fermé dans l'ancienne msdb : il entre dans toute msdb neuve.
       Pourquoi : la porte serait rouverte sans un mot (audit fonctionnel, D28). Un DENY, lui, est un droit comme un autre : il est remis.
       Le geste n'est pas fait d'office : Microsoft le déconseille pour msdb, dont SSMS et CDC se servent.
    #>
    param([Parameter(Mandatory = $true)]$Connexion)
    $ferme = Get-Scalaire $Connexion '
        SELECT CASE WHEN EXISTS (
            SELECT 1
            FROM sys.database_permissions AS p
            WHERE p.class = 0 AND p.grantee_principal_id = 2 AND p.permission_name = N''CONNECT'') THEN 0 ELSE 1 END;'
    if ([int]$ferme -ne 1) { return }
    Add-Point 2 'droit de public ou guest' 'guest / GRANT CONNECT' (
        'guest a été fermé dans l''ancienne msdb. Il entre dans toute msdb neuve : la porte est rouverte.'
    ) ('Si c''était voulu, et si vos outils marchaient ainsi : REVOKE CONNECT FROM [guest]; dans msdb. Microsoft le déconseille pour cette ' +
        'base.')
}

function Read-MembresRoles {
    <#
       Membres des rôles de msdb.
       Lit      : sys.database_role_members, sys.database_principals.
       Écrit    : 20-utilisateurs-roles.sql, donc avant les proxys et les travaux : un accès à un proxy peut venir
                  d'un rôle.
       Pourquoi : certains rôles de msdb mènent à l'administration de tout le serveur ($script:RolesForts). Ils
                  attendent votre accord (-AvecDroitsForts). guest, qui est tout le monde, attend -AvecDroitsPublics. Les
                  appartenances d'origine de Microsoft sont écartées, toute autre est reprise ou citée.
    #>
    param([Parameter(Mandatory = $true)]$Connexion)
    $orphelins = @{}
    foreach ($e in $script:Elements) {
        if ($e.Type -eq 'utilisateur de msdb' -and $e.Mode -eq 'manuel') { $orphelins[$e.Nom] = $true }
    }
    foreach ($m in @(
            Invoke-Requete $Connexion '
                SELECT r.name AS role_nom, m.name AS membre, RTRIM(m.type) AS genre
                FROM sys.database_role_members AS x
                JOIN sys.database_principals AS r ON r.principal_id = x.role_principal_id
                JOIN sys.database_principals AS m ON m.principal_id = x.member_principal_id
                WHERE (m.principal_id > 4 OR m.principal_id = 2) AND m.is_fixed_role = 0
                ORDER BY r.name, m.name;'
        )) {
        # Appartenances d'origine, les mêmes en 2016, 2022 et 2025 (relevé du banc). Toute autre est reprise ou citée.
        if ($script:MembresOrigine -ccontains ('{0}|{1}' -f $m.role_nom, $m.membre)) { continue }
        $nom = '{0} / {1}' -f $m.role_nom, $m.membre
        $l = New-Lot
        $r = Get-TexteLot $l $m.role_nom 'nvarchar(128)'
        $u = Get-TexteLot $l $m.membre 'nvarchar(128)'
        $l.Corps.Add((
            ('IF NOT EXISTS (SELECT 1 FROM sys.database_role_members AS x WHERE x.role_principal_id = ' +
                'DATABASE_PRINCIPAL_ID({0}) AND x.member_principal_id = DATABASE_PRINCIPAL_ID({1}))') -f
                $r, $u
        ))
        $l.Corps.Add('BEGIN')
        $l.Corps.Add((
            ('DECLARE @sql nvarchar(max) = CAST(N''ALTER ROLE '' AS nvarchar(max)) + QUOTENAME({0}) + N'' ADD ' +
                'MEMBER '' + QUOTENAME({1}) + N'';'';') -f
                $r, $u
        ))
        $l.Corps.Add('EXEC sys.sp_executesql @sql;')
        $l.Corps.Add('END;')
        $mode = 'auto'
        if ($script:RolesForts -contains $m.role_nom -and [string]$m.membre -eq 'guest') {
            $mode = 'droits-forts-publics'
            Add-Point 1 'membre de rôle' $nom (
                ('guest est dans {0} : tout login du serveur peut en devenir administrateur. Non remis sans vos deux accords.') -f
                    $m.role_nom
            ) 'Ne pas le reconduire. Sinon : Import-Msdb -AvecDroitsForts -AvecDroitsPublics.'
        }
        elseif ($script:RolesForts -contains $m.role_nom) {
            $mode = 'droits-forts'
            Add-Point 2 'membre de rôle' $nom (
                '{0} de msdb mène à l''administration de tout le serveur. Droit non remis sans votre accord.' -f
                    $m.role_nom
            ) 'Le justifier ; sinon ne pas le reconduire. Avec votre accord : Import-Msdb -AvecDroitsForts.'
        }
        elseif ([string]$m.membre -eq 'guest') {
            $mode = 'droits-publics'
            Add-Point 1 'membre de rôle' $nom (
                'guest est dans {0} : tout login du serveur en a les droits. Non remis sans votre accord.' -f $m.role_nom
            ) 'Donner ce rôle à des comptes précis ; sinon Import-Msdb -AvecDroitsPublics.'
        }
        elseif ($script:RolesMontres -contains $m.role_nom) {
            Add-Point 3 'membre de rôle' $nom (
                'Rôle sensible, repris : {0}.' -f
                    $(
                        if ($m.role_nom -eq 'SQLAgentOperatorRole') {
                            'il lance, arrête et désactive tous les travaux locaux'
                        }
                        else { 'à justifier' }
                    )
            )
        }
        if ($orphelins.ContainsKey([string]$m.membre)) {
            Add-Element 'membre de rôle' $nom ([ordered]@{}) '' $null @() 'manuel'
            continue
        }
        # Avec les utilisateurs, donc avant les proxys et les travaux : un accès au proxy peut venir du rôle (relecture, S2).
        Add-Element 'membre de rôle' $nom ([ordered]@{}) '20-utilisateurs-roles' $l @(
            (New-Besoin 'utilisateur' $m.membre), (New-Besoin 'utilisateur' $m.role_nom)
        ) $mode -Cles @($m.role_nom, $m.membre)
    }
}

# Objets de msdb que Microsoft ouvre lui-même à public (relevés au banc dans une msdb 2022 neuve).
$script:MotifObjetsPublics = '^(fn_sysdac_|sp_sysdac_|sysdac_|syspolicy_|fn_syspolicy_|dm_hadr_|' +
    'backup(file|filegroup|mediafamily|mediaset|set)$|restore(file|filegroup|history)$|logmarkhistory$|suspect_pages$|' +
    'autoadmin_backup_configuration_summary$)'

function Test-OuvertParMicrosoft {
    <# Dit si Microsoft donne lui-même ce droit à public, sur cet objet de dbo. #>
    param([string]$Droit, [string]$Objet)
    return ('SELECT', 'EXECUTE' -contains $Droit -and $Objet -match $script:MotifObjetsPublics)
}

function Test-DroitOrigine {
    <# Dit si un droit donné à public est l'un de ceux que Microsoft pose lui-même. Tout autre est à justifier. #>
    param($D)
    if ([int]$D.id -ne 0 -or [string]$D.etat -eq 'D') { return $false }
    if ([string]$D.droit -like 'VIEW ANY COLUMN*') { return $true }
    return (Test-OuvertParMicrosoft ([string]$D.droit) ([string]$D.objet))
}

# Rôles que Microsoft fait pour de simples utilisateurs. Ce qu'il leur donne lui-même se donne sans risque à un autre.
$script:RolesOrdinaires = @(
    'SQLAgentUserRole', 'SQLAgentOperatorRole', 'DatabaseMailUserRole', 'ServerGroupReaderRole', 'UtilityCMRReader', 'UtilityIMRReader'
)

function Test-ProcedureOrdinaire {
    <#
       Dit si une procédure de Microsoft est faite pour de simples utilisateurs.
       Pourquoi : beaucoup d'autres ne vérifient pas qui les appelle. Avec sp_grant_login_to_proxy, un compte s'ouvre n'importe quel
                  proxy, et lance des programmes sous son compte Windows (audit de sécurité 1.2, S7).
    #>
    param($D)
    # Sauvegarde managée vers Azure : ces procédures ne contrôlent pas non plus qui les appelle (audit de la 1.4).
    if ('managed_backup', 'smart_admin' -contains [string]$D.schema_nom) { return $false }
    if ([string]$D.schema_nom -ne 'dbo') { return $true }
    if ([string]$D.objet -match '^(sp_help|fn_)' -or (Test-OuvertParMicrosoft 'EXECUTE' ([string]$D.objet))) { return $true }
    foreach ($r in $script:RolesOrdinaires) {
        if ($script:DroitsOrigine.Contains(('{0}|GRANT EXECUTE|{1}' -f $r, $D.objet))) { return $true }
    }
    return $false
}

function Test-DroitFort {
    <#
       Dit si un droit donné permet de prendre le contrôle de msdb, donc du serveur.
       Pourquoi : CONTROL sur msdb vaut db_owner, UPDATE sur sysjobsteps change ce qu'un administrateur exécutera (audit de
                  sécurité, AUD-2). Refuser ces droits sans accord ne fait aucun bruit : l'import ne rejoue que ce qui manque.
       Sans danger : lire ou voir ; exécuter UN objet à vous, ou une procédure de Microsoft faite pour les simples utilisateurs
                  (Test-ProcedureOrdinaire) ; écrire dans une table que vos équipes ont ajoutée.
    #>
    param($D)
    if ('G', 'W' -notcontains [string]$D.etat -or $script:DroitsSansDanger -contains [string]$D.droit) { return $false }
    if ([string]$D.droit -like 'VIEW ANY*') { return $false }
    if ([int]$D.classe -eq 1) {
        if ([string]$D.droit -eq 'EXECUTE' -and ([string]$D.livre -ne '1' -or (Test-ProcedureOrdinaire $D))) { return $false }
        # « livre » : 1 pour un objet de Microsoft. Si SQL Server ne le dit pas, le droit est tenu pour fort.
        if ('INSERT', 'UPDATE', 'DELETE' -contains [string]$D.droit -and [string]$D.livre -eq '0') { return $false }
    }
    return -not (Test-DroitDeMicrosoft $D.qui ('GRANT ' + $D.droit) $D.schema_nom $D.objet $D.colonne)
}

function Read-DroitsDonnes {
    <#
       Droits donnés (GRANT) ou refusés (DENY) dans msdb : sur la base, un schéma, un objet ou une colonne.
       Lit      : sys.database_permissions, sys.database_principals, sys.all_objects.
       Écrit    : 95-droits.sql. Attendent votre accord : ce qui est donné à public ou à guest (-AvecDroitsPublics) ; un droit qui
                  mène à l'administration du serveur (-AvecDroitsForts). Un refus, lui, est toujours remis : il ferme.
       Pourquoi : les droits d'origine des rôles de Microsoft sont les mêmes d'une version à l'autre. Tous sont
                  exportés, l'import ne rejoue que ceux qui manquent : ceux qu'on avait ajoutés ou refusés
                  (relecture, D4). Pour un même objet, le droit sur l'objet entier vient avant ceux de ses colonnes :
                  posé après, il les effacerait.
    #>
    param([Parameter(Mandatory = $true)]$Connexion)
    $orphelins = @{}
    foreach ($e in $script:Elements) {
        if ($e.Type -eq 'utilisateur de msdb' -and $e.Mode -eq 'manuel') { $orphelins[$e.Nom] = $true }
    }
    foreach ($d in @(
            Invoke-Requete $Connexion '
                SELECT p.class AS classe, p.class_desc AS classe_nom, p.permission_name AS droit,
                    RTRIM(p.state) AS etat, p.state_desc AS etat_nom, g.name AS qui, g.principal_id AS id,
                    CASE p.class WHEN 1 THEN OBJECT_SCHEMA_NAME(p.major_id)
                    WHEN 3 THEN SCHEMA_NAME(p.major_id) END AS schema_nom, CASE p.class
                    WHEN 1 THEN OBJECT_NAME(p.major_id) END AS objet, CASE WHEN p.class = 1
                    AND p.minor_id > 0 THEN COL_NAME(p.major_id, p.minor_id) END AS colonne,
                    (SELECT CONVERT(int, o.is_ms_shipped) FROM sys.all_objects AS o
                    WHERE p.class = 1 AND o.object_id = p.major_id) AS livre
                FROM sys.database_permissions AS p
                JOIN sys.database_principals AS g ON g.principal_id = p.grantee_principal_id
                WHERE (g.principal_id > 4 OR g.principal_id IN (0, 2)) AND g.is_fixed_role = 0
                    AND NOT (p.class = 0 AND p.permission_name = N''CONNECT'' AND p.state = ''G'')
                    AND NOT (p.class = 1 AND p.major_id < 0)
                ORDER BY g.name, p.class, p.permission_name, p.major_id, p.minor_id;'
        )) {
        $public = (0, 2 -contains [int]$d.id)
        $microsoft = $script:RolesMicrosoft -contains $d.qui -or [string]$d.qui -match '^##|^MS_DataCollectorInternalUser$'
        $type = $(
            if ($public) { 'droit de public ou guest' }
            elseif ($microsoft) { 'droit d''un rôle de Microsoft' }
            else { 'droit' }
        )
        $nom = '{0} / {1} {2} sur {3}' -f $d.qui, $d.etat_nom, $d.droit, (Get-CibleDroit $d)
        if (0, 1, 3 -notcontains [int]$d.classe) {
            Add-Element $type $nom ([ordered]@{}) '' $null @() 'manuel'
            # dc_admin a d'origine neuf droits de ce genre : seuls les autres sont à regarder.
            if (-not $microsoft) {
                Add-Point 2 $type $nom (
                    'Droit posé sur un objet d''un genre rare : non repris.'
                ) 'Le refaire avec GRANT si l''objet est recréé.'
            }
            continue
        }
        if ($orphelins.ContainsKey([string]$d.qui)) {
            Add-Element $type $nom ([ordered]@{}) '' $null @() 'manuel'
            continue
        }
        $mode = Get-ModeDroit $d $type $nom $public
        $b = @()
        if (-not $public) { $b = @(New-Besoin 'utilisateur' $d.qui) }
        if ([int]$d.classe -eq 1) { $b += New-Besoin 'objet' ('{0}.{1}' -f $d.schema_nom, $d.objet) }
        Add-Element $type $nom ([ordered]@{}) '95-droits' (New-LotDroit $d) $b $mode -Origine @{
            etat = [string]$d.etat_nom
        } -Cles @(
            $d.qui, [string]$d.classe, $d.droit, [string]$d.schema_nom, [string]$d.objet, [string]$d.colonne
        )
    }
}

function Get-CibleDroit {
    <# Rend ce sur quoi porte un droit, pour l'écran : msdb, un schéma, un objet, une colonne, ou un genre rare. #>
    param($D)
    switch ([int]$D.classe) {
        0 { return 'msdb' }
        1 { return ('{0}.{1}{2}' -f $D.schema_nom, $D.objet, $(if ($D.colonne) { '.' + $D.colonne })) }
        3 { return ('schéma ' + $D.schema_nom) }
        default { return [string]$D.classe_nom }
    }
}

function Get-ModeDroit {
    <#
       Rend l'accord que demande un droit (auto, droits-publics, droits-forts, ou les deux), et le note dans la liste à refaire s'il
       en faut un.
       Pourquoi : un refus ne se demande pas. L'attendre ouvrirait le nouveau serveur à qui refuse les droits publics par
                  prudence (audit de sécurité, AUD-12).
    #>
    param($D, [string]$Type, [string]$Nom, [bool]$Public)
    if ('G', 'W' -notcontains [string]$D.etat) {
        if ($Public) { Add-Point 3 $Type $Nom 'Refusé à tous : ce refus est remis sur le nouveau serveur.' }
        return 'auto'
    }
    $fort = Test-DroitFort $D
    if ($fort) {
        Add-Point $(if ($Public) { 1 } else { 2 }) $Type $Nom (
            'Ce droit mène à l''administration de tout le serveur. Non remis sans votre accord.'
        ) $(
            if ($Public) { 'Ne pas le reconduire. Avec vos deux accords seulement : Import-Msdb -AvecDroitsForts -AvecDroitsPublics.' }
            else { 'Le justifier ; sinon ne pas le reconduire. Avec votre accord : Import-Msdb -AvecDroitsForts.' }
        )
    }
    if (-not $Public) { return $(if ($fort) { 'droits-forts' } else { 'auto' }) }
    if (-not $fort -and -not (Test-DroitOrigine $D)) {
        Add-Point 2 $Type $Nom (
            'Ouvert à {0}, et ce n''est pas un droit d''origine. Non remis sans votre accord.' -f
                $(if ([int]$D.id -eq 0) { 'tous les utilisateurs de msdb' } else { 'tout login du serveur' })
        ) 'Donner ce droit à un rôle précis ; sinon Import-Msdb -AvecDroitsPublics.'
    }
    return $(if ($fort) { 'droits-forts-publics' } else { 'droits-publics' })
}

function New-LotDroit {
    <# Rend le lot qui donne ou refuse un droit : GRANT, DENY ou REVOKE, sur la base, un schéma, un objet ou une colonne. #>
    param($D)
    $l = New-Lot
    $q = Get-TexteLot $l $D.qui 'nvarchar(128)'
    $verbe = @{ 'G' = 'GRANT'; 'W' = 'GRANT'; 'D' = 'DENY'; 'R' = 'REVOKE' }[[string]$D.etat]
    $x = 'CAST(N''{0} {1}'' AS nvarchar(max))' -f $verbe, ([string]$D.droit -replace '[^A-Za-z ]', '')
    if ([int]$D.classe -eq 1) {
        $s = Get-TexteLot $l $D.schema_nom 'nvarchar(128)'
        $o = Get-TexteLot $l $D.objet 'nvarchar(128)'
        $l.Corps.Add((
            ('IF NOT EXISTS (SELECT 1 FROM sys.all_objects WHERE schema_id = SCHEMA_ID({0}) AND name = {1}) THROW ' +
                '50004, N''Objet absent de cette msdb : droit sans objet.'', 1;') -f
                $s, $o
        ))
        $x += ' + N'' ON '' + QUOTENAME({0}) + N''.'' + QUOTENAME({1})' -f $s, $o
        if ($D.colonne) {
            $x += ' + N'' ('' + QUOTENAME({0}) + N'')''' -f (Get-TexteLot $l $D.colonne 'nvarchar(128)')
        }
    }
    elseif ([int]$D.classe -eq 3) {
        $x += ' + N'' ON SCHEMA::'' + QUOTENAME({0})' -f (Get-TexteLot $l $D.schema_nom 'nvarchar(128)')
    }
    $x += ' + N'' {0} '' + QUOTENAME({1}) + N''{2};''' -f
        $(if ($verbe -eq 'REVOKE') { 'FROM' } else { 'TO' }), $q,
        $(if ($D.etat -eq 'W') { ' WITH GRANT OPTION' } else { '' })
    $l.Corps.Add(('DECLARE @sql nvarchar(max) = {0};' -f $x))
    $l.Corps.Add('EXEC sys.sp_executesql @sql;')
    return $l
}

function Read-DroitsRetires {
    <#
       Droits d'origine de Microsoft que quelqu'un a retirés sur l'ancien serveur : cités, avec l'ordre à relancer.
       Lit      : l'inventaire en cours ; et le catalogue, pour écarter un objet que cette version n'a pas.
       Pourquoi : le nouveau serveur les redonne à neuf. Un REVOKE posé pour durcir l'ancien serait perdu sans un mot
                  (3e relecture, R25), à public aussi (audit de sécurité 1.2, S9).
    #>
    param([Parameter(Mandatory = $true)]$Connexion)
    $la = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($e in $script:Elements) {
        if ('droit d''un rôle de Microsoft', 'droit de public ou guest' -notcontains $e.Type -or $e.Cles.Count -lt 5) { continue }
        [void]$la.Add(('{0}|{1}|{2}' -f $e.Cles[0], $e.Cles[2], $e.Cles[4]))
    }
    # Une vraie msdb en a toujours plus de trois cents. Bien moins : le catalogue ne se lit pas comme prévu. Se taire vaut mieux que
    # citer 335 droits.
    if ($la.Count -lt 200) { return }
    foreach ($x in @($script:DroitsOrigine | Sort-Object)) {
        $p = $x -split '\|'
        $verbe, $droit = $p[1] -split ' ', 2
        if ($la.Contains(('{0}|{1}|{2}' -f $p[0], $droit, $p[2]))) { continue }
        if ($null -eq (Get-Scalaire $Connexion 'SELECT OBJECT_ID(@t);' @{ t = ('dbo.' + $p[2]) })) { continue }
        $genre = $(if ($p[0] -eq 'public') { 'droit de public ou guest' } else { 'droit d''un rôle de Microsoft' })
        Add-Point 2 $genre ('{0} / {1} {2} sur dbo.{3}' -f $p[0], $verbe, $droit, $p[2]) (
            'Droit d''origine retiré sur l''ancien serveur. Le nouveau le redonne à neuf.'
        ) ('Si c''était voulu : REVOKE {0} ON dbo.{1} FROM [{2}];' -f $droit, $p[2], $p[0])
    }
}
#endregion 11-Famille-Droits

#region 12-Famille-Agent
<#
    12-Famille-Agent.ps1 : Catégories, opérateurs, proxys et réglages de SQL Server Agent.

    Les travaux, les horaires et les alertes ont chacun leur fichier.

    Chargé par 00-Charger.ps1. Ce fichier ne fait rien seul.
#>

function Read-Categories {
    <#
       Catégories de travaux, d'alertes et d'opérateurs ajoutées par vos équipes (numéro 100 et plus ; avant, elles
       sont de Microsoft).
       Lit      : syscategories.
       Écrit    : 30-categories.sql.
    #>
    param([Parameter(Mandatory = $true)]$Connexion)
    $classes = @{ 1 = 'JOB'; 2 = 'ALERT'; 3 = 'OPERATOR' }
    $genres = @{ 1 = 'LOCAL'; 2 = 'MULTI-SERVER'; 3 = 'NONE' }
    foreach ($c in @(
            Read-Msdb $Connexion '
                SELECT c.name, c.category_class AS classe, c.category_type AS genre
                FROM dbo.syscategories AS c
                WHERE c.category_id >= 100
                ORDER BY c.category_class, c.name;'
        )) {
        $l = New-Lot
        $n = Get-TexteLot $l $c.name 'nvarchar(128)'
        $l.Corps.Add((
            'IF NOT EXISTS (SELECT 1 FROM dbo.syscategories WHERE name = {0} AND category_class = {1})' -f
                $n, (Get-EntierLot $c.classe)
        ))
        $l.Corps.Add((
            '    EXEC dbo.sp_add_category @class = ''{0}'', @type = ''{1}'', @name = {2};' -f
                $classes[[int]$c.classe], $genres[[int]$c.genre], $n
        ))
        Add-Element 'catégorie' $c.name ([ordered]@{
            'classe' = $classes[[int]$c.classe]
            'genre' = $genres[[int]$c.genre]
        }) '30-categories' $l -Cles @($classes[[int]$c.classe], $c.name)
    }
}

function Read-Operateurs {
    <#
       Opérateurs : qui l'Agent prévient, par quel moyen, à quelles heures.
       Lit      : sysoperators, syscategories.
       Écrit    : 31-operateurs.sql.
    #>
    param([Parameter(Mandatory = $true)]$Connexion)
    foreach ($o in @(
            Read-Msdb $Connexion ('
                SELECT o.name, o.enabled, o.email_address, o.pager_address, o.netsend_address,
                    o.weekday_pager_start_time, o.weekday_pager_end_time, o.saturday_pager_start_time,
                    o.saturday_pager_end_time, o.sunday_pager_start_time, o.sunday_pager_end_time, o.pager_days,
                    {0} AS categorie
                FROM dbo.sysoperators AS o
                LEFT JOIN dbo.syscategories AS c ON c.category_id = o.category_id
                ORDER BY o.name;' -f $script:NomCategorieSql)
        )) {
        $l = New-Lot
        $categorie = Get-CategorieLot $o.categorie
        $n = Get-TexteLot $l $o.name 'nvarchar(128)'
        $l.Corps.Add(('IF NOT EXISTS (SELECT 1 FROM dbo.sysoperators WHERE name = {0})' -f $n))
        $l.Corps.Add((
            ('    EXEC dbo.sp_add_operator @name = {0}, @enabled = {1}, @email_address = {2}, ' +
                '@pager_address = {3}, @netsend_address = {4}, @weekday_pager_start_time = {5}, ' +
                '@weekday_pager_end_time = {6}, @saturday_pager_start_time = {7}, @saturday_pager_end_time = {8}, ' +
                '@sunday_pager_start_time = {9}, @sunday_pager_end_time = {10}, @pager_days = {11}, ' +
                '@category_name = {12};') -f
                $n, (Get-EntierLot $o.enabled), (Get-TexteLot $l $o.email_address 'nvarchar(100)'),
                (Get-TexteLot $l $o.pager_address 'nvarchar(100)'),
                (Get-TexteLot $l $o.netsend_address 'nvarchar(100)'), (Get-EntierLot $o.weekday_pager_start_time),
                (Get-EntierLot $o.weekday_pager_end_time), (Get-EntierLot $o.saturday_pager_start_time),
                (Get-EntierLot $o.saturday_pager_end_time), (Get-EntierLot $o.sunday_pager_start_time),
                (Get-EntierLot $o.sunday_pager_end_time), (Get-EntierLot $o.pager_days),
                (Get-TexteLot $l $categorie 'nvarchar(128)')
        ))
        $pr = [ordered]@{
            'actif' = [string]$o.enabled
            'courriel' = [string]$o.email_address
            'récepteur' = [string]$o.pager_address
            'net send' = [string]$o.netsend_address
            'semaine' = ('{0}-{1}' -f $o.weekday_pager_start_time, $o.weekday_pager_end_time)
            'samedi' = ('{0}-{1}' -f $o.saturday_pager_start_time, $o.saturday_pager_end_time)
            'dimanche' = ('{0}-{1}' -f $o.sunday_pager_start_time, $o.sunday_pager_end_time)
            'jours' = [string]$o.pager_days
            'catégorie' = [string]$o.categorie
        }
        $b = $(if ($categorie) { @(New-Besoin 'catégorie' $categorie 'OPERATOR') } else { @() })
        Add-Element 'opérateur' $o.name $pr '31-operateurs' $l $b
        if ($o.netsend_address -or $o.pager_address) {
            Add-Point 3 'opérateur' $o.name ('Prévenu aussi par récepteur d''appel ou net send : Microsoft annonce leur retrait, ' +
                'et net send ne marche plus sur les Windows récents.') 'Prévoir le courriel seul.'
        }
    }
}

function Read-FamilleProxys {
    <# Lit les proxys de l'Agent, ce qu'ils peuvent lancer, et qui peut les employer. #>
    param([Parameter(Mandatory = $true)]$Connexion)
    Read-Proxys $Connexion
    Read-SousSystemesProxy $Connexion
    Read-AccesProxy $Connexion
}

function Read-Proxys {
    <#
       Proxys : le compte Windows sous lequel une étape s'exécute.
       Lit      : sysproxies, sys.credentials.
       Écrit    : 50-proxys.sql. Un proxy désactivé reste désactivé.
       Pas repris, mais cité : un proxy dont le credential a disparu ; il ne marchait déjà plus.
    #>
    param([Parameter(Mandatory = $true)]$Connexion)
    $credentials = @{}
    foreach ($c in @(
            Invoke-Requete $Connexion 'SELECT c.credential_id, c.name, c.credential_identity AS identite FROM sys.credentials AS c;'
        )) { $credentials[[int]$c.credential_id] = $c }
    foreach ($p in @(
            Read-Msdb $Connexion '
                SELECT p.proxy_id, p.name, p.enabled, p.description, p.credential_id
                FROM dbo.sysproxies AS p
                ORDER BY p.name;'
        )) {
        $c = $credentials[[int]$p.credential_id]
        $pr = [ordered]@{
            'actif' = [string]$p.enabled
            'credential' = $(if ($c) { [string]$c.name } else { '(disparu)' })
            'description' = [string]$p.description
        }
        if (-not $c) {
            Add-Element 'proxy' $p.name $pr '' $null @() 'manuel'
            Add-Point 2 'proxy' $p.name (
                'Son credential n''existe plus sur l''ancien serveur : le proxy n''y marchait déjà plus. Non repris.'
            ) 'Choisir un credential, puis sp_add_proxy.'
            continue
        }
        $l = New-Lot
        $n = Get-TexteLot $l $p.name 'nvarchar(128)'
        $l.Corps.Add(('IF NOT EXISTS (SELECT 1 FROM dbo.sysproxies WHERE name = {0})' -f $n))
        $l.Corps.Add((
            ('    EXEC dbo.sp_add_proxy @proxy_name = {0}, @enabled = {1}, @description = {2}, ' +
                '@credential_name = {3};') -f
                $n, (Get-EntierLot $p.enabled), (Get-TexteLot $l $p.description 'nvarchar(512)'),
                (Get-TexteLot $l $c.name 'nvarchar(128)')
        ))
        Add-Element 'proxy' $p.name $pr '50-proxys' $l @(
            (New-Besoin 'credential' $c.name), (New-Besoin 'compte Windows' $c.identite)
        )
    }
}

function Read-SousSystemesProxy {
    <#
       Sous-systèmes que chaque proxy peut lancer (CmdExec, PowerShell, SSIS...).
       Lit      : sysproxysubsystem, sysproxies, syssubsystems.
       Écrit    : 50-proxys.sql. ActiveX n'existe plus depuis 2016 : ce droit est cité, pas repris.
    #>
    param([Parameter(Mandatory = $true)]$Connexion)
    foreach ($s in @(
            Read-Msdb $Connexion '
                SELECT p.name AS proxy, s.subsystem AS sous_systeme
                FROM dbo.sysproxysubsystem AS ps
                JOIN dbo.sysproxies AS p ON p.proxy_id = ps.proxy_id
                JOIN dbo.syssubsystems AS s ON s.subsystem_id = ps.subsystem_id
                ORDER BY p.name, s.subsystem_id;'
        )) {
        $nom = '{0} / {1}' -f $s.proxy, $s.sous_systeme
        if ($s.sous_systeme -eq 'ActiveScripting') {
            Add-Element 'sous-système du proxy' $nom ([ordered]@{}) '' $null @() 'manuel'
            Add-Point 3 'proxy' $s.proxy 'Avait droit au sous-système ActiveX, retiré depuis SQL Server 2016 : ce droit n''est pas repris.'
            continue
        }
        $l = New-Lot
        $n = Get-TexteLot $l $s.proxy 'nvarchar(128)'
        $u = Get-TexteLot $l $s.sous_systeme 'nvarchar(40)'
        $l.Corps.Add((
            ('IF NOT EXISTS (SELECT 1 FROM dbo.sysproxysubsystem AS ps JOIN dbo.sysproxies AS p ON p.proxy_id = ' +
                'ps.proxy_id JOIN dbo.syssubsystems AS s ON s.subsystem_id = ps.subsystem_id WHERE p.name = {0} AND ' +
                's.subsystem = {1})') -f
                $n, $u
        ))
        $l.Corps.Add(('    EXEC dbo.sp_grant_proxy_to_subsystem @proxy_name = {0}, @subsystem_name = {1};' -f $n, $u))
        Add-Element 'sous-système du proxy' $nom ([ordered]@{}) '50-proxys' $l @(
            (New-Besoin 'proxy' $s.proxy), (New-Besoin 'sous-système' $s.sous_systeme)
        ) 'auto' $s.proxy -Cles @($s.proxy, $s.sous_systeme)
    }
}

function Test-GroupeTresLarge {
    <#
       Dit si un identifiant Windows est celui de « Utilisateurs », « Utilisateurs authentifiés », « Tout le monde » ou « Utilisateurs
       du domaine ».
    #>
    param([AllowNull()]$Sid)
    if ($Sid -isnot [byte[]] -or $Sid.Length -lt 12) { return $false }
    try { $s = (New-Object System.Security.Principal.SecurityIdentifier ($Sid, 0)).Value } catch { return $false }
    return ($s -match '^(S-1-5-32-545|S-1-5-11|S-1-1-0|S-1-5-21-\d+-\d+-\d+-513)$')
}

function Read-AccesProxy {
    <#
       Qui peut employer chaque proxy : un login, un rôle du serveur ou un rôle de msdb.
       Lit      : sysproxylogin, sysproxies, sys.database_principals.
       Écrit    : 50-proxys.sql.
       Sous accord : un proxy ouvert à public ou à guest (-AvecDroitsPublics). Tout utilisateur de msdb qui peut créer
                  un travail se sert alors de ce compte Windows.
       Pourquoi : XACT_ABORT est coupé le temps de l'appel. Les procédures de Microsoft attrapent là une erreur sans
                  gravité, qui condamnerait quand même la transaction (erreur 3930, vue au banc au retrait d'un
                  accès).
    #>
    param([Parameter(Mandatory = $true)]$Connexion)
    foreach ($a in @(
            Read-Msdb $Connexion '
                SELECT p.name AS proxy, l.flags AS genre, CASE l.flags
                    WHEN 2 THEN (SELECT r.name FROM sys.database_principals AS r WHERE r.sid = l.sid)
                    ELSE SUSER_SNAME(l.sid) END AS qui, l.sid AS sid
                FROM dbo.sysproxylogin AS l
                JOIN dbo.sysproxies AS p ON p.proxy_id = l.proxy_id
                ORDER BY p.name, l.flags;'
        )) {
        if (-not $a.qui) {
            Add-Point 3 'accès au proxy' $a.proxy 'Accès donné à un compte qui n''existe plus : non repris.'
            continue
        }
        $genre = @{ 0 = 'login'; 1 = 'rôle du serveur'; 2 = 'rôle de msdb' }[[int]$a.genre]
        $parametre = @{ 0 = '@login_name'; 1 = '@fixed_server_role'; 2 = '@msdb_role' }[[int]$a.genre]
        $l = New-Lot
        $n = Get-TexteLot $l $a.proxy 'nvarchar(128)'
        $q = $(if ([int]$a.genre -eq 0) { Add-Compte $l $a.qui } else { Get-TexteLot $l $a.qui 'nvarchar(256)' })
        $sid = 'SUSER_SID({0}, 0)' -f $q
        if ([int]$a.genre -eq 2) { $sid = '(SELECT r.sid FROM sys.database_principals AS r WHERE r.name = {0})' -f $q }
        # Pour certains groupes Windows, sp_sqlagent_is_srvrolemember essaie EXECUTE AS LOGIN, échoue et attrape l'erreur. Avec
        # XACT_ABORT, cette erreur attrapée condamnerait quand même la transaction (3930, vu au banc au retrait d'un accès ;
        # BUILTIN\Users, lui, passe sur une 2016) : coupé le temps de l'appel.
        $l.Corps.Add('SET XACT_ABORT OFF;')
        $l.Corps.Add((
            ('IF NOT EXISTS (SELECT 1 FROM dbo.sysproxylogin AS l JOIN dbo.sysproxies AS p ON p.proxy_id = ' +
                'l.proxy_id WHERE p.name = {0} AND l.flags = {1} AND l.sid = {2})') -f
                $n, [int]$a.genre, $sid
        ))
        $l.Corps.Add(('    EXEC dbo.sp_grant_login_to_proxy @proxy_name = {0}, {1} = {2};' -f $n, $parametre, $q))
        $l.Corps.Add('SET XACT_ABORT ON;')
        $b = @(New-Besoin 'proxy' $a.proxy)
        if ([int]$a.genre -eq 0) { $b += New-Besoin 'login' $a.qui }
        elseif ([int]$a.genre -eq 2) { $b += New-Besoin 'utilisateur' $a.qui }
        $nom = '{0} / {1}' -f $a.proxy, $a.qui
        $mode = 'auto'
        if ([int]$a.genre -eq 2 -and 'public', 'guest' -contains $a.qui) {
            $mode = 'droits-publics'
            Add-Point 2 'accès au proxy' $nom (
                'Ouvert à tous les utilisateurs de msdb : quiconque peut créer un travail lance des programmes sous le ' +
                'compte Windows de ce proxy. Non remis sans votre accord.'
            ) 'Mieux vaut nommer les logins qui en ont besoin (sp_grant_login_to_proxy). Sinon : -AvecDroitsPublics.'
        }
        elseif ([int]$a.genre -eq 0 -and (Test-GroupeTresLarge $a.sid)) {
            Add-Point 2 'accès au proxy' $nom (
                'Donné à un groupe Windows qui réunit presque tout le monde : quiconque y est et peut créer un travail lance des programmes ' +
                'sous le compte Windows de ce proxy. Repris tel quel.'
            ) 'Mieux vaut nommer les logins qui en ont besoin : sp_revoke_login_from_proxy, puis sp_grant_login_to_proxy.'
        }
        Add-Element 'accès au proxy' $nom ([ordered]@{ 'genre' = $genre }) '50-proxys' $l $b $mode $a.proxy -Cles @(
            $a.proxy, $parametre, $a.qui
        )
    }
}

function Read-FamilleReglagesAgent {
    <#
       Réglages de SQL Server Agent, et son rôle multiserveur.
       Lit      : le registre, par master.dbo.xp_instance_regread, comme le fait Microsoft ; systargetservers.
       Écrit    : 96-reglages-agent.sql, joué en dernier : il cite un profil et un opérateur qui doivent déjà
                  exister.
       Pourquoi : la procédure sp_get_sqlagent_properties de msdb n'est pas appelée. Un propriétaire de msdb a pu la
                  remplacer.
       Pas repris, mais cités : serveur maître, alias du serveur, transfert d'événements, « net send », et ce que
                  signale Add-PointsReglagesAgent.
    #>
    param([Parameter(Mandatory = $true)]$Connexion)
    $entiers = @(
        'RestartSQLServer', 'JobHistoryMaxRows', 'JobHistoryMaxRowsPerJob', 'ErrorLoggingLevel', 'MonitorAutoStart',
        'JobShutdownTimeout', 'LoginTimeout', 'IdleCPUPercent', 'IdleCPUDuration', 'OemErrorLog',
        'AlertReplaceRuntimeTokens', 'CoreEngineMask', 'UseDatabaseMail', 'AlertNotificationMethod',
        'AlertPagerSendSubjectOnly'
    )
    $textes = @(
        'ErrorLogFile', 'ErrorMonitor', 'ServerHost', 'MSXServerName', 'DatabaseMailProfile', 'AlertFailSafeOperator',
        'AlertForwardingServer', 'AlertPagerToTemplate', 'AlertPagerCCTemplate', 'AlertPagerSubjectTemplate',
        'NonAlertableErrors'
    )
    $sql = New-Object System.Text.StringBuilder
    foreach ($x in $entiers) {
        [void]$sql.AppendLine((
            "DECLARE @{0} int; EXEC master.dbo.xp_instance_regread N'HKEY_LOCAL_MACHINE', N'SOFTWARE\Microsoft\MSSQLServer\SQLServerAgent', N'{0}', @{0} OUTPUT, N'no_output';" -f
                $x
        ))
    }
    foreach ($x in $textes) {
        [void]$sql.AppendLine((
            "DECLARE @{0} nvarchar(4000); EXEC master.dbo.xp_instance_regread N'HKEY_LOCAL_MACHINE', N'SOFTWARE\Microsoft\MSSQLServer\SQLServerAgent', N'{0}', @{0} OUTPUT, N'no_output';" -f
                $x
        ))
    }
    [void]$sql.AppendLine(
        'SELECT ' + (@(($entiers + $textes) | ForEach-Object { '@{0} AS {0}' -f $_ }) -join ', ') + ';'
    )
    $r = @(Invoke-Requete -Connexion $Connexion -Sql $sql.ToString())[0]
    $v = {
        param($Nom, $Defaut)
        if ($null -eq $r.$Nom) { return $Defaut }
        return $r.$Nom
    }
    $repos = 0
    if ($null -ne $r.CoreEngineMask -and ([int]$r.CoreEngineMask -band 32) -ne 32) { $repos = 1 }
    $un = { param($c, $d) [ordered]@{ 'valeur' = [int](& $v $c $d) } }
    # Historique illimité (-1) : le nombre de lignes par travail ne sert plus, et SQL Server 2025 l'écrit à 0. L'ancien a pu garder 100 :
    # ce n'est pas une différence (instmsdb.sql 2025, ligne 7793 ; relecture 1.2, T10).
    $lignesHistorique = [int](& $v 'JobHistoryMaxRows' 1000)
    $parTravail = $(if ($lignesHistorique -eq -1) { 0 } else { [int](& $v 'JobHistoryMaxRowsPerJob' 100) })
    $jetons = [int](& $v 'AlertReplaceRuntimeTokens' 0)
    $profil = [string]$r.DatabaseMailProfile
    $secours = [string]$r.AlertFailSafeOperator
    $reglages = @(
        @{
            N = 'jobhistory_max_rows (historique des travaux)'
            P = [ordered]@{
                'jobhistory_max_rows' = $lignesHistorique
                'jobhistory_max_rows_per_job' = $parTravail
            }
        }
        @{ N = 'errorlogging_level (détail du journal)'; P = (& $un 'ErrorLoggingLevel' 7) }
        @{ N = 'job_shutdown_timeout (délai d''arrêt des travaux)'; P = (& $un 'JobShutdownTimeout' 15) }
        @{ N = 'login_timeout (délai de connexion)'; P = (& $un 'LoginTimeout' 30) }
        @{
            N = 'cpu_poller_enabled (processeur au repos)'
            P = [ordered]@{
                'actif' = $repos
                'pourcentage' = [int](& $v 'IdleCPUPercent' 10)
                'secondes' = [int](& $v 'IdleCPUDuration' 600)
            }
        }
        @{ N = 'sqlserver_restart (relance du moteur)'; P = (& $un 'RestartSQLServer' 1) }
        @{ N = 'monitor_autostart (relance de l''Agent)'; P = (& $un 'MonitorAutoStart' 0) }
        @{
            N = 'alert_replace_runtime_tokens (jetons des alertes)'
            P = (& $un 'AlertReplaceRuntimeTokens' 0)
            M = $(if ($jetons) { 'jetons' } else { 'auto' })
        }
        @{
            N = 'DatabaseMailProfile (messagerie de l''Agent)'
            P = [ordered]@{ 'actif' = [int](& $v 'UseDatabaseMail' 0); 'profil' = $profil }
            B = (New-Besoin 'profil' $profil)
        }
        @{
            N = 'AlertFailSafeOperator (opérateur de secours)'
            P = [ordered]@{ 'opérateur' = $secours; 'méthode' = [int](& $v 'AlertNotificationMethod' 0) }
            B = (New-Besoin 'opérateur' $secours)
        }
    )
    foreach ($g in $reglages) {
        $m = 'auto'
        if ($g.M) { $m = $g.M }
        Add-Element 'réglage de l''Agent' $g.N $g.P '96-reglages-agent' (
            New-LotReglage 'réglage de l''Agent' $g.N $g.P
        ) @($g.B) $m '' @{} -SansTransaction
    }
    if ($jetons) {
        Add-Point 2 'réglage de l''Agent' 'alert_replace_runtime_tokens' (
            'Le remplacement des jetons dans les travaux lancés par une alerte était actif. Il laisse un texte du journal ' +
            'Windows entrer dans une commande : non remis sans votre accord.'
        ) 'Si des travaux emploient un jeton d''alerte comme A-MSG : Import-Msdb -AvecJetonsAlerte.'
    }
    $cibles = [int](@(Read-Msdb $Connexion 'SELECT COUNT(*) AS n FROM dbo.systargetservers;')[0].n)
    $role = 1
    if ($cibles -gt 0) { $role = 3 } elseif ($r.MSXServerName) { $role = 2 }
    Add-Element 'réglage de l''Agent' 'sqlagent_type (rôle multiserveur)' ([ordered]@{
        'valeur' = @{ 1 = '1 (serveur seul)'; 2 = '2 (serveur cible)'; 3 = '3 (serveur maître)' }[$role]
    }) '' $null @() 'manuel'
    if ($role -eq 3) {
        Add-Point 2 'réglage de l''Agent' 'sqlagent_type (rôle multiserveur)' (
            'Cette instance est un serveur maître, avec {0} serveur(s) cible(s). Ce rôle n''est pas repris.' -f $cibles
        ) 'Désinscrire les cibles, puis les inscrire auprès du nouveau maître (sp_msx_enlist).'
    }
    if ($r.ServerHost) {
        Add-Point 2 'réglage de l''Agent' 'local_host_server (alias du serveur)' (
            'Alias du serveur local : {0}. Non repris.' -f $r.ServerHost
        ) 'Propriétés de l''Agent, page Connexion, si l''alias existe sur le nouveau serveur.'
    }
    if ($r.MSXServerName) {
        Add-Point 2 'réglage de l''Agent' 'MSXServerName (serveur maître)' (
            'Ce serveur obéit au serveur maître {0}. Non repris.' -f $r.MSXServerName
        ) 'sp_msx_enlist sur le nouveau serveur ; le maître doit être au moins de la même version.'
    }
    if ($r.AlertForwardingServer) {
        Add-Point 2 'réglage de l''Agent' 'AlertForwardingServer (transfert d''événements)' (
            'Les événements sont transmis à {0}. Non repris.' -f $r.AlertForwardingServer
        ) 'Propriétés de l''Agent, page Avancé.'
    }
    if ($r.ErrorMonitor) {
        Add-Point 3 'réglage de l''Agent' 'error_recipient (net send)' (
            'Prévient {0} par net send, disparu des Windows récents. Non repris.' -f $r.ErrorMonitor
        )
    }
    Add-PointsReglagesAgent $r
    Read-DemarrageAgent $Connexion
}

function Read-DemarrageAgent {
    <#
       Mode de démarrage du service SQL Server Agent : comparé, jamais changé. C'est un réglage de Windows, pas de msdb.
       Lit      : sys.dm_server_services.
       Pourquoi : un Agent qui ne démarre pas tout seul ne lance plus rien après un redémarrage (banc, C3). Il est cherché par son
                  programme : son nom est traduit, « Agent SQL Server » sur un serveur français (banc, K2).
    #>
    param([Parameter(Mandatory = $true)]$Connexion)
    $nom = 'auto_start (démarrage du service)'
    foreach ($x in @(
            Invoke-Requete $Connexion '
                SELECT s.servicename AS nom, s.startup_type AS demarrage, s.status AS etat
                FROM sys.dm_server_services AS s
                WHERE UPPER(s.filename) LIKE N''%SQLAGENT%'';'
        )) {
        # 2 : démarrage automatique.
        $seul = [int]$x.demarrage -eq 2
        Add-Element 'réglage de l''Agent' $nom ([ordered]@{ 'valeur' = [string][int]$seul }) '' $null @() 'manuel'
        Add-Point 3 'réglage de l''Agent' $nom (
            'Sur l''ancien serveur, SQL Server Agent {0} avec Windows. Réglage de Windows, non repris.' -f
                $(if ($seul) { 'démarre' } else { 'ne démarrait pas' })
        ) 'Sur le nouveau, le mettre en démarrage automatique (SQL Server Configuration Manager) si les travaux doivent partir.'
    }
}

function Add-PointsReglagesAgent {
    <#
       Cite les réglages de l'Agent que ce script ne remet pas, et seulement s'ils s'écartent de l'origine.
       -Registre : la ligne lue par Read-FamilleReglagesAgent.
       Pourquoi : un réglage tu manque un jour sans que personne sache pourquoi. Pour les messages exclus des alertes
                  et le format des récepteurs d'appel, Microsoft n'a pas de procédure de lecture : on donne la valeur.
    #>
    param([Parameter(Mandatory = $true)]$Registre)
    $r = $Registre
    if ($null -ne $r.NonAlertableErrors -and ([string]$r.NonAlertableErrors -replace '\s', '') -ne '1204,4002') {
        Add-Point 2 'réglage de l''Agent' 'NonAlertableErrors (messages qui ne déclenchent jamais d''alerte)' (
            'Vaut « {0} » ; d''origine : « 1204,4002 ». Non repris.' -f $r.NonAlertableErrors
        ) ('Valeur du registre, sous SQLServerAgent : à recopier si vous comptez sur elle, puis redémarrer l''Agent. Sans ' +
            'elle, d''autres alertes peuvent partir.')
    }
    $format = @(
        if ($r.AlertPagerToTemplate) { 'À « {0} »' -f $r.AlertPagerToTemplate }
        if ($r.AlertPagerCCTemplate) { 'Cc « {0} »' -f $r.AlertPagerCCTemplate }
        if ($r.AlertPagerSubjectTemplate) { 'objet « {0} »' -f $r.AlertPagerSubjectTemplate }
        if ([int]$r.AlertPagerSendSubjectOnly) { 'objet seul, sans le texte' }
    )
    if ($format.Count) {
        Add-Point 3 'réglage de l''Agent' 'format des messages aux récepteurs d''appel' (
            '{0}. Non repris : Microsoft annonce le retrait des récepteurs d''appel.' -f ($format -join ', ')
        ) 'Propriétés de l''Agent, page Système d''alerte, si un opérateur en emploie encore un.'
    }
    if ([int]$r.OemErrorLog) {
        Add-Point 3 'réglage de l''Agent' 'oem_errorlog (journal sans Unicode)' (
            'Le journal de l''Agent était écrit dans la page de codes OEM. Non repris.'
        ) 'Si un outil lit ce journal : EXEC msdb.dbo.sp_set_sqlagent_properties @oem_errorlog = 1;'
    }
    if ($r.ErrorLogFile -and $r.ErrorLogFile -notmatch '\\Log\\SQLAGENT\.OUT\z') {
        Add-Point 3 'réglage de l''Agent' 'errorlog_file (journal de l''Agent)' (
            'Le journal était écrit dans « {0} ». Non repris : le nouveau serveur garde son propre dossier.' -f $r.ErrorLogFile
        ) 'Propriétés de l''Agent, page Général, si un outil de surveillance le lit à cet endroit.'
    }
}
#endregion 12-Famille-Agent

#region 13-Famille-Courriel
<#
    13-Famille-Courriel.ps1 : Database Mail.

    Comptes, profils, accès et réglages de la messagerie. Les mots de passe SMTP ne se lisent pas : ils sont à
    ressaisir.

    Chargé par 00-Charger.ps1. Ce fichier ne fait rien seul.
#>

function Read-ReglagesCourriel {
    <#
       Réglages généraux de Database Mail (taille des pièces jointes, extensions interdites...).
       Lit      : sysmail_configuration.
       Écrit    : 40-messagerie.sql.
    #>
    param([Parameter(Mandatory = $true)]$Connexion)
    foreach ($g in @(
            Read-Msdb $Connexion '
                SELECT c.paramname AS nom, c.paramvalue AS valeur, c.description
                FROM dbo.sysmail_configuration AS c
                ORDER BY c.paramname;'
        )) {
        Add-Element 'réglage du courriel' $g.nom ([ordered]@{ 'valeur' = [string]$g.valeur }) '40-messagerie' (
            New-LotReglage 'réglage du courriel' $g.nom @{ 'valeur' = [string]$g.valeur }
        )
    }
}

function Read-ComptesCourriel {
    <#
       Comptes de Database Mail : serveur SMTP, port, chiffrement, adresse.
       Lit      : sysmail_account, sysmail_server.
       Écrit    : 40-messagerie.sql. Le mot de passe SMTP ne se lit pas : il est cité « à refaire ».
       Pourquoi : la colonne timeout est cherchée avant d'être lue. Microsoft l'a ajoutée après coup ; une msdb peu
                  mise à jour peut ne pas l'avoir.
    #>
    param([Parameter(Mandatory = $true)]$Connexion)
    $delai = 'CONVERT(int, NULL)'
    if ($null -ne (
            Get-Scalaire $Connexion '
                SELECT c.column_id
                FROM sys.columns AS c
                WHERE c.object_id = OBJECT_ID(N''dbo.sysmail_server'') AND c.name = N''timeout'';'
        )) { $delai = 's.timeout' }
    foreach ($a in @(
            Read-Msdb $Connexion ('
                SELECT a.name, a.description, a.email_address, a.display_name, a.replyto_address, s.servertype,
                    s.servername, s.port, s.username, s.use_default_credentials AS identite_service, s.enable_ssl,
                    {0} AS timeout, CASE WHEN s.credential_id IS NULL THEN 0 ELSE 1 END AS mot_de_passe
                FROM dbo.sysmail_account AS a
                LEFT JOIN dbo.sysmail_server AS s ON s.account_id = a.account_id
                ORDER BY a.name;' -f $delai)
        )) {
        $l = New-Lot
        $n = Get-TexteLot $l $a.name 'nvarchar(128)'
        $commun = ('@account_name = {0}, @email_address = {1}, @display_name = {2}, @replyto_address = {3}, ' +
            '@description = {4}, @mailserver_name = {5}, @mailserver_type = {6}, @port = {7}, @username = {8}, ' +
            '@use_default_credentials = {9}, @enable_ssl = {10}') -f
            $n, (Get-TexteLot $l $a.email_address 'nvarchar(128)'), (Get-TexteLot $l $a.display_name 'nvarchar(128)'),
            (Get-TexteLot $l $a.replyto_address 'nvarchar(128)'), (Get-TexteLot $l $a.description 'nvarchar(256)'),
            (Get-TexteLot $l $a.servername 'nvarchar(128)'), (Get-TexteLot $l $a.servertype 'nvarchar(128)'),
            (Get-EntierLot $a.port), (Get-TexteLot $l $a.username 'nvarchar(128)'), [int][bool]$a.identite_service,
            [int][bool]$a.enable_ssl
        $l.Corps.Add(('IF NOT EXISTS (SELECT 1 FROM dbo.sysmail_account WHERE name = {0})' -f $n))
        $l.Corps.Add('BEGIN')
        $l.Corps.Add(('    EXEC dbo.sysmail_add_account_sp {0};' -f $commun))
        if ($null -ne $a.timeout) {
            $l.Corps.Add((
                '    EXEC dbo.sysmail_update_account_sp {0}, @timeout = {1}, @no_credential_change = 1;' -f
                    $commun, (Get-EntierLot $a.timeout)
            ))
        }
        $l.Corps.Add('END;')
        $pr = [ordered]@{
            'adresse' = [string]$a.email_address
            'nom affiché' = [string]$a.display_name
            'réponse' = [string]$a.replyto_address
            'serveur' = [string]$a.servername
            'port' = [string]$a.port
            'genre' = [string]$a.servertype
            'compte' = [string]$a.username
            'identité du service' = [string][int][bool]$a.identite_service
            'TLS' = [string][int][bool]$a.enable_ssl
            'délai' = [string]$a.timeout
            'description' = [string]$a.description
        }
        Add-Element 'compte de courriel' $a.name $pr '40-messagerie' $l
        Add-PointAncienServeur 'compte de courriel' $a.name ([string]$a.servername) 'Son relais de courriel'
        if ([string]$a.servername -match '^(?i:localhost|127\.0\.0\.1|::1|\(local\)|\.)$') {
            Add-Point 2 'compte de courriel' $a.name (
                'Son relais de courriel est la machine elle-même ({0}).' -f $a.servername
            ) 'Installer un relais SMTP sur le nouveau serveur, ou donner l''adresse d''un autre à ce compte.'
        }
        if ($a.username) {
            Add-Point 2 'compte de courriel' $a.name (
                ('Le mot de passe SMTP du compte {0} ne peut pas être lu : aucun courriel ne partira par ce compte ' +
                    'avant sa saisie.') -f
                    $a.username
            ) 'Import-Msdb -SaisirSecrets, ou SSMS : Management, Database Mail, Manage accounts.'
        }
        if ($a.identite_service) {
            Add-Point 3 'compte de courriel' $a.name (
                ('S''identifie avec le compte de service du moteur : c''est le compte du NOUVEAU serveur qui se ' +
                    'présentera à {0}.') -f
                    $a.servername
            ) 'L''autoriser sur le serveur de courriel.'
        }
        if ([string]$a.servername -match '(?i)office365\.com$|outlook\.com$') {
            Add-Point 1 'compte de courriel' $a.name ('Exchange Online retire l''identification SMTP par mot de passe à partir de janvier 2027, ' +
                'et Database Mail ne connaît pas OAuth 2.0.') 'Prévoir un relais SMTP avant la bascule.'
        }
    }
}

function Read-ProfilsCourriel {
    <#
       Profils de Database Mail.
       Lit      : sysmail_profile.
       Écrit    : 40-messagerie.sql.
    #>
    param([Parameter(Mandatory = $true)]$Connexion)
    foreach ($p in @(
            Read-Msdb $Connexion 'SELECT p.name, p.description FROM dbo.sysmail_profile AS p ORDER BY p.name;'
        )) {
        $l = New-Lot
        $n = Get-TexteLot $l $p.name 'nvarchar(128)'
        $l.Corps.Add(('IF NOT EXISTS (SELECT 1 FROM dbo.sysmail_profile WHERE name = {0})' -f $n))
        $l.Corps.Add((
            '    EXEC dbo.sysmail_add_profile_sp @profile_name = {0}, @description = {1};' -f
                $n, (Get-TexteLot $l $p.description 'nvarchar(256)')
        ))
        Add-Element 'profil de courriel' $p.name ([ordered]@{
            'description' = [string]$p.description
        }) '40-messagerie' $l
    }
}

function Read-ComptesDesProfils {
    <#
       Comptes que chaque profil essaie, dans l'ordre.
       Lit      : sysmail_profileaccount, sysmail_profile, sysmail_account.
       Écrit    : 40-messagerie.sql.
    #>
    param([Parameter(Mandatory = $true)]$Connexion)
    foreach ($p in @(
            Read-Msdb $Connexion '
                SELECT p.name AS profil, a.name AS compte, pa.sequence_number AS rang
                FROM dbo.sysmail_profileaccount AS pa
                JOIN dbo.sysmail_profile AS p ON p.profile_id = pa.profile_id
                JOIN dbo.sysmail_account AS a ON a.account_id = pa.account_id
                ORDER BY p.name, pa.sequence_number;'
        )) {
        $l = New-Lot
        $n = Get-TexteLot $l $p.profil 'nvarchar(128)'
        $c = Get-TexteLot $l $p.compte 'nvarchar(128)'
        $l.Corps.Add((
            ('IF NOT EXISTS (SELECT 1 FROM dbo.sysmail_profileaccount AS pa JOIN dbo.sysmail_profile AS p ON ' +
                'p.profile_id = pa.profile_id JOIN dbo.sysmail_account AS a ON a.account_id = pa.account_id WHERE ' +
                'p.name = {0} AND a.name = {1})') -f
                $n, $c
        ))
        $l.Corps.Add((
            ('    EXEC dbo.sysmail_add_profileaccount_sp @profile_name = {0}, @account_name = {1}, ' +
                '@sequence_number = {2};') -f
                $n, $c, (Get-EntierLot $p.rang)
        ))
        Add-Element 'compte du profil' ('{0} / {1}' -f $p.profil, $p.compte) ([ordered]@{
            'rang' = [string]$p.rang
        }) '40-messagerie' $l @((New-Besoin 'profil' $p.profil), (New-Besoin 'compte' $p.compte)) -Cles @(
            $p.profil, $p.compte
        )
    }
}

function Read-AccesAuxProfils {
    <#
       Qui a le droit d'envoyer un courriel par chaque profil, et lequel est le sien par défaut.
       Lit      : sysmail_principalprofile, sysmail_profile, sys.database_principals.
       Écrit    : 40-messagerie.sql. Un profil public attend votre accord (-AvecDroitsPublics).
       Pas repris, mais cité : un profil donné à un rôle. La procédure de Microsoft le refuse (erreur 14607), et Database Mail
       ne regarde que les utilisateurs et les groupes Windows (instmsdb.sql 2025, lignes 21963 et 24316).
    #>
    param([Parameter(Mandatory = $true)]$Connexion)
    foreach ($p in @(
            Read-Msdb $Connexion '
                SELECT p.name AS profil, CASE WHEN pp.principal_sid = 0x00 THEN N''public'' ELSE d.name END AS qui,
                    CASE WHEN pp.principal_sid = 0x00 THEN 1 ELSE 0 END AS public_, pp.is_default AS defaut,
                    RTRIM(d.type) AS genre
                FROM dbo.sysmail_principalprofile AS pp
                JOIN dbo.sysmail_profile AS p ON p.profile_id = pp.profile_id
                LEFT JOIN sys.database_principals AS d ON d.sid = pp.principal_sid AND pp.principal_sid <> 0x00
                ORDER BY pp.is_default DESC, p.name;'
        )) {
        $qui = [string]$p.qui
        if (-not $qui) {
            Add-Point 3 'accès au profil' $p.profil 'Accès donné à un utilisateur qui n''existe plus : non repris.'
            continue
        }
        if (-not $p.public_ -and 'U', 'S', 'G', 'E' -notcontains [string]$p.genre) {
            $nom = '{0} / {1}' -f $p.profil, $qui
            Add-Element 'accès au profil' $nom ([ordered]@{}) '' $null @() 'manuel'
            Add-Point 2 'accès au profil' $nom (
                'Donné à un rôle : Database Mail n''en tient pas compte, et SQL Server refuse de le redonner ainsi.'
            ) 'Donner le profil à chaque utilisateur, ou à un groupe Windows, avec sysmail_add_principalprofile_sp.'
            continue
        }
        $l = New-Lot
        $n = Get-TexteLot $l $p.profil 'nvarchar(128)'
        $u = Get-TexteLot $l $qui 'nvarchar(128)'
        $sid = $(
            if ($p.public_) { '0x00' }
            else { ('(SELECT d.sid FROM sys.database_principals AS d WHERE d.name = {0})' -f $u) }
        )
        $l.Corps.Add((
            ('IF NOT EXISTS (SELECT 1 FROM dbo.sysmail_principalprofile AS pp JOIN dbo.sysmail_profile AS p ON ' +
                'p.profile_id = pp.profile_id WHERE p.name = {0} AND pp.principal_sid = {1})') -f
                $n, $sid
        ))
        # Un compte n'a qu'un profil par défaut : la procédure de Microsoft retire l'ancien sans le dire (instmsdb.sql 2025, ligne
        # 23064). S'il y en a déjà un ici, il le reste (3e relecture, R6).
        $defaut = '0'
        if ($p.defaut) {
            $defaut = '@defaut'
            $l.Declarations.Add((
                    ('DECLARE @defaut bit = CASE WHEN EXISTS (SELECT 1 FROM dbo.sysmail_principalprofile AS x ' +
                        'WHERE x.is_default = 1 AND x.principal_sid = {0}) THEN 0 ELSE 1 END;') -f $sid
                ))
        }
        $l.Corps.Add((
            ('    EXEC dbo.sysmail_add_principalprofile_sp @profile_name = {0}, @principal_name = {1}, ' +
                '@is_default = {2};') -f
                $n, $u, $defaut
        ))
        $mode = 'auto'
        if ($p.public_) { $mode = 'droits-publics' }
        Add-Element 'accès au profil' ('{0} / {1}' -f $p.profil, $qui) ([ordered]@{
            'défaut' = [string][int][bool]$p.defaut
        }) '40-messagerie' $l @(
            (New-Besoin 'profil' $p.profil), $(if (-not $p.public_) { New-Besoin 'utilisateur' $qui })
        ) $mode -Cles @($p.profil, $qui)
        if ($p.public_) {
            Add-Point 2 'accès au profil' $p.profil (
                'Profil de courriel public : tout membre de DatabaseMailUserRole peut envoyer des courriels avec lui. ' +
                'Non remis sans votre accord.'
            ) 'Préférer un accès par utilisateur ; sinon Import-Msdb -AvecDroitsPublics.'
        }
    }
}
#endregion 13-Famille-Courriel

#region 14-Famille-Horaires
<#
    14-Famille-Horaires.ps1 : Horaires de l'Agent.

    Deux horaires peuvent porter le même nom : on les reconnaît à leur identifiant, à défaut à tout ce qu'ils
    disent.

    Chargé par 00-Charger.ps1. Ce fichier ne fait rien seul.
#>

$script:Frequence = @(
    'freq_type', 'freq_interval', 'freq_subday_type', 'freq_subday_interval', 'freq_relative_interval',
    'freq_recurrence_factor', 'active_start_date', 'active_end_date', 'active_start_time', 'active_end_time'
)

function Get-TexteFrequence {
    <# Rend la fréquence d'un horaire en une ligne, pour la comparer. #>
    param($H)
    $f = ''
    foreach ($k in $script:Frequence) {
        if ($f) { $f += ' ' }
        $f += $k + '=' + [string]$H.$k
    }
    return $f
}

function Get-RechercheHoraire {
    <#
       Rend le T-SQL qui retrouve un horaire sur la cible, et son propriétaire.
       Pourquoi : d'abord par son identifiant d'origine (schedule_uid), que l'import conserve. À défaut, s'il a été
                  recréé par un autre outil : nom ET fréquence ET état ET propriétaire, puis son rang parmi les
                  horaires en tout point semblables. Le nom seul confond deux horaires différents, que msdb
                  autorise.
    #>
    param($Lot, $H, [string]$Variable)
    $nom = Get-TexteLot $Lot $H.name 'nvarchar(128)'
    $p = Add-Proprietaire $Lot $H.proprietaire $H.owner_sid
    $f = ''
    foreach ($k in $script:Frequence) {
        if ($f) { $f += ' AND ' }
        $f += 's.' + $k + ' = ' + [string][int]$H.$k
    }
    return [pscustomobject]@{
        Nom = $nom
        Proprietaire = $p
        Sql = (
            ('SELECT {0} = s.schedule_id FROM dbo.sysschedules AS s WHERE s.schedule_uid = {6};' + "`r`n" +
                'IF {0} IS NULL SELECT {0} = x.schedule_id FROM (SELECT s.schedule_id, ' +
                'ROW_NUMBER() OVER (ORDER BY s.schedule_id) AS rang FROM dbo.sysschedules AS s WHERE s.name = {1} ' +
                'AND s.enabled = {2} AND s.owner_sid = SUSER_SID({3}, 0) AND {4}) AS x WHERE x.rang = {5};') -f
                $Variable, $nom, (Get-EntierLot $H.enabled), $p, $f, $H.rang, (Get-GuidLot $H.uid)
        )
    }
}

function Read-Horaires {
    <#
       Rend tous les horaires, chacun avec son rang parmi les horaires en tout point semblables.
       Lit      : sysschedules.
    #>
    param([Parameter(Mandatory = $true)]$Connexion)
    $vus = @{}
    foreach ($h in @(
            Read-Msdb $Connexion (
                '
                    SELECT s.schedule_id, CONVERT(varchar(36), s.schedule_uid) AS uid, s.name, s.enabled, s.owner_sid,
                        {0} AS proprietaire, {1}
                    FROM dbo.sysschedules AS s
                    ORDER BY s.schedule_id;' -f
                    ($script:NomProprio -f 's.owner_sid'),
                    (@($script:Frequence | ForEach-Object { 's.' + $_ }) -join ', ')
            )
        )) {
        $cle = '{0}|{1}|{2}|{3}' -f $h.name, $h.enabled, (Get-HexaLot $h.owner_sid), (Get-TexteFrequence $h)
        $vus[$cle] = 1 + [int]$vus[$cle]
        Add-Member -InputObject $h -NotePropertyName 'rang' -NotePropertyValue $vus[$cle] -Force
        $h
    }
}

function Test-HoraireMicrosoft {
    <#
       Dit si un horaire est livré par Microsoft. Il est alors déjà sur la cible, sous un identifiant propre à
       chaque serveur : on le retrouve par son nom (relecture, S3).
       Son nom exact, tel que l'écrit instmsdb.sql (lignes 30124, 36106 à 36161, 42424) : un horaire à vous, « syspolicy_purge_maison »,
       est repris comme les autres.
    #>
    param([string]$Nom)
    return ($Nom -match '^(CollectorSchedule_Every_\d+(min|h)|RunAsSQLAgentServiceStartSchedule|syspolicy_purge_history_schedule)$')
}

function Read-FamilleHoraires {
    <#
       Horaires, même ceux qu'aucun travail n'emploie.
       Lit      : la liste rendue par Read-Horaires.
       Écrit    : 60-horaires.sql. L'identifiant d'origine est repris.
       Cité     : un horaire dont le propriétaire n'existe plus ; il n'est jamais donné à « sa » sans vous.
    #>
    param(
        [Parameter(Mandatory = $true)]$Connexion,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$Horaires
    )
    foreach ($h in $Horaires) {
        if (Test-HoraireMicrosoft $h.name) { continue }
        $l = New-Lot
        $r = Get-RechercheHoraire $l $h '@horaire'
        $l.Corps.Add(('DECLARE @horaire int, @uid uniqueidentifier = {0};' -f (Get-GuidLot $h.uid)))
        $l.Corps.Add($r.Sql)
        $l.Corps.Add('IF @horaire IS NULL')
        $l.Corps.Add((
            ('    EXEC dbo.sp_add_schedule @schedule_name = {0}, @enabled = {1}, {2}, @owner_login_name = {3}, ' +
                '@schedule_uid = @uid;') -f
                $r.Nom,
                (Get-EntierLot $h.enabled),
                (@($script:Frequence | ForEach-Object { '@{0} = {1}' -f $_, (Get-EntierLot $h.$_) }) -join ', '),
                $r.Proprietaire
        ))
        $pr = [ordered]@{
            'actif' = [string]$h.enabled
            'propriétaire' = (Get-NomProprietaire $h.proprietaire $h.owner_sid)
        }
        foreach ($f in $script:Frequence) { $pr[$f] = [string]$h.$f }
        Add-Element 'horaire' $h.name $pr '60-horaires' $l @(
            New-BesoinProprietaire $h.proprietaire $h.owner_sid
        ) -Cles @($h.name, [string]$h.uid)
        $cycle = $(
            if ([int]$h.freq_type -eq 4) { [int]$h.freq_interval }
            elseif (8, 16, 32 -contains [int]$h.freq_type) { [int]$h.freq_recurrence_factor }
            else { 1 }
        )
        if ($cycle -gt 1) {
            Add-Point 3 'horaire' $h.name (
                ('Revient tous les {0} jours, semaines ou mois. Sa date de départ est reprise telle quelle ; que le tour ' +
                    'suivant tombe le même jour sur le nouveau serveur n''a pas été essayé.') -f $cycle
            ) 'Après la réactivation, comparer la prochaine date des deux serveurs (SSMS, Job Activity Monitor).'
        }
        if ($null -eq $h.proprietaire) {
            Add-Point 2 'horaire' $h.name (
                'Son propriétaire n''existe plus (SID {0}).' -f (Get-HexaLot $h.owner_sid)
            ) 'Choisir un remplaçant dans CORRESPONDANCES.csv ; l''horaire ne sera jamais donné à « sa » sans vous.'
        }
    }
}
#endregion 14-Famille-Horaires

#region 15-Famille-Travaux
<#
    15-Famille-Travaux.ps1 : Travaux de l'Agent, leurs étapes et leurs horaires.

    Un travail est créé en entier ou pas du tout, et toujours DÉSACTIVÉ.

    Chargé par 00-Charger.ps1. Ce fichier ne fait rien seul.
#>

function Get-NatureTravail {
    <#
       Dit si un travail a été créé par une fonction de SQL Server (réplication, CDC, Log Shipping, collecteur...),
       et ce qu'il faut faire alors. Rend $null pour un travail ordinaire.
       Pourquoi : rejoué seul, ce travail serait une coquille que la fonction ignore. Ceux de la réplication et de CDC sont
                  reconnus à ce qu'ils exécutent, jamais à leur seul nom ni à leur catégorie (relecture, D16). Les autres le sont
                  au nom ou à la catégorie que Microsoft leur donne toujours ; leur T-SQL est gardé dans l'annexe.
    #>
    param($T, [object[]]$Etapes, [string[]]$LogShipping)
    if ($T.name -like 'syspolicy_check_schedule_*') {
        return @('stratégies', 'La stratégie planifiée le recrée elle-même, sous le même nom.')
    }
    if ([int]$T.originating_server_id -ne 0) {
        return @(
            'serveur maître (MSX)',
            ('Travail envoyé par un serveur maître : il n''est pas recréé comme travail local. ' +
                'Réinscrire le nouveau serveur auprès du maître, qui le renverra.')
        )
    }
    if ([int]$T.distants -gt 0) {
        return @(
            'multiserveur',
            ('Travail destiné à des serveurs cibles : réinscrire les cibles, ' +
                'puis recréer le travail (son T-SQL est dans 99-annexe-non-rejoue.sql).')
        )
    }
    # Reconnus à ce qu'ils exécutent.
    if (@($Etapes | Where-Object { [string]$_.command -match '(?i)\bsp_MScdc_(capture|cleanup)_job\b' }).Count) {
        return @(
            'capture de données (CDC)', 'Dans la base migrée avec KEEP_CDC : sys.sp_cdc_add_job, qui recrée ce travail.'
        )
    }
    if (@(
            $Etapes |
                Where-Object {
                    'Snapshot', 'LogReader', 'Distribution', 'Merge', 'QueueReader' -contains $_.subsystem -or
                    [string]$_.command -match '(?i)\b(sp_MShistory_cleanup|sp_MSdistribution_cleanup|sp_expired_subscription_cleanup|sp_MSreinit_failed_subscriptions|sp_replication_agent_checkup|sp_replmonitorrefreshjob|sp_MSsubscription_cleanup|sp_mergemetadataretentioncleanup)\b'
                }
        ).Count) { return @('réplication', 'Recréer la réplication par ses scripts : elle recréera ce travail.') }
    if ([string]$T.categorie -like 'Log Shipping*' -or $LogShipping -contains [string]$T.job_id) {
        return @(
            'Log Shipping',
            'Reconfigurer le Log Shipping (T-SQL dans 99-annexe-non-rejoue.sql) : il recréera ce travail.'
        )
    }
    if ([string]$T.categorie -eq 'Data Collector' -or
        $T.name -match '^collection_set_\d+_(?:noncached_collect_and_upload|collection|upload)$') {
        return @(
            'collecteur de données', 'Démarrer l''ensemble de collecte sur le nouveau serveur : il recréera ce travail.'
        )
    }
    if ($T.name -like 'sysutility_*') { return @('Utility', 'Réinscrire l''instance auprès du point de contrôle.') }
    if ($T.name -eq 'SSIS Server Maintenance Job') { return @('catalogue SSISDB', 'Recréé avec le catalogue SSISDB.') }
    if ($T.name -eq 'Database Mirroring Monitor Job') {
        return @(
            'mise en miroir',
            'Recréé par la mise en miroir ; elle est déconseillée, préférer un groupe de disponibilité.'
        )
    }
    return $null
}

$script:MotifChemin = '(?i)"(?<c>[a-z]:\\[^"\r\n]+|\\\\[^"\r\n]+)"|''(?<c>[a-z]:\\[^''\r\n]+|\\\\[^''\r\n]+)''|(?<![\w"''])(?<c>[a-z]:\\[^\s"''<>|,;]+|\\\\[^\s"''<>|,;\\]+\\[^\s"''<>|,;]+)'

function Get-CheminCite {
    <#
       Rend les chemins de fichiers cités dans des textes : lecteur local ou partage réseau, avec ou sans
       guillemets.
    #>
    param([AllowNull()][string[]]$Textes)
    @(
        foreach ($t in $Textes) {
            foreach ($m in [regex]::Matches([string]$t, $script:MotifChemin)) {
                $m.Groups['c'].Value.Trim().TrimEnd('.', ')', ']')
            }
        }
    ) |
        Where-Object { $_ } |
        Sort-Object -Unique
}

$script:RechercheInterrompue = $false

$script:MotifsServeur = & {
    $nom = '(?:\[(?:[^\]\r\n]|\]\]){1,128}\]|[A-Za-z_][\w$#@-]{0,127})'
    $vide = '(?:\[(?:[^\]\r\n]|\]\]){0,128}\]|[\w$#@]{0,128})'
    foreach ($m in "(?<![\w.\]])(?<s>$nom)\.$vide\.$vide\.$nom", "(?i)\bOPENQUERY\s*\(\s*(?<s>$nom)\s*,",
        "(?i)\)\s*AT\s+(?<s>$nom)") {
        New-Object System.Text.RegularExpressions.Regex (
            $m, [System.Text.RegularExpressions.RegexOptions]::None, [timespan]::FromSeconds(5)
        )
    }
}

function Get-ServeurCite {
    <#
       Rend les serveurs liés nommés dans une commande T-SQL : noms à quatre parties, OPENQUERY, EXECUTE ... AT, et
       serveurs liés connus.
       Pourquoi : une première partie qui est le nom d'une base (base.schéma.table.colonne) n'est pas un serveur.
       Échoue   : jamais. Une commande trop complexe arrête la recherche, et $script:RechercheInterrompue le dit.
    #>
    param([AllowEmptyString()][string]$Texte, [string[]]$Lies = @(), [string[]]$Bases = @())
    $trouves = New-Object System.Collections.Generic.List[string]
    foreach ($r in $script:MotifsServeur) {
        try {
            foreach ($m in $r.Matches($Texte)) {
                $s = $m.Groups['s'].Value
                if ($s.StartsWith('[')) { $s = $s.Substring(1, $s.Length - 2).Replace(']]', ']') }
                if ($Bases -notcontains $s -and -not $trouves.Contains($s)) { $trouves.Add($s) }
            }
        }
        catch {
            $script:RechercheInterrompue = $true
            continue
        }
    }
    foreach ($s in $Lies) {
        if (-not $trouves.Contains($s) -and
            [regex]::IsMatch($Texte, '(?i)(?<![\w-])' + [regex]::Escape($s) + '(?![\w-])')) { $trouves.Add($s) }
    }
    return $trouves.ToArray()
}

function Get-TexteNotification {
    <#
       Rend « niveau/opérateur », ou « 0/ » si l'opérateur a été supprimé : la notification attendue est alors «
       aucune », et le rapport le dit.
    #>
    param([AllowNull()]$Niveau, [AllowNull()]$Operateur)
    if ([int]$Niveau -gt 0 -and $Operateur) { return ('{0}/{1}' -f $Niveau, $Operateur) }
    return '0/'
}

function Read-FamilleTravaux {
    <#
       Travaux de l'Agent, avec leurs étapes et leurs horaires.
       Lit      : voir Get-ContexteTravaux.
       Écrit    : 61-travaux.sql, un lot par travail : créé en entier ou pas du tout, et toujours DÉSACTIVÉ. Un travail créé par
                  une fonction de SQL Server va dans l'annexe, pour lecture.
       Cité     : mot de passe dans une commande, propriétaire ou opérateur disparu, étape sans proxy, ActiveX, chemins,
                  serveurs liés.
    #>
    param(
        [Parameter(Mandatory = $true)]$Connexion,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$Horaires,
        [Parameter(Mandatory = $true)]$Infos
    )
    $x = Get-ContexteTravaux $Connexion $Horaires $Infos
    foreach ($t in $x.Travaux) {
        $siens = @($x.Attaches[[string]$t.job_id] | Where-Object { $_ })
        if ($t.name -eq 'syspolicy_purge_history') { Add-PointPurge $t $siens }
        else { Read-Travail $t $siens $x }
    }
    Add-PointsMaster $x
}

function Add-PointsMaster {
    <#
       Cite ce que des travaux prennent dans master : procédures ajoutées par vos équipes, unités de sauvegarde.
       Pourquoi : une base se recopie, master non. Une solution de maintenance s'y installe souvent : ses travaux seraient recréés,
                  réactivés, puis échoueraient, sauvegardes comprises (audit fonctionnel, D29 et D31).
    #>
    param($X)
    $qui = {
        param($Travaux)
        $l = @($Travaux | Select-Object -Unique | ForEach-Object { '« {0} »' -f (ConvertTo-NomCite $_) })
        (@($l | Select-Object -First 5) -join ', ') + $(if ($l.Count -gt 5) { ' et {0} autre(s)' -f ($l.Count - 5) })
    }
    foreach ($p in $X.DansMaster.Keys) {
        Add-Point 2 'procédure de master' $p (
            'Ajoutée par vos équipes dans master, que la migration des bases ne recopie pas. Appelée par {0}.' -f (& $qui $X.DansMaster[$p])
        ) 'L''installer sur le nouveau serveur avant de réactiver ces travaux : sans elle, ils échoueront.'
    }
    foreach ($u in $X.UnitesCitees.Keys) {
        $d = $X.Unites[$u]
        Add-Point 2 'unité de sauvegarde' $u (
            'Déclarée dans master ({0}), que la migration des bases ne recopie pas. Employée par {1}.' -f
                (ConvertTo-NomCite $d.chemin), (& $qui $X.UnitesCitees[$u])
        ) 'La recréer sur le nouveau serveur avant de réactiver ces travaux : sp_addumpdevice.'
    }
}

function Get-ProprietairesAdmin {
    <#
       Dit, pour chaque propriétaire de travaux, s'il est administrateur de ce serveur : nom -> 1 ou 0. « sa » n'y est pas : il l'est
       partout.
       Pourquoi : un login se migre souvent sans son rôle, ou en trouve un autre. L'import compare : Show-ProprietairesDechus et
                  Show-ProprietairesPromus (audit fonctionnel, D44 ; audit de la 1.4).
       Échoue   : connexion perdue seulement. Un domaine qui ne répond pas laisse le compte de côté ; après une minute, les suivants
                  aussi : l'export n'attend pas pour cela.
    #>
    param($Connexion, [object[]]$Travaux)
    $r = @{}
    $chrono = [System.Diagnostics.Stopwatch]::StartNew()
    $noms = @($Travaux | Where-Object { $_.proprietaire -and (Get-HexaLot $_.owner_sid) -ne '0x01' } | ForEach-Object { [string]$_.proprietaire })
    foreach ($n in @($noms | Select-Object -Unique)) {
        if ($chrono.Elapsed.TotalSeconds -gt 60) { break }
        try {
            $x = [string](Get-Scalaire $Connexion 'SELECT IS_SRVROLEMEMBER(N''sysadmin'', @n);' @{ n = $n })
            if ('0', '1' -contains $x) { $r[$n] = [int]$x }
        }
        catch { if (-not (Test-ConnexionVive $Connexion)) { throw } }
    }
    return $r
}

# Un appel de procédure, commentaires et chaînes retirés. « EXEC (@x) » et « EXEC @p » n'en sont pas ; « EXECUTE AS » est écarté ensuite.
$script:MotifNomAppel = '(?:\[(?:[^\]]|\]\])+\]|"(?:[^"]|"")+"|[\w#$]+)'
$script:MotifAppel = New-Object System.Text.RegularExpressions.Regex (
    ('(?i)\bEXEC(?:UTE)?\s+(?:@[\w@#$]+\s*=\s*)?(?<n>~(?:\s*\.\s*~?){0,3})').Replace('~', $script:MotifNomAppel),
    [System.Text.RegularExpressions.RegexOptions]::None, [timespan]::FromSeconds(10)
)

function Get-ProceduresCitees {
    <#
       Rend les procédures de vos équipes qu'une étape appelle, « [base].[schéma].[nom] ».
       Lit      : le catalogue de la base citée, sur l'ancien serveur. Chaque nom n'y est cherché qu'une fois.
       Écartés  : un serveur lié, une procédure de Microsoft, un nom que le catalogue ne connaît pas, une base hors ligne.
    #>
    param($Connexion, $E, $X)
    $texte = [string]$E.command
    $base = [string]$E.database_name
    if ($E.subsystem -eq 'TSQL') {
        $texte = $script:JetonsSql.Replace($texte, [System.Text.RegularExpressions.MatchEvaluator] {
                param($j)
                if ($j.Groups['c'].Success) { ' ' } elseif ($j.Groups['s'].Success) { '''''' } else { $j.Value }
            })
    }
    elseif ($texte -match '(?i)\b(?:sqlcmd|osql|isql)\b') {
        # sqlcmd -d master -Q "EXECUTE [dbo].[DatabaseBackup] ..." : le guillemet n'entoure pas un nom.
        $base = [regex]::Match($texte, '(?i)\s-d\s*"?([^\s"]+)').Groups[1].Value
        $texte = $texte.Replace('"', ' ')
    }
    else { return }
    if (-not $base -or $X.Bases -notcontains $base) { $base = 'master' }
    foreach ($m in $script:MotifAppel.Matches($texte)) {
        $bouts = @('')
        foreach ($j in [regex]::Matches($m.Groups['n'].Value, $script:MotifNomAppel + '|\.')) {
            if ($j.Value -eq '.') { $bouts += '' } else { $bouts[$bouts.Count - 1] = Get-NomEcrit $j.Value }
        }
        $nom = $bouts[-1]
        if ($bouts.Count -gt 3 -or -not $nom -or 'AS', 'ON', 'TO', 'OWNER', 'sp_executesql' -contains $nom -or $nom.StartsWith('#')) { continue }
        $schema = $(if ($bouts.Count -ge 2) { $bouts[-2] } else { '' })
        $ou = $(if ($bouts.Count -eq 3 -and $bouts[0]) { $bouts[0] } else { $base })
        $p = Find-ProcedureAjoutee $Connexion $ou $schema $nom $X
        # Une procédure « sp_ » de master s'appelle depuis toutes les bases.
        if (-not $p -and $nom -like 'sp[_]*') { $p = Find-ProcedureAjoutee $Connexion 'master' $schema $nom $X }
        if ($p) { $p }
    }
}

function Find-ProcedureAjoutee {
    <# Rend « [base].[schéma].[nom] » si vos équipes ont ajouté cette procédure dans cette base de l'ancien serveur, sinon ''. #>
    param($Connexion, [string]$Base, [string]$Schema, [string]$Nom, $X)
    if ($X.Bases -notcontains $Base) { return '' }
    $cle = $Base + '|' + $Schema + '|' + $Nom
    if ($X.Procedures.ContainsKey($cle)) { return $X.Procedures[$cle] }
    $X.Procedures[$cle] = ''
    $crochets = { param($n) '[' + ([string]$n).Replace(']', ']]') + ']' }
    $q = '
        SELECT TOP (1) s.name AS schema_nom, o.name AS nom
        FROM {0}.sys.objects AS o
        JOIN {0}.sys.schemas AS s ON s.schema_id = o.schema_id
        WHERE o.name = @n AND (@s = N'''' OR s.name = @s) AND o.is_ms_shipped = 0
            AND o.type IN (''P'', ''PC'', ''X'', ''SN'')
        ORDER BY CASE s.name WHEN N''dbo'' THEN 0 ELSE 1 END;' -f (& $crochets $Base)
    try {
        $o = @(Invoke-Requete $Connexion $q @{ n = $Nom; s = $Schema } | Where-Object { $_ })
        if ($o.Count) { $X.Procedures[$cle] = '{0}.{1}.{2}' -f (& $crochets $Base), (& $crochets $o[0].schema_nom), (& $crochets $o[0].nom) }
    }
    catch { if (-not (Test-ConnexionVive $Connexion)) { throw } }
    return $X.Procedures[$cle]
}

function Add-CitationsMaster {
    <#
       Retient les procédures et les unités de sauvegarde qu'une étape emploie : l'import vérifiera qu'elles sont sur la cible.
       Échoue   : connexion perdue seulement. Une commande trop longue à examiner est dite : le travail, lui, est repris.
    #>
    param($Connexion, $E, $X, $V, [string]$Travail)
    if (-not $script:AvecScripts -or $V.Nature) { return }
    $citees = @()
    try { $citees = @(Get-ProceduresCitees $Connexion $E $X | Select-Object -Unique) }
    catch {
        if (-not (Test-ConnexionVive $Connexion)) { throw }
        $V.Alertes.Add((
                'Étape {0} : commande trop complexe, les procédures qu''elle appelle n''ont pas toutes été cherchées.' -f $E.step_id
            ))
    }
    foreach ($p in $citees) {
        if ($V.Procedures -notcontains $p) { $V.Procedures += $p }
        if ($p -notlike '[[]master].*') { continue }
        $nom = $p.Replace('].[', '.').Trim('[', ']').Replace(']]', ']')
        if (-not $X.DansMaster.Contains($nom)) { $X.DansMaster[$nom] = @() }
        $X.DansMaster[$nom] += $Travail
    }
    if ([string]$E.command -notmatch '(?i)\b(?:BACKUP|RESTORE)\b') { return }
    foreach ($u in $X.Unites.Keys) {
        $motif = '(?i)(?:\b(?:TO|FROM)\s+|,\s*)(?:\[' + [regex]::Escape($u.Replace(']', ']]')) + '\]|"' + [regex]::Escape($u) + '"|' + [regex]::Escape($u) + '(?![\w@#$]))'
        if (-not [regex]::IsMatch([string]$E.command, $motif)) { continue }
        if ($V.Unites -notcontains $u) { $V.Unites += $u }
        if (-not $X.UnitesCitees.Contains($u)) { $X.UnitesCitees[$u] = @() }
        $X.UnitesCitees[$u] += $Travail
    }
}

function Get-ContexteTravaux {
    <#
       Rend tout ce qu'il faut savoir pour lire les travaux, chaque table lue une seule fois :
         Travaux      les travaux eux-mêmes          Ids        leur nom, par identifiant
         Etapes       leurs étapes, par travail      Attaches   leurs horaires, par travail
         LogShipping  identifiants des travaux du Log Shipping
         Lies, Bases  serveurs liés et bases de l'ancien serveur : ce que les commandes peuvent citer
         Admins       propriétaires administrateurs  Unites     unités de sauvegarde (à l'export seulement)
         Procedures, DansMaster, UnitesCitees        ce que les étapes prennent hors de msdb, rempli en route
         Moi          les noms sous lesquels l'ancien serveur peut être cité
       Lit      : sysjobs, sysjobsteps, sysjobschedules, sysjobservers, syscategories, sysoperators, sysproxies, log_shipping_* ;
                  sys.servers et sys.databases.
    #>
    param($Connexion, [object[]]$Horaires, $Infos)
    $parHoraire = @{}
    foreach ($h in $Horaires) { $parHoraire[[int]$h.schedule_id] = $h }
    $attaches = @{}
    foreach ($a in @(
            Read-Msdb $Connexion '
                SELECT CONVERT(varchar(36), js.job_id) AS job_id, js.schedule_id
                FROM dbo.sysjobschedules AS js
                ORDER BY js.schedule_id;'
        )) {
        if (-not $attaches.ContainsKey($a.job_id)) { $attaches[$a.job_id] = @() }
        $attaches[$a.job_id] += $parHoraire[[int]$a.schedule_id]
    }
    $travaux = @(Read-ListeTravaux $Connexion)
    $ids = @{}
    foreach ($t in $travaux) { $ids[[string]$t.job_id] = [string]$t.name }
    $unites = @{}
    $admins = @{}
    if ($script:AvecScripts) {
        foreach ($d in @(Invoke-Requete $Connexion 'SELECT d.name AS nom, d.physical_name AS chemin FROM sys.backup_devices AS d;')) {
            if ($d -and $d.nom) { $unites[[string]$d.nom] = $d }
        }
        $admins = Get-ProprietairesAdmin $Connexion $travaux
    }
    return [pscustomobject]@{
        Travaux = $travaux
        Ids = $ids
        Etapes = (Read-ListeEtapes $Connexion)
        Attaches = $attaches
        LogShipping = @(Read-TravauxLogShipping $Connexion)
        Lies = @(
            Invoke-Requete $Connexion 'SELECT s.name AS nom FROM sys.servers AS s WHERE s.server_id > 0;' |
                ForEach-Object { [string]$_.nom }
        )
        Bases = @(
            Invoke-Requete $Connexion 'SELECT d.name AS nom FROM sys.databases AS d;' | ForEach-Object { [string]$_.nom }
        )
        Moi = @($Infos.serveur, $Infos.nom_interne, $Infos.machine | Where-Object { $_ } | Sort-Object -Unique)
        Admins = $admins
        Unites = $unites
        Procedures = @{}
        DansMaster = [ordered]@{}
        UnitesCitees = [ordered]@{}
        Connexion = $Connexion
    }
}

function Read-ListeTravaux {
    <#
       Rend les travaux, avec le nom de leur propriétaire, de leur catégorie et des opérateurs qu'ils préviennent.
       Pourquoi : à la place d'une description vide, sp_add_job écrit « No description available. » (message 14571), dans la langue
                  de celui qui crée. Les trois formes valent « aucune » : sans cela, le travail différerait pour toujours
                  (relecture 1.1, R22).
    #>
    param($Connexion)
    Read-Msdb $Connexion ('
        SELECT CONVERT(varchar(36), j.job_id) AS job_id, j.name, j.enabled, j.start_step_id,
            CASE WHEN j.description = N'''' OR EXISTS (SELECT 1 FROM sys.messages AS vide WHERE vide.message_id = 14571
                AND vide.text COLLATE Latin1_General_BIN2 = j.description COLLATE Latin1_General_BIN2) THEN NULL
                ELSE j.description END AS description,
            {1} AS categorie, j.owner_sid, {0} AS proprietaire, j.notify_level_eventlog,
            j.notify_level_email, j.notify_level_netsend, j.notify_level_page,
            oe.name AS op_email, ons.name AS op_netsend, op.name AS op_page, j.delete_level, j.originating_server_id,
            (SELECT COUNT(*) FROM dbo.sysjobservers AS v WHERE v.job_id = j.job_id AND v.server_id = 0) AS locaux,
            (SELECT COUNT(*) FROM dbo.sysjobservers AS v WHERE v.job_id = j.job_id AND v.server_id <> 0) AS distants
        FROM dbo.sysjobs AS j
        LEFT JOIN dbo.syscategories AS c ON c.category_id = j.category_id
        LEFT JOIN dbo.sysoperators AS oe ON oe.id = j.notify_email_operator_id
        LEFT JOIN dbo.sysoperators AS ons ON ons.id = j.notify_netsend_operator_id
        LEFT JOIN dbo.sysoperators AS op ON op.id = j.notify_page_operator_id
        ORDER BY j.name;' -f ($script:NomProprio -f 'j.owner_sid'), $script:NomCategorieSql)
}

function Read-ListeEtapes {
    <# Rend les étapes de tous les travaux, rangées par travail, dans l'ordre. #>
    param($Connexion)
    $r = @{}
    foreach ($e in @(
            Read-Msdb $Connexion '
                SELECT CONVERT(varchar(36), s.job_id) AS job_id, s.step_id, s.step_name, s.subsystem, s.command,
                    s.flags, s.additional_parameters, s.cmdexec_success_code, s.on_success_action,
                    s.on_success_step_id, s.on_fail_action, s.on_fail_step_id, s.server, s.database_name,
                    s.database_user_name, s.retry_attempts, s.retry_interval, s.os_run_priority, s.output_file_name,
                    s.proxy_id, p.name AS proxy
                FROM dbo.sysjobsteps AS s
                LEFT JOIN dbo.sysproxies AS p ON p.proxy_id = s.proxy_id
                ORDER BY s.job_id, s.step_id;'
        )) {
        if (-not $r.ContainsKey($e.job_id)) { $r[$e.job_id] = New-Object System.Collections.Generic.List[object] }
        $r[$e.job_id].Add($e)
    }
    return $r
}

function Read-TravauxLogShipping {
    <# Rend les identifiants des travaux que le Log Shipping a créés, côté principal et côté secondaire. #>
    param($Connexion)
    foreach ($p in @(
            Read-Msdb $Connexion '
                SELECT CONVERT(varchar(36), p.backup_job_id) AS id
                FROM dbo.log_shipping_primary_databases AS p;' -SiPresente
        )) { [string]$p.id }
    foreach ($s in @(
            Read-Msdb $Connexion '
                SELECT CONVERT(varchar(36), s.copy_job_id) AS copie, CONVERT(varchar(36), s.restore_job_id) AS reprise
                FROM dbo.log_shipping_secondary AS s;' -SiPresente
        )) {
        [string]$s.copie
        [string]$s.reprise
    }
}

function Add-PointPurge {
    <#
       Dit si le travail de purge des stratégies a été réglé autrement que d'origine.
       Pourquoi : Microsoft le crée sur chaque serveur. Il n'est donc pas repris, mais votre réglage serait perdu sans un mot.
    #>
    param($T, [object[]]$Horaires)
    $h = $(if ($Horaires.Count) { $Horaires[0] } else { $null })
    # D'origine : actif, tous les jours à 2 h.
    if ([int]$T.enabled -and $h -and [int]$h.enabled -and [int]$h.freq_type -eq 4 -and [int]$h.freq_interval -eq 1 -and
        [int]$h.active_start_time -eq 20000) { return }
    $etat = $(
        if (-not [int]$T.enabled) { 'désactivé' }
        elseif (-not $h) { 'sans horaire' }
        else { Get-TexteFrequence $h }
    )
    Add-Point 3 'travail' $T.name (
        'Travail de Microsoft réglé autrement que d''origine : {0}. Non repris.' -f $etat
    ) 'Refaire ce réglage dans SSMS si vous y tenez.'
}

function Read-Travail {
    <#
       Prépare la reprise d'un travail : son lot, ses éléments dans l'inventaire, et ce qu'il faut en dire.
       Le lot fait tout dans une transaction : travail, étapes, étape de départ, horaires, rattachement au serveur.
       Ce qu'on apprend en route tient dans $v :
         Besoins   ce que la cible doit avoir         Alertes   phrases pour « À savoir »
         Masques   étapes à mot de passe              Obscures  étapes qu'on ne sait pas examiner
         ARelire   étapes qui citent un compte, sans mot de passe reconnu ; Restes, celles où il en reste peut-être un autre
         Paquets   paquets SSIS lancés                Chemins, Serveurs   ce que les commandes citent
         Options   options du serveur dont elles se servent
         Procedures, Unites   ce qu'elles prennent dans d'autres bases, et dans master
    #>
    param($T, [object[]]$Horaires, $X)
    $etapes = @()
    if ($X.Etapes.ContainsKey($T.job_id)) { $etapes = $X.Etapes[$T.job_id].ToArray() }
    $nature = Get-NatureTravail -T $T -Etapes $etapes -LogShipping $X.LogShipping
    $v = [pscustomobject]@{
        Besoins = (New-Object System.Collections.Generic.List[object])
        Alertes = (New-Object System.Collections.Generic.List[string])
        Chemins = (New-Object System.Collections.Generic.List[string])
        Serveurs = (New-Object System.Collections.Generic.List[string])
        Masques = @()
        ARelire = @()
        Restes = @()
        Obscures = @()
        Paquets = @()
        Options = @()
        Procedures = @()
        Unites = @()
        Nature = $nature
    }
    $l = New-Lot
    Add-EnTeteTravail $l $T $v
    foreach ($e in $etapes) {
        Add-EtapeTravail $l $e $X $v
        Add-CitationsMaster $X.Connexion $e $X $v ([string]$T.name)
    }
    if ([int]$T.start_step_id -gt 1) {
        $l.Corps.Add((
                'EXEC dbo.sp_update_job @job_id = @travail, @start_step_id = {0};' -f (Get-EntierLot $T.start_step_id)
            ))
    }
    foreach ($h in $Horaires) { Add-HoraireTravail $l $h $v }
    if ([int]$T.locaux -gt 0) {
        $l.Corps.Add('EXEC dbo.sp_add_jobserver @job_id = @travail, @server_name = N''(local)'';')
    }
    elseif ([int]$T.distants -eq 0) {
        $v.Alertes.Add('N''est rattaché à aucun serveur sur l''ancien : il n''y partait jamais. Repris tel quel.')
    }
    $l.Corps.Add('END;')
    Add-ElementsTravail $l $T $etapes $Horaires $X $v
    Add-PointsTravail $T $v
}

function Add-EnTeteTravail {
    <#
       Ajoute au lot la création du travail, sans ses étapes : nom, propriétaire, catégorie, qui prévenir.
       Pourquoi : un opérateur supprimé ne peut plus être prévenu. SQL Server couperait la notification sans le dire ; ici, elle
                  est coupée et citée.
    #>
    param($Lot, $T, $V)
    $n = Get-TexteLot $Lot $T.name 'nvarchar(128)'
    $p = Add-Proprietaire $Lot $T.proprietaire $T.owner_sid
    $b = New-BesoinProprietaire $T.proprietaire $T.owner_sid
    if ($b) { $V.Besoins.Add($b) }
    $categorie = Get-CategorieLot $T.categorie
    if ($categorie) { $V.Besoins.Add((New-Besoin 'catégorie' $categorie 'JOB')) }
    $notif = ''
    foreach ($x in @(
            @('email', $T.notify_level_email, $T.op_email),
            @('netsend', $T.notify_level_netsend, $T.op_netsend),
            @('page', $T.notify_level_page, $T.op_page)
        )) {
        $niveau = [int]$x[1]
        if ($niveau -gt 0 -and -not $x[2]) {
            $V.Alertes.Add('Prévenait un opérateur supprimé : cette notification est coupée.')
            $niveau = 0
        }
        $notif += (', @notify_level_{0} = {1}' -f $x[0], $niveau)
        if ($niveau -gt 0) {
            $notif += (', @notify_{0}_operator_name = {1}' -f $x[0], (Get-TexteLot $Lot $x[2] 'nvarchar(128)'))
            $V.Besoins.Add((New-Besoin 'opérateur' $x[2]))
        }
    }
    $Lot.Corps.Add(('IF NOT EXISTS (SELECT 1 FROM dbo.sysjobs WHERE name = {0})' -f $n))
    $Lot.Corps.Add('BEGIN')
    $Lot.Corps.Add('DECLARE @travail uniqueidentifier, @horaire int, @moi sysname = @@SERVERNAME;')
    $Lot.Corps.Add((
            ('EXEC dbo.sp_add_job @job_name = {0}, @enabled = 0, @description = {1}, @category_name = {2}, ' +
                '@owner_login_name = {3}, @notify_level_eventlog = {4}{5}, @delete_level = {6}, ' +
                '@job_id = @travail OUTPUT;') -f
                $n,
                (Get-TexteLot $Lot (Hide-Secret ([string]$T.description)) 'nvarchar(512)'),
                (Get-TexteLot $Lot $categorie 'nvarchar(128)'),
                $p,
                (Get-EntierLot $T.notify_level_eventlog),
                $notif,
                (Get-EntierLot $T.delete_level)
        ))
}

function Get-TextesEtape {
    <#
       Rend la commande, les paramètres et le fichier de sortie d'une étape, mots de passe masqués, et note l'étape dans
       $V.Masques, $V.Restes, $V.ARelire ou $V.Obscures.
       Pourquoi : un texte qu'on ne sait pas examiner jusqu'au bout ne s'écrit ni ne se rejoue. Son travail reste à faire à la
                  main.
    #>
    param($E, $V)
    $commande = Hide-Commande ([string]$E.command) ([string]$E.subsystem)
    $extra = $E.additional_parameters
    $sortie = $E.output_file_name
    if ($null -ne $extra) { $extra = Hide-Commande ([string]$extra) 'ligne' }
    if ($null -ne $sortie) { $sortie = Hide-Commande ([string]$sortie) 'ligne' }
    if (($null -eq $commande -and $E.command) -or ($null -eq $extra -and $E.additional_parameters) -or
        ($null -eq $sortie -and $E.output_file_name)) {
        $V.Obscures += [int]$E.step_id
        $commande = [string]$commande
    }
    elseif ($commande -cne [string]$E.command -or [string]$extra -cne [string]$E.additional_parameters -or
        [string]$sortie -cne [string]$E.output_file_name) {
        $V.Masques += [int]$E.step_id
        # Le reste de l'étape passe par le même filet qu'une étape sans mot de passe reconnu : les lignes où rien n'a été masqué.
        $autres = ''
        if ($E.subsystem -ne 'TSQL') { $autres = @(($commande -split '\r?\n') | Where-Object { -not $_.Contains($script:Marque) }) -join "`r`n" }
        if ((Test-ValeurRestante $commande ([string]$E.subsystem)) -or (Test-CommandeARelire $autres ([string]$E.subsystem))) {
            $V.Restes += [int]$E.step_id
        }
    }
    elseif (Test-CommandeARelire $commande ([string]$E.subsystem)) { $V.ARelire += [int]$E.step_id }
    return [pscustomobject]@{ Commande = $commande; Extra = $extra; Sortie = $sortie }
}

function Add-EtapeTravail {
    <#
       Ajoute une étape au lot, avec ses besoins et ce qu'il faut en dire.
       Pourquoi : la commande, le fichier de sortie et le serveur passent par Add-TexteAdaptable : CORRESPONDANCES.csv peut les
                  changer à l'import. Une étape sous proxy coupe XACT_ABORT, pour la raison dite dans Read-AccesProxy.
    #>
    param($Lot, $E, $X, $V)
    $textes = Get-TextesEtape $E $V
    Add-CitationsEtape $E $textes $X $V
    $commande = $(if ($textes.Commande) { Add-TexteAdaptable $Lot $textes.Commande } else { Get-TexteLot $Lot $textes.Commande })
    $sortie = $(if ($textes.Sortie) { Add-TexteAdaptable $Lot $textes.Sortie 200 } else { 'NULL' })
    $serveur = Get-ServeurEtape $Lot $E $X $V

    if ($E.proxy) { $Lot.Corps.Add('SET XACT_ABORT OFF;') }
    # Une seule ligne : Read-EtapesLot relit les étapes dans le lot, ligne par ligne.
    $Lot.Corps.Add((
            ('EXEC dbo.sp_add_jobstep @job_id = @travail, @step_id = {0}, @step_name = {1}, @subsystem = {2}, ' +
                '@command = {3}, @flags = {4}, @additional_parameters = {5}, @cmdexec_success_code = {6}, ' +
                '@on_success_action = {7}, @on_success_step_id = {8}, @on_fail_action = {9}, ' +
                '@on_fail_step_id = {10}{11}, @database_name = {12}, @database_user_name = {13}, ' +
                '@retry_attempts = {14}, @retry_interval = {15}, @os_run_priority = {16}, @output_file_name = {17}, ' +
                '@proxy_name = {18};') -f
                (Get-EntierLot $E.step_id), (Get-TexteLot $Lot $E.step_name 'nvarchar(128)'),
                (Get-TexteLot $Lot $E.subsystem 'nvarchar(40)'), $commande, (Get-EntierLot $E.flags),
                (Get-TexteLot $Lot $textes.Extra), (Get-EntierLot $E.cmdexec_success_code),
                (Get-EntierLot $E.on_success_action), (Get-EntierLot $E.on_success_step_id),
                (Get-EntierLot $E.on_fail_action), (Get-EntierLot $E.on_fail_step_id), $serveur,
                (Get-TexteLot $Lot $E.database_name 'nvarchar(128)'),
                (Get-TexteLot $Lot $E.database_user_name 'nvarchar(128)'), (Get-EntierLot $E.retry_attempts),
                (Get-EntierLot $E.retry_interval), (Get-EntierLot $E.os_run_priority), $sortie,
                (Get-TexteLot $Lot $E.proxy 'nvarchar(128)')
        ))
    if ($E.proxy) { $Lot.Corps.Add('SET XACT_ABORT ON;') }
    Add-BesoinsEtape $E $V
    Add-AlertesEtape $E $X $V
}

function Get-ServeurEtape {
    <#
       Rend le paramètre @server de l'étape, ou '' s'il n'en faut pas.
       Pourquoi : il ne sert qu'à Analysis Services et à la réplication. Ailleurs, SQL Server l'ignore ou veut un serveur
                  déclaré. L'ancien nom du serveur est remplacé par celui du nouveau.
    #>
    param($Lot, $E, $X, $V)
    if (-not $E.server -or $E.subsystem -eq 'TSQL') { return '' }
    $analyse = $E.subsystem -like 'ANALYSIS*'
    if ($X.Moi -contains [string]$E.server -and -not $analyse) {
        $V.Alertes.Add(('Étape {0} : l''ancien nom du serveur est remplacé par celui du nouveau.' -f $E.step_id))
        return ', @server = @moi'
    }
    if ($analyse) {
        $V.Alertes.Add((
                'Étape {0} : vise le serveur Analysis Services {1}, à vérifier.' -f $E.step_id, (ConvertTo-NomCite $E.server)
            ))
    }
    else { $V.Besoins.Add((New-Besoin 'serveur' $E.server)) }
    return (', @server = {0}' -f (Add-TexteAdaptable $Lot $E.server 128))
}

function Add-CitationsEtape {
    <#
       Relève ce qu'une étape cite hors de msdb : lecteurs, partages, serveurs liés, nom de l'ancien serveur.
       Écrit    : $V.Chemins et $V.Serveurs, que l'import vérifiera sur la cible ; $script:TextesCites, les valeurs que
                  CORRESPONDANCES.csv proposera de remplacer.
    #>
    param($E, $Textes, $X, $V)
    $cites = New-Object System.Collections.Generic.List[string]
    foreach ($c in @(Get-CheminCite $Textes.Commande) + @($Textes.Sortie | Where-Object { $_ })) {
        $V.Chemins.Add([string]$c)
        if ([string]$c -match '^([A-Za-z]:\\|\\\\[^\\]+\\)') { $cites.Add($Matches[1].ToUpperInvariant()) }
    }
    $tout = [string]$Textes.Commande + ' ' + [string]$Textes.Sortie
    foreach ($s in $X.Moi) {
        if (-not [regex]::IsMatch($tout, '(?i)(?<![\w-])' + [regex]::Escape($s) + '(?![\w-])')) { continue }
        $cites.Add($s)
        $V.Alertes.Add(('Étape {0} : le nom de l''ancien serveur, {1}, est écrit dans la commande.' -f $E.step_id, $s))
    }
    if ($E.subsystem -eq 'TSQL') {
        foreach ($s in @(Get-ServeurCite -Texte ([string]$Textes.Commande) -Lies $X.Lies -Bases $X.Bases)) {
            if ($X.Moi -contains $s) { continue }
            $cites.Add($s)
            if (-not $V.Serveurs.Contains($s)) { $V.Serveurs.Add($s) }
            if ($X.Lies -contains $s) { continue }
            $V.Alertes.Add((
                    'Étape {0} : interroge le serveur lié {1}, qui n''existe déjà plus sur l''ancien serveur.' -f
                        $E.step_id, (ConvertTo-NomCite $s)
                ))
        }
        if ($script:RechercheInterrompue) {
            $script:RechercheInterrompue = $false
            $V.Alertes.Add((
                    ('Étape {0} : commande trop complexe, la recherche des serveurs liés a été interrompue. ' +
                        'La relire à la main.') -f $E.step_id
                ))
        }
        if ($E.database_name -and $X.Bases -notcontains [string]$E.database_name) {
            $V.Alertes.Add((
                    'Étape {0} : sa base, {1}, n''existe déjà plus sur l''ancien serveur : le travail y échoue.' -f
                        $E.step_id, (ConvertTo-NomCite $E.database_name)
                ))
        }
    }
    # Un travail non repris n'a rien à remplacer.
    if ($V.Nature) { return }
    foreach ($c in @($cites | Select-Object -Unique)) { $script:TextesCites[$c] = 1 + [int]$script:TextesCites[$c] }
}

function Add-BesoinsEtape {
    <# Note ce que la cible doit avoir pour que l'étape soit acceptée : sous-système, base, utilisateur, proxy. #>
    param($E, $V)
    $V.Besoins.Add((New-Besoin 'sous-système' $E.subsystem))
    if ($E.subsystem -eq 'TSQL' -and $E.database_name) {
        $V.Besoins.Add((New-Besoin 'base' $E.database_name))
        if ($E.database_user_name) {
            $V.Besoins.Add((New-Besoin 'utilisateur de base' $E.database_user_name $E.database_name))
        }
    }
    if ($E.proxy) { $V.Besoins.Add((New-Besoin 'proxy' $E.proxy)) }
    elseif ($E.proxy_id) { $V.Besoins.Add((New-Besoin 'proxy' ('(proxy disparu {0})' -f $E.proxy_id))) }
}

# Jetons de l'Agent écrits sans macro ESCAPE_... : SQL Server refuse de lancer l'étape depuis 2005 SP1.
$script:MotifJetonNu = '\$\((?:A-(?:DBN|SVR|ERR|SEV|MSG)|DATE|INST|JOBID|JOBNAME|MACH|MSSA|OSCMD|SQLDIR|SQLLOGDIR|STEPCT|STEPID|' +
    'STEPNAME|SRVR|TIME|STRTTM|STRTDT)\)'

# Options du serveur coupées d'origine, et ce qui montre dans une commande T-SQL qu'elle s'en sert.
$script:OptionsCitees = [ordered]@{
    'xp_cmdshell' = '(?i)\bxp_cmdshell\b'
    'Ole Automation Procedures' = '(?i)\bsp_OA(?:Create|Method|GetProperty|SetProperty|Destroy|GetErrorInfo)\b'
    'Ad Hoc Distributed Queries' = '(?i)\bOPEN(?:ROWSET\s*\(\s*N?''|DATASOURCE\s*\()'
}

function Add-AlertesEtape {
    <#
       Dit ce qui peut surprendre dans une étape reprise : pas de proxy, ActiveX, sqlcmd et son chiffrement, identifiant d'un
       autre travail, jeton que SQL Server refuse. Retient aussi le paquet SSIS qu'elle lance, et les options du serveur dont
       elle se sert : l'import dira si elles sont coupées (3e relecture, R26).
    #>
    param($E, $X, $V)
    $commande = [string]$E.command
    if ($E.subsystem -eq 'TSQL') {
        foreach ($o in $script:OptionsCitees.Keys) {
            if ([regex]::IsMatch($commande, $script:OptionsCitees[$o]) -and $V.Options -notcontains $o) { $V.Options += $o }
        }
    }
    if ('CmdExec', 'PowerShell', 'SSIS', 'ActiveScripting' -contains $E.subsystem -and -not $E.proxy_id) {
        $V.Alertes.Add((
                'Étape {0} ({1}) sans proxy : elle tourne avec le compte du service SQL Server Agent.' -f
                    $E.step_id, $E.subsystem
            ))
    }
    if ($E.subsystem -eq 'ActiveScripting') {
        $V.Alertes.Add((
                ('Étape {0} : ActiveX n''existe plus depuis SQL Server 2016. À réécrire en PowerShell ; rien n''est ' +
                    'converti.') -f $E.step_id
            ))
    }
    if ($E.subsystem -eq 'SSIS') { $script:AvecSsis = $true }
    # Paquet de msdb, lancé par une étape SSIS ou par dtexec : /SQL "\Dossier\P", /SQL \Dossier\P, /DTS "\"\MSDB\Dossier\P\"".
    if ($E.subsystem -eq 'SSIS' -or $commande -match '(?i)\bdtexec\b') {
        foreach ($m in [regex]::Matches($commande, '(?i)[/-](?:SQL?|DTS?)\s+(?:(?:\\?")+(?<p>[^"]+?)\\?"|(?<p>[^\s"]+))')) {
            $V.Paquets += '\' + ($m.Groups['p'].Value.Trim('\') -replace '^(?i)MSDB\\', '').Trim('\')
        }
    }
    if ($commande -match $script:MotifClientNatif) { $V.Alertes.Add(('Étape {0} : {1}' -f $E.step_id, $script:PhraseClientNatif)) }
    if ($commande -match '(?i)\b(sqlcmd|bcp|osql)\b') {
        $V.Alertes.Add((
                ('Étape {0} : sqlcmd et bcp de SQL Server 2025 exigent par défaut une liaison chiffrée et un certificat ' +
                    'reconnu ; l''essayer avant la bascule.') -f $E.step_id
            ))
    }
    $jeton = [regex]::Match($commande, $script:MotifJetonNu)
    if ($jeton.Success) {
        $V.Alertes.Add((
                ('Étape {0} : le jeton {1} est écrit sans ESCAPE_... SQL Server refuse de lancer cette étape depuis 2005 ' +
                    'SP1 ; elle échoue donc déjà sur l''ancien serveur.') -f $E.step_id, $jeton.Value
            ))
    }
    $guid = '(?i)[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}'
    foreach ($m in [regex]::Matches($commande, $guid)) {
        if (-not $X.Ids.ContainsKey($m.Value.ToUpperInvariant())) { continue }
        $V.Alertes.Add((
                'Étape {0} : cite un travail par son identifiant, qui change à l''import.' -f $E.step_id
            ))
    }
}

function Add-HoraireTravail {
    <#
       Attache un horaire au travail.
       Pourquoi : un horaire livré par Microsoft est déjà sur la cible, sous un identifiant propre à chaque serveur. On le
                  retrouve par son nom (relecture, S3) ; les autres, par leur identifiant.
    #>
    param($Lot, $H, $V)
    if (Test-HoraireMicrosoft $H.name) {
        $sql = 'SELECT TOP (1) @horaire = s.schedule_id FROM dbo.sysschedules AS s WHERE s.name = {0} ORDER BY s.schedule_id;' -f
            (Get-TexteLot $Lot $H.name 'nvarchar(128)')
    }
    else { $sql = (Get-RechercheHoraire $Lot $H '@horaire').Sql }
    $Lot.Corps.Add('SET @horaire = NULL;')
    $Lot.Corps.Add($sql)
    $Lot.Corps.Add(
        'IF @horaire IS NULL THROW 50002, N''Horaire de ce travail absent : rejouer d''''abord 60-horaires.sql.'', 1;'
    )
    $Lot.Corps.Add('EXEC dbo.sp_attach_schedule @job_id = @travail, @schedule_id = @horaire;')
    $b = New-BesoinProprietaire $H.proprietaire $H.owner_sid
    if ($b) { $V.Besoins.Add($b) }
}

function Add-ElementsTravail {
    <#
       Ajoute à l'inventaire le travail, ses étapes et ses horaires.
       Écrit    : le lot du travail dans 61-travaux.sql ; dans l'annexe s'il a été créé par une fonction de SQL Server ; nulle
                  part si une de ses commandes n'a pas pu être examinée.
       Pourquoi : les étapes d'un travail qu'une fonction recrée portent des identifiants propres à chaque serveur. Les comparer
                  n'aurait pas de sens.
    #>
    param($Lot, $T, [object[]]$Etapes, [object[]]$Horaires, $X, $V)
    $pr = [ordered]@{
        'catégorie' = [string]$T.categorie
        'propriétaire' = (Get-NomProprietaire $T.proprietaire $T.owner_sid)
        'départ' = [string]$T.start_step_id
        'événement' = [string]$T.notify_level_eventlog
        'courriel' = (Get-TexteNotification $T.notify_level_email $T.op_email)
        'récepteur' = (Get-TexteNotification $T.notify_level_page $T.op_page)
        'net send' = (Get-TexteNotification $T.notify_level_netsend $T.op_netsend)
        'suppression' = [string]$T.delete_level
        'étapes' = [string]$Etapes.Count
        'serveur local' = [string]$T.locaux
        'description' = (Get-ResumeTexte $T.description)
    }
    $origine = @{ actif = [int]$T.enabled; masques = @($V.Masques) }
    if ($V.Paquets.Count) { $origine.paquets = @($V.Paquets | Select-Object -Unique) }
    if ($V.Chemins.Count) {
        $origine.chemins = @($V.Chemins | Select-Object -Unique -First 40 | ForEach-Object { Hide-Secret $_ })
    }
    if ($V.Serveurs.Count) { $origine.serveurs = $V.Serveurs.ToArray() }
    if ($V.Options.Count) { $origine.options = @($V.Options) }
    if ($V.Procedures.Count) { $origine.procedures = @($V.Procedures) }
    if ($V.Unites.Count) { $origine.unites = @($V.Unites) }
    if ($T.proprietaire -and $X.Admins.ContainsKey([string]$T.proprietaire)) {
        $origine.proprietaire_admin = [int]$X.Admins[[string]$T.proprietaire]
    }
    # 64 : au démarrage de l'Agent. -Reactiver devra le dire, car l'Agent tournera déjà (3e relecture, R10).
    if (@($Horaires | Where-Object { [int]$_.freq_type -eq 64 -and [int]$_.enabled }).Count) { $origine.demarrage = 1 }

    if ($V.Nature) {
        Add-Element 'travail' $T.name $pr '99-annexe-non-rejoue' $Lot $V.Besoins.ToArray() 'manuel' '' $origine
        return
    }
    if ($V.Obscures.Count) { Add-Element 'travail' $T.name $pr '' $null @() 'manuel' '' $origine }
    else { Add-Element 'travail' $T.name $pr '61-travaux' $Lot $V.Besoins.ToArray() 'auto' '' $origine }
    foreach ($e in $Etapes) {
        Add-Element 'étape' ('{0} / {1} {2}' -f $T.name, $e.step_id, $e.step_name) ([ordered]@{
                'sous-système' = ([string]$e.subsystem).ToUpperInvariant()
                'base' = [string]$e.database_name
                'utilisateur' = [string]$e.database_user_name
                'serveur' = $(if ($X.Moi -contains [string]$e.server) { '(ce serveur)' } else { [string]$e.server })
                'code' = [string]$e.cmdexec_success_code
                'succès' = ('{0}/{1}' -f $e.on_success_action, $e.on_success_step_id)
                'échec' = ('{0}/{1}' -f $e.on_fail_action, $e.on_fail_step_id)
                'essais' = ('{0}/{1}' -f $e.retry_attempts, $e.retry_interval)
                'priorité' = [string]$e.os_run_priority
                'options' = [string]$e.flags
                'sortie' = [string](Hide-Commande ([string]$e.output_file_name) 'ligne')
                'proxy' = [string]$e.proxy
                'commande' = (Get-ResumeCommande $e.command ([string]$e.subsystem))
                'paramètres' = (Get-ResumeCommande $e.additional_parameters 'ligne')
            }) '' $null @() 'auto' $T.name -Cles @($T.name, [string]$e.step_id)
    }
    foreach ($h in $Horaires) {
        Add-Element 'horaire du travail' ('{0} / {1}' -f $T.name, $h.name) ([ordered]@{
                'actif' = [string]$h.enabled
                'fréquence' = (Get-TexteFrequence $h)
            }) '' $null @() 'auto' $T.name
    }
}

function Add-PointsTravail {
    <# Écrit ce que l'administrateur doit savoir ou refaire pour ce travail. #>
    param($T, $V)
    if ($V.Nature) {
        Add-Point 2 'travail' $T.name (
            ('Créé par une fonction de SQL Server ({0}). Son T-SQL est dans 99-annexe-non-rejoue.sql, ' +
                'pour lecture.') -f $V.Nature[0]
        ) $V.Nature[1]
    }
    elseif ($V.Obscures.Count) {
        Add-Point 2 'travail' $T.name (
            ('Étape(s) {0} : la commande est trop complexe pour y chercher un mot de passe jusqu''au bout. ' +
                'Elle n''est ni écrite, ni rejouée.') -f ($V.Obscures -join ', ')
        ) ('Recopier ce travail depuis l''ancien serveur, avec SSMS (Script Job as), et retirer à la main tout mot de ' +
            'passe.')
    }
    if ($V.Masques.Count) {
        Add-Point 2 'travail' $T.name (
            ('Un mot de passe est écrit en clair dans la commande de l''étape {0}. Il est remplacé par {1} dans l''export : ' +
                'l''étape échouera tant qu''il manque.') -f ($V.Masques -join ', '), $script:Marque
        ) ('Relire aussi le reste de cette étape : un second mot de passe pourrait n''y être pas reconnu. Remettre le premier avec ' +
            'Import-Msdb -SaisirSecrets, ou mieux passer par un proxy ; puis le changer, car tout lecteur de msdb a pu le voir.')
    }
    if ($V.Restes.Count) {
        Add-Point 2 'travail' $T.name (
            ('L''étape {0} porte encore, à côté du mot de passe masqué, une valeur qui pourrait en être un autre. Elle est en clair dans ' +
                'l''export.') -f ($V.Restes -join ', ')
        ) 'Relire cette étape. Si c''en est un, garder le dossier d''export sous clé, puis le changer.'
    }
    if ($V.ARelire.Count) {
        Add-Point 2 'travail' $T.name (
            ('L''étape {0} cite un compte, une clé ou un jeton, et aucun mot de passe n''y a été reconnu. S''il y en a un, il est ' +
                'en clair dans l''export.') -f ($V.ARelire -join ', ')
        ) 'Relire cette étape. S''il y en a un, garder le dossier d''export sous clé, puis le changer.'
    }
    if ($null -eq $T.proprietaire) {
        Add-Point 2 'travail' $T.name (
            'Son propriétaire n''existe plus (SID {0}). Le travail ne sera pas donné à « sa » sans vous.' -f
                (Get-HexaLot $T.owner_sid)
        ) 'Choisir un remplaçant dans CORRESPONDANCES.csv, puis relancer l''import.'
    }
    if ($V.Nature) { return }
    foreach ($a in @($V.Alertes | Select-Object -Unique)) { Add-Point 3 'travail' $T.name $a }
    if ($V.Chemins.Count) {
        Add-Point 3 'travail' $T.name (
            'Cite des chemins à vérifier sur le nouveau serveur : {0}' -f
                (ConvertTo-NomCite ((@($V.Chemins | Select-Object -Unique -First 8)) -join ' ; '))
        ) 'Au besoin, remplacer un lecteur ou un partage dans CORRESPONDANCES.csv.'
    }
}
#endregion 15-Famille-Travaux

#region 16-Famille-Alertes
<#
    16-Famille-Alertes.ps1 : Alertes de l'Agent et messages d'erreur personnels.

    Une alerte est créée DÉSACTIVÉE : active, elle peut lancer un travail.

    Chargé par 00-Charger.ps1. Ce fichier ne fait rien seul.
#>

function Read-FamilleAlertes {
    <#
       Alertes de l'Agent, et qui elles préviennent.
       Lit      : sysalerts, sysnotifications, sysoperators, sysjobs, syscategories.
       Écrit    : 70-alertes.sql, toujours DÉSACTIVÉES : une alerte active peut lancer un travail.
    #>
    param([Parameter(Mandatory = $true)]$Connexion)
    $notifications = @(
        Read-Msdb $Connexion '
            SELECT a.name AS alerte, o.name AS operateur, n.notification_method AS methode
            FROM dbo.sysnotifications AS n
            JOIN dbo.sysalerts AS a ON a.id = n.alert_id
            JOIN dbo.sysoperators AS o ON o.id = n.operator_id
            ORDER BY a.name, o.name;'
    )
    $alertes = @(
        Read-Msdb $Connexion ('
            SELECT a.name, a.event_id, a.message_id, a.severity, a.enabled, a.delay_between_responses AS delai,
                a.notification_message AS message, a.include_event_description AS description_dans,
                a.database_name AS base, a.event_description_keyword AS mot_cle,
                a.performance_condition AS compteur, j.name AS travail, {0} AS categorie
            FROM dbo.sysalerts AS a
            LEFT JOIN dbo.sysjobs AS j ON j.job_id = a.job_id
            LEFT JOIN dbo.syscategories AS c ON c.category_id = a.category_id
            ORDER BY a.name;' -f $script:NomCategorieSql)
    )
    foreach ($a in $alertes) {
        Read-Alerte $Connexion $a @($notifications | Where-Object { $_.alerte -ceq $a.name })
    }
    # Numéros au-delà de 50000 : messages que vos équipes ont ajoutés dans master.
    $cites = @($alertes | ForEach-Object { [int]$_.message_id } | Where-Object { $_ -gt 50000 })
    Read-MessagesUtilisateur -Connexion $Connexion -Cites $cites
}

function Get-MessageJournalise {
    <#
       Rend « 1 » si SQL Server écrit ce message dans le journal Windows, « 0 » sinon, '' s'il n'existe pas.
       Pourquoi : une erreur qui n'y est pas écrite ne déclenche jamais d'alerte (relecture, D6). L'ancien serveur avait pu le
                  demander avec sp_altermessage ; ce réglage est dans master et ne voyage pas avec msdb.
    #>
    param($Connexion, [int]$Numero)
    return [string](
        Get-Scalaire $Connexion '
            SELECT MAX(CONVERT(int, m.is_event_logged))
            FROM sys.messages AS m
            WHERE m.message_id = CONVERT(int, @m);' @{ m = [string]$Numero }
    )
}

function Read-Alerte {
    <#
       Prépare la reprise d'une alerte et de ses notifications.
       Trois genres : sur un message ou une gravité, sur un compteur de performance, sur un événement WMI (event_id 8).
    #>
    param($Connexion, $A, [object[]]$Notifications = @())
    $wmi = ([int]$A.event_id -eq 8)
    $numero = [int]$A.message_id
    $journal = $(if (-not $wmi -and $numero -gt 0) { Get-MessageJournalise $Connexion $numero } else { '' })
    $l = New-Lot
    $b = New-Object System.Collections.Generic.List[object]
    $n = Get-TexteLot $l $A.name 'nvarchar(128)'
    $l.Corps.Add(('IF NOT EXISTS (SELECT 1 FROM dbo.sysalerts WHERE name = {0})' -f $n))
    $l.Corps.Add('BEGIN')
    $quand = Get-DeclencheurAlerte $l $A $wmi $b
    if ($A.travail) { $b.Add((New-Besoin 'travail' $A.travail)) }
    $categorie = Get-CategorieLot $A.categorie
    if ($categorie) { $b.Add((New-Besoin 'catégorie' $categorie 'ALERT')) }
    $l.Corps.Add((
            ('EXEC dbo.sp_add_alert @name = {0}, @enabled = 0, @delay_between_responses = {1}, ' +
                '@notification_message = {2}, @include_event_description_in = {3}, @job_name = {4}, ' +
                '@category_name = {5}{6};') -f
                $n,
                (Get-EntierLot $A.delai),
                (Get-TexteLot $l (Hide-Secret ([string]$A.message)) 'nvarchar(512)'),
                (Get-EntierLot $A.description_dans),
                (Get-TexteLot $l $A.travail 'nvarchar(128)'),
                (Get-TexteLot $l $categorie 'nvarchar(128)'),
                $quand
        ))
    foreach ($x in $Notifications) {
        $l.Corps.Add((
                'EXEC dbo.sp_add_notification @alert_name = {0}, @operator_name = {1}, @notification_method = {2};' -f
                    $n, (Get-TexteLot $l $x.operateur 'nvarchar(128)'), (Get-EntierLot $x.methode)
            ))
        $b.Add((New-Besoin 'opérateur' $x.operateur))
    }
    $l.Corps.Add('END;')

    $pr = [ordered]@{
        'message' = [string]$A.message_id
        'gravité' = [string]$A.severity
        'délai' = [string]$A.delai
        'description' = [string]$A.description_dans
        'base' = $(if ($wmi) { Get-EspaceWmi ([string]$A.base) } else { [string]$A.base })
        'mot-clé' = [string]$A.mot_cle
        'compteur ou WMI' = [string]$A.compteur
        'travail' = [string]$A.travail
        'catégorie' = [string]$A.categorie
        'texte' = (Get-ResumeTexte $A.message)
    }
    if ($journal) { $pr['message journalisé'] = $journal }
    Add-Element 'alerte' $A.name $pr '70-alertes' $l $b.ToArray() 'auto' '' @{ actif = [int]$A.enabled; message = $numero }
    foreach ($x in $Notifications) {
        Add-Element 'notification' ('{0} / {1}' -f $A.name, $x.operateur) ([ordered]@{
                'méthode' = [string]$x.methode
            }) '' $null @() 'auto' $A.name
    }
    Add-PointsAlerte $A $journal $Notifications.Count $wmi
}

function Get-EspaceWmi {
    <#
       Rend l'espace de noms d'une alerte WMI, où le nom de cette instance devient « (cette instance) ».
       Pourquoi : il finit par ce nom, ...\ServerEvents\SQL2014. Tel quel, SQL Server refuse l'alerte sur un serveur dont l'instance
                  s'appelle autrement (erreur 14511, vue au banc avec une source 2014). Le lot y met donc le nom de l'instance où
                  il est joué, et la comparaison ne voit pas là une différence.
    #>
    param([string]$Espace)
    $m = [regex]::Match($Espace, '(?i)^(.*\\ServerEvents\\)([^\\]+)$')
    if (-not $m.Success -or $m.Groups[2].Value -ne $script:InstanceLue) { return $Espace }
    return ($m.Groups[1].Value + '(cette instance)')
}

function Get-DeclencheurAlerte {
    <#
       Rend les paramètres qui disent quand l'alerte part, et note ses besoins dans $Besoins.
       Pourquoi : le nom d'un compteur commence par celui de l'instance (MSSQL$X:...). Il est retiré : la cible n'a pas
                  forcément la même.
    #>
    param($Lot, $A, [bool]$Wmi, $Besoins)
    # Toujours calculé, même pour WMI : la numérotation des variables du lot en dépend.
    $quand = ', @message_id = {0}, @severity = {1}, @database_name = {2}, @event_description_keyword = {3}' -f
        (Get-EntierLot $A.message_id), (Get-EntierLot $A.severity), (Get-TexteLot $Lot $A.base 'nvarchar(128)'),
        (Get-TexteLot $Lot $A.mot_cle 'nvarchar(100)')
    if ($Wmi) {
        $espace = Get-TexteLot $Lot $A.base 'nvarchar(128)'
        $commun = Get-EspaceWmi ([string]$A.base)
        if ($commun -cne [string]$A.base) {
            $Lot.Declarations.Add((
                    ('DECLARE @espace nvarchar(512) = {0} + ISNULL(CONVERT(nvarchar(128), SERVERPROPERTY(''InstanceName'')), ' +
                        'N''MSSQLSERVER'');') -f (Get-ExpressionTexte $commun.Replace('(cette instance)', ''))
                ))
            $espace = '@espace'
        }
        return (
            ', @wmi_namespace = {0}, @wmi_query = {1}' -f $espace, (Get-TexteLot $Lot $A.compteur 'nvarchar(512)')
        )
    }
    if ($A.compteur) {
        $compteur = [string]$A.compteur -replace '^(SQLServer|MSSQL\$[^:|]+):', ''
        $Besoins.Add((New-Besoin 'compteur' $compteur))
        return (', @performance_condition = {0}' -f (Get-TexteLot $Lot $compteur 'nvarchar(512)'))
    }
    if ([int]$A.message_id -gt 50000) { $Besoins.Add((New-Besoin 'message' ([string]$A.message_id))) }
    if ($A.base) { $Besoins.Add((New-Besoin 'base' $A.base)) }
    return $quand
}

function Add-PointsAlerte {
    <# Dit ce qui peut surprendre : alerte qui ne peut pas partir, qui ne prévient personne, ou alerte WMI. #>
    param($A, [string]$Journal, [int]$Prevenus, [bool]$Wmi)
    if ($Journal -eq '0' -and [int]$A.enabled) {
        Add-Point 3 'alerte' $A.name (
            'Active, mais son message {0} n''est pas écrit dans le journal Windows : elle n''a jamais pu partir.' -f
                $A.message_id
        ) ('EXEC sp_altermessage {0}, ''WITH_LOG'', ''true'';' -f $A.message_id)
    }
    if ([int]$A.enabled -and -not $A.travail -and -not $Prevenus) {
        Add-Point 3 'alerte' $A.name 'Active, mais ne prévient personne et ne lance aucun travail.'
    }
    if ($Wmi) {
        Add-Point 3 'alerte' $A.name ('Alerte WMI : son espace de noms finit par le nom de l''instance, remplacé à l''import par celui ' +
            'du nouveau serveur. Le compte de l''Agent doit y avoir les droits WMI.')
    }
}

function Read-MessagesUtilisateur {
    <#
       Messages d'erreur personnels (50001 et plus). Ils sont dans master, pas dans msdb.
       Lit      : sys.messages. À l'export, ceux que cite une alerte ; sur la cible, tous, pour savoir s'ils sont
                  là.
       Écrit    : 99-annexe-non-rejoue.sql. À jouer à la main, AVANT l'import.
    #>
    param([Parameter(Mandatory = $true)]$Connexion, [Parameter(Mandatory = $true)][AllowEmptyCollection()][int[]]$Cites)
    if ($script:AvecScripts -and $Cites.Count -eq 0) { return }
    $filtre = 'm.message_id > 50000'
    if ($script:AvecScripts) { $filtre = 'm.message_id IN ({0})' -f (@($Cites | Sort-Object -Unique) -join ', ') }
    foreach ($m in @(
            Invoke-Requete $Connexion (
                '
                    SELECT TOP (5000) m.message_id AS numero, m.severity AS gravite, m.is_event_logged AS journal,
                        m.text AS texte, ISNULL((SELECT TOP (1) l.name FROM sys.syslanguages AS l
                        WHERE l.msglangid = m.language_id ORDER BY l.langid), N''us_english'') AS langue
                    FROM sys.messages AS m
                    WHERE {0}
                    ORDER BY m.message_id, CASE m.language_id WHEN 1033 THEN 0 ELSE 1 END, m.language_id;' -f
                    $filtre
            )
        )) {
        $l = New-Lot
        $g = Get-TexteLot $l $m.langue 'nvarchar(128)'
        $l.Corps.Add((
            ('IF NOT EXISTS (SELECT 1 FROM sys.messages AS m WHERE m.message_id = {0} AND m.language_id = (SELECT ' +
                'TOP (1) l.msglangid FROM sys.syslanguages AS l WHERE l.name = {1}))') -f
                (Get-EntierLot $m.numero), $g
        ))
        $l.Corps.Add((
            ('    EXEC master.dbo.sp_addmessage @msgnum = {0}, @severity = {1}, @msgtext = {2}, @lang = {3}, ' +
                '@with_log = ''{4}'';') -f
                (Get-EntierLot $m.numero), (Get-EntierLot $m.gravite), (Get-TexteLot $l (Hide-Commande ([string]$m.texte) 'ligne') 'nvarchar(2048)'),
                $g, $(if ($m.journal) { 'TRUE' } else { 'FALSE' })
        ))
        Add-Element 'message utilisateur' ('{0} ({1})' -f $m.numero, $m.langue) ([ordered]@{
            'gravité' = [string]$m.gravite
            'journal' = [string][int][bool]$m.journal
            'texte' = [string]$m.texte
        }) '99-annexe-non-rejoue' $l @() 'manuel' '' @{} -SansTransaction
        if ($script:AvecScripts) {
            Add-Point 2 'message utilisateur' (
                [string]$m.numero
            ) 'Message personnel employé par une alerte. Il est dans master, pas dans msdb.' (
                'Le recréer AVANT l''import ; son T-SQL est dans 99-annexe-non-rejoue.sql.'
            )
        }
    }
}
#endregion 16-Famille-Alertes

#region 17-Famille-Ssis
<#
    17-Famille-Ssis.ps1 : Paquets SSIS et plans de maintenance.

    Les paquets gardés dans msdb. Ceux du catalogue SSISDB n'en sont pas : ils voyagent avec leur base.

    Chargé par 00-Charger.ps1. Ce fichier ne fait rien seul.
#>

# Mots de passe en clair dans un paquet SSIS : formes propres au format, essayées autour des mots de $script:MotsMotifsPaquet.
$script:MotsMotifsPaquet = 'password', 'passwd', 'pwd', 'secret', 'sensitive="1"', 'credential', 'authenticate', 'logon('
$script:MotifsSecretPaquet = @(
    # Propriété Password, ou propriété sensible, sans marque de chiffrement.
    '(?i)<(?:\w+:)?Password\b(?![^>]*\b(?:Encrypted|Salt|IV)=")[^>]*>(?!\s*AQAAAN)[^<]+</'
    '(?i)<(?=[^<>]*\bSensitive="1")(?![^<>]*\b(?:Encrypted|Salt|IV)=")[^<>]*[^/<>]>(?!\s*AQAAAN)[^<]+</'
    # Chaîne de connexion : Password=x collé, ou à côté d'une autre clé (« @x » n'y est alors pas une variable T-SQL).
    '(?i)\b(?:password|passwd|pwd)=(?!&quot;|&apos;|\*{3}|@|%[a-zA-Z_]+%|\$[({])[^;"''<>&\s]'
    ('(?i)\b(?:data source|server|user id|uid|initial catalog)\s*=[^"<>]{0,2000}?;\s*(?:password|pwd)\s*=\s*' +
        '(?!&quot;|&apos;|\*{3}|@\[|%[a-zA-Z_]+%|\$[({])[^;"''<>&\s]')
    ('(?i)\b(?:password|pwd)\s*=\s*(?!&quot;|&apos;|\*{3}|@\[|%[a-zA-Z_]+%|\$[({])[^;"''<>&\s]+;[^"<>]{0,2000}?' +
        '\b(?:data source|server|user id|uid|initial catalog)\s*=')
    # Valeur entre guillemets, dans le code C# ou VB d'une tâche de script par exemple : dbPassword = "x", pwd As String = "x",
    # SetPassword("x"), NetworkCredential("compte", "x"). Oui, non, 0, 1 et « * » n'en sont pas : HidePassword="False".
    ('(?i)(?:password|passwd|pwd|secret)\w*(?:\s+As\s+\w+)?\s*[=:(]\s*(?:"|&quot;)' +
        '(?!"|&quot;|\*|%[a-zA-Z_]+%|\$[({]|@\[|(?:true|false|0|1|-1|AQAAAN[^"&]*)(?:"|&quot;))[^"&<\r\n]+(?:"|&quot;)')
    ('(?i)\b(?:Authenticate(?:Async)?|LogOn)\s*\(\s*(?:"|&quot;)[^"&\r\n]{1,200}(?:"|&quot;)\s*,\s*(?:"|&quot;)' +
        '[^"&<\r\n]+(?:"|&quot;)')
    '(?i)\bCredentials?\s*\(\s*[^,()\r\n]{1,300},\s*(?:"|&quot;)(?!"|&quot;|\*|%[a-zA-Z_]+%|\$[({])[^"&<\r\n]+(?:"|&quot;)'
) | ForEach-Object {
    New-Object System.Text.RegularExpressions.Regex (
        $_, [System.Text.RegularExpressions.RegexOptions]::None, [timespan]::FromSeconds(30)
    )
}
# Compte et mot de passe donnés ensemble à un programme (-U appli -P secret), sans que son nom soit à côté. Tout est sur une ligne et
# borné : un paquet porte aussi des mégaoctets de base64, d'un seul tenant.
$script:MotifCompteEtSecret = New-Object System.Text.RegularExpressions.Regex (
    ('(?<![\w-])[-/](?:' +
        'U[ \t]*[^\s"<>]{1,128}[ \t][^"<>\r\n]{0,500}?(?<=[ \t])[-/]P[ \t]*(?!&quot;&quot;|\*{3}|%[a-zA-Z_]+%|\$[({]|@\[)[^\s"<>]|' +
        'P[ \t]*(?!&quot;&quot;|\*{3}|%[a-zA-Z_]+%|\$[({]|@\[)[^\s"<>]{1,128}[ \t][^"<>\r\n]{0,500}?(?<=[ \t])[-/]U[ \t]*[^\s"<>])'),
    [System.Text.RegularExpressions.RegexOptions]::None, [timespan]::FromSeconds(30)
)
# Tâche « Exécuter un processus » : le programme et ses arguments sont dans deux attributs de la même balise.
$script:MotifProcessusPaquet = New-Object System.Text.RegularExpressions.Regex (
    '(?i)<[^<>]*\bArguments="(?<a>[^"]{4,60000})"[^<>]*>', [System.Text.RegularExpressions.RegexOptions]::None,
    [timespan]::FromSeconds(30)
)
# Expression SSIS qui prend le mot de passe dans une variable : "Password=" + @[$Package::Mdp].
$script:MotifExpressionPaquet = '(?i)\b(?:password|pwd)\s*=\s*"\s*\+\s*(?:\(DT_\w+[^)]*\)\s*)*@\[[^\]]+\]'

function Test-SecretPaquet {
    <#
       Dit si un paquet SSIS contient un mot de passe en clair. Il n'est alors écrit nulle part.
       Pourquoi : un paquet peut porter une requête SQL (CREATE LOGIN ... PASSWORD = '...'), une ligne de commande (sqlcmd -P),
                  une clé de stockage ou une adresse compte:secret@serveur. Ses valeurs passent donc par les mêmes règles
                  que les commandes des travaux (2e relecture, N1), une par une et seulement là où un mot annonce un secret :
                  un paquet de plusieurs mégaoctets s'examine en quelques secondes.
       Dans le doute, la réponse est oui : le paquet est cité, avec la façon de le copier.
    #>
    param([AllowEmptyString()][string]$Texte)
    if (-not $Texte) { return $false }
    try {
        # PublicKeyToken=..., la signature publique d'une bibliothèque .NET, est retiré d'abord. Il est dans tous les anciens plans de
        # maintenance, qui seraient sinon écartés pour rien.
        $t = [regex]::Replace($Texte, '(?i)PublicKeyToken\s*=\s*(?:[0-9a-f]{16}|null)', '')
        $bas = $t.ToLowerInvariant()
        foreach ($morceau in @(Get-MorceauxAutour $t $bas $script:MotsMotifsPaquet)) {
            foreach ($m in $script:MotifsSecretPaquet) {
                if ($m.IsMatch($morceau)) { return $true }
            }
        }
        if ($script:MotifCompteEtSecret.IsMatch($t)) { return $true }
        if ($bas.Contains('arguments="')) {
            foreach ($m in $script:MotifProcessusPaquet.Matches($t)) {
                $programme = [regex]::Match($m.Value, '(?i)\bExecutable="([^"]*)"').Groups[1].Value -replace '^.*\\', ''
                if (Test-ValeurSecrete ($programme + ' ' + $m.Groups['a'].Value)) { return $true }
            }
        }
        return (Test-MotsPaquet $t $bas)
    }
    catch { return $true }
}

function Get-MorceauxAutour {
    <#
       Rend les morceaux d'un texte autour de certains mots : 2 500 caractères avant, autant après. Deux morceaux qui se touchent n'en
       font qu'un.
       Pourquoi : un paquet pèse souvent des mégaoctets. Les grandes expressions ne sont essayées qu'aux endroits utiles.
       -Bas : le même texte en minuscules, déjà calculé.
    #>
    param([string]$Texte, [string]$Bas, [string[]]$Mots)
    $positions = New-Object System.Collections.Generic.List[int]
    foreach ($mot in $Mots) {
        $i = 0
        while (($i = $Bas.IndexOf($mot, $i, [System.StringComparison]::Ordinal)) -ge 0) {
            $positions.Add($i)
            $i += $mot.Length
        }
    }
    if (-not $positions.Count) { return }
    $positions.Sort()
    $debut = -1
    $fin = -1
    foreach ($p in $positions) {
        $d = [math]::Max(0, $p - 2500)
        if ($debut -ge 0 -and $d -gt $fin) {
            $Texte.Substring($debut, $fin - $debut)
            $debut = -1
        }
        if ($debut -lt 0) { $debut = $d }
        $fin = [math]::Min($Texte.Length, $p + 2500)
    }
    $Texte.Substring($debut, $fin - $debut)
}

# Mots qui annoncent un secret, en minuscules : les parties fixes de $script:MotsSecrets. Chercher des mots simples prend bien moins
# de temps, sur des mégaoctets, que la grande expression ; elle n'est essayée qu'autour d'eux.
$script:MotsPaquet = @(
    'pass', 'pwd', 'mdp', 'secret', 'securestring', 'accountkey', 'accesskey', 'sharedaccess', 'apikey', 'api_key', 'api-key',
    'é api', 'e api', 'é_api', 'e_api', 'é-api', 'e-api', 'token', 'bearer', 'credential', 'authorization', 'sig=', '://',
    'sqlcmd', 'osql', 'isql', 'bcp', 'net use', 'net user', 'net.exe', 'net1', '/user:', 'schtasks', 'psexec', 'curl',
    'addlinkedsrvlogin', 'addlogin', 'approle', 'openrowset', '/de ', '-de ', '/decrypt', '-decrypt', '/pw', '-pw', 'mysql',
    'jeton', 'clestockage', 'cle_stockage', 'cleprivee', 'cleacces', 'codeacces', 'code_acces', 'storagekey', 'storage_key', 'privatekey',
    'private_key', 'encryptionkey', 'masterkey', '7z', 'rar ', 'rar.exe', 'x-',
    'sqlplus', 'expdp', 'impdp', 'sqlldr', 'rman', 'exp ', 'imp ', 'exp.exe', 'imp.exe',
    'openssl', 'plink', 'psftp'
)

function Get-PlagesCode {
    <# Rend le début et la fin de chaque section CDATA d'un paquet : le code de ses tâches de script. #>
    param([string]$Texte)
    $o = [System.StringComparison]::Ordinal
    $i = 0
    while (($i = $Texte.IndexOf('<![CDATA[', $i, $o)) -ge 0) {
        $fin = $Texte.IndexOf(']]>', $i, $o)
        if ($fin -lt 0) { $fin = $Texte.Length }
        [pscustomobject]@{ Debut = $i; Fin = $fin }
        $i = $fin
    }
}

function Test-MotsPaquet {
    <#
       Examine chaque endroit du paquet où un mot annonce un secret : la valeur d'attribut ou le texte qui l'entoure, et dans le
       code d'une tâche de script, sa ligne.
       -t, -bas : le texte du paquet, et le même en minuscules, déjà calculé.
    #>
    param([string]$t, [string]$bas)
    $bornes = [char[]]'"<>'
    $o = [System.StringComparison]::Ordinal
    $plages = @(Get-PlagesCode $t)
    # Un texte porte souvent plusieurs de ces mots : l'examiner une seule fois suffit.
    $vus = New-Object 'System.Collections.Generic.HashSet[int]'
    foreach ($mot in $script:MotsPaquet) {
        $i = 0
        while (($i = $bas.IndexOf($mot, $i, $o)) -ge 0) {
            $ici = $i
            $code = [bool]@($plages | Where-Object { $i -gt $_.Debut -and $i -lt $_.Fin }).Count
            # Du code peut contenir des guillemets et des chevrons : là, l'unité est la ligne.
            if ($code) {
                $debut = $t.LastIndexOf("`n", $i, [math]::Min($i + 1, 60000), $o) + 1
                $fin = $t.IndexOf("`n", $i, $o)
            }
            else {
                $debut = $t.LastIndexOfAny($bornes, $i, [math]::Min($i + 1, 60000)) + 1
                $fin = $t.IndexOfAny($bornes, $i)
            }
            if ($fin -lt 0) { $fin = $t.Length }
            $i = [math]::Max($fin, $i + 1)
            if ($fin - $debut -ge 60000) {
                # Un très long texte : une requête, dont on examine 8 000 caractères autour du mot, ou du base64, qui n'en est pas une.
                $debut = [math]::Max($debut, $ici - 4000)
                $fin = [math]::Min($fin, $ici + 4000)
                $voisins = $t.Substring([math]::Max($debut, $ici - 100), [math]::Min($fin, $ici + 100) - [math]::Max($debut, $ici - 100))
                if ($voisins -match '^[A-Za-z0-9+/=\s]*$' -and $voisins -notmatch ' ') { continue }
                $i = [math]::Max($ici + 1, $fin - 200)
            }
            if (-not $vus.Add($debut) -or $fin -le $debut) { continue }
            if (Test-ValeurSecrete $t.Substring($debut, $fin - $debut) -Code:$code) { return $true }
            if (-not $code -and (Test-NomPaquet $t $debut $fin)) { return $true }
        }
    }
    return $false
}

function Test-NomPaquet {
    <#
       Dit si ce morceau de paquet est un NOM qui annonce un secret, et si la valeur qui va avec est écrite en clair.
       -Debut, -Fin : le morceau, pris entre guillemets ou chevrons. Formes reconnues :
         ServerPassword="x"                                      attribut (connexion FTP, HTTP...)
         <Property Name="ServerPassword">x</Property>            propriété, ou expression de propriété
         <ServerPassword>x</ServerPassword>                      balise
         <Variable ObjectName="MotDePasse"> ... valeur           variable, depuis SQL Server 2012
         <Property Name="ObjectName">MotDePasse</Property>       variable, en 2005 et 2008 : la valeur est ailleurs dans le bloc
       Pourquoi : le mot est alors dans le nom, et la valeur seule ne dit rien (vu au banc, forme FTP).
    #>
    param([string]$Texte, [int]$Debut, [int]$Fin)
    $o = [System.StringComparison]::Ordinal
    if ($Debut -eq 0 -or $Fin -ge $Texte.Length) { return $false }
    $morceau = $Texte.Substring($Debut, $Fin - $Debut)
    if (-not $script:NomSecret.IsMatch($morceau)) { return $false }
    $avant = $Texte[$Debut - 1]
    $apres = $Texte[$Fin]
    # La balise où l'on se trouve : une valeur marquée Encrypted est chiffrée, elle ne se lit pas.
    $ouvre = $Texte.LastIndexOf('<', $Fin - 1)
    $ferme = $Texte.IndexOf('>', $Fin - 1)
    if ($ouvre -lt 0 -or $ferme -lt 0) { return $false }

    if ($avant -eq '>' -and $apres -eq '<') {
        # Un texte entre deux balises. Il ne nomme quelque chose que si c'est le nom d'une variable.
        $balise = $Texte.Substring($Texte.LastIndexOf('<', $Debut - 1), $Debut - $Texte.LastIndexOf('<', $Debut - 1))
        if ($balise -notmatch 'Name="ObjectName"') { return $false }
        $bloc = $Texte.LastIndexOf('<DTS:Variable>', $Debut, $o)
        $finBloc = $Texte.IndexOf('</DTS:Variable>', $Debut, $o)
        if ($bloc -lt 0 -or $finBloc -lt 0) { return $false }
        return (Test-ValeurClaire (Get-ValeurVariable $Texte.Substring($bloc, $finBloc - $bloc)))
    }
    $balise = $Texte.Substring($ouvre, $ferme - $ouvre + 1)
    if ($balise -match '\b(?:Encrypted|Salt|IV)="') { return $false }
    if ($apres -eq '"' -and $morceau -match '([\w:.-]+)\s*=\s*$' -and $script:NomSecret.IsMatch($Matches[1])) {
        $bout = $Texte.IndexOf('"', $Fin + 1)
        if ($bout -lt 0) { return $false }
        return (Test-ValeurClaire $Texte.Substring($Fin + 1, $bout - $Fin - 1))
    }
    # Le nom d'une balise, ou la valeur de son attribut Name ou ObjectName. Une balise fermée tout de suite n'a pas de valeur.
    $nomme = $avant -eq '"' -and $Texte.Substring([math]::Max(0, $Debut - 14), [math]::Min($Debut, 14)) -match 'Name="$'
    $baliseSecrete = $avant -eq '<' -and $morceau -match '^([\w:.-]+)' -and $script:NomSecret.IsMatch($Matches[1])
    if (-not $nomme -and -not $baliseSecrete) { return $false }
    # <Password Value="x"/> : la valeur est dans un attribut de la même balise (vérification de la 1.2, rang 5).
    $v = [regex]::Match($balise, '\s(?:\w+:)?Value="([^"]*)"')
    if ($v.Success -and (Test-ValeurClaire $v.Groups[1].Value)) { return $true }
    if ($balise.EndsWith('/>')) { return $false }
    if ($balise -match '^<((?:\w+:)?(?:Variable|PackageParameter))\b') {
        $finBloc = $Texte.IndexOf('</' + $Matches[1] + '>', $ferme, $o)
        if ($finBloc -lt 0) { return $false }
        return (Test-ValeurClaire (Get-ValeurVariable $Texte.Substring($ferme + 1, $finBloc - $ferme - 1) $balise))
    }
    $suite = $Texte.IndexOf('<', $ferme)
    if ($suite -lt 0) { return $false }
    return (Test-ValeurClaire $Texte.Substring($ferme + 1, $suite - $ferme - 1))
}

function Get-ValeurVariable {
    <#
       Rend la valeur écrite dans le bloc d'une variable ou d'un paramètre SSIS, ou '' s'il n'y en a pas. Une expression réduite à un
       texte entre guillemets, sans variable, en est une aussi.
       -Balise : la balise ouvrante de ce bloc, qui porte l'expression depuis SQL Server 2012.
    #>
    param([string]$Bloc, [string]$Balise = '')
    $m = [regex]::Match($Bloc, '<(?:\w+:)?(?:VariableValue\b[^>]*|Property\b[^>]*Name="ParameterValue"[^>]*)>([^<]*)<')
    if ($m.Groups[1].Value.Trim()) { return $m.Groups[1].Value }
    $texte = '\s*(?:&quot;|")((?:(?!&quot;|"|@\[).)+)(?:&quot;|")\s*'
    $e = [regex]::Match($Balise, '\bExpression="' + $texte.Replace('|"', '') + '"')
    if (-not $e.Success) { $e = [regex]::Match($Bloc, 'Name="Expression"[^>]*>' + $texte + '<') }
    return $e.Groups[1].Value
}

function Test-ValeurSecrete {
    <# Dit si une valeur d'un paquet SSIS porte un mot de passe. -Code : ligne d'un programme, où « x = y » n'en est pas un. #>
    param([string]$Valeur, [switch]$Code)
    if (-not $script:RegexMotsSecrets.IsMatch($Valeur)) { return $false }
    $v = [regex]::Replace([System.Net.WebUtility]::HtmlDecode($Valeur), $script:MotifExpressionPaquet, '')
    $genre = 'ligne'
    if ($Code) { $genre = 'PowerShell' } elseif (Test-EstSql $v) { $genre = 'TSQL' }
    $masque = Hide-Commande $v $genre
    return ($null -eq $masque -or $masque -cne $v)
}

function Read-FamilleSsis {
    <# Lit les dossiers et paquets SSIS gardés dans msdb, puis les plans de maintenance, qui en sont. #>
    param(
        [Parameter(Mandatory = $true)]$Connexion,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$Horaires,
        [Parameter(Mandatory = $true)]$Infos
    )
    $arbre = Get-ArbreSsis $Connexion
    Read-DossiersSsis $arbre
    Read-PaquetsSsis $Connexion $arbre $Infos
    Read-SousPlans $Connexion $Horaires
    Read-AnciensPlans $Connexion
}

function Get-ArbreSsis {
    <#
       Rend les dossiers SSIS par identifiant (Dossiers), et le chemin entier de chacun (Chemins).
       Lit      : sysssispackagefolders.
       Pourquoi : deux dossiers peuvent porter le même nom sous deux parents. Un paquet se repère donc par son chemin entier.
    #>
    param([Parameter(Mandatory = $true)]$Connexion)
    $dossiers = @{}
    foreach ($d in @(
            Read-Msdb $Connexion '
                SELECT CONVERT(varchar(36), f.folderid) AS id, CONVERT(varchar(36), f.parentfolderid) AS parent,
                    f.foldername AS nom
                FROM dbo.sysssispackagefolders AS f;'
        )) { $dossiers[[string]$d.id] = $d }
    $chemins = @{}
    foreach ($id in @($dossiers.Keys)) {
        $c = ''
        $x = $id
        $tours = 0
        # Cent niveaux au plus : un dossier abîmé, parent de lui-même, ne doit pas faire tourner sans fin.
        while ($x -and $x -ne $script:Racine -and $dossiers.ContainsKey($x) -and $tours -lt 100) {
            $c = '\' + [string]$dossiers[$x].nom + $c
            $x = [string]$dossiers[$x].parent
            $tours++
        }
        $chemins[$id] = $c + '\'
    }
    return [pscustomobject]@{ Dossiers = $dossiers; Chemins = $chemins }
}

function Read-DossiersSsis {
    <#
       Dossiers SSIS ajoutés, parents d'abord.
       Lit      : l'arbre rendu par Get-ArbreSsis.
       Écrit    : 80-paquets-ssis.sql. L'identifiant d'origine est repris : les paquets s'y rattachent par lui. Les dossiers de
                  Microsoft (racine, Maintenance Plans, Data Collector) sont déjà sur la cible.
    #>
    param($Arbre)
    $chemins = $Arbre.Chemins
    foreach ($id in @($Arbre.Dossiers.Keys | Sort-Object { ($chemins[$_] -split '\\').Count }, { $chemins[$_] })) {
        $c = $chemins[$id]
        if ($id -eq $script:Racine -or $c -eq '\Maintenance Plans\' -or $c -like '\Data Collector\*') { continue }
        $d = $Arbre.Dossiers[$id]
        $l = New-Lot
        $l.Corps.Add((
                'IF NOT EXISTS (SELECT 1 FROM dbo.sysssispackagefolders WHERE folderid = {0})' -f (Get-GuidLot $id)
            ))
        $l.Corps.Add((
                '    EXEC dbo.sp_ssis_addfolder @parentfolderid = {0}, @name = {1}, @folderid = {2};' -f
                    (Get-GuidLot $d.parent), (Get-TexteLot $l $d.nom 'nvarchar(128)'), (Get-GuidLot $id)
            ))
        $b = @()
        if ([string]$d.parent -ne $script:Racine) {
            $b = @(New-Besoin 'dossier SSIS' ([string]$d.parent) $chemins[[string]$d.parent])
        }
        Add-Element 'dossier SSIS' $c ([ordered]@{ 'identifiant' = $id }) '80-paquets-ssis' $l $b -Cles @($id)
    }
}

function Read-PaquetsSsis {
    <#
       Paquets SSIS gardés dans msdb, plans de maintenance compris.
       Lit      : sysssispackages. Le contenu est lu paquet par paquet : jamais tous en mémoire à la fois.
       Écrit    : 80-paquets-ssis.sql, le contenu à l'octet près.
       Pas repris, mais cité : un paquet qui contient un mot de passe en clair. Son contenu n'est écrit nulle part, et son
                  travail ne sera pas réactivé sans être nommé.
       Écartés  : les paquets du collecteur de données, que Microsoft livre avec chaque version.
    #>
    param([Parameter(Mandatory = $true)]$Connexion, $Arbre, $Infos)
    foreach ($p in @(
            Read-Msdb $Connexion '
                SELECT p.name, CONVERT(varchar(36), p.id) AS id, p.description, p.createdate,
                    CONVERT(varchar(36), p.folderid) AS dossier, p.ownersid,
                    SUSER_SNAME(p.ownersid) AS proprietaire, p.packageformat, p.packagetype, p.vermajor, p.verminor,
                    p.verbuild, p.vercomments, CONVERT(varchar(36), p.verid) AS verid, p.isencrypted,
                    (SELECT r.name FROM sys.database_principals AS r WHERE r.sid = p.readrolesid) AS lecture,
                    (SELECT r.name FROM sys.database_principals AS r WHERE r.sid = p.writerolesid) AS ecriture
                FROM dbo.sysssispackages AS p
                ORDER BY p.name;'
        )) {
        $dossier = '(dossier inconnu)\'
        if ($Arbre.Chemins.ContainsKey([string]$p.dossier)) { $dossier = $Arbre.Chemins[[string]$p.dossier] }
        if ($dossier -like '\Data Collector\*') { continue }
        $nom = $dossier + $p.name
        Set-NomMasque $p $nom
        $c = Get-ContenuPaquet $Connexion $p
        $pr = [ordered]@{
            'genre' = [string]$p.packagetype
            'format' = [string]$p.packageformat
            'version' = ('{0}.{1}.{2}' -f $p.vermajor, $p.verminor, $p.verbuild)
            'chiffré' = [string][int][bool]$p.isencrypted
            'propriétaire' = (Get-NomProprietaire $p.proprietaire $p.ownersid)
            'lecture' = [string]$p.lecture
            'écriture' = [string]$p.ecriture
            'contenu' = (Get-ResumeOctets $c.Octets)
        }
        if ($c.EnClair) {
            $pr['contenu'] = '(mot de passe en clair : contenu non exporté)'
            Add-Element 'paquet SSIS' $nom $pr '' $null @() 'manuel'
            Add-ReservePaquet $p $nom ('son paquet « {0} » n''est pas repris (mot de passe en clair)' -f $nom)
            Add-Point 2 'paquet SSIS' $nom ('Contient un mot de passe en clair : son contenu n''est pas écrit dans ' +
                'l''export.') ('Le copier de serveur à serveur avec dtutil (/COPY SQL), ou le redéployer depuis le projet ' +
                'source ; puis changer ce mot de passe.')
            continue
        }
        $b = @(New-Besoin 'dossier SSIS' ([string]$p.dossier) $dossier)
        foreach ($r in $p.lecture, $p.ecriture) {
            if ($r) { $b += New-Besoin 'utilisateur' $r }
        }
        # Modifiable par tous : qui peut le changer fait lancer ce qu'il veut au travail qui l'emploie (audit de sécurité, AUD-12).
        $mode = 'auto'
        if ('public', 'guest' -contains [string]$p.ecriture) {
            $mode = 'droits-publics'
            Add-Point 2 'paquet SSIS' $nom (
                ('Tout utilisateur de msdb peut le modifier (rôle d''écriture « {0} »), et donc changer ce que fait le travail qui ' +
                    'le lance. Non remis sans votre accord.') -f $p.ecriture
            ) 'Lui donner un rôle d''écriture précis sur l''ancien serveur, puis refaire l''export ; sinon -AvecDroitsPublics.'
        }
        Add-Element 'paquet SSIS' $nom $pr '80-paquets-ssis' (New-LotPaquet $p $c.Octets) $b $mode -Cles @(
            [string]$p.dossier, $p.name, [string]$p.id
        )
        $script:AvecSsis = $true
        Add-PointsPaquet $p $nom $c $Infos
    }
}

function Add-ReservePaquet {
    <# Retient pourquoi le travail qui lance ce paquet ne doit pas être réactivé sans qu'on le nomme (voir Set-Reserves). #>
    param($P, [string]$Nom, [string]$Raison)
    $script:Reserves[$Nom] = $Raison
    $script:Reserves[[string]$P.id] = $Raison
}

function Get-ContenuPaquet {
    <#
       Rend le contenu d'un paquet : ses octets, son texte s'il se lit, son niveau de protection, et s'il contient un mot de passe
       en clair.
       Lit      : sysssispackages.packagedata, un seul paquet.
    #>
    param($Connexion, $P)
    $ligne = @(
        Read-Msdb $Connexion '
            SELECT CONVERT(varbinary(max), p.packagedata) AS donnees
            FROM dbo.sysssispackages AS p
            WHERE p.folderid = CONVERT(uniqueidentifier, @d) AND p.name = @n;' -Valeurs @{
            d = [string]$P.dossier
            n = [string]$P.name
        }
    )
    $octets = [byte[]]$ligne[0].donnees
    $texte = ''
    # UTF-16 sans sa marque de début : un octet sur deux est nul. Lu comme de l'UTF-8, aucun mot n'y serait reconnu.
    $code = [System.Text.Encoding]::UTF8
    if ($octets.Length -ge 4 -and $octets[1] -eq 0 -and $octets[3] -eq 0) { $code = [System.Text.Encoding]::Unicode }
    elseif ($octets.Length -ge 4 -and $octets[0] -eq 0 -and $octets[2] -eq 0) { $code = [System.Text.Encoding]::BigEndianUnicode }
    try {
        $flux = New-Object System.IO.MemoryStream(, $octets)
        $texte = (New-Object System.IO.StreamReader($flux, $code, $true)).ReadToEnd()
    }
    catch { $texte = '' }
    $niveau = '1 (par défaut)'
    if ($texte -match '<(\w+:)?EncryptedData\b') { $niveau = '3 ou 4 (tout chiffré)' }
    elseif ($texte -match '(?:ProtectionLevel="|Name="ProtectionLevel">)(\d)') { $niveau = $Matches[1] }
    elseif (-not $texte.TrimStart().StartsWith('<')) { $niveau = '(illisible)' }
    return [pscustomobject]@{ Octets = $octets; Texte = $texte; Niveau = $niveau; EnClair = (Test-SecretPaquet $texte) }
}

function New-LotPaquet {
    <#
       Rend le lot qui recrée un paquet : contenu, rôles de lecture et d'écriture, propriétaire et marque « chiffré ».
       Pourquoi : aucune procédure de msdb ne rend le propriétaire ni la marque « chiffré ». C'est le seul UPDATE direct de tout
                  l'import, et il ne touche que la ligne qui vient d'être créée (dit dans GUIDE.md).
    #>
    param($P, [byte[]]$Octets)
    $l = New-Lot
    $n = Get-TexteLot $l $P.name 'nvarchar(128)'
    $dossier = Get-GuidLot $P.dossier
    $l.Corps.Add(('IF NOT EXISTS (SELECT 1 FROM dbo.sysssispackages WHERE folderid = {0} AND name = {1})' -f $dossier, $n))
    $l.Corps.Add('BEGIN')
    $donnees = Get-OctetsLot $l $Octets
    $cree = ([datetime]$P.createdate).ToString(
        'yyyy-MM-ddTHH:mm:ss.fff', [System.Globalization.CultureInfo]::InvariantCulture
    )
    $l.Corps.Add((
            ('EXEC dbo.sp_ssis_putpackage @name = {0}, @id = {1}, @description = {2}, @createdate = ''{3}'', ' +
                '@folderid = {4}, @packagedata = {5}, @packageformat = {6}, @packagetype = {7}, @vermajor = {8}, ' +
                '@verminor = {9}, @verbuild = {10}, @vercomments = {11}, @verid = {12};') -f
                $n, (Get-GuidLot $P.id), (Get-TexteLot $l $P.description 'nvarchar(1024)'), $cree, $dossier, $donnees,
                (Get-EntierLot $P.packageformat), (Get-EntierLot $P.packagetype), (Get-EntierLot $P.vermajor),
                (Get-EntierLot $P.verminor), (Get-EntierLot $P.verbuild),
                (Get-TexteLot $l $P.vercomments 'nvarchar(1024)'), (Get-GuidLot $P.verid)
        ))
    if ($P.lecture -or $P.ecriture) {
        $l.Corps.Add((
                'EXEC dbo.sp_ssis_setpackageroles @name = {0}, @folderid = {1}, @readrole = {2}, @writerole = {3};' -f
                    $n, $dossier, (Get-TexteLot $l $P.lecture 'nvarchar(128)'), (Get-TexteLot $l $P.ecriture 'nvarchar(128)')
            ))
    }
    $qui = 'NULL'
    if ($P.proprietaire) { $qui = 'SUSER_SID({0}, 0)' -f (Add-Compte $l $P.proprietaire $P.ownersid) }
    $l.Corps.Add((
            ('UPDATE dbo.sysssispackages SET ownersid = ISNULL({0}, ownersid), isencrypted = {1} ' +
                'WHERE folderid = {2} AND name = {3};') -f $qui, [int][bool]$P.isencrypted, $dossier, $n
        ))
    $l.Corps.Add('END;')
    return $l
}

function Add-PointsPaquet {
    <#
       Dit ce qu'il faut savoir d'un paquet repris : sa protection, s'il est un plan de maintenance, et s'il cite l'ancien serveur.
       Pourquoi : un paquet qui porte le nom de l'ancien serveur agirait sur l'ANCIEN serveur, s'il répond encore.
    #>
    param($P, [string]$Nom, $C, $Infos)
    $gravite = 3
    $quoi = switch -Regex ($C.Niveau) {
        '^(3 ou 4|4)' {
            ('Entièrement chiffré (protection {0}) : ne s''ouvre qu''avec le mot de passe du paquet, ou avec le compte ' +
                'Windows qui l''a enregistré.') -f $C.Niveau
            break
        }
        '^5' {
            'Protection 5 (stockage du serveur) : ses données sensibles ne sont pas chiffrées dans msdb. ' +
            'Aucune n''a été reconnue ici ; le vérifier dans SSMS.'
            break
        }
        '^2' {
            'Ses données sensibles demandent le mot de passe du paquet (protection 2).'
            break
        }
        default {
            if ($C.Texte -match 'Sensitive="1"') {
                ('Contient des données sensibles chiffrées pour le compte Windows qui l''a enregistré (protection {0}) : ' +
                    'les ressaisir.') -f $C.Niveau
            }
            elseif ($C.Niveau -eq '(illisible)') {
                $gravite = 2
                'Contenu d''un format inattendu : repris octet pour octet, sans avoir pu être lu. Un mot de passe peut s''y trouver en clair.'
            }
        }
    }
    if ([int]$P.packagetype -eq 6) {
        $quoi = ('Plan de maintenance. ' + $quoi).Trim() + ' L''ouvrir dans SSMS sur le nouveau serveur et vérifier sa ' +
            'connexion, ses bases et ses dossiers avant d''activer son travail.'
    }
    if ($quoi) { Add-Point $gravite 'paquet SSIS' $Nom $quoi }
    if ('public', 'guest' -contains [string]$P.lecture) {
        Add-Point 2 'paquet SSIS' $Nom (
            'Tout utilisateur de msdb peut le lire (rôle de lecture « {0} »). Repris tel quel.' -f $P.lecture
        ) 'Lui donner un rôle de lecture précis : sp_ssis_setpackageroles.'
    }
    if (-not $C.Texte) { return }
    if ($C.Texte -match $script:MotifClientNatif) {
        Add-Point 2 'paquet SSIS' $Nom $script:PhraseClientNatif 'Passer sa connexion à MSOLEDBSQL, ou installer SQL Server Native Client à part.'
    }
    foreach ($s in @($Infos.serveur, $Infos.nom_interne, $Infos.machine | Where-Object { $_ } | Sort-Object -Unique)) {
        if (-not [regex]::IsMatch($C.Texte, '(?i)(?<![\w-])' + [regex]::Escape($s) + '(?![\w-])')) { continue }
        Add-ReservePaquet $P $Nom ('son paquet « {0} » cite l''ancien serveur, {1}, et agirait sur lui' -f $Nom, $s)
        Add-Point 2 'paquet SSIS' $Nom (
            ('Le nom de l''ancien serveur, {0}, est écrit dans le paquet : lancé tel quel, il agirait sur l''ANCIEN ' +
                'serveur.') -f $s
        ) 'Corriger la connexion dans SSMS ou Visual Studio avant de l''activer.'
    }
}

function Read-SousPlans {
    <#
       Sous-plans de maintenance : le lien entre le paquet, le travail et l'horaire.
       Lit      : sysmaintplan_subplans, sysssispackages, sysjobs.
       Écrit    : 81-plans-maintenance.sql, après les travaux et les paquets.
       Cité     : sous-plan envoyé à des serveurs cibles ; repris comme un sous-plan local.
    #>
    param(
        [Parameter(Mandatory = $true)]$Connexion,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$Horaires
    )
    $parHoraire = @{}
    foreach ($h in $Horaires) { $parHoraire[[int]$h.schedule_id] = $h }
    foreach ($s in @(
            Read-Msdb $Connexion '
                SELECT p.name AS plan_nom, CONVERT(varchar(36), sp.plan_id) AS plan_id,
                    CONVERT(varchar(36), sp.subplan_id) AS id, sp.subplan_name AS nom,
                    sp.subplan_description AS description, sp.schedule_id, sp.msx_plan, j.name AS travail
                FROM dbo.sysmaintplan_subplans AS sp
                LEFT JOIN dbo.sysssispackages AS p ON p.id = sp.plan_id
                LEFT JOIN dbo.sysjobs AS j ON j.job_id = sp.job_id
                ORDER BY p.name, sp.subplan_name;'
        )) {
        $nom = '{0} / {1}' -f $s.plan_nom, $s.nom
        Set-NomMasque $s $nom
        $h = $null
        if ($null -ne $s.schedule_id) { $h = $parHoraire[[int]$s.schedule_id] }
        $l = New-Lot
        $l.Corps.Add('DECLARE @travail uniqueidentifier, @horaire int;')
        $l.Corps.Add((
            'SELECT @travail = job_id FROM dbo.sysjobs WHERE name = {0};' -f
                (Get-TexteLot $l $s.travail 'nvarchar(128)')
        ))
        if ($h) {
            $r = Get-RechercheHoraire $l $h '@horaire'
            $l.Corps.Add($r.Sql)
        }
        $l.Corps.Add(
            ('IF @travail IS NULL THROW 50003, N''Travail de ce sous-plan absent : rejouer d''''abord ' +
                '61-travaux.sql.'', 1;')
        )
        $l.Corps.Add((
            'IF NOT EXISTS (SELECT 1 FROM dbo.sysmaintplan_subplans WHERE subplan_id = {0})' -f (Get-GuidLot $s.id)
        ))
        $l.Corps.Add((
            ('    EXEC dbo.sp_maintplan_update_subplan @subplan_id = {0}, @plan_id = {1}, @name = {2}, ' +
                '@description = {3}, @job_id = @travail, @schedule_id = @horaire, @allow_create = 1;') -f
                (Get-GuidLot $s.id), (Get-GuidLot $s.plan_id), (Get-TexteLot $l $s.nom 'nvarchar(128)'),
                (Get-TexteLot $l $s.description 'nvarchar(512)')
        ))
        if ($s.msx_plan) {
            Add-Point 2 'sous-plan de maintenance' $nom (
                'Sous-plan envoyé à des serveurs cibles : repris comme un sous-plan local.'
            ) 'Réinscrire les serveurs cibles, puis le leur renvoyer depuis SSMS.'
        }
        if ($script:Reserves.ContainsKey([string]$s.plan_id)) {
            $script:Reserves['travail|' + [string]$s.travail] = $script:Reserves[[string]$s.plan_id]
        }
        Add-Element 'sous-plan de maintenance' $nom ([ordered]@{
            'travail' = [string]$s.travail
            'horaire' = $(if ($h) { [string]$h.name } else { '' })
            'description' = [string]$s.description
        }) '81-plans-maintenance' $l @(
            (New-Besoin 'travail' $s.travail), (New-Besoin 'paquet' ([string]$s.plan_id) $s.plan_nom)
        ) -Cles @([string]$s.id)
    }
}

function Read-AnciensPlans {
    <#
       Plans de maintenance au format de SQL Server 2000. Ils ne sont pas repris : xp_sqlmaint n'existe plus.
       Lit      : sysdbmaintplans.
    #>
    param([Parameter(Mandatory = $true)]$Connexion)
    foreach ($a in @(
            Read-Msdb $Connexion '
                SELECT p.plan_name AS nom
                FROM dbo.sysdbmaintplans AS p
                WHERE p.plan_id <> ''00000000-0000-0000-0000-000000000000''
                ORDER BY p.plan_name;' -SiPresente
        )) {
        Add-Element 'ancien plan de maintenance' $a.nom ([ordered]@{}) '' $null @() 'manuel'
        Add-Point 2 'ancien plan de maintenance' $a.nom (
            'Plan au format de SQL Server 2000 (xp_sqlmaint) : non repris.'
        ) 'Le remplacer par des travaux T-SQL de sauvegarde, de contrôle et d''index.'
    }
}
#endregion 17-Famille-Ssis

#region 18-Famille-Strategies
<#
    18-Famille-Strategies.ps1 : Stratégies (Policy-Based Management).

    Reprises dans l'ordre où elles dépendent les unes des autres, et toujours DÉSACTIVÉES.

    Chargé par 00-Charger.ps1. Ce fichier ne fait rien seul.
#>

function Read-FamilleStrategies {
    <#
       Lit les stratégies (Policy-Based Management), dans l'ordre où elles dépendent les unes des autres : réglages,
       catégories, conditions, cibles, stratégies, abonnements.
    #>
    param(
        [Parameter(Mandatory = $true)]$Connexion,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$Horaires
    )
    Read-ReglagesStrategies $Connexion
    Read-CategoriesStrategies $Connexion
    Read-ConditionsStrategies $Connexion
    Read-CiblesStrategies $Connexion
    Read-Strategies $Connexion $Horaires
    Read-AbonnementsStrategies $Connexion
}

function Read-ReglagesStrategies {
    <#
       Réglages généraux des stratégies : en marche ou non, durée de l'historique.
       Lit      : syspolicy_configuration_internal.
       Écrit    : 82-strategies.sql.
    #>
    param([Parameter(Mandatory = $true)]$Connexion)
    foreach ($g in @(
            Read-Msdb $Connexion '
                SELECT c.name AS nom, CONVERT(nvarchar(100), c.current_value) AS valeur
                FROM dbo.syspolicy_configuration_internal AS c
                WHERE c.name IN (N''Enabled'', N''HistoryRetentionInDays'', N''LogOnSuccess'')
                ORDER BY c.name;'
        )) {
        Add-Element 'réglage des stratégies' $g.nom ([ordered]@{ 'valeur' = [string]$g.valeur }) '82-strategies' (
            New-LotReglage 'réglage des stratégies' $g.nom @{ 'valeur' = [string]$g.valeur }
        )
    }
}

function Read-CategoriesStrategies {
    <#
       Catégories de stratégies, et si elles s'imposent à toutes les bases.
       Lit      : syspolicy_policy_categories_internal.
       Écrit    : 82-strategies.sql.
    #>
    param([Parameter(Mandatory = $true)]$Connexion)
    foreach ($c in @(
            Read-Msdb $Connexion '
                SELECT c.name, c.mandate_database_subscriptions AS imposee
                FROM dbo.syspolicy_policy_categories_internal AS c
                ORDER BY c.name;'
        )) {
        $l = New-Lot
        $n = Get-TexteLot $l $c.name 'nvarchar(128)'
        $l.Corps.Add('DECLARE @id int;')
        $l.Corps.Add(('IF NOT EXISTS (SELECT 1 FROM dbo.syspolicy_policy_categories_internal WHERE name = {0})' -f $n))
        $l.Corps.Add((
            ('    EXEC dbo.sp_syspolicy_add_policy_category @name = {0}, @mandate_database_subscriptions = {1}, ' +
                '@policy_category_id = @id OUTPUT;') -f
                $n, [int][bool]$c.imposee
        ))
        Add-Element 'catégorie de stratégies' $c.name ([ordered]@{
            'imposée' = [string][int][bool]$c.imposee
        }) '82-strategies' $l
    }
}

function Read-ConditionsStrategies {
    <#
       Conditions : ce qu'une stratégie vérifie.
       Lit      : syspolicy_conditions_internal, syspolicy_management_facets.
       Écrit    : 82-strategies.sql.
       Cité     : condition qui exécute une requête SQL ou WMI ; mot de passe dans l'expression, et alors la
                  condition n'est pas reprise.
    #>
    param([Parameter(Mandatory = $true)]$Connexion)
    foreach ($c in @(
            Read-Msdb $Connexion '
                SELECT c.name, c.description, f.name AS facette, c.expression, c.is_name_condition AS sur_nom,
                    c.obj_name AS objet
                FROM dbo.syspolicy_conditions_internal AS c
                LEFT JOIN dbo.syspolicy_management_facets AS f ON f.management_facet_id = c.facet_id
                WHERE c.is_system = 0
                ORDER BY c.condition_id;'
        )) {
        $l = New-Lot
        $n = Get-TexteLot $l $c.name 'nvarchar(128)'
        $l.Corps.Add('DECLARE @id int;')
        $l.Corps.Add(('IF NOT EXISTS (SELECT 1 FROM dbo.syspolicy_conditions_internal WHERE name = {0})' -f $n))
        $l.Corps.Add((
            ('    EXEC dbo.sp_syspolicy_add_condition @name = {0}, @description = {1}, @facet = {2}, ' +
                '@expression = {3}, @is_name_condition = {4}, @obj_name = {5}, @condition_id = @id OUTPUT;') -f
                $n, (Get-TexteLot $l $c.description), (Get-TexteLot $l $c.facette), (Get-TexteLot $l $c.expression),
                (Get-EntierLot $c.sur_nom), (Get-TexteLot $l $c.objet 'nvarchar(128)')
        ))
        $pr = [ordered]@{
            'facette' = [string]$c.facette
            'nom' = [string]$c.sur_nom
            'expression' = (Get-ResumeCommande $c.expression 'ligne')
            'description' = [string]$c.description
        }
        if ((Hide-Commande ([string]$c.expression) 'ligne') -cne [string]$c.expression) {
            Add-Element 'condition' $c.name $pr '' $null @() 'manuel'
            Add-Point 2 'condition' $c.name ('Un mot de passe est écrit dans son expression : elle n''est ni écrite, ni reprise, ' +
                'et ses stratégies non plus.') 'La recréer dans SSMS, sans mot de passe dans la requête.'
            continue
        }
        Add-Element 'condition' $c.name $pr '82-strategies' $l
        if ([string]$c.expression -match '(?i)ExecuteSql|ExecuteWql') {
            Add-Point 2 'condition' $c.name ('Exécute une requête SQL ou WMI à chaque évaluation : la relire avant ' +
                'd''activer ses stratégies.')
        }
    }
}

function Read-CiblesStrategies {
    <#
       Cibles : à quels objets chaque stratégie s'applique, niveau par niveau.
       Lit      : syspolicy_object_sets_internal, syspolicy_target_sets_internal,
                  syspolicy_target_set_levels_internal.
       Écrit    : 82-strategies.sql.
    #>
    param([Parameter(Mandatory = $true)]$Connexion)
    $niveaux = @(
        Read-Msdb $Connexion '
            SELECT l.target_set_id AS cible, l.type_skeleton AS squelette, l.level_name AS niveau,
                c.name AS condition
            FROM dbo.syspolicy_target_set_levels_internal AS l
            LEFT JOIN dbo.syspolicy_conditions_internal AS c ON c.condition_id = l.condition_id
            ORDER BY l.target_set_level_id;'
    )
    $cibles = @(
        Read-Msdb $Connexion '
            SELECT t.target_set_id AS id, t.object_set_id AS ensemble, t.type_skeleton AS squelette,
                t.type AS genre, t.enabled AS active
            FROM dbo.syspolicy_target_sets_internal AS t
            ORDER BY t.target_set_id;'
    )
    foreach ($o in @(
            Read-Msdb $Connexion '
                SELECT o.object_set_id AS id, o.object_set_name AS nom, f.name AS facette
                FROM dbo.syspolicy_object_sets_internal AS o
                LEFT JOIN dbo.syspolicy_management_facets AS f ON f.management_facet_id = o.facet_id
                WHERE o.is_system = 0
                ORDER BY o.object_set_id;'
        )) {
        $l = New-Lot
        $n = Get-TexteLot $l $o.nom 'nvarchar(128)'
        $b = @()
        $pr = [ordered]@{ 'facette' = [string]$o.facette }
        $l.Corps.Add('DECLARE @id int, @cible int, @niveau int;')
        $l.Corps.Add((
            'IF NOT EXISTS (SELECT 1 FROM dbo.syspolicy_object_sets_internal WHERE object_set_name = {0})' -f $n
        ))
        $l.Corps.Add('BEGIN')
        $l.Corps.Add((
            ('EXEC dbo.sp_syspolicy_add_object_set @object_set_name = {0}, @facet = {1}, ' +
                '@object_set_id = @id OUTPUT;') -f
                $n, (Get-TexteLot $l $o.facette)
        ))
        foreach ($t in @($cibles | Where-Object { $_.ensemble -eq $o.id })) {
            $l.Corps.Add((
                ('EXEC dbo.sp_syspolicy_add_target_set @object_set_name = {0}, @type_skeleton = {1}, @type = {2}, ' +
                    '@enabled = {3}, @target_set_id = @cible OUTPUT;') -f
                    $n, (Get-TexteLot $l $t.squelette), (Get-TexteLot $l $t.genre 'nvarchar(128)'), [int][bool]$t.active
            ))
            $txt = 'active={0}' -f [int][bool]$t.active
            foreach ($v in @($niveaux | Where-Object { $_.cible -eq $t.id })) {
                $l.Corps.Add((
                    ('EXEC dbo.sp_syspolicy_add_target_set_level @target_set_id = @cible, @type_skeleton = {0}, ' +
                        '@level_name = {1}, @condition_name = {2}, @target_set_level_id = @niveau OUTPUT;') -f
                        (Get-TexteLot $l $v.squelette), (Get-TexteLot $l $v.niveau 'nvarchar(128)'),
                        (Get-TexteLot $l ([string]$v.condition) 'nvarchar(128)')
                ))
                if ($v.condition) { $b += New-Besoin 'condition' $v.condition }
                $txt += ' ; {0} : {1}' -f $v.niveau, $v.condition
            }
            $pr['cible ' + $t.squelette + ' ' + $t.genre] = $txt
        }
        $l.Corps.Add('END;')
        Add-Element 'cible de stratégie' $o.nom $pr '82-strategies' $l $b
    }
}

function Read-Strategies {
    <#
       Stratégies elles-mêmes, toujours DÉSACTIVÉES.
       Lit      : syspolicy_policies_internal, ses conditions, sa catégorie et ses cibles.
       Écrit    : 82-strategies.sql. L'horaire est rattaché par son identifiant.
    #>
    param(
        [Parameter(Mandatory = $true)]$Connexion,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$Horaires
    )
    $parUid = @{}
    foreach ($h in $Horaires) { $parUid[[string]$h.uid] = $h }
    foreach ($p in @(
            Read-Msdb $Connexion '
                SELECT p.name, c.name AS condition, rc.name AS racine, g.name AS categorie, p.description,
                    p.help_text, p.help_link, CONVERT(varchar(36), p.schedule_uid) AS uid, p.execution_mode AS mode,
                    p.is_enabled AS active, o.object_set_name AS ensemble
                FROM dbo.syspolicy_policies_internal AS p
                LEFT JOIN dbo.syspolicy_conditions_internal AS c ON c.condition_id = p.condition_id
                LEFT JOIN dbo.syspolicy_conditions_internal AS rc ON rc.condition_id = p.root_condition_id
                LEFT JOIN dbo.syspolicy_policy_categories_internal AS g
                    ON g.policy_category_id = p.policy_category_id
                LEFT JOIN dbo.syspolicy_object_sets_internal AS o ON o.object_set_id = p.object_set_id
                WHERE p.is_system = 0
                ORDER BY p.policy_id;'
        )) {
        $h = $null
        if ($p.uid) { $h = $parUid[[string]$p.uid] }
        $l = New-Lot
        $n = Get-TexteLot $l $p.name 'nvarchar(128)'
        $b = @((New-Besoin 'condition' $p.condition), (New-Besoin 'condition' $p.racine))
        $l.Corps.Add('DECLARE @id int, @horaire int, @uid uniqueidentifier = ''00000000-0000-0000-0000-000000000000'';')
        if ($h) {
            $r = Get-RechercheHoraire $l $h '@horaire'
            $l.Corps.Add($r.Sql)
            $l.Corps.Add(
                ('IF @horaire IS NULL THROW 50002, N''Horaire de cette stratégie absent : rejouer d''''abord ' +
                    '60-horaires.sql.'', 1;')
            )
            $l.Corps.Add('SELECT @uid = schedule_uid FROM dbo.sysschedules WHERE schedule_id = @horaire;')
            $b += New-BesoinProprietaire $h.proprietaire $h.owner_sid
        }
        $l.Corps.Add(('IF NOT EXISTS (SELECT 1 FROM dbo.syspolicy_policies_internal WHERE name = {0})' -f $n))
        $l.Corps.Add((
            ('    EXEC dbo.sp_syspolicy_add_policy @name = {0}, @condition_name = {1}, @policy_category = {2}, ' +
                '@description = {3}, @help_text = {4}, @help_link = {5}, @schedule_uid = @uid, ' +
                '@execution_mode = {6}, @is_enabled = 0, @root_condition_name = {7}, @object_set = {8}, ' +
                '@policy_id = @id OUTPUT;') -f
                $n, (Get-TexteLot $l $p.condition 'nvarchar(128)'),
                (Get-TexteLot $l ([string]$p.categorie) 'nvarchar(128)'), (Get-TexteLot $l $p.description),
                (Get-TexteLot $l $p.help_text 'nvarchar(4000)'), (Get-TexteLot $l $p.help_link 'nvarchar(2083)'),
                (Get-EntierLot $p.mode), (Get-TexteLot $l ([string]$p.racine) 'nvarchar(128)'),
                (Get-TexteLot $l $p.ensemble 'nvarchar(128)')
        ))
        Add-Element 'stratégie' $p.name ([ordered]@{
            'condition' = [string]$p.condition
            'catégorie' = [string]$p.categorie
            'mode' = [string]$p.mode
            'horaire' = $(if ($h) { [string]$h.name } else { '' })
            'restriction' = [string]$p.racine
            'textes' = (Get-ResumeTexte ('{0}/{1}/{2}' -f $p.description, $p.help_text, $p.help_link))
        }) '82-strategies' $l $b 'auto' '' @{ actif = [int][bool]$p.active }
    }
}

function Read-AbonnementsStrategies {
    <#
       Abonnements d'une base à une catégorie de stratégies.
       Lit      : syspolicy_policy_category_subscriptions_internal.
       Écrit    : 82-strategies.sql. La base doit déjà être sur la cible.
    #>
    param([Parameter(Mandatory = $true)]$Connexion)
    foreach ($s in @(
            Read-Msdb $Connexion '
                SELECT s.target_type AS genre, s.target_object AS objet, c.name AS categorie
                FROM dbo.syspolicy_policy_category_subscriptions_internal AS s
                JOIN dbo.syspolicy_policy_categories_internal AS c ON c.policy_category_id = s.policy_category_id
                ORDER BY s.target_object, c.name;'
        )) {
        $l = New-Lot
        $o = Get-TexteLot $l $s.objet 'nvarchar(128)'
        $c = Get-TexteLot $l $s.categorie 'nvarchar(128)'
        $l.Corps.Add('DECLARE @id int;')
        $l.Corps.Add((
            ('IF NOT EXISTS (SELECT 1 FROM dbo.syspolicy_policy_category_subscriptions_internal AS s JOIN ' +
                'dbo.syspolicy_policy_categories_internal AS c ON c.policy_category_id = s.policy_category_id WHERE ' +
                's.target_object = {0} AND c.name = {1})') -f
                $o, $c
        ))
        $l.Corps.Add((
            ('    EXEC dbo.sp_syspolicy_add_policy_category_subscription @target_type = {0}, ' +
                '@target_object = {1}, @policy_category = {2}, @policy_category_subscription_id = @id OUTPUT;') -f
                (Get-TexteLot $l $s.genre 'nvarchar(128)'), $o, $c
        ))
        Add-Element 'abonnement à une catégorie de stratégies' ('{0} / {1}' -f $s.objet, $s.categorie) ([ordered]@{
            'genre' = [string]$s.genre
        }) '82-strategies' $l @(New-Besoin 'base' $s.objet) -Cles @($s.objet, $s.categorie)
    }
}
#endregion 18-Famille-Strategies

#region 19-Famille-Serveurs
<#
    19-Famille-Serveurs.ps1 : Serveurs centraux, multiserveur, Log Shipping et routes.

    Tout ce qui parle d'un autre serveur. Seuls les serveurs centraux et les routes se rejouent ; le reste est cité,
    à reconfigurer.

    Chargé par 00-Charger.ps1. Ce fichier ne fait rien seul.
#>

function Read-FamilleServeursCentraux {
    <#
       Serveurs enregistrés de façon centrale (Central Management Server), et leurs groupes.
       Lit      : sysmanagement_shared_server_groups_internal, sysmanagement_shared_registered_servers_internal.
       Écrit    : 83-serveurs-centraux.sql.
       Pourquoi : deux groupes peuvent porter le même nom sous deux parents. Le lot descend donc l'arbre, nom par
                  nom.
    #>
    param([Parameter(Mandatory = $true)]$Connexion)
    $groupes = @{}
    foreach ($g in @(
            Read-Msdb $Connexion '
                SELECT g.server_group_id AS id, g.name, g.description, g.server_type AS genre,
                    g.parent_id AS parent, g.is_system_object AS systeme
                FROM dbo.sysmanagement_shared_server_groups_internal AS g;'
        )) { $groupes[[int]$g.id] = $g }
    $descente = {
        # T-SQL qui descend, nom par nom, jusqu'au groupe : @groupe vaut NULL si un maillon manque.
        param($Lot, $Id)
        $chaine = @()
        $x = $groupes[[int]$Id]
        $tours = 0
        while ($x -and -not $x.systeme -and $tours -lt 100) {
            $chaine = @($x) + $chaine
            if ($null -eq $x.parent) { $x = $null } else { $x = $groupes[[int]$x.parent] }
            $tours++
        }
        $genre = [int]$groupes[[int]$Id].genre
        $Lot.Corps.Add((
            ('SET @groupe = (SELECT TOP (1) server_group_id FROM dbo.sysmanagement_shared_server_groups_internal ' +
                'WHERE is_system_object = 1 AND server_type = {0} ORDER BY server_group_id);') -f
                $genre
        ))
        foreach ($m in $chaine) {
            $Lot.Corps.Add((
                ('SET @groupe = (SELECT server_group_id FROM dbo.sysmanagement_shared_server_groups_internal WHERE ' +
                    'parent_id = @groupe AND name = {0});') -f
                    (Get-TexteLot $Lot $m.name 'nvarchar(128)')
            ))
        }
    }
    $chemin = {
        param($Id)
        $c = '\'
        $x = $groupes[[int]$Id]
        $tours = 0
        while ($x -and -not $x.systeme -and $tours -lt 100) {
            $c = '\' + $x.name + $c
            if ($null -eq $x.parent) { $x = $null } else { $x = $groupes[[int]$x.parent] }
            $tours++
        }
        return $c
    }
    foreach ($g in @(
            $groupes.Values |
                Where-Object { -not $_.systeme } |
                Sort-Object { ((& $chemin $_.id) -split '\\').Count }, { & $chemin $_.id }
        )) {
        $l = New-Lot
        $l.Corps.Add('DECLARE @groupe int, @id int;')
        & $descente $l $g.parent
        $n = Get-TexteLot $l $g.name 'nvarchar(128)'
        $l.Corps.Add((
            ('IF NOT EXISTS (SELECT 1 FROM dbo.sysmanagement_shared_server_groups_internal WHERE parent_id = ' +
                '@groupe AND name = {0})') -f
                $n
        ))
        $l.Corps.Add((
            ('    EXEC dbo.sp_sysmanagement_add_shared_server_group @name = {0}, @description = {1}, ' +
                '@parent_id = @groupe, @server_type = {2}, @server_group_id = @id OUTPUT;') -f
                $n, (Get-TexteLot $l $g.description), (Get-EntierLot $g.genre)
        ))
        Set-NomMasque $g (& $chemin $g.id)
        Add-Element 'groupe de serveurs centraux' (& $chemin $g.id) ([ordered]@{
            'genre' = [string]$g.genre
            'description' = [string]$g.description
        }) '83-serveurs-centraux' $l -Cles @($g.name)
    }
    foreach ($s in @(
            Read-Msdb $Connexion '
                SELECT s.server_group_id AS groupe, s.name, s.server_name AS serveur, s.description,
                    s.server_type AS genre
                FROM dbo.sysmanagement_shared_registered_servers_internal AS s
                ORDER BY s.name;'
        )) {
        $l = New-Lot
        $l.Corps.Add('DECLARE @groupe int, @id int;')
        & $descente $l $s.groupe
        $n = Get-TexteLot $l $s.name 'nvarchar(128)'
        $l.Corps.Add((
            ('IF NOT EXISTS (SELECT 1 FROM dbo.sysmanagement_shared_registered_servers_internal WHERE ' +
                'server_group_id = @groupe AND name = {0})') -f
                $n
        ))
        $l.Corps.Add((
            ('    EXEC dbo.sp_sysmanagement_add_shared_registered_server @name = {0}, ' +
                '@server_group_id = @groupe, @server_name = {1}, @description = {2}, @server_type = {3}, ' +
                '@server_id = @id OUTPUT;') -f
                $n, (Get-TexteLot $l $s.serveur 'nvarchar(128)'), (Get-TexteLot $l $s.description),
                (Get-EntierLot $s.genre)
        ))
        Set-NomMasque $s ((& $chemin $s.groupe) + $s.name)
        Add-Element 'serveur central' ((& $chemin $s.groupe) + $s.name) ([ordered]@{
            'serveur' = [string]$s.serveur
            'genre' = [string]$s.genre
            'description' = [string]$s.description
        }) '83-serveurs-centraux' $l -Cles @($s.name)
    }
    if (@($script:Elements | Where-Object { $_.Type -eq 'serveur central' }).Count) {
        Add-Point 3 'serveur central' 'serveurs centraux (CMS)' (
            'Cette instance est un serveur central de gestion.'
        ) 'Prévenir les personnes dont SSMS pointe encore vers l''ancien serveur central.'
    }
}

function Read-Multiserveur {
    <#
       Serveurs cibles et groupes de serveurs cibles, si cette instance est un serveur maître : cités, à réinscrire.
       Lit      : systargetservers, systargetservergroups, systargetservergroupmembers.
    #>
    param([Parameter(Mandatory = $true)]$Connexion)
    foreach ($t in @(
            Read-Msdb $Connexion '
                SELECT t.server_name AS nom, t.location AS lieu
                FROM dbo.systargetservers AS t
                ORDER BY t.server_name;'
        )) {
        Add-Element 'serveur cible (multiserveur)' $t.nom ([ordered]@{ 'lieu' = [string]$t.lieu }) '' $null @() 'manuel'
        Add-Point 2 'serveur cible (multiserveur)' $t.nom (
            'Inscrit auprès de cette instance, qui est un serveur maître.'
        ) ('Sur ce serveur : sp_msx_defect, puis sp_msx_enlist vers le nouveau maître. Un maître 2025 n''accepte que des ' +
            'cibles 2019, 2022 ou 2025.')
    }
    foreach ($t in @(
            Read-Msdb $Connexion '
                SELECT g.name AS nom, (SELECT COUNT(*) FROM dbo.systargetservergroupmembers AS m
                    WHERE m.servergroup_id = g.servergroup_id) AS membres
                FROM dbo.systargetservergroups AS g
                ORDER BY g.name;'
        )) {
        Add-Element 'groupe de serveurs cibles' $t.nom ([ordered]@{
            'membres' = [string]$t.membres
        }) '' $null @() 'manuel'
        Add-Point 2 'groupe de serveurs cibles' $t.nom (
            '{0} membre(s). Non repris : il n''a de sens qu''avec ses serveurs.' -f $t.membres
        ) 'sp_add_targetservergroup, une fois les cibles réinscrites.'
    }
}

function Read-LogShippingPrincipal {
    <#
       Log Shipping, côté serveur principal.
       Lit      : log_shipping_primary_databases, log_shipping_primary_secondaries, log_shipping_monitor_primary,
                  sysjobs.
       Écrit    : 99-annexe-non-rejoue.sql, pour lecture : les chemins sont à adapter avant de le jouer.
    #>
    param([Parameter(Mandatory = $true)]$Connexion)
    foreach ($p in @(
            Read-Msdb $Connexion '
                SELECT p.primary_database AS base, p.backup_directory AS dossier, p.backup_share AS partage,
                    p.backup_retention_period AS retention, j.name AS travail, p.monitor_server AS moniteur,
                    m.backup_threshold AS seuil, m.threshold_alert_enabled AS alerte,
                    m.history_retention_period AS historique, (SELECT COUNT(*)
                    FROM dbo.log_shipping_primary_secondaries AS s WHERE s.primary_id = p.primary_id) AS secondaires
                FROM dbo.log_shipping_primary_databases AS p
                LEFT JOIN dbo.sysjobs AS j ON j.job_id = p.backup_job_id
                LEFT JOIN dbo.log_shipping_monitor_primary AS m ON m.primary_id = p.primary_id
                ORDER BY p.primary_database;' -SiPresente
        )) {
        $l = New-Lot
        $b = Get-TexteLot $l $p.base 'nvarchar(128)'
        $l.Corps.Add('DECLARE @travail uniqueidentifier, @primaire uniqueidentifier, @moniteur sysname = @@SERVERNAME;')
        $l.Corps.Add((
            ('EXEC master.dbo.sp_add_log_shipping_primary_database @database = {0}, @backup_directory = {1}, ' +
                '@backup_share = {2}, @backup_job_name = {3}, @backup_retention_period = {4}, ' +
                '@monitor_server = @moniteur, @monitor_server_security_mode = 1, @backup_threshold = {5}, ' +
                '@threshold_alert_enabled = {6}, @history_retention_period = {7}, @backup_job_id = @travail OUTPUT, ' +
                '@primary_id = @primaire OUTPUT;') -f
                $b,
                (Get-TexteLot $l $p.dossier 'nvarchar(500)'),
                (Get-TexteLot $l $p.partage 'nvarchar(500)'),
                (Get-TexteLot $l $p.travail 'nvarchar(128)'),
                (Get-EntierLot $p.retention),
                (Get-EntierLot $(if ($null -ne $p.seuil) { $p.seuil } else { 60 })),
                (Get-EntierLot $(if ($null -ne $p.alerte) { $p.alerte } else { 1 })),
                (Get-EntierLot $(if ($null -ne $p.historique) { $p.historique } else { 5760 }))
        ))
        if ($null -eq $p.seuil) {
            Add-Point 3 'Log Shipping, principale' $p.base (
                'Ses seuils d''alerte sont sur le serveur moniteur : le T-SQL de l''annexe porte 60 et 5760 minutes, ' +
                'les valeurs par défaut.'
            ) 'Les relever sur le moniteur avant de le jouer.'
        }
        foreach ($s in @(
                Read-Msdb $Connexion '
                    SELECT p.primary_database AS base, s.secondary_server AS serveur, s.secondary_database AS copie
                    FROM dbo.log_shipping_primary_secondaries AS s
                    JOIN dbo.log_shipping_primary_databases AS p ON p.primary_id = s.primary_id;' -SiPresente |
                    Where-Object { $_.base -ceq $p.base }
            )) {
            $l.Corps.Add((
                ('EXEC master.dbo.sp_add_log_shipping_primary_secondary @primary_database = {0}, ' +
                    '@secondary_server = {1}, @secondary_database = {2};') -f
                    $b, (Get-TexteLot $l $s.serveur 'nvarchar(128)'), (Get-TexteLot $l $s.copie 'nvarchar(128)')
            ))
        }
        Add-Element 'Log Shipping, principale' $p.base ([ordered]@{
            'dossier' = [string]$p.dossier
            'partage' = [string]$p.partage
            'rétention' = [string]$p.retention
            'travail' = [string]$p.travail
            'secondaires' = [string]$p.secondaires
        }) '99-annexe-non-rejoue' $l @() 'manuel' '' @{} -SansTransaction
        Add-Point 2 'Log Shipping, principale' $p.base (
            ('Base envoyée vers {0} serveur(s) secondaire(s), sauvegardes dans {1}. ' +
                'Rejouer ses travaux seuls ne servirait à rien.') -f
                $p.secondaires, $p.partage
        ) ('Adapter les chemins, puis jouer à la main le T-SQL de 99-annexe-non-rejoue.sql ; les secondaires se ' +
            'reconfigurent aussi.')
    }
}

function Read-LogShippingSecondaire {
    <#
       Log Shipping, côté serveur secondaire : cité, à reconfigurer.
       Lit      : log_shipping_secondary_databases, log_shipping_secondary.
    #>
    param([Parameter(Mandatory = $true)]$Connexion)
    foreach ($p in @(
            Read-Msdb $Connexion '
                SELECT d.secondary_database AS base, s.primary_server AS serveur, s.primary_database AS source,
                    s.backup_source_directory AS dossier
                FROM dbo.log_shipping_secondary_databases AS d
                JOIN dbo.log_shipping_secondary AS s ON s.secondary_id = d.secondary_id
                ORDER BY d.secondary_database;' -SiPresente
        )) {
        Add-Element 'Log Shipping, secondaire' $p.base ([ordered]@{
            'principale' = ('{0}.{1}' -f $p.serveur, $p.source)
            'dossier' = [string]$p.dossier
        }) '' $null @() 'manuel'
        Add-Point 2 'Log Shipping, secondaire' $p.base (
            'Copie de {0} venue de {1}.' -f $p.source, $p.serveur
        ) ('Reconfigurer le secondaire sur le nouveau serveur ; un secondaire 2025 ne revient plus vers une ' +
            'version plus ancienne.')
    }
}

function Read-LogShippingMoniteur {
    <#
       Log Shipping, côté moniteur : les bases d'AUTRES serveurs que cette instance surveille.
       Lit      : log_shipping_monitor_primary, log_shipping_monitor_secondary ; et log_shipping_primary_databases,
                  log_shipping_secondary, pour écarter les bases d'ici, déjà citées.
       Pourquoi : cité, jamais repris. D'après Microsoft, le moniteur ne se change pas sans retirer d'abord le Log Shipping.
    #>
    param([Parameter(Mandatory = $true)]$Connexion)
    foreach ($m in @(
            Read-Msdb $Connexion '
                SELECT m.primary_server AS serveur, m.primary_database AS base, N''principale'' AS role_
                FROM dbo.log_shipping_monitor_primary AS m
                WHERE NOT EXISTS (SELECT 1 FROM dbo.log_shipping_primary_databases AS p WHERE p.primary_id = m.primary_id)
                UNION ALL
                SELECT s.secondary_server, s.secondary_database, N''secondaire''
                FROM dbo.log_shipping_monitor_secondary AS s
                WHERE NOT EXISTS (SELECT 1 FROM dbo.log_shipping_secondary AS x WHERE x.secondary_id = s.secondary_id)
                ORDER BY serveur, base;' -SiPresente
        )) {
        $nom = '{0} / {1}' -f $m.serveur, $m.base
        Add-Element 'Log Shipping, surveillé' $nom ([ordered]@{ 'rôle' = [string]$m.role_ }) '' $null @() 'manuel'
        Add-Point 2 'Log Shipping, surveillé' $nom (
            'Base {0} d''un autre serveur, dont cette instance est le moniteur. Non repris.' -f $m.role_
        ) 'Retirer le Log Shipping de ce serveur, puis le reconfigurer avec le nouveau moniteur : il ne se change pas après coup.'
    }
}

function Read-Routes {
    <#
       Routes Service Broker ajoutées dans msdb : c'est là que SQL Server cherche une route pour les messages venus
       d'ailleurs.
       Lit      : sys.routes.
       Écrit    : 87-routes.sql. Une route à durée limitée est citée, pas reprise.
    #>
    param([Parameter(Mandatory = $true)]$Connexion)
    foreach ($r in @(
            Invoke-Requete $Connexion '
                SELECT r.name AS nom, r.remote_service_name AS service, r.broker_instance AS instance,
                    r.lifetime AS expire, r.address AS adresse, r.mirror_address AS miroir
                FROM sys.routes AS r
                WHERE r.name <> N''AutoCreatedLocal''
                ORDER BY r.name;'
        )) {
        $pr = [ordered]@{
            'service' = [string]$r.service
            'adresse' = [string]$r.adresse
            'miroir' = [string]$r.miroir
            'instance' = [string]$r.instance
        }
        if ($r.expire) {
            Add-Element 'route' $r.nom $pr '' $null @() 'manuel'
            Add-Point 2 'route' $r.nom (
                'Route à durée limitée, jusqu''au {0:dd/MM/yyyy HH:mm} (UTC).' -f $r.expire
            ) 'La refaire avec CREATE ROUTE si elle sert encore.'
            continue
        }
        $l = New-Lot
        $n = Get-TexteLot $l $r.nom 'nvarchar(128)'
        $l.Corps.Add(('IF NOT EXISTS (SELECT 1 FROM sys.routes WHERE name = {0})' -f $n))
        $l.Corps.Add('BEGIN')
        $l.Corps.Add((
            ('DECLARE @sql nvarchar(max) = CAST(N''CREATE ROUTE '' AS nvarchar(max)) + QUOTENAME({0}) + N'' WITH ' +
                'ADDRESS = N'''''' + REPLACE({1}, N'''''''', N'''''''''''') + N'''''''';') -f
                $n, (Get-TexteLot $l $r.adresse 'nvarchar(256)')
        ))
        foreach ($x in @(
                @('SERVICE_NAME', $r.service), @('BROKER_INSTANCE', $r.instance), @('MIRROR_ADDRESS', $r.miroir)
            )) {
            if ($x[1]) {
                $l.Corps.Add((
                    'SET @sql = @sql + N'', {0} = N'''''' + REPLACE({1}, N'''''''', N'''''''''''') + N'''''''';' -f
                        $x[0], (Get-TexteLot $l $x[1] 'nvarchar(256)')
                ))
            }
        }
        $l.Corps.Add('EXEC sys.sp_executesql @sql;')
        $l.Corps.Add('END;')
        Add-Element 'route' $r.nom $pr '87-routes' $l
        Add-Point 3 'route' $r.nom (
            'Route Service Broker reprise, vers « {0} ».' -f (ConvertTo-NomCite $r.adresse)
        ) 'Vérifier que cette adresse est encore la bonne.'
    }
}
#endregion 19-Famille-Serveurs

#region 20-Famille-Collecteur
<#
    20-Famille-Collecteur.ps1 : Collecteur de données.

    Repris arrêté : le démarrer demande un entrepôt de données prêt.

    Chargé par 00-Charger.ps1. Ce fichier ne fait rien seul.
#>

function Read-FamilleCollecteur {
    <# Lit le collecteur de données : ses réglages, puis les ensembles de collecte ajoutés. #>
    param(
        [Parameter(Mandatory = $true)]$Connexion,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$Horaires
    )
    Read-ReglagesCollecteur $Connexion
    Read-TypesCollecteur $Connexion
    Read-EnsemblesCollecte $Connexion $Horaires
}

function Read-TypesCollecteur {
    <#
       Types de collecteur créés sur place : cités, jamais repris.
       Lit      : syscollector_collector_types_internal. Les quatre que Microsoft livre sont écartés.
       Pourquoi : un type s'appuie sur deux paquets SSIS à lui, que seul son installateur sait poser. Un ensemble de collecte qui
                  l'emploie serait refusé par le nouveau serveur, sans que la raison se voie.
    #>
    param([Parameter(Mandatory = $true)]$Connexion)
    foreach ($t in @(
            Read-Msdb $Connexion '
                SELECT t.name AS nom
                FROM dbo.syscollector_collector_types_internal AS t
                WHERE t.is_system = 0
                ORDER BY t.name;'
        )) {
        Add-Element 'type de collecteur' $t.nom ([ordered]@{}) '' $null @() 'manuel'
        Add-Point 2 'type de collecteur' $t.nom (
            'Créé sur place : non repris. Les ensembles de collecte qui l''emploient seront refusés sans lui.'
        ) 'Le réinstaller d''abord, avec l''outil qui l''avait posé (sp_syscollector_create_collector_type).'
    }
}

function Read-ReglagesCollecteur {
    <#
       Réglages du collecteur : entrepôt de données et cache.
       Lit      : syscollector_config_store_internal.
       Écrit    : 84-collecteur.sql. Le collecteur reste arrêté : le démarrer est un geste à part.
    #>
    param([Parameter(Mandatory = $true)]$Connexion)
    foreach ($g in @(
            Read-Msdb $Connexion '
                SELECT c.parameter_name AS nom, CONVERT(nvarchar(256), c.parameter_value) AS valeur
                FROM dbo.syscollector_config_store_internal AS c
                ORDER BY c.parameter_name;'
        )) {
        $pr = [ordered]@{ 'valeur' = [string]$g.valeur }
        if ($g.nom -eq 'MDWInstance') { Add-PointAncienServeur 'réglage du collecteur' $g.nom ([string]$g.valeur) 'Son entrepôt de données' }
        if ('MDWInstance', 'MDWDatabase', 'CacheDirectory', 'CacheWindow' -notcontains $g.nom) {
            Add-Element 'réglage du collecteur' $g.nom $pr '' $null @() 'manuel'
            if ($g.nom -eq 'CollectorEnabled' -and [string]$g.valeur -eq '1') {
                Add-Point 2 'réglage du collecteur' $g.nom (
                    'Le collecteur de données était en marche. Il reste arrêté après l''import.'
                ) 'Le démarrer dans SSMS (Management, Data Collection) quand l''entrepôt de données est prêt.'
            }
            continue
        }
        Add-Element 'réglage du collecteur' $g.nom $pr '84-collecteur' (
            New-LotReglage 'réglage du collecteur' $g.nom $pr
        )
    }
}

function Read-EnsemblesCollecte {
    <#
       Ensembles de collecte ajoutés par vos équipes, avec leurs éléments.
       Lit      : syscollector_collection_sets_internal, syscollector_collection_items_internal, sysproxies.
       Écrit    : 84-collecteur.sql, toujours arrêtés.
       Cité     : ensemble de Microsoft en marche, à redémarrer dans SSMS ; mot de passe dans une requête, et alors
                  l'ensemble n'est pas repris.
    #>
    param(
        [Parameter(Mandatory = $true)]$Connexion,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$Horaires
    )
    $parUid = @{}
    foreach ($h in $Horaires) { $parUid[[string]$h.uid] = $h }
    $ensembles = @(
        Read-Msdb $Connexion '
            SELECT s.collection_set_id AS id, s.name, s.target AS cible, s.collection_mode AS mode,
                s.days_until_expiration AS jours, s.logging_level AS journal, s.description,
                CONVERT(varchar(36), s.schedule_uid) AS uid, s.is_running AS en_marche, s.is_system AS systeme,
                p.name AS proxy
            FROM dbo.syscollector_collection_sets_internal AS s
            LEFT JOIN dbo.sysproxies AS p ON p.proxy_id = s.proxy_id
            ORDER BY s.name;'
    )
    $articles = @(
        Read-Msdb $Connexion '
            SELECT i.collection_set_id AS ensemble, CONVERT(varchar(36), i.collector_type_uid) AS genre, i.name,
                i.frequency AS frequence, CONVERT(nvarchar(max), i.parameters) AS parametres
            FROM dbo.syscollector_collection_items_internal AS i
            ORDER BY i.collection_item_id;'
    )
    foreach ($s in $ensembles) {
        if ($s.systeme) {
            if ($s.en_marche) {
                Add-Point 2 'ensemble de collecte' $s.name (
                    'Ensemble livré par Microsoft, en marche sur l''ancien serveur.'
                ) 'Le démarrer dans SSMS sur le nouveau, une fois l''entrepôt réglé.'
            }
            continue
        }
        $h = $null
        if ($s.uid) { $h = $parUid[[string]$s.uid] }
        $l = New-Lot
        $n = Get-TexteLot $l $s.name 'nvarchar(128)'
        $b = @()
        $l.Corps.Add(
            'DECLARE @id int, @article int, @uid uniqueidentifier, @horaire int, @horaire_uid uniqueidentifier;'
        )
        if ($h) {
            if (Test-HoraireMicrosoft $h.name) {
                $l.Corps.Add((
                    '
                        SELECT TOP (1) @horaire_uid = schedule_uid
                        FROM dbo.sysschedules
                        WHERE name = {0}
                        ORDER BY schedule_id;' -f
                        (Get-TexteLot $l $h.name 'nvarchar(128)')
                ))
            }
            else {
                $r = Get-RechercheHoraire $l $h '@horaire'
                $l.Corps.Add($r.Sql)
                $l.Corps.Add('SELECT @horaire_uid = schedule_uid FROM dbo.sysschedules WHERE schedule_id = @horaire;')
            }
        }
        $l.Corps.Add(('IF NOT EXISTS (SELECT 1 FROM dbo.syscollector_collection_sets_internal WHERE name = {0})' -f $n))
        $l.Corps.Add('BEGIN')
        $l.Corps.Add((
            ('EXEC dbo.sp_syscollector_create_collection_set @name = {0}, @target = {1}, @collection_mode = {2}, ' +
                '@days_until_expiration = {3}, @proxy_name = {4}, @schedule_uid = @horaire_uid, ' +
                '@logging_level = {5}, @description = {6}, @collection_set_id = @id OUTPUT, ' +
                '@collection_set_uid = @uid OUTPUT;') -f
                $n, (Get-TexteLot $l $s.cible 'nvarchar(128)'), (Get-EntierLot $s.mode), (Get-EntierLot $s.jours),
                (Get-TexteLot $l $s.proxy 'nvarchar(128)'), (Get-EntierLot $s.journal),
                (Get-TexteLot $l $s.description 'nvarchar(4000)')
        ))
        $mes = @($articles | Where-Object { $_.ensemble -eq $s.id })
        $cache = @(
            $mes | Where-Object { (Hide-Commande ([string]$_.parametres) 'ligne') -cne [string]$_.parametres }
        ).Count
        foreach ($a in $mes) {
            $l.Corps.Add((
                ('EXEC dbo.sp_syscollector_create_collection_item @collection_set_id = @id, ' +
                    '@collector_type_uid = {0}, @name = {1}, @frequency = {2}, @parameters = {3}, ' +
                    '@collection_item_id = @article OUTPUT;') -f
                    (Get-GuidLot $a.genre), (Get-TexteLot $l $a.name 'nvarchar(128)'), (Get-EntierLot $a.frequence),
                    (Get-TexteLot $l $a.parametres)
            ))
        }
        $l.Corps.Add('END;')
        if ($s.proxy) { $b += New-Besoin 'proxy' $s.proxy }
        Add-Element 'ensemble de collecte' $s.name ([ordered]@{
            'mode' = [string]$s.mode
            'jours' = [string]$s.jours
            'journal' = [string]$s.journal
            'éléments' = [string]$mes.Count
            'horaire' = $(if ($h) { [string]$h.name } else { '' })
            'description' = [string]$s.description
        }) $(if ($cache) { '' } else { '84-collecteur' }) $(if ($cache) { $null } else { $l }) $b $(
            if ($cache) { 'manuel' } else { 'auto' }
        )
        if ($cache) {
            Add-Point 2 'ensemble de collecte' $s.name (
                'Un mot de passe est écrit dans une de ses requêtes : il n''est ni écrit, ni repris.'
            ) 'Le recréer sans mot de passe dans la requête.'
            continue
        }
        foreach ($a in $mes) {
            Add-Element 'élément de collecte' ('{0} / {1}' -f $s.name, $a.name) ([ordered]@{
                'genre' = [string]$a.genre
                'fréquence' = [string]$a.frequence
                'paramètres' = (Get-ResumeCommande $a.parametres 'ligne')
            }) '' $null @() 'auto' $s.name
        }
        if ($s.en_marche) {
            Add-Point 2 'ensemble de collecte' $s.name (
                'Était en marche ; repris arrêté.'
            ) 'Le démarrer dans SSMS quand l''entrepôt de données est prêt.'
        }
    }
}
#endregion 20-Famille-Collecteur

#region 21-Famille-Divers
<#
    21-Famille-Divers.ps1 : Ce qui ne se rejoue pas, mais doit être dit.

    Applications de la couche données, pages abîmées, CDC, clés, historiques, réglages de la base, et le filet des
    tables inconnues.

    Chargé par 00-Charger.ps1. Ce fichier ne fait rien seul.
#>

function Read-FamilleDivers {
    <# Lit ce qui ne se rejoue pas, ou presque : chaque élément est cité, avec le geste à faire. #>
    param([Parameter(Mandatory = $true)]$Connexion)
    Read-LogShippingPrincipal $Connexion
    Read-LogShippingSecondaire $Connexion
    Read-LogShippingMoniteur $Connexion
    Read-Multiserveur $Connexion
    Read-Routes $Connexion
    Read-ApplicationsDonnees $Connexion
    Read-PagesSuspectes $Connexion
    Read-ReglagesCdc $Connexion
    Read-ObjetsSecurite $Connexion
    Read-TablesInconnues $Connexion
    Read-Historique $Connexion
    Read-RolesServeur $Connexion
    Read-ReglagesBase $Connexion
}

function Read-ApplicationsDonnees {
    <#
       Bases enregistrées comme applications de la couche données : citées.
       Lit      : sysdac_instances_internal.
    #>
    param([Parameter(Mandatory = $true)]$Connexion)
    foreach ($d in @(
            Read-Msdb $Connexion '
                SELECT d.instance_name AS nom, d.type_name AS genre, d.type_version AS version, d.description
                FROM dbo.sysdac_instances_internal AS d
                ORDER BY d.instance_name;' -SiPresente
        )) {
        Add-Element 'application de la couche données' $d.nom ([ordered]@{
            'genre' = [string]$d.genre
            'version' = [string]$d.version
        }) '' $null @() 'manuel'
        Add-Point 2 'application de la couche données' $d.nom (
            'Base enregistrée comme application {0} version {1}. Non repris.' -f $d.genre, $d.version
        ) 'Si l''on s''en sert encore : SSMS, clic droit sur la base, Tasks, Register as Data-tier Application.'
    }
}

function Read-PagesSuspectes {
    <#
       Pages que SQL Server a notées comme abîmées. Dans « Avant tout » : la migration emporterait la corruption.
       Lit      : suspect_pages.
    #>
    param([Parameter(Mandatory = $true)]$Connexion)
    foreach ($p in @(
            Read-Msdb $Connexion '
                SELECT DB_NAME(p.database_id) AS base, p.database_id, p.file_id, p.page_id, p.event_type AS genre,
                    p.error_count AS erreurs
                FROM dbo.suspect_pages AS p
                ORDER BY p.database_id, p.file_id, p.page_id;'
        )) {
        $nom = '{0} fichier {1} page {2}' -f $p.base, $p.file_id, $p.page_id
        Add-Element 'page suspecte' $nom ([ordered]@{
            'événement' = [string]$p.genre
            'erreurs' = [string]$p.erreurs
        }) '' $null @() 'manuel'
        if (1, 2, 3 -contains [int]$p.genre) {
            Add-Point 1 'page suspecte' $nom (
                'SQL Server a noté une page abîmée dans cette base : la migration emporterait la corruption.'
            ) 'DBCC CHECKDB sur l''ancien serveur AVANT toute migration de cette base.'
        }
        else { Add-Point 3 'page suspecte' $nom 'Page abîmée puis réparée ou restaurée. Non repris.' }
    }
}

function Read-ReglagesCdc {
    <#
       Réglages de la capture de données modifiées (CDC) : cités, avec l'ordre à lancer dans la base migrée.
       Lit      : cdc_jobs.
    #>
    param([Parameter(Mandatory = $true)]$Connexion)
    foreach ($c in @(
            Read-Msdb $Connexion '
                SELECT DB_NAME(c.database_id) AS base, c.job_type AS genre, c.maxtrans, c.maxscans,
                    c.continuous AS continu, c.pollinginterval AS pause, c.retention AS retention,
                    c.threshold AS seuil
                FROM dbo.cdc_jobs AS c
                ORDER BY 1, 2;' -SiPresente
        )) {
        if ($c.genre -eq 'capture') {
            Add-Point 2 'réglage de la CDC' ('{0} / capture' -f $c.base) (
                'maxtrans {0}, maxscans {1}, continu {2}, pause {3} s.' -f
                    $c.maxtrans, $c.maxscans, [int][bool]$c.continu, $c.pause
            ) (
                ('Dans la base migrée, après sp_cdc_add_job : EXEC sys.sp_cdc_change_job @job_type = N''capture'', ' +
                    '@maxtrans = {0}, @maxscans = {1}, @continuous = {2}, @pollinginterval = {3};') -f
                    $c.maxtrans, $c.maxscans, [int][bool]$c.continu, $c.pause
            )
        }
        else {
            Add-Point 2 'réglage de la CDC' ('{0} / nettoyage' -f $c.base) (
                'rétention {0} min, seuil {1}.' -f $c.retention, $c.seuil
            ) (
                ('Dans la base migrée, après sp_cdc_add_job : EXEC sys.sp_cdc_change_job @job_type = N''cleanup'', ' +
                    '@retention = {0}, @threshold = {1};') -f
                    $c.retention, $c.seuil
            )
        }
    }
}

function Read-ObjetsSecurite {
    <#
       Spécifications d'audit, clés et collections de schémas XML ajoutées dans msdb : citées.
       Lit      : sys.database_audit_specifications, sys.symmetric_keys, sys.asymmetric_keys,
                  sys.xml_schema_collections.
    #>
    param([Parameter(Mandatory = $true)]$Connexion)
    foreach ($a in @(
            Invoke-Requete $Connexion '
                SELECT N''spécification d''''audit'' AS genre, a.name AS nom
                FROM sys.database_audit_specifications AS a
                UNION ALL SELECT N''clé symétrique'', k.name
                FROM sys.symmetric_keys AS k
                UNION ALL SELECT N''clé asymétrique'', k.name
                FROM sys.asymmetric_keys AS k
                UNION ALL SELECT N''collection de schémas XML'', x.name
                FROM sys.xml_schema_collections AS x
                WHERE x.xml_collection_id > 65535 AND x.name NOT LIKE N''schema_collection%'';'
        )) { Add-ObjetRefuse $a.genre $a.nom 'Ajoutée dans msdb par vos équipes : non reprise.' }
}

function Read-TablesInconnues {
    <#
       Filet : une table de Microsoft non vide que ces scripts ne connaissent pas est citée dans « Avant tout ».
       Lit      : sys.tables et sys.partitions, jamais la table.
       Pourquoi : une version de SQL Server que le banc n'a pas vue peut en avoir une de plus.
    #>
    param([Parameter(Mandatory = $true)]$Connexion)
    foreach ($x in @(
            Invoke-Requete $Connexion '
                SELECT t.name AS nom, SUM(p.rows) AS lignes
                FROM sys.tables AS t
                JOIN sys.partitions AS p ON p.object_id = t.object_id AND p.index_id IN (0, 1)
                WHERE t.is_ms_shipped = 1 AND t.schema_id = 1
                GROUP BY t.name
                HAVING SUM(p.rows) > 0
                ORDER BY t.name;'
        )) {
        if ($script:TablesMsdb -notcontains [string]$x.nom) {
            Add-Element 'table inconnue' $x.nom ([ordered]@{ 'lignes' = [string]$x.lignes }) '' $null @() 'manuel'
            Add-Point 1 'table inconnue' $x.nom (
                'Table de Microsoft que ces scripts ne connaissent pas, avec {0} ligne(s). Rien n''en est repris.' -f
                    $x.lignes
            ) 'Regarder ce qu''elle contient, et nous la signaler : elle est propre à cette version de SQL Server.'
        }
    }
}

function Read-Historique {
    <#
       Historiques : comptés par le catalogue, jamais rejoués.
       Lit      : sys.partitions.
       Pourquoi : Microsoft ne donne aucun moyen de les rejouer. Ils restent lisibles dans la copie de l'ancienne
                  msdb.
    #>
    param([Parameter(Mandatory = $true)]$Connexion)
    foreach ($x in @(
            @('sysjobhistory', 'historique des travaux'),
            @('sysjobstepslogs', 'journaux d''étapes en table'),
            @('backupset', 'historique des sauvegardes'),
            @('restorehistory', 'historique des restaurations'),
            @('sysmail_mailitems', 'courriels envoyés'),
            @('sysmaintplan_log', 'journal des plans de maintenance'),
            @('sysssislog', 'journal des paquets SSIS'),
            @('syspolicy_policy_execution_history_internal', 'historique des stratégies')
        )) {
        $nb = Get-Scalaire $Connexion '
            SELECT SUM(p.rows)
            FROM sys.partitions AS p
            JOIN sys.objects AS o ON o.object_id = p.object_id
            WHERE o.name = @t AND o.schema_id = 1 AND p.index_id IN (0, 1);' @{ t = $x[0] }
        if ([long]$nb -gt 0) {
            Add-Element 'historique' $x[1] ([ordered]@{ 'table' = $x[0]; 'lignes' = [string]$nb }) '' $null @() 'manuel'
            Add-Point 3 'historique' $x[1] (
                '{0} ligne(s) dans {1}. Non repris : Microsoft ne donne aucun moyen de le rejouer.' -f $nb, $x[0]
            ) 'Le lire dans la copie de l''ancienne msdb (table, jamais vue).'
        }
    }
}

function Read-RolesServeur {
    <#
       Rôles que l'ancienne instance tenait pour d'autres : cités s'ils servaient, jamais repris.
       Lit      : sys.partitions. Le nombre de lignes suffit à savoir si le rôle sert.
       Pourquoi : ils tiennent à l'identité du serveur. Les recopier laisserait croire que les autres machines ont suivi.
    #>
    param([Parameter(Mandatory = $true)]$Connexion)
    foreach ($x in @(
            @{
                Table = 'autoadmin_managed_databases%'
                Type = 'sauvegarde managée'
                Nom = 'sauvegarde managée vers Azure'
                Quoi = 'Des bases y sont inscrites. Non repris.'
                Geste = 'La reconfigurer avec managed_backup.sp_backup_config_basic et ses procédures sœurs.'
            }
            @{
                Table = 'sysutility_ucp_managed_instances_internal'
                Type = 'utilitaire SQL Server'
                Nom = 'point de contrôle'
                Quoi = 'Cette instance surveille d''autres instances (Utility Control Point). Non repris.'
                Geste = 'Créer un point de contrôle sur le nouveau serveur, puis y réinscrire chaque instance.'
            }
            @{
                Table = 'MSdistributiondbs'
                Type = 'réplication'
                Nom = 'distributeur'
                Quoi = 'Cette instance est distributeur de réplication. Non repris.'
                Geste = 'Recréer le distributeur par les scripts de réplication, avant les publications.'
            }
        )) {
        $n = Get-Scalaire $Connexion '
            SELECT SUM(p.rows)
            FROM sys.partitions AS p
            JOIN sys.objects AS o ON o.object_id = p.object_id
            WHERE o.name LIKE @t AND o.schema_id = 1 AND p.index_id IN (0, 1);' @{ t = $x.Table }
        if ([long]$n -gt 0) { Add-Point 2 $x.Type $x.Nom $x.Quoi $x.Geste }
    }
}

function Read-ReglagesBase {
    <#
       Mode de récupération, taille et options de l'ancienne msdb : cités s'ils s'écartent de l'origine.
       Lit      : sys.databases, sys.database_files.
    #>
    param([Parameter(Mandatory = $true)]$Connexion)
    foreach ($f in @(
            Invoke-Requete $Connexion '
                SELECT d.recovery_model_desc AS mode, (SELECT SUM(CAST(f.size AS bigint)) * 8 / 1024
                    FROM sys.database_files AS f WHERE f.type = 0) AS donnees,
                    (SELECT SUM(CAST(f.size AS bigint)) * 8 / 1024 FROM sys.database_files AS f
                    WHERE f.type = 1) AS journal, d.is_auto_shrink_on AS reduit, d.is_auto_close_on AS ferme,
                    d.is_read_committed_snapshot_on AS versions, d.is_broker_enabled AS broker,
                    d.is_trustworthy_on AS confiance, d.is_db_chaining_on AS chaine, d.snapshot_isolation_state AS instantane
                FROM sys.databases AS d
                WHERE d.database_id = DB_ID();'
        )) {
        Add-Element 'réglage de la base' 'msdb' ([ordered]@{
            'mode' = [string]$f.mode
            'données (Mo)' = [string]$f.donnees
            'journal (Mo)' = [string]$f.journal
        }) '' $null @() 'manuel'
        if ($f.mode -ne 'SIMPLE') {
            Add-Point 2 'réglage de la base' 'msdb' (
                ('L''ancienne msdb est en mode {0} : elle demande des sauvegardes de journal. ' +
                    'Le nouveau serveur reste en SIMPLE.') -f
                    $f.mode
            ) 'ALTER DATABASE msdb SET RECOVERY ..., si ce choix était voulu.'
        }
        $options = @(
            if ($f.reduit) { 'AUTO_SHRINK actif' }
            if ($f.ferme) { 'AUTO_CLOSE actif' }
            if ($f.versions) { 'READ_COMMITTED_SNAPSHOT actif' }
            if ($null -ne $f.broker -and -not $f.broker) { 'Service Broker coupé, donc messagerie à l''arrêt' }
            if ($null -ne $f.chaine -and -not $f.chaine) { 'chaînage des droits coupé' }
            if ($null -ne $f.instantane -and [int]$f.instantane -eq 0) { 'isolation d''instantané coupée' }
        )
        # En marche dans toute msdb neuve. Coupé, c'est un durcissement, et il serait perdu sans un mot (audit fonctionnel, D24).
        if ($null -ne $f.confiance -and -not $f.confiance) {
            Add-Point 2 'réglage de la base' 'msdb' (
                'TRUSTWORTHY était coupé sur l''ancienne msdb. Il est en marche dans toute msdb neuve : la porte est rouverte.'
            ) 'Si c''était voulu : ALTER DATABASE msdb SET TRUSTWORTHY OFF; l''essayer avant la bascule, des fonctions de msdb s''en servent.'
        }
        if ($options.Count) {
            Add-Point 3 'réglage de la base' 'msdb' (
                'Options changées sur l''ancienne msdb : {0}. Non reprises.' -f ($options -join ', ')
            ) 'Garder les valeurs du nouveau serveur, sauf raison connue de les changer (ALTER DATABASE msdb SET ...).'
        }
    }
}
#endregion 21-Famille-Divers

#region 22-Famille-Objets
<#
    22-Famille-Objets.ps1 : Objets ajoutés dans msdb par vos équipes.

    Rien n'en est recréé sans -AvecObjetsAjoutes : relire d'abord 90-objets-ajoutes.sql. Les tables ont leur propre
    fichier.

    Chargé par 00-Charger.ps1. Ce fichier ne fait rien seul.
#>

# Index que Microsoft pose sur ses tables de msdb (instmsdb.sql 2025). Tout autre index d'une table système a été ajouté.
$script:IndexMicrosoft = @(
    'ByAlertIDAndOperatorID',
    'ByID',
    'ByName',
    'IX_external_libraries_installed',
    'IX_facet_events_target_type_alias',
    'IX_sysdac_history_internal',
    'IX_sysmanagement_shared_registered_servers_clustGroupID',
    'IX_sysmanagement_shared_registered_servers_name',
    'IX_sysmanagement_shared_server_groups_clustParentGroupID',
    'IX_sysmanagement_shared_server_groups_name',
    'IX_syspolicy_policy_execution_history_internal_end_date_policy_id',
    'IX_syspolicy_policy_execution_history_internal_policy_id',
    'IX_syspolicy_system_health_state_internal_policy_id',
    'IX_syspolicy_system_health_state_internal_target_query_expression_with_id',
    'NCI_sysutility_resource_health_policies_urn_types',
    'NC_sysjobschedules_schedule_id',
    'UX_facet_events',
    'UX_syspolicy_levels',
    'UX_syspolicy_policy_category_subscriptions',
    'UX_syspolicy_target_sets',
    'backupmediafamilyuuid',
    'backupmediasetuuid',
    'backupsetDatabaseName',
    'backupsetDate',
    'backupsetMediaSetId',
    'backupsetuuid',
    'clust',
    'logmarkhistory1',
    'logmarkhistory2',
    'nc1',
    'nc2',
    'nc3',
    'nc4',
    'nonclust',
    'restorefileRestoreHistoryId',
    'restorefilegroupRestoreHistoryId',
    'restorehistorybackupset'
)

function Read-FamilleObjets {
    <# Lit les objets que vos équipes ont ajoutés dans msdb. Rien n'en est recréé sans -AvecObjetsAjoutes. #>
    param([Parameter(Mandatory = $true)]$Connexion)
    Read-SchemasAjoutes $Connexion
    Read-TypesAjoutes $Connexion
    Read-SequencesAjoutees $Connexion
    Read-SynonymesAjoutes $Connexion
    Read-TablesAjoutees $Connexion
    Read-ClesEtrangeres $Connexion
    Read-IndexAjoutes $Connexion
    Read-ModulesAjoutes $Connexion
    Read-ServiceBrokerAjoute $Connexion
    Read-ReperesPlan $Connexion
    Read-CertificatsAssemblies $Connexion
    Read-ProprietesEtendues $Connexion
}

function Get-TypeColonne {
    <#
       Rend le type d'une colonne en T-SQL (nvarchar(50), decimal(10,2), type ajouté...).
       Pourquoi : un nom de type peut contenir une fin de ligne suivie de GO. Il passe donc par QUOTENAME et
                  Get-Morceaux, jamais tel quel (relecture, D10).
    #>
    param($C)
    $t = [string]$C.type_nom
    # Un nom peut contenir une fin de ligne suivie de GO : jamais écrit tel quel (relecture, D10).
    if ($C.type_utilisateur) {
        return (
            'QUOTENAME({0}) + N''.'' + QUOTENAME({1})' -f
                (@(Get-Morceaux ([string]$C.type_schema)) -join ' + '), (@(Get-Morceaux $t) -join ' + ')
        )
    }
    $x = $t
    if ('varchar', 'char', 'varbinary', 'binary' -contains $t) {
        $x = '{0}({1})' -f $t, $(if ($C.taille -eq -1) { 'max' } else { $C.taille })
    }
    elseif ('nvarchar', 'nchar' -contains $t) {
        $x = '{0}({1})' -f $t, $(if ($C.taille -eq -1) { 'max' } else { [int]($C.taille / 2) })
    }
    elseif ('decimal', 'numeric' -contains $t) { $x = '{0}({1},{2})' -f $t, $C.chiffres, $C.decimales }
    elseif ('datetime2', 'time', 'datetimeoffset' -contains $t) { $x = '{0}({1})' -f $t, $C.decimales }
    elseif ($t -eq 'float' -and $C.chiffres -ne 53) { $x = 'float({0})' -f $C.chiffres }
    return ("N'{0}'" -f $x)
}

function Add-ObjetRefuse {
    <# Cite un objet qui n'est pas repris, avec la raison et le geste à faire. #>
    param(
        [string]$Type,
        [string]$Nom,
        [string]$Quoi,
        [string]$Geste = 'Le recréer depuis son script d''origine, de préférence dans une base d''administration et non dans msdb.'
    )
    Add-Element $Type $Nom ([ordered]@{}) '' $null @() 'manuel'
    Add-Point 2 $Type $Nom $Quoi $Geste
}

function Read-SchemasAjoutes {
    <#
       Schémas ajoutés dans msdb.
       Lit      : sys.schemas, sys.database_principals ; sys.objects et sys.types pour savoir s'ils servent.
       Écrit    : 90-objets-ajoutes.sql.
       Pourquoi : Microsoft donne à chacun de ses rôles un schéma du même nom, vide. Un schéma qui porte le nom de son propriétaire
                  n'est donc repris que s'il contient quelque chose ; sans lui, ce qu'il contient serait refusé (R24).
    #>
    param([Parameter(Mandatory = $true)]$Connexion)
    $f = '90-objets-ajoutes'
    # --- Schémas, types, séquences, synonymes
    foreach ($s in @(
            Invoke-Requete $Connexion '
                SELECT s.name AS nom, USER_NAME(s.principal_id) AS proprietaire
                FROM sys.schemas AS s
                WHERE s.schema_id > 4 AND s.schema_id < 16384 AND s.name NOT IN (N''smart_admin'',
                    N''managed_backup'', N''DataCollectorTypes'')
                    AND NOT EXISTS (SELECT 1 FROM sys.database_principals AS p WHERE p.name = s.name
                    AND p.type IN (''R'', ''S'', ''U'', ''G'') AND (p.name LIKE N''##%'' OR p.is_fixed_role = 1
                    OR (s.principal_id = p.principal_id
                    AND NOT EXISTS (SELECT 1 FROM sys.objects AS o WHERE o.schema_id = s.schema_id AND o.is_ms_shipped = 0)
                    AND NOT EXISTS (SELECT 1 FROM sys.types AS y WHERE y.schema_id = s.schema_id))))
                ORDER BY s.name;'
        )) {
        $l = New-Lot
        $n = Get-TexteLot $l $s.nom 'nvarchar(128)'
        $l.Corps.Add(('IF SCHEMA_ID({0}) IS NULL' -f $n))
        $l.Corps.Add('BEGIN')
        Add-OrdreDynamique $l 'CREATE SCHEMA ' @(
            ('QUOTENAME({0})' -f $n),
            'N'' AUTHORIZATION ''',
            ('QUOTENAME({0})' -f (Get-TexteLot $l $s.proprietaire 'nvarchar(128)'))
        )
        $l.Corps.Add('END;')
        Add-Element 'schéma ajouté' $s.nom ([ordered]@{ 'propriétaire' = [string]$s.proprietaire }) $f $l @(
            New-Besoin 'utilisateur' $s.proprietaire
        ) 'objets'
    }
}

function Read-TypesAjoutes {
    <#
       Types ajoutés dans msdb. Un type table ou .NET est cité, pas repris.
       Lit      : sys.types, sys.table_types.
       Écrit    : 90-objets-ajoutes.sql.
    #>
    param([Parameter(Mandatory = $true)]$Connexion)
    $f = '90-objets-ajoutes'
    foreach ($t in @(
            Invoke-Requete $Connexion '
                SELECT SCHEMA_NAME(t.schema_id) AS schema_nom, t.name AS nom, t.is_table_type AS table_,
                    t.is_assembly_type AS clr, t.is_nullable AS nul, b.name AS type_nom, t.max_length AS taille,
                    t.precision AS chiffres, t.scale AS decimales, CAST(0 AS bit) AS type_utilisateur
                FROM sys.types AS t
                LEFT JOIN sys.types AS b ON b.user_type_id = t.system_type_id AND b.is_user_defined = 0
                WHERE t.is_user_defined = 1 AND SCHEMA_NAME(t.schema_id) <> N''sys''
                    AND t.name NOT LIKE N''sysutility%'' AND NOT EXISTS (SELECT 1 FROM sys.table_types AS y
                    JOIN sys.objects AS o ON o.object_id = y.type_table_object_id
                    WHERE y.user_type_id = t.user_type_id AND o.is_ms_shipped = 1)
                ORDER BY t.user_type_id;'
        )) {
        $nom = '{0}.{1}' -f $t.schema_nom, $t.nom
        if ($t.table_ -or $t.clr) {
            Add-ObjetRefuse 'type ajouté' $nom 'Type table ou type .NET : non repris.'
            continue
        }
        $l = New-Lot
        $s = Get-TexteLot $l $t.schema_nom 'nvarchar(128)'
        $n = Get-TexteLot $l $t.nom 'nvarchar(128)'
        $l.Corps.Add((
            'IF NOT EXISTS (SELECT 1 FROM sys.types WHERE schema_id = SCHEMA_ID({0}) AND name = {1})' -f $s, $n
        ))
        $l.Corps.Add('BEGIN')
        Add-OrdreDynamique $l 'CREATE TYPE ' @(
            ('QUOTENAME({0}) + N''.'' + QUOTENAME({1})' -f $s, $n), 'N'' FROM ''', (Get-TypeColonne $t),
            $(if ($t.nul) { 'N'' NULL''' } else { 'N'' NOT NULL''' })
        )
        $l.Corps.Add('END;')
        Add-Element 'type ajouté' $nom ([ordered]@{
            'définition' = ((Get-TypeColonne $t) + $(if ($t.nul) { ' NULL' } else { ' NOT NULL' }))
        }) $f $l @() 'objets' -Cles @($t.schema_nom, $t.nom)
    }
}

function Read-SequencesAjoutees {
    <#
       Séquences ajoutées dans msdb.
       Lit      : sys.sequences.
       Écrit    : 90-objets-ajoutes.sql.
       Pourquoi : current_value est la DERNIÈRE valeur donnée. Repartir d'elle la donnerait deux fois (relecture,
                  D23).
    #>
    param([Parameter(Mandatory = $true)]$Connexion)
    $f = '90-objets-ajoutes'
    foreach ($q in @(
            Invoke-Requete $Connexion '
                SELECT SCHEMA_NAME(q.schema_id) AS schema_nom, q.name AS nom, TYPE_NAME(q.system_type_id) AS genre,
                    CONVERT(nvarchar(50), q.start_value) AS debut, CONVERT(nvarchar(50), q.increment) AS pas,
                    CONVERT(nvarchar(50), q.minimum_value) AS mini, CONVERT(nvarchar(50), q.maximum_value) AS maxi,
                    q.is_cycling AS boucle, CONVERT(nvarchar(50), q.current_value) AS actuelle
                FROM sys.sequences AS q
                WHERE q.is_ms_shipped = 0
                ORDER BY q.name;'
        )) {
        # current_value est la DERNIÈRE valeur donnée : repartir d'elle la donnerait deux fois (relecture, D23). Une séquence
        # encore à sa valeur de départ n'a sans doute jamais servi : SQL Server 2016 ne le dit pas.
        $suivante = [decimal]$q.actuelle
        if ([string]$q.actuelle -ne [string]$q.debut) {
            $suivante += [decimal]$q.pas
            if ($suivante -gt [decimal]$q.maxi -or $suivante -lt [decimal]$q.mini) {
                $suivante = $(
                    if ($q.boucle) {
                        if ([decimal]$q.pas -gt 0) { [decimal]$q.mini } else { [decimal]$q.maxi }
                    }
                    else { [decimal]$q.actuelle }
                )
            }
        }
        else {
            Add-Point 3 'séquence ajoutée' ('{0}.{1}' -f $q.schema_nom, $q.nom) (
                ('Reprise à {0}, sa valeur de départ. Si elle a déjà servi une fois, ' +
                    'cette valeur serait donnée deux fois.') -f
                    $q.debut
            ) 'ALTER SEQUENCE ... RESTART WITH, au besoin.'
        }
        $l = New-Lot
        $s = Get-TexteLot $l $q.schema_nom 'nvarchar(128)'
        $n = Get-TexteLot $l $q.nom 'nvarchar(128)'
        $l.Corps.Add((
            'IF NOT EXISTS (SELECT 1 FROM sys.sequences WHERE schema_id = SCHEMA_ID({0}) AND name = {1})' -f $s, $n
        ))
        $l.Corps.Add('BEGIN')
        Add-OrdreDynamique $l 'CREATE SEQUENCE ' @(
            ('QUOTENAME({0}) + N''.'' + QUOTENAME({1})' -f $s, $n),
            (
                'N'' AS {0} START WITH {1} INCREMENT BY {2} MINVALUE {3} MAXVALUE {4}{5}''' -f
                    $q.genre,
                    $suivante.ToString([System.Globalization.CultureInfo]::InvariantCulture),
                    $q.pas,
                    $q.mini,
                    $q.maxi,
                    $(if ($q.boucle) { ' CYCLE' } else { '' })
            )
        )
        $l.Corps.Add('END;')
        Add-Element 'séquence ajoutée' ('{0}.{1}' -f $q.schema_nom, $q.nom) ([ordered]@{
            'genre' = [string]$q.genre
            'pas' = [string]$q.pas
            'bornes' = ('{0} à {1}' -f $q.mini, $q.maxi)
        }) $f $l @() 'objets' -Cles @($q.schema_nom, $q.nom)
    }
}

function Read-SynonymesAjoutes {
    <#
       Synonymes ajoutés dans msdb.
       Lit      : sys.synonyms.
       Écrit    : 90-objets-ajoutes.sql. Une cible de forme inhabituelle est refusée : elle entrerait telle quelle
                  dans le T-SQL.
    #>
    param([Parameter(Mandatory = $true)]$Connexion)
    $f = '90-objets-ajoutes'
    foreach ($y in @(
            Invoke-Requete $Connexion '
                SELECT SCHEMA_NAME(y.schema_id) AS schema_nom, y.name AS nom, y.base_object_name AS cible
                FROM sys.synonyms AS y
                WHERE y.is_ms_shipped = 0
                ORDER BY y.name;'
        )) {
        $nom = '{0}.{1}' -f $y.schema_nom, $y.nom
        # base_object_name est déjà découpé et entre crochets par SQL Server ; toute autre forme est refusée.
        if ([string]$y.cible -notmatch '^(\[(?:[^\]\x00-\x1F]|\]\])+\]\.?){1,4}$') {
            Add-ObjetRefuse 'synonyme ajouté' $nom 'Sa cible a une forme inhabituelle : non repris.'
            continue
        }
        $l = New-Lot
        $s = Get-TexteLot $l $y.schema_nom 'nvarchar(128)'
        $n = Get-TexteLot $l $y.nom 'nvarchar(128)'
        $l.Corps.Add((
            'IF NOT EXISTS (SELECT 1 FROM sys.synonyms WHERE schema_id = SCHEMA_ID({0}) AND name = {1})' -f $s, $n
        ))
        $l.Corps.Add('BEGIN')
        Add-OrdreDynamique $l 'CREATE SYNONYM ' @(
            ('QUOTENAME({0}) + N''.'' + QUOTENAME({1})' -f $s, $n), 'N'' FOR ''', (Get-TexteLot $l $y.cible)
        )
        $l.Corps.Add('END;')
        Add-PointAncienServeur 'synonyme ajouté' $nom ([string]$y.cible) 'Sa cible'
        Add-Element 'synonyme ajouté' $nom ([ordered]@{ 'cible' = [string]$y.cible }) $f $l @() 'objets' -Cles @(
            $y.schema_nom, $y.nom
        )
    }
}

function Read-ClesEtrangeres {
    <#
       Clés étrangères des tables ajoutées : citées, à refaire après la reprise des tables.
       Lit      : sys.foreign_keys.
    #>
    param([Parameter(Mandatory = $true)]$Connexion)
    foreach ($k in @(
            Invoke-Requete $Connexion '
                SELECT k.name AS nom, OBJECT_SCHEMA_NAME(k.parent_object_id) AS s1,
                    OBJECT_NAME(k.parent_object_id) AS t1, OBJECT_SCHEMA_NAME(k.referenced_object_id) AS s2,
                    OBJECT_NAME(k.referenced_object_id) AS t2
                FROM sys.foreign_keys AS k
                WHERE k.is_ms_shipped = 0
                ORDER BY k.name;'
        )) {
        Add-ObjetRefuse 'clé étrangère ajoutée' ('{0}.{1} / {2}' -f $k.s1, $k.t1, $k.nom) (
            'Lie {0}.{1} à {2}.{3} : non reprise.' -f $k.s1, $k.t1, $k.s2, $k.t2
        ) 'ALTER TABLE ... ADD CONSTRAINT, après la reprise des tables.'
    }
}

function Read-IndexAjoutes {
    <#
       Index ajoutés par vos équipes sur des tables de Microsoft : cités, pas repris.
       Lit      : sys.indexes, sys.index_columns.
       Pourquoi : rien dans le catalogue ne les distingue de ceux de Microsoft, sauf leur nom
                  ($script:IndexMicrosoft).
    #>
    param([Parameter(Mandatory = $true)]$Connexion)
    foreach ($i in @(
            Invoke-Requete $Connexion '
                SELECT i.name AS nom, OBJECT_NAME(i.object_id) AS table_nom, i.type_desc AS genre,
                    STUFF((SELECT N'', '' + QUOTENAME(COL_NAME(c.object_id, c.column_id))
                    FROM sys.index_columns AS c WHERE c.object_id = i.object_id AND c.index_id = i.index_id
                    AND c.is_included_column = 0 ORDER BY c.key_ordinal FOR XML PATH(N''''), TYPE).value(N''.'',
                    N''nvarchar(max)''), 1, 2, N'''') AS cles
                FROM sys.indexes AS i
                JOIN sys.tables AS t ON t.object_id = i.object_id
                WHERE t.is_ms_shipped = 1 AND i.index_id > 1 AND i.is_primary_key = 0 AND i.is_unique_constraint = 0
                    AND i.is_hypothetical = 0 AND i.name IS NOT NULL
                ORDER BY t.name, i.name;'
        )) {
        if ($script:IndexMicrosoft -contains [string]$i.nom -or [string]$i.nom -match '^(nc|uc)\d?ls') { continue }
        Add-Element 'index ajouté' ('{0} / {1}' -f $i.table_nom, $i.nom) ([ordered]@{
            'colonnes' = [string]$i.cles
        }) '' $null @() 'manuel'
        Add-Point 2 'index ajouté' $i.nom (
            'Index ajouté sur la table de Microsoft {0} ({1}) : non repris.' -f $i.table_nom, $i.cles
        ) 'CREATE INDEX sur le nouveau serveur, si la purge ou les rapports deviennent lents.'
    }
}

function Read-ModulesAjoutes {
    <#
       Procédures, vues, fonctions et déclencheurs ajoutés.
       Lit      : sys.objects, sys.sql_modules, sys.triggers.
       Écrit    : par Add-Module. Les déclencheurs DDL ont leur propre fichier, joué en tout dernier.
    #>
    param([Parameter(Mandatory = $true)]$Connexion)
    $f = '90-objets-ajoutes'
    foreach ($m in @(
            Invoke-Requete $Connexion '
                SELECT o.object_id AS id, SCHEMA_NAME(o.schema_id) AS schema_nom, o.name AS nom,
                    RTRIM(o.type) AS genre, o.type_desc AS genre_nom, m.definition, m.uses_ansi_nulls AS ansi,
                    m.uses_quoted_identifier AS guillemets, OBJECT_NAME(o.parent_object_id) AS parent,
                    (SELECT p.is_ms_shipped FROM sys.objects AS p
                    WHERE p.object_id = o.parent_object_id) AS parent_systeme,
                    (SELECT g.is_disabled FROM sys.triggers AS g WHERE g.object_id = o.object_id) AS coupe,
                    m.execute_as_principal_id AS sous, o.principal_id AS possesseur
                FROM sys.objects AS o
                LEFT JOIN sys.sql_modules AS m ON m.object_id = o.object_id
                WHERE o.is_ms_shipped = 0 AND o.type IN (''P'', ''V'', ''FN'', ''IF'', ''TF'', ''TR'', ''PC'',
                    ''FS'', ''FT'', ''TA'', ''AF'', ''R'')
                ORDER BY CASE o.type WHEN ''FN'' THEN 1 WHEN ''IF'' THEN 1 WHEN ''TF'' THEN 1 WHEN ''V'' THEN 2
                    WHEN ''P'' THEN 3 ELSE 4 END, o.object_id;'
        )) { Add-Module $m $f }
    foreach ($m in @(
            Invoke-Requete $Connexion '
                SELECT t.object_id AS id, N''(base)'' AS schema_nom, t.name AS nom, N''DDL'' AS genre,
                    N''DATABASE_DDL_TRIGGER'' AS genre_nom, m.definition, m.uses_ansi_nulls AS ansi,
                    m.uses_quoted_identifier AS guillemets, NULL AS parent, NULL AS parent_systeme,
                    t.is_disabled AS coupe, m.execute_as_principal_id AS sous, NULL AS possesseur
                FROM sys.triggers AS t
                LEFT JOIN sys.sql_modules AS m ON m.object_id = t.object_id
                WHERE t.parent_class = 0 AND t.is_ms_shipped = 0
                ORDER BY t.name;'
        )) { Add-Module $m '97-declencheurs-ddl' }
}

# Un nom d'objet écrit dans du T-SQL : entre crochets, entre guillemets ou nu.
$script:MotifNomSql = '(?:\[(?:[^\]]|\]\])+\]|"(?:[^"]|"")+"|[\w@#$]+)'
$script:MotifCreation = New-Object System.Text.RegularExpressions.Regex (
    ('(?i)\bCREATE\s+(?:OR\s+ALTER\s+)?(?:PROC(?:EDURE)?|VIEW|FUNCTION|TRIGGER)\s+(?:(?<s>~)\s*\.\s*)?(?<n>~)' +
        '(?:\s+ON\s+(?:(?<ts>~)\s*\.\s*)?(?<t>~))?').Replace('~', $script:MotifNomSql),
    [System.Text.RegularExpressions.RegexOptions]::None, [timespan]::FromSeconds(10)
)

function Get-NomEcrit {
    <# Rend un nom sans ses crochets ni ses guillemets. #>
    param([AllowEmptyString()][string]$Texte)
    if ($Texte.StartsWith('[')) { return $Texte.Substring(1, $Texte.Length - 2).Replace(']]', ']') }
    if ($Texte.StartsWith('"')) { return $Texte.Substring(1, $Texte.Length - 2).Replace('""', '"') }
    return $Texte
}

function Test-NomDuTexte {
    <#
       Rend '' si le texte d'un objet le crée bien sous son nom et dans son schéma ; sinon la raison, prête à afficher.
       Pourquoi : SQL Server ne corrige pas le texte d'un objet renommé (sp_rename) ou déplacé (ALTER SCHEMA). Rejoué, il créerait
                  un autre objet. Et sans nom de schéma, un administrateur le créerait dans dbo : un déclencheur posé sur
                  « sysjobs » irait alors sur la vraie table de Microsoft (relecture 1.1, AUD-4 et R13).
       Un texte où rien n'est reconnu passe : le lot vérifie encore, une fois l'objet créé.
    #>
    param($M, [string]$Definition)
    $t = $script:JetonsSql.Replace($Definition, [System.Text.RegularExpressions.MatchEvaluator] {
            param($j)
            if ($j.Groups['c'].Success) { ' ' } elseif ($j.Groups['s'].Success) { '''''' } else { $j.Value }
        })
    $creation = $script:MotifCreation.Match($t)
    if (-not $creation.Success) { return '' }
    $attendu = [string]$M.nom
    $schema = [string]$M.schema_nom
    $nom = Get-NomEcrit $creation.Groups['n'].Value
    if ($nom -ne $attendu) {
        return ('Renommé depuis sa création : son texte porte encore le nom « {0} ». Rejoué, il créerait un autre objet.' -f $nom)
    }
    if ($M.genre -eq 'DDL') { return '' }
    $lu = $creation.Groups['s']
    if ($M.genre -eq 'TR') {
        $table = Get-NomEcrit $creation.Groups['t'].Value
        if ($table -and $table -ne [string]$M.parent) {
            return ('Sa table a été renommée : son texte vise encore « {0} ». Rejoué, il échouerait ou irait ailleurs.' -f $table)
        }
        $lu = $creation.Groups['ts']
    }
    $ecrit = $(if ($lu.Success) { Get-NomEcrit $lu.Value } else { 'dbo' })
    if ($ecrit -eq $schema) { return '' }
    if ($lu.Success) {
        return ('Déplacé depuis sa création : son texte vise encore le schéma « {0} ». Rejoué, il irait au mauvais endroit.' -f $ecrit)
    }
    return ('Son texte ne nomme pas son schéma, « {0} ». Rejoué par un administrateur, il irait dans dbo, au milieu des objets de ' +
        'Microsoft.') -f $schema
}

function Get-DangerModule {
    <#
       Rend pourquoi un objet ne doit pas être recréé par ce script, à cause des droits que son code prendrait ; ou ''.
       Pourquoi : « EXECUTE AS SELF » désigne celui qui crée l'objet. Sur l'ancien serveur, un simple utilisateur ; ici, vous : son code
                  tournerait avec les droits de sa (audit de sécurité 1.2, S1). Un objet donné à un autre par ALTER AUTHORIZATION
                  perdrait de même son propriétaire.
    #>
    param($M, [string]$Definition)
    $t = $script:JetonsSql.Replace($Definition, [System.Text.RegularExpressions.MatchEvaluator] {
            param($j)
            if ($j.Groups['c'].Success) { ' ' } elseif ($j.Groups['s'].Success) { '''''' } else { $j.Value }
        })
    if ($t -match '(?i)\bEXEC(?:UTE)?\s+AS\s+SELF\b') {
        return 'Il s''exécute sous le nom de qui l''a créé (EXECUTE AS SELF). Recréé par vous, il donnerait à qui l''appelle tous vos droits.'
    }
    if ($null -ne $M.possesseur) {
        return 'Il a un autre propriétaire que son schéma. Recréé par ce script, il changerait de mains, et de droits.'
    }
    return ''
}

function Add-Module {
    <#
       Prépare la reprise d'une procédure, vue, fonction ou d'un déclencheur ajouté.
       Écrit    : 90-objets-ajoutes.sql, joué seulement avec -AvecObjetsAjoutes. Un déclencheur posé sur une table
                  de Microsoft va dans l'annexe : il n'est jamais recréé.
       Pas repris, mais cités : objet chiffré, objet .NET, texte trop complexe à examiner, objet renommé ou déplacé
                  (Test-NomDuTexte), objet qui prendrait vos droits (Get-DangerModule).
       Pourquoi : le lot vérifie, dans la même transaction, que l'objet est né sous son nom, dans son schéma, et jamais sur une
                  table de Microsoft. Sinon tout est annulé (THROW 50007).
       Un déclencheur DDL naît toujours coupé. Actif, il s'exécuterait avec vos droits dès l'ordre suivant : celui d'un autre
                  déclencheur, d'un import relancé, d'un retour en arrière (vu au banc : 22 fois pendant un import). L'import et la
                  comparaison disent de le lire, et donnent l'ordre qui l'active.
    #>
    param($M, [string]$Famille)
    $type = @{
        'P' = 'procédure ajoutée'
        'V' = 'vue ajoutée'
        'FN' = 'fonction ajoutée'
        'IF' = 'fonction ajoutée'
        'TF' = 'fonction ajoutée'
        'TR' = 'déclencheur ajouté'
        'DDL' = 'déclencheur DDL de msdb'
    }[[string]$M.genre]
    $nom = '{0}.{1}' -f $M.schema_nom, $M.nom
    if (-not $type) {
        Add-ObjetRefuse 'objet ajouté' $nom ('{0} : non repris.' -f $M.genre_nom)
        return
    }
    if ($M.genre -eq 'DDL') {
        Add-Point 1 $type $nom (
            ('Déclencheur « {0} » : son code s''exécute à chaque changement de structure dans msdb, avec les droits de qui le fait, un ' +
                'administrateur le plus souvent. Recréé seulement avec -AvecObjetsAjoutes, et coupé ; coupé aussi dans la copie de l''ancienne ' +
                'msdb.') -f (ConvertTo-NomCite $M.nom)
        ) 'Lire son texte (97-declencheurs-ddl.sql, ou l''ancien serveur) avant de l''activer : l''import donne l''ordre à jouer.'
    }
    # Vieille vue de Microsoft, livrée sans sa marque (vu en 2016) : elle ne vient pas de vos équipes.
    if ($nom -eq 'dbo.sysdtslog90' -and $M.genre -eq 'V' -and [string]$M.definition -like '*sysssislog*') {
        Add-Point 3 'vue de Microsoft' $nom ('Ancien nom du journal des paquets SSIS (sysssislog), livré par Microsoft. ' +
            'Non reprise : la msdb 2025 ne l''a plus.') 'Rien à faire, sauf si un rapport la lit encore : lui faire lire sysssislog.'
        return
    }
    if ($null -eq $M.definition) {
        Add-ObjetRefuse $type $nom 'Objet chiffré : son texte ne peut pas être lu.'
        return
    }
    $definition = Hide-Commande ([string]$M.definition) 'TSQL'
    if ($null -eq $definition) {
        Add-ObjetRefuse $type $nom ('Son texte est trop complexe pour y chercher un mot de passe jusqu''au bout : il n''est ni écrit, ' +
            'ni rejoué.')
        return
    }
    $faux = ''
    if (-not $M.parent_systeme) { $faux = Test-NomDuTexte $M $definition }
    if ($faux) {
        Add-ObjetRefuse $type $nom $faux ('Dans SSMS, générer son script (Script as CREATE), y corriger le nom et le schéma, puis ' +
            'le jouer à la main sur le nouveau serveur.')
        return
    }
    if (-not $M.parent_systeme) { $faux = Get-DangerModule $M $definition }
    if ($faux) {
        Add-ObjetRefuse $type $nom $faux ('Lire son texte sur l''ancien serveur. S''il est légitime, le recréer à la main avec ' +
            'EXECUTE AS un utilisateur précis, puis rendre son propriétaire : ALTER AUTHORIZATION.')
        return
    }
    $pr = [ordered]@{ 'texte' = (Get-ResumeCommande $M.definition 'TSQL'); 'sur' = [string]$M.parent }
    $l = New-Lot
    $n = Get-TexteLot $l $M.nom 'nvarchar(128)'
    $existe = 'IF NOT EXISTS (SELECT 1 FROM sys.objects WHERE schema_id = SCHEMA_ID({0}) AND name = {1})' -f
        (Get-TexteLot $l $M.schema_nom 'nvarchar(128)'), $n
    $enPlace = ('IF NOT EXISTS (SELECT 1 FROM sys.objects AS o LEFT JOIN sys.objects AS p ON p.object_id = o.parent_object_id ' +
        'WHERE o.schema_id = SCHEMA_ID({0}) AND o.name = {1} AND o.is_ms_shipped = 0 AND ISNULL(p.is_ms_shipped, 0) = 0)') -f
        (Get-TexteLot $l $M.schema_nom 'nvarchar(128)'), $n
    if ($M.genre -eq 'DDL') {
        $enPlace = $existe = 'IF NOT EXISTS (SELECT 1 FROM sys.triggers WHERE parent_class = 0 AND name = {0})' -f $n
    }
    $l.Corps.Add($existe)
    $l.Corps.Add('BEGIN')
    if (-not $M.ansi) { $l.Corps.Add('SET ANSI_NULLS OFF;') }
    if (-not $M.guillemets) { $l.Corps.Add('SET QUOTED_IDENTIFIER OFF;') }
    $l.Corps.Add(('EXEC sys.sp_executesql {0};' -f (Get-VariableTexte $l $definition)))
    if (-not $M.ansi) { $l.Corps.Add('SET ANSI_NULLS ON;') }
    if (-not $M.guillemets) { $l.Corps.Add('SET QUOTED_IDENTIFIER ON;') }
    $l.Corps.Add($enPlace)
    $l.Corps.Add(
        '    THROW 50007, N''Cet objet ne naîtrait pas sous son nom, dans son schéma, ou irait sur une table de Microsoft : annulé.'', 1;'
    )
    if ($M.coupe -or $M.genre -eq 'DDL') {
        $sur = $(
            if ($M.genre -eq 'DDL') { 'N'' ON DATABASE;''' }
            else {
                'N'' ON '' + QUOTENAME({0}) + N''.'' + QUOTENAME({1}) + N'';''' -f
                    (Get-TexteLot $l $M.schema_nom 'nvarchar(128)'), (Get-TexteLot $l $M.parent 'nvarchar(128)')
            }
        )
        $l.Corps.Add((
            ('DECLARE @coupe nvarchar(max) = CAST(N''DISABLE TRIGGER '' AS nvarchar(max)) + {0}QUOTENAME({1}) + ' +
                '{2};') -f
                $(
                    if ($M.genre -eq 'DDL') { '' }
                    else { 'QUOTENAME({0}) + N''.'' + ' -f (Get-TexteLot $l $M.schema_nom 'nvarchar(128)') }
                ),
                $n,
                $sur
        ))
        $l.Corps.Add('EXEC sys.sp_executesql @coupe;')
        $pr['état'] = 'désactivé'
    }
    $l.Corps.Add('END;')
    if ($M.parent_systeme) {
        Add-Element $type $nom $pr '99-annexe-non-rejoue' $l @() 'manuel'
        Add-Point 2 $type $nom (
            'Déclencheur posé sur la table de Microsoft {0} : jamais recréé par ce script.' -f $M.parent
        ) ('Son texte est dans 99-annexe-non-rejoue.sql. Le remplacer par un audit SQL Server ; il s''exécute ' +
            'avec les droits de tout ce qui écrit dans cette table.')
        return
    }
    # Un déclencheur DDL est noté dans l'état où il naît ici. Celui de l'ancien serveur est gardé à part : Show-DeclencheursCoupes et
    # Show-EtatsDeclencheurs le disent.
    $origine = $(if ($M.genre -eq 'DDL') { @{ 'ddl_actif' = [int](-not $M.coupe) } } else { @{} })
    Add-Element $type $nom $pr $Famille $l @() 'objets' -Origine $origine -Cles @([string]$M.schema_nom, $M.nom)
    if ([int]$M.sous -eq -2 -and $M.genre -ne 'DDL') {
        Add-Point 2 $type $nom ('Il s''exécute avec les droits du propriétaire de son schéma (EXECUTE AS OWNER) : dans dbo, ceux de sa. ' +
            'Qui l''appelle en profite.') 'Lire son texte dans 90-objets-ajoutes.sql avant de donner -AvecObjetsAjoutes.'
    }
    Add-PointAncienServeur $type $nom $definition 'Son texte'
    if ($definition -cne [string]$M.definition) {
        Add-Point 2 $type $nom (
            'Un mot de passe est écrit en clair dans son texte : il est remplacé par {0}.' -f $script:Marque
        ) 'Relire aussi le reste : la fin d''un mot de passe pourrait y être. Le remettre à la main, puis le changer.'
    }
}

function Read-ServiceBrokerAjoute {
    <#
       Files, services, contrats, liaisons, priorités et notifications d'événement ajoutés : cités, pas repris.
       Lit      : sys.service_queues, sys.services, sys.service_message_types, sys.service_contracts,
                  sys.remote_service_bindings, sys.conversation_priorities, sys.event_notifications.
       Pourquoi : ceux que l'Agent crée lui-même pour les alertes WMI sont écartés, ils ne viennent pas de vos
                  équipes.
    #>
    param([Parameter(Mandatory = $true)]$Connexion)
    foreach ($b in @(
            Invoke-Requete $Connexion '
                SELECT N''file Service Broker'' COLLATE DATABASE_DEFAULT AS genre,
                    (SCHEMA_NAME(q.schema_id) + N''.'' + q.name) COLLATE DATABASE_DEFAULT AS nom
                FROM sys.service_queues AS q
                WHERE q.is_ms_shipped = 0 AND q.name NOT LIKE N''WMIEventProvider%''
                UNION ALL SELECT N''service Broker'', s.name COLLATE DATABASE_DEFAULT
                FROM sys.services AS s
                JOIN sys.service_queues AS q ON q.object_id = s.service_queue_id
                WHERE q.is_ms_shipped = 0 AND q.name NOT LIKE N''WMIEventProvider%''
                UNION ALL SELECT N''type de message'', t.name COLLATE DATABASE_DEFAULT
                FROM sys.service_message_types AS t
                WHERE t.message_type_id > 65535 AND t.name NOT LIKE N''{//www.microsoft.com%''
                    AND t.name NOT LIKE N''//www.microsoft.com%''
                UNION ALL SELECT N''contrat'', c.name COLLATE DATABASE_DEFAULT
                FROM sys.service_contracts AS c
                WHERE c.service_contract_id > 65535 AND c.name NOT LIKE N''//www.microsoft.com%''
                UNION ALL SELECT N''liaison de service distant'', b.name COLLATE DATABASE_DEFAULT
                FROM sys.remote_service_bindings AS b
                UNION ALL SELECT N''priorité de conversation'', p.name COLLATE DATABASE_DEFAULT
                FROM sys.conversation_priorities AS p;'
        )) {
        Add-ObjetRefuse $b.genre $b.nom (
            'Objet Service Broker ajouté dans msdb : non repris.'
        ) 'Le recréer depuis son script d''origine, de préférence dans une base d''administration.'
    }
    foreach ($e in @(
            Invoke-Requete $Connexion '
                SELECT e.name COLLATE DATABASE_DEFAULT AS nom, e.service_name COLLATE DATABASE_DEFAULT AS service
                FROM sys.server_event_notifications AS e
                WHERE e.name NOT LIKE N''SQLWEP[_]%''
                UNION ALL SELECT e.name COLLATE DATABASE_DEFAULT, e.service_name COLLATE DATABASE_DEFAULT
                FROM sys.event_notifications AS e
                WHERE e.name NOT LIKE N''SQLWEP[_]%'';'
        )) {
        Add-ObjetRefuse 'notification d''événement' $e.nom (
            'Envoie des événements au service {0} : non reprise.' -f $e.service
        ) 'CREATE EVENT NOTIFICATION, une fois son service recréé.'
    }
}

function Read-ReperesPlan {
    <#
       Repères de plan ajoutés dans msdb (sp_create_plan_guide) : cités, pas repris.
       Lit      : sys.plan_guides.
    #>
    param([Parameter(Mandatory = $true)]$Connexion)
    foreach ($g in @(
            Invoke-Requete $Connexion '
                SELECT g.name AS nom, g.is_disabled AS coupe
                FROM sys.plan_guides AS g
                ORDER BY g.name;'
        )) {
        Add-ObjetRefuse 'repère de plan' $g.nom (
            'Impose le plan d''une requête de msdb{0} : non repris.' -f $(if ($g.coupe) { ', mais il est désactivé' } else { '' })
        ) 'sp_create_plan_guide sur le nouveau serveur, si cette requête y est encore lente.'
    }
}

function Read-CertificatsAssemblies {
    <#
       Certificats et code .NET ajoutés : cités, pas repris. Une clé privée ne sort pas par ce script.
       Lit      : sys.certificates, sys.assemblies.
    #>
    param([Parameter(Mandatory = $true)]$Connexion)
    foreach ($c in @(
            Invoke-Requete $Connexion '
                SELECT c.name AS nom, c.subject AS sujet, c.expiry_date AS fin
                FROM sys.certificates AS c
                WHERE c.name NOT LIKE N''##%'';'
        )) {
        Add-ObjetRefuse 'certificat' $c.nom (
            'Certificat ajouté dans msdb (sujet : {0}). Sa clé privée ne sort pas par ce script.' -f $c.sujet
        ) ('BACKUP CERTIFICATE ... WITH PRIVATE KEY sur l''ancien serveur, ' +
            'puis CREATE CERTIFICATE sur le nouveau.')
    }
    foreach ($a in @(
            Invoke-Requete $Connexion '
                SELECT a.name AS nom, a.permission_set_desc AS droits
                FROM sys.assemblies AS a
                WHERE a.is_user_defined = 1 AND a.name NOT LIKE N''Microsoft.%'';'
        )) { Add-ObjetRefuse 'assembly .NET' $a.nom ('Code .NET ajouté dans msdb ({0}) : non repris.' -f $a.droits) }
}

function Read-ProprietesEtendues {
    <#
       Notes posées sur msdb ou sur un objet ajouté (propriétés étendues).
       Lit      : sys.extended_properties.
       Écrit    : 90-objets-ajoutes.sql pour celles de la base ; les autres sont citées. Une note dont le nom annonce un mot de
                  passe n'est écrite nulle part : sa valeur seule ne dirait rien.
    #>
    param([Parameter(Mandatory = $true)]$Connexion)
    $f = '90-objets-ajoutes'
    foreach ($p in @(
            Invoke-Requete $Connexion '
                SELECT p.class_desc AS classe, p.name AS nom, CONVERT(nvarchar(4000), p.value) AS valeur, CASE
                    WHEN p.class = 1 THEN OBJECT_SCHEMA_NAME(p.major_id) + N''.'' + OBJECT_NAME(p.major_id) +
                    ISNULL(N''.'' + COL_NAME(p.major_id, NULLIF(p.minor_id, 0)), N'''') ELSE N''msdb'' END AS sur,
                    p.class
                FROM sys.extended_properties AS p
                WHERE p.class IN (0, 1) AND p.name NOT LIKE N''microsoft[_]%''
                    AND ISNULL(OBJECTPROPERTY(CASE WHEN p.class = 1 THEN p.major_id END, ''IsMSShipped''), 0) = 0
                ORDER BY p.class, p.name;'
        )) {
        $nom = '{0} / {1}' -f $p.sur, $p.nom
        if ($script:NomSecret.IsMatch([string]$p.nom) -and (Test-ValeurClaire ([string]$p.valeur))) {
            Add-Element 'propriété étendue' $nom ([ordered]@{}) '' $null @() 'manuel'
            Add-Point 2 'propriété étendue' $nom (
                'Son nom annonce un mot de passe, et sa valeur est en clair : elle n''est pas écrite dans l''export.'
            ) 'Changer ce mot de passe, puis le garder ailleurs que dans une note lisible par tous.'
            continue
        }
        $pr = [ordered]@{ 'valeur' = (Get-ResumeTexte $p.valeur) }
        if ([int]$p.class -eq 0) {
            $l = New-Lot
            $n = Get-TexteLot $l $p.nom 'nvarchar(128)'
            $l.Corps.Add(('IF NOT EXISTS (SELECT 1 FROM sys.extended_properties WHERE class = 0 AND name = {0})' -f $n))
            $l.Corps.Add((
                '    EXEC sys.sp_addextendedproperty @name = {0}, @value = {1};' -f
                    $n, (Get-TexteLot $l (Hide-Secret ([string]$p.valeur)) 'nvarchar(3750)')
            ))
            Add-Element 'propriété étendue' $nom $pr $f $l @() 'objets' -Cles @($p.nom)
        }
        else {
            Add-Element 'propriété étendue' $nom $pr '' $null @() 'manuel'
            Add-Point 3 'propriété étendue' $nom (
                'Note posée sur un objet ajouté : non reprise.'
            ) 'sys.sp_addextendedproperty, une fois l''objet recréé.'
        }
    }
}
#endregion 22-Famille-Objets

#region 23-Famille-Tables
<#
    23-Famille-Tables.ps1 : Tables ajoutées dans msdb par vos équipes, avec leurs lignes.

    Structure, contraintes, index et données. Une table qui semble garder des mots de passe, trop grande, ou d'un
    genre qu'on ne sait pas écrire fidèlement est recréée vide, et citée.

    Chargé par 00-Charger.ps1. Ce fichier ne fait rien seul.
#>

# Objets ajoutés dans msdb par les équipes
$script:LignesMax = 10000

function Get-LitteralDonnee {
    <#
       Rend la valeur d'une cellule en T-SQL, ou $null pour un genre que ce script ne sait pas écrire fidèlement.
       Pourquoi : toujours dans la forme invariante. Une virgule décimale ou une date à la française changerait la
                  valeur.
    #>
    param([AllowNull()]$V)
    $c = [System.Globalization.CultureInfo]::InvariantCulture
    if ($null -eq $V) { return 'NULL' }
    if ($V -is [byte[]]) { return ('0x' + [BitConverter]::ToString($V).Replace('-', '')) }
    if ($V -is [bool]) { return [string][int]$V }
    if ($V -is [datetime]) {
        return (
            "'" +
            $V.ToString('yyyy-MM-ddTHH:mm:ss.fffffff', $c).Substring(0, $(if ($V.Ticks % 10000) { 27 } else { 23 })) +
            "'"
        )
    }
    if ($V -is [System.DateTimeOffset]) { return ("'" + $V.ToString('yyyy-MM-ddTHH:mm:ss.fffffffzzz', $c) + "'") }
    if ($V -is [timespan]) { return ("'" + $V.ToString('hh\:mm\:ss\.fffffff', $c) + "'") }
    if ($V -is [guid]) { return ("'" + $V.ToString() + "'") }
    if ($V -is [double]) { return $V.ToString('E16', $c) }
    if ($V -is [single]) { return $V.ToString('E8', $c) }
    if ($V -is [decimal] -or $V -is [int] -or $V -is [long] -or $V -is [int16] -or $V -is [byte]) {
        return $V.ToString($c)
    }
    if ($V -is [string]) {
        $p = @(Get-Morceaux $V)
        if ($V.Length -eq 0) { return "N''" }
        if ($p.Count -eq 1) { return $p[0] }
        return ('CAST(N'''' AS nvarchar(max)) + ' + ($p -join ' + '))
    }
    return $null
}

function Read-TablesAjoutees {
    <#
       Tables ajoutées dans msdb, avec leurs contraintes, leurs index et leurs lignes.
       Lit      : sys.tables, sys.columns, sys.check_constraints, sys.indexes ; puis les tables elles-mêmes, sauf celles que
                  Get-RefusDonnees écarte.
       Écrit    : 90-objets-ajoutes.sql, joué seulement avec -AvecObjetsAjoutes.
       Cité     : les lignes qui ne sont pas exportées, et pourquoi.
    #>
    param([Parameter(Mandatory = $true)]$Connexion)
    $x = Get-CatalogueTables $Connexion
    foreach ($t in @(
            Invoke-Requete $Connexion '
                SELECT t.object_id AS id, SCHEMA_NAME(t.schema_id) AS schema_nom, t.name AS nom,
                    (SELECT q.name FROM sys.database_principals AS q WHERE q.principal_id = ISNULL(t.principal_id,
                    (SELECT h.principal_id FROM sys.schemas AS h WHERE h.schema_id = t.schema_id))) AS proprietaire,
                    (SELECT RTRIM(q.type) FROM sys.database_principals AS q WHERE q.principal_id = ISNULL(t.principal_id,
                    (SELECT h.principal_id FROM sys.schemas AS h WHERE h.schema_id = t.schema_id))) AS proprietaire_genre,
                    (SELECT SUM(p.rows) FROM sys.partitions AS p WHERE p.object_id = t.object_id
                    AND p.index_id IN (0, 1)) AS lignes
                FROM sys.tables AS t
                WHERE t.is_ms_shipped = 0
                ORDER BY t.object_id;'
        )) { Read-TableAjoutee $Connexion $t $x }
}

function Get-CatalogueTables {
    <#
       Rend ce que le catalogue dit des tables ajoutées, lu une seule fois pour toutes :
         Colonnes, Verifs, Index   lignes de toutes les tables, à trier par « id »
         Filtrees                  tables couvertes par un filtre de sécurité
         Classement                classement par défaut de msdb
    #>
    param($Connexion)
    $filtrees = @{}
    if ([int](Get-Scalaire $Connexion $script:CompterFiltres) -gt 0) {
        foreach ($f in @(Invoke-Requete $Connexion 'SELECT DISTINCT target_object_id AS id FROM sys.security_predicates;')) {
            $filtrees[[int]$f.id] = $true
        }
    }
    return [pscustomobject]@{
        Filtrees = $filtrees
        Classement = [string](
            Get-Scalaire $Connexion 'SELECT CONVERT(nvarchar(128), DATABASEPROPERTYEX(DB_NAME(), ''Collation''));'
        )
        Colonnes = @(
            Invoke-Requete $Connexion '
                SELECT c.object_id AS id, c.column_id AS rang, c.name AS nom, TYPE_NAME(c.user_type_id) AS type_nom,
                    SCHEMA_NAME(t.schema_id) AS type_schema, t.is_user_defined AS type_utilisateur,
                    t.is_assembly_type AS clr, c.max_length AS taille, c.precision AS chiffres,
                    c.scale AS decimales, c.is_nullable AS nul, c.is_identity AS identite,
                    CONVERT(nvarchar(40), i.seed_value) AS depart, CONVERT(nvarchar(40), i.increment_value) AS pas,
                    c.is_computed AS calculee, k.definition AS calcul, k.is_persisted AS gardee,
                    d.name AS defaut_nom, d.definition AS defaut, c.collation_name AS classement
                FROM sys.columns AS c
                JOIN sys.tables AS b ON b.object_id = c.object_id
                JOIN sys.types AS t ON t.user_type_id = c.user_type_id
                LEFT JOIN sys.identity_columns AS i ON i.object_id = c.object_id AND i.column_id = c.column_id
                LEFT JOIN sys.computed_columns AS k ON k.object_id = c.object_id AND k.column_id = c.column_id
                LEFT JOIN sys.default_constraints AS d ON d.object_id = c.default_object_id
                WHERE b.is_ms_shipped = 0
                ORDER BY c.object_id, c.column_id;'
        )
        Verifs = @(
            Invoke-Requete $Connexion '
                SELECT k.parent_object_id AS id, k.name AS nom, k.definition, k.is_disabled AS coupee
                FROM sys.check_constraints AS k
                WHERE k.is_ms_shipped = 0
                ORDER BY k.name;'
        )
        Index = @(
            Invoke-Requete $Connexion '
                SELECT i.object_id AS id, i.index_id AS rang, i.name AS nom, i.type AS genre,
                    i.is_unique AS unique_, i.is_primary_key AS cle, i.is_unique_constraint AS contrainte,
                    i.has_filter, i.filter_definition AS filtre, o.is_ms_shipped AS systeme,
                    OBJECT_SCHEMA_NAME(i.object_id) AS schema_nom, OBJECT_NAME(i.object_id) AS table_nom,
                    STUFF((SELECT N'', '' + QUOTENAME(COL_NAME(c.object_id, c.column_id))
                            + CASE WHEN c.is_descending_key = 1 THEN N'' DESC'' ELSE N'''' END
                        FROM sys.index_columns AS c
                        WHERE c.object_id = i.object_id AND c.index_id = i.index_id AND c.is_included_column = 0
                        ORDER BY c.key_ordinal
                        FOR XML PATH(N''''), TYPE).value(N''.'', N''nvarchar(max)''), 1, 2, N'''') AS cles,
                    STUFF((SELECT N'', '' + QUOTENAME(COL_NAME(c.object_id, c.column_id))
                        FROM sys.index_columns AS c
                        WHERE c.object_id = i.object_id AND c.index_id = i.index_id AND c.is_included_column = 1
                        ORDER BY c.index_column_id
                        FOR XML PATH(N''''), TYPE).value(N''.'', N''nvarchar(max)''), 1, 2, N'''') AS incluses
                FROM sys.indexes AS i
                JOIN sys.objects AS o ON o.object_id = i.object_id
                WHERE o.type = ''U'' AND i.index_id > 0 AND i.is_hypothetical = 0 AND o.is_ms_shipped = 0
                ORDER BY i.object_id, i.index_id;'
        )
    }
}

# Colonnes qui gardent sans doute un mot de passe, en plus de ce que $script:NomSecret reconnaît.
$script:ColonneSecrete = New-Object System.Text.RegularExpressions.Regex (
    '(?i)passw|(?<![a-z])passe(?![a-z])|token|jeton|credential|priv(?:ate|[ée]e?)[ _]?(?:key|cl[ée])|cl[ée]s?[ _]?(?:d.?)?(?:acc[eè]s|priv[ée]e?|secr[eè]te?)'
)

function Get-RefusStructure {
    <#
       Rend pourquoi une table ajoutée ne sera ni écrite ni rejouée, ou ''.
       Pourquoi : un mot de passe peut être écrit dans la définition même (DEFAULT 'x', calcul, contrainte). Et une contrainte ou un
                  calcul qui appelle une fonction l'exécuterait avec vos droits, dès la première ligne insérée par l'import (audit de
                  sécurité 1.2, S3). SQL Server écrit cet appel [schéma].[fonction](...).
    #>
    param([object[]]$Colonnes, [object[]]$Verifs)
    if (@($Colonnes | Where-Object {
                ($script:NomSecret.IsMatch([string]$_.nom) -or $script:ColonneSecrete.IsMatch([string]$_.nom)) -and
                [string]$_.defaut -match "'[^']"
            }).Count) {
        return 'Une de ses colonnes a pour valeur par défaut ce qui semble être un mot de passe : la table n''est ni écrite, ni rejouée.'
    }
    $textes = @($Colonnes | ForEach-Object { [string]$_.defaut, [string]$_.calcul }) + @($Verifs | ForEach-Object { [string]$_.definition })
    foreach ($t in @($textes | Where-Object { $_ })) {
        if ((Hide-Commande $t 'TSQL') -cne $t -or [regex]::IsMatch($t, $script:MotifRessembleSecret['Citee'])) {
            return 'Un mot de passe semble écrit dans sa définition : la table n''est ni écrite, ni rejouée.'
        }
    }
    $actifs = @($Colonnes | ForEach-Object { [string]$_.calcul }) + @($Verifs | ForEach-Object { [string]$_.definition })
    if (@($actifs | Where-Object { $_ -match '\]\s*\.\s*\[(?:[^\]]|\]\])+\]\s*\(' }).Count) {
        return 'Une contrainte ou une colonne calculée y appelle une fonction : l''import l''exécuterait avec vos droits.'
    }
    return ''
}

function Read-TableAjoutee {
    <#
       Prépare la reprise d'une table ajoutée : le lot la crée avec ses contraintes et ses index, y met ses lignes, puis coupe
       les contraintes qui étaient coupées.
       $m porte ce qu'on assemble : Lot, Nom (la table en T-SQL), Structure (résumé comparé), Suite (index à créer après).
    #>
    param($Connexion, $T, $X)
    $nom = '{0}.{1}' -f $T.schema_nom, $T.nom
    $colonnes = @($X.Colonnes | Where-Object { $_.id -eq $T.id })
    $verifs = @($X.Verifs | Where-Object { $_.id -eq $T.id })
    $index = @($X.Index | Where-Object { $_.id -eq $T.id })
    $refus = Get-RefusStructure $colonnes $verifs
    if ($refus) {
        Add-ObjetRefuse 'table ajoutée' $nom $refus
        return
    }
    $l = New-Lot
    $s = Get-TexteLot $l $T.schema_nom 'nvarchar(128)'
    $n = Get-TexteLot $l $T.nom 'nvarchar(128)'
    $m = [pscustomobject]@{
        Lot = $l
        Nom = ('QUOTENAME({0}) + N''.'' + QUOTENAME({1})' -f $s, $n)
        Structure = (New-Object System.Collections.Generic.List[string])
        Suite = (New-Object System.Collections.Generic.List[string])
    }
    $l.Corps.Add(('IF NOT EXISTS (SELECT 1 FROM sys.tables WHERE schema_id = SCHEMA_ID({0}) AND name = {1})' -f $s, $n))
    $l.Corps.Add('BEGIN')
    $l.Corps.Add(('DECLARE @sql nvarchar(max) = CAST(N''CREATE TABLE '' AS nvarchar(max)) + {0} + N'' ('';' -f $m.Nom))
    Add-ColonnesTable $m $colonnes $X.Classement
    Add-VerifsTable $m $verifs
    Add-IndexTable $m $index $nom
    $l.Corps.Add('SET @sql = @sql + N'');'';')
    $l.Corps.Add('EXEC sys.sp_executesql @sql;')
    $l.Corps.AddRange($m.Suite)

    $d = Add-LignesTable $Connexion $m $T $colonnes $X.Filtrees
    foreach ($k in @($verifs | Where-Object { $_.coupee })) {
        $l.Corps.Add((
                ('SET @sql = CAST(N''ALTER TABLE '' AS nvarchar(max)) + {0} + N'' NOCHECK CONSTRAINT '' + ' +
                    'QUOTENAME({1}) + N'';'';') -f $m.Nom, (Get-TexteLot $l $k.nom 'nvarchar(128)')
            ))
        $l.Corps.Add('EXEC sys.sp_executesql @sql;')
    }
    $l.Corps.Add('END;')

    # Contraintes et index n'ont pas de ligne à eux dans le rapport : ils sont nommés avec leur table.
    $avec = @(
        @($colonnes | Where-Object { $_.defaut_nom } | ForEach-Object { [string]$_.defaut_nom }) +
        @($verifs | ForEach-Object { [string]$_.nom }) +
        @($index | ForEach-Object { [string]$_.nom })
    )
    Add-Element 'table ajoutée' $nom ([ordered]@{
            'structure' = (Get-ResumeTexte ($m.Structure -join "`n"))
            'données' = $d.Resume
        }) '90-objets-ajoutes' $l @() 'objets' '' @{ avec = $avec } -Cles @($T.schema_nom, $T.nom)
    if ($d.Refus) {
        Add-Point 2 'table ajoutée' $nom (
            'Ses {0} ligne(s) ne sont pas exportées : {1}.' -f $T.lignes, $d.Refus
        ) 'Les copier à part (bcp, ou l''assistant de SSMS).'
    }
    elseif ([long]$T.lignes -gt 0) {
        # Aucune liste de noms n'est complète : chaque table dont les données sortent est montrée à quelqu'un.
        Add-Point 3 'table ajoutée' $nom (
            'Ses {0} ligne(s) sont écrites en clair dans 90-objets-ajoutes.sql.' -f $T.lignes
        ) 'Y chercher un mot de passe ou une donnée personnelle ; s''il y en a, protéger l''export en conséquence.'
    }
}

function Add-ColonnesTable {
    <#
       Ajoute les colonnes à l'instruction CREATE TABLE.
       Pourquoi : un classement propre à une colonne est repris (relecture, D23). Sans lui, tris et comparaisons changeraient.
    #>
    param($M, [object[]]$Colonnes, [string]$Classement)
    $l = $M.Lot
    $virgule = ''
    foreach ($c in $Colonnes) {
        $x = "N'{0}' + QUOTENAME({1})" -f $virgule, (Get-TexteLot $l $c.nom 'nvarchar(128)')
        $virgule = ', '
        $propre = $c.classement -and [string]$c.classement -ne $Classement
        if ($c.calculee) {
            $x += ' + N'' AS '' + ' + (Get-TexteLot $l $c.calcul)
            if ($c.gardee) { $x += ' + N'' PERSISTED''' }
        }
        else {
            $x += ' + N'' '' + ' + (Get-TypeColonne $c)
            if ($propre -and [string]$c.classement -match '^\w+$') { $x += (' + N'' COLLATE {0}''' -f $c.classement) }
            if ($c.identite) { $x += (' + N'' IDENTITY({0},{1})''' -f $c.depart, $c.pas) }
            $x += $(if ($c.nul) { ' + N'' NULL''' } else { ' + N'' NOT NULL''' })
            if ($c.defaut) {
                $x += (
                    ' + N'' CONSTRAINT '' + QUOTENAME({0}) + N'' DEFAULT '' + {1}' -f
                        (Get-TexteLot $l $c.defaut_nom 'nvarchar(128)'), (Get-TexteLot $l $c.defaut)
                )
            }
        }
        $l.Corps.Add(('SET @sql = @sql + {0};' -f $x))
        $resume = '{0} {1} {2} {3} {4} {5} {6}' -f
            $c.nom, (Get-TypeColonne $c), $c.nul, $c.identite, $c.calcul, $c.gardee, $c.defaut
        if ($propre) { $resume += ' ' + $c.classement }
        $M.Structure.Add($resume)
    }
}

function Add-VerifsTable {
    <# Ajoute les contraintes CHECK à l'instruction CREATE TABLE. #>
    param($M, [object[]]$Verifs)
    foreach ($k in $Verifs) {
        $M.Lot.Corps.Add((
                'SET @sql = @sql + N'', CONSTRAINT '' + QUOTENAME({0}) + N'' CHECK '' + {1};' -f
                    (Get-TexteLot $M.Lot $k.nom 'nvarchar(128)'), (Get-TexteLot $M.Lot $k.definition)
            ))
        $M.Structure.Add(('vérif {0} {1}{2}' -f $k.nom, $k.definition, $(if ($k.coupee) { ' coupée' })))
    }
}

function Add-IndexTable {
    <#
       Ajoute clé primaire et contraintes d'unicité à CREATE TABLE, et prépare les autres index dans $M.Suite.
       Pas repris, mais cités : index XML, spatiaux et en colonnes.
    #>
    param($M, [object[]]$Index, [string]$NomTable)
    $l = $M.Lot
    foreach ($i in $Index) {
        $M.Structure.Add((
                'index {0} {1} {2} {3} {4} {5} {6}' -f
                    $i.nom, $i.genre, $i.unique_, $i.cle, $i.cles, $i.incluses, $i.filtre
            ))
        $nom = Get-TexteLot $l $i.nom 'nvarchar(128)'
        $grappe = $(if ([int]$i.genre -eq 1) { 'CLUSTERED' } else { 'NONCLUSTERED' })
        if ([int]$i.genre -gt 2) {
            Add-Point 2 'index ajouté' ('{0}.{1}' -f $NomTable, $i.nom) 'Index XML, spatial ou en colonnes : non repris.'
            continue
        }
        if ($i.cle -or $i.contrainte) {
            $l.Corps.Add((
                    'SET @sql = @sql + N'', CONSTRAINT '' + QUOTENAME({0}) + N'' {1} {2} ('' + {3} + N'')'';' -f
                        $nom, $(if ($i.cle) { 'PRIMARY KEY' } else { 'UNIQUE' }), $grappe, (Get-TexteLot $l $i.cles)
                ))
            continue
        }
        $x = ('CAST(N''CREATE {0}{1} INDEX '' AS nvarchar(max)) + QUOTENAME({2}) + N'' ON '' + {3} + N'' ('' + {4} + ' +
            'N'')''') -f $(if ($i.unique_) { 'UNIQUE ' } else { '' }), $grappe, $nom, $M.Nom, (Get-TexteLot $l $i.cles)
        if ($i.incluses) { $x += ' + N'' INCLUDE ('' + {0} + N'')''' -f (Get-TexteLot $l $i.incluses) }
        if ($i.filtre) { $x += ' + N'' WHERE '' + {0}' -f (Get-TexteLot $l $i.filtre) }
        $M.Suite.Add(('SET @sql = {0};' -f $x))
        $M.Suite.Add('EXEC sys.sp_executesql @sql;')
    }
}

function Get-RefusDonnees {
    <#
       Rend pourquoi les lignes d'une table ne seront pas exportées, ou '' si elles peuvent l'être.
       Pourquoi : lire une table couverte par un filtre de sécurité exécuterait le code d'un autre. Et une table qui garde des
                  mots de passe n'a pas à les écrire dans un fichier.
    #>
    param($T, [object[]]$Reelles, [hashtable]$Filtrees)
    if ($Filtrees.ContainsKey([int]$T.id)) { return 'la table porte un filtre de sécurité' }
    if (@($Reelles | Where-Object { $_.clr -or 'sql_variant', 'image', 'text', 'ntext' -contains $_.type_nom }).Count) {
        return 'une colonne est d''un genre que ce script ne sait pas écrire'
    }
    if (@($Reelles | Where-Object {
                $script:NomSecret.IsMatch([string]$_.nom) -or $script:ColonneSecrete.IsMatch([string]$_.nom)
            }).Count) {
        return 'une colonne semble garder des mots de passe'
    }
    if ([long]$T.lignes -gt $script:LignesMax) { return ('plus de {0} lignes' -f $script:LignesMax) }
    if ($T.proprietaire -and [string]$T.proprietaire -ne 'dbo' -and 'S', 'U' -notcontains [string]$T.proprietaire_genre) {
        return (
            ('elle appartient à « {0} », un rôle ou un groupe : on ne peut pas la lire avec ses seuls droits, et la lire avec les ' +
                'vôtres pourrait exécuter le code d''un autre') -f (ConvertTo-NomCite $T.proprietaire)
        )
    }
    return ''
}

function Read-LignesTable {
    <#
       Lit les lignes d'une table et rend chacune écrite en T-SQL (Lignes), ou la raison de ne pas le faire (Refus).
       Pourquoi : seules les colonnes réelles sont nommées. Une colonne calculée n'est donc jamais évaluée : ce serait exécuter le
                  code d'un autre. Une table illisible ne fait pas perdre les autres objets. Et une table de réglages, telle
                  [SSIS Configurations], écrit « ...Properties[Password] » dans une colonne et le mot de passe dans une autre :
                  un nom de secret dans une ligne suffit donc à ne rien écrire.
       Et         : la table d'un utilisateur est lue sous son identité, jamais avec vos droits. Il peut la remplacer à tout
                  instant par une vue qui lance son code (audit de sécurité, AUD-13).
    #>
    param($Connexion, $T, [object[]]$Reelles)
    $r = [pscustomobject]@{ Lignes = (New-Object System.Collections.Generic.List[string]); Refus = '' }
    $crochets = { param($Nom) '[' + ([string]$Nom).Replace(']', ']]') + ']' }
    $select = 'SELECT {0} FROM {1}.{2};' -f
        (@($Reelles | ForEach-Object { & $crochets $_.nom }) -join ', '), (& $crochets $T.schema_nom), (& $crochets $T.nom)
    if ($T.proprietaire -and [string]$T.proprietaire -ne 'dbo') {
        $select = 'EXEC (N''{0}'') AS USER = N''{1}'';' -f $select.Replace("'", "''"), ([string]$T.proprietaire).Replace("'", "''")
    }
    try {
        # Encore une table, juste avant de la lire ? OBJECT_ID ne rend rien si c'est devenu une vue ou un synonyme.
        $nomEntier = '{0}.{1}' -f (& $crochets $T.schema_nom), (& $crochets $T.nom)
        if ($null -eq (Get-Scalaire $Connexion 'SELECT OBJECT_ID(@t, N''U'');' @{ t = $nomEntier })) {
            $r.Refus = 'ce n''est plus une table : elle a été remplacée pendant l''export'
            return $r
        }
        $lues = @(Invoke-Requete $Connexion $select)
    }
    catch {
        if (-not (Test-ConnexionVive $Connexion)) { throw }
        $r.Refus = 'lecture impossible, ' + (Get-MessageErreur $_)
        return $r
    }
    foreach ($x in $lues) {
        $valeurs = @($x.PSObject.Properties | ForEach-Object { Get-LitteralDonnee $_.Value })
        if (@($valeurs | Where-Object { $null -eq $_ }).Count) {
            $r.Refus = 'une valeur est d''un genre que ce script ne sait pas écrire'
            return $r
        }
        $ligne = $valeurs -join ', '
        $noms = @(
            $x.PSObject.Properties | Where-Object {
                $_.Value -is [string] -and $_.Value.Length -le 1000 -and $script:NomSecret.IsMatch($_.Value)
            }
        )
        if ($noms.Count -or (Test-Secret $ligne)) {
            $r.Refus = 'une ligne semble contenir un mot de passe'
            return $r
        }
        $r.Lignes.Add($ligne)
    }
    return $r
}

function Add-LignesTable {
    <#
       Ajoute au lot les INSERT des lignes de la table.
       Rend     : Resume, « nombre de lignes, empreinte », que la comparaison emploie ; et Refus, si elles ne sont pas
                  exportées.
       Pourquoi : l'empreinte ne dépend pas de l'ordre des lignes. Une ligne est elle-même écrite comme un texte, puis exécutée
                  par sp_executesql : aucune donnée ne peut devenir du code.
    #>
    param($Connexion, $M, $T, [object[]]$Colonnes, [hashtable]$Filtrees)
    $r = [pscustomobject]@{ Resume = ('{0} ligne(s), non lues' -f $T.lignes); Refus = '' }
    $reelles = @($Colonnes | Where-Object { -not $_.calculee -and 'timestamp', 'rowversion' -notcontains $_.type_nom })
    $r.Refus = Get-RefusDonnees $T $reelles $Filtrees
    if ($r.Refus -or -not $reelles.Count) { return $r }
    $l = $M.Lot
    $noms = @($reelles | ForEach-Object { 'QUOTENAME({0})' -f (Get-TexteLot $l $_.nom 'nvarchar(128)') }) -join ' + N'', '' + '
    $lu = Read-LignesTable $Connexion $T $reelles
    $r.Refus = $lu.Refus
    if ($r.Refus) { return $r }

    $empreintes = @($lu.Lignes | ForEach-Object { Get-EmpreinteTexte $_ })
    [array]::Sort($empreintes, [System.StringComparer]::Ordinal)
    $r.Resume = '{0} ligne(s), {1}' -f $empreintes.Count, (Get-EmpreinteTexte ($empreintes -join ';')).Substring(0, 32)
    if (-not $lu.Lignes.Count) { return $r }
    $cite = @($lu.Lignes | Where-Object { Get-AncienNomCite $_ } | Select-Object -First 1)
    if ($cite.Count) { Add-PointAncienServeur 'table ajoutée' ('{0}.{1}' -f $T.schema_nom, $T.nom) $cite[0] 'Une de ses lignes' }
    $avant = ''
    $identite = [bool]@($reelles | Where-Object { $_.identite }).Count
    if ($identite) { $avant = 'SET IDENTITY_INSERT '' + ' + $M.Nom + ' + N'' ON; ' }
    foreach ($x in $lu.Lignes) {
        $l.Corps.Add((
                ('SET @sql = CAST(N''{0}INSERT INTO '' AS nvarchar(max)) + {1} + N'' ('' + {2} + N'') VALUES ('' + ' +
                    '{3} + N'');'';') -f $avant, $M.Nom, $noms, (Get-ExpressionTexte $x)
            ))
        $l.Corps.Add('EXEC sys.sp_executesql @sql;')
    }
    if ($identite) {
        $l.Corps.Add(('SET @sql = CAST(N''SET IDENTITY_INSERT '' AS nvarchar(max)) + {0} + N'' OFF;'';' -f $M.Nom))
        $l.Corps.Add('EXEC sys.sp_executesql @sql;')
    }
    return $r
}
#endregion 23-Famille-Tables

#region 24-Droits-Origine
<#
    24-Droits-Origine.ps1 : les droits que Microsoft donne lui-même aux rôles de msdb.

    335 droits de rôles, tous sur des objets de dbo. Relevés le 30/12/2026 sur une vraie SQL Server 2016 SP3 et une vraie 2025 neuve :
    rôle par rôle et droit par droit, les deux en ont le même nombre. Seule la 2025 a en plus trois DELETE
    ($script:DroitsOrigineRecents). Et 37 droits donnés à public, les mêmes sur de vraies 2016 SP3 et 2022, en même nombre sur une vraie
    2025 neuve ; la 2014 en a deux de moins, dont les objets n'existaient pas encore.

    À quoi ils servent :
      - un droit d'origine absent du nouveau serveur y a été retiré exprès : l'import ne le redonne pas ;
      - un DENY venu de l'ancien serveur peut remplacer un GRANT d'origine, mais jamais celui qu'un administrateur a posé ;
      - un droit d'origine retiré sur l'ancien serveur est cité, car le nouveau le redonne à neuf.

    Chargé par 00-Charger.ps1. Ce fichier ne fait rien seul.
#>

# Une ligne « @rôle droit », puis les objets concernés.
$script:TexteDroitsOrigine = @'
@##MS_PolicyEventProcessingLogin## GRANT EXECUTE
sp_syspolicy_events_reader
@DatabaseMailUserRole GRANT EXECUTE
sp_send_dbmail sysmail_delete_mailitems_sp sysmail_help_status_sp
@DatabaseMailUserRole GRANT SELECT
sysmail_allitems sysmail_event_log sysmail_faileditems sysmail_mailattachments sysmail_sentitems sysmail_unsentitems
@PolicyAdministratorRole GRANT EXECUTE
sp_syspolicy_add_condition sp_syspolicy_add_object_set sp_syspolicy_add_policy sp_syspolicy_add_policy_category
sp_syspolicy_add_policy_category_subscription sp_syspolicy_add_target_set sp_syspolicy_add_target_set_level
sp_syspolicy_configure sp_syspolicy_create_purge_job sp_syspolicy_delete_condition sp_syspolicy_delete_object_set
sp_syspolicy_delete_policy sp_syspolicy_delete_policy_category sp_syspolicy_delete_policy_category_subscription
sp_syspolicy_dispatch_event sp_syspolicy_log_policy_execution_detail sp_syspolicy_log_policy_execution_end
sp_syspolicy_log_policy_execution_start sp_syspolicy_purge_health_state sp_syspolicy_purge_history
sp_syspolicy_rename_condition sp_syspolicy_rename_policy sp_syspolicy_rename_policy_category
sp_syspolicy_repair_policy_automation sp_syspolicy_set_config_enabled sp_syspolicy_set_config_history_retention
sp_syspolicy_set_log_on_success sp_syspolicy_update_condition sp_syspolicy_update_policy
sp_syspolicy_update_policy_category sp_syspolicy_update_policy_category_subscription sp_syspolicy_update_target_set
sp_syspolicy_update_target_set_level sp_syspolicy_verify_object_set_identifiers
@PolicyAdministratorRole GRANT SELECT
syspolicy_conditions syspolicy_configuration syspolicy_object_sets syspolicy_policies syspolicy_policy_categories
syspolicy_policy_category_subscriptions syspolicy_policy_execution_history syspolicy_policy_execution_history_details
syspolicy_system_health_state syspolicy_target_set_levels syspolicy_target_sets
@SQLAgentOperatorRole GRANT EXECUTE
sp_enum_login_for_proxy sp_help_alert sp_help_notification sp_help_targetserver sp_purge_jobhistory
@SQLAgentOperatorRole GRANT SELECT
sysalerts sysalerts_performance_counters_view sysnotifications sysoperators
@SQLAgentUserRole GRANT EXECUTE
sp_add_job sp_add_jobschedule sp_add_jobserver sp_add_jobstep sp_add_schedule sp_addtask sp_agent_get_jobstep
sp_attach_schedule sp_check_for_owned_jobs sp_check_for_owned_jobsteps sp_delete_job sp_delete_jobschedule
sp_delete_jobserver sp_delete_jobstep sp_delete_jobsteplog sp_delete_schedule sp_detach_schedule sp_droptask
sp_enum_sqlagent_subsystems sp_get_job_alerts sp_get_jobstep_db_username sp_get_sqlagent_properties sp_help_category
sp_help_job sp_help_jobactivity sp_help_jobcount sp_help_jobhistory sp_help_jobhistory_full sp_help_jobhistory_sem
sp_help_jobhistory_summary sp_help_jobs_in_schedule sp_help_jobschedule sp_help_jobserver sp_help_jobstep
sp_help_jobsteplog sp_help_operator sp_help_proxy sp_help_schedule sp_maintplan_subplans_by_job sp_notify_operator
sp_start_job sp_stop_job sp_uniquetaskname sp_update_job sp_update_jobschedule sp_update_jobstep sp_update_schedule
@SQLAgentUserRole GRANT SELECT
syscategories sysjobs_view sysschedules_localserver_view
@ServerGroupAdministratorRole GRANT EXECUTE
sp_sysmanagement_add_shared_registered_server sp_sysmanagement_add_shared_server_group
sp_sysmanagement_delete_shared_registered_server sp_sysmanagement_delete_shared_server_group
sp_sysmanagement_move_shared_registered_server sp_sysmanagement_move_shared_server_group
sp_sysmanagement_rename_shared_registered_server sp_sysmanagement_rename_shared_server_group
sp_sysmanagement_update_shared_registered_server sp_sysmanagement_update_shared_server_group
@ServerGroupReaderRole GRANT SELECT
sysmanagement_shared_registered_servers sysmanagement_shared_server_groups
@TargetServersRole DENY EXECUTE
sp_add_job sp_add_jobschedule sp_add_jobserver sp_add_jobstep sp_addtask sp_delete_job sp_delete_jobschedule
sp_delete_jobserver sp_delete_jobstep sp_droptask sp_post_msx_operation sp_start_job sp_stop_job sp_update_job
sp_update_jobschedule sp_update_jobstep
@TargetServersRole GRANT DELETE
sysdownloadlist
@TargetServersRole GRANT EXECUTE
sp_agent_get_jobstep sp_downloaded_row_limiter sp_enlist_tsx sp_help_jobschedule sp_help_jobstep
sp_maintplan_subplans_by_job sp_sqlagent_check_msx_version sp_sqlagent_probe_msx sp_sqlagent_refresh_job
@TargetServersRole GRANT SELECT
sysdownloadlist sysjobs sysjobservers sysproxies syssubsystems systargetservers
@TargetServersRole GRANT UPDATE
sysdownloadlist sysjobservers systargetservers
@UtilityCMRReader GRANT EXECUTE
fn_encode_sqlname_for_powershell fn_sysutility_get_is_instance_ucp fn_sysutility_ucp_get_aggregated_failure_count
fn_sysutility_ucp_get_applicable_policy fn_sysutility_ucp_get_global_health_policy
@UtilityCMRReader GRANT SELECT
fn_sysutility_ucp_get_aggregated_health fn_sysutility_ucp_get_cpu_utilization_history
fn_sysutility_ucp_get_file_space_utilization_history fn_sysutility_ucp_get_policy_violations
sysutility_ucp_aggregated_dac_health sysutility_ucp_aggregated_dac_health_internal sysutility_ucp_aggregated_mi_health
sysutility_ucp_aggregated_mi_health_internal sysutility_ucp_computer_policies sysutility_ucp_computers
sysutility_ucp_configuration sysutility_ucp_configuration_internal sysutility_ucp_dac_database_file_space_health
sysutility_ucp_dac_database_file_space_utilizations sysutility_ucp_dac_file_space_health_internal
sysutility_ucp_dac_health sysutility_ucp_dac_health_internal sysutility_ucp_dac_policies
sysutility_ucp_dac_policy_type sysutility_ucp_dac_volume_space_utilizations sysutility_ucp_databases
sysutility_ucp_datafiles sysutility_ucp_deployed_dacs sysutility_ucp_filegroups
sysutility_ucp_health_policies_internal sysutility_ucp_instance_policies sysutility_ucp_instance_policy_type
sysutility_ucp_instances sysutility_ucp_logfiles sysutility_ucp_managed_instances
sysutility_ucp_managed_instances_internal sysutility_ucp_mi_cpu_utilizations
sysutility_ucp_mi_database_file_space_utilizations sysutility_ucp_mi_database_health
sysutility_ucp_mi_database_health_internal sysutility_ucp_mi_file_space_health
sysutility_ucp_mi_file_space_health_internal sysutility_ucp_mi_health sysutility_ucp_mi_health_internal
sysutility_ucp_mi_volume_space_health sysutility_ucp_mi_volume_space_health_internal
sysutility_ucp_mi_volume_space_utilizations sysutility_ucp_policies sysutility_ucp_policy_check_conditions
sysutility_ucp_policy_check_conditions_internal sysutility_ucp_policy_target_conditions
sysutility_ucp_policy_target_conditions_internal sysutility_ucp_policy_violations
sysutility_ucp_processing_state_internal sysutility_ucp_utility_space_utilization sysutility_ucp_volumes
@UtilityIMRReader GRANT EXECUTE
fn_sysutility_get_culture_invariant_conversion_style_internal fn_sysutility_mi_get_cpu_architecture_name
fn_sysutility_mi_get_cpu_family_name
@UtilityIMRReader GRANT SELECT
sysutility_mi_configuration_internal sysutility_mi_cpu_stage_internal sysutility_mi_dac_execution_statistics_internal
sysutility_mi_session_statistics_internal sysutility_mi_smo_objects_to_collect_internal
sysutility_mi_smo_properties_to_collect_internal sysutility_mi_smo_stage_internal sysutility_mi_volumes_stage_internal
@UtilityIMRWriter GRANT DELETE
sysutility_mi_cpu_stage_internal sysutility_mi_dac_execution_statistics_internal
sysutility_mi_session_statistics_internal sysutility_mi_smo_stage_internal sysutility_mi_volumes_stage_internal
@UtilityIMRWriter GRANT EXECUTE
sp_sysutility_mi_collect_dac_execution_statistics_internal sp_sysutility_mi_get_dac_execution_statistics_internal
@UtilityIMRWriter GRANT INSERT
sysutility_mi_cpu_stage_internal sysutility_mi_dac_execution_statistics_internal
sysutility_mi_session_statistics_internal sysutility_mi_smo_stage_internal sysutility_mi_volumes_stage_internal
@UtilityIMRWriter GRANT SELECT
fn_sysutility_mi_get_batch_manifest
@db_ssisadmin GRANT DELETE
sysssislog
@db_ssisadmin GRANT EXECUTE
sp_ssis_addfolder sp_ssis_addlogentry sp_ssis_checkexists sp_ssis_deletefolder sp_ssis_deletepackage sp_ssis_getfolder
sp_ssis_getpackage sp_ssis_getpackageroles sp_ssis_listfolders sp_ssis_listpackages sp_ssis_putpackage
sp_ssis_renamefolder sp_ssis_setpackageroles
@db_ssisadmin GRANT INSERT
sysssislog
@db_ssisadmin GRANT REFERENCES
sysssislog
@db_ssisadmin GRANT SELECT
sysssislog
@db_ssisadmin GRANT UPDATE
sysssislog
@db_ssisltduser GRANT EXECUTE
sp_ssis_addfolder sp_ssis_addlogentry sp_ssis_checkexists sp_ssis_deletefolder sp_ssis_deletepackage sp_ssis_getfolder
sp_ssis_getpackage sp_ssis_getpackageroles sp_ssis_listfolders sp_ssis_listpackages sp_ssis_putpackage
sp_ssis_renamefolder sp_ssis_setpackageroles
@db_ssisltduser GRANT INSERT
sysssislog
@db_ssisltduser GRANT SELECT
sysssislog
@db_ssisoperator GRANT EXECUTE
sp_ssis_checkexists sp_ssis_deletepackage sp_ssis_getfolder sp_ssis_getpackage sp_ssis_listfolders
sp_ssis_listpackages sp_ssis_putpackage
@db_ssisoperator GRANT INSERT
sysssislog
@db_ssisoperator GRANT SELECT
sysssislog
@dc_admin GRANT EXECUTE
fn_syscollector_highest_incompatible_mdw_version sp_syscollector_cleanup_collector
sp_syscollector_create_collection_item sp_syscollector_create_collection_set sp_syscollector_create_collector_type
sp_syscollector_delete_collection_item sp_syscollector_delete_collection_set sp_syscollector_delete_collector_type
sp_syscollector_set_cache_directory sp_syscollector_set_cache_window sp_syscollector_set_warehouse_database_name
sp_syscollector_set_warehouse_instance_name
@dc_operator GRANT EXECUTE
fn_syscollector_find_collection_set_root sp_syscollector_create_tsql_query_collector
sp_syscollector_delete_execution_log_tree sp_syscollector_disable_collector sp_syscollector_enable_collector
sp_syscollector_get_tsql_query_collector_package_ids sp_syscollector_run_collection_set
sp_syscollector_start_collection_set sp_syscollector_stop_collection_set sp_syscollector_update_collection_item
sp_syscollector_update_collection_set sp_syscollector_upload_collection_set sp_verify_subsystems
@dc_operator GRANT SELECT
fn_syscollector_get_execution_details fn_syscollector_get_execution_log_tree fn_syscollector_get_execution_stats
syscollector_collection_items syscollector_collection_sets syscollector_collector_types syscollector_config_store
syscollector_execution_log syscollector_execution_log_full syscollector_execution_stats
@dc_proxy GRANT EXECUTE
fn_syscollector_highest_incompatible_mdw_version sp_syscollector_create_tsql_query_collector
sp_syscollector_event_oncollectionbegin sp_syscollector_event_oncollectionend sp_syscollector_event_onerror
sp_syscollector_event_onpackagebegin sp_syscollector_event_onpackageend sp_syscollector_event_onpackageupdate
sp_syscollector_event_onstatsupdate sp_syscollector_get_tsql_query_collector_package_ids
sp_syscollector_get_warehouse_connection_string sp_syscollector_snapshot_dm_exec_query_stats
sp_syscollector_snapshot_dm_exec_requests
@dc_proxy GRANT SELECT
syscollector_collection_items syscollector_collection_sets syscollector_collector_types syscollector_config_store
@public GRANT EXECUTE
fn_sysdac_is_currentuser_sa fn_sysdac_is_dac_creator fn_sysdac_is_login_creator fn_syspolicy_is_automation_enabled
sp_sysdac_add_history_entry sp_sysdac_add_instance sp_sysdac_delete_history sp_sysdac_delete_instance
sp_sysdac_drop_database sp_sysdac_ensure_dac_creator sp_sysdac_rename_database sp_sysdac_update_history_entry
sp_sysdac_update_instance sp_sysdac_upgrade_instance
@public GRANT SELECT
autoadmin_backup_configuration_summary backupfile backupmediafamily backupmediaset backupset
dm_hadr_automatic_seeding_history logmarkhistory restorefile restorefilegroup restorehistory suspect_pages
sysdac_instances syspolicy_conditions syspolicy_configuration syspolicy_object_sets syspolicy_policies
syspolicy_policy_categories syspolicy_policy_category_subscriptions syspolicy_policy_execution_history
syspolicy_policy_execution_history_details syspolicy_system_health_state syspolicy_target_set_levels
syspolicy_target_sets
'@

$script:DroitsOrigine = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
foreach ($ligne in ($script:TexteDroitsOrigine -split '\r?\n')) {
    if ($ligne.StartsWith('@')) {
        $groupe = $ligne.Substring(1) -split ' ', 2
        continue
    }
    foreach ($objet in ($ligne -split ' ')) { [void]$script:DroitsOrigine.Add(('{0}|{1}|{2}' -f $groupe[0], $groupe[1], $objet)) }
}

# Donnés par la 2025 (instmsdb.sql, lignes 42571 à 42574), pas par la 2016 : leur absence sur l'ancien serveur ne veut rien dire.
$script:DroitsOrigineRecents = @(
    'PolicyAdministratorRole|GRANT DELETE|syspolicy_policy_category_subscriptions_internal',
    'PolicyAdministratorRole|GRANT DELETE|syspolicy_policy_execution_history_internal',
    'PolicyAdministratorRole|GRANT DELETE|syspolicy_policy_execution_history_details_internal'
)

function Test-DroitDeMicrosoft {
    <#
       Dit si ce droit est l'un de ceux que Microsoft donne à la création de msdb.
       -Droit : le verbe et le droit, par exemple « GRANT EXECUTE ».
    #>
    param([string]$Qui, [string]$Droit, [string]$Schema, [string]$Objet, [string]$Colonne)
    if ($Schema -ne 'dbo' -or $Colonne) { return $false }
    $cle = '{0}|{1}|{2}' -f $Qui, $Droit, $Objet
    return ($script:DroitsOrigine.Contains($cle) -or $script:DroitsOrigineRecents -contains $cle)
}
#endregion 24-Droits-Origine

#region 30-Comparaison
<#
    30-Comparaison.ps1 : Comparer deux inventaires.

    Sert à l'import (que manque-t-il ?), à sa relecture (est-ce bien fait ?) et à Compare-Msdb.

    Chargé par 00-Charger.ps1. Ce fichier ne fait rien seul.
#>

function ConvertTo-Normal {
    <#
       Rend la valeur à comparer d'un réglage. Un compteur de performance porte le nom de l'instance (MSSQL$X:...) :
       il est retiré, sans quoi une instance nommée différerait toujours.
    #>
    param([string]$Cle, [AllowNull()]$Valeur)
    $v = [string]$Valeur
    if ($Cle -eq 'compteur ou WMI') { $v = $v -replace '^(SQLServer|MSSQL\$[^:|]+):', '' }
    return $v
}

function Get-TexteReglage {
    <#
       Rend ce qui change d'un jeu de valeurs à un autre, « nom : « avant » devient « après » », ou '' s'ils sont égaux.
       Sert à montrer ce qu'un réglage remplace, et à voir si quelqu'un l'a changé depuis.
    #>
    param([AllowNull()]$De, [AllowNull()]$Vers)
    $changes = @(
        foreach ($k in @(@($De.Keys) + @($Vers.Keys) | Where-Object { $_ } | Select-Object -Unique)) {
            $v1 = $(if ($De) { ConvertTo-Normal $k $De[$k] } else { '' })
            $v2 = $(if ($Vers) { ConvertTo-Normal $k $Vers[$k] } else { '' })
            if ($v1 -cne $v2) {
                '{0} : « {1} » devient « {2} »' -f $k, (ConvertTo-Affichage $v1), (ConvertTo-Affichage $v2)
            }
        }
    )
    return ($changes -join ' ; ')
}

$script:TypesNonCompares = @('historique', 'réglage de la base', 'page suspecte')

# Une alerte et un travail peuvent porter le même nom : le parent d'un élément se retient par son genre ET son nom (relecture, D24).
$script:GenreParent = @{
    'étape' = 'travail'
    'horaire du travail' = 'travail'
    'notification' = 'alerte'
    'élément de collecte' = 'ensemble de collecte'
    'sous-système du proxy' = 'proxy'
    'accès au proxy' = 'proxy'
}

function Get-CleParent {
    <#
       Rend « genre + nom » du parent d'un élément. Une alerte et un travail peuvent porter le même nom (relecture,
       D24).
    #>
    param($E)
    $g = $script:GenreParent[[string]$E.Type]
    if (-not $g) { $g = '(parent)' }
    return ($g + "`n" + $E.Parent)
}

function Compare-Inventaire {
    <#
       Compare deux inventaires et rend les écarts : « manque », « diffère » (un écart par réglage) ou « en trop ».
       Pourquoi : un nom peut servir deux fois, deux horaires homonymes par exemple. Les jumeaux exacts sont d'abord
                  appariés, puis les restants dans l'ordre. Une étape d'un travail absent n'est pas dite à part : le
                  travail l'est.
       Lit      : rien sur le serveur ; les deux listes sont déjà en mémoire.
    #>
    param(
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$Reference,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$Actuel
    )
    # Tout ce qu'un élément a de réglages, en un seul texte : deux jumeaux exacts ont la même signature.
    $signature = {
        param($Element)
        $p = $Element.Proprietes
        @($p.Keys | Sort-Object | ForEach-Object { '{0}={1}' -f $_, (ConvertTo-Normal $_ $p[$_]) }) -join "`n"
    }
    # « Compta » pour les travaux et « Compta » pour les alertes sont deux catégories : la classe compte dans la clé (banc, N17).
    $cle = {
        param($Element)
        $k = $Element.Type + "`n" + $Element.Nom
        if ($Element.Type -eq 'catégorie') { $k += "`n" + [string]$Element.Proprietes['classe'] }
        $k
    }
    $a = New-Object 'System.Collections.Generic.Dictionary[string,object]' ([System.StringComparer]::Ordinal)
    foreach ($e in $Actuel) {
        $k = & $cle $e
        if (-not $a.ContainsKey($k)) { $a[$k] = New-Object System.Collections.Generic.List[object] }
        $a[$k].Add($e)
    }
    $manquants = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
    $restes = New-Object System.Collections.Generic.List[object]
    foreach ($e in $Reference) {
        if ($script:TypesNonCompares -contains $e.Type) { continue }
        $k = & $cle $e
        $s = & $signature $e
        $trouve = $null
        if ($a.ContainsKey($k)) {
            foreach ($x in $a[$k]) {
                if ((& $signature $x) -ceq $s) {
                    $trouve = $x
                    break
                }
            }
        }
        if ($trouve) { [void]$a[$k].Remove($trouve) } else { $restes.Add($e) }
    }
    foreach ($e in $restes) {
        $k = & $cle $e
        if ($a.ContainsKey($k) -and $a[$k].Count) {
            $x = $a[$k][0]
            $a[$k].RemoveAt(0)
            foreach ($c in @(@($e.Proprietes.Keys) + @($x.Proprietes.Keys) | Select-Object -Unique)) {
                $v1 = ConvertTo-Normal $c $e.Proprietes[$c]
                $v2 = ConvertTo-Normal $c $x.Proprietes[$c]
                if ($v1 -cne $v2 -and (Hide-Secret $v1) -cne (Hide-Secret $v2)) {
                    [pscustomobject]@{
                        Genre = 'diffère'
                        Type = $e.Type
                        Nom = $e.Nom
                        Detail = ('{0} : attendu « {1} », trouvé « {2} »' -f $c, $v1, $v2)
                        Mode = $e.Mode
                        Reference = $e
                        Actuel = $x
                    }
                }
            }
        }
        else {
            # Une étape d'un travail absent n'est pas dite à part : le travail l'est.
            if ($e.Parent -and -not $e.Lot -and $manquants.Contains((Get-CleParent $e))) { continue }
            [void]$manquants.Add($e.Type + "`n" + $e.Nom)
            [pscustomobject]@{
                Genre = 'manque'
                Type = $e.Type
                Nom = $e.Nom
                Detail = ''
                Mode = $e.Mode
                Reference = $e
                Actuel = $null
            }
        }
    }
    foreach ($k in $a.Keys) {
        foreach ($x in $a[$k]) {
            if ($script:TypesNonCompares -notcontains $x.Type -and
                'droit de public ou guest', 'droit d''un rôle de Microsoft', 'message utilisateur' -notcontains $x.Type) {
                [pscustomobject]@{
                    Genre = 'en trop'
                    Type = $x.Type
                    Nom = $x.Nom
                    Detail = ''
                    Mode = $x.Mode
                    Reference = $null
                    Actuel = $x
                }
            }
        }
    }
}

function Test-EcartAttendu {
    <#
       Dit si un écart vient de l'import lui-même, qui le crée exprès : message d'alerte pas journalisé ici (réglage de master, dit à
       part), rôle recréé au nom de dbo.
       Sert, après une coupure, à reconnaître que l'élément est bien celui de l'import.
    #>
    param($Ecart)
    return (
        ($Ecart.Type -eq 'alerte' -and $Ecart.Detail -like 'message journalisé*') -or
        ($Ecart.Type -eq 'rôle' -and $Ecart.Detail -like 'propriétaire*')
    )
}

function Get-ActifsIci {
    <# Rend l'ensemble « genre|nom » des travaux, alertes et stratégies actifs dans un inventaire. #>
    param([object[]]$Actuel = @())
    $r = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
    foreach ($x in $Actuel) {
        if ('travail', 'alerte', 'stratégie' -contains $x.Type -and $x.Origine -and [int]$x.Origine['actif'] -eq 1) {
            [void]$r.Add($x.Type + '|' + $x.Nom)
        }
    }
    return , $r
}

function Show-ActifsDeuxCotes {
    <#
       Dit ce qui est actif sur ce serveur comme il l'était sur l'ancien, une ligne par genre.
       Pourquoi : ce n'est pas un écart, c'est même le but après la bascule. Mais avant, le même traitement part deux fois
                  (relecture, D13).
    #>
    param($Export, $Actifs)
    foreach ($g in @(@('travail', 'travaux'), @('alerte', 'alertes'), @('stratégie', 'stratégies'))) {
        $noms = @(
            $Export.Elements | Where-Object {
                $_.Type -eq $g[0] -and $_.Origine.ContainsKey('actif') -and [int]$_.Origine['actif'] -eq 1 -and
                $Actifs.Contains($_.Type + '|' + $_.Nom)
            } | ForEach-Object { '« {0} »' -f (ConvertTo-Affichage $_.Nom) }
        )
        if (-not $noms.Count) { continue }
        Write-Ligne (
            ('ACTIFS ICI, comme sur l''ancien serveur, {0} {1} : {2}. Tant que l''ancien tourne, le même traitement part des ' +
                'deux côtés.') -f $noms.Count, $g[[int]($noms.Count -gt 1)], ($noms -join ', ')
        )
    }
}
#endregion 30-Comparaison

#region 31-Relecture-Export
<#
    31-Relecture-Export.ps1 : Rouvrir un export et prouver qu'il n'a pas changé.

    C'est le contenu vérifié qui est joué : l'empreinte de chaque lot est recontrôlée au moment de le jouer.

    Chargé par 00-Charger.ps1. Ce fichier ne fait rien seul.
#>

# Plus ancienne version d'export que celle-ci sait rejouer. Avant elle, des mots de passe et des droits y passaient sans être dits.
$script:VersionExportMin = '1.4'

function Open-Export {
    <#
       Ouvre un dossier d'export et rend son inventaire. Chaque fichier cité doit avoir l'empreinte notée par l'export.
       Lit      : EMPREINTES-SHA256.txt, inventaire.json, et l'empreinte de chaque .sql.
       Rend     : Dossier, Source (l'ancien serveur), Meta (tout inventaire.json), Elements, Empreintes, Empreinte (celle de
                  l'export), Illisibles (familles que l'export n'a pas pu lire), Douteux (fichiers changés, sans effet ici).
       Pourquoi : un .sql ajouté dans le dossier n'est cité nulle part, il n'est donc jamais joué. Seul l'inventaire reste en
                  mémoire ; les .sql sont relus lot par lot au moment de les jouer.
       Échoue   : export interrompu (EMPREINTES-SHA256.txt manque), fichier absent ou modifié, export d'une autre version, ou
                  d'une autre empreinte que celle donnée. Rien n'est joué.
       -Empreinte : celle que vous avez notée en faisant l'export. Le script compare à votre place.
       -SansLots  : pour un geste qui ne joue aucun .sql. Un .sql changé ne l'arrête pas (3e relecture, R16).
    #>
    param([string]$Dossier, [string]$Empreinte = '', [switch]$SansLots)
    $chemin = Resolve-DossierExport $Dossier
    $liste = Read-ListeEmpreintes (Join-Path $chemin 'EMPREINTES-SHA256.txt')
    if ($Empreinte) { Test-EmpreinteDonnee $Empreinte $liste.Empreinte }
    $lu = Get-InventaireVerifie $chemin $liste.Attendues -SansLots:$SansLots
    $inv = Read-Json $lu.Texte
    Test-VersionExport ([string]$inv['version'])
    Test-ListeAttendue $liste.Attendues $inv
    $elements = New-Object System.Collections.Generic.List[object]
    foreach ($e in $inv['elements']) { $elements.Add((ConvertFrom-DescriptionElement $e)) }
    return [pscustomobject]@{
        Dossier = $chemin
        Source = $inv['source']
        Meta = $inv
        Elements = $elements
        Empreintes = $liste.Attendues
        Lots = $null
        Empreinte = $liste.Empreinte
        Verifiee = [bool]$Empreinte
        Illisibles = @($inv['familles_en_echec'] | Where-Object { $_ })
        Douteux = $lu.Douteux
    }
}

function Read-ListeEmpreintes {
    <#
       Lit EMPREINTES-SHA256.txt et rend Attendues (nom de fichier -> empreinte) et Empreinte (celle de la liste elle-même).
       Pourquoi : lue UNE seule fois. L'empreinte montrée à l'écran est ainsi celle de la liste qui sert, même si le fichier change
                  ensuite (audit de sécurité, AUD-6).
       Échoue   : ligne étrangère, ou fichier cité deux fois. L'export n'écrit rien de tel.
    #>
    param([string]$Fichier)
    $octets = [System.IO.File]::ReadAllBytes($Fichier)
    $texte = (New-Object System.Text.UTF8Encoding($false)).GetString($octets).TrimStart([char]0xFEFF)
    $attendues = @{}
    foreach ($x in @($texte -split "`r?`n")) {
        if (-not $x) { continue }
        if ($x -notmatch '^([0-9A-F]{64})  ([^\\/:*?"<>|]+)$' -or $attendues.ContainsKey($Matches[2])) {
            throw 'EMPREINTES-SHA256.txt porte une ligne que l''export n''a pas écrite : ce dossier a été modifié. Refaire l''export.'
        }
        $attendues[$Matches[2]] = $Matches[1]
    }
    if (-not $attendues.ContainsKey('inventaire.json')) {
        throw 'EMPREINTES-SHA256.txt ne cite pas inventaire.json : export incomplet ou modifié.'
    }
    return [pscustomobject]@{ Attendues = $attendues; Empreinte = (Get-EmpreinteOctets $octets) }
}

function Test-ListeAttendue {
    <#
       Refuse une liste d'empreintes qui cite un fichier que l'inventaire ne connaît pas, ou une autre msdb.bak que la sienne.
       Pourquoi : une ligne au choix laisserait essayer des millions de listes, jusqu'à imiter le début et la fin de l'empreinte que
                  vous avez notée (audit de sécurité 1.2, S11 et S12).
    #>
    param([hashtable]$Attendues, $Inventaire)
    $connus = @($Inventaire['fichiers']) + @('inventaire.json', 'A-REFAIRE-A-LA-MAIN.md')
    $bak = $(if ($Inventaire.ContainsKey('sauvegarde')) { [string]$Inventaire['sauvegarde']['empreinte'] } else { '' })
    foreach ($f in @($Attendues.Keys)) {
        if ($connus -contains $f) { continue }
        if ($f -eq 'msdb.bak' -and $Inventaire.ContainsKey('sauvegarde') -and (-not $bak -or $bak -eq $Attendues[$f])) { continue }
        throw (
            'EMPREINTES-SHA256.txt ne correspond pas à l''inventaire ({0}) : ce dossier a été modifié. Refaire l''export.' -f
                (ConvertTo-Affichage $f)
        )
    }
}

function Test-EmpreinteDonnee {
    <# Refuse l'export si son empreinte n'est pas celle donnée avec -Empreinte. #>
    param([string]$Donnee, [string]$Lue)
    $propre = $Donnee -replace '\s', ''
    if ($propre -notmatch '^[0-9A-F]{64}$') {
        throw ('-Empreinte attend 64 chiffres et lettres de A à F : ceux de la ligne « Empreinte à noter AILLEURS » affichée par ' +
            'l''export.')
    }
    if ($propre -eq $Lue) { return }
    throw (
        ('ce n''est pas l''export dont vous avez noté l''empreinte : la sienne est {0}. Ne rien en faire. Reprendre l''original, ou ' +
            'refaire l''export.') -f $Lue
    )
}

function Test-VersionExport {
    <#
       Refuse un export d'une autre version que ces scripts ne savent pas relire : trop ancienne, plus récente, ou illisible.
       Pourquoi : une version plus récente peut avoir ajouté un genre d'élément. Il serait ignoré sans un mot (3e relecture, R26).
    #>
    param([string]$Version)
    $v = $null
    $lisible = [version]::TryParse($Version, [ref]$v)
    if ($lisible -and $v -ge [version]$script:VersionExportMin -and $v -le [version]$script:VersionMsdb) { return }
    throw (
        ('cet export vient de la version {0}, que celle-ci ne sait pas rejouer : ces scripts sont la {1}. Exporter, importer et ' +
            'comparer avec la même livraison.') -f
            $(if ($lisible) { $v } else { '« {0} »' -f (ConvertTo-Affichage $Version) }), $script:VersionMsdb
    )
}

function Resolve-DossierExport {
    <#
       Rend le chemin complet d'un dossier d'export terminé.
       Échoue   : dossier absent, ou qui n'est pas un export. Si on a donné le dossier parent, l'export le plus récent qu'il contient
                  est cité : c'est l'erreur la plus fréquente. Un dossier qui ne s'ouvre pas comme un export, ou qu'un autre qu'un
                  administrateur a créé, n'est pas conseillé (audit de sécurité, AUD-9).
    #>
    param([string]$Dossier)
    if (-not $Dossier) { throw 'il manque -Dossier : le dossier daté qu''a créé Export-Msdb.' }
    if (-not (Test-Path -LiteralPath $Dossier -PathType Container)) {
        throw ('dossier d''export introuvable : {0}' -f $Dossier)
    }
    $chemin = (Resolve-Path -LiteralPath $Dossier).ProviderPath
    # Sans la barre finale : avec elle, le dossier se prendrait pour un autre (relecture 1.2, T17).
    if ($chemin.Length -gt 3) { $chemin = $chemin.TrimEnd('\', '/') }
    if (Test-Path -LiteralPath (Join-Path $chemin 'EMPREINTES-SHA256.txt')) { return $chemin }
    $dedans = @(
        Get-ChildItem -LiteralPath $chemin -Directory -ErrorAction SilentlyContinue |
            ForEach-Object { Get-EnteteExport $_.FullName } |
            Where-Object { -not $_.Etranger } |
            Sort-Object Quand, Dossier -Descending
    )
    if ($dedans.Count) {
        throw (
            ('ce dossier contient des exports, donner l''un d''eux. Le plus récent, fait le {1} sur {2} : -Dossier {0}. ' +
                'Vérifier que son empreinte est bien celle que vous avez notée.') -f
                (ConvertTo-Argument $dedans[0].Dossier), $dedans[0].Quand, (ConvertTo-Affichage $dedans[0].Serveur)
        )
    }
    throw ('ce dossier n''est pas un export terminé, EMPREINTES-SHA256.txt y manque : {0}. Refaire l''export.' -f $chemin)
}

function Get-EnteteExport {
    <#
       Rend l'identité d'un export rangé à côté, sans l'ouvrir en entier ; ou rien, s'il ne s'ouvre pas comme un export.
         Identifiant, Serveur   l'ancien serveur              Quand      la date écrite dans l'export
         Complet                toutes ses familles sont lues  Etranger   qui possède le dossier, si ce n'est pas un administrateur
       Pourquoi : la date vient d'inventaire.json, dont l'empreinte est contrôlée. Un dossier renommé garde donc la sienne
                  (3e relecture, R15), et un faux dossier au nom tentant ne trompe personne (audit de sécurité, AUD-9).
    #>
    param([string]$Dossier)
    $liste = Join-Path $Dossier 'EMPREINTES-SHA256.txt'
    $f = Join-Path $Dossier 'inventaire.json'
    if (-not (Test-Path -LiteralPath $liste) -or -not (Test-Path -LiteralPath $f)) { return }
    try {
        if ((Get-EmpreinteFichier $f) -ne (Read-ListeEmpreintes $liste).Attendues['inventaire.json']) { return }
        $x = Read-EnteteInventaire (Read-DebutTexte $f)
    }
    catch { return }
    # Droits illisibles : celui qui a créé ce dossier les cache peut-être exprès. Il n'est pas suivi (audit de sécurité 1.2, S10).
    try { $etranger = Get-ProprietaireEtranger $Dossier } catch { $etranger = 'un compte inconnu, ses droits ne se lisent pas' }
    return [pscustomobject]@{
        Dossier = $Dossier
        Identifiant = $x.Identifiant
        Serveur = $x.Serveur
        Quand = $x.Quand
        Complet = $x.Complet
        Etranger = $etranger
    }
}

function Read-DebutTexte {
    <# Rend les 16 000 premiers caractères d'un fichier : l'en-tête d'inventaire.json y tient, ses mégaoctets d'éléments non. #>
    param([string]$Fichier)
    $l = New-Object System.IO.StreamReader ($Fichier, [System.Text.Encoding]::UTF8)
    try {
        $debut = New-Object char[] 16000
        $n = $l.ReadBlock($debut, 0, $debut.Length)
    }
    finally { $l.Dispose() }
    return (New-Object string ($debut, 0, $n))
}

function Get-InventaireVerifie {
    <#
       Contrôle l'empreinte de chaque fichier de l'export. Rend Texte (celui d'inventaire.json) et Douteux (ce qui a changé sans gêner
       ce geste).
       Pourquoi : msdb.bak n'est pas contrôlée ici. Volumineuse, elle peut avoir été rangée ailleurs ; seule la restauration en a
                  besoin (relecture, D20). CORRESPONDANCES.csv non plus : il est fait pour être rempli.
       Échoue   : fichier absent ou modifié, tous cités. Avec -SansLots, seulement si c'est inventaire.json : le jour de la bascule,
                  l'ancien serveur est arrêté, et l'export ne peut plus être refait.
    #>
    param([string]$Dossier, [hashtable]$Attendues, [switch]$SansLots)
    $texte = ''
    $faux = @()
    $douteux = @()
    foreach ($f in @($Attendues.Keys | Sort-Object)) {
        if ($f -eq 'msdb.bak') { continue }
        $chemin = Join-Path $Dossier $f
        $quoi = ''
        if (-not (Test-Path -LiteralPath $chemin)) { $quoi = '{0} manque' -f $f }
        elseif ($f -eq 'inventaire.json') {
            # Lu une seule fois : c'est le contenu contrôlé qui sert, même si le fichier change ensuite.
            $o = [System.IO.File]::ReadAllBytes($chemin)
            if ((Get-EmpreinteOctets $o) -ne $Attendues[$f]) { $quoi = '{0} a changé depuis l''export' -f $f }
            else { $texte = (New-Object System.Text.UTF8Encoding($false)).GetString($o) }
        }
        elseif ($f -like '*.sql' -and (Get-EmpreinteFichier $chemin) -ne $Attendues[$f]) {
            $quoi = '{0} a changé depuis l''export' -f $f
        }
        if (-not $quoi) { continue }
        if ($SansLots -and $f -ne 'inventaire.json') { $douteux += $quoi } else { $faux += $quoi }
    }
    if ($faux.Count) {
        throw ('export refusé : {0}. Refaire l''export, ou retrouver les fichiers d''origine.' -f ($faux -join ' ; '))
    }
    return [pscustomobject]@{ Texte = $texte; Douteux = $douteux }
}

function ConvertFrom-DescriptionElement {
    <# Rend un élément d'inventaire.json sous la forme qu'emploient l'import et la comparaison. #>
    param($D)
    $besoins = @(
        foreach ($b in @($D['besoins'] | Where-Object { $_ })) {
            [pscustomobject]@{ Genre = [string]$b['genre']; Nom = [string]$b['nom']; Detail = [string]$b['detail'] }
        }
    )
    $origine = @{}
    if ($D.ContainsKey('origine')) {
        foreach ($k in $D['origine'].Keys) { $origine[$k] = $D['origine'][$k] }
    }
    return [pscustomobject]@{
        Numero = [int]$D['numero']
        Type = [string]$D['type']
        Nom = [string]$D['nom']
        Famille = [string]$D['famille']
        Mode = [string]$D['mode']
        Parent = [string]$D['parent']
        Cles = @($D['cles'])
        Proprietes = $D['proprietes']
        Besoins = $besoins
        Origine = $origine
        Lot = $(if ($D.ContainsKey('lot')) { [int]$D['lot'] } else { 0 })
        Empreinte = $(if ($D.ContainsKey('empreinte')) { [string]$D['empreinte'] } else { '' })
    }
}

function Show-Export {
    <# Affiche d'où vient l'export, son empreinte, qui peut le modifier, et les familles que l'export n'a pas pu lire. #>
    param($Export)
    Write-Ligne (
        'Export vérifié : {0} éléments de {1} (SQL Server {2}), fait le {3}.' -f
            $Export.Elements.Count, $Export.Source['serveur'], $Export.Source['version'], $Export.Meta['date']
    )
    Show-Empreinte $Export
    Show-DroitsExport $Export
    foreach ($x in $Export.Douteux) { Write-Ligne ('ATTENTION : {0}. Ce geste ne s''en sert pas : il continue.' -f $x) }
    if (-not (Test-ListeIntacte $Export)) {
        Write-Ligne ('ATTENTION : A-REFAIRE-A-LA-MAIN.md a changé depuis l''export. Si ce ne sont pas vos notes, ne pas ' +
            'suivre ce qu''il demande.')
    }
    foreach ($f in $Export.Illisibles) {
        Write-Ligne (
            ('EXPORT INCOMPLET famille « {0} » : elle n''a pas pu être lue sur l''ancien serveur. Ce qui y manque ne sera ' +
                'ni importé, ni comparé : refaire l''export.') -f $f
        )
    }
}

function Show-Empreinte {
    <# Affiche l'empreinte de l'export, et dit si elle a déjà été comparée à celle que vous avez notée. #>
    param($Export)
    if ($Export.Verifiee) {
        Write-Ligne ('Empreinte de cet export : {0}. C''est bien celle que vous avez donnée.' -f $Export.Empreinte)
        return
    }
    Write-Ligne (
        ('Empreinte de cet export : {0}. Elle doit être celle que vous avez notée ailleurs en le faisant (avec -Empreinte, le ' +
            'script compare lui-même).') -f $Export.Empreinte
    )
}

function Show-DroitsExport {
    <# Dit si un autre qu'un administrateur a créé ce dossier ou peut y écrire, ou si cela ne peut pas se vérifier. #>
    param($Export)
    try {
        $proprietaire = Get-ProprietaireEtranger $Export.Dossier
        $autres = @(Get-AutresEcrivains $Export.Dossier)
    }
    catch {
        Write-Ligne (
            ('ATTENTION : les droits de ce dossier ne se lisent pas ({0}) : impossible de dire qui peut le modifier. Le copier sur un ' +
                'disque du serveur, réservé aux administrateurs.') -f (Get-MessageErreur $_)
        )
        return
    }
    if ($autres.Count) {
        Write-Ligne (
            ('ATTENTION : ce dossier peut être modifié par {0}. L''import joue ce qu''il contient avec vos droits : le ' +
                'réserver aux administrateurs.') -f ($autres -join ', ')
        )
    }
    if ($proprietaire) {
        Write-Ligne (
            'ATTENTION : ce dossier appartient à {0}, qui peut toujours le modifier. Vérifier l''empreinte de cet export.' -f
                $proprietaire
        )
    }
}

function Test-ListeIntacte {
    <#
       Dit si A-REFAIRE-A-LA-MAIN.md est encore tel que l'export l'a écrit. Un fichier retiré du dossier ne trompe personne.
       Pourquoi : il n'est jamais joué, mais il dit quoi faire, en administrateur. Une ligne ajoutée par un autre pourrait ouvrir le
                  nouveau serveur (2e relecture, N8).
    #>
    param($Export)
    $liste = 'A-REFAIRE-A-LA-MAIN.md'
    $chemin = Join-Path $Export.Dossier $liste
    if (-not $Export.Empreintes.ContainsKey($liste) -or -not (Test-Path -LiteralPath $chemin)) { return $true }
    return ((Get-EmpreinteFichier $chemin) -eq $Export.Empreintes[$liste])
}

function Test-ListeOriginale {
    <#
       Refuse d'importer pour de vrai si la liste à refaire a été modifiée depuis l'export, comme pour un fichier .sql.
       Hors de cause : -Reactiver, -Annuler et les autres gestes. Le jour de la bascule, l'ancien serveur est arrêté : on ne
                  pourrait plus refaire l'export. Ils affichent l'avertissement de Show-Export.
    #>
    param($Export)
    if (Test-ListeIntacte $Export) { return }
    throw ('A-REFAIRE-A-LA-MAIN.md a changé depuis l''export : import refusé, rien n''a été changé. Si ce sont vos notes, les ' +
        'garder dans un autre fichier et remettre celui de l''export ; sinon, refaire l''export.')
}

function Test-ExportComplet {
    <#
       Refuse de travailler pour de vrai avec un export où une famille n'a pas pu être lue.
       Pourquoi : ce qui manque ne se verrait qu'à l'usage, et réimporter plus tard ne répare pas un élément déjà créé. Le refaire
                  prend quelques minutes (2e relecture, N4). Et une réactivation sans la famille « travaux » finissait en « tout va
                  bien » sans relancer un seul travail (3e relecture, R3).
       -Geste   : ce que l'administrateur ferait quand même, « importer le reste » par exemple.
    #>
    param($Export, [string]$Geste = 'importer quand même le reste')
    if (-not $Export.Illisibles.Count) { return }
    throw (
        ('cet export est INCOMPLET : {0} n''a pas pu être lu sur l''ancien serveur. Refaire l''export. Pour {1}, en connaissance de ' +
            'cause : -AvecExportIncomplet.') -f
            ((@($Export.Illisibles) | ForEach-Object { '« {0} »' -f $_ }) -join ', '), $Geste
    )
}

function Get-CleServeur {
    <# Rend ce qui désigne un ancien serveur : l'identifiant de sa msdb et son nom. Deux clones ont le même identifiant. #>
    param([string]$Identifiant, [string]$Serveur)
    return ($Identifiant + '|' + $Serveur).ToUpperInvariant()
}

function Get-SourceVoisine {
    <# Rend l'ancien serveur d'où vient un export rangé à côté (Get-CleServeur), ou '' s'il ne se lit pas. #>
    param([string]$Dossier)
    $f = Join-Path $Dossier 'inventaire.json'
    if (-not (Test-Path -LiteralPath $f)) { return '' }
    try { $x = Read-EnteteInventaire (Read-DebutTexte $f) } catch { return '' }
    return (Get-CleServeur $x.Identifiant $x.Serveur)
}

function Read-EnteteInventaire {
    <# Rend Identifiant, Serveur, Quand et Complet, lus dans le début d'inventaire.json. #>
    param([string]$Debut)
    $lire = { param($Motif) [regex]::Match($Debut, $Motif).Groups[1].Value }
    return [pscustomobject]@{
        Identifiant = (& $lire '"identifiant":\s*"([0-9A-Fa-f-]{36})"')
        Serveur = (& $lire '"serveur":\s*"((?:[^"\\]|\\.)*)"').Replace('\\', '\')
        Quand = (& $lire '"date":\s*"([0-9T:-]+)"')
        Complet = [regex]::IsMatch($Debut, '"familles_en_echec":\s*\[\s*\]')
    }
}

function Get-Definitions {
    <#
       Rend, pour chaque travail, alerte et stratégie d'un export, l'empreinte de tout ce qui le définit : ses réglages, ses étapes,
       ses horaires, qui il prévient.
       Pourquoi : l'import la note avec ce qu'il crée. -Reactiver n'active que ce qui est resté le même sur l'ancien serveur, et
                  jamais l'homonyme d'un autre (2e relecture, N2).
       À appeler avant Convert-Reference, qui change la référence.
    #>
    param($Export)
    $textes = New-Object 'System.Collections.Generic.Dictionary[string,object]' ([System.StringComparer]::Ordinal)
    foreach ($e in $Export.Elements) {
        if ('travail', 'alerte', 'stratégie' -contains $e.Type) { $cle = $e.Type + '|' + $e.Nom }
        elseif ('étape', 'horaire du travail', 'notification' -contains $e.Type) {
            $cle = $script:GenreParent[$e.Type] + '|' + $e.Parent
        }
        else { continue }
        if (-not $textes.ContainsKey($cle)) { $textes[$cle] = New-Object System.Collections.Generic.List[string] }
        $p = $e.Proprietes
        $reglages = @($p.Keys | Sort-Object | ForEach-Object { '{0}={1}' -f $_, $p[$_] }) -join "`n"
        $textes[$cle].Add($e.Type + "`n" + $e.Nom + "`n" + $reglages)
    }
    $r = New-Object 'System.Collections.Generic.Dictionary[string,string]' ([System.StringComparer]::Ordinal)
    foreach ($cle in $textes.Keys) {
        $l = $textes[$cle].ToArray()
        [array]::Sort($l, [System.StringComparer]::Ordinal)
        $r[$cle] = Get-EmpreinteTexte ($l -join "`n`n")
    }
    return $r
}

function Get-PositionsLots {
    <#
       Rend la position, en octets, de chaque ligne GO d'un fichier .sql, lu par blocs : jamais chargé en entier.
       Pourquoi : un octet y compte pour un caractère (Latin-1). La marque GO est en ASCII, elle ne peut pas tomber
                  au milieu d'un caractère UTF-8.
    #>
    param([Parameter(Mandatory = $true)][string]$Chemin)
    $marque = "`nGO`r`n"
    $bloc = New-Object char[] 1048576
    $go = New-Object 'System.Collections.Generic.List[long]'
    $l = New-Object System.IO.StreamReader ($Chemin, [System.Text.Encoding]::GetEncoding(28591), $false, 1048576)
    try {
        $reste = ''
        $base = [long]0
        while (($n = $l.Read($bloc, 0, $bloc.Length)) -gt 0) {
            $t = $reste + (New-Object string ($bloc, 0, $n))
            $i = 0
            while (($i = $t.IndexOf($marque, $i, [System.StringComparison]::Ordinal)) -ge 0) {
                $go.Add($base + $i + 1)
                $i += 4
            }
            # La marque fait cinq caractères : en garder quatre suffit pour celle qui serait à cheval sur deux blocs.
            $garde = [Math]::Min(4, $t.Length)
            $reste = $t.Substring($t.Length - $garde)
            $base += $t.Length - $garde
        }
    }
    finally { $l.Dispose() }
    return , $go
}

function Get-LotsVerifies {
    <#
       Rapproche chaque lot de son élément : même nombre, même empreinte, sinon refus.
       Rend     : la place de chaque lot dans son fichier, pas son texte.
       Échoue   : un lot ajouté, retiré ou modifié. Rien n'est joué.
    #>
    param([Parameter(Mandatory = $true)]$Export)
    if ($Export.Lots) { return $Export.Lots }
    $lots = @{}
    $siens = @{}
    foreach ($e in $Export.Elements) {
        if ($e.Lot -gt 0) {
            if (-not $siens.ContainsKey($e.Famille)) {
                $siens[$e.Famille] = New-Object System.Collections.Generic.List[object]
            }
            $siens[$e.Famille].Add($e)
        }
    }
    foreach ($f in @($Export.Meta['fichiers'])) {
        $famille = [System.IO.Path]::GetFileNameWithoutExtension([string]$f)
        if (-not $Export.Empreintes.ContainsKey([string]$f)) {
            throw ('{0} est cité par l''inventaire mais n''a pas d''empreinte.' -f $f)
        }
        $chemin = Join-Path $Export.Dossier ([string]$f)
        $go = Get-PositionsLots $chemin
        $combien = $(if ($siens.ContainsKey($famille)) { $siens[$famille].Count } else { 0 })
        if ($go.Count -ne $combien + 1) {
            throw ('{0} : {1} lots dans le fichier, {2} dans l''inventaire.' -f $f, ($go.Count - 1), $combien)
        }
        if ($combien) {
            foreach ($e in $siens[$famille]) {
                $debut = $go[$e.Lot - 1] + 4
                $lots[$e.Numero] = [pscustomobject]@{
                    Fichier = $chemin
                    Lot = $e.Lot
                    Debut = $debut
                    Longueur = [int]($go[$e.Lot] - 2 - $debut)
                    Empreinte = $e.Empreinte
                }
            }
        }
        $siens.Remove($famille)
    }
    if ($siens.Count) {
        throw ('Fichier(s) absent(s) de l''inventaire : {0}.' -f ((@($siens.Keys) | Sort-Object) -join ', '))
    }
    $Export.Lots = $lots
    foreach ($k in @($lots.Keys | Sort-Object)) { [void](Read-LotVerifie -Export $Export -Numero $k) }
    return $lots
}

function Read-LotVerifie {
    <#
       Rend le texte d'un lot, relu dans son fichier et recontrôlé à chaque fois.
       Échoue   : fichier modifié pendant l'import. Le lot n'est pas joué.
    #>
    param([Parameter(Mandatory = $true)]$Export, [Parameter(Mandatory = $true)][int]$Numero)
    $x = $Export.Lots[$Numero]
    $o = New-Object byte[] $x.Longueur
    $lu = 0
    $f = New-Object System.IO.FileStream (
        $x.Fichier, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read
    )
    try {
        [void]$f.Seek($x.Debut, [System.IO.SeekOrigin]::Begin)
        while ($lu -lt $o.Length) {
            $n = $f.Read($o, $lu, $o.Length - $lu)
            if ($n -le 0) { break }
            $lu += $n
        }
    }
    finally { $f.Dispose() }
    $t = (New-Object System.Text.UTF8Encoding($false)).GetString($o, 0, $lu)
    if ((Get-EmpreinteTexte $t) -ne $x.Empreinte) {
        throw (
            '{0}, lot {1} : le texte n''est pas celui de l''inventaire. Il n''est pas joué.' -f
                (Split-Path -Leaf $x.Fichier), $x.Lot
        )
    }
    return $t
}
#endregion 31-Relecture-Export

#region 32-Correspondances
<#
    32-Correspondances.ps1 : Remplacer un compte, un lecteur ou un serveur.

    CORRESPONDANCES.csv, rempli par l'administrateur. Rien n'est remplacé sans lui, et chaque remplacement est
    affiché.

    Chargé par 00-Charger.ps1. Ce fichier ne fait rien seul.
#>

function Read-Correspondances {
    <#
       Lit CORRESPONDANCES.csv : colonnes Genre (compte ou texte), Ancien, Nouveau. Une ligne sans « Nouveau » ne
       change rien.
       Pourquoi : une seule expression pour toutes les lignes, la plus longue d'abord. Ce qui vient d'être remplacé
                  n'est jamais relu, et un nom ne compte qu'entier : PROD ne touche ni « Produits », ni « PROD-2 ».
       Échoue   : fichier absent, colonnes introuvables, genre inconnu, ancien nom en double, accents abîmés par un
                  tableur. Rien n'est importé.
    #>
    param([AllowEmptyString()][string]$Chemin)
    $r = [pscustomobject]@{
        Comptes = @{}
        Textes = @()
        Motif = $null
        Changes = (New-Object System.Collections.Generic.List[object])
    }
    if (-not $Chemin) { return $r }
    if (-not (Test-Path -LiteralPath $Chemin)) { throw ('Fichier de correspondances introuvable : {0}' -f $Chemin) }
    Test-ColonnesCorrespondances $Chemin
    $textes = @{}
    foreach ($x in @(Import-Csv -LiteralPath $Chemin -Delimiter ';' -Encoding UTF8)) {
        $genre = [string]$x.Genre
        $ancien = [string]$x.Ancien
        $nouveau = [string]$x.Nouveau
        if (-not $genre -and -not $ancien) { continue }
        if ('compte', 'texte' -notcontains $genre) {
            throw (
                ('{0} : genre inconnu, « {1} ». Il faut « compte » ou « texte », ' +
                    'et des points-virgules entre les colonnes.') -f
                    $Chemin, $genre
            )
        }
        if (($ancien + $nouveau).Contains([string][char]0xFFFD)) {
            throw ('{0} : des accents sont abîmés. L''enregistrer en « CSV UTF-8 ».' -f $Chemin)
        }
        if (-not $nouveau) { continue }
        if (-not $ancien) { throw ('{0} : une ligne n''a pas d''ancien nom.' -f $Chemin) }
        if ($genre -eq 'compte') {
            if ($r.Comptes.ContainsKey($ancien)) { throw ('{0} : « {1} » y est deux fois.' -f $Chemin, $ancien) }
            $r.Comptes[$ancien] = $nouveau
        }
        else {
            if ($textes.ContainsKey($ancien)) { throw ('{0} : « {1} » y est deux fois.' -f $Chemin, $ancien) }
            $textes[$ancien] = $nouveau
        }
    }
    # Du plus long au plus court : « D:\Sauvegardes\ » avant « D:\ ». Un seul motif pour toutes les lignes : ce qui vient d'être
    # remplacé n'est jamais relu. Un nom ne compte qu'entier : PROD ne touche ni « Produits », ni « PROD-2 ».
    $r.Textes = @(
        $textes.Keys |
            Sort-Object @{ E = { $_.Length }; Descending = $true }, { $_ } |
            ForEach-Object { [pscustomobject]@{ Ancien = $_; Nouveau = $textes[$_]; Etapes = 0 } }
    )
    if ($r.Textes.Count) {
        $n = 0
        $parties = foreach ($x in $r.Textes) {
            $a = [regex]::Escape($x.Ancien)
            if ([string]$x.Ancien[0] -match '[\w-]') { $a = '(?<![\w-])' + $a }
            if ([string]$x.Ancien[-1] -match '[\w-]') { $a += '(?![\w-])' }
            '(?<m{0}>{1})' -f $n, $a
            $n++
        }
        $r.Motif = New-Object System.Text.RegularExpressions.Regex (
            ($parties -join '|'),
            ([System.Text.RegularExpressions.RegexOptions]'IgnoreCase, CultureInvariant'),
            ([timespan]::FromSeconds(20))
        )
    }
    return $r
}

function Test-ColonnesCorrespondances {
    <#
       Vérifie que la première ligne nomme bien les colonnes Genre, Ancien et Nouveau, séparées par des points-virgules.
       Pourquoi : un tableur réglé en anglais enregistre avec des virgules. Le fichier était alors ignoré en entier, sans un mot, et
                  l'ancien nom du serveur restait dans les commandes (3e relecture, R11).
    #>
    param([string]$Chemin)
    $premiere = [string](@([System.IO.File]::ReadAllLines($Chemin, [System.Text.Encoding]::UTF8))[0])
    $colonnes = @($premiere.TrimStart([char]0xFEFF) -split ';' | ForEach-Object { $_.Trim().Trim('"') })
    if (-not @('Genre', 'Ancien', 'Nouveau' | Where-Object { $colonnes -notcontains $_ }).Count) { return }
    throw (
        ('{0} : la première ligne doit être « Genre;Ancien;Nouveau;Emplois », avec des points-virgules. Un tableur l''a sans doute ' +
            'enregistré avec des virgules ou des tabulations : le corriger dans le Bloc-notes, ou l''enregistrer en CSV à ' +
            'points-virgules. Rien n''a été changé.') -f $Chemin
    )
}

function Convert-Texte {
    <#
       Applique les lignes « texte » en une passe et rend le texte final.
       -Etape   : note l'avant et l'après pour l'écran, et compte l'étape pour chaque ligne qui a servi.
    #>
    param([AllowNull()][string]$Texte, $C, [string]$Etape = '')
    $t = [string]$Texte
    if (-not $t -or -not $C.Motif) { return $t }
    $vues = @{}
    $neuf = $C.Motif.Replace(
        $t,
        [System.Text.RegularExpressions.MatchEvaluator] {
            param($m)
            for ($k = 0; $k -lt $C.Textes.Count; $k++) {
                if ($m.Groups['m' + $k].Success) {
                    $vues[$k] = $true
                    return $C.Textes[$k].Nouveau
                }
            }
            return $m.Value
        }
    )
    if ($Etape -and $neuf -cne $t) {
        foreach ($k in $vues.Keys) { $C.Textes[$k].Etapes++ }
        $m = $C.Motif.Match($t)
        $d = [Math]::Max(0, $m.Index - 25)
        $avant = $t.Substring($d, [Math]::Min($t.Length - $d, 90))
        $apres = $neuf.Substring($d, [Math]::Min($neuf.Length - $d, 90))
        $C.Changes.Add([pscustomobject]@{
            Etape = $Etape
            Avant = $avant
            Apres = $apres
            Fois = $C.Motif.Matches($t).Count
        })
    }
    return $neuf
}

function Read-EtapesLot {
    <#
       Rend la commande et les paramètres de chaque étape, relus dans le lot T-SQL d'un travail.
       Pourquoi : l'inventaire ne garde que l'empreinte des commandes. Aucun littéral produit par Get-Morceaux ne
                  contient de fin de ligne : un début de ligne est donc toujours hors d'un texte.
    #>
    param([Parameter(Mandatory = $true)][string]$Lot)
    $lit = "(?:N'(?:[^']|'')*'|NCHAR\(\d+\))"
    $valeurs = @{}
    $lire = {
        param([string]$S)
        $b = New-Object System.Text.StringBuilder
        foreach ($m in [regex]::Matches($S, "N'((?:[^']|'')*)'|NCHAR\((\d+)\)")) {
            if ($m.Groups[2].Success) { [void]$b.Append([char][int]$m.Groups[2].Value) }
            else { [void]$b.Append($m.Groups[1].Value.Replace("''", "'")) }
        }
        return $b.ToString()
    }
    foreach ($m in [regex]::Matches(
            $Lot,
            "(?m)^(?:DECLARE (@t\d+) [\w()]+ = (N'(?:[^']|'')*');|SET (@t\d+) = \3((?:\s*\+ $lit)*)\s*;)"
        )) {
        if ($m.Groups[1].Success) { $valeurs[$m.Groups[1].Value] = & $lire $m.Groups[2].Value }
        else { $valeurs[$m.Groups[3].Value] = [string]$valeurs[$m.Groups[3].Value] + (& $lire $m.Groups[4].Value) }
    }
    $etapes = @{}
    foreach ($x in [regex]::Matches($Lot, '(?m)^EXEC dbo\.sp_add_jobstep (.*);\r?$')) {
        $p = @{}
        foreach ($m in [regex]::Matches(
                $x.Groups[1].Value,
                "\G(?:, )?(@\w+) = (N'(?:[^']|'')*'(?: \+ N'(?:[^']|'')*')*|[^,']+)"
            )) {
            $v = $m.Groups[2].Value.Trim()
            $p[$m.Groups[1].Value] = $(
                if ($v -eq 'NULL') { $null }
                elseif ($v.StartsWith('@t')) { $valeurs[$v] }
                elseif ($v.StartsWith("N'")) { & $lire $v }
                else { $v }
            )
        }
        $etapes[[string]$p['@step_id']] = $p
    }
    return $etapes
}

function Convert-Reference {
    <#
       Applique CORRESPONDANCES.csv à l'inventaire de référence : l'import et la comparaison attendent alors ce qui
       a été demandé, et non ce qu'il y avait sur l'ancien serveur.
       Écrit    : dans $C.Commandes, le texte final de chaque étape changée, que l'import donnera aux lots.
    #>
    param([Parameter(Mandatory = $true)]$Export, [Parameter(Mandatory = $true)]$C, [string]$NomSa = 'sa')
    if ($C.Comptes.Count) {
        foreach ($e in $Export.Elements) {
            foreach ($k in 'propriétaire', 'login', 'identité') {
                if ('travail', 'horaire', 'paquet SSIS', 'utilisateur de msdb', 'credential' -notcontains $e.Type -or
                    -not $e.Proprietes.ContainsKey($k)) { continue }
                $v = [string]$e.Proprietes[$k] -replace '^\(inconnu\) ', 'SID '
                if ($C.Comptes.ContainsKey($v)) {
                    $e.Proprietes[$k] = $(if ($C.Comptes[$v] -eq $NomSa) { '(sa)' } else { $C.Comptes[$v] })
                }
            }
            if ($e.Type -eq 'accès au proxy' -and
                $e.Cles[1] -eq '@login_name' -and
                $C.Comptes.ContainsKey([string]$e.Cles[2])) {
                $e.Cles[2] = $C.Comptes[[string]$e.Cles[2]]
                $e.Nom = '{0} / {1}' -f $e.Cles[0], $e.Cles[2]
            }
            foreach ($b in $e.Besoins) {
                if ('login', 'compte Windows' -contains $b.Genre -and $C.Comptes.ContainsKey($b.Nom)) {
                    $b.Nom = $C.Comptes[$b.Nom]
                }
            }
        }
    }
    if ($C.Textes.Count) {
        $lots = Get-LotsVerifies $Export
        # « Purge » et « PURGE » sont deux travaux sur un serveur sensible à la casse.
        $etapes = New-Object 'System.Collections.Generic.Dictionary[string,object]' ([System.StringComparer]::Ordinal)
        foreach ($e in $Export.Elements) {
            if ($e.Type -eq 'travail' -and $lots.ContainsKey($e.Numero)) {
                $etapes[$e.Nom] = Read-EtapesLot (Read-LotVerifie -Export $Export -Numero $e.Numero)
            }
            foreach ($k in 'chemins', 'serveurs') {
                if ($e.Origine.ContainsKey($k)) {
                    $e.Origine[$k] = @($e.Origine[$k] | ForEach-Object { Convert-Texte $_ $C })
                }
            }
        }
        # Le texte final de chaque étape, tel que le lot le prendra : ancien texte exact -> nouveau texte.
        $C |
            Add-Member -NotePropertyName 'Commandes' -NotePropertyValue (
                New-Object 'System.Collections.Generic.Dictionary[string,string]' ([System.StringComparer]::Ordinal)
            ) -Force
        foreach ($e in $Export.Elements) {
            if ($e.Type -ne 'étape' -or -not $etapes.ContainsKey($e.Parent)) { continue }
            $p = $etapes[$e.Parent][[string]$e.Cles[1]]
            if (-not $p) { continue }
            foreach ($x in @(@('@command', 'commande'), @('@output_file_name', 'sortie'), @('@server', 'serveur'))) {
                $ancien = [string]$p[$x[0]]
                if (-not $ancien -or $ancien -eq '@moi') { continue }
                $neuf = Convert-Texte $ancien $C ('{0}, {1}' -f $e.Nom, $x[1])
                if ($neuf -ceq $ancien) { continue }
                $C.Commandes[$ancien] = $neuf
                $e.Proprietes[$x[1]] = $(
                    if ($x[1] -eq 'commande') { Get-ResumeCommande $neuf ([string]$e.Proprietes['sous-système']) }
                    else { $neuf }
                )
            }
        }
    }
}
#endregion 32-Correspondances

#region 33-Etat
<#
    33-Etat.ps1 : Ce que ce script a créé sur la cible.

    Le fichier import_<serveur>.etat, dans le dossier de l'export : une ligne avant et après chaque élément. Sans lui, ni
    reprise après une coupure, ni retour en arrière.

    Une ligne « cible » dit de quelle msdb il parle, par son identifiant. Un serveur renommé à la bascule retrouve ainsi son
    journal ; un serveur réinstallé sous le même nom ne croit pas celui d'avant (3e relecture, R1).

    Ce fichier n'a pas d'empreinte, car il change à chaque import. Il est donc réservé aux administrateurs dès sa création, et
    -Annuler comme -Reactiver refusent un journal qu'un autre peut écrire (audit de sécurité, AUD-7).

    Les lignes : cible ; début, fait, vu, échec, retiré, réactivé (un élément) ; réglage, réglé, remis (un réglage) ; secret ;
    copie (l'ancienne msdb restaurée à côté) ; prouvé ; annulé. Chacune porte le lancement du script qui l'a écrite :
    34-Preuves.ps1 dit s'il s'est bien déroulé dans cette msdb-ci.

    Chargé par 00-Charger.ps1. Ce fichier ne fait rien seul.
#>

$script:FichierEtat = ''
$script:EtatVerifie = $false
# La cible dont on tient le journal, telle que Get-InfosServeur la rend, et la connexion qui permet de l'interroger.
$script:CibleEtat = $null
$script:ConnexionEtat = $null
# Ce lancement du script.
$script:Passage = [guid]::NewGuid().ToString('N').Substring(0, 8)

function Get-CibleNotee {
    <#
       Rend le serveur et l'identifiant de msdb que porte un journal d'état ; vides s'il n'en porte pas, ou s'il manque.
       Pourquoi : la lecture s'arrête à la ligne trouvée, et le fichier est refermé aussitôt. Resté ouvert, il ne s'écrirait plus.
    #>
    param([string]$Fichier)
    $r = [pscustomobject]@{ Serveur = ''; Identifiant = '' }
    if (-not [System.IO.File]::Exists($Fichier)) { return $r }
    $f = New-Object System.IO.FileStream ($Fichier, 'Open', 'Read', 'ReadWrite')
    try {
        $l = New-Object System.IO.StreamReader ($f, [System.Text.Encoding]::UTF8)
        while ($null -ne ($x = $l.ReadLine())) {
            if (-not $x.Contains('"action":"cible"')) { continue }
            try { $j = Read-Json $x } catch { continue }
            $r.Serveur = [string]$j['serveur']
            $r.Identifiant = [string]$j['identifiant']
            break
        }
    }
    finally { $f.Dispose() }
    return $r
}

function Find-FichierEtat {
    <#
       Rend le chemin du journal d'état d'une cible dans un dossier d'export, qu'il existe déjà ou non.
       Un journal qui porte ce nom de serveur mais un autre identifiant de msdb est suivi si ses travaux sont ici : l'identifiant
       change aussi avec ALTER DATABASE msdb SET NEW_BROKER, remède courant d'une messagerie en panne (relecture 1.2, T22).
       Pourquoi : cherché d'abord par l'identifiant de la msdb, quel que soit le nom du fichier. Tenu sous un autre nom de serveur, il
                  n'est suivi que si ce serveur a été renommé, et non cloné du même modèle (Test-JournalDIci). Le nom du serveur seul
                  ne sert que s'il n'y en a pas. S'il est pris par une autre msdb, un second fichier est ouvert à côté, sans toucher
                  au premier.
    #>
    param([string]$Dossier, $Infos)
    $nom = 'import_' + (Get-NomDossierSur $Infos.serveur)
    $id = [string]$Infos.identifiant
    $attendu = Join-Path $Dossier ($nom + '.etat')
    if (-not $id) { return $attendu }
    $siens = @(Get-JournauxDeMemeMsdb $Dossier $id)
    foreach ($x in $siens) { if ($x.Serveur -eq [string]$Infos.serveur) { return $x.Fichier } }
    foreach ($x in $siens) { if (Test-JournalDIci $x.Fichier) { return $x.Fichier } }
    if (-not (Get-CibleNotee $attendu).Identifiant -or (Test-JournalDIci $attendu -Certain)) { return $attendu }
    return (Join-Path $Dossier ('{0}_{1}.etat' -f $nom, $id.Substring(0, 8)))
}

function Get-JournauxDeMemeMsdb {
    <#
       Rend les journaux d'état d'un dossier qui portent cet identifiant de msdb : Fichier, et Serveur, le nom qu'il avait alors.
       Un nom de fichier que ce script n'écrirait pas est ignoré : il n'est pas de lui.
    #>
    param([string]$Dossier, [string]$Identifiant)
    foreach ($f in @(
            Get-ChildItem -LiteralPath $Dossier -Filter 'import_*.etat' -File -ErrorAction SilentlyContinue |
                Where-Object { $_.Name -match '^import_[\w.-]+\.etat$' } | Sort-Object Name
        )) {
        $note = Get-CibleNotee $f.FullName
        if ($note.Identifiant -ne $Identifiant) { continue }
        [pscustomobject]@{ Fichier = $f.FullName; Serveur = $note.Serveur }
    }
}

function Set-FichierEtat {
    <#
       Choisit le journal d'état de cette cible pour toute la suite, et dit s'il est retrouvé sous un autre nom de serveur, ou si
       celui de ce nom parle d'une autre msdb, ou celui d'un clone.
       -Connexion : pour reconnaître les travaux de l'import (34-Preuves.ps1). Sans elle, rien n'est prouvé.
    #>
    param([string]$Dossier, $Infos, $Connexion = $null)
    $script:CibleEtat = $Infos
    $script:ConnexionEtat = $Connexion
    $script:Preuves = @{}
    $script:EtatVerifie = $false
    $script:FichierEtat = Find-FichierEtat $Dossier $Infos
    $note = Get-CibleNotee $script:FichierEtat
    if ($note.Serveur -and $note.Serveur -ne [string]$Infos.serveur) {
        Write-Ligne (
            'Ce serveur s''appelait {0} lors de l''import : son journal est retrouvé, et suivi.' -f (ConvertTo-Affichage $note.Serveur)
        )
    }
    $memeNom = Join-Path $Dossier ('import_{0}.etat' -f (Get-NomDossierSur $Infos.serveur))
    if ($memeNom -ne $script:FichierEtat -and (Get-CibleNotee $memeNom).Identifiant) {
        Write-Ligne (
            ('ATTENTION : {0} parle d''une autre msdb, sur un serveur du même nom : réinstallé, ou msdb restaurée depuis. Il n''est ' +
                'pas suivi.') -f (Split-Path -Leaf $memeNom)
        )
    }
    if (-not [string]$Infos.identifiant) { return }
    foreach ($x in @(Get-JournauxDeMemeMsdb $Dossier ([string]$Infos.identifiant))) {
        if ($x.Fichier -eq $script:FichierEtat -or -not @(Read-Etat $x.Fichier).Count) { continue }
        Write-Ligne (
            ('ATTENTION : {0} a été tenu sur « {1} », et aucun des travaux qu''il a créés n''est ici : c''est un autre serveur, tiré du même ' +
                'modèle. Il n''est pas suivi.') -f (Split-Path -Leaf $x.Fichier), (ConvertTo-Affichage $x.Serveur)
        )
    }
}

function Add-LigneEtat {
    <#
       Écrit une ligne au bout du journal d'état. La toute première dit d'abord de quelle msdb il parle.
       Pourquoi : si une panne a coupé net la dernière ligne, sa fin de ligne est d'abord remise. Sans cela, la suivante s'y
                  collerait et serait perdue (relecture, D17). Et chaque ligne est écrite jusqu'au disque avant de continuer :
                  SQL Server fait de même, une panne de courant ne doit pas laisser un élément que le journal ignore.
       Échoue   : disque plein, dossier devenu inaccessible.
    #>
    param([System.Collections.Specialized.OrderedDictionary]$Ligne)
    if (-not $script:EtatVerifie) {
        $script:EtatVerifie = $true
        New-FichierReserve $script:FichierEtat
        if ([System.IO.File]::Exists($script:FichierEtat)) {
            $f = [System.IO.File]::Open($script:FichierEtat, 'Open', 'Read', 'ReadWrite')
            try {
                $dernier = 10
                if ($f.Length) {
                    [void]$f.Seek(-1, 'End')
                    $dernier = $f.ReadByte()
                }
            }
            finally { $f.Dispose() }
            if ($dernier -ne 10) { [System.IO.File]::AppendAllText($script:FichierEtat, "`r`n") }
        }
        if ($script:CibleEtat -and -not (Get-CibleNotee $script:FichierEtat).Identifiant) {
            Add-LigneEtat ([ordered]@{
                    quand = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ss.fff')
                    action = 'cible'
                    numero = 0
                    serveur = [string]$script:CibleEtat.serveur
                    identifiant = [string]$script:CibleEtat.identifiant
                })
        }
    }
    $octets = $script:Utf8Bom.GetBytes((ConvertTo-Json -InputObject $Ligne -Compress -Depth 5) + "`r`n")
    $f = New-Object System.IO.FileStream (
        $script:FichierEtat, [System.IO.FileMode]::Append, [System.IO.FileAccess]::Write, [System.IO.FileShare]::Read, 4096,
        [System.IO.FileOptions]::WriteThrough
    )
    try {
        if ($f.Position -eq 0) {
            $marque = $script:Utf8Bom.GetPreamble()
            $f.Write($marque, 0, $marque.Length)
        }
        $f.Write($octets, 0, $octets.Length)
        $f.Flush($true)
    }
    finally { $f.Dispose() }
}

function Add-Etat {
    <#
       Note une étape d'un élément dans le journal d'état.
       Pourquoi : écrite AVANT et après chaque élément. C'est elle qui permet la reprise après une coupure et le retour en
                  arrière.
       Échoue   : disque plein, dossier devenu inaccessible. L'import s'arrête alors avant de créer l'élément suivant.
    #>
    param([string]$Action, [int]$Numero, [hashtable]$Plus = @{})
    $o = [ordered]@{
        quand = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ss.fff')
        action = $Action
        numero = $Numero
        passage = $script:Passage
    }
    foreach ($k in $Plus.Keys) { $o[$k] = $Plus[$k] }
    Add-LigneEtat $o
}

function Read-Etat {
    <#
       Rend les lignes du journal d'état depuis le dernier retour en arrière complet, sans la ligne « cible », chacune avec sa
       « preuve » (34-Preuves.ps1). Une dernière ligne coupée net est ignorée.
       -Fichier : un autre journal que celui de ce dossier.
    #>
    param([string]$Fichier = $script:FichierEtat)
    if (-not $Fichier -or -not (Test-Path -LiteralPath $Fichier)) { return }
    $l = New-Object System.Collections.Generic.List[object]
    foreach ($x in [System.IO.File]::ReadAllLines($Fichier, [System.Text.Encoding]::UTF8)) {
        $x = $x.TrimStart([char]0xFEFF)
        if (-not $x.Trim()) { continue }
        try { $j = Read-Json $x } catch { continue }
        if ($j['action'] -eq 'cible') { continue }
        if ($j['action'] -eq 'annulé') {
            $l.Clear()
            continue
        }
        $l.Add($j)
    }
    Add-Preuves $Fichier $l
    $l
}

function Test-JournalSur {
    <#
       Refuse de suivre un journal d'état qu'un autre qu'un administrateur a créé ou peut modifier.
       Pourquoi : -Annuler retire et remet ce que ce fichier dit. Falsifié, il ferait retirer un proxy qui existait avant l'import
                  (audit de sécurité, AUD-7).
       Échoue   : avec les commandes qui le réparent, une fois son contenu relu. « /reset » d'abord : sans lui, le droit donné en propre
                  à un compte resterait (relecture 1.2, T3).
    #>
    if (-not $script:FichierEtat -or -not (Test-Path -LiteralPath $script:FichierEtat)) { return }
    $quoi = Get-DefautConfiance $script:FichierEtat
    if (-not $quoi) { return }
    throw (
        ('le journal de l''import, {0}, ne peut pas être suivi : {1}. Rien n''a été changé. Si ce fichier est bien le vôtre, le ' +
            'réserver aux administrateurs, puis relancer. Trois commandes, dans l''ordre : icacls {2} /setowner *S-1-5-32-544 ; ' +
            'icacls {2} /reset ; icacls {2} /inheritance:r /grant:r *S-1-5-32-544:F *S-1-5-18:F. Sur un partage qui ne l''accepte ' +
            'pas : copier tout ce dossier sur un disque de ce serveur, dans un dossier réservé aux administrateurs.') -f
            $script:FichierEtat, $quoi, (ConvertTo-Argument $script:FichierEtat)
    )
}

function Show-JournalFragile {
    <#
       Prévient, avant d'importer, que -Annuler et -Reactiver refuseront ce journal : un autre qu'un administrateur peut l'écrire.
       Pourquoi : le dire le jour de la bascule serait trop tard (partage, ou disque dont les droits ne se réduisent pas).
    #>
    if (-not (Test-Path -LiteralPath $script:FichierEtat)) { return }
    $quoi = Get-DefautConfiance $script:FichierEtat
    if (-not $quoi) { return }
    Write-Ligne (
        ('ATTENTION : le journal de cet import, {0}, ne se laisse pas réserver aux administrateurs ({1}). -Annuler et -Reactiver le ' +
            'refuseront. Mieux vaut copier ce dossier sur un disque de ce serveur, puis importer de là.') -f $script:FichierEtat, $quoi
    )
}

function Get-DossiersVoisins {
    <#
       Rend les dossiers rangés à côté de celui-ci, lui compris. Seulement lui, si le dossier parent est illisible, ou s'il n'y en
       a pas : export posé à la racine d'un disque ou d'un partage (3e relecture, R20).
    #>
    param([string]$Dossier)
    $parent = ''
    try { $parent = [string](Split-Path -Parent $Dossier) } catch { $parent = '' }
    $r = @()
    if ($parent) {
        $r = @(
            Get-ChildItem -LiteralPath $parent -Directory -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName }
        )
    }
    return @($r + $Dossier | Select-Object -Unique)
}

function Get-JournauxVoisins {
    <#
       Rend les journaux d'état de cette cible, dans ce dossier ET dans les autres exports DU MÊME ancien serveur rangés à côté :
       Dossier et Fichier.
       Pourquoi : l'export d'un autre serveur, rangé là aussi, ne compte pas : son travail « Purge » n'est pas le nôtre
                  (2e relecture, N2). Deux anciens serveurs tirés du même modèle ont le même identifiant de msdb : leur nom compte
                  donc aussi (relecture 1.2). Un journal qu'un autre peut écrire est écarté : Show-JournauxIgnores le dit.
       -Ignores : rend au contraire ceux qui sont écartés pour cette dernière raison, avec elle (Raison).
    #>
    param($Export, [switch]$Ignores)
    if (-not $Export.Source) { return }
    $moi = Get-CleServeur $Export.Source['identifiant'] $Export.Source['serveur']
    foreach ($d in @(Get-DossiersVoisins $Export.Dossier)) {
        $ici = $d -eq $Export.Dossier
        $f = $(
            if ($script:CibleEtat) { Find-FichierEtat $d $script:CibleEtat }
            else { Join-Path $d (Split-Path -Leaf $script:FichierEtat) }
        )
        if (-not (Test-Path -LiteralPath $f)) { continue }
        if (-not $ici -and (Get-SourceVoisine $d) -ne $moi) { continue }
        $quoi = $(if ($ici) { '' } else { Get-DefautConfiance $f })
        if ([bool]$quoi -ne [bool]$Ignores) { continue }
        [pscustomobject]@{ Dossier = $d; Fichier = $f; Raison = $quoi }
    }
}

function Show-JournauxIgnores {
    <# Dit quels journaux d'état rangés à côté ne sont pas suivis, parce qu'un autre qu'un administrateur peut les écrire. #>
    param($Export)
    foreach ($x in @(Get-JournauxVoisins $Export -Ignores)) {
        Write-Ligne ('ATTENTION : {0} n''est pas suivi : {1}.' -f $x.Fichier, $x.Raison)
    }
}

function Read-EtatsVoisins {
    <#
       Rend ce que ce script a créé sur cette cible et qui n'a pas été retiré depuis, d'après tous les journaux voisins :
       « genre|nom » -> Dossier, Definition notée à la création, et Identites données par SQL Server.
       Pourquoi : le jour de la bascule, on importe souvent un export plus récent que celui du premier essai. Sans cela,
                  -Reactiver ne reconnaîtrait plus les travaux créés depuis le premier. Les noms sont comparés lettre pour lettre.
       Écarté   : ce qu'a noté un lancement dont plus rien n'est ici, sur un serveur revenu en arrière ou cloné (34-Preuves.ps1).
    #>
    param($Export)
    $r = New-Object 'System.Collections.Generic.Dictionary[string,object]' ([System.StringComparer]::Ordinal)
    foreach ($j in @(Get-JournauxVoisins $Export)) {
        foreach ($x in @(Read-Etat $j.Fichier)) {
            $cle = [string]$x['type'] + '|' + [string]$x['nom']
            if ($x['action'] -eq 'retiré') { [void]$r.Remove($cle) }
            if ($x['action'] -ne 'fait' -or $x['preuve'] -eq 'non') { continue }
            $siennes = @($(if ($r.ContainsKey($cle)) { $r[$cle].Identites }) | Where-Object { $_ }) + [string]$x['identite']
            $r[$cle] = [pscustomobject]@{ Dossier = $j.Dossier; Definition = [string]$x['definition']; Identites = $siennes }
        }
    }
    return $r
}

function Read-CredentialsCrees {
    <#
       Rend « credential|nom » de chaque credential que l'import a créé un jour sur ce serveur et n'a pas retiré, même si les travaux du
       même import ont disparu.
       Pourquoi : un credential est rangé dans master. Une msdb restaurée ne l'emporte pas : il est resté, sans son mot de passe s'il n'a
                  jamais été saisi (relecture 1.4, B).
    #>
    param($Export)
    $r = @{}
    foreach ($j in @(Get-JournauxVoisins $Export)) {
        foreach ($x in @(Read-Etat $j.Fichier)) {
            if ($x['type'] -ne 'credential') { continue }
            $cle = 'credential|' + [string]$x['nom']
            if ($x['action'] -eq 'fait') { $r[$cle] = $true } elseif ($x['action'] -eq 'retiré') { $r.Remove($cle) }
        }
    }
    return @($r.Keys)
}

function Read-DebutsSansSuite {
    <#
       Rend l'ensemble « genre|nom » des éléments restés à « début » dans le journal de ce dossier ou d'un voisin : une coupure est
       passée par là.
       Pourquoi : SQL Server a pu créer l'élément juste avant. Un second export importé ensuite doit aussi le reconnaître, sans quoi
                  -Reactiver le croirait à l'administrateur (relecture 1.2, T12). Après un « échec », l'élément n'est pas à nous.
    #>
    param($Export)
    $r = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
    foreach ($j in @(Get-JournauxVoisins $Export)) {
        $restent = @{}
        foreach ($x in @(Read-Etat $j.Fichier)) {
            $n = [string]$x['numero']
            if ($x['action'] -eq 'début' -and $x['preuve'] -ne 'non') { $restent[$n] = [string]$x['type'] + '|' + [string]$x['nom'] }
            elseif ('fait', 'échec', 'retiré' -contains $x['action']) { $restent.Remove($n) }
        }
        foreach ($cle in $restent.Values) { [void]$r.Add($cle) }
    }
    return , $r
}

function Read-ReglagesPoses {
    <#
       Rend les réglages que ce script a posés sur cette cible et pas remis depuis, avec la valeur posée : « genre|nom » -> valeurs.
       Pourquoi : si un réglage n'a plus la valeur que l'import a posée, quelqu'un l'a changé depuis. Ce choix est à lui : ni
                  l'import relancé, ni le retour en arrière n'y touchent (3e relecture, R5).
       Écarté   : ce qu'a posé un lancement dont plus rien n'est ici. Le serveur est revenu en arrière, le réglage est à reposer
                  (relecture 1.2, T9).
    #>
    param($Export)
    $r = @{}
    $quand = @{}
    foreach ($j in @(Get-JournauxVoisins $Export)) {
        foreach ($x in @(Read-Etat $j.Fichier)) {
            $cle = [string]$x['type'] + '|' + [string]$x['nom']
            if ('réglé', 'remis' -notcontains $x['action'] -or [string]$quand[$cle] -gt [string]$x['quand']) { continue }
            if ($x['preuve'] -eq 'non') { continue }
            $quand[$cle] = [string]$x['quand']
            if ($x['action'] -eq 'remis') { $r.Remove($cle) } else { $r[$cle] = $x['apres'] }
        }
    }
    return $r
}

function Read-SecretsNotes {
    <#
       Rend l'ensemble « genre|nom » des mots de passe dont la saisie a été notée, dans ce dossier et dans les voisins qui portent
       un import. Un élément retiré, ou créé de nouveau depuis, a perdu le sien (relecture 1.2, T7).
    #>
    param($Export)
    $lignes = @(
        foreach ($j in @(Get-JournauxVoisins $Export)) {
            $etat = @(Read-Etat $j.Fichier)
            if ($j.Dossier -ne $Export.Dossier -and -not @($etat | Where-Object { $_['action'] -eq 'fait' }).Count) { continue }
            foreach ($x in $etat) {
                if ('secret', 'retiré' -contains $x['action'] -or ($x['action'] -eq 'fait' -and -not $x['reprise'])) {
                    [pscustomobject]@{
                        Quand = [string]$x['quand']
                        Cle = [string]$x['type'] + '|' + [string]$x['nom']
                        Saisi = $x['action'] -eq 'secret'
                    }
                }
            }
        }
    )
    $r = @{}
    foreach ($x in @($lignes | Sort-Object Quand)) {
        if ($x.Saisi) { $r[$x.Cle] = $true } else { $r.Remove($x.Cle) }
    }
    return $r
}

function Read-Reactives {
    <#
       Rend ce que -Reactiver a déjà rallumé sur cette cible : « genre|nom » -> Quand, et Modifie, la date que SQL Server a donnée
       au travail à ce moment. Retiré ou créé de nouveau depuis, un élément n'y est plus.
       Pourquoi : coupé de nouveau ensuite, c'est l'administrateur qui l'a voulu. Relancer -Reactiver ne doit pas le rallumer
                  (relecture 1.2, T4).
    #>
    param($Export)
    $lignes = @(foreach ($j in @(Get-JournauxVoisins $Export)) { Read-Etat $j.Fichier })
    $r = New-Object 'System.Collections.Generic.Dictionary[string,object]' ([System.StringComparer]::Ordinal)
    foreach ($x in @($lignes | Sort-Object { [string]$_['quand'] })) {
        $cle = [string]$x['type'] + '|' + [string]$x['nom']
        if ($x['action'] -eq 'réactivé' -and $x['preuve'] -ne 'non') {
            $r[$cle] = [pscustomobject]@{ Quand = [string]$x['quand']; Modifie = [string]$x['modifie'] }
        }
        elseif ($x['action'] -eq 'retiré' -or ($x['action'] -eq 'fait' -and -not $x['reprise'])) { [void]$r.Remove($cle) }
    }
    return $r
}

function Get-AutresImports {
    <#
       Rend les autres dossiers d'export dont un import est encore en place sur cette cible : Dossier, Quand (sa dernière ligne), et
       Reglages, les noms de ceux qu'il a posés et pas remis.
       Pourquoi : importer un second export laisse en place ce que le premier a créé. -Annuler ne défait que le sien, et doit le
                  dire (3e relecture, R2).
    #>
    param($Export)
    foreach ($j in @(Get-JournauxVoisins $Export)) {
        if ($j.Dossier -eq $Export.Dossier) { continue }
        $restent = @{}
        $quand = ''
        foreach ($x in @(Read-Etat $j.Fichier)) {
            $n = [string]$x['numero']
            if ($x['preuve'] -eq 'non') { continue }
            if ('fait', 'réglage' -contains $x['action']) {
                $restent[$n] = $(if ($x['action'] -eq 'réglage') { [string]$x['type'] + '|' + [string]$x['nom'] } else { '' })
                $quand = [string]$x['quand']
            }
            elseif ('retiré', 'remis' -contains $x['action']) { $restent.Remove($n) }
        }
        if (-not $restent.Count) { continue }
        [pscustomobject]@{ Dossier = $j.Dossier; Quand = $quand; Reglages = @($restent.Values | Where-Object { $_ }) }
    }
}
#endregion 33-Etat

#region 34-Preuves
<#
    34-Preuves.ps1 : reconnaître ce qui vient de l'import, et ce qui est à l'administrateur.

    Le journal d'état dit « j'ai créé l'opérateur n° 1 ». Mais ces petits numéros resservent : une machine remise à un instantané, une
    msdb restaurée ou un serveur cloné repartent d'avant, et le n° 1 y est peut-être l'opérateur d'un autre. Seul l'identifiant d'un
    travail est unique au monde. Un travail créé par un lancement et encore là prouve donc tout ce que ce lancement a noté. S'il en a
    créé et qu'aucun n'est là, rien de ce qu'il a noté n'est sûr (relecture 1.2, T1 et T9).

    Chaque ligne du journal reçoit ainsi une « preuve » : oui, non, ou rien quand ce lancement n'a créé aucun travail.

    Chargé par 00-Charger.ps1. Ce fichier ne fait rien seul.
#>

$script:MotifGuid = '^[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}$'

# « journal|lancement » -> 'oui', 'non' ou ''. Gardé jusqu'à la fin : pendant un retour en arrière, les travaux partent un à un.
$script:Preuves = @{}

# Genres dont l'identifiant est unique au monde : lui seul suffit.
$script:IdentifiantsUniques = @('travail', 'horaire')

function Add-Preuves {
    <#
       Ajoute à chaque ligne d'un journal d'état sa « preuve » : « oui », « non » ou « ».
       Lit      : dbo.sysjobs sur la cible, une fois par lancement noté dans le journal.
       Pourquoi : un travail que -Annuler a déjà retiré ne dément rien. Le lancement où il était encore là a été noté « prouvé ».
    #>
    param([string]$Fichier, $Lignes)
    $travaux = @{}
    $prouves = @{}
    foreach ($x in $Lignes) {
        $p = [string]$x['passage']
        if (-not $travaux.ContainsKey($p)) { $travaux[$p] = @{} }
        if ($x['action'] -eq 'prouvé') { foreach ($q in @($x['passages'])) { $prouves[[string]$q] = $true } }
        if ([string]$x['type'] -ne 'travail') { continue }
        $n = [string]$x['numero']
        if ($x['action'] -eq 'fait' -and [string]$x['identite'] -match $script:MotifGuid) { $travaux[$p][$n] = [string]$x['identite'] }
        elseif ($x['action'] -eq 'retiré') { foreach ($t in $travaux.Values) { $t.Remove($n) } }
    }
    foreach ($p in $travaux.Keys) {
        $cle = $Fichier + '|' + $p
        if ($script:Preuves.ContainsKey($cle)) { continue }
        $script:Preuves[$cle] = Get-Preuve $p @($travaux[$p].Values) $prouves.ContainsKey($p)
    }
    foreach ($x in $Lignes) { $x['preuve'] = $script:Preuves[$Fichier + '|' + [string]$x['passage']] }
}

function Get-Preuve {
    <#
       Rend « oui » si ce lancement s'est bien déroulé dans la msdb qui est là, « non » si aucun de ses travaux n'y est, « » si on ne
       peut pas le dire.
       Échoue   : connexion perdue. Un refus de SQL Server vaut « on ne peut pas le dire ».
    #>
    param([string]$Passage, [string[]]$Travaux = @(), [bool]$Prouve)
    if ($Passage -and $Passage -eq $script:Passage) { return 'oui' }
    if (-not $Travaux.Count) { return $(if ($Prouve) { 'oui' } else { '' }) }
    if (-not $script:ConnexionEtat) { return '' }
    $q = 'SELECT COUNT(*) FROM dbo.sysjobs AS j JOIN OPENJSON(@ids) AS x ON j.job_id = CONVERT(uniqueidentifier, x.[value]);'
    try { $n = [int](Get-Scalaire $script:ConnexionEtat $q @{ ids = (ConvertTo-Json -Compress -InputObject $Travaux) }) }
    catch {
        if (-not (Test-ConnexionVive $script:ConnexionEtat)) { throw }
        return ''
    }
    return $(if ($n -gt 0) { 'oui' } else { 'non' })
}

function Test-JournalDIci {
    <#
       Dit si un journal tenu sous un autre nom de serveur parle bien de celui-ci : renommé depuis, et non cloné du même modèle.
       Pourquoi : les deux ont le même identifiant de msdb. Un travail créé par l'import et encore là les départage. Si l'import n'a créé
                  aucun travail, rien ne le dit : c'est alors tenu pour le même serveur, le cas de loin le plus courant.
       -Certain : ne se contente pas de cela. Il faut un de ces travaux.
    #>
    param([string]$Fichier, [switch]$Certain)
    $lignes = @(Read-Etat $Fichier)
    if ($Certain) { $lignes = @($lignes | Where-Object { $_['action'] -eq 'fait' -and $_['type'] -eq 'travail' }) }
    $preuves = @($lignes | ForEach-Object { $_['preuve'] } | Select-Object -Unique)
    if (-not $preuves.Count) { return $false }
    return ($preuves -contains 'oui' -or (-not $Certain -and $preuves -notcontains 'non'))
}

# Genres dont l'état est relevé à la fin de l'import. Changé depuis, un tel élément est à vous : le retour en arrière le laisse.
$script:TypesConstates = @(
    'travail', 'alerte', 'stratégie', 'paquet SSIS', 'procédure ajoutée', 'vue ajoutée', 'fonction ajoutée', 'table ajoutée'
)

function Get-Constats {
    <#
       Rend, pour chaque élément de $script:TypesConstates d'un inventaire, l'empreinte de tout ce qui le définit, SANS son nom : ses
       réglages, et pour un travail ou une alerte ses étapes, ses horaires, qui il prévient. « genre|nom » -> empreinte.
       Pourquoi : relevée sur la cible à la fin de l'import, puis au retour en arrière. Si elle a changé, l'administrateur a adapté
                  l'élément : il ne se supprime pas (relecture 1.2, T16). Renommé seulement, il reste reconnaissable.
       Hors de cause : actif ou coupé, que -Reactiver change ; un message journalisé ou non, que la liste à refaire demande de régler.
    #>
    param([object[]]$Elements = @())
    $textes = New-Object 'System.Collections.Generic.Dictionary[string,object]' ([System.StringComparer]::Ordinal)
    foreach ($e in $Elements) {
        $nom = ''
        if ($script:TypesConstates -contains $e.Type) { $cle = $e.Type + '|' + $e.Nom }
        elseif ('étape', 'horaire du travail', 'notification' -contains $e.Type) {
            $cle = $script:GenreParent[$e.Type] + '|' + $e.Parent
            $nom = $e.Nom.Substring([math]::Min($e.Parent.Length, $e.Nom.Length))
        }
        else { continue }
        if (-not $textes.ContainsKey($cle)) { $textes[$cle] = New-Object System.Collections.Generic.List[string] }
        $p = $e.Proprietes
        $reglages = @(
            $p.Keys | Where-Object { $_ -ne 'message journalisé' } | Sort-Object |
                ForEach-Object { '{0}={1}' -f $_, (ConvertTo-Normal $_ $p[$_]) }
        ) -join "`n"
        $textes[$cle].Add($e.Type + "`n" + $nom + "`n" + $reglages)
    }
    $r = New-Object 'System.Collections.Generic.Dictionary[string,string]' ([System.StringComparer]::Ordinal)
    foreach ($cle in $textes.Keys) {
        $l = $textes[$cle].ToArray()
        [array]::Sort($l, [System.StringComparer]::Ordinal)
        $r[$cle] = Get-EmpreinteTexte ($l -join "`n`n")
    }
    return $r
}

function Add-Constats {
    <#
       Note dans le journal, à la fin de l'import, comment est chaque élément qu'il a créé et n'a pas encore décrit.
       Lit      : le dernier inventaire de la cible, déjà en mémoire.
       Écrit    : une ligne « vu » par élément dans le journal d'état.
       Pourquoi -Export : créé par un lancement coupé avant la fin, un élément a pu être adapté avant que l'import soit relancé. S'il
                  n'est plus celui de l'export, son état d'aujourd'hui est le vôtre : il est noté ainsi (relecture 1.4, C).
    #>
    param($Export = $null)
    $restent = [ordered]@{}
    foreach ($x in @(Read-Etat)) {
        $n = [string]$x['numero']
        if ($x['action'] -eq 'fait') { $restent[$n] = $x }
        elseif ('vu', 'retiré' -contains $x['action']) { $restent.Remove($n) }
    }
    if (-not $restent.Count) { return }
    $constats = Get-Constats $script:Elements.ToArray()
    $autres = $null
    $parNumero = @{}
    if ($Export -and @($restent.Values | Where-Object { [string]$_['passage'] -ne $script:Passage }).Count) {
        $autres = Get-NonConformes $Export $script:Elements.ToArray()
        foreach ($e in $Export.Elements) { $parNumero[[string]$e.Numero] = $e }
    }
    foreach ($x in @($restent.Values)) {
        $cle = [string]$x['type'] + '|' + [string]$x['nom']
        if (-not $constats.ContainsKey($cle)) { continue }
        $constat = $constats[$cle]
        $e = $parNumero[[string]$x['numero']]
        if ($e -and [string]$x['passage'] -ne $script:Passage -and (Test-NonConforme $autres $e)) { $constat = 'adapté avant la fin de l''import' }
        Add-Etat 'vu' ([int]$x['numero']) @{ type = [string]$x['type']; nom = [string]$x['nom']; constat = $constat }
    }
}

function Read-ConstatsTravaux {
    <# Relit les travaux de ce serveur, étapes et horaires compris, et rend l'empreinte de chacun : « travail|nom » -> empreinte. #>
    param($Connexion, $Infos)
    $script:AvecScripts = $false
    $script:Elements.Clear()
    $script:Points.Clear()
    $script:TextesCites = @{}
    $horaires = @(Read-Horaires $Connexion)
    Read-FamilleTravaux $Connexion $horaires $Infos
    return (Get-Constats $script:Elements.ToArray())
}

function Get-TravauxInchanges {
    <#
       Rend les travaux que l'import a créés et que personne n'a changés depuis, d'après l'empreinte notée à la fin de l'import :
       nom -> le journal où elle est, et son numéro.
       Pourquoi : la saisie d'un mot de passe va changer une de leurs étapes. L'empreinte sera notée de nouveau après, mais seulement
                  pour ceux-là : ce que vous avez adapté doit rester reconnu comme tel (Set-Changes).
    #>
    param($Connexion, $Export, $Infos)
    $notes = New-Object 'System.Collections.Generic.Dictionary[string,object]' ([System.StringComparer]::Ordinal)
    foreach ($j in @(Get-JournauxVoisins $Export)) {
        foreach ($x in @(Read-Etat $j.Fichier)) {
            if ($x['type'] -ne 'travail') { continue }
            if ($x['action'] -eq 'vu') {
                $notes[[string]$x['nom']] = [pscustomobject]@{ Fichier = $j.Fichier; Numero = [int]$x['numero']; Constat = [string]$x['constat'] }
            }
            elseif ($x['action'] -eq 'retiré') { [void]$notes.Remove([string]$x['nom']) }
        }
    }
    $r = New-Object 'System.Collections.Generic.Dictionary[string,object]' ([System.StringComparer]::Ordinal)
    if (-not $notes.Count) { return $r }
    $ici = Read-ConstatsTravaux $Connexion $Infos
    foreach ($nom in $notes.Keys) {
        $cle = 'travail|' + $nom
        if ($ici.ContainsKey($cle) -and $ici[$cle] -ceq $notes[$nom].Constat) { $r[$nom] = $notes[$nom] }
    }
    return $r
}

function Update-ConstatsTravaux {
    <#
       Note de nouveau l'empreinte des travaux dont une étape vient de recevoir son mot de passe.
       Écrit    : une ligne « vu » par travail, dans le journal où il a été noté à l'import.
       Pourquoi : sans elle, le retour en arrière croirait que vous les avez adaptés, et les laisserait en place (banc, passe k3).
       -Inchanges : ce que rend Get-TravauxInchanges, avant la saisie.
    #>
    param($Connexion, $Infos, $Inchanges, [string[]]$Noms)
    $ici = Read-ConstatsTravaux $Connexion $Infos
    $garde = $script:FichierEtat
    try {
        foreach ($nom in @($Noms | Select-Object -Unique)) {
            $cle = 'travail|' + $nom
            if (-not $Inchanges.ContainsKey($nom) -or -not $ici.ContainsKey($cle)) { continue }
            $script:FichierEtat = $Inchanges[$nom].Fichier
            Add-Etat 'vu' $Inchanges[$nom].Numero @{ type = 'travail'; nom = $nom; constat = $ici[$cle] }
        }
    }
    finally { $script:FichierEtat = $garde }
}

function Get-NomRenomme {
    <#
       Rend le nom que porte aujourd'hui un élément créé par l'import et renommé depuis, ou '' s'il ne l'a pas été.
       -Crees   : ce que rend Read-EtatsVoisins.
       Pourquoi : sans lui, un second import le recréerait en double, sans un mot (relecture 1.2, T13).
    #>
    param($Connexion, $E, $Crees)
    $cle = $E.Type + '|' + $E.Nom
    $ou = $script:Identites[[string]$E.Type]
    # Un credential ne se renomme pas : un autre a repris son numéro.
    if (-not $ou -or $E.Type -eq 'credential' -or -not $Crees -or -not $Crees.ContainsKey($cle)) { return '' }
    $q = 'SELECT x.name AS nom FROM {0} AS x WHERE CONVERT(varchar(36), x.{1}) = @i;' -f $ou.Table, $ou.Colonne
    foreach ($id in @($Crees[$cle].Identites | Where-Object { $_ })) {
        foreach ($x in @(Invoke-Requete $Connexion $q @{ i = [string]$id })) {
            if ($x -and [string]$x.nom -cne [string]$E.Cles[$ou.Rang]) { return [string]$x.nom }
        }
    }
    return ''
}

function Get-NonConformes {
    <#
       Rend l'ensemble des éléments que la cible porte autrement que l'export : le numéro de chacun, et « genre, nom » du travail dont une
       étape ou un horaire diffère. Test-NonConforme l'interroge.
       Pourquoi : deux horaires, ou deux catégories, peuvent porter le même nom. Seul le numéro les distingue.
       Hors de cause : les écarts que l'import cause lui-même (Test-EcartAttendu).
    #>
    param($Export, [object[]]$Actuel = @())
    $r = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
    foreach ($x in @(Compare-Inventaire -Reference $Export.Elements.ToArray() -Actuel $Actuel)) {
        if (-not $x.Reference -or (Test-EcartAttendu $x)) { continue }
        [void]$r.Add([string]$x.Reference.Numero)
        if ($x.Reference.Parent) { [void]$r.Add((Get-CleParent $x.Reference)) }
    }
    return , $r
}

function Test-NonConforme {
    <# Dit si la cible porte cet élément autrement que l'export. -Autres : ce que rend Get-NonConformes. #>
    param($Autres, $E)
    return ($Autres.Contains([string]$E.Numero) -or $Autres.Contains($E.Type + "`n" + $E.Nom))
}
#endregion 34-Preuves

#region 40-Export-Fichiers
<#
    40-Export-Fichiers.ps1 : l'export, du contrôle de l'ancien serveur au dernier fichier écrit.

    L'ordre compte. Contrôler msdb avant d'en lire une ligne ; lire ; sauvegarder si c'est demandé ; écrire l'inventaire ; et
    EMPREINTES-SHA256.txt en tout dernier. Sans ce fichier, l'import refuse le dossier : un export interrompu ne peut donc pas
    passer pour complet.

    Chargé par 00-Charger.ps1. Ce fichier ne fait rien seul.
#>

# Titre écrit en tête de chaque fichier .sql.
$script:TitresExport = @{
    '10-credentials' = 'Credentials des proxys, sans leur mot de passe'
    '20-utilisateurs-roles' = 'Utilisateurs, rôles et membres des rôles ajoutés dans msdb'
    '30-categories' = 'Catégories'
    '31-operateurs' = 'Opérateurs'
    '40-messagerie' = 'Database Mail, sans les mots de passe'
    '50-proxys' = 'Proxys de l''Agent'
    '60-horaires' = 'Horaires'
    '61-travaux' = 'Travaux, créés désactivés'
    '70-alertes' = 'Alertes, créées désactivées'
    '80-paquets-ssis' = 'Dossiers et paquets SSIS'
    '81-plans-maintenance' = 'Lien entre plans de maintenance, travaux et horaires'
    '82-strategies' = 'Stratégies (Policy-Based Management), créées désactivées'
    '83-serveurs-centraux' = 'Serveurs enregistrés (CMS)'
    '84-collecteur' = 'Collecteur de données, laissé arrêté'
    '87-routes' = 'Routes Service Broker'
    '90-objets-ajoutes' = 'Objets ajoutés dans msdb par vos équipes : à relire avant de les rejouer'
    '95-droits' = 'Droits donnés ou refusés dans msdb'
    '96-reglages-agent' = 'Réglages de SQL Server Agent'
    '97-declencheurs-ddl' = 'Déclencheurs DDL ajoutés dans msdb par vos équipes : à relire avant de les rejouer'
    '99-annexe-non-rejoue' = 'POUR LECTURE : jamais joué par Import-Msdb'
}

function Invoke-Export {
    <#
       Exporte msdb dans un nouveau dossier daté.
       Lit      : toute la msdb, après l'avoir contrôlée par le catalogue.
       Écrit    : le dossier d'export. Sur le serveur, rien ; avec -Sauvegarde, SQL Server note sa propre sauvegarde.
       Rend     : rien ; $script:Code vaut 0 (tout est exporté), 1 (points à la main) ou 2 (refus, ou famille illisible).
       Échoue   : disque plein, connexion perdue. Le dossier reste alors sans EMPREINTES-SHA256.txt : l'import le refuse.
       -Local   : le script tourne sur le serveur lui-même ; msdb.bak peut donc aller dans le dossier d'export.
    #>
    param(
        [Parameter(Mandatory = $true)]$Connexion,
        [Parameter(Mandatory = $true)]$Infos,
        [Parameter(Mandatory = $true)][string]$Dossier,
        [switch]$Sauvegarde,
        [string]$DossierSauvegarde = '',
        [switch]$Compresser,
        [switch]$Local
    )
    $script:Code = 0
    $refus = @(Get-RefusSource $Connexion $Infos)
    $suspects = @()
    if (-not $refus.Count) {
        $suspects = @(Get-ObjetsSuspects $Connexion)
        if ($Sauvegarde) { $refus = @(Get-RefusSauvegarde $suspects) }
    }
    if ($refus.Count) {
        foreach ($x in $refus) { Write-Ligne $x }
        $script:Code = 2
        Write-Ligne 'FIN : export refusé'
        return
    }
    if ([int]$Infos.majeure -ge 17) {
        Write-Ligne ('Ce serveur est déjà en SQL Server 2025 : est-ce bien l''ancien ? L''export continue, ' +
            'en lecture seule.')
    }

    $sortie = New-DossierExport $Dossier $Infos
    $script:Journal = Join-Path $sortie 'export.log'
    Write-Ligne ('Export dans {0}' -f $sortie)
    Show-DroitsDossier
    $bakIci = $Sauvegarde -and $Local -and -not $DossierSauvegarde
    if ($bakIci -and -not $Compresser) { Test-PlaceSauvegarde $Connexion $sortie }

    # Les fichiers .sql s'écrivent pendant la lecture, un par famille ; dans un fichier, un lot = un élément.
    Write-Ligne 'Lecture de msdb. Compter quelques minutes pour des centaines de travaux...'
    $script:TitresFamilles = $script:TitresExport
    $script:DossierLots = $sortie
    $echecs = @(Read-Inventaire -Connexion $Connexion -Infos $Infos -Scripts)
    $fichiers = @(Close-LotsFamilles)
    Add-PointsControle $Connexion $suspects

    # Avant l'inventaire, qui note son empreinte. Un échec ne fait pas perdre l'export (relecture, S6).
    $bak = [pscustomobject]@{ Chemin = ''; Empreinte = '' }
    if ($Sauvegarde) { Backup-Msdb $Connexion $Infos $sortie $DossierSauvegarde $bak -Compresser:$Compresser -Local:$Local }

    Write-Inventaire $Infos $sortie $fichiers $echecs $bak
    Write-Correspondances $sortie
    Write-ListeMain $Infos $sortie
    Show-ComptesExport $fichiers
    $citees = @($fichiers) + @('inventaire.json', 'A-REFAIRE-A-LA-MAIN.md')
    if ($bak.Chemin -and -not $DossierSauvegarde) { $citees += 'msdb.bak' }
    Write-Empreintes $sortie $citees
    Show-BilanExport $echecs -SansSauvegarde:($Sauvegarde -and -not $bak.Chemin)
}

function Get-RefusSource {
    <#
       Rend les phrases qui expliquent pourquoi ce serveur ne sera pas lu, ou rien s'il peut l'être.
       Lit      : le catalogue seulement.
       Pourquoi : si une table de msdb a été remplacée ou munie d'une colonne calculée, la lire exécuterait le code d'un autre
                  avec les droits de l'administrateur. Le contrôle passe donc avant toute lecture.
    #>
    param($Connexion, $Infos)
    if ([int]$Infos.administrateur -ne 1) {
        return ('Il faut être sysadmin : les credentials, les comptes de messagerie et les réglages de l''Agent ne se ' +
            'lisent pas autrement. Connecté en tant que {0}.' -f $Infos.moi)
    }
    if ([int]$Infos.majeure -lt 12) {
        return ('Version {0} : ce script lit SQL Server 2014 et plus.' -f $Infos.version)
    }
    $fausses = @(Get-TableFalsifiee -Connexion $Connexion -Tables $script:TablesLues)
    if (-not $fausses.Count) { return }
    ('ARRÊT : des tables de msdb ont été modifiées. Les lire exécuterait du code avec vos droits d''administrateur ; ' +
        'rien n''a été lu ni sauvegardé.')
    foreach ($t in $fausses) { '  « {0} » : {1}.' -f $t.Nom, $t.Quoi }
    'Faire examiner ce serveur (qui est db_owner de msdb ?), remettre ces tables en état, puis relancer.'
}

function Get-ObjetsSuspects {
    <#
       Rend les objets qui ne sont pas lus par l'export mais piégeraient la copie de msdb : noms réservés à la réplication ou à
       CDC, tables d'historique remplacées par une vue.
    #>
    param($Connexion)
    Get-FauxObjetSysteme -Connexion $Connexion
    Get-TableFalsifiee -Connexion $Connexion -Tables @(
        $script:TablesMsdb | Where-Object { $script:TablesLues -notcontains $_ }
    )
}

function Get-RefusSauvegarde {
    <# Rend les phrases qui expliquent pourquoi msdb ne sera pas sauvegardée, ou rien si aucun objet n'est suspect. #>
    param([object[]]$Suspects = @())
    if (-not $Suspects.Count) { return }
    ('ARRÊT : msdb contient des objets piégés, ou au nom réservé à la réplication ou à CDC. Leur code pourrait s''exécuter ' +
        'sur le nouveau serveur, pendant la restauration de la copie ou à sa lecture ; rien n''a été lu ni sauvegardé.')
    foreach ($t in $Suspects) { '  « {0} » : {1}.' -f $t.Nom, $t.Quoi }
    ('Faire examiner ce serveur : qui les a créés, qui est db_owner de msdb ? Sans -Sauvegarde, l''export reste possible : ' +
        'il ne lit pas ces objets.')
}

function New-DossierExport {
    <#
       Crée le dossier daté de cet export, réservé aux administrateurs et à celui qui lance le script, et rend son chemin.
       Écrit    : ce dossier, et son parent s'il n'existait pas, réservé lui aussi : qui pourrait y créer un dossier voisin
                  fabriquerait un faux export (audit de sécurité, AUD-9).
       Pourquoi : il décrit tout le serveur, et l'import joue ce qu'il contient avec les droits d'un sysadmin. Quiconque pourrait
                  y écrire deviendrait administrateur du nouveau serveur.
       Échoue   : dossier parent inaccessible, disque plein. Des droits impossibles à réduire (partage, clé USB) n'arrêtent rien :
                  c'est dit à l'écran et dans « Avant tout ».
    #>
    param([string]$Dossier, $Infos)
    $chemin = Get-CheminComplet $Dossier
    if (-not (Test-Path -LiteralPath $chemin)) { [void](New-DossierReserve $chemin) }
    $parent = (Resolve-Path -LiteralPath $chemin).ProviderPath
    $nom = 'msdb_{0}_{1}' -f (Get-NomDossierSur $Infos.serveur), (Get-Date).ToString('yyyyMMdd_HHmmss')
    $sortie = Join-Path $parent $nom
    if (Test-Path -LiteralPath $sortie) { throw ('Le dossier {0} existe déjà.' -f $sortie) }
    $script:PointsDossier = New-DossierReserve $sortie
    return $sortie
}

function Show-DroitsDossier {
    <# Dit si le dossier d'export est bien réservé, ou pourquoi il ne l'est pas. #>
    if ($script:PointsDossier) { Write-Ligne ('ATTENTION : droits du dossier non réduits : {0}' -f $script:PointsDossier) }
    else { Write-Ligne 'Dossier réservé aux administrateurs et au compte qui lance ce script.' }
}

# Ce que New-DossierExport n'a pas pu faire. Read-Inventaire vide la liste des points : celui-ci est ajouté après.
$script:PointsDossier = ''

function Get-CompteServiceSql {
    <# Rend le compte Windows du service SQL Server de cette instance, ou '' s'il ne se lit pas. #>
    param($Connexion)
    $q = 'SELECT TOP (1) s.service_account FROM sys.dm_server_services AS s WHERE LOWER(s.filename) LIKE N''%sqlservr.exe%'';'
    try { return [string](Get-Scalaire $Connexion $q) } catch { return '' }
}

function Get-ComptesServiceSql {
    <#
       Rend les comptes Windows que SQL Server peut prendre pour écrire sa sauvegarde : son propre service, et le compte de ce
       service. Ceux que Windows ne connaît pas ici sont laissés de côté.
       Pourquoi : LocalSystem et « .\sql » ne se traduisent pas tels quels. Le compte propre au service, NT SERVICE\MSSQLSERVER, est
                  le même quel que soit le compte choisi (audit de sécurité, AUD-8).
    #>
    param($Connexion, $Infos)
    $noms = @()
    $instance = [string]$Infos.instance
    if ($instance -and $instance -ne 'MSSQLSERVER') { $noms += 'NT SERVICE\MSSQL$' + $instance }
    else { $noms += 'NT SERVICE\MSSQLSERVER' }
    $compte = [string](Get-CompteServiceSql $Connexion)
    # LocalSystem a déjà tous les droits sur le dossier.
    if ($compte -match '\\NETWORK ?SERVICE$') { $noms += 'S-1-5-20' }
    elseif ($compte -match '\\LOCAL ?SERVICE$') { $noms += 'S-1-5-19' }
    elseif ($compte.StartsWith('.\')) { $noms += $env:COMPUTERNAME + $compte.Substring(1) }
    elseif ($compte.Contains('\')) { $noms += $compte }
    foreach ($n in $noms) {
        try {
            if ($n -like 'S-1-*') { New-Object System.Security.Principal.SecurityIdentifier $n }
            else {
                (New-Object System.Security.Principal.NTAccount $n).Translate([System.Security.Principal.SecurityIdentifier])
            }
        }
        catch { $null = $_ }
    }
}

function Add-PointsControle {
    <# Note dans la liste à faire ce que les contrôles de sécurité ont vu : tables recréées, objets suspects, droits du dossier. #>
    param($Connexion, [object[]]$Suspects = @())
    foreach ($t in @(Get-TableFalsifiee -Connexion $Connexion -Tables $script:TablesLues -Douteuses)) {
        Add-Point 2 'table de msdb' $t.Nom ('Elle n''est plus marquée « livrée par Microsoft » : elle a sans doute été ' +
            'recréée. Son contenu est repris tel quel.') 'Demander à l''équipe qui l''a recréée, et pourquoi.'
    }
    foreach ($t in $Suspects) {
        Add-Point 1 'objet suspect' $t.Nom ('{0}. Il n''a pas été lu.' -f $t.Quoi) ('Faire examiner ce serveur : qui l''a ' +
            'créé, qui est db_owner de msdb ? Ne pas sauvegarder ni restaurer cette msdb avant.')
    }
    if ($script:PointsDossier) {
        Add-Point 1 'dossier d''export' 'droits' (
            'Ses droits n''ont pas pu être réduits : {0}' -f $script:PointsDossier
        ) ('Le réserver à la main aux administrateurs : il décrit tout le serveur, et l''import joue ce qu''il contient avec les ' +
            'droits d''un sysadmin.')
    }
}

function Backup-Msdb {
    <#
       Sauvegarde msdb (COPY_ONLY), la vérifie et note son empreinte dans $Bak.
       Écrit    : msdb.bak, par SQL Server lui-même ; et une ligne dans l'historique de l'ancienne msdb. C'est la seule trace
                  que l'export laisse. COPY_ONLY ne dérange pas les sauvegardes habituelles.
       Échoue   : jamais. Une sauvegarde impossible est affichée et notée dans « Avant tout » ; le reste de l'export est bon.
       Pourquoi : les pièges sont recherchés une seconde fois juste avant, car la lecture a pu durer plusieurs minutes ; et une
                  troisième juste après, car ils ont pu être posés pendant (audit de sécurité, AUD-14).
                  SQL Server écrit dans un sous-dossier que lui seul peut ouvrir, avec les administrateurs. Le reste de l'export lui
                  est fermé : un administrateur de l'ancien serveur ne peut pas en changer une ligne (AUD-5).
    #>
    param($Connexion, $Infos, [string]$Sortie, [string]$DossierSauvegarde, $Bak, [switch]$Compresser, [switch]$Local)
    try {
        $chemin = Get-CheminSauvegarde $Infos $Sortie $DossierSauvegarde -Local:$Local
        $ici = $Local -and -not $DossierSauvegarde
        Write-Ligne (
            ('Sauvegarde COPY_ONLY de msdb vers {0}. SQL Server la note dans l''historique de l''ancienne msdb : ' +
                'c''est la seule trace laissée.') -f $chemin
        )
        if (@(Get-PiegesMsdb $Connexion).Count) {
            throw ('Sauvegarde refusée : un objet suspect est apparu dans msdb pendant l''export. ' +
                'Faire examiner ce serveur.')
        }
        $ecrit = $chemin
        if ($ici) { $ecrit = Join-Path (New-DossierSauvegarde $Connexion $Infos $Sortie) 'msdb.bak' }
        Invoke-Sauvegarde $Connexion $ecrit -Compresser:$Compresser
        if (@(Get-PiegesMsdb $Connexion).Count) {
            throw (
                ('Un objet suspect est apparu dans msdb pendant la sauvegarde. Ne jamais restaurer le fichier {0}, et faire examiner ce ' +
                    'serveur.') -f $ecrit
            )
        }
        if ($ici) { Move-Sauvegarde $ecrit $chemin }
        Write-Ligne 'Sauvegarde relue et vérifiée (RESTORE VERIFYONLY, CHECKSUM).'
        $Bak.Chemin = $chemin
        # Lue d'ici quand c'est possible : l'import saura que ce fichier est bien celui que cet export a contrôlé.
        try {
            $Bak.Empreinte = Get-EmpreinteFichier $chemin
            Write-Ligne ('Empreinte de la sauvegarde : {0}' -f $Bak.Empreinte)
        }
        catch { Write-Ligne 'Sauvegarde illisible depuis cette machine : son empreinte n''est pas notée.' }
        Add-PointSauvegarde -Fichier (Split-Path -Leaf $chemin)
    }
    catch {
        $m = Get-MessageErreur $_
        $Bak.Chemin = ''
        Write-Ligne ('SAUVEGARDE NON FAITE : {0}' -f $m)
        Add-Point 1 'sauvegarde' 'msdb.bak' ('Demandée, mais non faite : {0}' -f $m) ('Corriger, puis relancer l''export ' +
            'avec -Sauvegarde. Le reste de cet export est complet et utilisable.')
    }
}

function Get-PiegesMsdb {
    <# Rend tout objet de msdb qui exécuterait du code pendant la restauration de la copie, ou à sa lecture. #>
    param($Connexion)
    Get-FauxObjetSysteme -Connexion $Connexion
    Get-TableFalsifiee -Connexion $Connexion -Tables @($script:TablesLues + $script:TablesMsdb)
}

function New-DossierSauvegarde {
    <#
       Crée le sous-dossier où SQL Server écrit la sauvegarde, ouvert à son service et à personne d'autre. Rend son chemin.
       Si Windows ne connaît pas ce compte, la sauvegarde sera refusée : Invoke-Sauvegarde dit alors lequel, et quoi faire.
    #>
    param($Connexion, $Infos, [string]$Sortie)
    $d = Join-Path $Sortie 'sauvegarde'
    [void](New-DossierReserve $d -Ecrire ([System.Security.Principal.IdentityReference[]]@(Get-ComptesServiceSql $Connexion $Infos)))
    return $d
}

function Move-Sauvegarde {
    <#
       Range la sauvegarde à côté des autres fichiers de l'export, réservée aux administrateurs comme eux.
       Écrit    : msdb.bak change de dossier, sur le même disque : rien n'est recopié. Le sous-dossier, vide, est retiré.
       Pourquoi : elle appartenait au service SQL Server, qui aurait pu en rouvrir les droits (audit de sécurité 1.2, S12).
    #>
    param([string]$De, [string]$Vers)
    [System.IO.File]::Move($De, $Vers)
    foreach ($auGroupe in $true, $false) {
        if ($auGroupe -and -not (Test-GroupeAdministrateurs $Vers)) { continue }
        try {
            [System.IO.File]::SetAccessControl($Vers, (New-DroitsReserves -AuGroupe:$auGroupe))
            break
        }
        catch { $null = $_ }
    }
    # Sans le vider : s'il contient autre chose, Windows refuse et il reste.
    try { [System.IO.Directory]::Delete([System.IO.Path]::GetDirectoryName($De), $false) } catch { $null = $_ }
}

function Test-PlaceSauvegarde {
    <#
       Refuse de commencer si msdb.bak ne tiendrait pas dans le dossier d'export.
       Lit      : la place que msdb occupe (sys.database_files).
       Pourquoi : mieux vaut le dire à la première seconde qu'après dix minutes de lecture.
       Hors de cause : une sauvegarde compressée, dont la taille ne se devine pas, ou écrite ailleurs avec -DossierSauvegarde. Si
                  la place manque là, la sauvegarde échoue, c'est dit, et le reste de l'export est bon.
       Échoue   : pas assez de place. Rien n'a encore été lu.
    #>
    param($Connexion, [string]$Sortie)
    $occupe = [int64](
        Get-Scalaire $Connexion '
            SELECT SUM(CONVERT(bigint, FILEPROPERTY(f.name, ''SpaceUsed''))) * 8192 AS octets
            FROM sys.database_files AS f;'
    )
    # 20 Mo de plus, pour les fichiers de l'export eux-mêmes.
    $faut = $occupe + 20MB
    if (Test-Place $script:Journal $faut) { return }
    throw (
        ('pas assez de place pour la sauvegarde sur le disque de {0} : il faut environ {1} Mo. Libérer de la place, donner un ' +
            'autre dossier avec -DossierSauvegarde, ou lancer sans -Sauvegarde. Rien n''a été lu.') -f
            $Sortie, [int64][Math]::Ceiling($faut / 1MB)
    )
}

function Get-CheminSauvegarde {
    <#
       Rend où SQL Server doit écrire la sauvegarde, vu du serveur.
       Échoue   : serveur distant sans -DossierSauvegarde. Un chemin d'ici ne veut rien dire là-bas.
    #>
    param($Infos, [string]$Sortie, [string]$DossierSauvegarde, [switch]$Local)
    if ($DossierSauvegarde) {
        $nom = 'msdb_{0}_{1}.bak' -f (Get-NomDossierSur $Infos.serveur), (Get-Date).ToString('yyyyMMdd_HHmmss')
        return ($DossierSauvegarde.TrimEnd('\') + '\' + $nom)
    }
    if (-not $Local) {
        throw ('Serveur distant : dire avec -DossierSauvegarde où SQL Server doit écrire msdb.bak (chemin vu du serveur, ' +
            'ou partage).')
    }
    return ($Sortie.TrimEnd('\') + '\msdb.bak')
}

function Invoke-Sauvegarde {
    <#
       Fait la sauvegarde, puis la relit en entier (RESTORE VERIFYONLY).
       Échoue   : le plus souvent parce que le compte du service SQL Server ne peut pas écrire dans le dossier. Le message
                  nomme ce compte.
    #>
    param($Connexion, [string]$Chemin, [switch]$Compresser)
    $c = $Connexion.CreateCommand()
    try {
        $c.CommandTimeout = 0
        $c.CommandText = 'BACKUP DATABASE [msdb] TO DISK = @f WITH COPY_ONLY, CHECKSUM, INIT, FORMAT, {0};' -f
            $(if ($Compresser) { 'COMPRESSION' } else { 'NO_COMPRESSION' })
        [void]$c.Parameters.AddWithValue('@f', $Chemin)
        try { [void]$c.ExecuteNonQuery() }
        catch {
            throw (
                ('Sauvegarde de msdb impossible : {0}. Le compte du service SQL Server ({1}) doit pouvoir écrire dans ce ' +
                    'dossier, et le disque avoir la place ; sinon en donner un autre avec -DossierSauvegarde.') -f
                    (Get-MessageErreur $_), (Get-CompteServiceSql $Connexion)
            )
        }
        $c.CommandText = 'RESTORE VERIFYONLY FROM DISK = @f WITH CHECKSUM;'
        [void]$c.ExecuteNonQuery()
    }
    finally { $c.Dispose() }
}

function Write-Inventaire {
    <#
       Écrit inventaire.json : l'identité du serveur, chaque élément avec ses réglages et l'empreinte de son lot, et les
       familles qui n'ont pas pu être lues. C'est la référence de l'import et de la comparaison.
       L'ordre des premières lignes compte : Get-EnteteExport n'en lit que le début.
    #>
    param($Infos, [string]$Sortie, [string[]]$Fichiers, [object[]]$Echecs = @(), $Bak)
    $numero = 0
    $elements = @(
        foreach ($e in $script:Elements) {
            $numero++
            ConvertTo-DescriptionElement -E $e -Numero $numero
        }
    )
    $inventaire = [ordered]@{
        outil = 'Export-Msdb'
        version = $script:VersionMsdb
        date = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ss')
        source = [ordered]@{
            serveur = $Infos.serveur
            machine = $Infos.machine
            nom_interne = $Infos.nom_interne
            instance = $Infos.instance
            version = $Infos.version
            majeure = [int]$Infos.majeure
            edition = $Infos.edition
            collation = $Infos.collation_serveur
            identifiant = $Infos.identifiant
            heure = $Infos.heure
        }
        sauvegarde = [ordered]@{
            fichier = $(if ($Bak.Chemin) { Split-Path -Leaf $Bak.Chemin } else { '' })
            empreinte = $Bak.Empreinte
        }
        familles_en_echec = @($Echecs | ForEach-Object { $_.Famille })
        fichiers = @($Fichiers)
        comptes = (Get-ComptesParGenre)
        elements = $elements
    }
    Write-FichierSuivi $Sortie 'inventaire.json' (ConvertTo-Json -InputObject $inventaire -Depth 8)
}

# Empreinte des fichiers écrits d'un seul bloc, prise sur le texte en mémoire.
$script:EmpreintesEcrites = @{}

function Write-FichierSuivi {
    <#
       Écrit un fichier de l'export et retient l'empreinte de ce qui devait y être.
       Pourquoi : relire le disque pour la calculer prendrait aussi ce qu'un autre y aurait glissé entre-temps (audit de sécurité,
                  AUD-5). Write-Empreintes compare les deux.
    #>
    param([string]$Sortie, [string]$Nom, [string]$Texte)
    $m = New-Object System.IO.MemoryStream
    foreach ($o in $script:Utf8Bom.GetPreamble(), $script:Utf8Bom.GetBytes($Texte)) { $m.Write($o, 0, $o.Length) }
    $octets = $m.ToArray()
    $m.Dispose()
    $script:EmpreintesEcrites[$Nom] = Get-EmpreinteOctets $octets
    [System.IO.File]::WriteAllBytes((Join-Path $Sortie $Nom), $octets)
}

function Get-ComptesParGenre {
    <# Rend le nombre d'éléments de chaque genre, dans l'ordre alphabétique. #>
    $r = [ordered]@{}
    foreach ($g in @($script:Elements | Group-Object Type | Sort-Object Name)) { $r[$g.Name] = $g.Count }
    return $r
}

function Write-Correspondances {
    <#
       Écrit CORRESPONDANCES.csv : les comptes, lecteurs, partages et serveurs que l'import peut remplacer, et combien de fois
       chacun sert. La colonne « Nouveau » est vide : à remplir au besoin, sinon rien n'est remplacé.
       Pourquoi : une valeur qui commence par = + - ou @ est une formule pour un tableur, et le guide fait ouvrir ce fichier. Elle
                  n'y est pas écrite, mais citée dans la liste à refaire (audit de sécurité, AUD-10).
    #>
    param([string]$Sortie)
    $comptes = @{}
    foreach ($e in $script:Elements) {
        if ($e.Mode -eq 'manuel') { continue }
        foreach ($b in $e.Besoins) {
            if ('login', 'compte Windows' -contains $b.Genre) { $comptes[$b.Nom] = 1 + [int]$comptes[$b.Nom] }
        }
    }
    $csv = New-Object System.Collections.Generic.List[string]
    $csv.Add('Genre;Ancien;Nouveau;Emplois')
    foreach ($g in @(@('compte', $comptes), @('texte', $script:TextesCites))) {
        foreach ($k in @($g[1].Keys | Sort-Object)) {
            if ($k -match '^[=+@\-\t\r\n]') {
                Add-Point 2 'correspondance' $k (
                    'Un tableur prendrait ce nom pour une formule : il n''est pas proposé dans CORRESPONDANCES.csv.'
                ) 'S''il faut le remplacer, y ajouter sa ligne avec le Bloc-notes, jamais avec un tableur.'
                continue
            }
            $csv.Add(('{0};"{1}";"";{2}' -f $g[0], $k.Replace('"', '""'), $g[1][$k]))
        }
    }
    [System.IO.File]::WriteAllLines((Join-Path $Sortie 'CORRESPONDANCES.csv'), $csv, $script:Utf8Bom)
}

# Ce que personne ne citera s'il est dans votre msdb. Relevé par l'audit fonctionnel : rare, ou rangé ailleurs que dans msdb.
$script:NonRegarde = @(
    '## Ce que ces scripts ne regardent pas'
    ''
    'Rare, ou rangé ailleurs que dans msdb. Rien ne le citera plus bas : à vérifier vous-même si vous vous en servez.'
    ''
    ('- **Dans master** : les messages personnels qu''aucune alerte ne cite (`SELECT * FROM sys.messages WHERE message_id > 50000;`) ; ' +
        'l''option `clr enabled` ; la langue par défaut du serveur et des logins, qui décide si `03/04` est en avril ou en mars.')
    ('- **Travaux** : une étape ajoutée à `syspolicy_purge_history` ; une étape SSIS en 32 bits (`/X86`) ; les travaux des abonnements ' +
        'de Reporting Services, repris comme des travaux ordinaires.')
    ('- **Log Shipping, réplication, miroir** : le délai de restauration, les seuils et le serveur moniteur d''un secondaire ; les profils ' +
        'des agents de réplication ; les seuils du miroir.')
    '- **Collecteur de données** : un ensemble de Microsoft réglé autrement (durée de conservation, horaire).'
    ('- **Objets ajoutés** : une procédure de Microsoft modifiée, ou une à vous marquée « système » ; un `CREATE DEFAULT` ; l''index d''une ' +
        'vue ; une colonne masquée ou éparse ; une table temporelle, partitionnée ou compressée ; le texte intégral ; la sécurité au ' +
        'niveau ligne ; une signature ; une note sur un schéma. Une table vidée repart au premier numéro de son compteur `IDENTITY`.')
    ('- **Tables de Microsoft** : une colonne, une contrainte ou une statistique que vous y avez ajoutée ; un index à vous qui porte le ' +
        'nom d''un des siens.')
    ('- **Droits** : ceux de `public` ou de `guest` sur un type, un service ou un certificat ; ceux donnés sur un objet du schéma `sys`.')
    ('- **Agent et courriel** : le nombre de travaux simultanés d''un sous-système (`max_worker_threads`) ; Database Mail arrêté par ' +
        '`sysmail_stop_sp`.')
)

function Write-ListeMain {
    <#
       Écrit A-REFAIRE-A-LA-MAIN.md : chaque point noté pendant la lecture, par gravité puis par genre, avec le geste à faire.
       Pourquoi : rien ne doit disparaître en silence. Tout ce que l'import ne reprend pas est nommé ici.
    #>
    param($Infos, [string]$Sortie)
    $md = New-Object System.Collections.Generic.List[string]
    $md.Add('# À refaire à la main')
    $md.Add('')
    $md.Add((
            'Export de msdb du serveur {0} (SQL Server {1}), le {2}.' -f
                (ConvertTo-Affichage $Infos.serveur), $Infos.version, (Get-Date).ToString('dd/MM/yyyy à HH:mm')
        ))
    $md.Add('')
    $md.Add('Ce fichier cite ce que l''import ne peut pas reprendre seul, ou ce qu''il reprend mais que vous devez ' +
        'vérifier. Aucun mot de passe n''y figure.')
    $md.Add('')
    foreach ($x in $script:NonRegarde) { $md.Add($x) }
    $md.Add('')
    foreach ($g in @(@(1, 'Avant tout'), @(2, 'À refaire'), @(3, 'À savoir'))) {
        $points = @($script:Points | Where-Object { $_.Gravite -eq $g[0] })
        $md.Add(('## {0} : {1}' -f $g[1], $points.Count))
        $md.Add('')
        foreach ($t in @($points | Group-Object Type | Sort-Object Name)) {
            $md.Add('### ' + $t.Name)
            $md.Add('')
            foreach ($p in $t.Group) {
                $geste = $(if ($p.Geste) { ' **Geste :** ' + $p.Geste } else { '' })
                # « < » ouvrirait une balise : « <!-- » dans un nom cacherait la suite de la liste à qui la lit mise en forme.
                $md.Add(('- « {0} » : {1}{2}' -f $p.Nom, $p.Quoi, $geste).Replace('<', '\<'))
            }
            $md.Add('')
        }
    }
    Write-FichierSuivi $Sortie 'A-REFAIRE-A-LA-MAIN.md' (($md -join "`r`n") + "`r`n")
}

function Show-ComptesExport {
    <# Affiche combien d'éléments de chaque genre ont été exportés, puis les points « Avant tout ». #>
    param([string[]]$Fichiers)
    Write-Ligne ('{0} élément(s), {1} fichier(s) .sql.' -f $script:Elements.Count, @($Fichiers).Count)
    $comptes = Get-ComptesParGenre
    foreach ($k in $comptes.Keys) { Write-Ligne ('  {0,6}  {1}' -f $comptes[$k], $k) }
    foreach ($p in @($script:Points | Where-Object { $_.Gravite -eq 1 })) {
        Write-Ligne ('AVANT TOUT : {0} « {1} » : {2} {3}' -f $p.Type, $p.Nom, $p.Quoi, $p.Geste)
    }
}

function Write-Empreintes {
    <#
       Écrit EMPREINTES-SHA256.txt, en dernier : sa présence prouve que l'export est allé au bout.
       Affiche  : l'empreinte de ce fichier lui-même. Notée ailleurs, elle prouve que rien n'a changé entre l'export et l'import.
       Échoue   : un fichier n'est plus celui que ce script a écrit. Quelqu'un d'autre écrit dans ce dossier.
    #>
    param([string]$Sortie, [string[]]$Fichiers)
    $l = New-Object System.Collections.Generic.List[string]
    foreach ($f in $Fichiers) {
        $h = Get-EmpreinteFichier (Join-Path $Sortie $f)
        if ($script:EmpreintesEcrites.ContainsKey($f) -and $script:EmpreintesEcrites[$f] -ne $h) {
            throw (
                ('{0} a changé pendant l''export : un autre écrit dans ce dossier. Rien n''en est utilisable. Refaire l''export dans ' +
                    'un dossier réservé aux administrateurs.') -f $f
            )
        }
        $l.Add(('{0}  {1}' -f $h, $f))
    }
    Write-FichierSuivi $Sortie 'EMPREINTES-SHA256.txt' (($l -join "`r`n") + "`r`n")
    Write-Ligne (
        'Empreinte à noter AILLEURS que dans ce dossier (EMPREINTES-SHA256.txt) : {0}' -f
            $script:EmpreintesEcrites['EMPREINTES-SHA256.txt']
    )
}

function Show-BilanExport {
    <#
       Écrit la dernière ligne et fixe le code de sortie : 2 si une famille n'a pas pu être lue, 1 s'il reste un point à la main.
       -SansSauvegarde : elle était demandée et n'a pas pu se faire. L'export T-SQL est bon, mais la dernière ligne le dit.
    #>
    param([object[]]$Echecs = @(), [switch]$SansSauvegarde)
    $aLaMain = @($script:Points | Where-Object { $_.Gravite -le 2 }).Count
    if ($Echecs.Count) {
        $script:Code = 2
        Write-Ligne ('Familles illisibles : {0}.' -f (($Echecs | ForEach-Object { $_.Famille }) -join ', '))
        Write-Ligne (
            'FIN : export incomplet, {0} famille(s) illisible(s), {1} point(s) à la main' -f $Echecs.Count, $aLaMain
        )
        return
    }
    if ($aLaMain) { $script:Code = 1 }
    Write-Ligne (
        'FIN : export terminé{0}, {1} point(s) à la main' -f
            $(if ($SansSauvegarde) { ' SANS la sauvegarde demandée' } else { '' }), $aLaMain
    )
}
#endregion 40-Export-Fichiers

#region 41-Rapport-Comparaison
<#
    41-Rapport-Comparaison.ps1 : ce qu'affiche Compare-Msdb.

    La comparaison elle-même est dans 30-Comparaison.ps1. Ici s'ajoute ce qu'elle ne peut pas voir seule : un travail conforme
    mais encore coupé, un mot de passe jamais saisi.

    Chargé par 00-Charger.ps1. Ce fichier ne fait rien seul.
#>

function Invoke-Comparaison {
    <#
       Compare un export à la msdb d'un serveur et affiche chaque écart.
       Lit      : toute la msdb du serveur, et le journal d'état de l'import s'il est dans le dossier.
       Écrit    : rien sur le serveur ; le rapport Markdown s'il est demandé.
       Rend     : rien ; $script:Code vaut 0 (aucun écart), 1 (au moins un) ou 2 (une famille n'a pas pu être lue).
    #>
    param($Connexion, $Export, $Infos, [string]$Correspondances = '', [string]$Rapport = '')
    $script:Code = 0
    $Rapport = Resolve-Rapport $Rapport
    $script:LignesRapport = New-Object System.Collections.Generic.List[string]
    Write-LigneRapport (
        'Référence : export de {0} (SQL Server {1}), fait le {2}. Comparé à : {3} (SQL Server {4}).' -f
            $Export.Source['serveur'], $Export.Source['version'], $Export.Meta['date'], $Infos.serveur, $Infos.version
    )
    foreach ($x in @(Show-Empreinte $Export) + @(Show-DroitsExport $Export)) { $script:LignesRapport.Add((Hide-Secret $x)) ; $x }
    foreach ($x in $Export.Douteux) { Write-LigneRapport ('ATTENTION : {0}. La comparaison ne s''en sert pas.' -f $x) }
    foreach ($f in $Export.Illisibles) {
        Write-LigneRapport (
            ('EXPORT INCOMPLET famille « {0} » : elle n''a pas pu être lue sur l''ancien serveur. Ce qui y manque n''est ' +
                'pas comparé : refaire l''export.') -f $f
        )
    }
    $sa = [string](Get-Scalaire $Connexion 'SELECT SUSER_SNAME(0x01);')
    Convert-Reference -Export $Export -C (Read-Correspondances $Correspondances) -NomSa $sa
    $echecs = @(Read-Inventaire -Connexion $Connexion -Infos $Infos)
    foreach ($x in $echecs) { Write-LigneRapport ('ILLISIBLE famille {0} : {1}' -f $x.Famille, $x.Message) }

    $ecarts = @(Compare-Inventaire -Reference $Export.Elements.ToArray() -Actuel $script:Elements.ToArray())
    $suivi = [pscustomobject]@{ AFaire = 0; Attente = 0 }
    Show-Ecarts $ecarts
    Show-EtatsTravaux $Connexion $Export $suivi
    Show-EtatsDeclencheurs $Export $suivi
    Show-SecretsNonSaisis $Connexion $Export $Infos $suivi
    foreach ($x in @(Show-ActifsDeuxCotes $Export (Get-ActifsIci $script:Elements.ToArray()))) { Write-LigneRapport $x }
    $total = $ecarts.Count + $suivi.AFaire
    $n = { param($Genre) @($ecarts | Where-Object { $_.Genre -eq $Genre }).Count }
    Write-LigneRapport (
        ('{0} élément(s) de référence, {1} lus ici. {2} manque(nt), {3} différence(s), {4} en trop, {5} mot(s) de passe ou ' +
            'état à revoir, {6} en attente de réactivation.') -f
            $Export.Elements.Count, $script:Elements.Count, (& $n 'manque'), (& $n 'diffère'), (& $n 'en trop'),
            $suivi.AFaire, $suivi.Attente
    )
    if ($Rapport) {
        $lignes = @('# Comparaison de msdb', '') + @($script:LignesRapport | ForEach-Object { '- ' + $_ })
        [System.IO.File]::WriteAllLines($Rapport, [string[]]$lignes, $script:Utf8Bom)
    }
    if ($Rapport) { Write-Ligne ('Rapport écrit dans {0}' -f $Rapport) }
    $illisibles = $echecs.Count + $Export.Illisibles.Count
    if ($illisibles) {
        $script:Code = 2
        Write-Ligne ('FIN : comparaison incomplète, {0} famille(s) illisible(s)' -f $illisibles)
        return
    }
    if ($total -or $suivi.Attente) { $script:Code = 1 }
    Write-Ligne ('FIN : comparaison terminée, {0} écart(s)' -f $total)
}

function Resolve-Rapport {
    <#
       Rend le chemin complet du rapport demandé, ou '' s'il n'y en a pas.
       Pourquoi : mieux vaut un refus tout de suite qu'après cinq minutes de lecture.
       Échoue   : dossier absent.
    #>
    param([string]$Rapport)
    if (-not $Rapport) { return '' }
    $chemin = Get-CheminComplet $Rapport
    if (-not [System.IO.Directory]::Exists([System.IO.Path]::GetDirectoryName($chemin))) {
        throw ('-Rapport : le dossier de {0} n''existe pas.' -f $chemin)
    }
    return $chemin
}

function Write-LigneRapport {
    <# Affiche une ligne, et la garde pour le rapport Markdown, mots de passe masqués. #>
    param([string]$Texte)
    Write-Ligne $Texte
    $script:LignesRapport.Add((Hide-Secret $Texte))
}

function Show-Ecarts {
    <#
       Affiche les écarts, par genre puis par type et par nom. Dit si l'import ne pouvait pas reprendre l'élément, et si un droit
       qui manque est ici dans l'autre sens (refusé au lieu de donné).
    #>
    param([object[]]$Ecarts = @())
    $sens = @{}
    foreach ($x in $script:Elements) {
        if ($x.Type -like 'droit*' -and $x.Origine -and $x.Origine['etat']) { $sens[(Get-CleDroit $x)] = [string]$x.Origine['etat'] }
    }
    $mots = @{ 'manque' = 'MANQUE'; 'diffère' = 'DIFFÈRE'; 'en trop' = 'EN TROP' }
    foreach ($g in 'manque', 'diffère', 'en trop') {
        foreach ($x in @($Ecarts | Where-Object { $_.Genre -eq $g } | Sort-Object Type, Nom)) {
            $note = ''
            if ($g -ne 'en trop' -and $x.Mode -eq 'manuel') { $note = ' (à refaire à la main)' }
            elseif ($g -ne 'en trop' -and $x.Mode -ne 'auto') { $note = ' (attend votre accord)' }
            $detail = $(if ($x.Detail) { ' : ' + (ConvertTo-Affichage $x.Detail) } else { '' })
            if ($g -eq 'manque' -and $x.Type -like 'droit*' -and $sens.ContainsKey((Get-CleDroit $x.Reference))) {
                $detail = ' : ce serveur porte « {0} » à la place' -f $sens[(Get-CleDroit $x.Reference)]
            }
            Write-LigneRapport ('{0} {1}{2}{3}' -f $mots[$g], (Get-NomAffiche $x), $detail, $note)
        }
    }
}

function Show-EtatsTravaux {
    <#
       Dit quels travaux, alertes ou stratégies sont là et conformes, mais ne marcheront pas : coupés, ou privés d'un mot de
       passe. Dit aussi ceux qui sont actifs ici alors qu'ils ne l'étaient pas.
       Pourquoi : l'état n'est pas un écart. L'import crée tout désactivé, exprès.
    #>
    param($Connexion, $Export, $Suivi)
    $ici = New-Object 'System.Collections.Generic.Dictionary[string,object]' ([System.StringComparer]::Ordinal)
    foreach ($e in $script:Elements) {
        if ('travail', 'alerte', 'stratégie' -contains $e.Type) { $ici[$e.Type + '|' + $e.Nom] = $e }
    }
    foreach ($e in $Export.Elements) {
        if ('travail', 'alerte', 'stratégie' -notcontains $e.Type -or -not $ici.ContainsKey($e.Type + '|' + $e.Nom)) { continue }
        $nom = Get-NomAffiche $e
        if ($e.Type -eq 'travail' -and @($e.Origine['masques'] | Where-Object { $_ }).Count) {
            if (Get-EtapesAMasque $Connexion $e.Nom) {
                $Suivi.AFaire++
                Write-LigneRapport ('MOT DE PASSE {0} : il manque encore dans une de ses étapes.' -f $nom)
            }
        }
        if (-not $e.Origine.ContainsKey('actif')) { continue }
        $avant = [int]$e.Origine['actif']
        $apres = [int]$ici[$e.Type + '|' + $e.Nom].Origine['actif']
        if ($avant -eq 1 -and $apres -ne 1) {
            $Suivi.Attente++
            Write-LigneRapport ('DÉSACTIVÉ {0} : actif sur l''ancien serveur, à réactiver au moment de la bascule.' -f $nom)
        }
        elseif ($avant -eq 0 -and $apres -eq 1) {
            $Suivi.AFaire++
            Write-LigneRapport ('DIFFÈRE {0} : actif ici, alors qu''il était désactivé sur l''ancien serveur.' -f $nom)
        }
    }
}

function Show-EtatsDeclencheurs {
    <#
       Dit quels déclencheurs DDL de msdb ne sont pas ici dans l'état de l'ancien serveur.
       Pourquoi : l'import les crée tous coupés, pour qu'aucun ne parte avant d'avoir été lu (Add-Module).
    #>
    param($Export, $Suivi)
    $ici = New-Object 'System.Collections.Generic.Dictionary[string,object]' ([System.StringComparer]::Ordinal)
    foreach ($e in $script:Elements) { if ($e.Type -eq 'déclencheur DDL de msdb') { $ici[$e.Nom] = $e.Origine['ddl_actif'] } }
    foreach ($e in $Export.Elements) {
        if ($e.Type -ne 'déclencheur DDL de msdb' -or -not $ici.ContainsKey($e.Nom)) { continue }
        $avant = $e.Origine['ddl_actif']
        $apres = $ici[$e.Nom]
        if ($null -eq $avant -or $null -eq $apres -or [int]$avant -eq [int]$apres) { continue }
        if ([int]$apres) {
            $Suivi.AFaire++
            Write-LigneRapport ('DIFFÈRE {0} : actif ici, alors qu''il était désactivé sur l''ancien serveur.' -f (Get-NomAffiche $e))
            continue
        }
        $Suivi.Attente++
        Write-LigneRapport (
            ('DÉSACTIVÉ {0} : actif sur l''ancien serveur, coupé ici exprès. À relire avant de l''activer, dans msdb : {1}') -f
                (Get-NomAffiche $e), (Get-OrdreActivation $e.Cles[1])
        )
    }
}

function Show-SecretsNonSaisis {
    <#
       Dit quels credentials et comptes SMTP attendent encore leur mot de passe, d'après le journal d'état.
       Pourquoi : SQL Server ne montre pas s'ils en ont un. Seule la saisie notée le dit (relecture, D11). Un mot de passe posé à
                  la main, sans -SaisirSecrets, reste donc cité : un essai réel tranche.
    #>
    param($Connexion, $Export, $Infos, $Suivi)
    foreach ($x in @(Set-FichierEtat $Export.Dossier $Infos $Connexion)) { Write-LigneRapport $x }
    $saisis = Read-SecretsNotes $Export
    $crees = Read-EtatsVoisins $Export
    $ici = @{}
    foreach ($e in $script:Elements) { $ici[$e.Type + '|' + $e.Nom] = $true }
    foreach ($e in $Export.Elements) {
        $attendu = ($e.Type -eq 'credential' -and $e.Mode -ne 'manuel') -or
            ($e.Type -eq 'compte de courriel' -and $e.Proprietes['compte'])
        $cle = $e.Type + '|' + $e.Nom
        if (-not $attendu -or -not $ici.ContainsKey($cle) -or $saisis.ContainsKey($cle)) { continue }
        $Suivi.AFaire++
        if ($crees.Count -and -not $crees.ContainsKey($cle)) {
            Write-LigneRapport (
                ('MOT DE PASSE {0} : il existait avant l''import, qui n''y touche pas. SQL Server ne permet pas de le vérifier : ' +
                    'faire un essai réel.') -f (Get-NomAffiche $e)
            )
            continue
        }
        Write-LigneRapport (
            ('MOT DE PASSE {0} : aucune saisie notée, et SQL Server ne permet pas de le vérifier. Import-Msdb ' +
                '-SaisirSecrets, ou un essai réel.') -f (Get-NomAffiche $e)
        )
    }
}
#endregion 41-Rapport-Comparaison

#region 50-Import-Cible
<#
    50-Import-Cible.ps1 : écrire sur le nouveau serveur, et savoir ce qui s'est vraiment passé.

    Tout ce que l'import change passe par Invoke-Lot. Les autres fonctions répondent à une seule question : après une
    erreur, l'élément a-t-il été créé ou non ?

    Chargé par 00-Charger.ps1. Ce fichier ne fait rien seul.
#>

function Invoke-Lot {
    <#
       Exécute un lot sur la cible.
       -Valeurs : paramètres SQL, toujours des textes.
       Pourquoi : 14258 veut dire que l'Agent démarre et refuse encore de travailler. On attend jusqu'à une minute au lieu
                  d'échouer. Et après une erreur, une transaction restée ouverte (délai dépassé, par exemple) emporterait
                  les lots suivants avec elle : elle est annulée tout de suite.
       Échoue   : lève l'erreur de SQL Server ; l'appelant décide.
    #>
    param($Connexion, [Parameter(Mandatory = $true)][string]$Sql, [hashtable]$Valeurs = @{})
    foreach ($essai in 1 .. 13) {
        $c = $Connexion.CreateCommand()
        $c.CommandText = $Sql
        $c.CommandTimeout = 600
        foreach ($k in $Valeurs.Keys) {
            $p = $c.Parameters.Add('@' + $k, [System.Data.SqlDbType]::NVarChar, -1)
            if ($null -eq $Valeurs[$k]) { $p.Value = [System.DBNull]::Value } else { $p.Value = $Valeurs[$k] }
        }
        try {
            [void]$c.ExecuteNonQuery()
            return
        }
        catch {
            $sqlErreur = Get-ErreurSql $_
            Undo-TransactionOuverte $Connexion
            $agentDemarre = $sqlErreur -and @($sqlErreur.Errors | Where-Object { $_.Number -eq 14258 }).Count
            if (-not $agentDemarre -or $essai -eq 13) { throw }
            Start-Sleep -Seconds 5
        }
        finally { $c.Dispose() }
    }
}

function Undo-TransactionOuverte {
    <# Annule une transaction restée ouverte. Sans effet s'il n'y en a pas, ou si la connexion est perdue. #>
    param($Connexion)
    try {
        $c = $Connexion.CreateCommand()
        $c.CommandText = 'IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;'
        [void]$c.ExecuteNonQuery()
        $c.Dispose()
    }
    catch { $null = $_ }
}

function Test-ServeurPlein {
    <#
       Dit si une erreur veut dire que SQL Server n'a plus de place ou ne lit plus son disque.
       Pourquoi : continuer donnerait la même erreur pour chaque élément. Mieux vaut s'arrêter et dire quoi faire.
    #>
    param([Parameter(Mandatory = $true)]$Erreur)
    $e = Get-ErreurSql $Erreur
    if (-not $e) { return $false }
    # 1101 et 1105 : fichier de données plein ; 9002 : journal plein ; 823, 824 : le disque rend des erreurs.
    return [bool]@($e.Errors | Where-Object { 1101, 1105, 9002, 823, 824 -contains $_.Number }).Count
}

function Lock-Cible {
    <#
       Empêche deux imports de travailler en même temps sur ce serveur.
       Pourquoi : chacun croirait absent ce que l'autre est en train de créer. Le verrou tient à la connexion : il tombe de
                  lui-même si le script s'arrête ou si la connexion est coupée. Réservé aux db_owner de msdb : sans cela, tout login
                  pourrait le prendre et bloquer une bascule (audit de sécurité 1.2, S18).
       Échoue   : un autre import, retour en arrière ou autre geste est en cours.
    #>
    param($Connexion)
    $r = Get-Scalaire $Connexion '
        DECLARE @r int;
        EXEC @r = sys.sp_getapplock @Resource = N''Migration-MSDB'', @LockMode = ''Exclusive'', @LockOwner = ''Session'',
            @LockTimeout = 0, @DbPrincipal = N''db_owner'';
        SELECT @r AS verrou;'
    if ([int]$r -lt 0) {
        throw (
            'Import-Msdb travaille déjà sur ce serveur : un autre import est en cours, dans une autre fenêtre ou depuis ' +
            'une autre machine. Attendre qu''il finisse, puis relancer.'
        )
    }
}

function Start-JournalImport {
    <#
       Ouvre le journal de l'import, dans le dossier de l'export, et y écrit l'heure et le geste.
       Échoue   : jamais. Un journal qui ne s'écrit pas est dit à la première ligne (voir Write-Ligne).
    #>
    param($Export, $Infos, [string]$Geste)
    $script:Journal = Join-Path $Export.Dossier ('import_{0}.log' -f (Get-NomDossierSur $Infos.serveur))
    Write-Ligne ('===== {0} : {1}' -f (Get-Date).ToString('dd/MM/yyyy HH:mm:ss'), ($Geste -replace ' échouée?$', ''))
}

function Test-PlaceJournal {
    <#
       Vérifie que tout ce que l'import doit noter tiendra dans le dossier de l'export, avant de créer quoi que ce soit.
       Pourquoi : sur un disque plein, Windows accepte encore quelques centaines d'octets. L'import créerait deux ou trois
                  éléments, puis s'arrêterait.
       Écrit    : le journal d'état, vide, s'il n'existe pas encore.
       Échoue   : pas assez de place, ou pas le droit d'écrire. Rien n'a été changé sur le serveur.
    #>
    param($Export)
    # Deux lignes d'état et une ligne de journal par élément, comptées large.
    $faut = 64KB + 2KB * @($Export.Elements | Where-Object { $_.Lot -gt 0 }).Count
    if (Test-Place $script:FichierEtat $faut) { return }
    throw (
        ('le journal {0} ne peut pas s''écrire : il faut {1} Ko libres sur ce disque, et le droit d''écrire dans ce dossier. ' +
            'Rien n''a été changé sur le serveur.') -f $script:FichierEtat, [int64]($faut / 1KB)
    )
}

function Test-Cible {
    <#
       Refuse tout serveur qui n'est pas la cible attendue : un SQL Server 2025, plus récent que la source, où l'on est sysadmin.
       Pourquoi : l'ancien serveur porte souvent le même nom et la même adresse que le nouveau. Seule sa version, et
                  l'identifiant de sa msdb, le trahissent à coup sûr.
       Échoue   : dans chacun de ces cas, avant d'avoir rien changé.
    #>
    param($Connexion, $Export, $Infos)
    if ([int]$Infos.majeure -le [int]$Export.Source['majeure']) {
        throw (
            ('cette instance est en version {0}, l''ancienne en {1} : elle n''est pas plus récente. C''est peut-être ' +
                'l''ANCIEN serveur ; rien n''a été changé.') -f $Infos.version, $Export.Source['version']
        )
    }
    if ([int]$Infos.majeure -lt 17) {
        throw ('cible en version {0} : ces scripts sont faits pour SQL Server 2025 (17).' -f $Infos.version)
    }
    if ([string]$Infos.identifiant -eq [string]$Export.Source['identifiant']) {
        throw 'la msdb de cette instance est celle de l''ancien serveur (même identifiant). Rien n''a été changé.'
    }
    if ([int]$Infos.administrateur -ne 1) {
        throw ('il faut être sysadmin sur la cible. Connecté en tant que {0}.' -f $Infos.moi)
    }
}

function Test-TablesCible {
    <#
       Refuse de lire une msdb dont des tables ne sont plus celles de Microsoft.
       Pourquoi : la même raison que sur l'ancien serveur. Les lire exécuterait le code d'un autre avec vos droits.
    #>
    param($Connexion)
    $fausses = @(Get-TableFalsifiee -Connexion $Connexion -Tables $script:TablesLues)
    if (-not $fausses.Count) { return }
    throw (
        'tables de msdb modifiées sur ce serveur, non lues : {0}.' -f
            (($fausses | ForEach-Object { '« {0} » ({1})' -f $_.Nom, $_.Quoi }) -join ' ; ')
    )
}
#endregion 50-Import-Cible

#region 51-Import-Besoins
<#
    51-Import-Besoins.ps1 : ce qu'il faut sur le nouveau serveur avant de créer un élément.

    Un élément dont un besoin manque n'est pas créé, et la raison est dite. Jamais « sa » à la place d'un propriétaire, jamais
    une étape sans son proxy : ce serait donner des droits en silence.

    Chargé par 00-Charger.ps1. Ce fichier ne fait rien seul.
#>

# Réponses déjà obtenues, pour les besoins que l'import lui-même ne change pas.
$script:MemoireBesoins = New-Object 'System.Collections.Generic.Dictionary[string,string]' ([System.StringComparer]::Ordinal)
$script:BesoinsStables = @(
    'login', 'compte Windows', 'sous-système', 'serveur', 'base', 'utilisateur de base', 'message', 'compteur'
)

# Pour chaque genre de besoin : la question posée à la cible (0 = non), et la phrase si c'est non.
# @n et {0} : le nom ; @d et {1} : le détail.
$script:QuestionsBesoin = @{
    'compte Windows' = @(
        'SELECT CASE WHEN SUSER_SID(@n, 0) IS NULL THEN 0 ELSE 1 END;'
        'le compte Windows {0} est inconnu de ce serveur'
    )
    'credential' = @('SELECT COUNT(*) FROM sys.credentials WHERE name = @n;', 'le credential {0} manque')
    'utilisateur' = @(
        'SELECT CASE WHEN DATABASE_PRINCIPAL_ID(@n) IS NULL THEN 0 ELSE 1 END;'
        'l''utilisateur ou le rôle {0} manque dans msdb'
    )
    'catégorie' = @(
        'SELECT COUNT(*) FROM dbo.syscategories
         WHERE name = @n AND category_class = CASE @d WHEN N''JOB'' THEN 1 WHEN N''ALERT'' THEN 2 ELSE 3 END;'
        'la catégorie {0} manque'
    )
    'opérateur' = @('SELECT COUNT(*) FROM dbo.sysoperators WHERE name = @n;', 'l''opérateur {0} manque')
    'profil' = @('SELECT COUNT(*) FROM dbo.sysmail_profile WHERE name = @n;', 'le profil de courriel {0} manque')
    'compte' = @('SELECT COUNT(*) FROM dbo.sysmail_account WHERE name = @n;', 'le compte de courriel {0} manque')
    'proxy' = @(
        'SELECT COUNT(*) FROM dbo.sysproxies WHERE name = @n;'
        'le proxy {0} manque : l''étape ne sera pas créée sans lui, elle tournerait avec le compte de l''Agent'
    )
    'sous-système' = @('SELECT COUNT(*) FROM dbo.syssubsystems WHERE subsystem = @n;', 'le sous-système {0} manque')
    'serveur' = @('SELECT COUNT(*) FROM sys.servers WHERE name = @n;', 'le serveur {0} n''est pas déclaré ici')
    'base' = @(
        'SELECT COUNT(*) FROM sys.databases WHERE name = @n AND state = 0;', 'la base {0} manque ou n''est pas en ligne'
    )
    'message' = @(
        'SELECT COUNT(*) FROM sys.messages WHERE message_id = CONVERT(int, @n);'
        'le message {0} manque : le recréer avec sp_addmessage'
    )
    'travail' = @('SELECT COUNT(*) FROM dbo.sysjobs WHERE name = @n;', 'le travail {0} manque')
    'dossier SSIS' = @(
        'SELECT COUNT(*) FROM dbo.sysssispackagefolders WHERE folderid = CONVERT(uniqueidentifier, @n);'
        'le dossier SSIS {1} manque'
    )
    'paquet' = @(
        'SELECT COUNT(*) FROM dbo.sysssispackages WHERE id = CONVERT(uniqueidentifier, @n);'
        'le paquet du plan {1} manque'
    )
    'condition' = @(
        'SELECT COUNT(*) FROM dbo.syspolicy_conditions_internal WHERE name = @n;', 'la condition {0} manque'
    )
    'objet' = @(
        'SELECT CASE WHEN OBJECT_ID(QUOTENAME(LEFT(@n, CHARINDEX(N''.'', @n) - 1)) + N''.''
             + QUOTENAME(SUBSTRING(@n, CHARINDEX(N''.'', @n) + 1, 300))) IS NULL THEN 0 ELSE 1 END;'
        'l''objet {0} n''existe pas dans cette msdb'
    )
}

function Get-ManqueBesoin {
    <#
       Comme Test-Besoin, mais n'échoue que si la connexion est perdue : un contrôle refusé par SQL Server devient une raison.
       Pourquoi : un contrôle qui échoue ne doit pas arrêter l'import (banc, C5). L'élément n'est pas créé sans avoir été vérifié ;
                  relancer l'import le reprendra.
    #>
    param($Connexion, $B, [string]$TypeElement)
    try { return (Test-Besoin -Connexion $Connexion -B $B -TypeElement $TypeElement) }
    catch {
        if (-not (Test-ConnexionVive $Connexion)) { throw ('connexion perdue pendant un contrôle : {0}' -f (Get-MessageErreur $_)) }
        return ('{0} {1} impossible à vérifier ici ({2})' -f $B.Genre, (ConvertTo-NomCite $B.Nom), (Get-MessageErreur $_))
    }
}

function Test-Besoin {
    <#
       Rend '' si la cible a ce qu'il faut, sinon la raison, prête à afficher.
       Lit      : le catalogue de la cible, par une requête par besoin. Les réponses qui ne changent pas sont gardées.
       -TypeElement : un utilisateur ou un accès au proxy exige un vrai login ; un travail accepte un compte de domaine.
    #>
    param($Connexion, $B, [string]$TypeElement)
    $vraiLogin = 'utilisateur de msdb', 'accès au proxy' -contains $TypeElement
    $stable = $script:BesoinsStables -contains $B.Genre
    $cle = '{0}|{1}|{2}|{3}' -f $B.Genre, $B.Nom, $B.Detail, $vraiLogin
    if ($stable -and $script:MemoireBesoins.ContainsKey($cle)) { return $script:MemoireBesoins[$cle] }
    $r = switch ($B.Genre) {
        'login' { Test-BesoinLogin $Connexion $B.Nom $vraiLogin }
        'utilisateur de base' { Test-BesoinUtilisateurBase $Connexion $B.Nom $B.Detail }
        'compteur' { Test-BesoinCompteur $Connexion $B.Nom }
        default {
            $q = $script:QuestionsBesoin[[string]$B.Genre]
            if (-not $q) { 'besoin inconnu : {0} {1}' -f $B.Genre, $B.Nom }
            elseif ([int](Get-Scalaire $Connexion $q[0] @{ n = $B.Nom; d = $B.Detail }) -gt 0) { '' }
            elseif ($B.Nom -eq 'ActiveScripting') { 'ActiveX n''existe plus depuis SQL Server 2016 : étape à réécrire' }
            else { $q[1] -f $B.Nom, $B.Detail }
        }
    }
    if ($stable) { $script:MemoireBesoins[$cle] = [string]$r }
    return [string]$r
}

function Test-BesoinLogin {
    <#
       Rend '' si ce compte peut posséder un élément sur la cible, sinon la raison.
       Pourquoi : un groupe Windows ne peut pas posséder un travail, SQL Server le refuse. Un compte de domaine le peut sans
                  avoir de login à lui, s'il est connu de Windows (SUSER_SID).
    #>
    param($Connexion, [string]$Nom, [bool]$VraiLogin)
    if ($Nom -ceq '$(SQLAgentAccount)') { return '' }
    if ($Nom -like 'SID 0x*') { return 'son propriétaire n''existe plus (choisir un remplaçant dans CORRESPONDANCES.csv)' }
    $v = @{ n = $Nom }
    $groupe = 'SELECT COUNT(*) FROM sys.server_principals WHERE name = @n AND type = ''G'';'
    if ([int](Get-Scalaire $Connexion $groupe $v) -gt 0) {
        if ($VraiLogin) { return '' }
        return ('le propriétaire {0} est un groupe Windows : un travail ne peut pas lui appartenir' -f $Nom)
    }
    $q = 'SELECT CASE WHEN SUSER_SID(@n, 0) IS NULL THEN 0 ELSE 1 END;'
    if ($VraiLogin) { $q = 'SELECT COUNT(*) FROM sys.server_principals WHERE name = @n;' }
    if ([int](Get-Scalaire $Connexion $q $v) -gt 0) { return '' }
    return ('le login {0} manque' -f $Nom)
}

function Test-BesoinUtilisateurBase {
    <# Rend '' si l'utilisateur existe dans la base, sinon la raison. Une base absente a déjà sa propre raison. #>
    param($Connexion, [string]$Nom, [string]$Base)
    $la = 'SELECT COUNT(*) FROM sys.databases WHERE name = @d AND state = 0;'
    if ([int](Get-Scalaire $Connexion $la @{ d = $Base }) -eq 0) { return '' }
    $q = 'SELECT COUNT(*) FROM [{0}].sys.database_principals WHERE name = @n;' -f $Base.Replace(']', ']]')
    if ([int](Get-Scalaire $Connexion $q @{ n = $Nom }) -gt 0) { return '' }
    return ('l''utilisateur {0} manque dans la base {1}' -f $Nom, $Base)
}

function Test-BesoinCompteur {
    <#
       Rend '' si le compteur de performance d'une alerte existe ici, sinon la raison.
       Pourquoi : SQL Server refuse l'alerte si l'objet, le compteur ou son instance manque. L'instance est souvent le nom
                  d'une base : la créer d'abord.
    #>
    param($Connexion, [string]$Nom)
    $x = $Nom -split '\|'
    $n = Get-Scalaire $Connexion '
        SELECT COUNT(*)
        FROM sys.dm_os_performance_counters AS p
        WHERE RTRIM(SUBSTRING(p.object_name, CHARINDEX(N'':'', p.object_name) + 1, 128)) = @o
            AND RTRIM(p.counter_name) = @c AND (@i = N'''' OR RTRIM(p.instance_name) = @i);' @{
        o = $x[0]
        c = [string]$x[1]
        i = [string]$x[2]
    }
    if ([int]$n -gt 0) { return '' }
    return ('le compteur {0} n''existe pas ici' -f $Nom)
}

function Get-Apport {
    <#
       Rend ce qu'un élément apporte aux suivants (« proxy|nom »), pour que la simulation sache qu'il sera là quand vient leur
       tour. Rien pour un élément dont aucun autre ne dépend.
    #>
    param($E)
    switch ($E.Type) {
        'credential' { 'credential|' + $E.Nom }
        'rôle' { 'utilisateur|' + $E.Nom }
        'utilisateur de msdb' { 'utilisateur|' + $E.Nom }
        'catégorie' { 'catégorie|' + $E.Nom }
        'opérateur' { 'opérateur|' + $E.Nom }
        'profil de courriel' { 'profil|' + $E.Nom }
        'compte de courriel' { 'compte|' + $E.Nom }
        'proxy' { 'proxy|' + $E.Nom }
        'travail' { 'travail|' + $E.Nom }
        'condition' { 'condition|' + $E.Nom }
        'schéma ajouté' { 'schéma|' + $E.Nom }
        'dossier SSIS' { 'dossier SSIS|' + $E.Cles[0] }
        'paquet SSIS' { 'paquet|' + $E.Cles[2] }
        default {
            if ($E.Famille -eq '90-objets-ajoutes' -and $E.Cles.Count -eq 2) { 'objet|{0}.{1}' -f $E.Cles[0], $E.Cles[1] }
        }
    }
}

# Genres auxquels SQL Server donne un identifiant : où le lire, et le rang du nom dans les clés de l'élément. Cet identifiant suit
# l'élément s'il est renommé, et change s'il est supprimé puis recréé.
$script:Identites = @{
    'travail' = @{ Table = 'dbo.sysjobs'; Colonne = 'job_id'; Rang = 0 }
    'horaire' = @{ Table = 'dbo.sysschedules'; Colonne = 'schedule_uid'; Rang = 0 }
    'alerte' = @{ Table = 'dbo.sysalerts'; Colonne = 'id'; Rang = 0 }
    'opérateur' = @{ Table = 'dbo.sysoperators'; Colonne = 'id'; Rang = 0 }
    'catégorie' = @{ Table = 'dbo.syscategories'; Colonne = 'category_id'; Rang = 1 }
    'credential' = @{ Table = 'sys.credentials'; Colonne = 'credential_id'; Rang = 0 }
    'proxy' = @{ Table = 'dbo.sysproxies'; Colonne = 'proxy_id'; Rang = 0 }
    'profil de courriel' = @{ Table = 'dbo.sysmail_profile'; Colonne = 'profile_id'; Rang = 0 }
    'compte de courriel' = @{ Table = 'dbo.sysmail_account'; Colonne = 'account_id'; Rang = 0 }
    'condition' = @{ Table = 'dbo.syspolicy_conditions_internal'; Colonne = 'condition_id'; Rang = 0 }
    'stratégie' = @{ Table = 'dbo.syspolicy_policies_internal'; Colonne = 'policy_id'; Rang = 0 }
    'groupe de serveurs centraux' = @{
        Table = 'dbo.sysmanagement_shared_server_groups_internal'; Colonne = 'server_group_id'; Rang = 0
    }
    'serveur central' = @{ Table = 'dbo.sysmanagement_shared_registered_servers_internal'; Colonne = 'server_id'; Rang = 0 }
}

function Get-IdentiteElement {
    <#
       Rend l'identifiant interne de ce qui vient d'être créé, ou '' si ce genre n'en a pas.
       Pourquoi : le retour en arrière ne retire que lui, et non un homonyme créé depuis. Le nom est comparé lettre pour
                  lettre : pour SQL Server, « Purge » et « purge » sont souvent le même nom.
    #>
    param($Connexion, $E)
    if ($E.Type -eq 'horaire') { return [string]$E.Cles[1] }
    $ou = $script:Identites[[string]$E.Type]
    if (-not $ou) { return '' }
    # Le dernier créé : deux travaux, ou deux serveurs centraux de groupes différents, peuvent porter le même nom.
    $q = @{
        'travail' = '
            SELECT TOP (1) CONVERT(varchar(36), j.job_id)
            FROM dbo.sysjobs AS j
            WHERE j.name = @n COLLATE Latin1_General_BIN2
            ORDER BY j.date_created DESC;'
        'groupe de serveurs centraux' = '
            SELECT CONVERT(varchar(36), MAX(g.server_group_id))
            FROM dbo.sysmanagement_shared_server_groups_internal AS g
            WHERE g.name = @n COLLATE Latin1_General_BIN2;'
        'serveur central' = '
            SELECT CONVERT(varchar(36), MAX(s.server_id))
            FROM dbo.sysmanagement_shared_registered_servers_internal AS s
            WHERE s.name = @n COLLATE Latin1_General_BIN2;'
        'catégorie' = '
            SELECT CONVERT(varchar(36), MAX(c.category_id))
            FROM dbo.syscategories AS c
            WHERE c.name = @n COLLATE Latin1_General_BIN2
                AND c.category_class = CASE @d WHEN N''JOB'' THEN 1 WHEN N''ALERT'' THEN 2 ELSE 3 END;'
    }[[string]$E.Type]
    if (-not $q) {
        $q = 'SELECT CONVERT(varchar(36), MAX(x.{1})) FROM {0} AS x WHERE x.name = @n COLLATE Latin1_General_BIN2;' -f
            $ou.Table, $ou.Colonne
    }
    return [string](Get-Scalaire $Connexion $q @{ n = [string]$E.Cles[$ou.Rang]; d = [string]$E.Cles[0] })
}
#endregion 51-Import-Besoins

#region 52-Import-Elements
<#
    52-Import-Elements.ps1 : l'import, élément par élément.

    Le chemin : lire la cible, la comparer à l'export, puis pour chaque élément qui manque décider (déjà là, interdit sans
    accord, impossible, à faire), le jouer, le noter. À la fin, tout est relu et comparé de nouveau.

    Le suivi ($s) porte ce que l'import apprend en route :
      Export      l'export importé ; Actuel, l'inventaire de la cible
      Ecarts      par numéro d'élément, ce qui le sépare de la cible
      Homonymes   par numéro, le nom presque identique qui est déjà sur la cible
      Droits      les droits de la cible, par leurs clés, avec leur sens (GRANT ou DENY)
      Regles      les réglages que l'import a déjà posés, avec leur valeur ; changés depuis, ils ne sont plus à lui
      Tentes      les réglages que ce lancement a voulu poser, avec leur valeur d'avant : relus à la fin
      Crees       ce que l'import a déjà créé ici, d'après les journaux, avec ses identifiants
      Differents  credentials, proxys et utilisateurs de même nom qui ne sont pas les mêmes ici : rien ne s'appuie dessus
      Debuts      éléments restés à « début » dans un journal, par genre et nom : une coupure est passée par là
      Definitions ce qui définit chaque travail, alerte et stratégie ; noté à la création, relu par -Reactiver
      Prevus      ce que les éléments déjà vus apportent aux suivants (simulation)
      Faits       numéros des éléments créés maintenant ; ParentsFaits : les mêmes, par genre et nom
      ARejouer    objets ajoutés refusés une première fois, à réessayer
      AgentArrete vrai si SQL Server Agent est arrêté ici : ses réglages ne peuvent pas s'écrire ; EnAttente les compte
      N           les comptes de la dernière ligne ; AVoir et Faux, ce qui reste à prévoir et à vérifier

    Règle de ce fichier : une fonction qui affiche ne rend rien, elle note dans le suivi. En PowerShell, l'affichage et le
    résultat d'une fonction passent par le même chemin et se mélangeraient.

    Chargé par 00-Charger.ps1. Ce fichier ne fait rien seul.
#>

# Accord nécessaire pour chaque mode d'élément, et l'option qui le donne.
$script:OptionsAccord = @{
    'droits-forts' = '-AvecDroitsForts'
    'droits-publics' = '-AvecDroitsPublics'
    'droits-forts-publics' = '-AvecDroitsForts et -AvecDroitsPublics'
    'objets' = '-AvecObjetsAjoutes'
    'jetons' = '-AvecJetonsAlerte'
}

function Invoke-Import {
    <#
       Importe un export, ou simule l'import.
       Lit      : toute la msdb de la cible, une fois avant et une fois après.
       Écrit    : avec -Executer seulement : les éléments manquants, et le journal d'état.
       Rend     : rien ; $script:Code vaut 1 s'il reste un point à la main.
       Échoue   : cible illisible, connexion perdue, serveur ou disque plein. Ce qui est fait est noté : relancer la même
                  commande reprend où elle en était.
       -Accords : les modes d'élément que l'administrateur a acceptés, par exemple 'droits-forts'.
    #>
    param(
        [Parameter(Mandatory = $true)]$Connexion,
        [Parameter(Mandatory = $true)]$Export,
        [Parameter(Mandatory = $true)]$Infos,
        [string[]]$Accords = @(),
        [string]$Correspondances = '',
        [switch]$Executer
    )
    $script:Code = 0
    # Avant les correspondances, qui changent la référence.
    $definitions = Get-Definitions $Export
    Set-Correspondances $Connexion $Export $Correspondances -Executer:$Executer
    if ([string]$Infos.nom_interne -ne [string]$Infos.serveur) {
        Write-Ligne (
            ('ATTENTION : @@SERVERNAME vaut « {0} » alors que ce serveur s''appelle « {1} ». ' +
                'Le corriger avant d''importer : sp_dropserver, sp_addserver ..., ''local'', ' +
                'puis redémarrer SQL Server.') -f $Infos.nom_interne, $Infos.serveur
        )
    }

    Write-Ligne 'Lecture de la msdb de la cible...'
    $s = New-SuiviImport $Connexion $Export $Infos
    $s.Definitions = $definitions
    Test-AgentArrete $Connexion $s
    foreach ($e in @($Export.Elements | Sort-Object @{ E = { if ($_.Famille) { $_.Famille } else { 'zz' } } }, Lot, Numero)) {
        try { Import-Element $Connexion $Export $e $s $Accords -Executer:$Executer }
        catch {
            # Une erreur de SQL Server qui arrive jusqu'ici vient d'une question, pas d'un lot : Invoke-LotElement traite les siennes.
            # Cet élément n'est pas créé, les autres continuent (banc, C5).
            if (-not (Get-ErreurSql $_) -or -not (Test-ConnexionVive $Connexion)) { throw }
            $s.N.impossible++
            Write-Ligne ('IMPOSSIBLE {0} : contrôle refusé par SQL Server : {1}' -f (Get-NomAffiche $e), (Get-MessageErreur $_))
        }
    }
    Import-ObjetsEnAttente $Connexion $Export $s
    if ($s.EnAttente) {
        Write-Ligne (
            'IMPOSSIBLE {0} réglage(s) de l''Agent : il est arrêté sur ce serveur. Le démarrer, puis relancer la même commande.' -f
                $s.EnAttente
        )
    }

    Show-PointsHorsMsdb $Connexion $Export $Infos $s -Executer:$Executer
    if ($Executer) {
        Test-RelectureImport $Connexion $Export $Infos $s
        Add-Constats $Export
        $s.Actuel = $script:Elements.ToArray()
        Show-ActifsAReactiver $Export $s
    }
    $crees = Read-EtatsVoisins $Export
    Show-DejaActifs $Export $s $crees
    Show-EtatsChanges $Export $crees
    Show-BilanImport $s -Executer:$Executer
}

function Test-AgentArrete {
    <#
       Dit, dès le début, si SQL Server Agent est arrêté sur ce serveur : ses réglages ne pourront pas être écrits.
       Pourquoi : SQL Server coupe alors l'option « Agent XPs » et refuse chaque réglage, en anglais, avec l'erreur 15281 (banc,
                  C4). Une seule phrase claire vaut mieux que cinq refus. Le reste n'en souffre pas.
       -Relancer : ce qu'il faudra relancer ensuite.
    #>
    param($Connexion, $S, [string]$Relancer = 'l''import, qui ne fera que ce qui manque')
    $x = @(
        Invoke-Requete $Connexion '
            SELECT c.name, CONVERT(int, c.value_in_use) AS v
            FROM sys.configurations AS c
            WHERE c.name = N''Agent XPs'';' | Where-Object { $_.name -eq 'Agent XPs' }
    )
    if (-not $x.Count -or [int]$x[0].v -ne 0) { return }
    $S.AgentArrete = $true
    Write-Ligne (
        'ATTENTION : SQL Server Agent est arrêté sur ce serveur : ses réglages ne pourront pas être écrits. Le démarrer, puis relancer {0}.' -f
            $Relancer
    )
}

function Set-Correspondances {
    <#
       Applique CORRESPONDANCES.csv : à la référence d'abord, puis aux lots, par une table temporaire qu'ils savent lire.
       Écrit    : avec -Executer, la table temporaire #msdb_correspondances, propre à cette connexion.
       Affiche  : chaque compte et chaque texte remplacé, avant et après ; et chaque ligne qui n'a servi à rien. Le dit aussi
                  quand le remplaçant est administrateur du serveur : ce fichier est fait pour être rempli, rien d'autre ne
                  montrerait qu'un travail vient de recevoir tous les droits (2e relecture, N8).
    #>
    param($Connexion, $Export, [string]$Fichier, [switch]$Executer)
    $c = Read-Correspondances $Fichier
    foreach ($k in @($c.Comptes.Keys | Sort-Object)) {
        $neuf = [string]$c.Comptes[$k]
        Write-Ligne ('Compte remplacé : « {0} » devient « {1} ».' -f $k, $neuf)
        # Un domaine qui ne répond pas ne doit pas arrêter l'import : ce n'est qu'un avertissement. Mais il se dit.
        $q = 'SELECT CASE WHEN @n = N''$'' + N''(SQLAgentAccount)'' THEN 1 ELSE IS_SRVROLEMEMBER(N''sysadmin'', @n) END;'
        try { $administrateur = Get-Scalaire $Connexion $q @{ n = $neuf } } catch { $administrateur = $null }
        if ($null -eq $administrateur) {
            Write-Ligne (
                ('ATTENTION : impossible de dire si « {0} » est administrateur de ce serveur : compte inconnu, ou domaine qui ne ' +
                    'répond pas. Le vérifier : ce qui était à « {1} » tournera avec ses droits.') -f $neuf, $k
            )
        }
        elseif ([int]$administrateur -eq 1) {
            Write-Ligne (
                'ATTENTION : « {0} » est administrateur de ce serveur. Ce qui était à « {1} » tournera avec tous ses droits.' -f
                    $neuf, $k
            )
        }
    }
    Convert-Reference -Export $Export -C $c -NomSa ([string](Get-Scalaire $Connexion 'SELECT SUSER_SNAME(0x01);'))
    foreach ($x in $c.Changes) {
        Write-Ligne (
            'REMPLACÉ {0} fois, étape « {1} » : « {2} » devient « {3} »' -f
                $x.Fois, (ConvertTo-Affichage $x.Etape), (ConvertTo-Affichage $x.Avant), (ConvertTo-Affichage $x.Apres)
        )
    }
    foreach ($x in $c.Textes) {
        if ($x.Etapes) {
            Write-Ligne ('Texte remplacé : « {0} » devient « {1} », {2} fois.' -f $x.Ancien, $x.Nouveau, $x.Etapes)
        }
        else {
            Write-Ligne ('ATTENTION : « {0} » n''a rien remplacé. Aucune étape ne porte ce nom entier.' -f $x.Ancien)
        }
    }
    if (-not $Executer) { return }
    Invoke-Lot $Connexion (
        'CREATE TABLE #msdb_correspondances (rang int NOT NULL, genre nvarchar(10) COLLATE DATABASE_DEFAULT NOT NULL, ' +
        'ancien nvarchar(max) COLLATE DATABASE_DEFAULT NOT NULL, nouveau nvarchar(max) COLLATE DATABASE_DEFAULT NOT NULL);'
    )
    $sql = 'INSERT INTO #msdb_correspondances (rang, genre, ancien, nouveau) VALUES (0, @g, @a, @n);'
    if ($c.Textes.Count) {
        foreach ($k in $c.Commandes.Keys) { Invoke-Lot $Connexion $sql @{ g = 'commande'; a = $k; n = $c.Commandes[$k] } }
    }
    foreach ($k in $c.Comptes.Keys) { Invoke-Lot $Connexion $sql @{ g = 'compte'; a = $k; n = $c.Comptes[$k] } }
}

function New-SuiviImport {
    <#
       Lit la cible, la compare à l'export et rend le suivi de l'import (voir l'en-tête de ce fichier).
       Échoue   : une famille de la cible ne se lit pas. On ne crée rien sans savoir ce qui est déjà là.
    #>
    param($Connexion, $Export, $Infos)
    foreach ($x in @(Read-Inventaire -Connexion $Connexion -Infos $Infos)) {
        throw ('Cible illisible, famille {0} : {1}' -f $x.Famille, $x.Message)
    }
    $actuel = $script:Elements.ToArray()
    $ecarts = @{}
    foreach ($x in @(Compare-Inventaire -Reference $Export.Elements.ToArray() -Actuel $actuel)) {
        if (-not $x.Reference) { continue }
        if (-not $ecarts.ContainsKey($x.Reference.Numero)) { $ecarts[$x.Reference.Numero] = @() }
        $ecarts[$x.Reference.Numero] += $x
    }
    $droits = @{}
    foreach ($x in $actuel) {
        if ($x.Type -like 'droit*' -and $x.Origine -and $x.Origine['etat']) { $droits[(Get-CleDroit $x)] = [string]$x.Origine['etat'] }
    }
    return [pscustomobject]@{
        Export = $Export
        Actuel = $actuel
        Ecarts = $ecarts
        Homonymes = (Get-Homonymes $Connexion $Export $actuel $ecarts)
        Droits = $droits
        Regles = (Read-ReglagesPoses $Export)
        Tentes = @{}
        Crees = (Read-EtatsVoisins $Export)
        Differents = @{}
        Debuts = (Read-DebutsSansSuite $Export)
        Definitions = $null
        Prevus = (New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase))
        Faits = @{}
        ParentsFaits = @{}
        ARejouer = (New-Object System.Collections.Generic.List[object])
        AgentArrete = $false
        EnAttente = 0
        AVoir = 0
        Faux = 0
        N = @{
            fait = 0
            place = 0
            impossible = 0
            refuse = 0
            accord = 0
            different = 0
            main = $Export.Illisibles.Count
        }
    }
}

function Get-Homonymes {
    <#
       Rend, par numéro d'élément manquant, le nom que la cible porte déjà et que SQL Server tient pour le même.
       Pourquoi : pour la plupart des serveurs, « Purge », « purge » et « Purgé » peuvent être un seul nom. Le lot ne créerait
                  rien, l'import le croirait à lui, et le retour en arrière supprimerait le travail de l'administrateur.
       Lit      : rien dans les tables. La cible compare elle-même les deux listes de noms, avec ses propres règles.
       Hors de cause : les horaires, reconnus à leur identifiant, et les droits, qui se redonnent sans risque. « Compta » pour les
                  travaux et « Compta » pour les alertes sont deux catégories : SQL Server le permet.
    #>
    param($Connexion, $Export, [object[]]$Actuel, [hashtable]$Ecarts)
    $r = @{}
    $ici = @{}
    $groupe = { param($Element) if ($Element.Type -eq 'catégorie') { $Element.Type + '|' + $Element.Cles[0] } else { $Element.Type } }
    foreach ($e in $Actuel) {
        $g = & $groupe $e
        if (-not $ici.ContainsKey($g)) { $ici[$g] = New-Object System.Collections.Generic.List[string] }
        $ici[$g].Add([string]$e.Nom)
    }
    $manquants = @(
        $Export.Elements | Where-Object {
            $_.Lot -gt 0 -and $Ecarts.ContainsKey($_.Numero) -and $Ecarts[$_.Numero][0].Genre -eq 'manque' -and
            $_.Type -ne 'horaire' -and $_.Type -notlike 'droit*' -and $ici.ContainsKey((& $groupe $_))
        }
    )
    foreach ($g in @($manquants | Group-Object { & $groupe $_ })) {
        $paires = @(
            Invoke-Requete $Connexion '
                SELECT DISTINCT a.[value] AS voulu, b.[value] AS present
                FROM OPENJSON(@voulus) AS a
                JOIN OPENJSON(@presents) AS b
                    ON a.[value] COLLATE DATABASE_DEFAULT = b.[value] COLLATE DATABASE_DEFAULT;' -Valeurs @{
                voulus = (ConvertTo-Json -Compress -InputObject @($g.Group | ForEach-Object { [string]$_.Nom }))
                presents = (ConvertTo-Json -Compress -InputObject $ici[$g.Name].ToArray())
            }
        )
        foreach ($e in $g.Group) {
            $x = @($paires | Where-Object { [string]$_.voulu -ceq $e.Nom })
            if ($x.Count) { $r[$e.Numero] = [string]$x[0].present }
        }
    }
    return $r
}

function Import-Element {
    <#
       Traite un élément de l'export : le laisse, l'annonce ou le crée, et le dit.
       Écrit    : avec -Executer, l'élément sur la cible et sa ligne dans le journal d'état.
    #>
    param($Connexion, $Export, $E, $S, [string[]]$Accords, [switch]$Executer)
    if (-not $S.Ecarts.ContainsKey($E.Numero)) {
        Confirm-ElementEnPlace $Connexion $E $S -Executer:$Executer
        return
    }
    $siens = @($S.Ecarts[$E.Numero])
    $nom = Get-NomAffiche $E
    $reglage = $E.Type -like 'réglage d*'

    if ($E.Mode -eq 'manuel' -or $E.Famille -eq '99-annexe-non-rejoue') {
        $S.N.main++
        $detail = $(if ($siens[0].Detail) { ' (' + (ConvertTo-Affichage $siens[0].Detail) + ')' } else { '' })
        Write-Ligne ('NON REPRIS {0}{1} : voir A-REFAIRE-A-LA-MAIN.md.' -f $nom, $detail)
        return
    }
    $laisser = @(Get-RaisonsDeLaisser $Connexion $E $S $siens $reglage | Where-Object { $_ })
    if ($laisser.Count) {
        $S.N.different++
        Add-Prevus $E $S
        # Créé juste avant une coupure, avec le seul écart que l'import cause lui-même : il est à nous.
        if ($Executer -and $S.Debuts.Contains($E.Type + '|' + $E.Nom) -and -not @($siens | Where-Object { -not (Test-EcartAttendu $_) }).Count) {
            Add-Reprise $Connexion $E $S
        }
        foreach ($x in $laisser) { Write-Ligne ('DIFFÉRENT, laissé tel quel : {0} : {1}' -f $nom, $x) }
        # Un homonyme à la casse ou à l'accent près est absent de la comparaison : c'est lui qu'il faut regarder (audit 1.2, S6).
        $ici = $siens[0].Actuel
        if (-not $ici -and $S.Homonymes.ContainsKey($E.Numero)) {
            $ici = @($S.Actuel | Where-Object { $_.Type -eq $E.Type -and $_.Nom -ceq $S.Homonymes[$E.Numero] })[0]
        }
        Add-Different $E $S $ici
        return
    }
    if ($E.Lot -le 0) { return }
    if ($S.AgentArrete -and $E.Type -eq 'réglage de l''Agent') {
        $S.N.impossible++
        $S.EnAttente++
        return
    }

    if ($E.Type -eq 'accès au proxy' -and $E.Cles[1] -eq '@login_name' -and (Test-AdministrateurSql $Connexion $E.Cles[2])) {
        $S.N.place++
        Write-Ligne ('INUTILE {0} : ce compte est administrateur de ce serveur, il emploie déjà tous les proxys.' -f $nom)
        return
    }
    if ($script:OptionsAccord.ContainsKey($E.Mode) -and -not (Test-Accord $E.Mode $Accords)) {
        $S.N.accord++
        $avec = @($E.Origine['avec'] | Where-Object { $_ } | ForEach-Object { '« {0} »' -f (ConvertTo-Affichage $_) })
        $suite = $(if ($avec.Count) { ', avec ' + ($avec -join ', ') } else { '' })
        Write-Ligne ('NON REPRIS sans votre accord ({0}) : {1}{2}' -f $script:OptionsAccord[$E.Mode], $nom, $suite)
        return
    }

    # Tous les besoins sont regardés : la liste des manques vaut mieux que le premier. Un objet ajouté a aussi besoin de son schéma.
    $raisons = @(
        if ($E.Famille -eq '90-objets-ajoutes' -and @($E.Cles).Count -ge 2) { $S.Differents['schéma|' + $E.Cles[0]] }
        # Classe 3 : un droit sur le schéma entier. Un refus, lui, ne donne rien.
        if ($E.Type -like 'droit*' -and [string]$E.Cles[1] -eq '3' -and [string]$E.Origine['etat'] -ne 'DENY') {
            $S.Differents['schéma|' + $E.Cles[3]]
        }
        Get-RaisonProfil $E $S
        foreach ($b in $E.Besoins) {
            # Un refus ne donne rien : il se remet même sur un objet qui n'est plus le même.
            $interdit = $b.Genre -eq 'objet' -and [string]$E.Origine['etat'] -eq 'DENY'
            if (-not $interdit -and $S.Differents.ContainsKey($b.Genre + '|' + $b.Nom)) {
                $S.Differents[$b.Genre + '|' + $b.Nom]
                continue
            }
            if (-not $Executer -and $S.Prevus.Contains($b.Genre + '|' + $b.Nom)) { continue }
            $r = Get-ManqueBesoin -Connexion $Connexion -B $b -TypeElement $E.Type
            if ($r) { $r }
        }
    )
    $raisons = @($raisons | Where-Object { $_ } | Select-Object -Unique)
    if ($raisons.Count) {
        $S.N.impossible++
        Write-Ligne ('IMPOSSIBLE {0} : {1}.' -f $nom, ($raisons -join ' ; '))
        return
    }

    # Un réglage remplace une valeur de ce serveur : les deux sont montrées.
    $quoi = $(if ($reglage -and $siens[0].Actuel) { ' : ' + (Get-TexteReglage $siens[0].Actuel.Proprietes $E.Proprietes) } else { '' })
    Show-ProfilParDefaut $E $S
    if (-not $Executer) {
        $S.N.fait++
        Add-Prevus $E $S
        Write-Ligne ('{0} {1}{2}' -f $(if ($reglage) { 'À RÉGLER' } else { 'À FAIRE' }), $nom, $quoi)
        return
    }
    $refus = Invoke-LotElement $Connexion $Export $E $S $(if ($reglage) { $siens[0] } else { $null })
    if (-not $refus) { Write-Ligne ('FAIT {0}{1}' -f $nom, $quoi) }
    elseif ($E.Famille -eq '90-objets-ajoutes') { $S.ARejouer.Add($E) }
    else {
        $S.N.refuse++
        Write-Ligne ('REFUSÉ par SQL Server : {0} : {1}' -f $nom, $refus)
    }
}

function Test-Accord {
    <# Dit si l'administrateur a donné l'accord que demande ce mode. « droits-forts-publics » en demande deux. #>
    param([string]$Mode, [string[]]$Accords = @())
    if ($Mode -eq 'droits-forts-publics') { return ($Accords -contains 'droits-forts' -and $Accords -contains 'droits-publics') }
    return ($Accords -contains $Mode)
}

function Test-AdministrateurSql {
    <#
       Dit si un compte est sysadmin de ce serveur. Impossible à dire (compte inconnu, domaine muet) : non.
       Pourquoi : SQL Server ne donne pas un proxy à un administrateur, il le dit par un simple avis (14395) et ne fait rien.
                  L'accès serait dit « fait », puis « introuvable » (relecture 1.2, T19).
    #>
    param($Connexion, [string]$Nom)
    try { return ([string](Get-Scalaire $Connexion 'SELECT IS_SRVROLEMEMBER(N''sysadmin'', @n) AS tous;' @{ n = $Nom }) -eq '1') }
    catch {
        if (-not (Test-ConnexionVive $Connexion)) { throw }
        return $false
    }
}

function Add-Prevus {
    <# Note ce que cet élément apportera aux suivants. #>
    param($E, $S)
    foreach ($a in @(Get-Apport $E)) {
        if ($a) { [void]$S.Prevus.Add($a) }
    }
}

# Ce qui fait l'identité d'un compte, d'un schéma ou d'un code : même nom mais autre valeur, ce n'est pas le même.
$script:PropresAuCompte = @{
    'credential' = @('identité')
    'proxy' = @('credential')
    'utilisateur de msdb' = @('login', 'genre')
    'schéma ajouté' = @('propriétaire')
    'procédure ajoutée' = @('texte')
    'vue ajoutée' = @('texte')
    'fonction ajoutée' = @('texte')
    'table ajoutée' = @('structure')
    'synonyme ajouté' = @('cible')
}
# Pour ceux-là, le conseil d'employer CORRESPONDANCES.csv n'aurait pas de sens.
$script:ObjetsPropres = @('procédure ajoutée', 'vue ajoutée', 'fonction ajoutée', 'table ajoutée', 'synonyme ajouté')

function Add-Different {
    <#
       Retient qu'un credential, un proxy, un utilisateur, un schéma ou un objet ajouté de ce serveur porte le nom de l'ancien sans
       être le même, et dit quoi faire si c'est voulu.
       Pourquoi : donner à bob l'accès au proxy « Copie » de l'ancien serveur ne doit pas lui ouvrir celui du nouveau, qui a peut-être
                  un compte Windows bien plus puissant (audit de sécurité, AUD-15). Un proxy conforme, dont le credential ne l'est
                  pas, est dans le même cas. Un rôle aussi, s'il a ici des droits qu'il n'avait pas (audit 1.2, S6). Et la procédure de
                  bob, créée dans un schéma qui appartient ici à dbo, prendrait les droits de dbo (audit de la 1.4). D'une table, seule
                  la structure compte : les lignes changent en servant.
       -Ici     : l'élément trouvé sur la cible, ou $null.
    #>
    param($E, $S, $Ici)
    if ($E.Type -eq 'rôle') { Add-RoleDifferent $E $S $Ici }
    if (-not $script:PropresAuCompte.ContainsKey([string]$E.Type)) { return }
    $quoi = @(
        foreach ($k in $script:PropresAuCompte[[string]$E.Type]) {
            if (-not $Ici) { continue }
            $v1 = [string]$E.Proprietes[$k]
            $v2 = [string]$Ici.Proprietes[$k]
            if ($v1 -ne $v2 -and $k -eq 'texte') { 'son texte est différent' }
            elseif ($v1 -ne $v2 -and $k -eq 'structure') { 'sa structure est différente' }
            elseif ($v1 -ne $v2) { '{0} « {1} » ici, « {2} » sur l''ancien' -f $k, (ConvertTo-Affichage $v2), (ConvertTo-Affichage $v1) }
        }
        foreach ($b in $E.Besoins) {
            if ($S.Differents.ContainsKey($b.Genre + '|' + $b.Nom)) { $S.Differents[$b.Genre + '|' + $b.Nom] }
        }
    )
    if (-not $quoi.Count) { return }
    $phrase = $(
        if ($script:ObjetsPropres -contains $E.Type) { '{0} n''a pas le même contenu ici que sur l''ancien serveur ({1})' }
        else { '{0} de ce serveur n''est pas celui de l''ancien ({1})' }
    )
    foreach ($a in @(Get-Apport $E)) { $S.Differents[$a] = $phrase -f (Get-NomAffiche $E), ($quoi -join ' ; ') }
    if ($E.Type -eq 'proxy' -or $script:ObjetsPropres -contains $E.Type) { return }
    if ($E.Type -eq 'schéma ajouté') {
        Write-Ligne '  Aucun objet de l''ancien serveur n''y sera créé : il changerait de propriétaire, et de droits. Au besoin, le faire à la main.'
        return
    }
    Write-Ligne ('  Rien de ce qui s''appuie sur lui ne sera donné. Si ce remplacement est voulu, le dire dans CORRESPONDANCES.csv (une ' +
        'ligne « compte », l''ancien et le nouveau), puis relancer.')
}

function Get-RaisonProfil {
    <#
       Rend pourquoi rien ne s'ajoute à ce profil de courriel, ou rien : il existait ici, avec un compte que l'ancien n'avait pas.
       Pourquoi : ajouter à VOTRE profil le compte SMTP de l'ancien, ou y donner accès à bob, le ferait envoyer par lui (audit de la 1.4).
    #>
    param($E, $S)
    if ('compte du profil', 'accès au profil' -notcontains $E.Type -or -not $S.Export) { return }
    $profil = [string]$E.Cles[0]
    if ($S.Crees.ContainsKey('profil de courriel|' + $profil)) { return }
    $avait = @($S.Export.Elements | Where-Object { $_.Type -eq 'compte du profil' } | ForEach-Object { $_.Nom })
    $plus = @($S.Actuel | Where-Object { $_.Type -eq 'compte du profil' -and $_.Cles[0] -eq $profil -and $avait -notcontains $_.Nom })
    if (-not $plus.Count) { return }
    'le profil « {0} » de ce serveur n''est pas celui de l''ancien (il emploie le compte « {1} »)' -f
        (ConvertTo-NomCite $profil), (ConvertTo-NomCite $plus[0].Cles[1])
}

function Add-RoleDifferent {
    <#
       Retient qu'un rôle de ce serveur, que l'import n'a pas créé, mène plus loin que celui de l'ancien : y ajouter un membre lui
       donnerait des droits qu'il n'a jamais eus.
       Lit      : l'inventaire de la cible, déjà en mémoire. Ne compte que ce que l'ancien rôle n'avait pas.
    #>
    param($E, $S, $Ici)
    $nom = $(if ($Ici) { $Ici.Nom } else { $E.Nom })
    if (-not $S.Export -or $S.Crees.ContainsKey('rôle|' + $nom)) { return }
    $avait = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($x in $S.Export.Elements) { [void]$avait.Add($x.Type + '|' + $x.Nom) }
    $plus = @(
        foreach ($x in $S.Actuel) {
            $sien = ($x.Type -eq 'membre de rôle' -and $x.Cles[1] -eq $nom) -or
                ($x.Type -eq 'droit' -and $x.Cles[0] -eq $nom -and $x.Mode -like 'droits-forts*')
            if (-not $sien -or $avait.Contains($x.Type + '|' + $x.Nom)) { continue }
            if ($x.Type -eq 'membre de rôle') { 'membre de {0}' -f $x.Cles[0] } else { ConvertTo-NomCite $x.Nom }
        }
    )
    if (-not $plus.Count) { return }
    foreach ($a in @(Get-Apport $E)) {
        $S.Differents[$a] = '{0} de ce serveur a des droits que n''avait pas celui de l''ancien ({1})' -f
            (Get-NomAffiche $E), ($plus -join ' ; ')
    }
    Write-Ligne ('  Rien ne sera donné à ce rôle, ni par lui : {0}. Au besoin, le faire à la main.' -f ($plus -join ' ; '))
}

function Show-ProfilParDefaut {
    <#
       Dit que l'accès à un profil de courriel est créé sans en faire le profil par défaut, s'il y en a déjà un ici.
       Pourquoi : un compte n'a qu'un profil par défaut. SQL Server retirerait le vôtre sans le dire, et tous les courriels sans nom
                  de profil partiraient par l'ancien (3e relecture, R6). Le lot fait le même contrôle au moment d'écrire.
    #>
    param($E, $S)
    if ($E.Type -ne 'accès au profil' -or [string]$E.Proprietes['défaut'] -ne '1') { return }
    foreach ($x in $S.Actuel) {
        if ($x.Type -ne 'accès au profil' -or [string]$x.Proprietes['défaut'] -ne '1' -or $x.Cles[1] -ne $E.Cles[1]) { continue }
        $E.Proprietes['défaut'] = '0'
        $S.N.different++
        Write-Ligne (
            ('DIFFÉRENT, laissé tel quel : le profil par défaut de « {0} » reste « {1} ». « {2} » lui est donné sans en être le ' +
                'défaut.') -f (ConvertTo-Affichage $E.Cles[1]), (ConvertTo-Affichage $x.Cles[0]), (ConvertTo-Affichage $E.Cles[0])
        )
        return
    }
}

function Get-DefinitionElement {
    <# Rend l'empreinte de ce qui définit cet élément sur l'ancien serveur, ou '' pour un genre qui ne se réactive pas. #>
    param($E, $S)
    $cle = $E.Type + '|' + $E.Nom
    if ($S.Definitions -and $S.Definitions.ContainsKey($cle)) { return $S.Definitions[$cle] }
    return ''
}

function Confirm-ElementEnPlace {
    <#
       L'élément est déjà sur la cible, conforme : rien à créer.
       Écrit    : s'il avait été créé juste avant une coupure, sans que « fait » ait pu être noté, il l'est maintenant. Il est
                  à nous : le retour en arrière doit le connaître.
    #>
    param($Connexion, $E, $S, [switch]$Executer)
    if ($E.Lot -le 0) { return }
    $S.N.place++
    Add-Prevus $E $S
    Add-Different $E $S $null
    if ($Executer -and $S.Debuts.Contains($E.Type + '|' + $E.Nom)) { Add-Reprise $Connexion $E $S }
}

function Add-Reprise {
    <# Note « fait » pour un élément créé juste avant une coupure, reconnu à la relance : le retour en arrière doit le connaître. #>
    param($Connexion, $E, $S)
    Add-Etat 'fait' $E.Numero @{
        type = $E.Type
        nom = $E.Nom
        cles = @($E.Cles)
        identite = (Get-IdentiteElement $Connexion $E)
        definition = (Get-DefinitionElement $E $S)
        reprise = $true
    }
}

function Get-RaisonsDeLaisser {
    <#
       Rend pourquoi l'import ne doit pas toucher à cet élément, une phrase par raison, ou rien s'il peut le créer.
       Pourquoi : rien de ce qui existe sur le nouveau serveur n'est écrasé. Seul un réglage est remplacé, car il n'y en a
                  jamais qu'un ; sa valeur d'avant est notée. S'il a changé depuis que l'import l'a posé, il n'y touche plus.
    #>
    param($Connexion, $E, $S, [object[]]$Siens, [bool]$Reglage)
    if ($Siens[0].Genre -eq 'manque') {
        # Une étape sans lot à elle : son travail est là, sous le même nom, mais il est autre.
        if ($E.Lot -le 0) { return ('absent, alors que « {0} » est là.' -f (ConvertTo-Affichage $E.Parent)) }
        if ($E.Type -like 'droit*') { return (Get-RaisonDroit $Connexion $E $S) }
        $renomme = Get-NomRenomme $Connexion $E $S.Crees
        if ($renomme) {
            return ('vous l''avez renommé « {0} » depuis l''import. Il n''est pas recréé en double.' -f (ConvertTo-NomCite $renomme))
        }
        if (-not $S.Homonymes.ContainsKey($E.Numero)) { return }
        return (
            ('ce serveur a déjà « {0} », qu''il tient pour le même nom. Renommer l''un des deux, ' +
                'puis relancer l''import.') -f (ConvertTo-Affichage $S.Homonymes[$E.Numero])
        )
    }
    if ($Reglage) {
        $garde = Get-RaisonGarderReglage $E $S $Siens[0].Actuel.Proprietes
        if ($garde) { return $garde }
        $change = Get-TexteReglage $S.Regles[$E.Type + '|' + $E.Nom] $Siens[0].Actuel.Proprietes
        if (-not $S.Regles.ContainsKey($E.Type + '|' + $E.Nom) -or -not $change) { return }
        return ('changé sur ce serveur depuis l''import ({0}). C''est votre choix, il est gardé.' -f $change)
    }
    if ($E.Type -eq 'horaire') {
        # Deux horaires différents peuvent porter le même nom : celui-ci n'est « déjà là » que s'il a le même identifiant.
        $q = 'SELECT COUNT(*) FROM dbo.sysschedules WHERE schedule_uid = CONVERT(uniqueidentifier, @u);'
        if ([int](Get-Scalaire $Connexion $q @{ u = [string]$E.Cles[1] }) -eq 0) { return }
    }
    foreach ($x in $Siens) { $x.Detail }
}

function Get-RaisonGarderReglage {
    <#
       Rend pourquoi un réglage du nouveau serveur est gardé alors que l'ancien n'en avait pas, ou ''.
       Pourquoi : l'administrateur a pu préparer la messagerie de l'Agent et son opérateur de secours. Les vider parce que l'ancien
                  n'en avait pas couperait toute notification (relecture 1.2, T23).
    #>
    param($E, $S, $Ici)
    if ($S.Regles.ContainsKey($E.Type + '|' + $E.Nom)) { return '' }
    foreach ($k in 'profil', 'opérateur') {
        if ($null -eq $E.Proprietes[$k] -or [string]$E.Proprietes[$k] -or -not [string]$Ici[$k]) { continue }
        return ('l''ancien serveur n''en avait pas ; « {0} », réglé ici, est gardé.' -f (ConvertTo-NomCite $Ici[$k]))
    }
    return ''
}

function Get-CleDroit {
    <# Rend ce qui désigne un droit, quel que soit son sens : bénéficiaire, classe, droit, schéma, objet, colonne. #>
    param($E)
    return (@($E.Cles | ForEach-Object { [string]$_ }) -join '|')
}

function Get-RaisonDroit {
    <#
       Rend pourquoi un droit de l'export ne doit pas être posé ici, ou rien s'il peut l'être.
       Pourquoi : pour SQL Server, un GRANT efface le DENY du même droit, et l'inverse. Ce qu'un administrateur a refusé ou retiré pour
                  durcir le nouveau serveur doit rester (3e relecture, R4).
       Exception : un refus venu de l'ancien serveur prend la place du droit que Microsoft donne d'origine, à un de ses rôles ou à
                  public (relecture 1.2, T11). Ce droit est noté dans $E.Origine['remplace'] : le retour en arrière le rendra.
    #>
    param($Connexion, $E, $S)
    $voulu = [string]$E.Origine['etat']
    $cle = Get-CleDroit $E
    $origine = (Test-DroitDeMicrosoft $E.Cles[0] ('GRANT ' + $E.Cles[2]) $E.Cles[3] $E.Cles[4] $E.Cles[5]) -or
        ($E.Cles[0] -eq 'public' -and $E.Cles[3] -eq 'dbo' -and -not $E.Cles[5] -and (Test-OuvertParMicrosoft $E.Cles[2] $E.Cles[4]))
    if ($S.Droits.ContainsKey($cle)) {
        $ici = $S.Droits[$cle]
        if ($voulu -eq 'DENY' -and $ici -ne 'DENY' -and $origine) {
            $E.Origine['remplace'] = $ici
            return
        }
        if ($ici -eq 'DENY') { return 'il est refusé sur ce serveur (DENY) ; le donner effacerait ce refus.' }
        if ($voulu -eq 'DENY') { return 'il est donné sur ce serveur (GRANT) ; le refuser effacerait ce droit.' }
        return ('il est donné ici sous une autre forme ({0} au lieu de {1}).' -f $ici, $voulu)
    }
    if ($voulu -eq 'DENY' -or -not $origine) { return }
    foreach ($b in $E.Besoins) {
        if (Get-ManqueBesoin -Connexion $Connexion -B $b -TypeElement $E.Type) { return }
    }
    return ('Microsoft le donne d''origine, et il manque ici : quelqu''un l''a retiré de ce serveur. Pour le rendre : GRANT {0} ON ' +
        '{1}.{2} TO [{3}];') -f $E.Cles[2], $E.Cles[3], $E.Cles[4], $E.Cles[0]
}

function Invoke-LotElement {
    <#
       Joue le lot d'un élément et tient le journal d'état.
       Rend     : '' si l'élément est créé, sinon le message de SQL Server : il l'a refusé, rien n'a été créé.
       Écrit    : le journal d'abord, l'élément ensuite, le journal encore. Ainsi une coupure à tout moment laisse une trace.
       Échoue   : fichier .sql modifié pendant l'import ; journal qui ne s'écrit plus ; connexion perdue ; serveur plein.
                  L'import s'arrête alors, sans abîmer ce qui est fait.
       -Ecart   : pour un réglage, l'écart trouvé : il porte la valeur d'avant, que le retour en arrière remettra.
    #>
    param($Connexion, $Export, $E, $S, $Ecart)
    $nom = Get-NomAffiche $E
    $sql = Read-LotVerifie -Export $Export -Numero $E.Numero
    if ($Ecart) {
        $avant = @{}
        if ($Ecart.Actuel) {
            foreach ($k in $Ecart.Actuel.Proprietes.Keys) { $avant[$k] = [string]$Ecart.Actuel.Proprietes[$k] }
        }
        Add-Etat 'réglage' $E.Numero @{ type = $E.Type; nom = $E.Nom; avant = $avant }
        $S.Tentes[$E.Type + '|' + $E.Nom] = [pscustomobject]@{ Numero = $E.Numero; Avant = $avant; Voulu = $E.Proprietes }
    }
    else { Add-Etat 'début' $E.Numero @{ type = $E.Type; nom = $E.Nom; cles = @($E.Cles) } }

    try { Invoke-Lot $Connexion $sql }
    catch {
        $erreur = $_
        if (-not (Test-ConnexionVive $Connexion)) {
            throw (
                ('connexion perdue pendant {0}. SQL Server a pu le créer juste avant la coupure. Relancer la même ' +
                    'commande : elle reprend où elle en était, sans doublon. ({1})') -f $nom, (Get-MessageErreur $erreur)
            )
        }
        if (-not $Ecart) { Add-Etat 'échec' $E.Numero }
        if (Test-ServeurPlein $erreur) {
            throw (
                ('SQL Server ne peut plus écrire, arrêt à {0}. Libérer de la place sur ses disques, puis relancer la même ' +
                    'commande : elle reprend où elle en était. ({1})') -f $nom, (Get-MessageErreur $erreur)
            )
        }
        return (Get-MessageErreur $erreur)
    }
    # L'élément existe : une lecture qui échoue ensuite ne doit pas le faire noter en échec (relecture, D17).
    if (-not $Ecart) {
        $id = ''
        try { $id = Get-IdentiteElement $Connexion $E } catch { $id = '' }
        $o = @{
            type = $E.Type
            nom = $E.Nom
            cles = @($E.Cles)
            identite = $id
            definition = (Get-DefinitionElement $E $S)
        }
        if ($E.Origine -and $E.Origine['remplace']) { $o.remplace = [string]$E.Origine['remplace'] }
        Add-Etat 'fait' $E.Numero $o
    }
    else {
        # La valeur posée : si elle change ensuite, c'est que quelqu'un l'a voulu.
        $apres = @{}
        foreach ($k in $E.Proprietes.Keys) { $apres[$k] = [string]$E.Proprietes[$k] }
        Add-Etat 'réglé' $E.Numero @{ type = $E.Type; nom = $E.Nom; apres = $apres }
    }
    $S.N.fait++
    $S.Faits[$E.Numero] = $true
    $S.ParentsFaits[$E.Type + "`n" + $E.Nom] = $true
    return ''
}

function Import-ObjetsEnAttente {
    <#
       Rejoue les objets ajoutés que SQL Server a refusés une première fois, tant que cela avance (quatre tours au plus).
       Pourquoi : une vue peut dépendre d'une fonction écrite plus loin dans le fichier.
    #>
    param($Connexion, $Export, $S)
    foreach ($tour in 1 .. 4) {
        if (-not $S.ARejouer.Count) { return }
        $restent = New-Object System.Collections.Generic.List[object]
        $messages = @{}
        foreach ($e in $S.ARejouer) {
            $refus = Invoke-LotElement $Connexion $Export $e $S $null
            if (-not $refus) {
                Write-Ligne ('FAIT {0}' -f (Get-NomAffiche $e))
                continue
            }
            $restent.Add($e)
            $messages[$e.Numero] = $refus
        }
        if ($restent.Count -eq $S.ARejouer.Count -or $tour -eq 4) {
            foreach ($e in $restent) {
                $S.N.refuse++
                Write-Ligne ('REFUSÉ par SQL Server : {0} : {1}' -f (Get-NomAffiche $e), $messages[$e.Numero])
            }
            return
        }
        $S.ARejouer = $restent
    }
}

function Test-RelectureImport {
    <#
       Relit toute la cible et vérifie que ce qui vient d'être créé est bien ce qui était demandé.
       Note     : dans le suivi, le nombre d'éléments à vérifier ; chacun est affiché. Dans le journal, la vraie valeur des réglages.
       Pourquoi : certaines procédures de msdb acceptent une valeur et en gardent une autre, sans erreur.
    #>
    param($Connexion, $Export, $Infos, $S)
    foreach ($x in @(Read-Inventaire -Connexion $Connexion -Infos $Infos)) {
        Write-Ligne ('Relecture impossible, famille {0} : {1}' -f $x.Famille, $x.Message)
        $S.Faux++
    }
    Add-ReglagesRelus $S
    foreach ($x in @(Compare-Inventaire -Reference $Export.Elements.ToArray() -Actuel $script:Elements.ToArray())) {
        # Seulement ce qui vient d'être fait, étapes comprises : le reste a déjà été dit plus haut.
        if (-not $x.Reference) { continue }
        $parent = $x.Reference.Parent -and $S.ParentsFaits.ContainsKey((Get-CleParent $x.Reference))
        if (-not $S.Faits.ContainsKey($x.Reference.Numero) -and -not $parent) { continue }
        # Réglage de master, déjà dit par Show-MessagesMuets avec l'ordre à lancer.
        if ($x.Reference.Type -eq 'alerte' -and $x.Detail -like 'message journalisé*') { continue }
        $S.Faux++
        $quoi = $(if ($x.Genre -eq 'manque') { 'demandé, mais introuvable à la relecture' } else { $x.Detail })
        Write-Ligne ('À VÉRIFIER {0} : {1}' -f (Get-NomAffiche $x.Reference), $quoi)
    }
}

function Add-ReglagesRelus {
    <#
       Note, pour chaque réglage que l'import a voulu poser, la valeur que le serveur a vraiment.
       Pourquoi : SQL Server en arrange certains (un historique illimité change aussi le nombre de lignes par travail), et il peut en
                  refuser un après l'avoir écrit, ou sans rien écrire. Avec la valeur demandée, le retour en arrière croirait que vous
                  avez changé ce réglage, ou effacerait celui que vous avez posé ensuite (relecture 1.2, T10 et T15).
    #>
    param($S)
    foreach ($x in $script:Elements) {
        $t = $S.Tentes[$x.Type + '|' + $x.Nom]
        if (-not $t) { continue }
        $o = @{ type = $x.Type; nom = $x.Nom }
        if (-not (Get-TexteReglage $x.Proprietes $t.Avant)) {
            Add-Etat 'remis' $t.Numero $o
            continue
        }
        if ($S.Faits.ContainsKey($t.Numero) -and -not (Get-TexteReglage $x.Proprietes $t.Voulu)) { continue }
        $o.apres = @{}
        foreach ($k in $x.Proprietes.Keys) { $o.apres[$k] = [string]$x.Proprietes[$k] }
        Add-Etat 'réglé' $t.Numero $o
    }
}

function Show-ActifsAReactiver {
    <#
       Dit combien de travaux, alertes et stratégies restent à réactiver le jour de la bascule, et lesquels sont déjà actifs ici.
       Pourquoi : l'import crée tout désactivé, mais vous avez pu en activer un depuis. L'affirmer « désactivé » serait faux
                  (vu au banc : import relancé après une activation).
    #>
    param($Export, $S)
    $actifs = Get-ActifsIci $S.Actuel
    $restent = @(
        $Export.Elements | Where-Object {
            $_.Origine.ContainsKey('actif') -and [int]$_.Origine['actif'] -eq 1 -and $_.Mode -ne 'manuel' -and
            -not $actifs.Contains($_.Type + '|' + $_.Nom)
        }
    ).Count
    Write-Ligne (
        ('Tout ce que ce script crée est désactivé. {0} élément(s), actif(s) sur l''ancien serveur, restent à réactiver : une ' +
            'fois celui-ci arrêté, Import-Msdb -Reactiver.') -f $restent
    )
    Show-ActifsDeuxCotes $Export $actifs
}

function Show-DejaActifs {
    <#
       Dit ce qui existait avant l'import et part déjà sur ce serveur (relecture, D13).
       Pourquoi : tant que l'ancien serveur tourne, le même traitement partirait deux fois.
    #>
    param($Export, $S, $Crees)
    $actifs = Get-ActifsIci $S.Actuel
    foreach ($e in $Export.Elements) {
        $cle = $e.Type + '|' + $e.Nom
        if ($e.Mode -eq 'manuel' -or -not $actifs.Contains($cle) -or $Crees.ContainsKey($cle)) { continue }
        $S.AVoir++
        Write-Ligne (
            'DÉJÀ ACTIF {0} : il existait avant et part déjà sur ce serveur. Le désactiver tant que l''ancien tourne.' -f
                (Get-NomAffiche $e)
        )
    }
}

function Show-EtatsChanges {
    <#
       Dit quels travaux, alertes ou stratégies ont été activés ou désactivés sur l'ancien serveur depuis l'export précédent.
       Lit      : les autres exports rangés à côté, s'ils ont servi à un import sur cette cible.
       Pourquoi : la comparaison ne le montre pas, car tout est créé désactivé (relecture, D14).
    #>
    param($Export, $Crees)
    $ici = @{}
    foreach ($e in $Export.Elements) {
        if ($e.Origine.ContainsKey('actif')) { $ici[$e.Type + '|' + $e.Nom] = [int]$e.Origine['actif'] }
    }
    foreach ($d in @($Crees.Values | ForEach-Object { $_.Dossier } | Sort-Object -Unique)) {
        if ($d -eq $Export.Dossier) { continue }
        try { $autre = Open-Export -Dossier $d } catch { continue }
        foreach ($e in $autre.Elements) {
            $k = $e.Type + '|' + $e.Nom
            if (-not $Crees.ContainsKey($k) -or $Crees[$k].Dossier -ne $d -or -not $ici.ContainsKey($k)) { continue }
            if (-not $e.Origine.ContainsKey('actif') -or [int]$e.Origine['actif'] -eq $ici[$k]) { continue }
            Write-Ligne (
                ('ÉTAT CHANGÉ {0} : {1} à l''export précédent, {2} dans celui-ci. -Reactiver suivra celui du dossier ' +
                    'donné.') -f
                    (Get-NomAffiche $e),
                    $(if ([int]$e.Origine['actif']) { 'actif' } else { 'désactivé' }),
                    $(if ($ici[$k]) { 'actif' } else { 'désactivé' })
            )
        }
    }
}

function Show-BilanImport {
    <# Écrit les comptes et la dernière ligne, et fixe le code de sortie : 1 s'il reste un point à la main. #>
    param($S, [switch]$Executer)
    $n = $S.N
    $reste = $n.impossible + $n.refuse + $n.accord + $n.different + $n.main + $S.Faux + $S.AVoir
    Write-Ligne (
        ('{0} {1}, {2} en place, {3} impossible(s), {4} refusé(s) par SQL Server, {5} en attente de votre accord, ' +
            '{6} différent(s) laissé(s), {7} à refaire à la main, {8} à vérifier, {9} à prévoir hors de msdb.') -f
            $n.fait, $(if ($Executer) { 'fait(s)' } else { 'à faire' }), $n.place, $n.impossible, $n.refuse, $n.accord,
            $n.different, $n.main, $S.Faux, $S.AVoir
    )
    if ($reste) { $script:Code = 1 }
    if ($Executer) { Write-Ligne ('FIN : import terminé, {0} point(s) à la main' -f $reste) }
    else { Write-Ligne ('FIN : simulation terminée, {0} point(s) à la main' -f $reste) }
}
#endregion 52-Import-Elements

#region 53-Import-Hors-Msdb
<#
    53-Import-Hors-Msdb.ps1 : ce qui n'est pas dans msdb, mais dont ses travaux dépendent.

    Un travail bien importé peut échouer parce qu'un dossier manque, qu'un service est arrêté ou qu'une option est coupée.
    Chaque fonction affiche des lignes « À PRÉVOIR » et les compte dans le suivi de l'import. Aucune ne change le serveur.

    Un contrôle qui échoue n'arrête jamais l'import : il est dit « impossible », et le suivant est fait. Un lecteur de DVD vide en
    D:, sur toute machine neuve, l'arrêtait après avoir tout créé (banc, C5).

    Chargé par 00-Charger.ps1. Ce fichier ne fait rien seul.
#>

function Show-PointsHorsMsdb {
    <#
       Passe en revue tout ce qui est à prévoir hors de msdb, en simulation comme après un import.
       Échoue   : connexion perdue seulement. Un contrôle refusé par SQL Server est dit, compté, et les autres continuent.
    #>
    param($Connexion, $Export, $Infos, $S, [switch]$Executer)
    $controles = [ordered]@{
        'chemins et serveurs liés' = { Show-CheminsAbsents $Connexion $Export $S }
        'propriétaires des travaux' = { Show-ProprietairesSansLogin $Connexion $Export $S }
        'rôle des propriétaires' = {
            Show-ProprietairesDechus $Connexion $Export $S
            Show-ProprietairesPromus $Connexion $Export $S
        }
        'procédures appelées' = { Show-ProceduresAbsentes $Connexion $Export $S }
        'unités de sauvegarde' = { Show-UnitesAbsentes $Connexion $Export $S }
        'messagerie' = { Show-CourrielCoupe $Connexion $Export $S }
        'options du serveur' = { Show-OptionsCoupees $Connexion $Export $S }
        'service SQL Server Agent' = { Show-ServiceAgent $Connexion $Infos $S }
        'Integration Services' = { Show-IntegrationServices $Connexion $Export $Infos $S }
        'redémarrage de l''Agent' = { Show-RedemarrageAgent $Export $S -Executer:$Executer }
        'fuseau horaire' = { Show-FuseauHoraire $Export $Infos $S }
        'classement' = { Show-Classement $Export $Infos $S }
        'messages des alertes' = { Show-MessagesMuets $Connexion $Export $S }
        'déclencheurs DDL' = { Show-DeclencheursCoupes $Connexion $Export $S }
    }
    foreach ($nom in $controles.Keys) {
        try { & $controles[$nom] }
        catch {
            if (-not (Test-ConnexionVive $Connexion)) { throw ('connexion perdue pendant un contrôle : {0}' -f (Get-MessageErreur $_)) }
            Add-APrevoir $S ('contrôle « {0} » impossible sur ce serveur, à faire à la main : {1}' -f $nom, (Get-MessageErreur $_))
        }
    }
}

function Add-APrevoir {
    <# Affiche un point à prévoir hors de msdb, et le compte. #>
    param($S, [string]$Quoi)
    $S.AVoir++
    Write-Ligne ('À PRÉVOIR ' + $Quoi)
}

function Get-EtatChemin {
    <#
       Rend « là », « dossier » (le fichier manque, son dossier existe) ou « rien », vu depuis le serveur cible.
       Pourquoi : un chemin qui porte un jeton, D:\Logs\$(JOBNAME).txt, n'est connu qu'au lancement. On regarde alors le
                  dossier qui précède le jeton. Un lecteur qui n'est pas prêt (DVD vide, clé retirée) fait lever à SQL Server
                  l'erreur 3634 : le chemin n'est pas là, rien de plus (banc, C5).
       Échoue   : connexion perdue.
    #>
    param($Connexion, [string]$Chemin)
    try {
        $x = @(
            Invoke-Requete $Connexion '
                SELECT CONVERT(int, x.file_exists) AS fichier, CONVERT(int, x.file_is_a_directory) AS dossier,
                    CONVERT(int, x.parent_directory_exists) AS parent
                FROM sys.dm_os_file_exists(@f) AS x;' @{ f = $Chemin }
        )[0]
    }
    catch {
        if (-not (Test-ConnexionVive $Connexion)) { throw }
        return 'rien'
    }
    if ([int]$x.fichier + [int]$x.dossier -gt 0) { return 'là' }
    if ([int]$x.parent -gt 0) { return 'dossier' }
    return 'rien'
}

function Show-CheminsAbsents {
    <#
       Dit quels travaux citent un dossier local ou un serveur lié que ce serveur n'a pas.
       Pourquoi : un partage réseau n'est pas essayé. Une machine éteinte ferait attendre chaque essai ; il est seulement cité
                  par l'export.
    #>
    param($Connexion, $Export, $S)
    $connus = @{}
    foreach ($e in $Export.Elements) {
        if ($e.Type -ne 'travail' -or $e.Mode -ne 'auto') { continue }
        $absents = New-Object System.Collections.Generic.List[string]
        foreach ($c in @($e.Origine['chemins'])) {
            if ([string]$c -notmatch '^[A-Za-z]:\\') { continue }
            $f = [string]$c
            $jeton = $f.IndexOf('$(')
            if ($jeton -ge 0) {
                $f = $f.Substring(0, $jeton)
                $f = $f.Substring(0, $f.LastIndexOf('\') + 1)
            }
            if (-not $connus.ContainsKey($f)) { $connus[$f] = Get-EtatChemin $Connexion $f }
            if ($connus[$f] -eq 'rien') { $absents.Add($f) }
        }
        foreach ($x in @($e.Origine['serveurs'])) {
            if (-not $x) { continue }
            $q = 'SELECT COUNT(*) FROM sys.servers WHERE name = @n;'
            if ([int](Get-Scalaire $Connexion $q @{ n = [string]$x }) -eq 0) { $absents.Add('serveur lié ' + $x) }
        }
        if (-not $absents.Count) { continue }
        Add-APrevoir $S (
            '{0} : introuvable depuis ce serveur : {1}. Le créer, ou le remplacer avec CORRESPONDANCES.csv.' -f
                (Get-NomAffiche $e), ((@($absents | Select-Object -Unique)) -join ' ; ')
        )
    }
}

function Show-ProprietairesSansLogin {
    <#
       Dit quels comptes Windows possèdent un travail repris sans avoir de login à eux sur ce serveur.
       Pourquoi : SQL Server accepte de créer le travail. Au lancement, l'Agent le refuse si ce compte n'entre pas non plus par
                  un groupe Windows admis ici. xp_logininfo le dit : c'est la question que pose l'Agent lui-même
                  (sp_sqlagent_has_server_access, instmsdb.sql 2025, ligne 4199). Si le domaine ne répond pas, le point est
                  signalé au conditionnel. Rien n'est bloqué.
       Hors de cause : un compte que Windows ne connaît pas. Ses travaux ont déjà été dits « IMPOSSIBLE ».
    #>
    param($Connexion, $Export, $S)
    $travaux = [ordered]@{}
    foreach ($e in $Export.Elements) {
        if ($e.Type -ne 'travail' -or $e.Mode -ne 'auto') { continue }
        foreach ($b in $e.Besoins) {
            if ($b.Genre -ne 'login' -or $b.Nom -notlike '*\*') { continue }
            if (-not $travaux.Contains($b.Nom)) { $travaux[$b.Nom] = New-Object System.Collections.Generic.List[string] }
            # Un même compte possède souvent le travail et ses horaires : le travail n'est cité qu'une fois.
            $cite = '« {0} »' -f (ConvertTo-Affichage $e.Nom)
            if (-not $travaux[$b.Nom].Contains($cite)) { $travaux[$b.Nom].Add($cite) }
        }
    }
    foreach ($compte in $travaux.Keys) {
        $etat = Get-Scalaire $Connexion '
            SELECT CASE WHEN SUSER_SID(@n, 0) IS NULL THEN 0
                WHEN EXISTS (SELECT 1 FROM sys.server_principals AS p WHERE p.name = @n) THEN 1 ELSE 2 END;' @{ n = $compte }
        if ([int]$etat -ne 2) { continue }
        $entrees = -1
        $q = 'EXEC master.dbo.xp_logininfo @acctname = @n, @option = N''all'';'
        try { $entrees = @(Invoke-Requete $Connexion $q @{ n = $compte }).Count } catch { $null = $_ }
        if ($entrees -gt 0) { continue }
        $groupe = $(
            if ($entrees -eq 0) { 'Il n''entre par aucun groupe Windows' }
            else { 'S''il n''entre pas non plus par un groupe Windows' }
        )
        $siens = $travaux[$compte]
        $suite = $(if ($siens.Count -gt 5) { ' et {0} autre(s)' -f ($siens.Count - 5) } else { '' })
        Add-APrevoir $S (
            'propriétaire « {0} » : Windows le connaît, mais il n''a pas de login à lui ici. {1}, l''Agent refusera de lancer {2}{3}.' -f
                (ConvertTo-Affichage $compte), $groupe, (@($siens | Select-Object -First 5) -join ', '), $suite
        )
    }
}

function Get-TravauxPar {
    <#
       Rend « ce que des travaux repris emploient » -> leurs noms entre « », d'après une liste gardée à l'export ('procedures', 'unites').
    #>
    param($Export, [string]$Cle)
    $par = [ordered]@{}
    foreach ($e in $Export.Elements) {
        if ($e.Type -ne 'travail' -or $e.Mode -ne 'auto') { continue }
        foreach ($x in @($e.Origine[$Cle] | Where-Object { $_ })) {
            if (-not $par.Contains([string]$x)) { $par[[string]$x] = @() }
            $par[[string]$x] += '« {0} »' -f (ConvertTo-NomCite $e.Nom)
        }
    }
    return $par
}

function Get-TexteTravaux {
    <# Rend cinq noms de travaux au plus, puis combien il en reste. #>
    param([string[]]$Noms)
    return ((@($Noms | Select-Object -First 5) -join ', ') + $(if ($Noms.Count -gt 5) { ' et {0} autre(s)' -f ($Noms.Count - 5) }))
}

function Show-ProceduresAbsentes {
    <#
       Dit quelles procédures, appelées par des travaux repris, manquent sur ce serveur.
       Pourquoi : une solution de maintenance s'installe souvent dans master, que personne ne recopie. Ses travaux seraient réactivés,
                  puis échoueraient : plus de sauvegardes (audit fonctionnel, D29).
    #>
    param($Connexion, $Export, $S)
    $par = Get-TravauxPar $Export 'procedures'
    foreach ($p in $par.Keys) {
        if ($null -ne (Get-Scalaire $Connexion 'SELECT OBJECT_ID(@p);' @{ p = $p })) { continue }
        Add-APrevoir $S (
            ('procédure « {0} » : absente de ce serveur, ou dans une base hors ligne. Sans elle, ces travaux échoueront : {1}. ' +
                'L''installer avant de les réactiver.') -f
                (ConvertTo-NomCite $p.Replace('].[', '.').Trim('[', ']').Replace(']]', ']')), (Get-TexteTravaux $par[$p])
        )
    }
}

function Show-UnitesAbsentes {
    <# Dit quelles unités de sauvegarde, employées par des travaux repris, manquent sur ce serveur (audit fonctionnel, D31). #>
    param($Connexion, $Export, $S)
    $par = Get-TravauxPar $Export 'unites'
    foreach ($u in $par.Keys) {
        if ([int](Get-Scalaire $Connexion 'SELECT COUNT(*) FROM sys.backup_devices WHERE name = @u;' @{ u = $u }) -gt 0) { continue }
        Add-APrevoir $S (
            ('unité de sauvegarde « {0} » : absente de ce serveur. Sans elle, ces travaux échoueront : {1}. La créer avec ' +
                'sp_addumpdevice.') -f (ConvertTo-NomCite $u), (Get-TexteTravaux $par[$u])
        )
    }
}

function Show-ProprietairesDechus {
    <#
       Dit quels propriétaires de travaux étaient administrateurs de l'ancien serveur, et ne le sont pas ici.
       Pourquoi : leurs travaux y perdraient leurs droits, et l'Agent refuserait leurs étapes sans proxy (audit fonctionnel, D44).
    #>
    param($Connexion, $Export, $S)
    $par = [ordered]@{}
    foreach ($e in $Export.Elements) {
        if ($e.Type -ne 'travail' -or $e.Mode -ne 'auto' -or [int]$e.Origine['proprietaire_admin'] -ne 1) { continue }
        $qui = [string]$e.Proprietes['propriétaire']
        if (-not $qui -or $qui -like '(*') { continue }
        if (-not $par.Contains($qui)) { $par[$qui] = @() }
        $par[$qui] += '« {0} »' -f (ConvertTo-NomCite $e.Nom)
    }
    foreach ($qui in $par.Keys) {
        # Rien si ce login n'est pas ici : ses travaux ont déjà été dits « IMPOSSIBLE ».
        if ([string](Get-Scalaire $Connexion 'SELECT IS_SRVROLEMEMBER(N''sysadmin'', @n);' @{ n = $qui }) -ne '0') { continue }
        Add-APrevoir $S (
            ('propriétaire « {0} » : administrateur de l''ancien serveur, pas de celui-ci. Ses travaux y perdent leurs droits, et leurs ' +
                'étapes CmdExec, PowerShell ou SSIS sans proxy seront refusées : {1}. Lui rendre ce rôle, ou leur donner un proxy.') -f
                (ConvertTo-NomCite $qui), (Get-TexteTravaux $par[$qui])
        )
    }
}

function Show-ProprietairesPromus {
    <#
       Dit quels propriétaires de travaux étaient de simples comptes sur l'ancien serveur, et sont administrateurs de celui-ci.
       Pourquoi : l'Agent lance un travail avec les droits de son propriétaire. Ce que ce compte y avait écrit tournerait ici avec tous
                  les droits (audit de la 1.4).
    #>
    param($Connexion, $Export, $S)
    $par = [ordered]@{}
    foreach ($e in $Export.Elements) {
        if ($e.Type -ne 'travail' -or $e.Mode -ne 'auto' -or -not $e.Origine.ContainsKey('proprietaire_admin')) { continue }
        $qui = [string]$e.Proprietes['propriétaire']
        if ([int]$e.Origine['proprietaire_admin'] -ne 0 -or -not $qui -or $qui -like '(*') { continue }
        if (-not $par.Contains($qui)) { $par[$qui] = @() }
        $par[$qui] += '« {0} »' -f (ConvertTo-NomCite $e.Nom)
    }
    foreach ($qui in $par.Keys) {
        if ([string](Get-Scalaire $Connexion 'SELECT IS_SRVROLEMEMBER(N''sysadmin'', @n);' @{ n = $qui }) -ne '1') { continue }
        Add-APrevoir $S (
            ('propriétaire « {0} » : simple compte sur l''ancien serveur, administrateur de celui-ci. Ses travaux tourneront avec tous les ' +
                'droits : relire leurs commandes avant de les réactiver : {1}.') -f (ConvertTo-NomCite $qui), (Get-TexteTravaux $par[$qui])
        )
    }
}

function Show-Classement {
    <#
       Dit si les deux serveurs n'ont pas le même classement.
       Pourquoi : une étape qui croise une table temporaire et la table d'une base migrée échouerait (audit fonctionnel, D40).
    #>
    param($Export, $Infos, $S)
    $avant = [string]$Export.Source['collation']
    if (-not $avant -or -not $Infos.collation_serveur -or $avant -eq [string]$Infos.collation_serveur) { return }
    Add-APrevoir $S (
        ('classement : l''ancien serveur était en {0}, celui-ci est en {1}. Une étape qui compare une table temporaire à une table ' +
            'd''une base migrée peut échouer : les essayer.') -f $avant, $Infos.collation_serveur
    )
}

function Show-CourrielCoupe {
    <# Dit si l'option « Database Mail XPs » est coupée alors que des comptes de courriel sont repris. #>
    param($Connexion, $Export, $S)
    if (-not @($Export.Elements | Where-Object { $_.Type -eq 'compte de courriel' }).Count) { return }
    $v = Get-Scalaire $Connexion '
        SELECT CONVERT(int, c.value_in_use)
        FROM sys.configurations AS c
        WHERE c.name = N''Database Mail XPs'';'
    if ($null -eq $v -or [int]$v -ne 0) { return }
    Add-APrevoir $S (
        'option « Database Mail XPs » : coupée ici, aucun courriel ne partira. ' +
        'sp_configure ''show advanced options'', 1; RECONFIGURE; sp_configure ''Database Mail XPs'', 1; RECONFIGURE;'
    )
}

function Show-OptionsCoupees {
    <#
       Dit quelles options du serveur sont coupées ici alors que des travaux repris s'en servent : xp_cmdshell, objets OLE, OPENROWSET.
       Pourquoi : SQL Server 2025 les coupe d'origine. Le travail serait créé, réactivé, et échouerait à son premier lancement
                  (3e relecture, R26).
    #>
    param($Connexion, $Export, $S)
    $par = [ordered]@{}
    foreach ($e in $Export.Elements) {
        if ($e.Type -ne 'travail' -or $e.Mode -ne 'auto') { continue }
        foreach ($o in @($e.Origine['options'] | Where-Object { $_ })) {
            if (-not $par.Contains([string]$o)) { $par[[string]$o] = @() }
            $par[[string]$o] += '« {0} »' -f (ConvertTo-NomCite $e.Nom)
        }
    }
    foreach ($o in $par.Keys) {
        $v = Get-Scalaire $Connexion '
            SELECT CONVERT(int, c.value_in_use)
            FROM sys.configurations AS c
            WHERE c.name = @o;' @{ o = $o }
        if ($null -eq $v -or [int]$v -ne 0) { continue }
        $siens = @($par[$o])
        $suite = $(if ($siens.Count -gt 5) { ' et {0} autre(s)' -f ($siens.Count - 5) } else { '' })
        Add-APrevoir $S (
            ('option « {0} » : coupée ici, alors que {1}{2} s''en servent. Sans elle, ils échoueront. L''activer ouvre une porte : ' +
                'mieux vaut les récrire ; sinon sp_configure ''show advanced options'', 1; RECONFIGURE; sp_configure ''{0}'', 1; ' +
                'RECONFIGURE;') -f $o, ((@($siens | Select-Object -First 5)) -join ', '), $suite
        )
    }
}

function Show-ServiceAgent {
    <#
       Dit si SQL Server Agent est arrêté, ou ne démarre pas tout seul : aucun travail ne partirait après un redémarrage.
       Pourquoi : l'édition Express accepte les travaux dans msdb, mais n'a pas l'Agent qui les lance.
    #>
    param($Connexion, $Infos, $S)
    if ([string]$Infos.edition -like 'Express*') {
        Add-APrevoir $S 'édition Express : elle n''a pas SQL Server Agent. Les travaux y seront créés, aucun ne partira.'
        return
    }
    foreach ($x in @(
            Invoke-Requete $Connexion '
                SELECT s.servicename AS nom, s.startup_type AS demarrage, s.status AS etat
                FROM sys.dm_server_services AS s
                WHERE UPPER(s.filename) LIKE N''%SQLAGENT%'';'
        )) {
        # 2 : démarrage automatique ; 4 : en marche.
        if ([int]$x.demarrage -eq 2 -and [int]$x.etat -eq 4) { continue }
        Add-APrevoir $S (
            'service « {0} » : {1}, {2}. Le mettre en démarrage automatique avant la bascule.' -f
                $x.nom,
                $(if ([int]$x.etat -eq 4) { 'en marche' } else { 'arrêté' }),
                $(if ([int]$x.demarrage -eq 2) { 'démarrage automatique' } else { 'ne démarre pas tout seul' })
        )
    }
}

function Show-IntegrationServices {
    <#
       Dit si Integration Services manque sur ce serveur alors que des paquets ou des plans de maintenance sont repris.
       Lit      : la clé du service Windows MsDtsServer<version>, par xp_regread.
       Pourquoi : SQL Server 2025 accepte plans et paquets sans lui, puis les sept tâches des plans de maintenance échouent
                  toutes, sauvegarde comprise. Installé, elles passent toutes (essayé au banc le 30/12/2026).
    #>
    param($Connexion, $Export, $Infos, $S)
    $concernes = @(
        $Export.Elements | Where-Object {
            ('paquet SSIS', 'sous-plan de maintenance' -contains $_.Type -and $_.Mode -ne 'manuel') -or
            ($_.Type -eq 'étape' -and [string]$_.Proprietes['sous-système'] -eq 'SSIS')
        }
    )
    if (-not $concernes.Count) { return }
    $service = 'MsDtsServer{0}0' -f $Infos.majeure
    $sql = (
        'DECLARE @v nvarchar(512); EXEC master.dbo.xp_regread N''HKEY_LOCAL_MACHINE'', ' +
        'N''SYSTEM\CurrentControlSet\Services\{0}'', N''ImagePath'', @v OUTPUT, N''no_output''; ' +
        'SELECT CASE WHEN @v IS NULL THEN 0 ELSE 1 END AS present;'
    ) -f $service
    try { $present = Get-Scalaire $Connexion $sql } catch { $present = $null }
    if ($present -eq 1) { return }
    $plans = @($concernes | Where-Object { $_.Type -eq 'sous-plan de maintenance' }).Count
    $constat = $(
        if ($null -eq $present) { 'présence impossible à lire sur ce serveur' }
        else { 'pas installé sur ce serveur (service {0} absent)' -f $service }
    )
    $effet = $(
        if ($plans) { 'toutes les tâches des plans de maintenance échouent, sauvegardes comprises ({0} sous-plan(s))' -f $plans }
        else { 'une partie des paquets SSIS échoue à son premier lancement' }
    )
    Add-APrevoir $S (
        'Integration Services : {0}. Sans lui, {1}. L''installer, puis EXEC msdb.dbo.sp_verify_subsystems 1;' -f
            $constat, $effet
    )
}

function Show-RedemarrageAgent {
    <#
       Demande de redémarrer l'Agent si un de ses réglages vient de changer, ou va changer.
       Pourquoi : il ne les lit qu'à son démarrage. La messagerie serait réglée, relue conforme, et muette (relecture, D12).
    #>
    param($Export, $S, [switch]$Executer)
    $touches = @(
        $Export.Elements | Where-Object {
            $_.Type -eq 'réglage de l''Agent' -and $_.Lot -gt 0 -and
            ($S.Faits.ContainsKey($_.Numero) -or (-not $Executer -and $S.Ecarts.ContainsKey($_.Numero)))
        }
    )
    if (-not $touches.Count) { return }
    Add-APrevoir $S (
        ('service « SQL Server Agent » : le redémarrer {0}. Il ne lit ses réglages, messagerie comprise, ' +
            'qu''à son démarrage : sans cela, aucune notification ne partira.') -f
            $(if ($Executer) { 'maintenant' } else { 'après l''import' })
    )
}

function Show-FuseauHoraire {
    <# Dit si les deux serveurs n'ont pas le même décalage horaire : les travaux partiraient à une autre heure. #>
    param($Export, $Infos, $S)
    $avant = [regex]::Match([string]$Export.Source['heure'], '[+-]\d\d:\d\d$').Value
    $apres = [regex]::Match([string]$Infos.heure, '[+-]\d\d:\d\d$').Value
    if (-not $avant -or -not $apres -or $avant -eq $apres) { return }
    Add-APrevoir $S (
        ('fuseau horaire : l''ancien serveur était à UTC{0} le jour de l''export, celui-ci est à UTC{1}. Les travaux ' +
            'partiraient à une autre heure, sauf si ce n''est que le changement d''heure.') -f $avant, $apres
    )
}

function Show-MessagesMuets {
    <#
       Dit quelles alertes resteraient muettes parce que leur message n'est pas écrit dans le journal Windows de ce serveur.
       Pourquoi : l'ancien serveur avait pu le rendre journalisé (sp_altermessage). C'est un réglage de master, qui ne voyage
                  pas avec msdb (relecture, D6).
    #>
    param($Connexion, $Export, $S)
    foreach ($e in $Export.Elements) {
        if ($e.Type -ne 'alerte' -or [string]$e.Proprietes['message journalisé'] -ne '1') { continue }
        $ici = Get-Scalaire $Connexion '
            SELECT MAX(CONVERT(int, m.is_event_logged))
            FROM sys.messages AS m
            WHERE m.message_id = CONVERT(int, @m);' @{ m = [string]$e.Origine['message'] }
        if ([string]$ici -ne '0') { continue }
        Add-APrevoir $S (
            ('alerte « {0} » : son message « {1} » n''est pas écrit dans le journal Windows ici, elle resterait muette. ' +
                'EXEC sp_altermessage {1}, ''WITH_LOG'', ''true'';') -f
                (ConvertTo-Affichage $e.Nom), $e.Origine['message']
        )
    }
}

function Show-DeclencheursCoupes {
    <#
       Dit quels déclencheurs DDL, actifs sur l'ancien serveur, sont coupés sur celui-ci, avec l'ordre qui les active.
       Pourquoi : ils naissent coupés, car leur code s'exécute avec les droits de qui change msdb, l'import compris. Les activer sans
                  les avoir lus donnerait vos droits à qui les a écrits (audit de sécurité, S16).
    #>
    param($Connexion, $Export, $S)
    $voulus = @(
        $Export.Elements | Where-Object { $_.Type -eq 'déclencheur DDL de msdb' -and $_.Origine -and [int]$_.Origine['ddl_actif'] -eq 1 }
    )
    if (-not $voulus.Count) { return }
    $coupes = @(
        Invoke-Requete $Connexion '
            SELECT t.name AS nom
            FROM sys.triggers AS t
            WHERE t.parent_class = 0 AND t.is_ms_shipped = 0 AND t.is_disabled = 1;' |
            ForEach-Object { if ($_) { [string]$_.nom } }
    )
    foreach ($e in $voulus) {
        $nom = [string]$e.Cles[1]
        if ($coupes -cnotcontains $nom) { continue }
        Add-APrevoir $S (
            ('déclencheur DDL de msdb « {0} » : il est coupé ici, exprès. Actif sur l''ancien serveur, il s''exécute avec les droits de ' +
                'qui change msdb. À relire avant de l''activer (97-declencheurs-ddl.sql), puis, dans msdb : {1}') -f
                (ConvertTo-NomCite $nom), (Get-OrdreActivation $nom)
        )
    }
}

function Get-OrdreActivation {
    <#
       Rend l'ordre T-SQL qui active un déclencheur DDL de msdb.
       Pourquoi : un nom qui porte autre chose que des lettres, des chiffres, des blancs, « _ », « . » ou « - » ne se copie pas sans
                  risque dans une commande. Le chemin dans SSMS est alors donné à la place.
    #>
    param([string]$Nom)
    if ($Nom -notmatch '^[\p{L}\p{Nd} _.-]+\z') { return 'dans SSMS, Programmability, Database Triggers, Enable.' }
    return ('ENABLE TRIGGER [{0}] ON DATABASE;' -f $Nom)
}
#endregion 53-Import-Hors-Msdb

#region 54-Import-Retour
<#
    54-Import-Retour.ps1 : le retour en arrière (Import-Msdb -Annuler).

    Retire ce que CE script a créé, d'après le journal d'état, et remet les réglages à leur valeur d'avant. Rien d'autre n'est
    touché : ce qui existait avant l'import, ce que vous avez ajouté depuis, ou un travail, une alerte, une stratégie que vous avez
    changés depuis, restent.

    Ce que l'import a créé est reconnu à son identifiant quand SQL Server lui en donne un : renommé depuis, il est retrouvé ;
    supprimé puis recréé à la main, il n'est plus à nous. Sur un serveur revenu à un instantané, ou cloné, un petit numéro ne prouve
    rien : 34-Preuves.ps1 dit ce qui est sûr, et le reste est laissé (relecture 1.2, T1). Un élément dont autre chose dépend encore est
    laissé en place, et c'est dit. Rien n'est jamais sauté sans un mot (3e relecture, R7 à R9).

    Les compteurs de $r : Faits, Rates (refusés par SQL Server), Gardes (laissés, car changés ou employés par un ajout à vous, ou en
    attente d'un accord : relancer plus tard les retirera), ARegarder (plus là, recréés, ou sans preuve : à vous de juger).

    Chargé par 00-Charger.ps1. Ce fichier ne fait rien seul.
#>

function Invoke-RetourArriere {
    <#
       Défait l'import, ou simule de le défaire.
       Lit      : le journal d'état de ce dossier pour ce serveur, puis toute la msdb de la cible.
       Écrit    : avec -Executer seulement : retire les éléments, dans l'ordre inverse de leur création ; remet les réglages ;
                  note chaque retrait, puis « annulé » si tout est parti. Sinon le journal garde ce qui reste : relancer la même
                  commande plus tard le retirera.
       Échoue   : journal d'un autre export, ou qu'un autre peut écrire ; import plus récent encore en place ; cible illisible ;
                  connexion perdue. Ce qui est déjà retiré le reste : relancer la même commande.
       -Accords : « jetons » pour remettre le remplacement des jetons d'alerte.
    #>
    param($Connexion, $Export, $Infos, [string[]]$Accords = @(), [switch]$Executer)
    $script:Code = 0
    Test-JournalSur
    $autres = @(Get-AutresImports $Export)
    $lignes = @(Read-Etat)
    $j = Get-JournalARetirer $Export $lignes
    if (-not ($j.Crees.Count + $j.Reglages.Count)) {
        Write-Ligne 'Rien à annuler : aucun import noté dans ce dossier pour ce serveur.'
        Show-AutresImports $autres
        $script:Code = 1
        Write-Ligne 'FIN : retour en arrière terminé, 0 élément retiré'
        return
    }
    Test-OrdreAnnulation $autres $j
    foreach ($x in @(Read-Inventaire -Connexion $Connexion -Infos $Infos)) {
        throw ('Cible illisible, famille {0} : {1}' -f $x.Famille, $x.Message)
    }
    $r = [pscustomobject]@{
        Faits = 0
        Rates = 0
        Gardes = 0
        ARegarder = 0
        ARevoir = (New-Object System.Collections.Generic.List[object])
        Presents = (Get-NomsPresents)
        Actuel = $script:Elements.ToArray()
        Autres = (Get-NonConformes $Export $script:Elements.ToArray())
        Renommes = @{}
        Changes = @{}
        Notres = @()
        AgentArrete = $false
        EnAttente = 0
    }
    Set-DebutsNonConformes $Export $j $r.Actuel
    Set-Renommes $Connexion $j $r
    Set-Changes $Connexion $j $r
    Show-SansPreuve $j
    if ($Executer) { Add-Prouves $lignes }
    if (@($j.Reglages | Where-Object { $_.Element.Type -eq 'réglage de l''Agent' }).Count) {
        Test-AgentArrete $Connexion $r 'la même commande, qui remettra ce qui manque'
    }
    # Réglages d'abord : l'Agent ne doit plus citer un profil ou un opérateur qui va disparaître.
    foreach ($x in $j.Reglages) { Restore-Reglage $Connexion $x $r $Accords -Executer:$Executer }
    if ($r.EnAttente) {
        Write-Ligne (
            'NON REMIS {0} réglage(s) de l''Agent : il est arrêté sur ce serveur. Le démarrer, puis relancer la même commande.' -f
                $r.EnAttente
        )
    }
    for ($i = $j.Crees.Count - 1; $i -ge 0; $i--) {
        try { Remove-ElementImporte $Connexion $j.Crees[$i] $r -Executer:$Executer }
        catch {
            # Une question restée sans réponse (verrou, par exemple) : cet élément reste, les autres continuent. Mais un journal qui ne
            # s'écrit plus arrête tout : la suite ne serait notée nulle part.
            if ((Test-ErreurFichier $_) -or -not (Test-ConnexionVive $Connexion)) { throw }
            $r.Rates++
            Write-Ligne ('NON RETIRÉ {0} : {1}' -f (Get-NomAffiche $j.Crees[$i].Element), (Get-MessageErreur $_))
        }
    }
    if ($r.ARevoir.Count) { Test-RefusRetrait $Connexion $Infos $r }

    Show-CopieRestante $lignes $Export
    if ($Executer -and -not $r.Rates -and -not $r.Gardes) { Add-Etat 'annulé' 0 }
    Show-AutresImports $autres
    Show-BilanRetour $r $autres.Count -Executer:$Executer
}

function Show-BilanRetour {
    <# Écrit la dernière ligne et fixe le code de sortie : 1 s'il reste quelque chose à faire, à regarder ou à annuler ailleurs. #>
    param($R, [int]$Autres, [switch]$Executer)
    if ($R.Gardes) {
        Write-Ligne ('Ce qui est laissé en place a été changé par vous depuis l''import, sert à ce que vous avez ajouté, ou attend votre ' +
            'accord. Pour le retirer aussi : supprimer d''abord ce qui est à vous, puis relancer la même commande.')
    }
    $suite = ''
    if ($R.Gardes) { $suite += ', {0} laissé(s) en place' -f $R.Gardes }
    if ($R.ARegarder) { $suite += ', {0} à regarder' -f $R.ARegarder }
    if ($Autres) { $suite += ', import encore en place dans {0} autre(s) dossier(s)' -f $Autres }
    if ($R.Rates -or $suite) { $script:Code = 1 }
    Write-Ligne (
        'FIN : retour en arrière terminé, {0} élément(s) {1}, {2} en échec{3}' -f
            $R.Faits, $(if ($Executer) { 'traité(s)' } else { 'à traiter' }), $R.Rates, $suite
    )
}

function Show-CopieRestante {
    <#
       Rappelle ce que le retour en arrière ne retire pas : la copie de l'ancienne msdb, et le dossier d'export.
       Pourquoi : si la migration est abandonnée, ils gardent des courriels et des commandes que plus personne ne surveille.
    #>
    param([object[]]$Lignes = @(), $Export)
    foreach ($n in @($Lignes | Where-Object { $_['action'] -eq 'copie' } | ForEach-Object { [string]$_['nom'] } | Select-Object -Unique)) {
        Write-Ligne ('RESTE la copie de l''ancienne msdb, « {0} ». À supprimer à la main si la migration est abandonnée : DROP DATABASE [{0}];' -f $n)
    }
    Write-Ligne ('RESTE le dossier d''export, {0} : il décrit tout l''ancien serveur. À supprimer quand il ne sert plus.' -f $Export.Dossier)
}

function Show-AutresImports {
    <# Nomme les autres dossiers d'export dont l'import est encore en place ici : -Annuler ne défait que le sien. #>
    param([object[]]$Autres = @())
    foreach ($x in $Autres) {
        Write-Ligne (
            'Un import est aussi noté dans {0} : ce qu''il a créé est encore là. Relancer -Annuler avec ce dossier.' -f $x.Dossier
        )
    }
}

function Test-OrdreAnnulation {
    <#
       Refuse d'annuler un import tant qu'un plus récent a encore un réglage que celui-ci avait posé aussi.
       Pourquoi : le second a noté, comme valeur d'avant, celle que le premier avait posée. Défaits dans le mauvais ordre, les
                  réglages ne reviendraient pas à leur vraie valeur d'origine (3e relecture, R2). Sans réglage commun, l'ordre ne change
                  rien : refuser bloquerait les deux, l'un attendant l'autre (relecture 1.2, T8).
       -Journal : ce que rend Get-JournalARetirer.
    #>
    param([object[]]$Autres = @(), $Journal)
    $siens = @($Journal.Reglages | ForEach-Object { $_.Element.Type + '|' + $_.Element.Nom })
    foreach ($x in $Autres) {
        if ([string]::CompareOrdinal([string]$x.Quand, $Journal.Quand) -le 0) { continue }
        if (-not @($x.Reglages | Where-Object { $siens -ccontains $_ }).Count) {
            Write-Ligne (
                ('ATTENTION : un import plus récent, noté dans {0}, est encore en place. Aucun réglage ne leur est commun : l''ordre ne ' +
                    'change rien, le retour en arrière continue.') -f $x.Dossier
            )
            continue
        }
        throw (
            ('un import plus récent est encore en place, noté dans {0}. L''annuler d''abord, avec ce dossier-là, puis relancer ' +
                'celui-ci : dans l''autre ordre, les réglages ne retrouveraient pas leur valeur d''origine. Rien n''a été changé.') -f
                $x.Dossier
        )
    }
}

function Get-JournalARetirer {
    <#
       Rend ce que le journal dit être à nous : Crees, les éléments dans l'ordre de leur création, avec leurs identifiants ;
       Reglages, avec leur valeur d'avant et celle posée ; Quand, l'heure de la dernière création.
         Dans Crees : Identites, celles du lancement le mieux prouvé ; Preuve, « oui », « non » ou « » ; Constat, l'empreinte relevée à
         la fin de l'import ; Autre et Change, posés plus tard.
       Pourquoi : est à nous ce qui a été noté « fait », ou un « début » resté sans suite (coupure). Un « échec » n'a rien créé, et
                  un « retiré » n'est plus là. Un objet refusé puis rejoué compte à l'heure où il a été créé : c'est l'ordre des
                  dépendances (3e relecture, R18).
       Échoue   : le journal ne correspond pas à cet export. Mieux vaut refuser que retirer le mauvais élément.
    #>
    param($Export, [object[]]$Lignes = @())
    $parNumero = @{}
    foreach ($e in $Export.Elements) { $parNumero[$e.Numero] = $e }
    $crees = [ordered]@{}
    $reglages = [ordered]@{}
    $quand = ''
    foreach ($x in $Lignes) {
        $action = [string]$x['action']
        if ('secret', 'prouvé', 'réactivé', 'copie' -contains $action) { continue }
        $numero = [int]$x['numero']
        $cle = [string]$numero
        $e = $parNumero[$numero]
        # Un compte remplacé par CORRESPONDANCES.csv change le nom d'un accès au proxy : celui noté à l'import compte.
        if ($e -and $e.Type -eq 'accès au proxy' -and $x.ContainsKey('cles')) {
            $e.Cles = @($x['cles'])
            $e.Nom = [string]$x['nom']
        }
        if (-not $e -or ($x.ContainsKey('nom') -and [string]$x['nom'] -cne $e.Nom)) {
            throw 'Le journal de l''import ne correspond pas à cet export : retour en arrière refusé.'
        }
        if ('fait', 'réglage' -contains $action) { $quand = [string]$x['quand'] }
        if ($action -eq 'remis') { $reglages.Remove($cle) }
        elseif ('réglage', 'réglé' -contains $action) {
            # La première valeur notée est celle d'avant l'import ; une relance noterait la nôtre. Sauf si le serveur est revenu en
            # arrière entre les deux : c'est alors la seconde.
            $perime = $reglages.Contains($cle) -and $reglages[$cle].Preuve -eq 'non' -and $x['preuve'] -ne 'non'
            if (-not $reglages.Contains($cle) -or $perime) {
                $reglages[$cle] = [pscustomobject]@{ Element = $e; Avant = $x['avant']; Apres = $null; Preuve = '' }
            }
            $reglages[$cle].Preuve = [string]$x['preuve']
            if ($action -eq 'réglé') { $reglages[$cle].Apres = $x['apres'] }
        }
        elseif ($action -eq 'retiré') { $crees.Remove($cle) }
        elseif ($action -eq 'vu') { if ($crees.Contains($cle)) { $crees[$cle].Constat = [string]$x['constat'] } }
        else {
            $c = $crees[$cle]
            if (-not $c) {
                $c = [pscustomobject]@{
                    Element = $e
                    Notees = @()
                    Identites = @()
                    Preuve = ''
                    Constat = ''
                    Fait = $false
                    Dernier = ''
                    Remplace = ''
                    Autre = $false
                    Change = $false
                }
            }
            $c.Dernier = $action
            if ($action -ne 'échec') { $c.Notees += [pscustomobject]@{ Id = [string]$x['identite']; Preuve = [string]$x['preuve'] } }
            if ($action -eq 'fait') {
                $c.Fait = $true
                $c.Constat = ''
                $crees.Remove($cle)
                if ($x['remplace']) { $c.Remplace = [string]$x['remplace'] }
            }
            $crees[$cle] = $c
        }
    }
    foreach ($c in $crees.Values) {
        foreach ($p in 'oui', '', 'non') {
            $siennes = @($c.Notees | Where-Object { $_.Preuve -eq $p })
            if (-not $siennes.Count) { continue }
            $c.Preuve = $p
            $c.Identites = @($siennes | ForEach-Object { $_.Id } | Where-Object { $_ } | Select-Object -Unique)
            break
        }
    }
    return [pscustomobject]@{
        Crees = @($crees.Values | Where-Object { $_.Fait -or $_.Dernier -eq 'début' })
        Reglages = @($reglages.Values)
        Quand = $quand
    }
}

function Set-DebutsNonConformes {
    <#
       Repère, parmi les éléments restés à « début », ceux que la cible porte autrement que l'export : ils ne sont pas à nous.
       Pourquoi : la connexion est tombée pendant leur création, et SQL Server a pu tout annuler. Si vous avez ensuite créé le
                  vôtre sous le même nom, le retirer serait détruire votre travail (3e relecture, R9). Conforme en tout, étapes
                  et horaires compris, c'est celui de l'import. Sauf s'il est actif : l'import crée tout désactivé (relecture 1.2).
    #>
    param($Export, $Journal, [object[]]$Actuel)
    $debuts = @($Journal.Crees | Where-Object { -not $_.Fait })
    if (-not $debuts.Count) { return }
    $autres = Get-NonConformes $Export $Actuel
    $actifs = Get-ActifsIci $Actuel
    foreach ($c in $debuts) {
        $c.Autre = (Test-NonConforme $autres $c.Element) -or $actifs.Contains($c.Element.Type + '|' + $c.Element.Nom)
    }
}

function Set-Renommes {
    <#
       Retient les profils, comptes de courriel et proxys de l'import que vous avez renommés : « genre|ancien nom » -> nom d'aujourd'hui.
       Pourquoi : leurs accès et leurs liens suivent le nouveau nom. Cherchés sous l'ancien, ils seraient crus partis, et le profil
                  resterait (relecture 1.2, T6).
    #>
    param($Connexion, $Journal, $R)
    foreach ($c in $Journal.Crees) {
        if ('profil de courriel', 'compte de courriel', 'proxy' -notcontains $c.Element.Type -or $c.Preuve -ne 'oui') { continue }
        foreach ($id in $c.Identites) {
            $x = Find-ElementImporte $Connexion $c.Element $id $R.Presents
            if ($x.Etat -eq 'renommé') { $R.Renommes[$c.Element.Type + '|' + $c.Element.Nom] = $x.Element.Nom }
        }
    }
}

# Éléments dont le nom contient celui d'un autre : le genre de cet autre, à son rang dans les clés.
$script:NomsPortes = @{
    'compte du profil' = @('profil de courriel', 'compte de courriel')
    'accès au profil' = @('profil de courriel')
    'sous-système du proxy' = @('proxy')
    'accès au proxy' = @('proxy')
}

function Get-ElementDAujourdhui {
    <# Rend l'élément sous le nom qu'il porte maintenant, si le profil, le compte ou le proxy dont il dépend a été renommé. #>
    param($E, $R)
    if (-not $R.Renommes.Count -or -not $script:NomsPortes.ContainsKey([string]$E.Type)) { return $E }
    $genres = $script:NomsPortes[[string]$E.Type]
    $n = $E.PSObject.Copy()
    $n.Cles = @($E.Cles)
    for ($i = 0; $i -lt $genres.Count; $i++) {
        $neuf = $R.Renommes[$genres[$i] + '|' + [string]$E.Cles[$i]]
        if ($neuf) { $n.Cles[$i] = $neuf }
    }
    $n.Nom = '{0} / {1}' -f $n.Cles[0], $n.Cles[$n.Cles.Count - 1]
    return $n
}

# Éléments qui citent un autre élément par son nom : la rubrique, et le genre de cet autre. Une notification le cite dans son nom même.
$script:NomsCites = @{
    'travail' = @{ 'catégorie' = 'JOB' }
    'alerte' = @{ 'catégorie' = 'ALERT'; 'travail' = 'travail' }
    'étape' = @{ 'proxy' = 'proxy' }
    'notification' = @{}
}

function Get-ActuelSousAnciensNoms {
    <#
       Rend l'inventaire du jour, où les opérateurs, catégories, proxys et travaux de l'import que vous avez renommés reprennent leur
       ancien nom là où d'autres les citent.
       Pourquoi : renommer le seul opérateur changerait l'empreinte de chaque travail qu'il prévient. Tous passeraient pour adaptés, et
                  rien ne partirait (relecture 1.4, G).
    #>
    param($Connexion, $Journal, $R)
    $anciens = @{ 'opérateur' = @{}; 'proxy' = @{}; 'travail' = @{}; 'JOB' = @{}; 'ALERT' = @{}; 'OPERATOR' = @{} }
    $n = 0
    foreach ($c in $Journal.Crees) {
        $genre = [string]$c.Element.Type
        if ('opérateur', 'catégorie', 'proxy', 'travail' -notcontains $genre -or $c.Preuve -ne 'oui') { continue }
        $rang = $script:Identites[$genre].Rang
        foreach ($id in $c.Identites) {
            $x = Find-ElementImporte $Connexion $c.Element $id $R.Presents
            if ($x.Etat -ne 'renommé') { continue }
            $sorte = $(if ($genre -eq 'catégorie') { [string]$c.Element.Cles[0] } else { $genre })
            if (-not $anciens.ContainsKey($sorte)) { continue }
            $anciens[$sorte][[string]$x.Element.Cles[$rang]] = [string]$c.Element.Cles[$rang]
            $n++
        }
    }
    if (-not $n) { return $R.Actuel }
    foreach ($e in $R.Actuel) {
        if (-not $script:NomsCites.ContainsKey([string]$e.Type)) { $e; continue }
        $copie = $e.PSObject.Copy()
        # Rien n'est ajouté ni converti : une rubrique de plus, même vide, changerait l'empreinte.
        $p = [ordered]@{}
        foreach ($k in $e.Proprietes.Keys) { $p[$k] = $e.Proprietes[$k] }
        foreach ($k in $script:NomsCites[[string]$e.Type].Keys) {
            $v = $anciens[$script:NomsCites[[string]$e.Type][$k]][[string]$p[$k]]
            if ($v) { $p[$k] = $v }
        }
        if ($e.Type -eq 'travail') {
            foreach ($k in 'courriel', 'récepteur', 'net send') {
                # « niveau/opérateur » : voir Get-TexteNotification.
                $m = [regex]::Match([string]$p[$k], '^(\d+/)([\s\S]+)$')
                $v = $(if ($m.Success) { $anciens['opérateur'][$m.Groups[2].Value] })
                if ($v) { $p[$k] = $m.Groups[1].Value + $v }
            }
        }
        elseif ($e.Type -eq 'notification') {
            $v = $anciens['opérateur'][$e.Nom.Substring([math]::Min($e.Parent.Length + 3, $e.Nom.Length))]
            if ($v) { $copie.Nom = '{0} / {1}' -f $e.Parent, $v }
        }
        $copie.Proprietes = $p
        $copie
    }
}

function Set-Changes {
    <#
       Repère les éléments de l'import que vous avez changés depuis ($script:TypesConstates), et retient dans $R les travaux qui vont
       partir (Notres) et les éléments qui restent (Changes).
       Pourquoi : l'empreinte notée à la fin de l'import est comparée à celle d'aujourd'hui. Un travail adapté est à vous : il reste, et
                  ce qu'il emploie aussi (relecture 1.2, T16).
       Sans empreinte : l'import a été coupé avant de la noter. L'élément est alors comparé à l'export (relecture 1.4, C). Renommé en
                  plus, rien ne dit s'il a changé aussi : il reste (relecture 1.6).
    #>
    param($Connexion, $Journal, $R)
    $constats = Get-Constats @(Get-ActuelSousAnciensNoms $Connexion $Journal $R)
    $partent = New-Object System.Collections.Generic.List[string]
    foreach ($c in $Journal.Crees) {
        $genre = [string]$c.Element.Type
        if ($script:TypesConstates -notcontains $genre -or $c.Autre) { continue }
        $noms = @(
            foreach ($id in $c.Identites) {
                $x = Find-ElementImporte $Connexion $c.Element $id $R.Presents
                if ('là', 'renommé' -contains $x.Etat) { $x.Element.Nom }
            }
        )
        if (-not $c.Identites.Count) { $noms = @($c.Element.Nom) }
        foreach ($nom in $noms) {
            $cle = $genre + '|' + $nom
            $adapte = $(
                if (-not $constats.ContainsKey($cle)) { $false }
                elseif ($c.Constat) { $constats[$cle] -cne $c.Constat }
                else { $c.Fait -and ($nom -cne $c.Element.Nom -or (Test-NonConforme $R.Autres $c.Element)) }
            )
            if ($adapte) {
                $c.Change = $true
                $R.Changes[$genre + '|' + $c.Element.Nom] = $nom
            }
            elseif ($genre -eq 'travail') { $partent.Add($nom) }
        }
    }
    $R.Notres = $partent.ToArray()
}

function Show-SansPreuve {
    <# Prévient, une fois, si les travaux créés par un lancement de l'import ont tous disparu : rien de ce qu'il a noté n'est alors sûr. #>
    param($Journal)
    $douteux = @($Journal.Crees | Where-Object { $_.Preuve -eq 'non' }) + @($Journal.Reglages | Where-Object { $_.Preuve -eq 'non' })
    if (-not $douteux.Count) { return }
    Write-Ligne ('ATTENTION : aucun des travaux que cet import a créés n''est sur ce serveur. Il a pu être remis à un état d''avant ' +
        '(instantané, sauvegarde de msdb) ou être cloné, ou vous les avez supprimés. Sans cette preuve, ce qui porte le nom d''un élément ' +
        'de l''import est peut-être à vous : il est laissé en place, et cité. Le retirer à la main s''il vient de l''import.')
}

function Add-Prouves {
    <#
       Note quels lancements de l'import sont prouvés, avant de retirer quoi que ce soit.
       Pourquoi : la preuve, ce sont les travaux. Une fois retirés, un second -Annuler ne l'aurait plus.
    #>
    param([object[]]$Lignes = @())
    $p = @(
        $Lignes | Where-Object { $_['preuve'] -eq 'oui' -and $_['action'] -eq 'fait' } | ForEach-Object { [string]$_['passage'] } |
            Select-Object -Unique
    )
    if ($p.Count) { Add-Etat 'prouvé' 0 @{ passages = $p } }
}

function Get-NomsPresents {
    <#
       Rend l'ensemble « genre|nom » de ce qui est sur la cible, d'après le dernier inventaire lu.
       Pourquoi : comparés lettre pour lettre. « purge », créé par l'administrateur, n'est pas notre « Purge ».
    #>
    $r = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
    foreach ($x in $script:Elements) { [void]$r.Add($x.Type + '|' + $x.Nom) }
    return , $r
}

function Restore-Reglage {
    <#
       Remet un réglage à sa valeur d'avant l'import, et montre les deux. Un refus est affiché et compté ; le reste continue.
       Laisse   : un réglage que vous avez changé depuis l'import ; le remplacement des jetons d'alerte, sans votre accord.
    #>
    param($Connexion, $X, $R, [string[]]$Accords = @(), [switch]$Executer)
    $e = $X.Element
    $nom = Get-NomAffiche $e
    $ici = @($R.Actuel | Where-Object { $_.Type -ceq $e.Type -and $_.Nom -ceq $e.Nom })
    $valeurs = $(if ($ici.Count) { $ici[0].Proprietes } else { $null })
    if ($valeurs -and -not (Get-TexteReglage $valeurs $X.Avant)) { return }
    if ($X.Preuve -eq 'non') {
        $R.ARegarder++
        Write-Ligne ('LAISSÉ EN PLACE {0} : rien ne prouve que sa valeur vienne de l''import.' -f $nom)
        return
    }
    # Refusé, ou coupé avant la fin : la valeur posée n'a pas été notée. Seule celle de l'export peut venir de nous (relecture 1.2, T15).
    $pose = $(if ($X.Apres) { $X.Apres } else { $e.Proprietes })
    if ($valeurs -and $pose -and (Get-TexteReglage $pose $valeurs)) {
        $R.ARegarder++
        Write-Ligne ('LAISSÉ EN PLACE {0} : changé depuis l''import ({1}). C''est votre choix, il est gardé.' -f
                $nom, (Get-TexteReglage $pose $valeurs))
        return
    }
    $quoi = Get-TexteReglage $(if ($valeurs) { $valeurs } else { $X.Apres }) $X.Avant
    if ($e.Nom -like 'alert_replace_runtime_tokens*' -and [string]$X.Avant['valeur'] -eq '1' -and $Accords -notcontains 'jetons') {
        $R.Gardes++
        Write-Ligne (
            ('NON REMIS sans votre accord (-AvecJetonsAlerte) : {0}. Actif, il laisse un texte du journal Windows entrer dans une ' +
                'commande.') -f $nom
        )
        return
    }
    # L'opérateur de secours se règle par une autre procédure, qui marche même quand l'Agent est arrêté (relecture 1.2, T18).
    if ($R.AgentArrete -and $e.Type -eq 'réglage de l''Agent' -and $e.Nom -notlike 'AlertFailSafeOperator*') {
        $R.Rates++
        $R.EnAttente++
        return
    }
    $l = New-LotReglage $e.Type $e.Nom $X.Avant
    if (-not $l) { return }
    if (-not $Executer) {
        $R.Faits++
        Write-Ligne ('À REMETTRE {0} : {1}' -f $nom, $quoi)
        return
    }
    try {
        Invoke-Lot $Connexion (ConvertTo-TexteLot $l -SansTransaction)
        $R.Faits++
        Add-Etat 'remis' $e.Numero @{ type = $e.Type; nom = $e.Nom }
        Write-Ligne ('REMIS {0} : {1}' -f $nom, $quoi)
    }
    catch {
        if (-not (Test-ConnexionVive $Connexion)) { throw ('connexion perdue : {0}' -f (Get-MessageErreur $_)) }
        $R.Rates++
        Write-Ligne ('NON REMIS {0} : {1}' -f $nom, (Get-MessageErreur $_))
    }
}

function Find-ElementImporte {
    <#
       Cherche sur la cible l'élément que l'import a créé.
       Rend     : Etat, « là », « renommé », « remplacé » (un autre porte son nom) ou « absent » ; Element, à retirer, sous son nom
                  d'aujourd'hui ; Sur, vrai si un identifiant l'a prouvé.
       -Identite : l'identifiant noté à la création, ou ''.
    #>
    param($Connexion, $E, [string]$Identite, $Presents)
    $la = $Presents.Contains($E.Type + '|' + $E.Nom)
    $rend = {
        param($Etat, $Element, $Sur)
        [pscustomobject]@{ Etat = $Etat; Element = $Element; Sur = $Sur }
    }
    if ($E.Type -like 'droit*') {
        if (Test-DroitPose $Connexion $E) { return (& $rend 'là' $E $true) }
        # Le compte lui-même a disparu : renommé, il a gardé ses droits (relecture 1.2, T21).
        $q = 'SELECT CASE WHEN DATABASE_PRINCIPAL_ID(@n) IS NULL THEN 0 ELSE 1 END;'
        return (& $rend 'absent' $E ([int](Get-Scalaire $Connexion $q @{ n = [string]$E.Cles[0] }) -gt 0))
    }
    $ou = $script:Identites[[string]$E.Type]
    if (-not $ou -or -not $Identite) { return (& $rend $(if ($la) { 'là' } else { 'absent' }) $E $false) }
    $nom = [string]$E.Cles[$ou.Rang]
    $q = 'SELECT COUNT(*) FROM {0} AS x WHERE CONVERT(varchar(36), x.{1}) = @i AND x.name = @n COLLATE Latin1_General_BIN2;' -f
        $ou.Table, $ou.Colonne
    if ([int](Get-Scalaire $Connexion $q @{ i = $Identite; n = $nom }) -gt 0) { return (& $rend 'là' $E $true) }
    $q = 'SELECT x.name AS nom FROM {0} AS x WHERE CONVERT(varchar(36), x.{1}) = @i;' -f $ou.Table, $ou.Colonne
    $trouve = @(Invoke-Requete $Connexion $q @{ i = $Identite })
    # Un credential ne se renomme pas : un autre a repris son numéro, le nôtre n'est plus là.
    if (-not $trouve.Count -or $E.Type -eq 'credential') { return (& $rend $(if ($la) { 'remplacé' } else { 'absent' }) $E $true) }
    $autre = $E.PSObject.Copy()
    $autre.Cles = @($E.Cles)
    $autre.Cles[$ou.Rang] = [string]$trouve[0].nom
    # Le nom complet d'un serveur central commence par le chemin de son groupe : seule la fin change.
    $autre.Nom = $autre.Cles[$ou.Rang]
    if ($E.Nom.EndsWith($nom, [System.StringComparison]::Ordinal)) {
        $autre.Nom = $E.Nom.Substring(0, $E.Nom.Length - $nom.Length) + $autre.Cles[$ou.Rang]
    }
    return (& $rend 'renommé' $autre $true)
}

function Test-DroitPose {
    <#
       Dit si un droit donné ou refusé par l'import est encore là, dans le même sens.
       Pourquoi : cherché par la cible, avec ses règles : DOM\Eve et DOM\eve y sont le même compte (3e relecture, R7). Et un
                  administrateur a pu refuser depuis ce que l'import avait donné : son refus reste.
    #>
    param($Connexion, $E)
    $c = @($E.Cles | ForEach-Object { [string]$_ })
    $n = Get-Scalaire $Connexion '
        SELECT COUNT(*)
        FROM sys.database_permissions AS p
        WHERE p.grantee_principal_id = DATABASE_PRINCIPAL_ID(CONVERT(nvarchar(128), @qui))
            AND CONVERT(nvarchar(10), p.class) = @classe
            AND p.permission_name = @droit COLLATE Latin1_General_CI_AS
            AND p.state IN (CASE WHEN @etat = N''DENY'' THEN ''D'' ELSE ''G'' END, CASE WHEN @etat = N''DENY'' THEN ''D'' ELSE ''W'' END)
            AND p.major_id = CASE @classe
                WHEN N''1'' THEN OBJECT_ID(QUOTENAME(CONVERT(nvarchar(128), @s)) + N''.'' + QUOTENAME(CONVERT(nvarchar(128), @o)))
                WHEN N''3'' THEN SCHEMA_ID(CONVERT(nvarchar(128), @s)) ELSE 0 END
            AND p.minor_id = CASE WHEN @k = N'''' THEN 0 ELSE COLUMNPROPERTY(
                OBJECT_ID(QUOTENAME(CONVERT(nvarchar(128), @s)) + N''.'' + QUOTENAME(CONVERT(nvarchar(128), @o))),
                CONVERT(nvarchar(128), @k), ''ColumnId'') END;' @{
        qui = $c[0]
        classe = $c[1]
        droit = $c[2]
        etat = [string]$E.Origine['etat']
        s = [string]$c[3]
        o = [string]$c[4]
        k = [string]$c[5]
    }
    return ([int]$n -gt 0)
}

function Remove-ElementImporte {
    <#
       Retire un élément créé par l'import, s'il est encore là ; sinon dit ce qu'il est devenu.
       Pourquoi : un travail du même nom qui est là n'est pas forcément le nôtre. Seul son identifiant le dit. Un refus est
                  gardé pour la fin : l'élément partira peut-être avec celui dont il dépend.
    #>
    param($Connexion, $C, $R, [switch]$Executer)
    $e = Get-ElementDAujourdhui $C.Element $R
    $nom = Get-NomAffiche $C.Element
    if ($C.Remplace) { $e.Origine['remplace'] = $C.Remplace }
    if ($C.Autre) {
        # Coupure : rien n'a été créé, ou l'élément qui porte ce nom est à vous.
        if (-not $R.Presents.Contains($e.Type + '|' + $e.Nom)) { return }
        $R.ARegarder++
        Write-Ligne (
            ('LAISSÉ EN PLACE {0} : l''import a été coupé à cet endroit, et celui de ce serveur n''est pas celui de l''export. Il ' +
                'est sans doute à vous. Si CORRESPONDANCES.csv y a remplacé un compte ou un chemin, c''est peut-être celui de l''import : le ' +
                'regarder, et le supprimer à la main s''il est de trop.') -f $nom
        )
        return
    }
    $siens = @($C.Identites)
    if (-not $siens.Count) { $siens = @(Get-IdentiteElement $Connexion $e) }
    $trouves = @(foreach ($id in $siens) {
            $x = Find-ElementImporte $Connexion $e ([string]$id) $R.Presents
            Add-Member -InputObject $x -NotePropertyName 'Identite' -NotePropertyValue ([string]$id)
            $x
        })
    $ici = @($trouves | Where-Object { 'là', 'renommé' -contains $_.Etat })
    if (-not $ici.Count) {
        if ($C.Preuve -ne 'non') { Show-ElementParti $e $trouves[0] $R }
        elseif ($R.Presents.Contains($e.Type + '|' + $e.Nom)) { Show-ElementIncertain $nom $R }
        return
    }
    foreach ($x in $ici) {
        if ($x.Etat -eq 'renommé') {
            $nom = '{0}, renommé depuis en « {1} »' -f (Get-NomAffiche $C.Element),
                (ConvertTo-Affichage $x.Element.Cles[$script:Identites[[string]$e.Type].Rang])
        }
        if (-not (Test-ElementSur $C $x $R)) {
            Show-ElementIncertain $nom $R
            continue
        }
        if ($C.Change) {
            Show-ElementChange $nom $x.Element $R -SansConstat:(-not $C.Constat)
            continue
        }
        $usage = Get-UsagePaquet $x.Element $R
        if ($usage) {
            $R.Gardes++
            Write-Ligne ('LAISSÉ EN PLACE {0} : encore employé par le travail « {1} », ajouté ou changé depuis l''import.' -f $nom, $usage)
            continue
        }
        $sql = Get-LotRetrait $x.Element $x.Identite
        if (-not $sql) {
            $R.Rates++
            Write-Ligne ('NON RETIRÉ {0} : à supprimer à la main.' -f $nom)
            continue
        }
        if (-not $Executer) {
            $R.Faits++
            Write-Ligne ('À RETIRER {0}' -f $nom)
            continue
        }
        Invoke-Retrait $Connexion $C.Element $x.Element $sql $nom $R
    }
}

function Test-ElementSur {
    <#
       Dit si l'élément trouvé vient bien de l'import.
       Pourquoi : l'identifiant d'un travail ou d'un horaire est unique au monde. Un petit numéro, ou un simple nom, ne vaut que si le
                  lancement qui l'a noté s'est déroulé dans cette msdb-ci. Quand rien ne permet de le dire (import sans aucun travail),
                  il faut le même nom et le même contenu que dans l'export (relecture 1.2, T1).
    #>
    param($C, $Trouve, $R)
    if ($script:IdentifiantsUniques -contains $C.Element.Type) { return $true }
    if ($C.Preuve -eq 'non') { return $false }
    if ($C.Preuve -ne '' -or -not $script:Identites.ContainsKey([string]$C.Element.Type)) { return $true }
    return ($Trouve.Etat -eq 'là' -and -not (Test-NonConforme $R.Autres $C.Element))
}

function Show-ElementIncertain {
    <# Dit qu'un élément est laissé en place, faute de preuve qu'il vienne de l'import. #>
    param([string]$Nom, $R)
    $R.ARegarder++
    Write-Ligne ('LAISSÉ EN PLACE {0} : rien ne prouve qu''il vienne de l''import, il est peut-être à vous. À retirer à la main sinon.' -f $Nom)
}

function Show-ElementChange {
    <#
       Dit qu'un élément que vous avez changé reste, et s'il est actif.
       -SansConstat : l'import a été coupé avant de noter son état. Il est alors comparé à l'export, et un compte ou un chemin remplacé
                      par CORRESPONDANCES.csv suffit à l'en éloigner : c'est dit.
    #>
    param([string]$Nom, $E, $R, [switch]$SansConstat)
    $R.Gardes++
    $pourquoi = $(
        if ($SansConstat) {
            'il n''est pas celui de l''export, et l''import a été coupé avant de noter son état. Il est sans doute changé par vous. Si ' +
            'CORRESPONDANCES.csv y a remplacé un compte ou un chemin, c''est peut-être celui de l''import : le regarder.'
        }
        else { 'vous l''avez changé depuis l''import.' }
    )
    Write-Ligne (
        'LAISSÉ EN PLACE {0} : {1}{2} Le supprimer à la main s''il ne sert plus.' -f $Nom, $pourquoi, (Get-MentionActif $E $R.Actuel)
    )
}

function Get-MentionActif {
    <#
       Rend une phrase si cet élément, laissé en place, est actif ici ; '' sinon.
       Pourquoi : l'ancien serveur va repartir. Le même traitement partirait des deux côtés.
    #>
    param($E, [object[]]$Actuel)
    if ('travail', 'alerte', 'stratégie' -notcontains $E.Type) { return '' }
    $n = @($Actuel | Where-Object { $_.Type -ceq $E.Type -and $_.Nom -ceq $E.Nom -and $_.Origine -and [int]$_.Origine['actif'] -eq 1 }).Count
    if ($n) { return ' Il est ACTIF ici : le couper avant de relancer l''ancien serveur.' }
    return ''
}

function Show-ElementParti {
    <#
       Dit ce qu'est devenu un élément que l'import avait créé et qui n'est plus là.
       Pourquoi : reconnu à son identifiant, il est supprimé à coup sûr : rien à faire. Reconnu à son seul nom, il a pu être
                  renommé : à vous de regarder (3e relecture, R7).
    #>
    param($E, $Trouve, $R)
    $nom = Get-NomAffiche $E
    if ($Trouve.Etat -eq 'remplacé') {
        $R.ARegarder++
        Write-Ligne (
            ('LAISSÉ EN PLACE {0} : celui que l''import avait créé n''est plus là. Celui-ci a été recréé depuis : il est à ' +
                'vous.') -f $nom
        )
        return
    }
    if ($Trouve.Sur) {
        Write-Ligne ('PLUS LÀ {0} : déjà retiré depuis l''import. Rien à faire.' -f $nom)
        return
    }
    $R.ARegarder++
    Write-Ligne ('PLUS LÀ {0} : supprimé ou renommé depuis l''import. S''il a été renommé, le retirer à la main.' -f $nom)
}

function Get-UsagePaquet {
    <#
       Rend le nom d'un travail qui reste et se sert de ce paquet SSIS ou de ce sous-plan de maintenance, ou ''.
       Pourquoi : un travail reste s'il n'est pas de l'import, ou si vous l'avez changé.
    #>
    param($E, $R)
    if ($E.Type -eq 'sous-plan de maintenance' -and $R.Changes) {
        return (ConvertTo-Affichage ([string]$R.Changes['travail|' + [string]$E.Proprietes['travail']]))
    }
    if ($E.Type -ne 'paquet SSIS') { return '' }
    foreach ($t in $R.Actuel) {
        if ($t.Type -ne 'travail' -or $R.Notres -ccontains $t.Nom -or -not $t.Origine) { continue }
        if (@($t.Origine['paquets']) -contains $E.Nom) { return (ConvertTo-Affichage $t.Nom) }
    }
    return ''
}

function Invoke-Retrait {
    <#
       Joue le retrait d'un élément et le note. Un refus de SQL Server est gardé pour la fin (Test-RefusRetrait).
       -E      : l'élément de l'export, tel que le journal le nomme.
       -Trouve : le même, sous son nom d'aujourd'hui.
    #>
    param($Connexion, $E, $Trouve, [string]$Sql, [string]$Nom, $R)
    try { Invoke-Lot $Connexion $Sql }
    catch {
        if (-not (Test-ConnexionVive $Connexion)) { throw ('connexion perdue : {0}' -f (Get-MessageErreur $_)) }
        $R.ARevoir.Add([pscustomobject]@{
                Element = $E
                Trouve = $Trouve
                Nom = $Nom
                Message = (Get-MessageErreur $_)
                Garde = (Test-RefusDependance $_)
            })
        return
    }
    $R.Faits++
    Add-Etat 'retiré' $E.Numero @{ type = $E.Type; nom = $E.Nom }
    Write-Ligne ('RETIRÉ {0}' -f $Nom)
}

function Test-RefusDependance {
    <#
       Dit si l'élément est resté parce qu'autre chose l'emploie encore.
       Pourquoi : les nôtres sont déjà partis quand vient son tour. Ce qui l'emploie a donc été ajouté depuis l'import : le
                  laisser est le bon résultat, pas un échec.
    #>
    param([Parameter(Mandatory = $true)]$Erreur)
    $e = Get-ErreurSql $Erreur
    if (-not $e) { return $false }
    return [bool]@($e.Errors | Where-Object { $script:RefusEmploye -contains $_.Number }).Count
}

function Test-RefusRetrait {
    <#
       Relit la cible et ne compte un refus que si l'élément est encore là : il a pu partir ensuite avec celui dont il
       dépendait (un accès au proxy part avec le proxy). Ce qui sert encore à autre chose n'est pas compté en échec.
       Pourquoi : cherché sous son nom d'aujourd'hui. Sous l'ancien, un opérateur renommé serait dit retiré alors qu'il est là
                  (relecture 1.2, T6).
       Échoue   : cible illisible. On ne dit pas « retiré » sans l'avoir vu.
    #>
    param($Connexion, $Infos, $R)
    foreach ($x in @(Read-Inventaire -Connexion $Connexion -Infos $Infos)) {
        throw ('Relecture impossible, famille {0} : {1}' -f $x.Famille, $x.Message)
    }
    $la = Get-NomsPresents
    foreach ($x in $R.ARevoir) {
        if (-not $la.Contains($x.Trouve.Type + '|' + $x.Trouve.Nom)) {
            $R.Faits++
            Add-Etat 'retiré' $x.Element.Numero @{ type = $x.Element.Type; nom = $x.Element.Nom }
            Write-Ligne ('RETIRÉ {0}, avec l''élément dont il dépendait' -f $x.Nom)
        }
        elseif ($x.Garde) {
            $R.Gardes++
            Write-Ligne ('LAISSÉ EN PLACE {0} : {1}{2}' -f $x.Nom, $x.Message, (Get-MentionActif $x.Trouve $script:Elements.ToArray()))
        }
        else {
            $R.Rates++
            Write-Ligne ('NON RETIRÉ {0} : {1}' -f $x.Nom, $x.Message)
        }
    }
}

# Numéro que nos contrôles donnent à leur refus : l'élément sert encore à autre chose, il reste.
$script:RefusGarde = 50006

# Le même refus, quand c'est SQL Server qui le donne : horaire partagé (14372), proxy d'une étape (14518), dossier SSIS qui n'est
# pas vide (14593), rôle qui a des membres (15144), propriétaire d'un schéma ou d'un rôle (15138, 15421), objet ou type cité par
# un autre (3729, 3732), condition ou catégorie d'une stratégie (34012), opérateur de secours de l'Agent (14504).
$script:RefusEmploye = $script:RefusGarde, 3729, 3732, 14372, 14504, 14518, 14593, 15138, 15144, 15421, 34012

# Retraits qui tiennent en un appel. {0}, {1}... : les morceaux du nom de l'élément, déjà écrits en T-SQL.
$script:RetraitsSimples = @{
    'compte du profil' = 'EXEC dbo.sysmail_delete_profileaccount_sp @profile_name = {0}, @account_name = {1};'
    'accès au profil' = 'EXEC dbo.sysmail_delete_principalprofile_sp @profile_name = {0}, @principal_name = {1};'
    'proxy' = 'EXEC dbo.sp_delete_proxy @proxy_name = {0};'
    'alerte' = 'EXEC dbo.sp_delete_alert @name = {0};'
    'condition' = 'EXEC dbo.sp_syspolicy_delete_condition @name = {0};'
    'cible de stratégie' = 'EXEC dbo.sp_syspolicy_delete_object_set @object_set_name = {0};'
    'stratégie' = 'EXEC dbo.sp_syspolicy_delete_policy @name = {0};'
    'ensemble de collecte' = 'EXEC dbo.sp_syscollector_delete_collection_set @name = {0};'
    'propriété étendue' = 'EXEC sys.sp_dropextendedproperty @name = {0};'
}

# Retraits par une instruction DDL, sur un nom en un seul morceau.
$script:RetraitsDdl = @{
    'rôle' = 'DROP ROLE'
    'utilisateur de msdb' = 'DROP USER'
    'route' = 'DROP ROUTE'
    'schéma ajouté' = 'DROP SCHEMA'
}

# Objets ajoutés, dont le nom a deux morceaux : schéma et nom.
$script:RetraitsObjets = @{
    'type ajouté' = 'TYPE'
    'séquence ajoutée' = 'SEQUENCE'
    'synonyme ajouté' = 'SYNONYM'
    'table ajoutée' = 'TABLE'
    'vue ajoutée' = 'VIEW'
    'procédure ajoutée' = 'PROCEDURE'
    'fonction ajoutée' = 'FUNCTION'
    'déclencheur ajouté' = 'TRIGGER'
}

function Get-LotRetrait {
    <#
       Rend le T-SQL qui retire UN élément créé par l'import, ou $null si ce genre ne se retire pas par script.
       -Identite : l'identifiant noté à la création, pour les genres où le nom ne suffit pas.
       Pourquoi : chaque nom repasse par Get-TexteLot et QUOTENAME, comme à la création. Aucun texte du journal d'état ne
                  devient du code.
    #>
    param($E, [string]$Identite)
    $l = New-Lot
    $noms = @($E.Cles | ForEach-Object { Get-TexteLot $l ([string]$_) 'nvarchar(256)' })
    $type = [string]$E.Type
    if ($script:RetraitsSimples.ContainsKey($type)) { $l.Corps.Add(($script:RetraitsSimples[$type] -f $noms)) }
    elseif ($script:RetraitsDdl.ContainsKey($type)) {
        Add-OrdreDynamique $l ($script:RetraitsDdl[$type] + ' ') @('QUOTENAME({0})' -f $noms[0])
    }
    elseif ($script:RetraitsObjets.ContainsKey($type)) {
        if ($E.Cles.Count -ne 2) { return $null }
        if ($type -eq 'table ajoutée') { Add-GardeTable $l $E $noms }
        Add-OrdreDynamique $l ('DROP ' + $script:RetraitsObjets[$type] + ' ') @(
            'QUOTENAME({0}) + N''.'' + QUOTENAME({1})' -f $noms[0], $noms[1]
        )
    }
    elseif ($type -like 'droit*') { Add-RetraitDroit $l $E $noms }
    elseif (-not (Add-RetraitParticulier $l $E $noms $Identite)) { return $null }
    return (ConvertTo-TexteLot $l)
}

function Add-Garde {
    <#
       Ajoute au lot un contrôle : si la requête rend une ligne, le lot s'arrête et l'élément reste.
       Pourquoi : les nôtres sont déjà retirés quand vient le tour de celui-ci. Ce qui l'emploie encore a donc été ajouté
                  depuis (relecture, D15). SQL Server, lui, supprimerait un opérateur avec toutes ses notifications.
    #>
    param($Lot, [string]$Requete, [string]$Par)
    $Lot.Corps.Add((
            'IF EXISTS ({0}) THROW {1}, N''encore employé par {2}.'', 1;' -f
                $Requete, $script:RefusGarde, $Par.Replace("'", "''")
        ))
}

function Add-GardeProxy {
    <#
       Laisse les sous-systèmes et les accès d'un proxy qu'une étape emploie encore.
       Pourquoi : les procédures de Microsoft les retirent sans regarder. Le proxy resterait, vide, et le travail qui s'en sert, le vôtre
                  peut-être, échouerait (relecture 1.4, J).
    #>
    param($Lot, [string]$Proxy)
    Add-Garde $Lot (
        'SELECT 1 FROM dbo.sysjobsteps AS s JOIN dbo.sysproxies AS p ON p.proxy_id = s.proxy_id WHERE p.name = {0}' -f $Proxy
    ) 'un travail ajouté ou changé depuis l''import'
}

function Add-GardeTable {
    <# Laisse en place une table ajoutée qui a reçu des lignes depuis l'import. #>
    param($Lot, $E, [string[]]$Noms)
    $m = [regex]::Match([string]$E.Proprietes['données'], '^(\d+) ligne\(s\), [0-9A-F]')
    $n = $(if ($m.Success) { [int]$m.Groups[1].Value } else { 0 })
    $Lot.Corps.Add((
            ('IF (SELECT SUM(p.rows) FROM sys.partitions AS p WHERE p.object_id = OBJECT_ID(QUOTENAME({0}) + N''.'' + ' +
                'QUOTENAME({1})) AND p.index_id IN (0, 1)) > {2} THROW {3}, ' +
                'N''elle a reçu des lignes depuis l''''import.'', 1;') -f $Noms[0], $Noms[1], $n, $script:RefusGarde
        ))
}

function Add-RetraitDroit {
    <#
       Retire un droit donné ou refusé par l'import : REVOKE, sur la base, un schéma, un objet ou une colonne.
       Si ce refus avait pris la place d'un droit que Microsoft donne d'origine, ce droit est rendu dans le même lot (3e relecture,
       R4) : sans cela, le rôle n'aurait plus ni l'un ni l'autre.
    #>
    param($Lot, $E, [string[]]$Noms)
    # Cles : bénéficiaire, classe (0 base, 1 objet, 3 schéma), droit, schéma, objet, colonne.
    $c = @($E.Cles | ForEach-Object { [string]$_ })
    $sur = "N''"
    if ($c[1] -eq '1') {
        $sur = 'N'' ON '' + QUOTENAME({0}) + N''.'' + QUOTENAME({1})' -f $Noms[3], $Noms[4]
        if ($c[5]) { $sur += ' + N'' ('' + QUOTENAME({0}) + N'')''' -f $Noms[5] }
    }
    elseif ($c[1] -eq '3') { $sur = 'N'' ON SCHEMA::'' + QUOTENAME({0})' -f $Noms[3] }
    $droit = $c[2] -replace '[^A-Za-z ]', ''
    Add-OrdreDynamique $Lot ('REVOKE ' + $droit) @(
        $sur, 'N'' FROM ''', ('QUOTENAME({0})' -f $Noms[0]), 'N'' CASCADE'''
    )
    if (-not $E.Origine -or [string]$E.Origine['remplace'] -notlike 'GRANT*') { return }
    $Lot.Corps.Add((
            'SET @sql = CAST(N''GRANT {0}'' AS nvarchar(max)) + {1} + N'' TO '' + QUOTENAME({2});' -f $droit, $sur, $Noms[0]
        ))
    $Lot.Corps.Add('EXEC sys.sp_executesql @sql;')
}

function Add-RetraitParticulier {
    <#
       Ajoute au lot le retrait des genres qui demandent un contrôle ou un identifiant.
       Rend     : $true si ce genre est connu ici et peut se retirer, sinon $false.
    #>
    param($Lot, $E, [string[]]$Noms, [string]$Identite)
    $c = @($E.Cles | ForEach-Object { [string]$_ })
    switch ([string]$E.Type) {
        'credential' {
            Add-Garde $Lot (
                'SELECT 1 FROM dbo.sysproxies AS p JOIN sys.credentials AS c ON c.credential_id = p.credential_id WHERE c.name = {0}' -f
                    $Noms[0]
            ) 'un proxy ajouté ou gardé depuis l''import'
            Add-OrdreDynamique $Lot 'DROP CREDENTIAL ' @('QUOTENAME({0})' -f $Noms[0])
        }
        'catégorie' {
            Add-Garde $Lot (
                ('SELECT 1 FROM dbo.syscategories AS c WHERE c.name = {1} AND c.category_class = CASE {0} ' +
                    'WHEN N''JOB'' THEN 1 WHEN N''ALERT'' THEN 2 ELSE 3 END ' +
                    'AND (EXISTS (SELECT 1 FROM dbo.sysjobs AS j WHERE j.category_id = c.category_id) ' +
                    'OR EXISTS (SELECT 1 FROM dbo.sysalerts AS a WHERE a.category_id = c.category_id) ' +
                    'OR EXISTS (SELECT 1 FROM dbo.sysoperators AS o WHERE o.category_id = c.category_id))') -f $Noms[0], $Noms[1]
            ) 'un travail, une alerte ou un opérateur ajouté ou changé depuis l''import'
            $Lot.Corps.Add(('EXEC dbo.sp_delete_category @class = {0}, @name = {1};' -f $Noms[0], $Noms[1]))
        }
        'opérateur' {
            Add-Garde $Lot (
                ('SELECT 1 FROM dbo.sysoperators AS o WHERE o.name = {0} ' +
                    'AND (EXISTS (SELECT 1 FROM dbo.sysnotifications AS n WHERE n.operator_id = o.id) ' +
                    'OR EXISTS (SELECT 1 FROM dbo.sysjobs AS j WHERE o.id IN (j.notify_email_operator_id, ' +
                    'j.notify_netsend_operator_id, j.notify_page_operator_id)))') -f $Noms[0]
            ) 'une alerte ou un travail ajouté ou changé depuis l''import'
            $Lot.Corps.Add(('EXEC dbo.sp_delete_operator @name = {0};' -f $Noms[0]))
        }
        'compte de courriel' {
            Add-Garde $Lot (
                ('SELECT 1 FROM dbo.sysmail_profileaccount AS x ' +
                    'JOIN dbo.sysmail_account AS a ON a.account_id = x.account_id WHERE a.name = {0}') -f $Noms[0]
            ) 'un profil ajouté ou gardé depuis l''import'
            $Lot.Corps.Add(('EXEC dbo.sysmail_delete_account_sp @account_name = {0};' -f $Noms[0]))
        }
        'profil de courriel' {
            Add-Garde $Lot (
                ('SELECT 1 FROM dbo.sysmail_profile AS p WHERE p.name = {0} ' +
                    'AND (EXISTS (SELECT 1 FROM dbo.sysmail_profileaccount AS x WHERE x.profile_id = p.profile_id) ' +
                    'OR EXISTS (SELECT 1 FROM dbo.sysmail_principalprofile AS y WHERE y.profile_id = p.profile_id))') -f $Noms[0]
            ) 'un compte ou un accès ajouté depuis l''import'
            $Lot.Corps.Add(('EXEC dbo.sysmail_delete_profile_sp @profile_name = {0};' -f $Noms[0]))
        }
        'sous-système du proxy' {
            Add-GardeProxy $Lot $Noms[0]
            $Lot.Corps.Add(('EXEC dbo.sp_revoke_proxy_from_subsystem @proxy_name = {0}, @subsystem_name = {1};' -f $Noms[0], $Noms[1]))
        }
        'accès au proxy' {
            Add-GardeProxy $Lot $Noms[0]
            # Cles : proxy, paramètre de la procédure, compte. XACT_ABORT coupé : voir Read-AccesProxy.
            $Lot.Corps.Add('SET XACT_ABORT OFF;')
            $Lot.Corps.Add(('EXEC dbo.sp_revoke_login_from_proxy @name = {1}, @proxy_name = {0};' -f $Noms[0], $Noms[2]))
            $Lot.Corps.Add('SET XACT_ABORT ON;')
        }
        'horaire' {
            $Lot.Corps.Add((
                    'DECLARE @id int = (SELECT s.schedule_id FROM dbo.sysschedules AS s WHERE s.schedule_uid = {0});' -f
                        (Get-GuidLot $c[1])
                ))
            $Lot.Corps.Add('IF @id IS NOT NULL EXEC dbo.sp_delete_schedule @schedule_id = @id;')
        }
        'travail' {
            # Un identifiant absent ou abîmé dans le journal : on ne devine pas quel travail est le nôtre.
            if ($Identite -notmatch '^[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}$') { return $false }
            $id = Get-GuidLot $Identite
            # sp_delete_job remet à zéro, sans le dire, l'alerte qui lance ce travail (instmsdb.sql 2025, ligne 6402). Les nôtres
            # sont déjà parties : celle qui reste est à vous (3e relecture, R8).
            Add-Garde $Lot ('SELECT 1 FROM dbo.sysalerts AS a WHERE a.job_id = {0}' -f $id) 'une alerte ajoutée ou changée depuis l''import'
            $Lot.Corps.Add((
                    ('IF EXISTS (SELECT 1 FROM dbo.sysjobs WHERE job_id = {0}) ' +
                        'EXEC dbo.sp_delete_job @job_id = {0}, @delete_unused_schedule = 0;') -f $id
                ))
        }
        'dossier SSIS' { $Lot.Corps.Add(('EXEC dbo.sp_ssis_deletefolder @folderid = {0};' -f (Get-GuidLot $c[0]))) }
        'paquet SSIS' {
            $Lot.Corps.Add(('EXEC dbo.sp_ssis_deletepackage @name = {0}, @folderid = {1};' -f $Noms[1], (Get-GuidLot $c[0])))
        }
        'sous-plan de maintenance' {
            $Lot.Corps.Add((
                    'EXEC dbo.sp_maintplan_delete_subplan @subplan_id = {0}, @delete_jobs = 0;' -f (Get-GuidLot $c[0])
                ))
        }
        'catégorie de stratégies' {
            Add-Garde $Lot (
                ('SELECT 1 FROM dbo.syspolicy_policy_categories_internal AS c JOIN dbo.syspolicy_policies_internal AS p ' +
                    'ON p.policy_category_id = c.policy_category_id WHERE c.name = {0}') -f $Noms[0]
            ) 'une stratégie ajoutée ou changée depuis l''import'
            $Lot.Corps.Add(('EXEC dbo.sp_syspolicy_delete_policy_category @name = {0};' -f $Noms[0]))
        }
        'abonnement à une catégorie de stratégies' {
            $Lot.Corps.Add((
                    ('DECLARE @id int = (SELECT s.policy_category_subscription_id ' +
                        'FROM dbo.syspolicy_policy_category_subscriptions_internal AS s ' +
                        'JOIN dbo.syspolicy_policy_categories_internal AS c ON c.policy_category_id = s.policy_category_id ' +
                        'WHERE s.target_object = {0} AND c.name = {1});') -f $Noms[0], $Noms[1]
                ))
            $Lot.Corps.Add(
                ('IF @id IS NOT NULL EXEC dbo.sp_syspolicy_delete_policy_category_subscription ' +
                    '@policy_category_subscription_id = @id;')
            )
        }
        'groupe de serveurs centraux' {
            if ($Identite -notmatch '^\d+$') { return $false }
            Add-Garde $Lot (
                ('SELECT 1 FROM dbo.sysmanagement_shared_registered_servers_internal AS s WHERE s.server_group_id = {0} ' +
                    'UNION ALL SELECT 1 FROM dbo.sysmanagement_shared_server_groups_internal AS g WHERE g.parent_id = {0}') -f
                    $Identite
            ) 'un serveur ou un groupe ajouté depuis l''import'
            $Lot.Corps.Add(('EXEC dbo.sp_sysmanagement_delete_shared_server_group @server_group_id = {0};' -f $Identite))
        }
        'serveur central' {
            if ($Identite -notmatch '^\d+$') { return $false }
            $Lot.Corps.Add(('EXEC dbo.sp_sysmanagement_delete_shared_registered_server @server_id = {0};' -f $Identite))
        }
        'membre de rôle' {
            Add-OrdreDynamique $Lot 'ALTER ROLE ' @(
                ('QUOTENAME({0})' -f $Noms[0]), 'N'' DROP MEMBER ''', ('QUOTENAME({0})' -f $Noms[1])
            )
        }
        'déclencheur DDL de msdb' {
            Add-OrdreDynamique $Lot 'DROP TRIGGER ' @(('QUOTENAME({0})' -f $Noms[1]), 'N'' ON DATABASE''')
        }
        default { return $false }
    }
    return $true
}
#endregion 54-Import-Retour

#region 55-Import-Reactivation
<#
    55-Import-Reactivation.ps1 : le jour de la bascule (Import-Msdb -Reactiver).

    Rend aux travaux, alertes et stratégies importés l'état qu'ils avaient sur l'ancien serveur. À lancer une fois l'Agent de
    l'ancien serveur arrêté : sinon les mêmes traitements partiraient deux fois.

    Chargé par 00-Charger.ps1. Ce fichier ne fait rien seul.
#>

# Pour chaque genre : lire son état, puis l'activer. @n : son nom.
$script:LireEtat = @{
    'travail' = 'SELECT CONVERT(int, j.enabled) FROM dbo.sysjobs AS j WHERE j.name = @n;'
    'alerte' = 'SELECT CONVERT(int, a.enabled) FROM dbo.sysalerts AS a WHERE a.name = @n;'
    'stratégie' = 'SELECT CONVERT(int, p.is_enabled) FROM dbo.syspolicy_policies_internal AS p WHERE p.name = @n;'
}
# Une stratégie planifiée perdrait son horaire si on ne le lui redonnait pas (erreur 34011, vue au banc).
$script:Activer = @{
    'travail' = 'DECLARE @x nvarchar(128) = @n; EXEC dbo.sp_update_job @job_name = @x, @enabled = 1;'
    'alerte' = 'DECLARE @x nvarchar(128) = @n; EXEC dbo.sp_update_alert @name = @x, @enabled = 1;'
    'stratégie' = (
        'DECLARE @x nvarchar(128) = @n, @u uniqueidentifier; ' +
        'SELECT @u = NULLIF(p.schedule_uid, ''00000000-0000-0000-0000-000000000000'') ' +
        'FROM dbo.syspolicy_policies_internal AS p WHERE p.name = @x; ' +
        'EXEC dbo.sp_syspolicy_update_policy @name = @x, @schedule_uid = @u, @is_enabled = 1;'
    )
}

# Noms de ce qui a été réactivé, puis coupé par quelqu'un, pendant une réactivation : dits ensemble à la fin.
$script:Recoupes = New-Object System.Collections.Generic.List[string]

function Invoke-Reactivation {
    <#
       Réactive ce qui était actif sur l'ancien serveur, ou simule de le faire.
       Lit      : l'inventaire de l'export (l'état d'origine), le journal d'état, et l'état de chaque élément sur la cible.
       Écrit    : avec -Executer seulement : active travaux, alertes et stratégies, et le note. Ne désactive jamais rien.
       Laisse   : ce que l'import n'a pas créé, ou qui a changé depuis sur l'ancien serveur ; un travail où un mot de passe
                  manque ; un travail dont le paquet vise l'ancien serveur ; l'alerte qui lancerait un travail laissé coupé ; ce que
                  vous avez coupé après une première réactivation. Chacun est cité, avec la raison.
       Suivi    : $r.Coupes, les travaux laissés coupés ; $r.Deja, ce qui a déjà été réactivé ; $r.Recule, vrai si le serveur est
                  revenu à un état d'avant cette réactivation.
       Échoue   : un export plus récent existe à côté ; journal d'état qu'un autre peut écrire ; connexion perdue.
       -Seulement : noms exacts des seuls éléments à réactiver.
    #>
    param($Connexion, $Export, [string[]]$Seulement = @(), [switch]$Executer)
    $script:Code = 0
    Write-Ligne ('Vérifier d''abord que l''Agent de l''ANCIEN serveur est arrêté : sinon les mêmes traitements ' +
        'partiront deux fois.')
    Test-JournalSur
    Test-ExportPlusRecent $Export
    $crees = Read-EtatsVoisins $Export
    $definitions = Get-Definitions $Export
    $r = [pscustomobject]@{ Faits = 0; Rates = 0; AuDemarrage = @(); Coupes = @{}; Deja = (Read-Reactives $Export); Recule = $false; Manques = 0 }
    $vus = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
    $script:Recoupes.Clear()
    foreach ($e in $Export.Elements) {
        if ('travail', 'alerte', 'stratégie' -notcontains $e.Type) { continue }
        if (-not $e.Origine.ContainsKey('actif') -or [int]$e.Origine['actif'] -ne 1) { continue }
        # Travail d'une stratégie planifiée : SQL Server l'active lui-même avec elle (déclencheur syspolicy_update_job_update_trigger,
        # instmsdb.sql 2025, ligne 39179 ; vu au banc).
        if ($e.Type -eq 'travail' -and $e.Nom -like 'syspolicy_check_schedule_*') { continue }
        if ($Seulement.Count) {
            if ($Seulement -cnotcontains $e.Nom) { continue }
            [void]$vus.Add($e.Nom)
        }
        try { Enable-ElementImporte $Connexion $e $crees $definitions $Seulement $r -Executer:$Executer }
        catch {
            # Un travail qu'on ne peut pas interroger (verrou, par exemple) ne doit pas empêcher les autres de repartir.
            if (-not (Test-ConnexionVive $Connexion)) { throw }
            Add-NonReactive $e $r (Get-MessageErreur $_)
        }
    }
    foreach ($x in $Seulement) {
        if ($vus.Contains($x)) { continue }
        $r.Rates++
        Write-Ligne ('« {0} » : inconnu de l''export, ou inactif sur l''ancien serveur.' -f (ConvertTo-NomCite $x))
    }
    # Une famille que l'export n'a pas pu lire n'a rien réactivé : jamais « tout est fait » (3e relecture, R3).
    foreach ($f in $Export.Illisibles) {
        $r.Rates++
        Write-Ligne ('NON RÉACTIVÉ famille « {0} » : elle manque dans cet export. La revoir à la main.' -f $f)
    }
    if ($script:Recoupes.Count -gt 1) {
        Write-Ligne (
            ('{0} éléments avaient été réactivés, puis coupés. Pour les rallumer tous, après une bascule abandonnée par exemple : relancer ' +
                'avec -Reactiver -Seulement {1}') -f
                $script:Recoupes.Count, (@($script:Recoupes | Select-Object -Unique | ForEach-Object { ConvertTo-Argument $_ }) -join ',')
        )
    }
    Show-TravauxAuDemarrage $r.AuDemarrage -Executer:$Executer
    Show-ManquesReactivation $Connexion $Export $r $Seulement
    if ($r.Rates -or $r.AuDemarrage.Count -or $r.Manques) { $script:Code = 1 }
    Write-Ligne (
        'FIN : réactivation terminée, {0} {1}, {2} à revoir{3}' -f
            $r.Faits, $(if ($Executer) { 'réactivé(s)' } else { 'à réactiver' }), $r.Rates,
            $(if ($r.AuDemarrage.Count) { ', {0} à lancer à la main' -f $r.AuDemarrage.Count } else { '' })
    )
}

function Show-ManquesReactivation {
    <#
       Redit, le jour de la bascule, ce qui ferait échouer un travail rendu à son état : procédure ou unité de sauvegarde absente, option
       du serveur coupée, propriétaire qui n'est plus administrateur.
       Écrit    : $R.Manques, combien de points ont été dits.
       Pourquoi : l'import l'a dit, mais des semaines ont pu passer (audit fonctionnel, D29 à D31 et D44). Rien n'est retenu pour autant :
                  le travail est à vous, et le manque peut se corriger après.
       Échoue   : connexion perdue seulement. Un contrôle refusé par SQL Server est dit.
    #>
    param($Connexion, $Export, $R, [string[]]$Seulement = @())
    $siens = @(
        $Export.Elements | Where-Object {
            $_.Type -eq 'travail' -and [int]$_.Origine['actif'] -eq 1 -and -not $R.Coupes.ContainsKey($_.Nom) -and
            (-not $Seulement.Count -or $Seulement -ccontains $_.Nom)
        }
    )
    if (-not $siens.Count) { return }
    $vue = [pscustomobject]@{ Elements = $siens }
    $s = [pscustomobject]@{ AVoir = 0 }
    foreach ($controle in 'Show-ProceduresAbsentes', 'Show-UnitesAbsentes', 'Show-OptionsCoupees', 'Show-ProprietairesDechus') {
        try { & $controle $Connexion $vue $s }
        catch {
            if (-not (Test-ConnexionVive $Connexion)) { throw }
            Add-APrevoir $s ('un contrôle est impossible sur ce serveur : {0}' -f (Get-MessageErreur $_))
        }
    }
    Show-CredentialsSansSaisie $Export $vue $s
    $R.Manques = $s.AVoir
}

function Show-CredentialsSansSaisie {
    <#
       Dit quels credentials, employés par le proxy d'un travail réactivé, n'ont aucune saisie de mot de passe notée.
       Pourquoi : SQL Server ne dit pas s'ils en ont un. Sans lui, l'étape échoue dès son premier lancement (relecture 1.4, E).
    #>
    param($Export, $Vue, $S)
    $credentials = @{}
    foreach ($e in $Export.Elements) { if ($e.Type -eq 'proxy') { $credentials[[string]$e.Nom] = [string]$e.Proprietes['credential'] } }
    $par = [ordered]@{}
    foreach ($e in $Vue.Elements) {
        foreach ($b in @($e.Besoins | Where-Object { $_ -and $_.Genre -eq 'proxy' })) {
            $c = $credentials[[string]$b.Nom]
            if (-not $c) { continue }
            if (-not $par.Contains($c)) { $par[$c] = @() }
            $par[$c] += '« {0} »' -f (ConvertTo-NomCite $e.Nom)
        }
    }
    if (-not $par.Count) { return }
    $saisis = Read-SecretsNotes $Export
    foreach ($c in @($par.Keys | Where-Object { -not $saisis.ContainsKey('credential|' + $_) })) {
        Add-APrevoir $S (
            ('credential « {0} » : aucune saisie notée. S''il attend encore la sienne, ces travaux échoueront : {1}. Import-Msdb ' +
                '-SaisirSecrets, ou SSMS.') -f (ConvertTo-NomCite $c), (Get-TexteTravaux @($par[$c] | Select-Object -Unique))
        )
    }
}

function Get-DateDossier {
    <# Rend le serveur et la date que porte le nom d'un dossier d'export : msdb_SRV1_20261230_180000. #>
    param([string]$Dossier)
    $m = [regex]::Match((Split-Path -Leaf $Dossier), '^(msdb_.*)_(\d{8}_\d{6})$')
    return [pscustomobject]@{ Serveur = $m.Groups[1].Value; Quand = $m.Groups[2].Value }
}

function Test-PlusRecent {
    <#
       Dit si un export est plus récent qu'un autre, d'après la date écrite dans chacun.
       Pourquoi : le nom du dossier ne départage que deux exports de même date, une copie par exemple. Un dossier renommé échappait
                  sinon au contrôle (3e relecture, R15).
    #>
    param([string]$Quand, [string]$Dossier, [string]$QuandReference, [string]$DossierReference)
    $n = [string]::CompareOrdinal($Quand, $QuandReference)
    if ($n -ne 0) { return ($n -gt 0) }
    $x = (Get-DateDossier $Dossier).Quand
    $y = (Get-DateDossier $DossierReference).Quand
    # Un nom sans date vaut la date écrite dans l'export : 2026-12-31T18:00:00 devient 20261231_180000.
    if (-not $x) { $x = $Quand -replace '[-:]', '' -replace 'T', '_' }
    if (-not $y) { $y = $QuandReference -replace '[-:]', '' -replace 'T', '_' }
    return ([string]::CompareOrdinal($x, $y) -gt 0)
}

function Test-ExportPlusRecent {
    <#
       Refuse de réactiver avec un export s'il en existe un plus récent du même serveur dans le même dossier.
       Pourquoi : un travail désactivé entre-temps sur l'ancien serveur serait relancé (relecture, D14).
       Hors de cause, mais dit : un export plus récent incomplet, qui ne réactiverait presque rien (3e relecture, R3) ; un dossier
                  qu'un autre qu'un administrateur a créé, et qui peut être un faux (audit de sécurité, AUD-9) ; celui d'un serveur
                  d'un autre nom qui a le même identifiant de msdb, tiré du même modèle (relecture 1.2).
    #>
    param($Export)
    foreach ($d in @(Get-DossiersVoisins $Export.Dossier)) {
        if ($d -eq $Export.Dossier) { continue }
        $x = Get-EnteteExport $d
        if (-not $x -or $x.Identifiant -ne [string]$Export.Source['identifiant']) { continue }
        if (-not (Test-PlusRecent $x.Quand $d ([string]$Export.Meta['date']) $Export.Dossier)) { continue }
        if ($x.Serveur -ne [string]$Export.Source['serveur']) {
            Write-Ligne (
                ('ATTENTION : {0}, plus récent, vient de « {1} », dont la msdb a le même identifiant : un autre serveur tiré du même ' +
                    'modèle. Il n''est pas suivi. Si c''est l''ancien serveur, renommé entre les deux exports, réactiver avec lui.') -f
                    $d, (ConvertTo-Affichage $x.Serveur)
            )
            continue
        }
        if ($x.Etranger) {
            Write-Ligne (
                ('ATTENTION : {0} se présente comme un export plus récent de cet ancien serveur, mais il appartient à {1}. Il ' +
                    'n''est pas suivi. S''il est bien à vous, vérifier son empreinte et réactiver avec lui.') -f $d, $x.Etranger
            )
            continue
        }
        if (-not $x.Complet) {
            Write-Ligne (
                ('ATTENTION : un export plus récent existe, {0}, mais il est INCOMPLET : il n''est pas suivi. Un travail désactivé ' +
                    'entre-temps sur l''ancien serveur serait relancé : le vérifier dans la simulation.') -f $d
            )
            continue
        }
        throw (
            ('Un export plus récent existe : {0}. Vérifier que son empreinte est celle que vous avez notée, puis réactiver avec ' +
                'lui : un travail désactivé entre-temps sur l''ancien serveur serait relancé.') -f $d
        )
    }
}

function Show-TravauxAuDemarrage {
    <#
       Nomme les travaux réactivés qui ne partent qu'au démarrage de SQL Server Agent, avec l'ordre pour les lancer.
       Pourquoi : l'Agent tourne déjà. Sans ce geste, un travail de surveillance attendrait son prochain redémarrage, des semaines
                  peut-être, alors que tout est dit « réactivé » (3e relecture, R10).
    #>
    param([string[]]$Noms = @(), [switch]$Executer)
    foreach ($n in $Noms) {
        Write-Ligne (
            ('{0} travail « {1} » : il ne part qu''au démarrage de l''Agent, qui tourne déjà. EXEC msdb.dbo.sp_start_job ' +
                '@job_name = N''{2}''; ou redémarrer l''Agent.') -f
                $(if ($Executer) { 'À LANCER' } else { 'À LANCER ENSUITE' }), (ConvertTo-NomCite $n),
                (ConvertTo-Affichage $n).Replace('''', '''''')
        )
    }
}

function Test-ElementRecree {
    <#
       Dit si l'élément qui porte ce nom n'est pas celui que l'import a créé, d'après l'identifiant que SQL Server lui a donné.
       Hors de cause : un identifiant que le journal n'a pas pu noter. On s'en tient alors au nom.
    #>
    param($Connexion, $E, [string[]]$Identites = @())
    $valide = $(if ($E.Type -eq 'travail') { $script:MotifGuid } else { '^[1-9]\d*$' })
    $siennes = @($Identites | Where-Object { $_ -match $valide })
    if (-not $siennes.Count) { return $false }
    $ici = [string](Get-IdentiteElement $Connexion $E)
    return ($ici -match $valide -and $siennes -notcontains $ici)
}

# La date que SQL Server donne à un travail chaque fois qu'on le change. @n : son nom.
$script:LireModifie = 'SELECT CONVERT(varchar(23), j.date_modified, 121) FROM dbo.sysjobs AS j WHERE j.name = @n;'

function Test-CoupeDepuis {
    <#
       Dit si cet élément, coupé, a été réactivé par ce script puis coupé par quelqu'un.
       Pourquoi : une machine remise à un instantané pris entre l'import et la réactivation a tout coupé, elle aussi. La date du travail y
                  est alors plus ancienne que celle notée : ce n'est le choix de personne, il faut réactiver.
    #>
    param($Connexion, $E, $R)
    $deja = $R.Deja[$E.Type + '|' + $E.Nom]
    if (-not $deja) { return $false }
    if ($E.Type -eq 'travail' -and $deja.Modifie) {
        $ici = [string](Get-Scalaire $Connexion $script:LireModifie @{ n = $E.Nom })
        if ([string]::CompareOrdinal($ici, $deja.Modifie) -lt 0) { $R.Recule = $true }
    }
    return -not $R.Recule
}

function Get-RaisonDeNePasActiver {
    <#
       Rend pourquoi cet élément doit rester coupé, ou '' s'il peut être activé.
       Pourquoi : on n'active que ce que ce script a créé, tel qu'il est encore sur l'ancien serveur. Supprimé puis recréé à la main,
                  il n'est plus à nous : son identifiant le dit (relecture 1.2). Le nommer avec -Seulement lève les deux réserves que
                  vous seul pouvez juger : un paquet douteux, un travail changé depuis.
    #>
    param($Connexion, $E, $Crees, $Definitions, [string[]]$Seulement = @(), $R = $null)
    $cle = $E.Type + '|' + $E.Nom
    if (-not $Crees.ContainsKey($cle)) {
        return 'aucun import noté de cet ancien serveur ne l''a créé, il existait donc avant. À vous de juger.'
    }
    if (Test-ElementRecree $Connexion $E $Crees[$cle].Identites) {
        return 'celui que l''import avait créé n''est plus là. Celui-ci a été recréé depuis, il est à vous : à vous de juger.'
    }
    $nomme = $Seulement -ccontains $E.Nom
    if (-not $nomme -and [string]$Crees[$cle].Definition -ne [string]$Definitions[$cle]) {
        return (
            ('il a changé sur l''ancien serveur depuis l''import. Le corriger ici, ou le retirer (-Annuler) et réimporter ; ' +
                'sinon, le nommer : -Seulement {0}.') -f (ConvertTo-Argument $E.Nom)
        )
    }
    if (-not $nomme -and $E.Origine.ContainsKey('reserve')) {
        return (
            '{0}. Le corriger, puis le nommer : -Seulement {1}.' -f
                (ConvertTo-Affichage ([string]$E.Origine['reserve'])), (ConvertTo-Argument $E.Nom)
        )
    }
    if ($E.Type -eq 'travail' -and (Get-EtapesAMasque $Connexion $E.Nom)) {
        return 'un mot de passe manque encore dans une de ses étapes (-SaisirSecrets).'
    }
    # SQL Server lance un travail coupé quand une alerte le demande : il partirait quand même (relecture 1.2, T5). L'alerte d'un travail
    # qui reste coupé pour une autre raison n'entre donc pas dans la commande proposée à la fin (relecture 1.5).
    $lance = [string]$E.Proprietes['travail']
    $retenue = $R -and $E.Type -eq 'alerte' -and $lance -and $R.Coupes.ContainsKey($lance) -and -not $script:Recoupes.Contains($lance)
    if (-not $nomme -and -not $retenue -and $R -and (Test-CoupeDepuis $Connexion $E $R)) {
        $script:Recoupes.Add([string]$E.Nom)
        return (
            'déjà réactivé le {0}, puis coupé : c''est votre choix, il est gardé. Pour le rallumer : -Seulement {1}.' -f
                $R.Deja[$cle].Quand.Substring(0, 16).Replace('T', ' à '), (ConvertTo-Argument $E.Nom)
        )
    }
    if (-not $nomme -and $R -and $E.Type -eq 'alerte' -and $lance -and $R.Coupes.ContainsKey($lance)) {
        return (
            ('le travail qu''elle lance, « {0} », reste coupé, et une alerte lance même un travail coupé. Régler d''abord ce travail, ' +
                'puis relancer ; sinon, la nommer : -Seulement {1}.') -f (ConvertTo-NomCite $lance), (ConvertTo-Argument $E.Nom)
        )
    }
    return ''
}

function Add-NonReactive {
    <# Dit qu'un élément reste coupé, et pourquoi ; retient un travail, dont une alerte pourrait dépendre. #>
    param($E, $R, [string]$Raison)
    $R.Rates++
    if ($E.Type -eq 'travail') { $R.Coupes[$E.Nom] = $true }
    Write-Ligne ('NON RÉACTIVÉ {0} : {1}' -f (Get-NomAffiche $E), $Raison)
}

function Enable-ElementImporte {
    <# Active un élément s'il est là, coupé, à nous et prêt ; sinon dit pourquoi il reste coupé. #>
    param($Connexion, $E, $Crees, $Definitions, [string[]]$Seulement, $R, [switch]$Executer)
    $nom = Get-NomAffiche $E
    $etat = Get-Scalaire $Connexion $script:LireEtat[[string]$E.Type] @{ n = $E.Nom }
    if ($null -eq $etat) {
        $neuf = Get-NomRenomme $Connexion $E $Crees
        Add-NonReactive $E $R $(
            if ($neuf) { 'vous l''avez renommé « {0} » depuis l''import. L''activer à la main.' -f (ConvertTo-NomCite $neuf) }
            elseif ($E.Mode -eq 'manuel') { 'absent de cette msdb, à refaire à la main : voir A-REFAIRE-A-LA-MAIN.md.' }
            else { 'absent de cette msdb.' }
        )
        return
    }
    if ([int]$etat -eq 1) { return }
    $raison = Get-RaisonDeNePasActiver $Connexion $E $Crees $Definitions $Seulement $R
    if ($raison) {
        Add-NonReactive $E $R $raison
        return
    }
    $auDemarrage = $E.Type -eq 'travail' -and $E.Origine['demarrage']
    if (-not $Executer) {
        $R.Faits++
        if ($auDemarrage) { $R.AuDemarrage += $E.Nom }
        Write-Ligne ('À RÉACTIVER {0}' -f $nom)
        return
    }
    try {
        Invoke-Lot $Connexion $script:Activer[[string]$E.Type] @{ n = $E.Nom }
        $R.Faits++
        $modifie = ''
        if ($E.Type -eq 'travail') {
            try { $modifie = [string](Get-Scalaire $Connexion $script:LireModifie @{ n = $E.Nom }) } catch { $modifie = '' }
        }
        Add-Etat 'réactivé' $E.Numero @{ type = $E.Type; nom = $E.Nom; modifie = $modifie }
        if ($auDemarrage) { $R.AuDemarrage += $E.Nom }
        Write-Ligne ('RÉACTIVÉ {0}' -f $nom)
    }
    catch {
        if (-not (Test-ConnexionVive $Connexion)) {
            throw ('connexion perdue pendant {0}. Relancer la même commande. ({1})' -f $nom, (Get-MessageErreur $_))
        }
        if (Test-ErreurFichier $_) { throw }
        Add-NonReactive $E $R (Get-MessageErreur $_)
    }
}
#endregion 55-Import-Reactivation

#region 56-Import-Secrets
<#
    56-Import-Secrets.ps1 : remettre les mots de passe (Import-Msdb -SaisirSecrets).

    SQL Server ne rend jamais le mot de passe d'un credential ni d'un compte SMTP, et l'export masque ceux qui étaient écrits dans
    une commande. Ils se saisissent ici, au clavier : jamais à l'écran, jamais sur le disque, jamais en paramètre du script.
    Le journal d'état note seulement QUE la saisie a eu lieu.

    Chargé par 00-Charger.ps1. Ce fichier ne fait rien seul.
#>

# Ce que la cible dit de chaque élément à compléter. @n : son nom ; @e : numéro d'étape.
$script:LireSecret = @{
    'credential' = 'SELECT c.credential_identity AS compte FROM sys.credentials AS c WHERE c.name = @n;'
    'courriel' = '
        SELECT s.username AS compte
        FROM dbo.sysmail_account AS a
        JOIN dbo.sysmail_server AS s ON s.account_id = a.account_id
        WHERE a.name = @n;'
    'étape' = '
        SELECT s.command, s.additional_parameters, s.output_file_name
        FROM dbo.sysjobsteps AS s
        JOIN dbo.sysjobs AS j ON j.job_id = s.job_id
        WHERE j.name = @n AND s.step_id = CONVERT(int, @e);'
}
$script:ChampsEtape = 'command', 'additional_parameters', 'output_file_name'

# @n : nom ; @p : mot de passe, en paramètre SQL : il n'apparaît ni dans le texte de la requête, ni dans une trace par défaut.
# Le message d'erreur d'ALTER CREDENTIAL est remplacé par son seul numéro : SQL Server peut y citer un morceau de
# l'instruction, donc du mot de passe.
$script:PoserCredential = "
    DECLARE @i nvarchar(4000), @s nvarchar(max), @e int;
    SELECT @i = c.credential_identity FROM sys.credentials AS c WHERE c.name = @n;
    IF @i IS NULL BEGIN RAISERROR(N'Credential absent de ce serveur.', 16, 1); RETURN; END;
    SET @s = N'ALTER CREDENTIAL ' + QUOTENAME(@n) + N' WITH IDENTITY = N''' + REPLACE(@i, N'''', N'''''')
        + N''', SECRET = N''' + REPLACE(@p, N'''', N'''''') + N''';';
    BEGIN TRY EXEC sys.sp_executesql @s; END TRY
    BEGIN CATCH SET @e = ERROR_NUMBER(); RAISERROR(N'ALTER CREDENTIAL refusé, erreur %d.', 16, 1, @e); END CATCH;"

# sysmail_update_account_sp remplace TOUT ce qu'on lui donne et vide ce qu'on oublie : chaque valeur, nom compris, est relue sur la
# cible et redonnée à l'identique, sauf le mot de passe.
$script:PoserCourriel = "
    DECLARE @id int, @m nvarchar(128), @a nvarchar(128), @r nvarchar(128), @d nvarchar(256), @v sysname, @t sysname,
        @o int, @l bit, @u nvarchar(128), @z int, @rc int;
    SELECT @id = a.account_id, @n = a.name, @m = a.email_address, @a = a.display_name, @r = a.replyto_address, @d = a.description,
        @v = s.servername, @t = s.servertype, @o = s.port, @l = s.enable_ssl, @u = s.username, @z = s.timeout
    FROM dbo.sysmail_account AS a
    JOIN dbo.sysmail_server AS s ON s.account_id = a.account_id
    WHERE a.name = @n;
    IF @id IS NULL BEGIN RAISERROR(N'Compte absent de ce serveur.', 16, 1); RETURN; END;
    EXEC @rc = dbo.sysmail_update_account_sp @account_id = @id, @account_name = @n, @email_address = @m,
        @display_name = @a, @replyto_address = @r, @description = @d, @mailserver_name = @v, @mailserver_type = @t,
        @port = @o, @username = @u, @password = @p, @use_default_credentials = 0, @enable_ssl = @l, @timeout = @z;
    IF @rc <> 0 RAISERROR(N'sysmail_update_account_sp a échoué.', 16, 1);"

# Mots de passe laissés tels quels parce que l'élément existait avant l'import, pendant une saisie : dits dans la dernière ligne.
$script:SecretsGardes = 0

function Get-EtapesAMasque {
    <# Rend le nombre d'étapes d'un travail de la cible où un mot de passe reste à saisir. #>
    param($Connexion, [string]$Travail)
    return [int](
        Get-Scalaire $Connexion '
            SELECT COUNT(*)
            FROM dbo.sysjobsteps AS s
            JOIN dbo.sysjobs AS j ON j.job_id = s.job_id
            WHERE j.name = @n AND (CHARINDEX(@m, s.command) > 0 OR CHARINDEX(@m, s.additional_parameters) > 0
                OR CHARINDEX(@m, s.output_file_name) > 0);' @{ n = $Travail; m = $script:Marque }
    )
}

function Get-TexteClair {
    <#
       Rend le texte d'une saisie masquée, juste le temps de l'envoyer à SQL Server.
       Pourquoi : la copie en clair faite par Windows est effacée aussitôt. Celle que PowerShell garde en mémoire disparaît avec
                  le script : le refermer après la saisie.
    #>
    param([System.Security.SecureString]$S)
    $p = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($S)
    try { return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($p) }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($p) }
}

function Invoke-SaisieSecrets {
    <#
       Demande chaque mot de passe manquant et le pose sur la cible. En simulation, dit seulement ce qui sera demandé.
       Lit      : l'inventaire de l'export, puis la cible : rien n'est demandé pour ce qui n'y est pas.
       Écrit    : avec -Executer seulement : credentials, comptes de courriel, étapes ; et « secret » dans le journal d'état.
       Échoue   : connexion perdue. Un refus de SQL Server est affiché, et la saisie continue.
    #>
    param($Connexion, $Export, $Infos, [switch]$Executer)
    $script:Code = 0
    $r = [pscustomobject]@{
        Faits = 0
        Restent = 0
        Notes = (Read-SecretsNotes $Export)
        Crees = (Read-EtatsVoisins $Export)
        Travaux = @()
    }
    foreach ($k in @(Read-CredentialsCrees $Export)) { if (-not $r.Crees.ContainsKey($k)) { $r.Crees[$k] = $null } }
    $script:SecretsGardes = 0
    $demandes = @(Get-DemandesSecret $Export)
    $inchanges = $null
    if ($Executer -and @($demandes | Where-Object { $_.Genre -eq 'étape' }).Count) {
        try { $inchanges = Get-TravauxInchanges $Connexion $Export $Infos }
        catch { if (-not (Test-ConnexionVive $Connexion)) { throw } }
    }
    foreach ($d in $demandes) {
        try { Request-Secret $Connexion $d $r -Executer:$Executer }
        catch {
            if (-not (Test-ConnexionVive $Connexion)) {
                throw ('connexion perdue. Relancer la même commande : ce qui est saisi l''est. ({0})' -f (Get-MessageErreur $_))
            }
            $r.Restent++
            Write-Ligne ('NON SAISI : {0} : {1}' -f $d.Titre, (Get-MessageErreur $_))
        }
    }
    if ($r.Travaux.Count) {
        try {
            if ($null -eq $inchanges) { throw 'ils n''ont pas pu être lus avant la saisie.' }
            Update-ConstatsTravaux $Connexion $Infos $inchanges $r.Travaux
        }
        catch {
            Write-Ligne (
                ('ATTENTION : les travaux saisis n''ont pas pu être relus. Un retour en arrière pourrait les croire changés par vous, et ' +
                    'les laisser en place, en le disant : {0}') -f (Get-MessageErreur $_)
            )
        }
    }
    # Une famille que l'export n'a pas pu lire peut avoir ses mots de passe : rien ne dit qu'il n'en manque pas.
    foreach ($f in $Export.Illisibles) { Write-Ligne ('INCONNU : famille « {0} », que l''export n''a pas pu lire.' -f $f) }
    if ($r.Restent -or $Export.Illisibles -or $script:SecretsGardes) { $script:Code = 1 }
    Write-Ligne (
        'FIN : secrets saisis, {0} fait(s), {1} à saisir{2}' -f $r.Faits, $r.Restent,
            $(if ($script:SecretsGardes) { ', {0} gardé(s) sans saisie notée : à vérifier' -f $script:SecretsGardes })
    )
}

function Get-DemandesSecret {
    <#
       Rend la liste des mots de passe à demander : credentials repris, comptes SMTP avec un nom d'utilisateur, étapes masquées.
       Écartés  : les travaux que l'import ne crée jamais (réplication, CDC...). Rien ne servirait de demander le leur.
    #>
    param($Export)
    foreach ($e in $Export.Elements) {
        if ($e.Mode -eq 'manuel') { continue }
        $nom = ConvertTo-NomCite $e.Nom
        if ($e.Type -eq 'credential' -and $e.Lot -gt 0) {
            [pscustomobject]@{ Element = $e; Genre = 'credential'; Etape = 0; Titre = ('Mot de passe du credential « {0} »' -f $nom) }
        }
        elseif ($e.Type -eq 'compte de courriel' -and $e.Proprietes['compte']) {
            [pscustomobject]@{
                Element = $e
                Genre = 'courriel'
                Etape = 0
                Titre = ('Mot de passe SMTP du compte de courriel « {0} »' -f $nom)
            }
        }
        elseif ($e.Type -eq 'travail' -and $e.Origine.ContainsKey('masques')) {
            foreach ($x in @($e.Origine['masques'])) {
                [pscustomobject]@{
                    Element = $e
                    Genre = 'étape'
                    Etape = [int]$x
                    Titre = ('Mot de passe dans l''étape {0} du travail « {1} »' -f $x, $nom)
                }
            }
        }
    }
}

function Request-Secret {
    <#
       Traite une demande : lit la cible, pose la question, enregistre.
       Pourquoi : la cible est lue d'abord. Rien n'est demandé pour ce qui n'y est pas, et le compte montré est celui d'ici,
                  pas celui de l'ancien serveur.
    #>
    param($Connexion, $D, $R, [switch]$Executer)
    $nom = [string]$D.Element.Nom
    $ligne = @(Invoke-Requete $Connexion $script:LireSecret[$D.Genre] @{ n = $nom; e = [string]$D.Etape })
    if (-not $ligne.Count -or ($D.Genre -ne 'étape' -and -not [string]$ligne[0].compte)) {
        $R.Restent++
        Write-Ligne ('ABSENT de ce serveur : {0}. L''importer d''abord.' -f $D.Titre)
        return
    }
    $cle = [string]$D.Element.Type + '|' + $nom
    $deja = $(if ($D.Genre -ne 'étape' -and $R.Notes.ContainsKey($cle)) { 'déjà saisi' } else { '' })
    if ($D.Genre -ne 'étape') { $D.Titre += ', compte {0}' -f (ConvertTo-NomCite $ligne[0].compte) }
    elseif (-not @($script:ChampsEtape | Where-Object { ([string]$ligne[0].$_).Contains($script:Marque) }).Count) {
        Write-Ligne ('Plus rien à saisir : {0}.' -f $D.Titre)
        return
    }
    # Un compte que l'import n'a pas créé garde le sien : celui de l'ancien serveur couperait tout ce qui s'en sert ici (vu au banc ;
    # audit de sécurité, S17). Sans aucun import noté, rien ne permet de le dire : il est demandé.
    if ($D.Genre -ne 'étape' -and -not $deja -and $R.Crees.Count -and -not $R.Crees.ContainsKey($cle)) {
        $script:SecretsGardes++
        Write-Ligne (
            'GARDÉ, existait avant l''import : {0}. S''il n''a jamais reçu son mot de passe ici, le lui donner dans SSMS.' -f $D.Titre
        )
        return
    }
    if ($D.Genre -eq 'étape') { Show-ProprietaireTravail $Connexion $nom }
    if (-not $Executer) {
        if ($deja) {
            Write-Ligne ('{0} : {1}. Il sera proposé de le changer.' -f $deja.ToUpperInvariant(), $D.Titre)
            return
        }
        $R.Restent++
        Write-Ligne ('À SAISIR : {0}' -f $D.Titre)
        return
    }
    $refus = $(
        if ($D.Genre -eq 'étape') { Set-SecretEtape $Connexion $D $ligne[0] }
        else { Set-SecretCompte $Connexion $D $deja }
    )
    if ($refus -eq 'GARDÉ') {
        Write-Ligne ('GARDÉ, {0} : {1}' -f $deja, $D.Titre)
        return
    }
    if ($refus) {
        $R.Restent++
        Write-Ligne ('{0} : {1}' -f $refus, $D.Titre)
        return
    }
    Add-Etat 'secret' $D.Element.Numero @{ type = $D.Element.Type; nom = $D.Element.Nom }
    if ($D.Genre -eq 'étape') { $R.Travaux += $nom }
    $R.Faits++
    Write-Ligne ('SAISI : {0}' -f $D.Titre)
}

function Show-ProprietaireTravail {
    <#
       Dit à qui appartient le travail dont on va demander un mot de passe, lu sur ce serveur.
       Pourquoi : le propriétaire d'un travail peut relire ses étapes. Un simple utilisateur a pu nommer le sien « Sauvegarde
                  quotidienne » et y écrire -U sa : le mot de passe de sa lui serait donné (audit de sécurité, AUD-11).
       Échoue   : jamais. Un domaine qui ne répond pas n'empêche pas la saisie, mais il est dit que rien n'est vérifié.
    #>
    param($Connexion, [string]$Nom)
    $qui = '
        SELECT SUSER_SNAME(j.owner_sid) AS proprietaire, CONVERT(int, CASE WHEN j.owner_sid IN (0x01, 0xFFFFFFFF) THEN 1 {0} END) AS tous
        FROM dbo.sysjobs AS j
        WHERE j.name = @n;'
    try {
        $x = @(Invoke-Requete $Connexion ($qui -f 'ELSE IS_SRVROLEMEMBER(N''sysadmin'', SUSER_SNAME(j.owner_sid))') @{ n = $Nom })
    }
    catch {
        try { $x = @(Invoke-Requete $Connexion ($qui -f '') @{ n = $Nom }) } catch { return }
    }
    if (-not $x.Count) { return }
    $cite = 'Travail « {0} », propriétaire « {1} »' -f (ConvertTo-NomCite $Nom), (ConvertTo-NomCite $x[0].proprietaire)
    if ([string]$x[0].tous -eq '1') { Write-Ligne ($cite + ', administrateur de ce serveur.') }
    elseif ([string]$x[0].tous -eq '0') {
        Write-Ligne ('ATTENTION : {0}, qui n''est pas administrateur : il pourra relire ce mot de passe dans son étape.' -f $cite)
    }
    else {
        Write-Ligne (
            'ATTENTION : {0} ; impossible de dire s''il est administrateur. Il pourra relire ce mot de passe dans son étape.' -f $cite
        )
    }
}

function Set-SecretCompte {
    <#
       Demande et pose le mot de passe d'un credential ou d'un compte SMTP. Rend '' si c'est fait, sinon le mot à afficher.
       Pourquoi : Database Mail couperait sans le dire un mot de passe de plus de 128 caractères, et retire les espaces du début
                  et de la fin (instmsdb.sql 2025, ligne 21849) : ces mots de passe sont refusés avant.
       -Deja    : « déjà saisi », ou ''. Une réponse vide garde alors celui qui est là (3e relecture, R23).
    #>
    param($Connexion, $D, [string]$Deja)
    $s = Read-Host -AsSecureString ('{0} ({1})' -f $D.Titre, $(if ($Deja) { $Deja + ' ; vide : le garder' } else { 'vide : passer' }))
    try {
        if ($s.Length -eq 0) { return $(if ($Deja) { 'GARDÉ' } else { 'PASSÉ' }) }
        if ($D.Genre -eq 'credential') {
            Invoke-Lot $Connexion $script:PoserCredential @{ n = [string]$D.Element.Nom; p = (Get-TexteClair $s) }
            return ''
        }
        if ($s.Length -gt 128) { return 'NON SAISI, plus de 128 caractères, Database Mail le couperait sans le dire' }
        $clair = Get-TexteClair $s
        if ($clair -match '^ | $') { return 'NON SAISI, commence ou finit par une espace, que Database Mail retirerait sans le dire' }
        Invoke-Lot $Connexion $script:PoserCourriel @{ n = [string]$D.Element.Nom; p = $clair }
        return ''
    }
    finally { $s.Dispose() }
}

function Read-ChampEtape {
    <#
       Demande chaque mot de passe masqué d'un champ d'étape. Rend le texte complet, ou $null si une saisie est passée.
       Pourquoi : la question montre le texte d'avant ET d'après. On voit ainsi quel mot de passe est demandé, et que la suite
                  de la commande est bien là (relecture, D1).
    #>
    param([string]$Titre, [string]$Texte)
    $morceaux = $Texte -split [regex]::Escape($script:Marque)
    $neuf = $morceaux[0]
    for ($i = 1; $i -lt $morceaux.Count; $i++) {
        $debut = $morceaux[$i - 1]
        if ($debut.Length -gt 40) { $debut = $debut.Substring($debut.Length - 40) }
        $suite = $morceaux[$i]
        if ($suite.Length -gt 40) { $suite = $suite.Substring(0, 40) }
        $s = Read-Host -AsSecureString (
            '{0}, entre « {1} » et « {2} » (avec ses guillemets s''il en faut ; vide : passer)' -f
                $Titre, (ConvertTo-NomCite $debut), (ConvertTo-NomCite $suite)
        )
        try {
            if ($s.Length -eq 0) { return $null }
            $neuf += (Get-TexteClair $s) + $morceaux[$i]
        }
        finally { $s.Dispose() }
    }
    return $neuf
}

function Set-SecretEtape {
    <#
       Demande et remet les mots de passe d'une étape de travail. Rend '' si c'est fait, sinon le mot à afficher.
       Pourquoi : sp_update_jobstep garde ce qu'on ne lui donne pas, SAUF additional_parameters, qu'il efface sans le dire
                  (instmsdb.sql 2025, ligne 12365 ; prouvé au banc). Les trois champs sont donc toujours redonnés.
    #>
    param($Connexion, $D, $Ligne)
    $v = @{}
    foreach ($k in $script:ChampsEtape) {
        $v[$k] = $Ligne.$k
        if (-not ([string]$v[$k]).Contains($script:Marque)) { continue }
        $v[$k] = Read-ChampEtape $D.Titre ([string]$v[$k])
        if ($null -eq $v[$k]) { return 'PASSÉ' }
    }
    Invoke-Lot $Connexion (
        'DECLARE @x nvarchar(128) = @n, @i int = CONVERT(int, @e); ' +
        'EXEC dbo.sp_update_jobstep @job_name = @x, @step_id = @i, @command = @c, @additional_parameters = @a, ' +
        '@output_file_name = @o;'
    ) @{
        n = [string]$D.Element.Nom
        e = [string]$D.Etape
        c = $v['command']
        a = $v['additional_parameters']
        o = $v['output_file_name']
    }
    return ''
}
#endregion 56-Import-Secrets

#region 57-Import-Ancienne
<#
    57-Import-Ancienne.ps1 : garder l'ancienne msdb à côté (Import-Msdb -RestaurerAncienne).

    Restaure msdb.bak sous un autre nom, pour lire les historiques qui ne se migrent pas. La vraie msdb n'est jamais touchée.
    La copie est fermée avant d'être rendue : une msdb restaurée laisse sinon entrer tout le monde, et ses mots de passe écrits
    dans des commandes sont en clair.

    Chargé par 00-Charger.ps1. Ce fichier ne fait rien seul.
#>

function Test-CorrectifRestauration {
    <#
       Dit si cette version de SQL Server a le correctif de CVE-2026-47295, une injection SQL qui donne plus de droits à un compte
       ordinaire.
       Pourquoi : corrigée pour SQL Server 2025 en 17.0.1125.2 (GDR, KB5102333) et 17.0.4060.2 (cumulative, KB5101346), le
                  14/07/2026, d'après la liste des versions de Microsoft. Microsoft ne nomme aucune procédure ; l'étude de
                  il s'en trouve parmi celles que RESTORE lance en administrateur.
    #>
    param([Parameter(Mandatory = $true)][string]$Version)
    $v = [version]$Version
    if ($v.Major -ne 17) { return ($v.Major -gt 17) }
    return ($v -ge [version]'17.0.4060.2' -or ($v -ge [version]'17.0.1125.2' -and $v.Build -lt 4000))
}

function Invoke-RestaurationAncienne {
    <#
       Restaure la copie de l'ancienne msdb, ou simule de le faire.
       Lit      : msdb.bak, vue du serveur cible.
       Écrit    : avec -Executer seulement : une base de plus, en lecture seule, réservée aux administrateurs.
       Échoue   : nom déjà pris, sauvegarde absente, modifiée ou d'un autre serveur, serveur sans le correctif de CVE-2026-47295,
                  copie mal fermée (elle est alors mise hors ligne). La vraie msdb n'est jamais remplacée.
       -Reouvrir : bloc qui ouvre une autre connexion à la cible, sur la base dont on lui donne le nom.
       -AccepterSansCorrectif : restaure quand même sur un serveur sans ce correctif.
    #>
    param(
        $Connexion,
        $Export,
        $Infos,
        [string]$Nom = 'msdb_ancienne',
        [string]$Fichier = '',
        [string]$DossierDonnees = '',
        [scriptblock]$Reouvrir,
        [switch]$AccepterSansCorrectif,
        [switch]$Executer
    )
    $script:Code = 0
    Test-NomCopie $Connexion $Nom
    $bak = Get-FichierSauvegarde $Export $Fichier
    Test-SauvegardeControlee $Export $Infos $bak ([bool]$Fichier)
    if (-not $AccepterSansCorrectif) { Test-CorrectifPresent $Infos }
    if (-not $Fichier -and -not (Test-LectureSauvegarde $Connexion $bak)) {
        if (-not $Executer) {
            Write-Ligne ('À FAIRE : donner au service SQL Server de ce serveur le droit de lire msdb.bak, et elle seule. Il ne l''a pas ' +
                'encore : la suite ne peut pas être simulée.')
            Write-Ligne 'FIN : simulation terminée, la copie serait restaurée'
            return
        }
        Grant-LectureSauvegarde $Connexion $Infos $bak
    }
    $entete = Get-EnteteSauvegarde $Connexion $Export $bak
    $fichiers = @(Get-FichiersCopie $Connexion $Infos $Nom $bak $DossierDonnees)
    foreach ($x in $fichiers) { Write-Ligne ('  {0} ira dans {1}' -f $x.Logique, $x.Chemin) }
    Write-Ligne (
        'Sauvegarde de msdb du serveur {0}, faite le {1:dd/MM/yyyy à HH:mm}.' -f $entete.ServerName, $entete.BackupFinishDate
    )
    if (-not $Executer) {
        Write-Ligne (
            ('À FAIRE : restaurer cette copie sous le nom {0}, en retirer guest, réserver l''accès aux administrateurs, ' +
                'puis la passer en lecture seule.') -f $Nom
        )
        Write-Ligne 'FIN : simulation terminée, la copie serait restaurée'
        return
    }

    Restore-CopieAncienne $Connexion $Nom $bak $fichiers
    Write-Ligne ('Copie restaurée sous le nom {0}. Fermeture...' -f $Nom)
    try {
        Close-CopieAncienne $Connexion $Nom
        Test-CopiePiegee $Reouvrir $Nom
        Test-CopieFermee $Connexion $Nom
        # Le retour en arrière la rappellera.
        Add-Etat 'copie' 0 @{ nom = $Nom }
    }
    catch {
        $m = Get-MessageErreur $_
        try {
            Invoke-Lot $Connexion ('ALTER DATABASE [{0}] SET OFFLINE WITH ROLLBACK IMMEDIATE;' -f $Nom)
            $m += ' La copie, mal fermée, est mise hors ligne.'
        }
        catch { $m += ' ATTENTION : la copie est restée ouverte, la mettre hors ligne à la main.' }
        throw $m
    }
    Write-Ligne ('Y lire les TABLES (sysjobs, sysjobsteps, backupset...), jamais les vues : 38 vues de Microsoft y ' +
        'montrent la NOUVELLE msdb. Fixer dès maintenant sa date de suppression : elle garde vos courriels et vos ' +
        'commandes en clair.')
    Write-Ligne ('FIN : ancienne msdb restaurée sous le nom {0}' -f $Nom)
}

function Test-NomCopie {
    <#
       Refuse un nom réservé, mal formé ou déjà pris.
       Pourquoi : la restauration n'écrase jamais une base. Si une coupure a laissé la copie « en cours de restauration », elle
                  ne sert à rien : on dit comment la retirer, sans le faire.
    #>
    param($Connexion, [string]$Nom)
    if ($Nom -notmatch '^[A-Za-z_][A-Za-z0-9_ ]{0,99}$') {
        throw ('-NomAncienne « {0} » : lettres sans accent, chiffres, espace et souligné seulement, 100 au plus.' -f
                (ConvertTo-Affichage $Nom))
    }
    if ('master', 'model', 'msdb', 'tempdb', 'distribution', 'ssisdb' -contains $Nom.Trim()) {
        throw ('Le nom {0} est réservé : la vraie msdb n''est jamais remplacée.' -f $Nom)
    }
    $etat = Get-Scalaire $Connexion 'SELECT d.state_desc FROM sys.databases AS d WHERE d.name = @n;' @{ n = $Nom }
    if ($null -eq $etat) { return }
    if ([string]$etat -eq 'RESTORING') {
        throw (
            ('La base {0} est restée « en cours de restauration », sans doute après une coupure : elle est vide. La retirer ' +
                'à la main, DROP DATABASE [{0}]; puis relancer.') -f $Nom
        )
    }
    throw ('La base {0} existe déjà : elle n''est pas remplacée. Donner un autre nom avec -NomAncienne.' -f $Nom)
}

function Get-FichierSauvegarde {
    <#
       Rend le chemin de la sauvegarde à restaurer : celui donné, sinon msdb.bak dans le dossier de l'export.
       Échoue   : l'export n'en a pas, ou elle a changé depuis (son empreinte est notée).
    #>
    param($Export, [string]$Fichier)
    if ($Fichier) { return $Fichier }
    $bak = Join-Path $Export.Dossier 'msdb.bak'
    if (-not $Export.Empreintes.ContainsKey('msdb.bak') -or -not (Test-Path -LiteralPath $bak)) {
        throw 'Cet export n''a pas de msdb.bak : refaire l''export avec -Sauvegarde, ou donner -FichierSauvegarde.'
    }
    if ((Get-EmpreinteFichier $bak) -ne $Export.Empreintes['msdb.bak']) { throw 'msdb.bak a changé depuis l''export.' }
    return $bak
}

function Test-CorrectifPresent {
    <#
       Refuse de restaurer sur un serveur qui n'a pas le correctif de CVE-2026-47295.
       Pourquoi : l'export cherche les objets piégés, avant et après la sauvegarde. Un correctif vaut mieux qu'une recherche ; s'en
                  passer est un choix, qui s'écrit (audit de sécurité, AUD-14).
    #>
    param($Infos)
    if (Test-CorrectifRestauration $Infos.version) { return }
    throw (
        ('SQL Server {0} n''a pas le correctif de CVE-2026-47295, une injection SQL qui donne plus de droits à un compte ordinaire : y ' +
            'restaurer une base venue d''ailleurs est un risque. Installer la dernière mise à jour cumulative de SQL Server 2025, puis ' +
            'relancer. Pour restaurer quand même, en connaissance de cause : -AccepterSansCorrectif. Rien n''a été changé.') -f
            $Infos.version
    )
}

function Test-SauvegardeControlee {
    <#
       N'accepte qu'une sauvegarde que l'export a contrôlée. Si l'export n'en a noté aucune, un serveur à jour l'accepte quand même, en
       le disant ; un serveur sans le correctif de CVE-2026-47295, non.
       Pourquoi : l'export cherche les objets piégés avant de sauvegarder. Rien ne le garantit pour un autre fichier : son
                  empreinte doit donc être celle que l'export a notée.
    #>
    param($Export, $Infos, [string]$Bak, [bool]$FichierDonne)
    $connue = $(
        if ($Export.Meta.ContainsKey('sauvegarde')) { [string]$Export.Meta['sauvegarde']['empreinte'] } else { '' }
    )
    $autre = $FichierDonne -and -not $connue
    if ($FichierDonne -and $connue) {
        # Ce chemin est celui que SQL Server voit : lancée d'un autre poste, la commande ne l'y trouve pas (relecture 1.2, T25).
        try { $autre = (Get-EmpreinteFichier $Bak) -ne $connue }
        catch {
            throw (
                ('l''empreinte de {0} ne peut pas être contrôlée : ce poste ne lit pas ce fichier. {1} Lancer cette commande sur le ' +
                    'nouveau serveur lui-même, dans une console d''administrateur. Rien n''a été changé.') -f $Bak, (Get-MessageErreur $_)
            )
        }
    }
    if ($autre -and $connue) {
        throw (
            'ce fichier n''est pas la sauvegarde faite par cet export : son empreinte est différente. Donner la vraie msdb.bak, ou une ' +
                'copie exacte. Rien n''a été changé.'
        )
    }
    if (Test-CorrectifRestauration $Infos.version) {
        if ($autre) {
            $script:Code = 1
            Write-Ligne ('ATTENTION : l''export n''a noté l''empreinte d''aucune sauvegarde. Rien ne dit que celle-ci a été contrôlée : ne la ' +
                'restaurer que si vous savez d''où elle vient.')
        }
        return
    }
    if ($autre) {
        throw (
            ('SQL Server {0} n''a pas le correctif de CVE-2026-47295. Une sauvegarde peut aussi porter un objet piégé, dont le code ' +
                's''exécute pendant la restauration : rien ne dit que celle-ci a été contrôlée. Installer la dernière mise à jour ' +
                'cumulative, ou refaire l''export avec -Sauvegarde.') -f $Infos.version
        )
    }
    $script:Code = 1
    Write-Ligne (
        ('ATTENTION : SQL Server {0} n''a pas le correctif de CVE-2026-47295. L''export a cherché des objets piégés avant et après ' +
            'la sauvegarde, sans en trouver. Installer quand même la dernière mise à jour cumulative.') -f
            $Infos.version
    )
}

function Test-LectureSauvegarde {
    <#
       Dit si SQL Server a le droit de lire ce fichier. Toute autre erreur rend vrai : l'étape suivante la dira mieux.
       Pourquoi : l'export réserve msdb.bak aux administrateurs. Sur un disque porté d'un serveur à l'autre, ces droits voyagent avec
                  elle, et le service du nouveau serveur ne peut pas la lire (vu au banc, source 2014).
    #>
    param($Connexion, [string]$Bak)
    try {
        [void]@(Invoke-Requete $Connexion 'RESTORE HEADERONLY FROM DISK = @f;' @{ f = $Bak })
        return $true
    }
    catch {
        # 3201 : le fichier ne s'ouvre pas. « 5( » : accès refusé, quelle que soit la langue de Windows.
        $e = Get-ErreurSql $_
        return -not ($e -and @($e.Errors | Where-Object { $_.Number -eq 3201 -and $_.Message -match '\b5\(' }).Count)
    }
}

function Grant-LectureSauvegarde {
    <#
       Donne au service SQL Server de ce serveur le droit de lire msdb.bak.
       Écrit    : ce seul droit, sur ce seul fichier de l'export.
       Échoue   : droits de Windows insuffisants. Le message dit le geste à la main.
    #>
    param($Connexion, $Infos, [string]$Bak)
    $comptes = @(Get-ComptesServiceSql $Connexion $Infos)
    try {
        if (-not $comptes.Count) { throw 'compte du service inconnu de Windows ici' }
        $acl = [System.IO.File]::GetAccessControl($Bak)
        foreach ($c in $comptes) {
            $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule ($c, 'Read', 'Allow')))
        }
        [System.IO.File]::SetAccessControl($Bak, $acl)
    }
    catch {
        throw (
            ('le compte du service SQL Server ({0}) ne peut pas lire msdb.bak, et ce droit n''a pas pu lui être donné : {1} Le faire à ' +
                'la main (propriétés du fichier, Sécurité), ou la copier dans un dossier de sauvegarde du serveur et donner ' +
                '-FichierSauvegarde.') -f (Get-CompteServiceSql $Connexion), (Get-MessageErreur $_)
        )
    }
    Write-Ligne 'Le service SQL Server de ce serveur reçoit le droit de lire msdb.bak, et elle seule.'
}

function Get-EnteteSauvegarde {
    <#
       Rend l'en-tête de la sauvegarde, après avoir vérifié que c'est une msdb, seule dans le fichier, et celle de ce serveur.
       Pourquoi : un serveur renommé après son installation y porte l'un ou l'autre nom (relecture, S4).
    #>
    param($Connexion, $Export, [string]$Bak)
    try { $entete = @(Invoke-Requete $Connexion 'RESTORE HEADERONLY FROM DISK = @f;' @{ f = $Bak }) }
    catch {
        throw (
            ('la sauvegarde ne se lit pas depuis SQL Server : {0} Le compte de son service ({1}) doit pouvoir lire ce ' +
                'fichier : au besoin, le copier dans un dossier de sauvegarde du serveur et donner -FichierSauvegarde.') -f
                (Get-MessageErreur $_), (Get-CompteServiceSql $Connexion)
        )
    }
    if ($entete.Count -ne 1) { throw ('{0} contient {1} sauvegardes : une seule est attendue.' -f $Bak, $entete.Count) }
    $h = $entete[0]
    if ([string]$h.DatabaseName -ne 'msdb') {
        throw ('Ce fichier est une sauvegarde de {0}, pas de msdb.' -f $h.DatabaseName)
    }
    $noms = @([string]$Export.Source['serveur'], [string]$Export.Source['nom_interne'], [string]$Export.Source['machine'])
    if ($noms -notcontains [string]$h.ServerName) {
        throw ('Sauvegarde du serveur {0}, alors que l''export vient de {1}.' -f $h.ServerName, $Export.Source['serveur'])
    }
    return $h
}

function Get-FichiersCopie {
    <#
       Rend, pour chaque fichier de la sauvegarde, son nom logique et le chemin où il ira.
       Échoue   : un fichier du même nom existe déjà. Il n'est jamais écrasé.
    #>
    param($Connexion, $Infos, [string]$Nom, [string]$Bak, [string]$DossierDonnees)
    $donnees = $(if ($DossierDonnees) { $DossierDonnees } else { [string]$Infos.dossier_donnees })
    $journaux = $(if ($DossierDonnees) { $DossierDonnees } else { [string]$Infos.dossier_journaux })
    $i = 0
    foreach ($x in @(Invoke-Requete $Connexion 'RESTORE FILELISTONLY FROM DISK = @f;' @{ f = $Bak })) {
        $i++
        $journal = [string]$x.Type -eq 'L'
        $chemin = '{0}\{1}_{2}.{3}' -f
            $(if ($journal) { $journaux } else { $donnees }).TrimEnd('\'), ($Nom -replace ' ', '_'), $i,
            $(if ($journal) { 'ldf' } elseif ($i -eq 1) { 'mdf' } else { 'ndf' })
        $q = 'SELECT CONVERT(int, x.file_exists) FROM sys.dm_os_file_exists(@f) AS x;'
        if ([int](Get-Scalaire $Connexion $q @{ f = $chemin }) -eq 1) { throw ('Le fichier {0} existe déjà.' -f $chemin) }
        [pscustomobject]@{ Logique = [string]$x.LogicalName; Chemin = $chemin }
    }
}

function Restore-CopieAncienne {
    <#
       Restaure la copie, accès réservé dès le départ. Sans REPLACE : une base existante ne peut pas être écrasée.
       Échoue   : disque plein, droits du compte de SQL Server sur le dossier, version refusée. Une restauration interrompue
                  peut laisser une base « en cours de restauration » : Test-NomCopie le dira à la relance.
    #>
    param($Connexion, [string]$Nom, [string]$Bak, [object[]]$Fichiers)
    $c = $Connexion.CreateCommand()
    try {
        $c.CommandTimeout = 0
        $deplacer = @()
        [void]$c.Parameters.AddWithValue('@f', $Bak)
        for ($i = 0; $i -lt $Fichiers.Count; $i++) {
            $deplacer += ('MOVE @l{0} TO @p{0}' -f $i)
            [void]$c.Parameters.AddWithValue('@l' + $i, $Fichiers[$i].Logique)
            [void]$c.Parameters.AddWithValue('@p' + $i, $Fichiers[$i].Chemin)
        }
        $c.CommandText = 'USE master; RESTORE DATABASE [{0}] FROM DISK = @f WITH {1}, CHECKSUM, RESTRICTED_USER, RECOVERY;' -f
            $Nom, ($deplacer -join ', ')
        [void]$c.ExecuteNonQuery()
    }
    catch {
        $m = Get-MessageErreur $_
        if ($m -match '\b3168\b') {
            $m += (' SQL Server refuse cette msdb plus ancienne même sous un autre nom : voir « Si la copie est refusée » ' +
                'dans GUIDE.md.')
        }
        throw $m
    }
    finally { $c.Dispose() }
}

function Close-CopieAncienne {
    <#
       Ferme la copie : déclencheurs coupés, plus de TRUSTWORTHY, de chaînage ni de Service Broker, guest dehors, anciens db_owner
       retirés, accès réservé aux administrateurs, lecture seule.
       Les déclencheurs d'abord : un déclencheur DDL caché dans l'ancienne msdb s'exécuterait avec vos droits au premier ordre envoyé
                  dans la copie, REVOKE par exemple (audit de sécurité, S2). Les couper n'en déclenche aucun.
       Pourquoi : guest entre toujours dans une msdb restaurée, un login sans aucun droit y lirait l'historique. Et
                  RESTRICTED_USER laisse entrer les db_owner de la base : ils sont retirés de la copie, et nommés.
    #>
    param($Connexion, [string]$Nom)
    Invoke-Lot $Connexion ('EXEC [{0}].sys.sp_executesql N''DISABLE TRIGGER ALL ON DATABASE;'';' -f $Nom)
    foreach ($o in 'SET TRUSTWORTHY OFF', 'SET DB_CHAINING OFF', 'SET DISABLE_BROKER WITH ROLLBACK IMMEDIATE') {
        Invoke-Lot $Connexion ('ALTER DATABASE [{0}] {1};' -f $Nom, $o)
    }
    Invoke-Lot $Connexion ('EXEC [{0}].sys.sp_executesql N''REVOKE CONNECT FROM [guest];'';' -f $Nom)
    $membres = @(
        Invoke-Requete $Connexion ('
            SELECT m.name
            FROM [{0}].sys.database_role_members AS x
            JOIN [{0}].sys.database_principals AS r ON r.principal_id = x.role_principal_id
            JOIN [{0}].sys.database_principals AS m ON m.principal_id = x.member_principal_id
            WHERE r.name = N''db_owner'' AND m.principal_id > 4;' -f $Nom)
    )
    foreach ($m in $membres) {
        Invoke-Lot $Connexion (
            ('DECLARE @s nvarchar(max) = N''ALTER ROLE [db_owner] DROP MEMBER '' + QUOTENAME(@n) + N'';''; ' +
                'EXEC [{0}].sys.sp_executesql @s;') -f $Nom
        ) @{ n = [string]$m.name }
        Write-Ligne ('  « {0} » n''est plus db_owner de la copie.' -f (ConvertTo-Affichage $m.name))
    }
    Invoke-Lot $Connexion ('ALTER DATABASE [{0}] SET RESTRICTED_USER WITH ROLLBACK IMMEDIATE;' -f $Nom)
    Invoke-Lot $Connexion ('ALTER DATABASE [{0}] SET READ_ONLY WITH ROLLBACK IMMEDIATE;' -f $Nom)
}

function Test-CopiePiegee {
    <#
       Cherche dans la copie les tables qui ne sont plus celles de Microsoft, et les dit.
       Pourquoi : lues par un administrateur, elles exécuteraient le code d'un autre avec ses droits. Le catalogue de la copie
                  se lit depuis la copie : il faut une connexion à elle.
    #>
    param([scriptblock]$Reouvrir, [string]$Nom)
    $cb = & $Reouvrir $Nom
    try {
        $fausses = @(Get-TableFalsifiee -Connexion $cb -Tables @($script:TablesLues + $script:TablesMsdb))
        $fausses += @(Get-FauxObjetSysteme -Connexion $cb)
    }
    finally { $cb.Dispose() }
    foreach ($t in $fausses) {
        $script:Code = 1
        Write-Ligne ('DANGER : dans la copie, « {0} » : {1}. Ne pas la lire.' -f $t.Nom, $t.Quoi)
    }
}

function Test-CopieFermee {
    <# Relit l'état de la copie, l'affiche, et échoue si elle n'est pas fermée comme prévu. #>
    param($Connexion, [string]$Nom)
    $e = @(
        Invoke-Requete $Connexion '
            SELECT d.state_desc AS etat, d.user_access_desc AS acces, d.is_read_only AS lecture,
                d.is_trustworthy_on AS confiance, d.is_db_chaining_on AS chaine, d.is_broker_enabled AS broker
            FROM sys.databases AS d
            WHERE d.name = @n;' @{ n = $Nom }
    )[0]
    Write-Ligne (
        '{0} : {1}, accès {2}, lecture seule {3}, TRUSTWORTHY {4}, chaînage {5}, Service Broker {6}.' -f
            $Nom, $e.etat, $e.acces, $e.lecture, $e.confiance, $e.chaine, $e.broker
    )
    if (-not $e.lecture -or $e.confiance -or $e.chaine -or $e.broker -or $e.acces -ne 'RESTRICTED_USER') {
        throw 'La copie n''est pas fermée comme prévu.'
    }
}
#endregion 57-Import-Ancienne

#region commandes
function Invoke-CommandeExport {
    [CmdletBinding()]
    param(
        [string]$Dossier = '',
        [string]$Serveur = '.',
        [switch]$Sauvegarde,
        [string]$DossierSauvegarde = '',
        [switch]$Compresser,
        [System.Management.Automation.PSCredential]$Identifiant,
        [switch]$AccepterCertificat
    )

    $ErrorActionPreference = 'Stop'
    try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { $null = $_ }
    $cn = $null
    try {
        $refus = Test-VersionPowerShell
        if ($refus) { throw $refus }
        Show-DroitsScripts
        if (-not $Dossier) { $Dossier = (Get-Location -PSProvider FileSystem).ProviderPath }
        $liaison = @{ Serveur = $Serveur; Identifiant = $Identifiant; AccepterCertificat = $AccepterCertificat }
        $cn = Open-Connexion @liaison -Base 'msdb' -Application 'Exporter-Msdb'
        $infos = Get-InfosServeur $cn
        Write-Ligne (
            'Serveur lu : {0}, SQL Server {1}, {2}. Connecté en tant que {3}.' -f
                $infos.serveur, $infos.version, $infos.edition, $infos.moi
        )
        if ($AccepterCertificat) {
            Write-Ligne 'ATTENTION : le certificat du serveur est accepté sans être vérifié (-AccepterCertificat).'
        }
        $choix = @{
            Dossier = $Dossier
            Sauvegarde = $Sauvegarde
            DossierSauvegarde = $DossierSauvegarde
            Compresser = $Compresser
            Local = (Test-ServeurLocal $Serveur)
        }
        Invoke-Export -Connexion $cn -Infos $infos @choix
        $global:LASTEXITCODE = $script:Code
        return
    }
    catch {
        Write-Echec $_
        Write-Ligne 'FIN : export échoué'
        $global:LASTEXITCODE = 2
    }
    finally {
        try { [void]@(Close-LotsFamilles) } catch { $null = $_ }
        if ($cn) { $cn.Dispose() }
        Restore-Langue
    }
}

function Invoke-CommandeImport {
    [CmdletBinding()]
    param(
        [string]$Dossier = '',
        [string]$Empreinte = '',
        [string]$Serveur = '.',
        [switch]$Executer,
        [string]$Correspondances = '',
        [switch]$AvecDroitsForts,
        [switch]$AvecDroitsPublics,
        [switch]$AvecObjetsAjoutes,
        [switch]$AvecJetonsAlerte,
        [switch]$AvecExportIncomplet,
        [switch]$RestaurerAncienne,
        [string]$NomAncienne = 'msdb_ancienne',
        [string]$FichierSauvegarde = '',
        [switch]$AccepterSansCorrectif,
        [string]$DossierDonnees = '',
        [switch]$SaisirSecrets,
        [switch]$Reactiver,
        [string[]]$Seulement = @(),
        [switch]$Annuler,
        [System.Management.Automation.PSCredential]$Identifiant,
        [switch]$AccepterCertificat
    )

    $ErrorActionPreference = 'Stop'
    # Nom du geste, pour la dernière ligne, et son accord : « import échoué », « réactivation échouée ».
    $geste = 'import échoué'
    if ($Annuler) { $geste = 'retour en arrière échoué' }
    elseif ($Reactiver) { $geste = 'réactivation échouée' }
    elseif ($RestaurerAncienne) { $geste = 'restauration échouée' }
    elseif ($SaisirSecrets) { $geste = 'saisie des secrets échouée' }
    elseif (-not $Executer) { $geste = 'simulation échouée' }

    try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { $null = $_ }
    $cn = $null
    try {
        $refus = Test-VersionPowerShell
        if ($refus) { throw $refus }
        Show-DroitsScripts
        if (@($RestaurerAncienne, $SaisirSecrets, $Reactiver, $Annuler | Where-Object { $_ }).Count -gt 1) {
            throw 'Un seul geste à la fois : -RestaurerAncienne, -SaisirSecrets, -Reactiver ou -Annuler.'
        }
        if ($Seulement.Count -and -not $Reactiver) { throw '-Seulement ne sert qu''avec -Reactiver.' }

        # 1. L'export, vérifié avant de se connecter : un dossier abîmé ne doit même pas ouvrir de connexion.
        $sansLots = $RestaurerAncienne -or $SaisirSecrets -or $Reactiver -or $Annuler
        $export = Open-Export -Dossier $Dossier -Empreinte $Empreinte -SansLots:$sansLots
        if (-not $sansLots) { [void](Get-LotsVerifies $export) }

        # 2. La cible, et la preuve que c'est bien elle.
        $liaison = @{ Serveur = $Serveur; Identifiant = $Identifiant; AccepterCertificat = $AccepterCertificat }
        $cn = Open-Connexion @liaison -Base 'msdb' -Application 'Importer-Msdb'
        $infos = Get-InfosServeur $cn
        if ($Executer) { Start-JournalImport $export $infos $geste }
        Show-Export $export
        # Avant la première lecture de msdb, journal compris : ses tables sont-elles encore celles de Microsoft ? Qui n'est pas
        # administrateur sera refusé juste après, par Test-Cible.
        $lire = [int]$infos.administrateur -eq 1 -and -not $RestaurerAncienne
        if ($lire) { Test-TablesCible $cn }
        Set-FichierEtat $export.Dossier $infos $(if ($lire) { $cn } else { $null })
        if (-not $RestaurerAncienne) { Show-JournauxIgnores $export }
        Write-Ligne ('Cible : {0}, SQL Server {1}. Connecté en tant que {2}.' -f $infos.serveur, $infos.version, $infos.moi)
        if ($AccepterCertificat) {
            Write-Ligne 'ATTENTION : le certificat du serveur est accepté sans être vérifié (-AccepterCertificat).'
        }
        if (-not $Executer) { Write-Ligne 'SIMULATION : rien n''est changé. Ajouter -Executer pour faire vraiment.' }
        Test-Cible $cn $export $infos
        if ($Executer) {
            Lock-Cible $cn
            New-FichierReserve $script:FichierEtat
            Test-PlaceJournal $export
        }

        # 3. Le geste demandé.
        if ($RestaurerAncienne) {
            $copie = @{
                Nom = $NomAncienne
                Fichier = $FichierSauvegarde
                DossierDonnees = $DossierDonnees
                AccepterSansCorrectif = $AccepterSansCorrectif
                Reouvrir = { param($Base) Open-Connexion @liaison -Base $Base -Application 'Importer-Msdb' }
            }
            Invoke-RestaurationAncienne $cn $export $infos @copie -Executer:$Executer
        }
        else {
            $accords = @(
                if ($AvecDroitsForts) { 'droits-forts' }
                if ($AvecDroitsPublics) { 'droits-publics' }
                if ($AvecObjetsAjoutes) { 'objets' }
                if ($AvecJetonsAlerte) { 'jetons' }
            )
            $complet = $Executer -and -not $AvecExportIncomplet
            if ($SaisirSecrets) {
                if ($complet) { Test-ExportComplet $export 'saisir quand même les autres mots de passe' }
                Invoke-SaisieSecrets $cn $export $infos -Executer:$Executer
            }
            elseif ($Reactiver) {
                if ($complet) { Test-ExportComplet $export 'réactiver quand même le reste' }
                Invoke-Reactivation $cn $export $Seulement -Executer:$Executer
            }
            elseif ($Annuler) { Invoke-RetourArriere $cn $export $infos $accords -Executer:$Executer }
            else {
                if ($Executer) {
                    Show-JournalFragile
                    Test-ListeOriginale $export
                }
                if ($complet) { Test-ExportComplet $export }
                $choix = @{ Accords = $accords; Correspondances = $Correspondances; Executer = $Executer }
                Invoke-Import $cn $export $infos @choix
            }
        }
        $global:LASTEXITCODE = $script:Code
        return
    }
    catch {
        Write-Echec $_
        Write-Ligne ('FIN : {0}' -f $geste)
        $global:LASTEXITCODE = 2
    }
    finally {
        if ($cn) { $cn.Dispose() }
        Restore-Langue
    }
}

function Invoke-CommandeComparaison {
    [CmdletBinding()]
    param(
        [string]$Dossier = '',
        [string]$Empreinte = '',
        [string]$Serveur = '.',
        [string]$Correspondances = '',
        [string]$Rapport = '',
        [System.Management.Automation.PSCredential]$Identifiant,
        [switch]$AccepterCertificat
    )

    $ErrorActionPreference = 'Stop'
    try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { $null = $_ }
    $cn = $null
    try {
        $refus = Test-VersionPowerShell
        if ($refus) { throw $refus }
        Show-DroitsScripts
        $export = Open-Export -Dossier $Dossier -Empreinte $Empreinte -SansLots
        $liaison = @{ Serveur = $Serveur; Identifiant = $Identifiant; AccepterCertificat = $AccepterCertificat }
        $cn = Open-Connexion @liaison -Base 'msdb' -Application 'Comparer-Msdb'
        $infos = Get-InfosServeur $cn
        if ([int]$infos.administrateur -ne 1) { throw 'Il faut être sysadmin sur le serveur comparé.' }
        if ($AccepterCertificat) {
            Write-Ligne 'ATTENTION : le certificat du serveur est accepté sans être vérifié (-AccepterCertificat).'
        }
        Test-TablesCible $cn
        Invoke-Comparaison $cn $export $infos $Correspondances $Rapport
        $global:LASTEXITCODE = $script:Code
        return
    }
    catch {
        Write-Echec $_
        Write-Ligne 'FIN : comparaison échouée'
        $global:LASTEXITCODE = 2
    }
    finally {
        if ($cn) { $cn.Dispose() }
        Restore-Langue
    }
}
#endregion commandes

Export-ModuleMember
}

function Invoke-Msdb {
    <# Joue une commande dans un module neuf. Interne : employer Export-Msdb, Import-Msdb ou Compare-Msdb. #>
    param([string]$Commande, [System.Collections.IDictionary]$Parametres)
    $module = New-Module -Name 'Msdb-ToutEnUn' -ScriptBlock $script:CodeMsdb
    & $module { param($Commande, $Parametres) & $Commande @Parametres } $Commande $Parametres
}

function Export-Msdb {
<#
.SYNOPSIS
    Sort tout ce que msdb contient d'utile vers des scripts T-SQL rejouables, sans rien changer sur le serveur.
.DESCRIPTION
    À lancer sur l'ANCIEN serveur (SQL Server 2014 à 2022). Écrit un dossier daté, msdb_<serveur>_<date> :

      NN-famille.sql               un fichier par famille, dans l'ordre de rejeu. Un lot par élément, rejouable sans
                                   doublon, chacun dans sa transaction ; travaux et alertes créés DÉSACTIVÉS
                                   (90 et 97 : le code ajouté par vos équipes, à relire avant de le rejouer)
      99-annexe-non-rejoue.sql     pour lecture : ce qu'une fonction de SQL Server doit recréer elle-même
      inventaire.json              chaque élément, ses réglages, ce dont il a besoin, et les comptes par genre
      A-REFAIRE-A-LA-MAIN.md       ce qui ne peut pas être repris, et le geste à faire. À LIRE EN PREMIER
      CORRESPONDANCES.csv          comptes, lecteurs, partages et serveurs à remplacer au besoin : à remplir, puis à donner
                                   à l'import
      EMPREINTES-SHA256.txt        écrit en dernier : sans lui, l'export n'est pas terminé, et l'import le refuse
      export.log                   le journal
      msdb.bak                     seulement avec -Sauvegarde

    LECTURE SEULE : aucun changement, aucun travail arrêté. Seule exception, demandée par -Sauvegarde : SQL Server note
    lui-même cette sauvegarde dans l'historique de l'ancienne msdb. COPY_ONLY ne dérange pas vos sauvegardes habituelles.

    Avant de lire une table de msdb, le script vérifie par le catalogue que c'est celle de Microsoft. Si l'une a été remplacée
    ou modifiée, il s'arrête sans la lire et la nomme : la lire exécuterait du code avec vos droits.

    Les mots de passe des credentials et des comptes de messagerie ne sortent jamais. Celui qui est écrit dans une commande est
    remplacé par MOT_DE_PASSE_A_SAISIR et signalé ; un paquet SSIS où il se lit en clair est écarté, et cité. Ils sont reconnus à
    leur forme, et aucune liste de formes n'est complète : une étape qui cite un compte sans mot de passe reconnu est listée « à
    relire ». Traiter le dossier comme un secret, et changer ces mots de passe.
.PARAMETER Dossier
    Dossier où créer le dossier daté. Défaut : le dossier courant. Le dossier daté est réservé aux administrateurs : il décrit
    tout le serveur. S'il faut créer ce dossier-ci aussi, il est réservé de même.
.PARAMETER Serveur
    Instance à lire, par exemple . ou SRV-SQL\INSTANCE. Défaut : l'instance locale.
.PARAMETER Sauvegarde
    Fait aussi une sauvegarde COPY_ONLY de msdb, pour la restaurer à côté sur le nouveau serveur et y lire les historiques.
    Elle contient en clair les mots de passe écrits dans des commandes : la supprimer dès que la copie est restaurée.
    S'il n'y a pas la place, l'export s'arrête avant d'avoir rien lu, et dit combien il en faut.
.PARAMETER DossierSauvegarde
    Où SQL Server écrit cette sauvegarde, vu depuis le serveur (chemin local du serveur, ou partage). Défaut : le dossier de
    l'export, si le script tourne sur le serveur lui-même.
.PARAMETER Compresser
    Compresse la sauvegarde.
.PARAMETER Identifiant
    Compte SQL Server (Get-Credential). Défaut : le compte Windows qui lance le script.
.PARAMETER AccepterCertificat
    Serveur distant dont le certificat n'est pas reconnu : l'accepter quand même. La liaison reste chiffrée, mais rien ne prouve
    que c'est le bon serveur.
.INPUTS
    Aucune : ce script ne lit rien dans le pipeline.
.OUTPUTS
    Du texte. Dernière ligne : « FIN : export terminé, N point(s) à la main », « FIN : export terminé SANS la sauvegarde
    demandée, ... », « FIN : export incomplet, ... », « FIN : export refusé » ou « FIN : export échoué ».
    Code rendu dans $LASTEXITCODE : 0 tout est exporté ; 1 exporté, avec des points à faire à la main ; 2 refus, échec, ou famille illisible.
.EXAMPLE
    Export-Msdb -Dossier D:\Migration

    Exporte l'instance locale dans D:\Migration\msdb_<serveur>_<date>.
.EXAMPLE
    Export-Msdb -Dossier D:\Migration -Sauvegarde

    La même chose, plus msdb.bak, pour garder les historiques.
.EXAMPLE
    Export-Msdb -Dossier D:\Migration -Serveur 'SRV-SQL\COMPTA' -Sauvegarde -DossierSauvegarde 'E:\Sauvegardes'

    Instance nommée d'un autre serveur. E:\Sauvegardes est un dossier de CE serveur-là.
.NOTES
    Droits : sysadmin sur l'ancien serveur ; les credentials et les réglages de l'Agent ne se lisent pas autrement.
    Windows PowerShell 5.1. Aucun module, aucune connexion Internet.
.LINK
    GUIDE.md
#>
    [CmdletBinding()]
    param(
        [string]$Dossier = '',
        [string]$Serveur = '.',
        [switch]$Sauvegarde,
        [string]$DossierSauvegarde = '',
        [switch]$Compresser,
        [System.Management.Automation.PSCredential]$Identifiant,
        [switch]$AccepterCertificat
    )

    Invoke-Msdb 'Invoke-CommandeExport' $PSBoundParameters
}

function Import-Msdb {
<#
.SYNOPSIS
    Rejoue sur SQL Server 2025 un export fait par Export-Msdb. Sans -Executer, simule et ne change rien.
.DESCRIPTION
    À lancer sur le NOUVEAU serveur, après les logins et les bases. Cinq gestes, un à la fois :

      (aucune option)       import : rejoue les fichiers .sql de l'export, élément par élément
      -RestaurerAncienne    restaure msdb.bak à côté, sous un autre nom, fermée et en lecture seule
      -SaisirSecrets        demande au clavier les mots de passe que l'export ne pouvait pas lire
      -Reactiver            le jour de la bascule : réactive ce qui était actif sur l'ancien serveur
      -Annuler              retour en arrière : retire ce que CE script a créé, et rien d'autre

    Règles tenues :
      - les empreintes de l'export sont vérifiées, et c'est le contenu vérifié qui est joué ; un fichier ajouté ne l'est jamais ;
      - l'ancien serveur est refusé : la cible doit être un SQL Server 2025 ;
      - ce qui existe déjà n'est ni écrasé ni supprimé ; un droit refusé ou retiré sur ce serveur n'est pas redonné ;
      - seuls les réglages de l'Agent, de la messagerie, des stratégies et du collecteur sont remplacés, la valeur d'avant montrée
        et notée ; changés depuis par quelqu'un, ils ne sont plus touchés ;
      - travaux, alertes et stratégies sont créés DÉSACTIVÉS ; leur état d'origine est dans inventaire.json ;
      - un élément est créé en entier ou pas du tout. L'import relancé, ou repris après une coupure, ne crée pas de doublon ;
      - s'il manque un propriétaire, un proxy, une base ou un opérateur, l'élément n'est pas créé et la raison est dite : jamais
        « sa » à la place d'un propriétaire, jamais une étape sans son proxy.

    Écrit dans le dossier de l'export : import_<serveur>.log, le journal, et import_<serveur>.etat, ce qui a été créé. Garder ce
    dernier : la reprise, la réactivation et le retour en arrière en dépendent. Il est réservé aux administrateurs ; un journal
    qu'un autre pourrait écrire n'est pas suivi.
.PARAMETER Dossier
    Dossier daté produit par Export-Msdb.
.PARAMETER Empreinte
    L'empreinte que l'export a affichée (64 caractères) et que vous avez notée ailleurs. Si ce n'est pas la sienne, rien n'est
    fait : ce dossier a été modifié, ou ce n'est pas le bon.
.PARAMETER Serveur
    Instance cible, SQL Server 2025. Défaut : l'instance locale.
.PARAMETER Executer
    Fait vraiment. Sans lui, tout est simulé, pour chacun des gestes.
.PARAMETER Correspondances
    Fichier CORRESPONDANCES.csv rempli : comptes à remplacer, et lecteurs, partages ou noms de serveur à remplacer dans les
    commandes et fichiers de sortie des étapes. Rien n'est remplacé sans lui ; chaque remplacement est affiché.
.PARAMETER AvecDroitsForts
    Rend aussi les membres de db_owner, db_securityadmin, db_ddladmin, db_datawriter, db_accessadmin, db_ssisadmin, dc_admin et
    PolicyAdministratorRole, et les droits directs qui valent autant : CONTROL, ALTER, écrire dans une table de Microsoft, exécuter
    une procédure de Microsoft qui ne vérifie pas qui l'appelle... Dans msdb, ils mènent à l'administration du serveur entier.
.PARAMETER AvecDroitsPublics
    Rend aussi ce qui est ouvert à tous (public et guest) : droits, profils de courriel, proxys, paquets SSIS modifiables. Un droit
    refusé à tous est toujours remis, sans cet accord. Un droit fort donné à tous demande les deux accords.
.PARAMETER AvecObjetsAjoutes
    Recrée aussi les tables, vues, procédures, déclencheurs et autres objets ajoutés dans msdb. Relire d'abord
    90-objets-ajoutes.sql et 97-declencheurs-ddl.sql : ce code tournera sur le nouveau serveur, parfois avec les droits de sa. Un
    déclencheur DDL est recréé coupé : l'import donne l'ordre qui l'active, à jouer une fois son texte lu.
.PARAMETER AvecJetonsAlerte
    Remet le remplacement des jetons dans les travaux lancés par une alerte. Il laisse un texte du journal Windows entrer dans
    une commande.
.PARAMETER AvecExportIncomplet
    Emploie quand même un export où une famille n'a pas pu être lue, pour importer, réactiver ou saisir les mots de passe. Sans cet
    accord, un tel export n'est que simulé : mieux vaut le refaire. Ce qui manque n'est ni créé, ni réactivé.
.PARAMETER RestaurerAncienne
    Restaure la sauvegarde de l'ancienne msdb sous un autre nom, pour lire ses historiques.
.PARAMETER NomAncienne
    Nom de cette copie. Défaut : msdb_ancienne.
.PARAMETER FichierSauvegarde
    Sauvegarde à restaurer, vue du serveur cible. Défaut : msdb.bak dans le dossier de l'export. Ce doit être celle de cet export,
    ou sa copie exacte : une autre est refusée.
.PARAMETER AccepterSansCorrectif
    Avec -RestaurerAncienne : restaure même si ce SQL Server n'a pas le correctif de CVE-2026-47295, une injection SQL qui donne
    plus de droits à un compte ordinaire. Installer plutôt la dernière mise à jour cumulative.
.PARAMETER DossierDonnees
    Où mettre les fichiers de la copie. Défaut : les dossiers par défaut de l'instance.
.PARAMETER SaisirSecrets
    Demande les mots de passe au clavier, sans les afficher ni les écrire : credentials, comptes SMTP, commandes masquées. Pour une
    commande, dit d'abord à qui appartient le travail : son propriétaire pourra relire ce mot de passe.
.PARAMETER Reactiver
    Réactive les travaux, alertes et stratégies importés qui étaient actifs. À lancer une fois l'Agent de l'ancien serveur arrêté.
    Ce que vous avez coupé depuis une première réactivation reste coupé, et une alerte dont le travail reste coupé aussi.
.PARAMETER Seulement
    Avec -Reactiver : noms exacts des seuls travaux ou alertes à réactiver. Nommer un élément lève la réserve qui le gardait coupé.
.PARAMETER Annuler
    Retire ce que ce script a créé d'après son journal, et remet les réglages à leur valeur d'avant. Restent en place, et c'est
    dit : ce que vous avez ajouté ; un travail, une alerte, une stratégie ou un réglage que vous avez changés depuis ; un
    opérateur, une catégorie ou un proxy que vous employez encore ; et ce dont rien ne prouve qu'il vienne de l'import, sur un
    serveur remis à un instantané ou cloné. Un opérateur ou un compte changé, lui, est retiré. Ne défait que l'import de ce
    dossier : s'il y en a eu un second, l'annuler d'abord, avec le sien.
.PARAMETER Identifiant
    Compte SQL Server (Get-Credential). Défaut : le compte Windows qui lance le script.
.PARAMETER AccepterCertificat
    Accepte un certificat de serveur non reconnu.
.INPUTS
    Aucune : ce script ne lit rien dans le pipeline.
.OUTPUTS
    Du texte. Dernière ligne : « FIN : import terminé, ... », « FIN : simulation terminée, ... », « FIN : ancienne msdb
    restaurée ... », « FIN : secrets saisis, ... », « FIN : réactivation terminée, ... » ou « FIN : retour en arrière terminé,
    ... » ; et si le geste n'est pas allé au bout, « FIN : ... échoué ».
    Code rendu dans $LASTEXITCODE : 0 tout est fait ; 1 terminé, mais des points restent à la main, chacun cité ; 2 refusé ou interrompu.
.EXAMPLE
    Import-Msdb -Dossier D:\Migration\msdb_SRV1_20261230_180000

    Simulation : dit ce qui serait fait, ce qui est déjà en place, et ce qui est impossible, avec la raison.
.EXAMPLE
    Import-Msdb -Dossier D:\Migration\msdb_SRV1_20261230_180000 -Empreinte 0D25EA60...A84C201 -Executer

    Importe, après avoir vérifié que l'export est bien celui dont vous avez noté l'empreinte (la donner en entier). Travaux et
    alertes restent désactivés.
.EXAMPLE
    Import-Msdb -Dossier D:\Migration\msdb_SRV1_20261230_180000 -SaisirSecrets -Executer

    Demande chaque mot de passe manquant.
.EXAMPLE
    Import-Msdb -Dossier D:\Migration\msdb_SRV1_20261230_180000 -Reactiver -Executer

    Le jour de la bascule, une fois l'ancien serveur arrêté.
.EXAMPLE
    Import-Msdb -Dossier D:\Migration\msdb_SRV1_20261230_180000 -Annuler -Executer

    Retour en arrière.
.NOTES
    Droits : sysadmin sur la cible. Windows PowerShell 5.1. Aucun module, aucune connexion Internet.
.LINK
    GUIDE.md
#>
    [CmdletBinding()]
    param(
        [string]$Dossier = '',
        [string]$Empreinte = '',
        [string]$Serveur = '.',
        [switch]$Executer,
        [string]$Correspondances = '',
        [switch]$AvecDroitsForts,
        [switch]$AvecDroitsPublics,
        [switch]$AvecObjetsAjoutes,
        [switch]$AvecJetonsAlerte,
        [switch]$AvecExportIncomplet,
        [switch]$RestaurerAncienne,
        [string]$NomAncienne = 'msdb_ancienne',
        [string]$FichierSauvegarde = '',
        [switch]$AccepterSansCorrectif,
        [string]$DossierDonnees = '',
        [switch]$SaisirSecrets,
        [switch]$Reactiver,
        [string[]]$Seulement = @(),
        [switch]$Annuler,
        [System.Management.Automation.PSCredential]$Identifiant,
        [switch]$AccepterCertificat
    )

    Invoke-Msdb 'Invoke-CommandeImport' $PSBoundParameters
}

function Compare-Msdb {
<#
.SYNOPSIS
    Compare l'export de l'ancienne msdb avec la msdb du nouveau serveur, élément par élément, et dit ce qui manque ou diffère.
.DESCRIPTION
    LECTURE SEULE. L'ancien serveur n'a pas besoin d'être allumé : la référence est le dossier de l'export. La cible est lue par le
    même code que l'export : une différence vient donc du serveur, pas de deux façons de lire.

    Sont comparés les noms ET le contenu : chaque réglage, chaque heure, chaque commande (par sa longueur et son empreinte), chaque
    octet d'un paquet SSIS. Les mots de passe masqués dans l'export le sont aussi ici avant de comparer.

    Pas comparés : l'historique, les pages suspectes, la taille de la base, et les droits que public, guest ou les rôles de
    Microsoft ont en plus sur la cible (ils changent d'une version de SQL Server à l'autre).

    Une ligne par écart :
      MANQUE         présent sur l'ancien serveur, absent d'ici
      DIFFÈRE        présent des deux côtés, avec un réglage différent
      EN TROP        présent ici, inconnu de l'export
      MOT DE PASSE   il en manque un, ou rien ne dit qu'il a été saisi
      DÉSACTIVÉ      importé, à réactiver le jour de la bascule
      ILLISIBLE      une famille n'a pas pu être lue ici ; le résultat est alors dit incomplet (code 2)
    Et une ligne qui n'est pas un écart :
      ACTIFS ICI     actif des deux côtés : tant que l'ancien serveur tourne, le même traitement part deux fois
.PARAMETER Dossier
    Dossier daté produit par Export-Msdb.
.PARAMETER Empreinte
    L'empreinte que l'export a affichée (64 caractères) et que vous avez notée ailleurs. Si ce n'est pas la sienne, rien n'est
    comparé.
.PARAMETER Serveur
    Instance à comparer. Défaut : l'instance locale.
.PARAMETER Correspondances
    Le même fichier que celui donné à l'import : un compte ou un chemin remplacé exprès n'est pas un écart.
.PARAMETER Rapport
    Écrit aussi le résultat dans ce fichier (Markdown). Un nom sans chemin va dans le dossier courant ; la dernière partie de
    l'affichage dit où il est.
.PARAMETER Identifiant
    Compte SQL Server (Get-Credential). Défaut : le compte Windows qui lance le script.
.PARAMETER AccepterCertificat
    Accepte un certificat de serveur non reconnu.
.INPUTS
    Aucune : ce script ne lit rien dans le pipeline.
.OUTPUTS
    Du texte. Dernière ligne : « FIN : comparaison terminée, N écart(s) », « FIN : comparaison incomplète, ... » ou « FIN :
    comparaison échouée ».
    Code rendu dans $LASTEXITCODE : 0 rien ne manque ni ne diffère ; 1 au moins un écart, ou un élément encore à réactiver ; 2 comparaison
    impossible ou incomplète.
.EXAMPLE
    Compare-Msdb -Dossier D:\Migration\msdb_SRV1_20261230_180000

    Compare avec l'instance locale.
.EXAMPLE
    Compare-Msdb -Dossier D:\Migration\msdb_SRV1_20261230_180000 -Rapport D:\Migration\comparaison.md

    La même chose, gardée dans un fichier.
.NOTES
    Droits : sysadmin sur le serveur comparé. Windows PowerShell 5.1. Aucun module, aucune connexion Internet.
.LINK
    GUIDE.md
#>
    [CmdletBinding()]
    param(
        [string]$Dossier = '',
        [string]$Empreinte = '',
        [string]$Serveur = '.',
        [string]$Correspondances = '',
        [string]$Rapport = '',
        [System.Management.Automation.PSCredential]$Identifiant,
        [switch]$AccepterCertificat
    )

    Invoke-Msdb 'Invoke-CommandeComparaison' $PSBoundParameters
}

if ($MyInvocation.InvocationName -ne '.') {
    'Fonctions : Export-Msdb, Import-Msdb, Compare-Msdb. Pour les garder dans cette fenêtre, charger le fichier avec un point devant : . .\Msdb-ToutEnUn.ps1'
}
