# Pulls the production Postgres dumps (StockFlow + HouseBudget + Fichiers) and the
# Fichiers uploads (see Sync-Fichiers) from the server to this PC, so a copy exists
# outside the server. Run daily by the Windows task
# "PharmaStock - Pull prod DB backups". Copy of record: C:\Dev\PharmaStock\deploy\pull-backups.ps1
#
# - Downloads every /root/backups/*.dump not already here (size-checked).
# - Keeps local dumps for 60 days (server keeps 14).
# - On success writes the time to /root/backups/LAST_PULLED; the server's
#   backup-watchdog.sh e-mails an alert when that is older than 72 h.
# - Log: C:\Dev\prod-backups\pull.log
# Uses this user's SSH key (BatchMode, no password prompts).

$ErrorActionPreference = 'Stop'
$Server   = 'root@116.203.144.105'
$Remote   = '/root/backups'
$Root     = 'C:\Dev\prod-backups'
$Dest     = Join-Path $Root 'dumps'
$Log      = Join-Path $Root 'pull.log'
$KeepDays = 60
$ssh = Join-Path $env:WINDIR 'System32\OpenSSH\ssh.exe'
$scp = Join-Path $env:WINDIR 'System32\OpenSSH\scp.exe'
$opts = @('-o', 'BatchMode=yes', '-o', 'ConnectTimeout=20')

function Write-Log($msg) {
    $line = '{0}  {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $msg
    Add-Content -Path $Log -Value $line -Encoding utf8
    Write-Output $line
}

# --- Fichiers uploads (mfspace.lu/fichiers) ---------------------------------------
# The server snapshots /root/apps/mf-files/data/files daily into /root/backups-files/<ts>/
# (files-backup.sh). This mirrors the newest snapshot into $FilesDest (<owner>\<blob>).
# Blobs never change once written (replacing a file creates a new blob), so only
# missing ones are fetched, in tar batches of about 1 GB. Blobs that disappeared from
# the server (deleted files) move to $FilesGone\<date>\ and are kept $KeepDays days,
# matching the local dumps, so any dump kept here can be restored with its files.
$FilesRemote = '/root/backups-files'
$FilesDest   = Join-Path $Root 'fichiers'
$FilesGone   = Join-Path $Root 'fichiers-deleted'
$tarExe      = Join-Path $env:WINDIR 'System32\tar.exe'

function Sync-Fichiers {
    $snap = & $ssh @opts $Server "find $FilesRemote -mindepth 1 -maxdepth 1 -type d -name '20*' 2>/dev/null | sort | tail -1"
    if ($LASTEXITCODE -ne 0) { throw "ssh snapshot lookup failed (exit $LASTEXITCODE)" }
    $snap = "$snap".Trim()
    if (-not $snap) { return 'fichiers: no snapshot yet' }
    if ($snap -notmatch '^/root/backups-files/[0-9-]+$') { throw "unexpected snapshot path: $snap" }

    $rows = & $ssh @opts $Server "cd '$snap' && find . -type f -printf '%P %s\n'"
    if ($LASTEXITCODE -ne 0) { throw "ssh file listing failed (exit $LASTEXITCODE)" }
    $remote = @{}
    foreach ($row in $rows) {
        $p, $s = "$row".Trim() -split ' ', 2
        if ($p -match '^[0-9a-f]{32}/[0-9a-f]{32}$') { $remote[$p] = [int64]$s }
    }

    New-Item -ItemType Directory -Force -Path $FilesDest | Out-Null
    $missing = @($remote.Keys | Where-Object {
        $l = Join-Path $FilesDest ($_ -replace '/', '\')
        -not ((Test-Path $l) -and ((Get-Item $l).Length -eq $remote[$_]))
    })

    # Group the missing blobs into batches of about 1 GB (one tar per batch).
    $batches = @(); $cur = @(); $bytes = 0
    foreach ($p in $missing) {
        if ($cur.Count -and ($bytes + $remote[$p]) -gt 1GB) { $batches += , $cur; $cur = @(); $bytes = 0 }
        $cur += $p; $bytes += $remote[$p]
    }
    if ($cur.Count) { $batches += , $cur }

    $listLocal = Join-Path $env:TEMP 'mf-pull-list.txt'
    $tarLocal  = Join-Path $env:TEMP 'mf-pull.tar'
    foreach ($b in $batches) {
        [IO.File]::WriteAllText($listLocal, (($b -join "`n") + "`n"))
        & $scp @opts -q $listLocal "${Server}:/tmp/mf-pull-list.txt"
        if ($LASTEXITCODE -ne 0) { throw "scp of the file list failed (exit $LASTEXITCODE)" }
        & $ssh @opts $Server "cd '$snap' && tar -cf /tmp/mf-pull.tar -T /tmp/mf-pull-list.txt; rc=`$?; rm -f /tmp/mf-pull-list.txt; exit `$rc"
        if ($LASTEXITCODE -ne 0) { throw "server tar failed (exit $LASTEXITCODE)" }
        & $scp @opts -q "${Server}:/tmp/mf-pull.tar" $tarLocal
        $scpCode = $LASTEXITCODE
        & $ssh @opts $Server 'rm -f /tmp/mf-pull.tar'
        if ($scpCode -ne 0) { throw "scp of the files failed (exit $scpCode)" }
        & $tarExe -xf $tarLocal -C $FilesDest
        $tarCode = $LASTEXITCODE
        Remove-Item $tarLocal -Force -ErrorAction SilentlyContinue
        if ($tarCode -ne 0) { throw "extracting the files failed (exit $tarCode)" }
    }
    Remove-Item $listLocal -Force -ErrorAction SilentlyContinue
    foreach ($p in $missing) {
        $l = Join-Path $FilesDest ($p -replace '/', '\')
        if (-not ((Test-Path $l) -and ((Get-Item $l).Length -eq $remote[$p]))) { throw "size mismatch after download: $p" }
    }

    # Blobs no longer on the server: keep them aside for $KeepDays days.
    $gone = 0
    $today = Join-Path $FilesGone (Get-Date -Format 'yyyyMMdd')
    foreach ($f in Get-ChildItem $FilesDest -Recurse -File) {
        $rel = $f.FullName.Substring($FilesDest.Length + 1) -replace '\\', '/'
        if ($remote.ContainsKey($rel)) { continue }
        $target = Join-Path $today ($rel -replace '/', '\')
        New-Item -ItemType Directory -Force -Path (Split-Path $target) | Out-Null
        Move-Item -Force $f.FullName $target
        $gone++
    }
    Get-ChildItem $FilesDest -Directory | Where-Object { -not (Get-ChildItem $_.FullName -Force) } | Remove-Item -Force
    if (Test-Path $FilesGone) {
        Get-ChildItem $FilesGone -Directory | Where-Object {
            $_.Name -match '^\d{8}$' -and [datetime]::ParseExact($_.Name, 'yyyyMMdd', $null) -lt (Get-Date).AddDays(-$KeepDays)
        } | Remove-Item -Recurse -Force
    }

    $sum = ($remote.Values | Measure-Object -Sum).Sum
    return ('fichiers: snapshot={0} files={1} ({2:N1} MB) new={3} moved-to-deleted={4}' -f (Split-Path $snap -Leaf), $remote.Count, ($sum / 1MB), $missing.Count, $gone)
}

New-Item -ItemType Directory -Force -Path $Dest | Out-Null
try {
    # "name size" for each remote dump
    $listing = & $ssh @opts $Server "cd $Remote && stat -c '%n %s' *.dump"
    if ($LASTEXITCODE -ne 0) { throw "ssh listing failed (exit $LASTEXITCODE)" }

    $new = 0; $have = 0
    foreach ($row in $listing) {
        $name, $size = $row.Trim() -split '\s+', 2
        if ($name -notmatch '^[a-z0-9_-]+\.dump$') { continue }
        $local = Join-Path $Dest $name
        if ((Test-Path $local) -and ((Get-Item $local).Length -eq [int64]$size)) { $have++; continue }

        $tmp = "$local.part"
        & $scp @opts -q "${Server}:$Remote/$name" $tmp
        if ($LASTEXITCODE -ne 0) { throw "scp failed for $name (exit $LASTEXITCODE)" }
        if ((Get-Item $tmp).Length -ne [int64]$size) { Remove-Item $tmp -Force; throw "size mismatch for $name" }
        Move-Item -Force $tmp $local
        $new++
    }
    if (($new + $have) -eq 0) { throw 'no dumps found on the server' }

    # Local retention
    $old = Get-ChildItem $Dest -Filter *.dump | Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-$KeepDays) }
    $old | Remove-Item -Force

    $filesResult = Sync-Fichiers
    Write-Log $filesResult

    & $ssh @opts $Server "date -u +%FT%TZ > $Remote/LAST_PULLED"
    if ($LASTEXITCODE -ne 0) { throw "could not write LAST_PULLED (exit $LASTEXITCODE)" }

    $total = (Get-ChildItem $Dest -Filter *.dump | Measure-Object Length -Sum)
    Write-Log ("OK  new={0} already={1} removed={2} local={3} files {4:N1} MB" -f $new, $have, @($old).Count, $total.Count, ($total.Sum / 1MB))
    exit 0
}
catch {
    Write-Log "FAILED  $($_.Exception.Message)"
    exit 1
}
