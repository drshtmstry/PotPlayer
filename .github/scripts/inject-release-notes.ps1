param(
    [Parameter(Mandatory = $true)]
    [string]$Version,

    [Parameter(Mandatory = $true)]
    [string]$ReleaseNotesUrl,

    [Parameter(Mandatory = $true)]
    [string]$ManifestsRoot
)

$ErrorActionPreference = 'Stop'

Write-Host "============================================================"
Write-Host "              EXTRACT & INJECT RELEASE NOTES                "
Write-Host "============================================================"

# Locate the generated locale manifest for this version
$localeFile = Get-ChildItem -Path $ManifestsRoot -Filter "*.locale.en-US.yaml" -Recurse -ErrorAction SilentlyContinue |
    Where-Object { $_.Directory.Name -eq $Version } |
    Select-Object -First 1

if (-not $localeFile) {
    # Fallback: pick the most recently modified locale file under ManifestsRoot
    $localeFile = Get-ChildItem -Path $ManifestsRoot -Filter "*.locale.en-US.yaml" -Recurse -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending |
        Select-Object -First 1
}

if (-not $localeFile) {
    Write-Error "Could not locate *.locale.en-US.yaml under '$ManifestsRoot'."
    exit 1
}

$manifestDir = $localeFile.Directory.FullName
Write-Host "  Version        : $Version"
Write-Host "  Manifest Dir   : $manifestDir"
Write-Host "  Locale File    : $($localeFile.FullName)"

# Export manifest_dir so komac submit targets only this version's folder
if ($env:GITHUB_OUTPUT) {
    "manifest_dir=$manifestDir" >> $env:GITHUB_OUTPUT
}

# Derive [yyMMdd] tag from version (e.g. 26.10.21.0 -> 261021)
$parts = $Version -split '\.'
if ($parts.Count -lt 3) {
    Write-Warning "Cannot derive [yyMMdd] tag from version '$Version'. Submitting without ReleaseNotes."
    exit 0
}
try {
    $tag = "{0:D2}{1:D2}{2:D2}" -f [int]$parts[0], [int]$parts[1], [int]$parts[2]
} catch {
    Write-Warning "Version '$Version' has non-numeric segments. Submitting without ReleaseNotes."
    exit 0
}
Write-Host "  Searching Tag  : [$tag]"

# Fetch UpdateEng.html as raw bytes and decode strictly as UTF-8 (strip BOM)
try {
    $resp = Invoke-WebRequest -Uri $ReleaseNotesUrl -UseBasicParsing -ErrorAction Stop
    $bytes = $resp.RawContentStream.ToArray()
    $html = [System.Text.Encoding]::UTF8.GetString($bytes).TrimStart([char]0xFEFF)
} catch {
    Write-Warning "Failed to fetch release notes from '$ReleaseNotesUrl': $_. Submitting without ReleaseNotes."
    exit 0
}

$lines = $html -split "\r?\n"

# Find exact [yyMMdd] header
$start = -1
for ($i = 0; $i -lt $lines.Count; $i++) {
    if ($lines[$i].Trim() -eq "[$tag]") {
        $start = $i
        break
    }
}

if ($start -lt 0) {
    Write-Warning "No [$tag] section found in UpdateEng.html yet. Submitting without ReleaseNotes."
    exit 0
}

# Advance past dashed separator line(s) and leading blanks
$idx = $start + 1
while ($idx -lt $lines.Count -and ($lines[$idx].Trim() -match '^-{5,}$' -or [string]::IsNullOrWhiteSpace($lines[$idx]))) {
    $idx++
}

# Collect note lines until the next dashed separator or version header
$noteLines = [System.Collections.Generic.List[string]]::new()
while ($idx -lt $lines.Count -and $lines[$idx].Trim() -notmatch '^-{5,}$' -and $lines[$idx].Trim() -notmatch '^\[\d{6}[^\]]*\]$') {
    $noteLines.Add($lines[$idx].TrimEnd())
    $idx++
}

# Trim trailing blank lines
while ($noteLines.Count -gt 0 -and [string]::IsNullOrWhiteSpace($noteLines[$noteLines.Count - 1])) {
    $noteLines.RemoveAt($noteLines.Count - 1)
}

$notes = ($noteLines -join "`n").Trim()
if ([string]::IsNullOrWhiteSpace($notes)) {
    Write-Warning "Section [$tag] in UpdateEng.html is empty. Submitting without ReleaseNotes."
    exit 0
}

# Enforce WinGet defaultLocale schema ReleaseNotes maxLength (10,000 chars)
if ($notes.Length -gt 10000) {
    $cut = $notes.Substring(0, 9997)
    $lastNl = $cut.LastIndexOf("`n")
    $notes = if ($lastNl -gt 0) { $cut.Substring(0, $lastNl) + "`n..." } else { $cut + "..." }
    Write-Warning "ReleaseNotes exceeded 10,000 characters and was truncated."
}

# Build YAML literal block scalar preserving *, +, - markers verbatim
$indented = ($notes -split "`n" | ForEach-Object { if ($_ -eq "") { "" } else { "  $_" } }) -join "`n"
$blockLines = ("ReleaseNotes: |-`n$indented") -split "`n"

# Read locale YAML line-by-line and replace existing ReleaseNotes block (idempotent for same-version rebuilds)
$yamlLines = [System.IO.File]::ReadAllLines($localeFile.FullName, [System.Text.Encoding]::UTF8)
$outLines = [System.Collections.Generic.List[string]]::new()
$replaced = $false
$i = 0

while ($i -lt $yamlLines.Length) {
    if ($yamlLines[$i] -match '^ReleaseNotes:') {
        $i++
        while ($i -lt $yamlLines.Length -and ($yamlLines[$i] -match '^[ \t]+' -or $yamlLines[$i] -eq '')) {
            $i++
        }
        $outLines.AddRange([string[]]$blockLines)
        $replaced = $true
        continue
    }
    $outLines.Add($yamlLines[$i])
    $i++
}

if (-not $replaced) {
    $insertIdx = $outLines.FindIndex([Predicate[string]]{ param($l) $l -match '^ReleaseNotesUrl:' })
    if ($insertIdx -lt 0) {
        $insertIdx = $outLines.FindIndex([Predicate[string]]{ param($l) $l -match '^ManifestType:' })
    }
    if ($insertIdx -ge 0) {
        $outLines.InsertRange($insertIdx, [string[]]$blockLines)
    } else {
        $outLines.AddRange([string[]]$blockLines)
    }
}

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
[System.IO.File]::WriteAllText($localeFile.FullName, ($outLines -join "`n") + "`n", $utf8NoBom)

Write-Host "[SUCCESS] Injected ReleaseNotes for [$tag] ($($notes.Length) chars)."
