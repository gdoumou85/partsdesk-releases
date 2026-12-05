# PartsDesk: one command on the owner's PC (Windows PowerShell, as the owner, NOT "as administrator"):
#     irm <public address of this file> | iex
# From a USB stick:
#     powershell -ExecutionPolicy Bypass -Command "iex ([IO.File]::ReadAllText('E:\install.ps1'))"
#
# 1. installs the PartsDesk program from the latest release of the public installers repository if it is missing
#    (no key; the installer's SHA-256 is checked; the setup asks Windows for administrator rights)
# 2. installs the Claude desktop app if it is missing (winget package Anthropic.Claude)
# 3. links the e-shop skill:  %USERPROFILE%\.claude\skills\partsdesk-eshop  ->  <program>\skill\partsdesk-eshop
#    (a directory junction: program updates replace the skill folder and the link keeps pointing at it)
# 4. adds narrow permission rules to %USERPROFILE%\.claude\settings.json, keeping everything already there
# 5. prints what is left for a person to do
# Running it again repairs; it never deletes data. This file holds NO secret.
# Saved as UTF-8 WITHOUT a BOM: `irm | iex` would read a BOM as part of the first command.

$PartsDeskRepo = 'gdoumou85/partsdesk-releases'
$ProgramDir = Join-Path $env:ProgramFiles 'PartsDesk'
$SkillTarget = Join-Path $ProgramDir 'skill\partsdesk-eshop'
$ChromeExtensionUrl = 'https://chromewebstore.google.com/detail/claude/fcoeoabgfenejglbffodgkkbkcdhcgfn'
$Rules = @(
    'Edit(//c/ProgramData/PartsDesk/inbox/**)',
    'Read(//c/ProgramData/PartsDesk/inbox/**)',
    'PowerShell(powershell -NoProfile -ExecutionPolicy Bypass -File "C:\Program Files\PartsDesk\skill\partsdesk-eshop\check.ps1" *)',
    'PowerShell(powershell -NoProfile -ExecutionPolicy Bypass -File "C:\Program Files\PartsDesk\skill\partsdesk-eshop\get-photo.ps1" *)',
    'PowerShell(powershell -NoProfile -ExecutionPolicy Bypass -File "C:\Program Files\PartsDesk\skill\partsdesk-eshop\pack.ps1" *)'
)

function Test-Elevated {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    return (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Write-Utf8NoBom([string]$Path, [string]$Text) {
    [IO.File]::WriteAllText($Path, $Text, (New-Object Text.UTF8Encoding($false)))
}

function Merge-ClaudeSettings {
    <# Adds each rule to permissions.allow once. Keeps every other key and rule. The owner's settings are never
       replaced: a file this script cannot read safely is left exactly as it is, and the rules are printed to add by
       hand (the function throws). A missing or empty file is created. #>
    param([Parameter(Mandatory = $true)][string]$Path, [Parameter(Mandatory = $true)][string[]]$Allow)
    $byHand = "Δεν άλλαξε τίποτα στο $Path. Προσθέστε με το χέρι στο permissions.allow:`n  " + ($Allow -join "`n  ")
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $settings = New-Object PSObject
    if (Test-Path -LiteralPath $Path) {
        $text = [IO.File]::ReadAllText($Path, [Text.Encoding]::UTF8)
        if ($text.Trim()) {
            try { $settings = $text | ConvertFrom-Json -ErrorAction Stop } catch { $settings = $null }
            if (-not ($settings -is [Management.Automation.PSCustomObject])) {
                throw "Οι ρυθμίσεις του Claude δεν διαβάζονται με ασφάλεια. $byHand"
            }
        }
    }
    $names = @($settings.PSObject.Properties | ForEach-Object { $_.Name })
    if ($names -notcontains 'permissions' -or $null -eq $settings.permissions) {
        $settings | Add-Member -NotePropertyName permissions -NotePropertyValue (New-Object PSObject) -Force
    } elseif (-not ($settings.permissions -is [Management.Automation.PSCustomObject])) {
        throw "Το permissions έχει άγνωστη μορφή. $byHand"
    }
    $current = @()
    $allowNow = $settings.permissions.PSObject.Properties | Where-Object { $_.Name -eq 'allow' }
    if ($allowNow -and $null -ne $allowNow.Value) {
        if ($allowNow.Value -is [string]) { $current = @($allowNow.Value) }
        elseif ($allowNow.Value -is [array]) { $current = @($allowNow.Value | Where-Object { $null -ne $_ }) }
        else { throw "Το permissions.allow έχει άγνωστη μορφή. $byHand" }
    }
    $merged = New-Object System.Collections.ArrayList
    foreach ($r in $current + $Allow) { if (-not $merged.Contains($r)) { [void]$merged.Add($r) } }
    $settings.permissions | Add-Member -NotePropertyName allow -NotePropertyValue ([object[]]$merged.ToArray()) -Force
    Write-Utf8NoBom $Path ($settings | ConvertTo-Json -Depth 50)
}

function Set-SkillLink {
    <# A directory junction LinkPath -> Target. An old junction is replaced (only the link is removed); a real folder
       there is renamed <name>.old-<stamp>. Never deletes files. #>
    param([Parameter(Mandatory = $true)][string]$LinkPath, [Parameter(Mandatory = $true)][string]$Target)
    $parent = Split-Path -Parent $LinkPath
    if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
    $existing = Get-Item -LiteralPath $LinkPath -Force -ErrorAction SilentlyContinue
    if ($existing) {
        if ($existing.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            [IO.Directory]::Delete($LinkPath, $false)       # removes the link itself, never the target's files
        } else {
            $old = $LinkPath + '.old-' + (Get-Date -Format 'yyyyMMdd-HHmmss')
            Rename-Item -LiteralPath $LinkPath -NewName (Split-Path -Leaf $old)
            Write-Output "Υπήρχε ήδη φάκελος $LinkPath· κρατήθηκε ως $old."
        }
    }
    New-Item -ItemType Junction -Path $LinkPath -Target $Target | Out-Null
}

function Install-SkillLink {
    <# Links the skill only when the installed program carries it (an older PartsDesk has no skill folder). #>
    param([Parameter(Mandatory = $true)][string]$Target, [Parameter(Mandatory = $true)][string]$LinkPath)
    if (-not (Test-Path -LiteralPath (Join-Path $Target 'SKILL.md'))) {
        throw 'Το εγκατεστημένο PartsDesk είναι παλιότερη έκδοση χωρίς τη δεξιότητα. Κάντε ενημέρωση από το κουμπί του προγράμματος (Ρυθμίσεις) και τρέξτε ξανά αυτή την εντολή.'
    }
    Set-SkillLink -LinkPath $LinkPath -Target $Target
}

function Invoke-HttpGet {
    <# GET without any key (a public repository). Redirects are followed by hand. Returns the bytes. #>
    param([string]$Url, [string]$Accept)
    for ($hop = 0; $hop -lt 6; $hop++) {
        $req = [Net.HttpWebRequest]::Create($Url)
        $req.AllowAutoRedirect = $false
        $req.Timeout = 300000
        $req.ReadWriteTimeout = 300000
        $req.UserAgent = 'PartsDesk-install'
        $req.Accept = $Accept
        $req.Headers.Add('X-GitHub-Api-Version', '2022-11-28')
        try { $resp = $req.GetResponse() } catch [Net.WebException] {
            if (-not $_.Exception.Response) { throw "Χωρίς σύνδεση με το $(([Uri]$Url).Host)." }
            $resp = $_.Exception.Response
        }
        try {
            $code = [int]$resp.StatusCode
            if ($code -ge 300 -and $code -lt 400) {
                $Url = [Uri]::new([Uri]$Url, $resp.Headers['Location']).AbsoluteUri
                continue
            }
            if ($code -eq 403 -or $code -eq 429) { throw 'Το GitHub δεν απαντά τώρα· δοκιμάστε ξανά αργότερα.' }
            if ($code -eq 404) { throw 'Δεν βρέθηκε έκδοση του PartsDesk.' }
            if ($code -ne 200) { throw "Ο διακομιστής απάντησε $code." }
            $ms = New-Object IO.MemoryStream
            $resp.GetResponseStream().CopyTo($ms)
            return , $ms.ToArray()
        } finally { $resp.Close() }
    }
    throw 'Πάρα πολλές ανακατευθύνσεις.'
}

function Get-LatestSetup {
    <# Downloads the latest PartsDesk-Setup-*.exe of the public installers repository, checks it against the
       release's SHA256SUMS.txt and returns its path. Throws a Greek message on any failure; leaves no file then. #>
    param([Parameter(Mandatory = $true)][string]$Repo, [Parameter(Mandatory = $true)][string]$OutDir,
          [string]$Api = 'https://api.github.com')
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $json = [Text.Encoding]::UTF8.GetString((Invoke-HttpGet "$Api/repos/$Repo/releases/latest" 'application/vnd.github+json'))
    $release = $json | ConvertFrom-Json
    $setup = @($release.assets | Where-Object { $_.name -like 'PartsDesk-Setup-*.exe' })[0]
    $sums = @($release.assets | Where-Object { $_.name -eq 'SHA256SUMS.txt' })[0]
    if (-not $setup -or -not $sums) { throw "Η έκδοση $($release.tag_name) δεν έχει ολοκληρωμένα αρχεία." }
    $sumsText = [Text.Encoding]::UTF8.GetString((Invoke-HttpGet $sums.url 'application/octet-stream'))
    $expected = ''
    foreach ($line in $sumsText -split "`n") {
        $parts = $line.Trim() -split '\s+'
        if ($parts.Count -ge 2 -and $parts[-1].TrimStart('*') -eq $setup.name) { $expected = $parts[0].ToLower() }
    }
    if ($expected.Length -ne 64) { throw 'Το SHA256SUMS.txt δεν έχει το αρχείο εγκατάστασης.' }
    $bytes = Invoke-HttpGet $setup.url 'application/octet-stream'
    $sha = [Security.Cryptography.SHA256]::Create()
    $actual = (($sha.ComputeHash($bytes) | ForEach-Object { $_.ToString('x2') }) -join '')
    if ($actual -ne $expected) { throw 'Το αρχείο εγκατάστασης δεν ταιριάζει με την υπογραφή της έκδοσης. Δεν εγκαταστάθηκε.' }
    if (-not (Test-Path -LiteralPath $OutDir)) { New-Item -ItemType Directory -Path $OutDir -Force | Out-Null }
    $out = Join-Path $OutDir $setup.name
    [IO.File]::WriteAllBytes($out, $bytes)
    return $out
}

function Install-Program {
    if (Test-Path -LiteralPath (Join-Path $ProgramDir 'PartsDesk.exe')) {
        Write-Output 'Το PartsDesk είναι ήδη εγκατεστημένο· οι ενημερώσεις γίνονται από το κουμπί του προγράμματος.'
        return
    }
    Write-Output 'Εγκατάσταση του PartsDesk.'
    $setup = Get-LatestSetup -Repo $PartsDeskRepo -OutDir (Join-Path $env:TEMP 'partsdesk-install')
    Write-Output 'Τα Windows θα ζητήσουν άδεια διαχειριστή.'
    $p = Start-Process -FilePath $setup -PassThru
    $null = $p.Handle                     # keeps the exit code readable
    $p.WaitForExit()                      # not -Wait: that would also wait for the program the setup opens
    Remove-Item -LiteralPath $setup -Force -ErrorAction SilentlyContinue
    if ($p.ExitCode -ne 0 -or -not (Test-Path -LiteralPath (Join-Path $ProgramDir 'PartsDesk.exe'))) {
        throw "Η εγκατάσταση του PartsDesk δεν ολοκληρώθηκε (κωδικός $($p.ExitCode))."
    }
}

function Install-ClaudeApp {
    if (Get-AppxPackage -Name Claude -ErrorAction SilentlyContinue) {
        Write-Output 'Η εφαρμογή Claude είναι ήδη εγκατεστημένη.'
        return
    }
    # claude.ai's own download link answers scripts with a "are you human" check, so the official winget package
    # (publisher Anthropic, PBC; winget checks the file's hash) is used. winget may ask to accept its terms.
    $manual = 'Εγκαταστήστε την εφαρμογή Claude από https://claude.ai/download και τρέξτε ξανά αυτή την εντολή.'
    if (-not (Get-Command winget -ErrorAction SilentlyContinue)) {
        Write-Output "Δεν βρέθηκε το winget. $manual"
        return
    }
    Write-Output 'Εγκατάσταση της εφαρμογής Claude (από την Anthropic, μέσω winget).'
    winget install --id Anthropic.Claude --exact --source winget
    if (-not (Get-AppxPackage -Name Claude -ErrorAction SilentlyContinue)) {
        Write-Output "Η εφαρμογή Claude δεν φαίνεται εγκατεστημένη (winget: $LASTEXITCODE). $manual"
    }
}

function Invoke-Main {
    if (Test-Elevated) {
        Write-Output 'Τρέξτε το σε κανονικό PowerShell, ΟΧΙ «ως διαχειριστής»: η δεξιότητα μπαίνει στον δικό σας λογαριασμό.'
        return
    }
    $ErrorActionPreference = 'Stop'
    try {
        Install-Program
        Install-ClaudeApp
        $claudeDir = Join-Path $env:USERPROFILE '.claude'
        Install-SkillLink -Target $SkillTarget -LinkPath (Join-Path $claudeDir 'skills\partsdesk-eshop')
        Merge-ClaudeSettings -Path (Join-Path $claudeDir 'settings.json') -Allow $Rules
        Write-Output 'Η δεξιότητα partsdesk-eshop και οι άδειές της είναι έτοιμες.'
    } catch {
        Write-Output "ΣΦΑΛΜΑ: $($_.Exception.Message)"
        Write-Output 'Τίποτα δεν χάθηκε. Διορθώστε το και τρέξτε ξανά την ίδια εντολή.'
        return
    }
    Write-Output ''
    Write-Output 'Μένουν (μία φορά):'
    Write-Output '  1. Ανοίξτε την εφαρμογή Claude και συνδεθείτε (χρειάζεται πληρωμένο πρόγραμμα, π.χ. Pro).'
    Write-Output "  2. Στο Chrome βάλτε την επέκταση Claude: $ChromeExtensionUrl"
    Write-Output '     και συνδεθείτε με τον ίδιο λογαριασμό.'
    Write-Output '  3. Στην εφαρμογή Claude → Code, ξεκινήστε συνεδρία στον φάκελο C:\ProgramData\PartsDesk\inbox'
    Write-Output '     και γράψτε π.χ.: «φτιάξε συλλογή από <διεύθυνση e-shop> με τα δυναμό για Toyota».'
    Write-Output '  4. Το Claude αφήνει ένα αρχείο .zip στην Επιφάνεια εργασίας: βάλτε το στο PartsDesk → Αλλαγές ημέρας,'
    Write-Output '     στο ίδιο κουτί με το αρχείο του AJS.'
}

if ($MyInvocation.InvocationName -ne '.') { Invoke-Main }
