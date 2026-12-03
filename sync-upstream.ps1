$ErrorActionPreference = "Stop"

$LocalSourceFile = "uwp-assets-redirect.wh.cpp"
$LocalReadmeFile = "README.md"
$LocalThemesDir = "themes"

$UpstreamUrl = "https://github.com/ramensoftware/windhawk-mods"
$UpstreamRepoDir = "windhawk-mods"
$UpstreamSourceFile = "mods/uwp-assets-redirect.wh.cpp"

function Get-GitFileContentAtCommit {

    param(
        [Parameter(Mandatory = $true)][string]$CommitHash,
        [Parameter(Mandatory = $true)][string]$FilePath
    )

    # Verify that the file exists in the given commit
    git cat-file -e "${CommitHash}:${FilePath}" 2>$null

    if($LASTEXITCODE -ne 0) {
        return $null
    }

    # Read commit file cleanly without stupid formatting
    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = "git"
    $psi.Arguments = "show `"${CommitHash}:${FilePath}`""
    $psi.WorkingDirectory = (Get-Location).Path
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true

    $proc = [System.Diagnostics.Process]::Start($psi)
    $content = $proc.StandardOutput.ReadToEnd()
    $proc.WaitForExit()

    if($proc.ExitCode -ne 0) {
        throw "Failed to read '$FilePath' at commit $CommitHash."
    }

    return $content

}

# Ensure we are in a git repo
git rev-parse --is-inside-work-tree 2>$null | Out-Null

if($LASTEXITCODE -ne 0) {
    throw "Current directory is not a Git repository."
}

# Clone upstream mods repo or force pull if already present
if(Test-Path (Join-Path $UpstreamRepoDir ".git")) {

    Write-Host "Updating existing '$UpstreamRepoDir' repository..."
    git -C $UpstreamRepoDir pull --force

    if($LASTEXITCODE -ne 0) {
        throw "git pull --force failed."
    }

} else {

    Write-Host "Cloning '$UpstreamUrl'..."
    git clone $UpstreamUrl $UpstreamRepoDir

    if($LASTEXITCODE -ne 0) {
        throw "git clone failed."
    }

}

# Get the unix timestamp of the latest commit of mods/uwp-assets-redirect.wh.cpp in windhawk-mods
$latestUpstreamRaw = git -C $UpstreamRepoDir log -1 --format="%ct" -- $UpstreamSourceFile
[long]$latestUpstreamTimestamp = if([string]::IsNullOrWhiteSpace($latestUpstreamRaw)) { 0 } else { [long]$latestUpstreamRaw.Trim() }

Write-Host "Latest upstream commit timestamp for '$UpstreamSourceFile': $latestUpstreamTimestamp"

# Get local commits touching README.md or uwp-assets-redirect.wh.cpp
$localLogLines = git log --reverse --format="%H|%ct|%cI" -- $LocalReadmeFile $LocalSourceFile

if(-not $localLogLines) {
    Write-Host "No local commits found for '$LocalReadmeFile' or '$LocalSourceFile'."
    exit 0
}

$commitsToSync = foreach($line in $localLogLines) {

    if([string]::IsNullOrWhiteSpace($line)) {
        continue
    }

    $parts = $line -split '\|', 3
    [long]$ts = [long]$parts[1]

    if($ts -gt $latestUpstreamTimestamp) {
        [PSCustomObject]@{
            Hash      = $parts[0]
            Timestamp = $ts
            IsoDate   = $parts[2]
        }
    }

}

if(-not $commitsToSync) {
    Write-Host "No local commits newer than upstream found."
    exit 0
}

$targetFullPath = Join-Path (Join-Path (Get-Location).Path $UpstreamRepoDir) $UpstreamSourceFile
$utf8NoBom = [System.Text.UTF8Encoding]::new($false)

try {

    foreach($commit in $commitsToSync) {

        $sourceContent = Get-GitFileContentAtCommit -CommitHash $commit.Hash -FilePath $LocalSourceFile

        if($null -eq $sourceContent) {
            Write-Warning "Skipping $($commit.Hash): '$LocalSourceFile' does not exist in this commit."
            continue
        }

        $readmeContent = Get-GitFileContentAtCommit -CommitHash $commit.Hash -FilePath $LocalReadmeFile

        if($null -eq $readmeContent) {
            $readmeContent = ""
        } else {
            # Strip a single trailing newline so block comments don't gain an extra blank line
            $readmeContent = $readmeContent -replace '(\r?\n)$', ''
        }

        # Replace README placeholder
        #$mergedContent = $sourceContent.Replace("{README.md}", $readmeContent)
        $mergedContent = $sourceContent -replace '\{\s*README\.md(?:,.*)?\s*\}', $readmeContent

        # Replace "refs/heads/main" with the latest commit hash of the "themes" folder at or before this commit
        $themesCommitRaw = git log -1 --format="%H" $commit.Hash -- $LocalThemesDir

        if($LASTEXITCODE -ne 0) {
            throw "Failed to resolve latest '$LocalThemesDir' commit at $($commit.Hash)."
        }

        $themesCommitHash = if($null -ne $themesCommitRaw) { $themesCommitRaw.Trim() } else { "" }

        if(-not [string]::IsNullOrWhiteSpace($themesCommitHash)) {
            $mergedContent = $mergedContent.Replace("refs/heads/main", $themesCommitHash)
        } elseif($mergedContent.Contains("refs/heads/main")) {
            Write-Warning "No commit found for '$LocalThemesDir' at or before $($commit.Hash); leaving 'refs/heads/main' unchanged."
        }

        $targetDir = Split-Path -Parent $targetFullPath

        if(-not (Test-Path $targetDir)) {
            New-Item -ItemType Directory -Path $targetDir -Force | Out-Null
        }

        [System.IO.File]::WriteAllText($targetFullPath, $mergedContent, $utf8NoBom)

        git -C $UpstreamRepoDir add $UpstreamSourceFile

        if($LASTEXITCODE -ne 0) {
            throw "git add failed for commit $($commit.Hash)."
        }

        # Skip committing if the file matches what is already in windhawk-mods
        git -C $UpstreamRepoDir diff --cached --quiet

        if($LASTEXITCODE -eq 0) {
            Write-Host "Skipping $($commit.Hash) ($($commit.IsoDate)): no resulting changes in '$UpstreamSourceFile'."
            continue
        }

        $commitMessage = (git log -1 --format="%B" $commit.Hash) -join "`n"
        $tempMsgFile = [System.IO.Path]::GetTempFileName()

        try {

            [System.IO.File]::WriteAllText($tempMsgFile, $commitMessage, $utf8NoBom)

            # Use original commit date and time
            $env:GIT_AUTHOR_DATE = $commit.IsoDate
            $env:GIT_COMMITTER_DATE = $commit.IsoDate

            git -C $UpstreamRepoDir commit -F $tempMsgFile

            if($LASTEXITCODE -ne 0) {
                throw "git commit failed for local commit $($commit.Hash)."
            }

            Write-Host "Committed $($commit.Hash) -> '$UpstreamRepoDir/$UpstreamSourceFile' ($($commit.IsoDate))"

        } finally {
            Remove-Item -Path $tempMsgFile -Force -ErrorAction SilentlyContinue
        }

    }
    
} finally {
    Remove-Item Env:GIT_AUTHOR_DATE -ErrorAction SilentlyContinue
    Remove-Item Env:GIT_COMMITTER_DATE -ErrorAction SilentlyContinue
}