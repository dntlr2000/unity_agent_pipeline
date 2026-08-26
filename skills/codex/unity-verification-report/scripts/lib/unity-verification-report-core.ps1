Set-StrictMode -Version Latest

$script:UvrUtf8NoBom = New-Object System.Text.UTF8Encoding($false)
$script:UvrTreeCanonicalization = 'upvr-tree-relative-path-length-sha256-lf-v1'

# Returns a named property without allowing missing members to fail strict-mode report processing.
function Get-UvrProperty {
    param(
        [Parameter()][AllowNull()][object]$Object,
        [Parameter(Mandatory = $true)][string]$Name
    )

    if ($null -eq $Object) {
        return $null
    }
    if ($Object -is [System.Collections.IDictionary]) {
        if ($Object.Contains($Name)) {
            return ,$Object[$Name]
        }
        return
    }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -ne $property) {
        return ,$property.Value
    }
}

# Tests whether an object exposes one named property, including a property whose value is null.
function Test-UvrProperty {
    param(
        [Parameter()][AllowNull()][object]$Object,
        [Parameter(Mandatory = $true)][string]$Name
    )

    if ($null -eq $Object) {
        return $false
    }
    if ($Object -is [System.Collections.IDictionary]) {
        return $Object.Contains($Name)
    }
    return $null -ne $Object.PSObject.Properties[$Name]
}

# Normalizes an absolute path and removes only non-root trailing separators.
function Get-UvrNormalizedPath {
    param([Parameter(Mandatory = $true)][string]$Path)

    if ([string]::IsNullOrWhiteSpace($Path)) {
        throw 'A non-empty path is required.'
    }
    $fullPath = [System.IO.Path]::GetFullPath($Path)
    $root = [System.IO.Path]::GetPathRoot($fullPath)
    if ([string]::Equals($fullPath, $root, [System.StringComparison]::OrdinalIgnoreCase)) {
        return $fullPath
    }
    return $fullPath.TrimEnd([char[]]@('\', '/'))
}

# Compares two normalized Windows paths using ordinal case-insensitive semantics.
function Test-UvrPathEqual {
    param(
        [Parameter()][AllowNull()][string]$Left,
        [Parameter()][AllowNull()][string]$Right
    )

    if ([string]::IsNullOrWhiteSpace($Left) -or [string]::IsNullOrWhiteSpace($Right)) {
        return $false
    }
    try {
        return [string]::Equals((Get-UvrNormalizedPath -Path $Left), (Get-UvrNormalizedPath -Path $Right), [System.StringComparison]::OrdinalIgnoreCase)
    } catch {
        return $false
    }
}

# Tests whether one absolute path is equal to or located below another absolute path.
function Test-UvrPathWithin {
    param(
        [Parameter(Mandatory = $true)][string]$Candidate,
        [Parameter(Mandatory = $true)][string]$Root
    )

    $candidatePath = Get-UvrNormalizedPath -Path $Candidate
    $rootPath = Get-UvrNormalizedPath -Path $Root
    if ([string]::Equals($candidatePath, $rootPath, [System.StringComparison]::OrdinalIgnoreCase)) {
        return $true
    }
    return $candidatePath.StartsWith($rootPath + [System.IO.Path]::DirectorySeparatorChar, [System.StringComparison]::OrdinalIgnoreCase)
}

# Returns the first existing reparse point encountered from a path up to its volume root.
function Get-UvrReparsePointOnPath {
    param([Parameter(Mandatory = $true)][string]$Path)

    $current = Get-UvrNormalizedPath -Path $Path
    while (-not [string]::IsNullOrWhiteSpace($current)) {
        if ([System.IO.File]::Exists($current) -or [System.IO.Directory]::Exists($current)) {
            $item = Get-Item -LiteralPath $current -Force -ErrorAction Stop
            if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                return $item.FullName
            }
        }
        $parent = [System.IO.Directory]::GetParent($current)
        if ($null -eq $parent -or [string]::Equals($parent.FullName, $current, [System.StringComparison]::OrdinalIgnoreCase)) {
            break
        }
        $current = $parent.FullName
    }
    return $null
}

# Converts one normalized Windows path to its extended-length System.IO representation.
function Get-UvrExtendedIoPath {
    param([Parameter(Mandatory = $true)][string]$Path)

    $normalized = Get-UvrNormalizedPath -Path $Path
    if ($normalized.StartsWith('\\?\', [System.StringComparison]::Ordinal)) {
        return $normalized
    }
    if ($normalized.StartsWith('\\', [System.StringComparison]::Ordinal)) {
        return '\\?\UNC\' + $normalized.Substring(2)
    }
    return '\\?\' + $normalized
}

# Computes a lowercase SHA-256 digest for one file without legacy MAX_PATH dependence.
function Get-UvrFileSha256 {
    param([Parameter(Mandatory = $true)][string]$Path)

    $stream = $null
    $algorithm = $null
    try {
        $stream = [System.IO.File]::OpenRead((Get-UvrExtendedIoPath -Path $Path))
        $algorithm = [System.Security.Cryptography.SHA256]::Create()
        return ([System.BitConverter]::ToString($algorithm.ComputeHash($stream))).Replace('-', '').ToLowerInvariant()
    } finally {
        if ($null -ne $algorithm) {
            $algorithm.Dispose()
        }
        if ($null -ne $stream) {
            $stream.Dispose()
        }
    }
}

# Computes a lowercase SHA-256 digest for UTF-8 text without a byte-order mark.
function Get-UvrTextSha256 {
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$Text)

    $algorithm = [System.Security.Cryptography.SHA256]::Create()
    try {
        return ([System.BitConverter]::ToString($algorithm.ComputeHash($script:UvrUtf8NoBom.GetBytes($Text)))).Replace('-', '').ToLowerInvariant()
    } finally {
        $algorithm.Dispose()
    }
}

# Produces the Player verifier's deterministic reparse-safe full-tree identity for a build root.
function Get-UvrTreeSnapshot {
    param([Parameter(Mandatory = $true)][string]$Root)

    $normalizedRoot = Get-UvrNormalizedPath -Path $Root
    if (-not [System.IO.Directory]::Exists($normalizedRoot)) {
        throw "Tree root is not an existing directory: $normalizedRoot"
    }
    $reparsePoint = Get-UvrReparsePointOnPath -Path $normalizedRoot
    if ($null -ne $reparsePoint) {
        throw "Tree root traverses a reparse point: $reparsePoint"
    }

    $files = New-Object 'System.Collections.Generic.SortedDictionary[string,object]' ([System.StringComparer]::Ordinal)
    $directories = New-Object 'System.Collections.Generic.SortedSet[string]' ([System.StringComparer]::Ordinal)
    $pending = New-Object System.Collections.Stack
    $pending.Push($normalizedRoot)
    while ($pending.Count -gt 0) {
        $current = [string]$pending.Pop()
        foreach ($entry in @(Get-ChildItem -LiteralPath $current -Force -ErrorAction Stop | Sort-Object -Property Name)) {
            if (($entry.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw "Tree contains a forbidden reparse point: $($entry.FullName)"
            }
            $relative = $entry.FullName.Substring($normalizedRoot.Length).TrimStart('\', '/').Replace('\', '/')
            if ($entry.PSIsContainer) {
                [void]$directories.Add($relative)
                $pending.Push($entry.FullName)
            } else {
                $files.Add($relative, [pscustomobject][ordered]@{
                    path = $relative
                    length = [long]$entry.Length
                    sha256 = Get-UvrFileSha256 -Path $entry.FullName
                })
            }
        }
    }

    $canonical = New-Object System.Collections.ArrayList
    foreach ($directory in [string[]]@($directories)) {
        [void]$canonical.Add("D|$($script:UvrUtf8NoBom.GetByteCount($directory))|$directory")
    }
    $totalBytes = [long]0
    foreach ($file in [object[]]@($files.Values)) {
        $totalBytes += [long]$file.length
        [void]$canonical.Add("F|$($script:UvrUtf8NoBom.GetByteCount([string]$file.path))|$($file.path)|$($file.length)|$($file.sha256)")
    }
    return [pscustomobject][ordered]@{
        root = $normalizedRoot
        canonicalization = $script:UvrTreeCanonicalization
        directoryCount = $directories.Count
        fileCount = $files.Count
        totalBytes = $totalBytes
        treeSha256 = Get-UvrTextSha256 -Text ([string]::Join([char]10, [string[]]@($canonical)))
    }
}

# Canonicalizes Doctor Git evidence, including an ordinally sorted changed-path set.
function Get-UvrGitSnapshot {
    param([Parameter(Mandatory = $true)][object]$Doctor)

    $git = Get-UvrProperty -Object $Doctor -Name 'git'
    if ($null -eq $git) {
        return $null
    }
    $gitChangedPaths = Get-UvrProperty -Object $git -Name 'changedPaths'
    $changedPaths = @(
        @($gitChangedPaths) |
            ForEach-Object {
                [pscustomobject][ordered]@{
                    status = [string](Get-UvrProperty -Object $_ -Name 'status')
                    indexStatus = [string](Get-UvrProperty -Object $_ -Name 'indexStatus')
                    workTreeStatus = [string](Get-UvrProperty -Object $_ -Name 'workTreeStatus')
                    path = [string](Get-UvrProperty -Object $_ -Name 'path')
                    originalPath = Get-UvrProperty -Object $_ -Name 'originalPath'
                }
            } |
            Sort-Object -Property @{ Expression = { $_.path }; Ascending = $true }, @{ Expression = { $_.originalPath }; Ascending = $true }, @{ Expression = { $_.status }; Ascending = $true }
    )
    return [pscustomobject][ordered]@{
        gitAvailable = [bool](Get-UvrProperty -Object $git -Name 'gitAvailable')
        metadataStatus = [string](Get-UvrProperty -Object $git -Name 'metadataStatus')
        worktree = [bool](Get-UvrProperty -Object $git -Name 'worktree')
        topLevel = Get-UvrProperty -Object $git -Name 'topLevel'
        branch = Get-UvrProperty -Object $git -Name 'branch'
        detachedHead = Get-UvrProperty -Object $git -Name 'detachedHead'
        headCommit = Get-UvrProperty -Object $git -Name 'headCommit'
        dirtyState = [string](Get-UvrProperty -Object $git -Name 'dirtyState')
        dirty = Get-UvrProperty -Object $git -Name 'dirty'
        changedPaths = $changedPaths
    }
}

# Serializes one compact object for deterministic structural comparison.
function ConvertTo-UvrCanonicalJson {
    param([Parameter()][AllowNull()][object]$Value)

    return ConvertTo-Json -InputObject $Value -Depth 64 -Compress
}

# Returns the project root field appropriate to one source-backed stage result.
function Get-UvrStageProjectRoot {
    param(
        [Parameter(Mandatory = $true)][string]$Stage,
        [Parameter(Mandatory = $true)][object]$Result
    )

    if ($Stage -in @('scenarioTestPlayer', 'instrumentedStandalone')) {
        return Get-UvrProperty -Object (Get-UvrProperty -Object $Result -Name 'input') -Name 'projectRoot'
    }
    return Get-UvrProperty -Object $Result -Name 'projectRoot'
}

# Defines the exact accepted version, mode, final status, and positive scopes for one chain stage.
function Get-UvrStageContract {
    param([Parameter(Mandatory = $true)][string]$Stage)

    switch ($Stage) {
        'editMode' {
            return [pscustomobject][ordered]@{ componentVersion = $null; verifierVersion = '0.1.0'; mode = $null; finalStatus = 'EDITMODE_VERIFIED'; scenarioId = $null; scenarioBundleTreeSha256 = $null; scopes = @('scriptCompilation', 'editModeTests'); sourceBacked = $true }
        }
        'playMode' {
            return [pscustomobject][ordered]@{ componentVersion = '0.3.0'; verifierVersion = '0.3.0'; mode = 'SCENARIO_OVERLAY'; finalStatus = 'PLAY_VERIFIED'; scenarioId = 'colorgaterush-editor-play-smoke'; scenarioBundleTreeSha256 = '2358e2fa4979321304b59df661e59458de1ebdd4f2d2e6fdf8d0e0c10eb7fec5'; scopes = @('scriptCompilation', 'editorPlayMode', 'playModeTests', 'scenarioBehavior', 'visualEvidence'); sourceBacked = $true }
        }
        'scenarioTestPlayer' {
            return [pscustomobject][ordered]@{ componentVersion = '0.3.1'; verifierVersion = '0.3.1'; mode = 'SCENARIO_TEST_PLAYER'; finalStatus = 'PLAYER_VERIFIED'; scenarioId = 'colorgaterush-test-player-smoke'; scenarioBundleTreeSha256 = '20180d77028ea4c552822cc8061ae33cd0a2d8e962a8637fb78b94aa192f9cd2'; scopes = @('scriptCompilation', 'windowsPlayerBuild', 'testPlayerExecution', 'playerConnection', 'playerTests', 'scenarioBehavior', 'visualEvidence'); sourceBacked = $true }
        }
        'instrumentedStandalone' {
            return [pscustomobject][ordered]@{ componentVersion = '0.3.1'; verifierVersion = '0.3.1'; mode = 'INSTRUMENTED_STANDALONE'; finalStatus = 'PLAYER_VERIFIED'; scenarioId = 'colorgaterush-standalone-smoke'; scenarioBundleTreeSha256 = '9ce78a68457f2fc7f467fc06636568aa913eb07fb769785c898750870a7b6498'; scopes = @('scriptCompilation', 'windowsPlayerBuild', 'scenarioBehavior', 'visualEvidence', 'standaloneBuild', 'standaloneLaunch'); sourceBacked = $true }
        }
        'prebuiltStandalone' {
            return [pscustomobject][ordered]@{ componentVersion = '0.3.1'; verifierVersion = '0.3.1'; mode = 'PREBUILT_STANDALONE'; finalStatus = 'PLAYER_VERIFIED'; scenarioId = 'colorgaterush-standalone-smoke'; scenarioBundleTreeSha256 = '9ce78a68457f2fc7f467fc06636568aa913eb07fb769785c898750870a7b6498'; scopes = @('scenarioBehavior', 'visualEvidence', 'standaloneLaunch', 'prebuiltIdentity'); sourceBacked = $false }
        }
        default {
            throw "Unsupported verification-report stage: $Stage"
        }
    }
}

# Evaluates one schema-valid stage against its exact chain acceptance contract.
function Get-UvrStageAssessment {
    param(
        [Parameter(Mandatory = $true)][string]$Stage,
        [Parameter(Mandatory = $true)][object]$Result
    )

    $contract = Get-UvrStageContract -Stage $Stage
    $violations = New-Object System.Collections.ArrayList
    $componentVersion = $null
    if (Test-UvrProperty -Object $Result -Name 'componentVersion') {
        $componentVersion = [string](Get-UvrProperty -Object $Result -Name 'componentVersion')
    }
    $verifierVersion = [string](Get-UvrProperty -Object $Result -Name 'verifierVersion')
    $mode = $null
    if ($Stage -eq 'playMode') {
        $mode = [string](Get-UvrProperty -Object (Get-UvrProperty -Object $Result -Name 'selection') -Name 'mode')
    } elseif ($Stage -in @('scenarioTestPlayer', 'instrumentedStandalone', 'prebuiltStandalone')) {
        $mode = [string](Get-UvrProperty -Object (Get-UvrProperty -Object $Result -Name 'input') -Name 'mode')
    }

    if ($null -ne $contract.componentVersion -and [string]$componentVersion -cne [string]$contract.componentVersion) {
        [void]$violations.Add("componentVersion must be $($contract.componentVersion).")
    }
    if ($verifierVersion -cne [string]$contract.verifierVersion) {
        [void]$violations.Add("verifierVersion must be $($contract.verifierVersion).")
    }
    if ($null -ne $contract.mode -and [string]$mode -cne [string]$contract.mode) {
        [void]$violations.Add("mode must be $($contract.mode).")
    }

    $scopeResults = New-Object System.Collections.ArrayList
    $verification = Get-UvrProperty -Object $Result -Name 'verification'
    foreach ($scopeName in $contract.scopes) {
        $scope = Get-UvrProperty -Object $verification -Name $scopeName
        $status = [string](Get-UvrProperty -Object $scope -Name 'status')
        $accepted = $status -ceq 'VERIFIED_SUCCESS'
        [void]$scopeResults.Add([pscustomobject][ordered]@{ name = $scopeName; status = $status; accepted = $accepted })
        if (-not $accepted) {
            [void]$violations.Add("Required scope $scopeName is $status instead of VERIFIED_SUCCESS.")
        }
    }

    if ($contract.sourceBacked) {
        $integrity = Get-UvrProperty -Object $Result -Name 'originalProjectIntegrity'
        if ([string](Get-UvrProperty -Object $integrity -Name 'status') -cne 'UNCHANGED' -or (Get-UvrProperty -Object $integrity -Name 'unchanged') -ne $true) {
            [void]$violations.Add('Original project integrity must be UNCHANGED.')
        }
        $gitIntegrity = Get-UvrProperty -Object $Result -Name 'gitMetadataIntegrity'
        if ([string](Get-UvrProperty -Object $gitIntegrity -Name 'status') -cne 'UNCHANGED' -or (Get-UvrProperty -Object $gitIntegrity -Name 'unchanged') -ne $true) {
            [void]$violations.Add('Git metadata integrity must be UNCHANGED.')
        }
    }

    if ($Stage -in @('scenarioTestPlayer', 'instrumentedStandalone')) {
        $backend = [string](Get-UvrProperty -Object (Get-UvrProperty -Object $Result -Name 'input') -Name 'scriptingBackend')
        if ($backend -cne 'Mono') {
            [void]$violations.Add('The required Windows Player scripting backend is Mono.')
        }
    }
    if ($Stage -in @('playMode', 'scenarioTestPlayer', 'instrumentedStandalone', 'prebuiltStandalone')) {
        $scenario = Get-UvrProperty -Object $Result -Name 'scenario'
        if ((Get-UvrProperty -Object $scenario -Name 'requested') -ne $true -or (Get-UvrProperty -Object $scenario -Name 'receiptAccepted') -ne $true) {
            [void]$violations.Add('Scenario request and receipt must both be accepted.')
        }
        $selection = Get-UvrProperty -Object $Result -Name 'selection'
        $scenarioId = [string](Get-UvrProperty -Object $scenario -Name 'scenarioId')
        $selectedScenarioId = [string](Get-UvrProperty -Object $selection -Name 'scenarioId')
        $scenarioBundleTreeSha256 = if ($Stage -eq 'playMode') {
            [string](Get-UvrProperty -Object $scenario -Name 'treeSha256')
        } else {
            [string](Get-UvrProperty -Object $scenario -Name 'bundleTreeSha256')
        }
        if ($scenarioId -cne [string]$contract.scenarioId -or $selectedScenarioId -cne [string]$contract.scenarioId) {
            [void]$violations.Add("Scenario and selection IDs must both be $($contract.scenarioId).")
        }
        if ($scenarioBundleTreeSha256 -cne [string]$contract.scenarioBundleTreeSha256) {
            [void]$violations.Add("Scenario bundle tree SHA-256 must be $($contract.scenarioBundleTreeSha256).")
        }
    } else {
        $scenarioId = $null
        $scenarioBundleTreeSha256 = $null
    }
    if ($Stage -eq 'instrumentedStandalone') {
        $receipt = Get-UvrProperty -Object $Result -Name 'buildReceipt'
        if ((Get-UvrProperty -Object $receipt -Name 'accepted') -ne $true -or (Get-UvrProperty -Object (Get-UvrProperty -Object $receipt -Name 'identity') -Name 'accepted') -ne $true) {
            [void]$violations.Add('Instrumented Standalone build receipt must be accepted.')
        }
    }
    if ($Stage -eq 'prebuiltStandalone') {
        $receipt = Get-UvrProperty -Object $Result -Name 'buildReceipt'
        $prebuilt = Get-UvrProperty -Object $Result -Name 'prebuiltIdentity'
        if ((Get-UvrProperty -Object $receipt -Name 'accepted') -ne $true -or (Get-UvrProperty -Object (Get-UvrProperty -Object $receipt -Name 'identity') -Name 'accepted') -ne $true) {
            [void]$violations.Add('Prebuilt Standalone requires an accepted build receipt.')
        }
        if ((Get-UvrProperty -Object $prebuilt -Name 'accepted') -ne $true -or (Get-UvrProperty -Object $prebuilt -Name 'treeUnchanged') -ne $true) {
            [void]$violations.Add('Prebuilt identity and full-tree stability must be accepted.')
        }
    }

    $stageFailures = Get-UvrProperty -Object $Result -Name 'failures'
    $stageBlockers = Get-UvrProperty -Object $Result -Name 'blockers'
    $stageWarnings = Get-UvrProperty -Object $Result -Name 'warnings'
    $failureCount = @($stageFailures).Count
    $blockerCount = @($stageBlockers).Count
    if ($failureCount -gt 0) {
        [void]$violations.Add('The stage result contains one or more failures.')
    }
    if ($blockerCount -gt 0) {
        [void]$violations.Add('The stage result contains one or more blockers.')
    }
    $finalStatus = [string](Get-UvrProperty -Object $Result -Name 'finalStatus')
    if ($finalStatus -cne [string]$contract.finalStatus) {
        [void]$violations.Add("finalStatus must be $($contract.finalStatus).")
    }

    return [pscustomobject][ordered]@{
        stage = $Stage
        schemaVersion = [string](Get-UvrProperty -Object $Result -Name 'schemaVersion')
        componentVersion = $componentVersion
        verifierVersion = $verifierVersion
        mode = $mode
        scenarioId = $scenarioId
        scenarioBundleTreeSha256 = $scenarioBundleTreeSha256
        finalStatus = $finalStatus
        requiredScopes = @($scopeResults.ToArray())
        warningCount = @($stageWarnings).Count
        failureCount = $failureCount
        blockerCount = $blockerCount
        accepted = $violations.Count -eq 0
        violations = @($violations.ToArray())
    }
}

# Chooses the final chain status using the public fail-closed precedence contract.
function Get-UvrFinalStatus {
    param(
        [Parameter(Mandatory = $true)][bool]$OriginalProjectChanged,
        [Parameter(Mandatory = $true)][bool]$SnapshotMismatch,
        [Parameter(Mandatory = $true)][bool]$ConcreteFailure,
        [Parameter(Mandatory = $true)][bool]$Blocked,
        [Parameter(Mandatory = $true)][bool]$CompleteSuccess
    )

    if ($OriginalProjectChanged) {
        return 'ORIGINAL_PROJECT_CHANGED'
    }
    if ($SnapshotMismatch) {
        return 'CHAIN_SNAPSHOT_MISMATCH'
    }
    if ($ConcreteFailure) {
        return 'CHAIN_FAILED'
    }
    if ($Blocked -or -not $CompleteSuccess) {
        return 'CHAIN_BLOCKED'
    }
    return 'CHAIN_VERIFIED'
}
