param(
    [Parameter(Mandatory)][ValidateSet('Install', 'Restore')][string]$Mode,
    [string]$GameRoot
)

$ErrorActionPreference = 'Stop'

function Find-RogueTower {
    $steamRoots = @(
        (Get-ItemProperty -LiteralPath 'HKCU:\Software\Valve\Steam' -ErrorAction SilentlyContinue).SteamPath
        (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\WOW6432Node\Valve\Steam' -ErrorAction SilentlyContinue).InstallPath
        (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Valve\Steam' -ErrorAction SilentlyContinue).InstallPath
        [IO.Path]::Combine([Environment]::GetFolderPath('ProgramFilesX86'), 'Steam')
    )
    foreach ($root in ($steamRoots | Where-Object { $_ } | Select-Object -Unique)) {
        $libraries = @($root)
        $vdf = [IO.Path]::Combine($root, 'steamapps\libraryfolders.vdf')
        if ([IO.File]::Exists($vdf)) {
            $folders = [IO.File]::ReadAllText($vdf)
            foreach ($entry in [regex]::Matches($folders, '(?im)^\s*"(?:path|\d+)"\s*"([a-z]:[\\/][^"]*)"')) {
                $libraries += $entry.Groups[1].Value.Replace('\\', '\')
            }
        }
        foreach ($library in $libraries) {
            $candidate = [IO.Path]::Combine($library, 'steamapps\common\Rogue Tower')
            if ([IO.File]::Exists([IO.Path]::Combine($candidate, 'Rogue Tower.exe'))) {
                return $candidate
            }
        }
    }
    throw 'Rogue Tower not found. Pass the game folder to Install.cmd or Restore.cmd.'
}

if ([string]::IsNullOrWhiteSpace($GameRoot)) {
    $GameRoot = Find-RogueTower
}
$game = (Resolve-Path -LiteralPath $GameRoot).ProviderPath
$data = Join-Path $game 'Rogue Tower_Data'
$player = Join-Path $game 'Rogue Tower.exe'
[void](Get-Item -LiteralPath $player)
$originalHashes = [ordered]@{
    'level0' = '419B7D10C6299E9581435B6A33C4DCFB4C8E49F88190D36F23B0301AB6FC7C81'
    'level1' = '7AEEB821A2F68040E75163F294C4B2B0641C51108519DCAC3900D7A6FCE2B8DB'
    'sharedassets0.assets' = 'BA779F215AE9DD292ACFE1E130A8A975C3B6B7E0A6C4FD673F2B707D56F12592'
    'sharedassets1.assets' = '708AFC53F0B386105DFC1D47CE8206079456A950E50A9C4BF0A2C76A97A95C38'
    'Managed\Assembly-CSharp.dll' = '2BE8595CCE3A43F6F258C540DBC5107389DC71892A30109E36DE5953B3B1CAFA'
}

function Get-Digest([string]$path) {
    $stream = [IO.File]::OpenRead($path)
    try {
        $hash = [Security.Cryptography.SHA256]::Create()
        try {
            return [BitConverter]::ToString($hash.ComputeHash($stream)).Replace('-', '')
        } finally { $hash.Dispose() }
    } finally { $stream.Dispose() }
}

function Assert-PlayerClosed {
    foreach ($process in @(Get-Process -Name 'Rogue Tower' -ErrorAction SilentlyContinue)) {
        if ($process.Path -eq $player) {
            throw "Close this copy of Rogue Tower and retry: $player"
        }
    }
}

function Expand-Delta($reader, [string]$original, [string]$output, [long]$size) {
    $source = [IO.File]::ReadAllBytes($original)
    $stream = [IO.File]::Open($output, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    try {
        while ($true) {
            $tag = $reader.ReadByte()
            if ($tag -eq 69) { break }
            if ($tag -eq 67) {
                $offset = $reader.ReadUInt32()
                $length = $reader.ReadUInt32()
                if ([long]$offset + $length -gt $source.Length -or $stream.Position + $length -gt $size) {
                    throw 'Invalid copy span in translation patch.'
                }
                $stream.Write($source, $offset, $length)
            } elseif ($tag -eq 65) {
                $length = $reader.ReadUInt32()
                if ($stream.Position + $length -gt $size -or $length -gt [int]::MaxValue) {
                    throw 'Invalid literal length in translation patch.'
                }
                $bytes = $reader.ReadBytes($length)
                if ($bytes.Length -ne $length) { throw 'Truncated translation patch.' }
                $stream.Write($bytes, 0, $bytes.Length)
            } else {
                throw 'Unknown translation patch command.'
            }
        }
        if ($stream.Length -ne $size -or $reader.BaseStream.ReadByte() -ne -1) {
            throw 'Incorrect translation patch length.'
        }
    } finally {
        $stream.Dispose()
    }
}

function Prepare-File($item) {
    $inputStream = [IO.File]::OpenRead($item.Archive)
    try {
        $gzip = [IO.Compression.GZipStream]::new($inputStream, [IO.Compression.CompressionMode]::Decompress)
        $reader = [IO.BinaryReader]::new($gzip)
        try {
            if ([Text.Encoding]::ASCII.GetString($reader.ReadBytes(5)) -cne 'RTKR1') {
                throw "Unsupported patch format: $($item.Archive)"
            }
            $base = [BitConverter]::ToString($reader.ReadBytes(32)).Replace('-', '')
            $patched = [BitConverter]::ToString($reader.ReadBytes(32)).Replace('-', '')
            $size = $reader.ReadUInt32()
            if ($base -eq $patched -or $base -ne $originalHashes[$item.Name]) {
                throw "Unexpected patch header: $($item.Name)"
            }

            $item.Original = $base
            $item.Before = Get-Digest $item.Path
            if ($item.Before -ne $base -and $item.Before -ne $patched) {
                throw "Unrecognized game file. No changes applied: $($item.Path)"
            }
            $hasBackup = [IO.File]::Exists($item.Backup)
            if ($hasBackup -and (Get-Digest $item.Backup) -ne $base) {
                throw "Existing backup differs from the original: $($item.Backup)"
            }
            if ($item.Before -ne $base -and !$hasBackup) {
                throw "Missing original backup: $($item.Backup)"
            }

            if ($Mode -eq 'Restore') {
                $item.After = $base
                if ($item.Before -ne $base) {
                    [IO.File]::Copy($item.Backup, $item.Stage)
                }
            } else {
                $item.After = $patched
                if ($item.Before -ne $patched) {
                    $source = $item.Path
                    if ($item.Before -ne $base) { $source = $item.Backup }
                    Expand-Delta $reader $source $item.Stage $size
                }
            }
            if ($item.Before -ne $item.After -and (Get-Digest $item.Stage) -ne $item.After) {
                throw "Staged file failed SHA-256 verification: $($item.Name)"
            }
        } finally {
            $reader.Dispose()
        }
    } finally {
        $inputStream.Dispose()
    }
}

function Restore-PreviousFiles($items) {
    for ($index = $items.Count - 1; $index -ge 0; $index--) {
        $item = $items[$index]
        if (!$item.Applied) { continue }
        try {
            if ((Get-Digest $item.Path) -ne $item.After -or (Get-Digest $item.Previous) -ne $item.Before) {
                throw 'A file changed during the operation.'
            }
            [IO.File]::Replace($item.Previous, $item.Path, [NullString]::Value)
            $item.Applied = $false
        } catch {
            $item.KeepPrevious = $true
            Write-Warning "Automatic rollback stopped for $($item.Path). Previous file: $($item.Previous). $_"
        }
    }
}

Assert-PlayerClosed
$lockPath = Join-Path $data 'RogueTowerKR.patch-lock'
$lock = [IO.FileStream]::new($lockPath, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite,
    [IO.FileShare]::None, 4096, [IO.FileOptions]::DeleteOnClose)
$items = [Collections.Generic.List[object]]::new()
try {
    foreach ($name in $originalHashes.Keys) {
        $archive = Join-Path $PSScriptRoot ([IO.Path]::GetFileName($name) + '.rtkr.gz')
        $target = Join-Path $data $name
        $backup = "$target.roguetowerkr-original"
        if (![IO.File]::Exists($archive)) {
            throw "Translation package is missing: $archive"
        }
        $prefix = Join-Path ([IO.Path]::GetDirectoryName($target)) ('roguetowerkr-' + [Guid]::NewGuid().ToString('N'))
        $item = [pscustomobject]@{
            Name = $name; Path = $target; Archive = $archive; Backup = $backup
            Stage = "$prefix.new"; Previous = "$prefix.previous"; BackupStage = "$prefix.backup"
            Original = ''; Before = ''; After = ''; Applied = $false; KeepPrevious = $false
        }
        $items.Add($item)
        Prepare-File $item
    }
    Assert-PlayerClosed
    try {
        foreach ($item in $items) {
            if ((Get-Digest $item.Path) -ne $item.Before) {
                throw "Game file changed since verification: $($item.Path)"
            }
            if ($item.Before -eq $item.After) { continue }
            if ($Mode -eq 'Install' -and ![IO.File]::Exists($item.Backup)) {
                if ($item.Before -ne $item.Original) { throw "Original backup missing: $($item.Name)" }
                [IO.File]::Copy($item.Path, $item.BackupStage)
                if ((Get-Digest $item.BackupStage) -ne $item.Original) { throw "Backup verification failed: $($item.Name)" }
                [IO.File]::Move($item.BackupStage, $item.Backup)
            }
            if ((Get-Digest $item.Backup) -ne $item.Original) { throw "Backup changed: $($item.Name)" }
            [IO.File]::Replace($item.Stage, $item.Path, $item.Previous)
            $item.Applied = $true
            if ((Get-Digest $item.Path) -ne $item.After) { throw "File verification failed: $($item.Name)" }
        }
    } catch {
        Restore-PreviousFiles $items
        throw
    }
    if ($Mode -eq 'Restore') {
        foreach ($item in $items) {
            if ([IO.File]::Exists($item.Backup) -and (Get-Digest $item.Path) -eq $item.Original -and (Get-Digest $item.Backup) -eq $item.Original) {
                [IO.File]::Delete($item.Backup)
            }
        }
        Write-Output "Original game files restored: $game"
    } else {
        Write-Output "Korean translation installed: $game"
    }
} finally {
    try {
        foreach ($item in $items) {
            [IO.File]::Delete($item.Stage)
            [IO.File]::Delete($item.BackupStage)
            if (!$item.KeepPrevious) { [IO.File]::Delete($item.Previous) }
        }
    } finally {
        $lock.Dispose()
    }
}
