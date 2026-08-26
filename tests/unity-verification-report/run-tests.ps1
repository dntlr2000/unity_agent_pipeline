[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$script:Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$script:Assertions = 0
$script:TestRoot = Split-Path -Parent $PSScriptRoot
$script:RepositoryRoot = Split-Path -Parent $script:TestRoot
$script:SkillRoot = Join-Path $script:RepositoryRoot 'skills\codex\unity-verification-report'
$script:Entrypoint = Join-Path $script:SkillRoot 'scripts\invoke-unity-verification-report.ps1'
$script:CoreLibrary = Join-Path $script:SkillRoot 'scripts\lib\unity-verification-report-core.ps1'
$script:DoctorScanner = Join-Path $script:RepositoryRoot 'skills\codex\unity-project-doctor\scripts\inspect-unity-project.ps1'
$script:ScratchRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('unity-verification-report-tests-' + [guid]::NewGuid().ToString('N'))
$script:ReparseJunctionPath = $null

. $script:CoreLibrary

# Fails the suite when one condition is not true and counts every successful assertion.
function Assert-True {
    param(
        [Parameter(Mandatory = $true)][bool]$Condition,
        [Parameter(Mandatory = $true)][string]$Message
    )

    $script:Assertions++
    if (-not $Condition) {
        throw "Assertion failed: $Message"
    }
}

# Compares two values using PowerShell equality while retaining an exact failure message.
function Assert-Equal {
    param(
        [Parameter()][AllowNull()][object]$Expected,
        [Parameter()][AllowNull()][object]$Actual,
        [Parameter(Mandatory = $true)][string]$Message
    )

    $script:Assertions++
    if ($Expected -ne $Actual) {
        throw "Assertion failed: $Message. Expected '$Expected', actual '$Actual'."
    }
}

# Writes deterministic UTF-8-no-BOM text into the isolated test scratch tree.
function Write-TestText {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Content
    )

    $parent = Split-Path -Parent $Path
    if (-not [string]::IsNullOrWhiteSpace($parent)) {
        [void][System.IO.Directory]::CreateDirectory($parent)
    }
    [System.IO.File]::WriteAllText($Path, $Content, $script:Utf8NoBom)
}

# Serializes one fixture object with stable property order and UTF-8-no-BOM bytes.
function Write-TestJson {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][object]$Value
    )

    Write-TestText -Path $Path -Content (ConvertTo-Json -InputObject $Value -Depth 100)
}

# Creates a detached mutable copy of one PowerShell JSON-compatible object.
function Copy-TestObject {
    param([Parameter(Mandatory = $true)][object]$Value)

    return ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $Value -Depth 100)
}

# Returns one standard diagnostic record for synthetic stage findings.
function New-TestFinding {
    param([Parameter(Mandatory = $true)][string]$Code)

    return [pscustomobject][ordered]@{ code = $Code; check = 'fixture'; path = $null; message = "Synthetic $Code evidence." }
}

# Returns one verification scope record with a deterministic reason.
function New-TestScope {
    param([Parameter(Mandatory = $true)][string]$Status)

    return [pscustomobject][ordered]@{ status = $Status; reason = "Synthetic $Status evidence." }
}

# Returns the exact Unity identity shared by every synthetic source-backed stage.
function New-TestUnityIdentity {
    return [pscustomobject][ordered]@{
        executablePath = 'C:\Program Files\Unity\Hub\Editor\6000.0.69f1\Editor\Unity.exe'
        executableSha256 = '3927c20e4c76f15951989fd4866546b03d3ebfcc72bb5d708cd6397fad50451d'
        fileVersion = '6000.0.69.6260231'
        productVersion = '6000.0.69f1_5f8607f5118b'
        detectedExecutableVersion = '6000.0.69f1'
        signatureStatus = 'Valid'
        signerSubject = 'CN=Unity Technologies SF'
        certificateThumbprint = 'BFFD800651947878FCD0DC749C16D57B0D5E397D'
        publisherMatched = $true
    }
}

# Returns unchanged source-content evidence matching one Doctor fingerprint.
function New-TestOriginalIntegrity {
    param([Parameter(Mandatory = $true)][object]$Fingerprint)

    return [pscustomobject][ordered]@{
        scope = 'PLAYER_COPY_SET'
        status = 'UNCHANGED'
        beforeDirectoryCount = [int]$Fingerprint.directoryCount
        afterDirectoryCount = [int]$Fingerprint.directoryCount
        beforeFileCount = [int]$Fingerprint.fileCount
        afterFileCount = [int]$Fingerprint.fileCount
        beforeTreeSha256 = [string]$Fingerprint.treeSha256
        afterTreeSha256 = [string]$Fingerprint.treeSha256
        unchanged = $true
    }
}

# Returns unchanged Git metadata evidence for one source-backed synthetic stage.
function New-TestGitIntegrity {
    return [pscustomobject][ordered]@{
        scope = '.git'
        status = 'UNCHANGED'
        presentBefore = $true
        presentAfter = $true
        beforeTreeSha256 = ('d' * 64)
        afterTreeSha256 = ('d' * 64)
        unchanged = $true
        ambientChangesAllowed = $false
        allowedAdditionPrefix = '.git/refs/codex/turn-diffs/checkpoints/'
        addedDirectories = @()
        removedDirectories = @()
        addedFiles = @()
        removedFiles = @()
        changedFiles = @()
    }
}

# Returns the full Player result verification object for one requested mode.
function New-TestPlayerVerification {
    param([Parameter(Mandatory = $true)][string]$Mode)

    $result = [ordered]@{}
    foreach ($name in @('scriptCompilation', 'windowsPlayerBuild', 'testPlayerExecution', 'playerConnection', 'playerTests', 'scenarioBehavior', 'visualEvidence', 'standaloneBuild', 'standaloneLaunch', 'prebuiltIdentity')) {
        $result[$name] = New-TestScope -Status 'NOT_VERIFIED'
    }
    if ($Mode -eq 'SCENARIO_TEST_PLAYER') {
        foreach ($name in @('scriptCompilation', 'windowsPlayerBuild', 'testPlayerExecution', 'playerConnection', 'playerTests', 'scenarioBehavior', 'visualEvidence')) {
            $result[$name] = New-TestScope -Status 'VERIFIED_SUCCESS'
        }
    } elseif ($Mode -eq 'INSTRUMENTED_STANDALONE') {
        foreach ($name in @('scriptCompilation', 'windowsPlayerBuild', 'scenarioBehavior', 'visualEvidence', 'standaloneBuild', 'standaloneLaunch')) {
            $result[$name] = New-TestScope -Status 'VERIFIED_SUCCESS'
        }
    } elseif ($Mode -eq 'PREBUILT_STANDALONE') {
        foreach ($name in @('scenarioBehavior', 'visualEvidence', 'standaloneLaunch', 'prebuiltIdentity')) {
            $result[$name] = New-TestScope -Status 'VERIFIED_SUCCESS'
        }
    }
    return [pscustomobject]$result
}

# Creates a schema-valid EditMode result bound to one Doctor evidence file.
function New-TestEditModeResult {
    param(
        [Parameter(Mandatory = $true)][string]$ProjectRoot,
        [Parameter(Mandatory = $true)][object]$Fingerprint,
        [Parameter(Mandatory = $true)][string]$DoctorPath,
        [Parameter(Mandatory = $true)][string]$DoctorSha256
    )

    return [pscustomobject][ordered]@{
        schemaVersion = '1.0.0'
        verifierVersion = '0.1.0'
        projectRoot = $ProjectRoot
        baseline = [pscustomobject]@{}
        doctor = [pscustomobject][ordered]@{ sourcePath = $DoctorPath; sha256 = $DoctorSha256 }
        unity = New-TestUnityIdentity
        preflight = [pscustomobject]@{}
        processControl = [pscustomobject]@{}
        isolation = [pscustomobject]@{}
        artifacts = [pscustomobject]@{}
        testSelection = [pscustomobject]@{}
        nunit = [pscustomobject]@{}
        editorLog = [pscustomobject]@{}
        originalProjectIntegrity = New-TestOriginalIntegrity -Fingerprint $Fingerprint
        gitMetadataIntegrity = New-TestGitIntegrity
        verification = [pscustomobject][ordered]@{
            scriptCompilation = New-TestScope -Status 'VERIFIED_SUCCESS'
            editModeTests = New-TestScope -Status 'VERIFIED_SUCCESS'
            playMode = New-TestScope -Status 'NOT_VERIFIED'
            playerBuild = New-TestScope -Status 'NOT_VERIFIED'
            runtime = New-TestScope -Status 'NOT_VERIFIED'
        }
        warnings = @()
        failures = @()
        blockers = @()
        finalStatus = 'EDITMODE_VERIFIED'
        evidence = @()
    }
}

# Creates a schema-valid Editor PlayMode scenario result bound to one Doctor file.
function New-TestPlayResult {
    param(
        [Parameter(Mandatory = $true)][string]$ProjectRoot,
        [Parameter(Mandatory = $true)][object]$Fingerprint,
        [Parameter(Mandatory = $true)][string]$DoctorPath,
        [Parameter(Mandatory = $true)][string]$DoctorSha256
    )

    return [pscustomobject][ordered]@{
        schemaVersion = '1.0.0'
        componentVersion = '0.3.0'
        verifierVersion = '0.3.0'
        projectRoot = $ProjectRoot
        doctor = [pscustomobject][ordered]@{ sourcePath = $DoctorPath; sha256 = $DoctorSha256 }
        compatibility = [pscustomobject]@{}
        unity = New-TestUnityIdentity
        selection = [pscustomobject][ordered]@{ mode = 'SCENARIO_OVERLAY'; testFilter = ''; testCategory = ''; assemblyNames = ''; scenarioId = 'colorgaterush-editor-play-smoke' }
        preflight = [pscustomobject]@{}
        processControl = [pscustomobject]@{}
        isolation = [pscustomobject]@{}
        artifacts = [pscustomobject]@{}
        nunit = [pscustomobject]@{}
        editorLog = [pscustomobject]@{}
        scenario = [pscustomobject][ordered]@{ requested = $true; receiptAccepted = $true; scenarioId = 'colorgaterush-editor-play-smoke'; treeSha256 = '2358e2fa4979321304b59df661e59458de1ebdd4f2d2e6fdf8d0e0c10eb7fec5' }
        originalProjectIntegrity = New-TestOriginalIntegrity -Fingerprint $Fingerprint
        gitMetadataIntegrity = New-TestGitIntegrity
        verification = [pscustomobject][ordered]@{
            scriptCompilation = New-TestScope -Status 'VERIFIED_SUCCESS'
            editorPlayMode = New-TestScope -Status 'VERIFIED_SUCCESS'
            playModeTests = New-TestScope -Status 'VERIFIED_SUCCESS'
            scenarioBehavior = New-TestScope -Status 'VERIFIED_SUCCESS'
            visualEvidence = New-TestScope -Status 'VERIFIED_SUCCESS'
            playerBuild = New-TestScope -Status 'NOT_VERIFIED'
        }
        warnings = @()
        failures = @()
        blockers = @()
        finalStatus = 'PLAY_VERIFIED'
        evidence = @()
    }
}

# Creates a schema-valid Player result for P2, P3, or receipt-backed Prebuilt mode.
function New-TestPlayerResult {
    param(
        [Parameter(Mandatory = $true)][string]$Mode,
        [Parameter(Mandatory = $true)][string]$ProjectRoot,
        [Parameter(Mandatory = $true)][object]$Fingerprint,
        [Parameter(Mandatory = $true)][string]$DoctorPath,
        [Parameter(Mandatory = $true)][string]$DoctorSha256,
        [Parameter(Mandatory = $true)][string]$BuildRoot,
        [Parameter(Mandatory = $true)][string]$ExecutablePath,
        [Parameter(Mandatory = $true)][string]$ExecutableSha256,
        [Parameter(Mandatory = $true)][object]$BuildTree,
        [Parameter(Mandatory = $true)][string]$ReceiptPath,
        [Parameter(Mandatory = $true)][string]$ReceiptSha256
    )

    $sourceBacked = $Mode -ne 'PREBUILT_STANDALONE'
    $scenarioId = if ($Mode -eq 'SCENARIO_TEST_PLAYER') { 'colorgaterush-test-player-smoke' } else { 'colorgaterush-standalone-smoke' }
    $scenarioBundleTreeSha256 = if ($Mode -eq 'SCENARIO_TEST_PLAYER') { '20180d77028ea4c552822cc8061ae33cd0a2d8e962a8637fb78b94aa192f9cd2' } else { '9ce78a68457f2fc7f467fc06636568aa913eb07fb769785c898750870a7b6498' }
    $input = if ($sourceBacked) {
        [pscustomobject][ordered]@{ kind = 'UNITY_PROJECT'; mode = $Mode; projectRoot = $ProjectRoot; buildRoot = ''; playerExecutable = ''; buildReceiptPath = ''; scriptingBackend = 'Mono' }
    } else {
        [pscustomobject][ordered]@{ kind = 'PREBUILT'; mode = $Mode; projectRoot = $null; buildRoot = $BuildRoot; playerExecutable = $ExecutablePath; buildReceiptPath = $ReceiptPath; scriptingBackend = $null }
    }
    $receiptIdentity = [pscustomobject][ordered]@{
        exists = $true
        sha256 = $ReceiptSha256
        schemaVersion = '1.0.0'
        originalFingerprint = [string]$Fingerprint.treeSha256
        scriptingBackend = 'Mono'
        executablePath = $ExecutablePath
        executableSha256 = $ExecutableSha256
        buildRoot = $BuildRoot
        treeCanonicalization = 'upvr-tree-relative-path-length-sha256-lf-v1'
        buildTreeSha256 = [string]$BuildTree.treeSha256
        fileCount = [int]$BuildTree.fileCount
        directoryCount = [int]$BuildTree.directoryCount
        accepted = $true
        errors = @()
    }
    $doctorSummary = if ($sourceBacked) { [pscustomobject][ordered]@{ sourcePath = $DoctorPath; sha256 = $DoctorSha256 } } else { [pscustomobject]@{} }
    $unityIdentity = if ($sourceBacked) { New-TestUnityIdentity } else { [pscustomobject]@{} }
    $prebuiltIdentity = if ($sourceBacked) {
        [pscustomobject][ordered]@{ accepted = $false; treeUnchanged = $null }
    } else {
        [pscustomobject][ordered]@{ buildRoot = $BuildRoot; executablePath = $ExecutablePath; executableSha256 = $ExecutableSha256; treeSha256 = [string]$BuildTree.treeSha256; beforeTreeSha256 = [string]$BuildTree.treeSha256; afterTreeSha256 = [string]$BuildTree.treeSha256; treeUnchanged = $true; accepted = $true; errors = @() }
    }
    $originalIntegrity = if ($sourceBacked) { New-TestOriginalIntegrity -Fingerprint $Fingerprint } else { [pscustomobject][ordered]@{ status = 'NOT_VERIFIED'; unchanged = $null } }
    $gitIntegrity = if ($sourceBacked) { New-TestGitIntegrity } else { [pscustomobject][ordered]@{ status = 'NOT_VERIFIED'; unchanged = $null } }
    $artifactRecord = if ($sourceBacked) { [pscustomobject][ordered]@{ doctorResultPath = $DoctorPath } } else { [pscustomobject]@{} }
    return [pscustomobject][ordered]@{
        schemaVersion = '1.0.0'
        componentVersion = '0.3.1'
        verifierVersion = '0.3.1'
        input = $input
        doctor = $doctorSummary
        compatibility = [pscustomobject]@{}
        unity = $unityIdentity
        selection = [pscustomobject][ordered]@{ scenarioId = $scenarioId }
        timeouts = [pscustomobject]@{}
        preflight = [pscustomobject]@{}
        processControl = [pscustomobject]@{}
        isolation = [pscustomobject]@{}
        build = [pscustomobject][ordered]@{ executableSha256 = $ExecutableSha256; tree = $BuildTree }
        playerProcess = [pscustomobject]@{}
        nunit = [pscustomobject]@{}
        editorLog = [pscustomobject]@{}
        playerLog = [pscustomobject]@{}
        scenario = [pscustomobject][ordered]@{ requested = $true; receiptAccepted = $true; scenarioId = $scenarioId; bundleTreeSha256 = $scenarioBundleTreeSha256 }
        captures = [pscustomobject]@{}
        buildReceipt = [pscustomobject][ordered]@{ requestedPath = $ReceiptPath; resolvedPath = $ReceiptPath; exists = $true; sha256 = $ReceiptSha256; accepted = $true; errors = @(); identity = $receiptIdentity }
        prebuiltIdentity = $prebuiltIdentity
        originalProjectIntegrity = $originalIntegrity
        gitMetadataIntegrity = $gitIntegrity
        verification = New-TestPlayerVerification -Mode $Mode
        artifacts = $artifactRecord
        verificationScopes = @('scriptCompilation', 'windowsPlayerBuild', 'testPlayerExecution', 'playerConnection', 'playerTests', 'scenarioBehavior', 'visualEvidence', 'standaloneBuild', 'standaloneLaunch', 'prebuiltIdentity')
        warnings = @()
        failures = @()
        blockers = @()
        finalStatus = 'PLAYER_VERIFIED'
        evidence = @()
    }
}

# Runs the production report entrypoint and parses its single stdout JSON document.
function Invoke-TestReport {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][hashtable]$Paths,
        [Parameter()][switch]$Pretty,
        [Parameter()][string]$PowerShellExecutable = 'powershell.exe'
    )

    $artifactRoot = Join-Path $script:ScratchRoot ("reports\$Name")
    $stderrPath = Join-Path $script:ScratchRoot ("stderr\$Name.log")
    [void][System.IO.Directory]::CreateDirectory((Split-Path -Parent $stderrPath))
    $arguments = @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $script:Entrypoint,
        '-ProjectRoot', $script:ProjectRoot,
        '-EditModeResultPath', $Paths.editMode,
        '-PlayResultPath', $Paths.playMode,
        '-ScenarioTestPlayerResultPath', $Paths.scenarioTestPlayer,
        '-InstrumentedStandaloneResultPath', $Paths.instrumentedStandalone,
        '-PrebuiltStandaloneResultPath', $Paths.prebuiltStandalone,
        '-ArtifactsRoot', $artifactRoot
    )
    if ($Pretty) {
        $arguments += '-Pretty'
    }
    $previousErrorAction = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $lines = @(& $PowerShellExecutable @arguments 2> $stderrPath)
        $childExitCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previousErrorAction
    }
    $stderrText = if (Test-Path -LiteralPath $stderrPath -PathType Leaf) { Get-Content -LiteralPath $stderrPath -Raw } else { '' }
    Assert-Equal -Expected 0 -Actual $childExitCode -Message "$Name report process exits zero after structured output. stderr=$stderrText"
    $text = [string]::Join([Environment]::NewLine, [string[]]$lines)
    Assert-True -Condition (-not [string]::IsNullOrWhiteSpace($text)) -Message "$Name emits stdout JSON"
    $parsed = $text | ConvertFrom-Json -ErrorAction Stop
    return [pscustomobject][ordered]@{ text = $text; parsed = $parsed; stderrPath = $stderrPath }
}

# Rewrites every synthetic input result to its canonical successful baseline fixture.
function Reset-TestResults {
    foreach ($stage in $script:ResultPaths.Keys) {
        Write-TestJson -Path $script:ResultPaths[$stage] -Value $script:BaseResults[$stage]
    }
}

# Persists one synthetic Doctor variant and returns its immutable path and digest reference.
function Write-TestDoctorVariant {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][object]$Doctor
    )

    $path = Join-Path $script:ScratchRoot ("evidence\doctor-$Name.json")
    Write-TestJson -Path $path -Value $Doctor
    return [pscustomobject][ordered]@{ path = $path; sha256 = Get-UvrFileSha256 -Path $path }
}

# Verifies that every relative Markdown file link in one public document resolves inside the repository.
function Assert-MarkdownLinksResolve {
    param([Parameter(Mandatory = $true)][string]$Path)

    $content = Get-Content -LiteralPath $Path -Raw
    foreach ($match in [regex]::Matches($content, '\[[^\]]+\]\((?<target>[^)]+)\)')) {
        $target = $match.Groups['target'].Value.Trim().Trim([char[]]@('<', '>'))
        if ($target -match '^[A-Za-z][A-Za-z0-9+.-]*:' -or $target.StartsWith('#')) {
            continue
        }
        $targetPath = $target.Split('#')[0]
        if ([string]::IsNullOrWhiteSpace($targetPath)) {
            continue
        }
        $resolved = [System.IO.Path]::GetFullPath((Join-Path (Split-Path -Parent $Path) $targetPath))
        Assert-True -Condition (Test-Path -LiteralPath $resolved) -Message "Markdown link resolves: $Path -> $target"
    }
}

# Normalizes verifier-owned per-run artifact paths before deterministic output comparison.
function Get-NormalizedReportText {
    param([Parameter(Mandatory = $true)][object]$Invocation)

    $artifactRoot = [string]$Invocation.parsed.artifacts.root
    $artifactLeaf = Split-Path -Leaf $artifactRoot
    return ($Invocation.text -replace 's-[0-9a-f]{32}', 's-<GUID>').Replace($artifactLeaf, '<RUN>')
}

[void][System.IO.Directory]::CreateDirectory($script:ScratchRoot)
$repositoryStatusBefore = [string]::Join("`n", [string[]]@(git -C $script:RepositoryRoot status --porcelain=v1 --untracked-files=all))
try {
    $script:ProjectRoot = Join-Path $script:ScratchRoot 'project'
    Copy-Item -LiteralPath (Join-Path $script:RepositoryRoot 'tests\fixtures\unity-minimal-clean') -Destination $script:ProjectRoot -Recurse
    & git -C $script:ProjectRoot init | Out-Null
    & git -C $script:ProjectRoot config user.email 'fixture@example.invalid'
    & git -C $script:ProjectRoot config user.name 'Fixture'
    & git -C $script:ProjectRoot add --all
    & git -C $script:ProjectRoot commit -m 'fixture' | Out-Null
    Assert-Equal -Expected 0 -Actual $LASTEXITCODE -Message 'Synthetic Unity project Git commit succeeds'

    $doctorPath = Join-Path $script:ScratchRoot 'evidence\doctor.json'
    $doctorLines = @(& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $script:DoctorScanner -ProjectRoot $script:ProjectRoot)
    Assert-Equal -Expected 0 -Actual $LASTEXITCODE -Message 'Doctor scanner produces the synthetic source snapshot'
    Write-TestText -Path $doctorPath -Content ([string]::Join([Environment]::NewLine, [string[]]$doctorLines))
    $doctor = Get-Content -LiteralPath $doctorPath -Raw | ConvertFrom-Json
    Assert-True -Condition ([string]$doctor.finalStatus -in @('STATIC_AUDIT_COMPLETE', 'STATIC_AUDIT_COMPLETE_WITH_WARNINGS')) -Message 'Synthetic Doctor result is accepted'
    Assert-Equal -Expected 'SAFE' -Actual $doctor.git.metadataStatus -Message 'Synthetic Doctor contains safe Git evidence'
    $doctorSha256 = Get-UvrFileSha256 -Path $doctorPath

    $buildRoot = Join-Path $script:ScratchRoot 'retained-build'
    $executablePath = Join-Path $buildRoot 'ColorGateRush.exe'
    Write-TestText -Path $executablePath -Content 'synthetic-player'
    Write-TestText -Path (Join-Path $buildRoot 'ColorGateRush_Data\data.bin') -Content 'synthetic-data'
    $buildTree = Get-UvrTreeSnapshot -Root $buildRoot
    $executableSha256 = Get-UvrFileSha256 -Path $executablePath
    $receiptPath = Join-Path $script:ScratchRoot 'evidence\build-receipt.json'
    Write-TestJson -Path $receiptPath -Value ([pscustomobject][ordered]@{ schemaVersion = '1.0.0'; buildRoot = $buildRoot; executablePath = $executablePath; executableSha256 = $executableSha256; buildTreeSha256 = $buildTree.treeSha256; scriptingBackend = 'Mono' })
    $receiptSha256 = Get-UvrFileSha256 -Path $receiptPath

    $script:BaseResults = [ordered]@{
        editMode = New-TestEditModeResult -ProjectRoot $script:ProjectRoot -Fingerprint $doctor.projectFingerprint -DoctorPath $doctorPath -DoctorSha256 $doctorSha256
        playMode = New-TestPlayResult -ProjectRoot $script:ProjectRoot -Fingerprint $doctor.projectFingerprint -DoctorPath $doctorPath -DoctorSha256 $doctorSha256
        scenarioTestPlayer = New-TestPlayerResult -Mode 'SCENARIO_TEST_PLAYER' -ProjectRoot $script:ProjectRoot -Fingerprint $doctor.projectFingerprint -DoctorPath $doctorPath -DoctorSha256 $doctorSha256 -BuildRoot $buildRoot -ExecutablePath $executablePath -ExecutableSha256 $executableSha256 -BuildTree $buildTree -ReceiptPath $receiptPath -ReceiptSha256 $receiptSha256
        instrumentedStandalone = New-TestPlayerResult -Mode 'INSTRUMENTED_STANDALONE' -ProjectRoot $script:ProjectRoot -Fingerprint $doctor.projectFingerprint -DoctorPath $doctorPath -DoctorSha256 $doctorSha256 -BuildRoot $buildRoot -ExecutablePath $executablePath -ExecutableSha256 $executableSha256 -BuildTree $buildTree -ReceiptPath $receiptPath -ReceiptSha256 $receiptSha256
        prebuiltStandalone = New-TestPlayerResult -Mode 'PREBUILT_STANDALONE' -ProjectRoot $script:ProjectRoot -Fingerprint $doctor.projectFingerprint -DoctorPath $doctorPath -DoctorSha256 $doctorSha256 -BuildRoot $buildRoot -ExecutablePath $executablePath -ExecutableSha256 $executableSha256 -BuildTree $buildTree -ReceiptPath $receiptPath -ReceiptSha256 $receiptSha256
    }
    $script:ResultPaths = [ordered]@{}
    foreach ($stage in $script:BaseResults.Keys) {
        $script:ResultPaths[$stage] = Join-Path $script:ScratchRoot ("inputs\$stage.json")
    }
    Reset-TestResults

    $projectBefore = Get-UvrTreeSnapshot -Root $script:ProjectRoot
    $inputHashesBefore = @{}
    foreach ($stage in $script:ResultPaths.Keys) {
        $inputHashesBefore[$stage] = Get-UvrFileSha256 -Path $script:ResultPaths[$stage]
    }

    $happy = Invoke-TestReport -Name 'happy' -Paths $script:ResultPaths
    Assert-Equal -Expected 'CHAIN_VERIFIED' -Actual $happy.parsed.finalStatus -Message ("Complete chain verifies. Blockers: " + (ConvertTo-Json -InputObject $happy.parsed.blockers -Depth 20 -Compress) + " stderr: " + (Get-Content -LiteralPath $happy.stderrPath -Raw))
    Assert-Equal -Expected 'MATCHED' -Actual $happy.parsed.snapshotBinding.status -Message 'Source snapshots bind'
    Assert-Equal -Expected 'MATCHED' -Actual $happy.parsed.unityBinding.status -Message 'Unity identities bind'
    Assert-Equal -Expected 'MATCHED' -Actual $happy.parsed.buildBinding.status -Message 'Build identities bind'
    Assert-Equal -Expected 5 -Actual @($happy.parsed.stages | Where-Object { $_.accepted }).Count -Message 'All five stages are accepted'
    Assert-True -Condition $happy.parsed.artifacts.resultWritten -Message 'Happy report is persisted'
    Assert-True -Condition (Test-Path -LiteralPath $happy.parsed.artifacts.resultPath -PathType Leaf) -Message 'Persisted report exists'
    Assert-Equal -Expected 5 -Actual $happy.parsed.inputs.Count -Message 'Five immutable inputs are inventoried'
    foreach ($input in $happy.parsed.inputs) {
        Assert-Equal -Expected (Get-UvrFileSha256 -Path $input.sourcePath) -Actual $input.sha256 -Message "$($input.stage) source SHA is recorded"
        Assert-Equal -Expected $input.sha256 -Actual (Get-UvrFileSha256 -Path $input.copyPath) -Message "$($input.stage) preserved copy matches source"
    }

    $pwshCommand = Get-Command -Name 'pwsh.exe' -ErrorAction SilentlyContinue
    if ($null -ne $pwshCommand) {
        $pwshHappy = Invoke-TestReport -Name 'happy-pwsh' -Paths $script:ResultPaths -PowerShellExecutable $pwshCommand.Source
        Assert-Equal -Expected 'CHAIN_VERIFIED' -Actual $pwshHappy.parsed.finalStatus -Message 'PowerShell 7 host preserves scalar and array JSON properties'
    }

    $pretty = Invoke-TestReport -Name 'pretty' -Paths $script:ResultPaths -Pretty
    Assert-Equal -Expected 'CHAIN_VERIFIED' -Actual $pretty.parsed.finalStatus -Message 'Pretty output retains the verdict'
    Assert-True -Condition $pretty.text.Contains([Environment]::NewLine) -Message 'Pretty output contains line breaks'
    $deterministic = Invoke-TestReport -Name 'deterministic' -Paths $script:ResultPaths
    Assert-Equal -Expected (Get-NormalizedReportText -Invocation $happy) -Actual (Get-NormalizedReportText -Invocation $deterministic) -Message 'Normalized report JSON is deterministic'

    $case = Copy-TestObject -Value $script:BaseResults.editMode
    $case.finalStatus = 'ORIGINAL_PROJECT_CHANGED'
    $case.originalProjectIntegrity.status = 'CHANGED'
    $case.originalProjectIntegrity.unchanged = $false
    Write-TestJson -Path $script:ResultPaths.editMode -Value $case
    $precedenceCase = Copy-TestObject -Value $script:BaseResults.playMode
    $precedenceCase.projectRoot = Join-Path $script:ScratchRoot 'different-project'
    $precedenceCase.failures = @(New-TestFinding -Code 'LOWER_PRIORITY_FAILURE')
    Write-TestJson -Path $script:ResultPaths.playMode -Value $precedenceCase
    Assert-Equal -Expected 'ORIGINAL_PROJECT_CHANGED' -Actual (Invoke-TestReport -Name 'original-changed' -Paths $script:ResultPaths).parsed.finalStatus -Message 'Original change has highest precedence'
    Reset-TestResults

    $case = Copy-TestObject -Value $script:BaseResults.playMode
    $case.finalStatus = 'PLAY_FAILED'
    $case.verification.playModeTests = New-TestScope -Status 'VERIFIED_FAILURE'
    $case.failures = @(New-TestFinding -Code 'SYNTHETIC_PLAY_FAILURE')
    Write-TestJson -Path $script:ResultPaths.playMode -Value $case
    $precedenceCase = Copy-TestObject -Value $script:BaseResults.scenarioTestPlayer
    $precedenceCase.finalStatus = 'VERIFICATION_BLOCKED'
    $precedenceCase.blockers = @(New-TestFinding -Code 'LOWER_PRIORITY_BLOCKER')
    Write-TestJson -Path $script:ResultPaths.scenarioTestPlayer -Value $precedenceCase
    Assert-Equal -Expected 'CHAIN_FAILED' -Actual (Invoke-TestReport -Name 'concrete-failure' -Paths $script:ResultPaths).parsed.finalStatus -Message 'Concrete stage failure produces CHAIN_FAILED'
    Reset-TestResults

    $case = Copy-TestObject -Value $script:BaseResults.scenarioTestPlayer
    $case.finalStatus = 'VERIFICATION_BLOCKED'
    $case.blockers = @(New-TestFinding -Code 'SYNTHETIC_BLOCKER')
    Write-TestJson -Path $script:ResultPaths.scenarioTestPlayer -Value $case
    Assert-Equal -Expected 'CHAIN_BLOCKED' -Actual (Invoke-TestReport -Name 'stage-blocked' -Paths $script:ResultPaths).parsed.finalStatus -Message 'Blocked stage produces CHAIN_BLOCKED'
    Reset-TestResults

    $case = Copy-TestObject -Value $script:BaseResults.playMode
    $case.componentVersion = '9.9.9'
    Write-TestJson -Path $script:ResultPaths.playMode -Value $case
    Assert-Equal -Expected 'CHAIN_BLOCKED' -Actual (Invoke-TestReport -Name 'component-mismatch' -Paths $script:ResultPaths).parsed.finalStatus -Message 'Component mismatch blocks the chain'
    Reset-TestResults

    $case = Copy-TestObject -Value $script:BaseResults.playMode
    $case.verifierVersion = '9.9.9'
    Write-TestJson -Path $script:ResultPaths.playMode -Value $case
    Assert-Equal -Expected 'CHAIN_BLOCKED' -Actual (Invoke-TestReport -Name 'verifier-mismatch' -Paths $script:ResultPaths).parsed.finalStatus -Message 'Verifier mismatch blocks the chain'
    Reset-TestResults

    $case = Copy-TestObject -Value $script:BaseResults.playMode
    $case.schemaVersion = '9.9.9'
    Write-TestJson -Path $script:ResultPaths.playMode -Value $case
    Assert-Equal -Expected 'CHAIN_BLOCKED' -Actual (Invoke-TestReport -Name 'schema-mismatch' -Paths $script:ResultPaths).parsed.finalStatus -Message 'Schema mismatch blocks the chain'
    Reset-TestResults

    $case = Copy-TestObject -Value $script:BaseResults.scenarioTestPlayer
    $case.input.mode = 'TEST_PLAYER'
    Write-TestJson -Path $script:ResultPaths.scenarioTestPlayer -Value $case
    Assert-Equal -Expected 'CHAIN_BLOCKED' -Actual (Invoke-TestReport -Name 'mode-mismatch' -Paths $script:ResultPaths).parsed.finalStatus -Message 'Mode mismatch blocks the chain'
    Reset-TestResults

    $case = Copy-TestObject -Value $script:BaseResults.scenarioTestPlayer
    $case.scenario.scenarioId = 'different-scenario'
    Write-TestJson -Path $script:ResultPaths.scenarioTestPlayer -Value $case
    Assert-Equal -Expected 'CHAIN_BLOCKED' -Actual (Invoke-TestReport -Name 'scenario-id-mismatch' -Paths $script:ResultPaths).parsed.finalStatus -Message 'Unexpected scenario identity blocks the chain'
    Reset-TestResults

    $case = Copy-TestObject -Value $script:BaseResults.playMode
    $case.scenario.treeSha256 = ('6' * 64)
    Write-TestJson -Path $script:ResultPaths.playMode -Value $case
    Assert-Equal -Expected 'CHAIN_BLOCKED' -Actual (Invoke-TestReport -Name 'play-scenario-bundle-mismatch' -Paths $script:ResultPaths).parsed.finalStatus -Message 'Unexpected Play scenario bundle bytes block the chain'
    Reset-TestResults

    $case = Copy-TestObject -Value $script:BaseResults.instrumentedStandalone
    $case.scenario.bundleTreeSha256 = ('7' * 64)
    Write-TestJson -Path $script:ResultPaths.instrumentedStandalone -Value $case
    Assert-Equal -Expected 'CHAIN_BLOCKED' -Actual (Invoke-TestReport -Name 'scenario-bundle-mismatch' -Paths $script:ResultPaths).parsed.finalStatus -Message 'Unexpected scenario bundle bytes block the chain'
    Reset-TestResults

    $case = Copy-TestObject -Value $script:BaseResults.playMode
    $case.projectRoot = Join-Path $script:ScratchRoot 'different-project'
    $precedenceCase = Copy-TestObject -Value $script:BaseResults.scenarioTestPlayer
    $precedenceCase.finalStatus = 'PLAYER_FAILED'
    $precedenceCase.failures = @(New-TestFinding -Code 'LOWER_PRIORITY_FAILURE')
    Write-TestJson -Path $script:ResultPaths.scenarioTestPlayer -Value $precedenceCase
    Write-TestJson -Path $script:ResultPaths.playMode -Value $case
    Assert-Equal -Expected 'CHAIN_SNAPSHOT_MISMATCH' -Actual (Invoke-TestReport -Name 'project-root-mismatch' -Paths $script:ResultPaths).parsed.finalStatus -Message 'Project root mismatch is a snapshot mismatch'
    Reset-TestResults

    $variantDoctor = Copy-TestObject -Value $doctor
    $variantDoctor.projectFingerprint.treeSha256 = ('1' * 64)
    $variantReference = Write-TestDoctorVariant -Name 'fingerprint' -Doctor $variantDoctor
    $case = Copy-TestObject -Value $script:BaseResults.playMode
    $case.doctor.sourcePath = $variantReference.path
    $case.doctor.sha256 = $variantReference.sha256
    $case.originalProjectIntegrity = New-TestOriginalIntegrity -Fingerprint $variantDoctor.projectFingerprint
    Write-TestJson -Path $script:ResultPaths.playMode -Value $case
    Assert-Equal -Expected 'CHAIN_SNAPSHOT_MISMATCH' -Actual (Invoke-TestReport -Name 'fingerprint-mismatch' -Paths $script:ResultPaths).parsed.finalStatus -Message 'Cross-stage tree fingerprint mismatch is detected'
    Reset-TestResults

    $variantDoctor = Copy-TestObject -Value $doctor
    $variantDoctor.projectFingerprint.fileCount = [int]$variantDoctor.projectFingerprint.fileCount + 1
    $variantReference = Write-TestDoctorVariant -Name 'counts' -Doctor $variantDoctor
    $case = Copy-TestObject -Value $script:BaseResults.playMode
    $case.doctor.sourcePath = $variantReference.path
    $case.doctor.sha256 = $variantReference.sha256
    $case.originalProjectIntegrity = New-TestOriginalIntegrity -Fingerprint $variantDoctor.projectFingerprint
    Write-TestJson -Path $script:ResultPaths.playMode -Value $case
    Assert-Equal -Expected 'CHAIN_SNAPSHOT_MISMATCH' -Actual (Invoke-TestReport -Name 'count-mismatch' -Paths $script:ResultPaths).parsed.finalStatus -Message 'Cross-stage file-count mismatch is detected'
    Reset-TestResults

    $variantDoctor = Copy-TestObject -Value $doctor
    $variantDoctor.git.branch = 'feature/synthetic-dirty-state'
    $variantDoctor.git.headCommit = ('2' * 40)
    $variantDoctor.git.dirtyState = 'DIRTY'
    $variantDoctor.git.dirty = $true
    $variantDoctor.git.changedPaths = @([pscustomobject][ordered]@{ status = ' M'; indexStatus = ' '; workTreeStatus = 'M'; path = 'Assets/Synthetic.cs'; originalPath = $null })
    $variantReference = Write-TestDoctorVariant -Name 'git-state' -Doctor $variantDoctor
    $case = Copy-TestObject -Value $script:BaseResults.playMode
    $case.doctor.sourcePath = $variantReference.path
    $case.doctor.sha256 = $variantReference.sha256
    Write-TestJson -Path $script:ResultPaths.playMode -Value $case
    Assert-Equal -Expected 'CHAIN_SNAPSHOT_MISMATCH' -Actual (Invoke-TestReport -Name 'git-state-mismatch' -Paths $script:ResultPaths).parsed.finalStatus -Message 'Git HEAD, branch, dirty state, and changed-path mismatch is detected'
    Reset-TestResults

    foreach ($unityVariation in @(
        [pscustomobject]@{ name = 'unity-version'; property = 'detectedExecutableVersion'; value = '6000.0.70f1' },
        [pscustomobject]@{ name = 'unity-executable-path'; property = 'executablePath'; value = 'C:\Different\Unity.exe' },
        [pscustomobject]@{ name = 'unity-executable-sha'; property = 'executableSha256'; value = ('b' * 64) },
        [pscustomobject]@{ name = 'unity-signature'; property = 'signatureStatus'; value = 'NotSigned' },
        [pscustomobject]@{ name = 'unity-signer'; property = 'signerSubject'; value = 'CN=Unexpected Publisher' }
    )) {
        $case = Copy-TestObject -Value $script:BaseResults.playMode
        $case.unity.PSObject.Properties[[string]$unityVariation.property].Value = $unityVariation.value
        Write-TestJson -Path $script:ResultPaths.playMode -Value $case
        Assert-Equal -Expected 'CHAIN_SNAPSHOT_MISMATCH' -Actual (Invoke-TestReport -Name $unityVariation.name -Paths $script:ResultPaths).parsed.finalStatus -Message "$($unityVariation.name) identity mismatch is detected"
        Reset-TestResults
    }

    $case = Copy-TestObject -Value $script:BaseResults.prebuiltStandalone
    $case.prebuiltIdentity.treeSha256 = ('c' * 64)
    Write-TestJson -Path $script:ResultPaths.prebuiltStandalone -Value $case
    Assert-Equal -Expected 'CHAIN_SNAPSHOT_MISMATCH' -Actual (Invoke-TestReport -Name 'build-tree-mismatch' -Paths $script:ResultPaths).parsed.finalStatus -Message 'P3 and Prebuilt tree mismatch is detected'
    Reset-TestResults

    $case = Copy-TestObject -Value $script:BaseResults.prebuiltStandalone
    $case.input.playerExecutable = Join-Path $buildRoot 'Different.exe'
    Write-TestJson -Path $script:ResultPaths.prebuiltStandalone -Value $case
    Assert-Equal -Expected 'CHAIN_SNAPSHOT_MISMATCH' -Actual (Invoke-TestReport -Name 'build-executable-mismatch' -Paths $script:ResultPaths).parsed.finalStatus -Message 'P3 and Prebuilt executable mismatch is detected'
    Reset-TestResults

    $case = Copy-TestObject -Value $script:BaseResults.prebuiltStandalone
    $case.finalStatus = 'PLAYER_LAUNCH_VERIFIED'
    $case.buildReceipt.accepted = $false
    $case.buildReceipt.identity.accepted = $false
    Write-TestJson -Path $script:ResultPaths.prebuiltStandalone -Value $case
    Assert-Equal -Expected 'CHAIN_BLOCKED' -Actual (Invoke-TestReport -Name 'receipt-free-launch' -Paths $script:ResultPaths).parsed.finalStatus -Message 'Receipt-free launch evidence cannot verify the chain'
    Reset-TestResults

    $case = Copy-TestObject -Value $script:BaseResults.instrumentedStandalone
    $case.verification.standaloneLaunch = New-TestScope -Status 'NOT_VERIFIED'
    Write-TestJson -Path $script:ResultPaths.instrumentedStandalone -Value $case
    Assert-Equal -Expected 'CHAIN_BLOCKED' -Actual (Invoke-TestReport -Name 'scope-not-verified' -Paths $script:ResultPaths).parsed.finalStatus -Message 'A required NOT_VERIFIED scope blocks the chain'
    Reset-TestResults

    $case = Copy-TestObject -Value $script:BaseResults.editMode
    $case.warnings = @(New-TestFinding -Code 'PRESERVED_WARNING')
    Write-TestJson -Path $script:ResultPaths.editMode -Value $case
    $warningResult = Invoke-TestReport -Name 'warning-preserved' -Paths $script:ResultPaths
    Assert-Equal -Expected 'CHAIN_VERIFIED' -Actual $warningResult.parsed.finalStatus -Message 'Warnings do not promote or demote complete evidence'
    Assert-Equal -Expected 1 -Actual @($warningResult.parsed.warnings | Where-Object { $_.code -eq 'PRESERVED_WARNING' -and $_.stage -eq 'editMode' }).Count -Message 'Input warning is preserved with stage provenance'
    Reset-TestResults

    $case = Copy-TestObject -Value $script:BaseResults.editMode
    $case.doctor.sha256 = ('e' * 64)
    Write-TestJson -Path $script:ResultPaths.editMode -Value $case
    Assert-Equal -Expected 'CHAIN_BLOCKED' -Actual (Invoke-TestReport -Name 'doctor-hash-mismatch' -Paths $script:ResultPaths).parsed.finalStatus -Message 'Doctor SHA mismatch blocks the chain'
    Reset-TestResults

    $case = Copy-TestObject -Value $script:BaseResults.prebuiltStandalone
    $case.buildReceipt.sha256 = ('f' * 64)
    Write-TestJson -Path $script:ResultPaths.prebuiltStandalone -Value $case
    Assert-Equal -Expected 'CHAIN_SNAPSHOT_MISMATCH' -Actual (Invoke-TestReport -Name 'receipt-hash-mismatch' -Paths $script:ResultPaths).parsed.finalStatus -Message 'Receipt SHA mismatch is detected'
    Reset-TestResults

    Write-TestText -Path $script:ResultPaths.playMode -Content '{ malformed'
    $malformedResult = Invoke-TestReport -Name 'malformed-input' -Paths $script:ResultPaths
    Assert-Equal -Expected 'CHAIN_BLOCKED' -Actual $malformedResult.parsed.finalStatus -Message 'Malformed input is structured as CHAIN_BLOCKED'
    Assert-True -Condition (-not [string]::IsNullOrWhiteSpace((Get-Content -LiteralPath $malformedResult.stderrPath -Raw))) -Message 'Blocked diagnostics are written to stderr while stdout remains JSON'
    Reset-TestResults

    $reparseTarget = Join-Path $script:ScratchRoot 'reparse-target'
    $script:ReparseJunctionPath = Join-Path $script:ScratchRoot 'reparse-input'
    [void][System.IO.Directory]::CreateDirectory($reparseTarget)
    Copy-Item -LiteralPath $script:ResultPaths.playMode -Destination (Join-Path $reparseTarget 'playMode.json')
    [void](New-Item -ItemType Junction -Path $script:ReparseJunctionPath -Target $reparseTarget -ErrorAction Stop)
    $reparsePaths = @{}
    foreach ($stage in $script:ResultPaths.Keys) {
        $reparsePaths[$stage] = $script:ResultPaths[$stage]
    }
    $reparsePaths.playMode = Join-Path $script:ReparseJunctionPath 'playMode.json'
    $reparseResult = Invoke-TestReport -Name 'reparse-input' -Paths $reparsePaths
    Assert-Equal -Expected 'CHAIN_BLOCKED' -Actual $reparseResult.parsed.finalStatus -Message 'A reparse-point input is rejected fail-closed'
    Assert-True -Condition (@($reparseResult.parsed.blockers | Where-Object { $_.code -eq 'INPUT_RESULT_REJECTED' -and $_.message -match 'reparse point' }).Count -eq 1) -Message 'Reparse rejection is structured in blocker evidence'
    [System.IO.Directory]::Delete($script:ReparseJunctionPath)
    $script:ReparseJunctionPath = $null

    $missingPaths = @{}
    foreach ($stage in $script:ResultPaths.Keys) {
        $missingPaths[$stage] = $script:ResultPaths[$stage]
    }
    $missingPaths.playMode = Join-Path $script:ScratchRoot 'missing.json'
    Assert-Equal -Expected 'CHAIN_BLOCKED' -Actual (Invoke-TestReport -Name 'missing-input' -Paths $missingPaths).parsed.finalStatus -Message 'Missing input is structured as CHAIN_BLOCKED'

    $projectAfter = Get-UvrTreeSnapshot -Root $script:ProjectRoot
    Assert-Equal -Expected $projectBefore.treeSha256 -Actual $projectAfter.treeSha256 -Message 'Report tests never modify the source project tree including Git metadata'
    foreach ($stage in $script:ResultPaths.Keys) {
        Assert-Equal -Expected $inputHashesBefore[$stage] -Actual (Get-UvrFileSha256 -Path $script:ResultPaths[$stage]) -Message "$stage fixture bytes are restored"
    }

    $skillText = Get-Content -LiteralPath (Join-Path $script:SkillRoot 'SKILL.md') -Raw
    $metadataText = Get-Content -LiteralPath (Join-Path $script:SkillRoot 'agents\openai.yaml') -Raw
    Assert-True -Condition ($skillText -match '^---\s*\r?\nname:\s+unity-verification-report') -Message 'Skill frontmatter name is valid'
    Assert-True -Condition $skillText.Contains('$unity-verification-report') -Message 'Skill requires literal invocation'
    Assert-True -Condition ($metadataText -match 'allow_implicit_invocation:\s*false') -Message 'Report Skill remains explicit-only'
    Assert-Equal -Expected '0.1.0' -Actual (Get-Content -LiteralPath (Join-Path $script:SkillRoot 'VERSION') -Raw).Trim() -Message 'Report component version is 0.1.0'
    Assert-Equal -Expected '0.6.0' -Actual (Get-Content -LiteralPath (Join-Path $script:RepositoryRoot 'VERSION') -Raw).Trim() -Message 'Repository release contract is 0.6.0'
    foreach ($component in @(
        [pscustomobject]@{ name = 'unity-project-doctor'; version = '0.2.1' },
        [pscustomobject]@{ name = 'unity-baseline-verification'; version = '0.2.0' },
        [pscustomobject]@{ name = 'unity-editmode-verification'; version = '0.1.0' },
        [pscustomobject]@{ name = 'unity-test-scaffold'; version = '0.1.0' },
        [pscustomobject]@{ name = 'unity-verification-report'; version = '0.1.0' }
    )) {
        $componentRoot = Join-Path $script:RepositoryRoot ("skills\codex\" + $component.name)
        Assert-Equal -Expected $component.version -Actual (Get-Content -LiteralPath (Join-Path $componentRoot 'VERSION') -Raw).Trim() -Message "$($component.name) component version"
        Assert-True -Condition ((Get-Content -LiteralPath (Join-Path $componentRoot 'agents\openai.yaml') -Raw) -match 'allow_implicit_invocation:\s*false') -Message "$($component.name) remains explicit-only"
    }
    foreach ($document in @(
        (Join-Path $script:RepositoryRoot 'README.md'),
        (Join-Path $script:RepositoryRoot 'docs\skills\unity-verification-report.md'),
        (Join-Path $script:RepositoryRoot 'docs\verification-chain-v0.6.0.md'),
        (Join-Path $script:RepositoryRoot 'docs\validation\v0.6.0-verification-chain-acceptance.md'),
        (Join-Path $script:RepositoryRoot 'docs\releases\v0.6.0.md')
    )) {
        Assert-MarkdownLinksResolve -Path $document
    }

    foreach ($powerShellFile in Get-ChildItem -LiteralPath $script:SkillRoot -Filter '*.ps1' -File -Recurse) {
        $tokens = $null
        $parseErrors = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($powerShellFile.FullName, [ref]$tokens, [ref]$parseErrors)
        Assert-Equal -Expected 0 -Actual @($parseErrors).Count -Message "PowerShell parses: $($powerShellFile.FullName)"
    }

    $repositoryStatusAfter = [string]::Join("`n", [string[]]@(git -C $script:RepositoryRoot status --porcelain=v1 --untracked-files=all))
    Assert-Equal -Expected $repositoryStatusBefore -Actual $repositoryStatusAfter -Message 'Report tests leave the repository file set and status unchanged'
    Write-Host "Unity Verification Report tests passed. Assertions: $script:Assertions"
} finally {
    if (-not [string]::IsNullOrWhiteSpace([string]$script:ReparseJunctionPath) -and [System.IO.Directory]::Exists($script:ReparseJunctionPath)) {
        [System.IO.Directory]::Delete($script:ReparseJunctionPath)
    }
    if (Test-Path -LiteralPath $script:ScratchRoot -PathType Container) {
        Remove-Item -LiteralPath $script:ScratchRoot -Recurse -Force
    }
}
