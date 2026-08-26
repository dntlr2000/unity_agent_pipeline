[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$script:Assertions = 0
$script:ScenarioRoot = $PSScriptRoot
$script:RepositoryRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
$script:SchemaRoot = Join-Path $script:ScenarioRoot 'schemas'
$script:ValidatorPath = Join-Path $script:RepositoryRoot 'skills\codex\unity-verification-report\scripts\lib\json-schema-validator.ps1'
$script:ExpectedScene = 'Assets/_Project/Scenes/Main.unity'
$script:ExpectedAssertions = @('manager-ready', 'runner-generated', 'seed-assigned', 'camera-present')
$script:ExpectedCapture = 'stage-start'

. $script:ValidatorPath

# Fails the fixture suite when one condition is false and counts every successful assertion.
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

# Compares two scalar values and reports the exact expected contract value.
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

# Computes a stable file-list, length, and SHA-256 signature for the immutable scenario fixture tree.
function Get-ScenarioTreeSignature {
    param([Parameter(Mandatory = $true)][string]$Root)

    $normalizedRoot = [System.IO.Path]::GetFullPath($Root).TrimEnd('\', '/')
    $records = @(
        Get-ChildItem -LiteralPath $normalizedRoot -File -Recurse -Force |
            ForEach-Object {
                $relative = $_.FullName.Substring($normalizedRoot.Length).TrimStart('\', '/').Replace('\', '/')
                "$relative|$($_.Length)|$((Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash.ToLowerInvariant())"
            } |
            Sort-Object
    )
    return [string]::Join("`n", [string[]]$records)
}

# Reproduces the pinned Play/Player source-bundle file canonicalization used by the external verifiers.
function Get-ExternalScenarioBundleTreeSha256 {
    param([Parameter(Mandatory = $true)][string]$Root)

    $normalizedRoot = [System.IO.Path]::GetFullPath($Root).TrimEnd('\', '/')
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $canonical = @(
        Get-ChildItem -LiteralPath $normalizedRoot -File -Recurse -Force |
            ForEach-Object {
                $relative = $_.FullName.Substring($normalizedRoot.Length).TrimStart('\', '/').Replace('\', '/')
                [pscustomobject]@{ path = $relative; length = [long]$_.Length; sha256 = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash.ToLowerInvariant() }
            } |
            Sort-Object -Property path |
            ForEach-Object { "F|$($utf8.GetByteCount([string]$_.path))|$($_.path)|$($_.length)|$($_.sha256)" }
    )
    $algorithm = [System.Security.Cryptography.SHA256]::Create()
    try {
        return ([System.BitConverter]::ToString($algorithm.ComputeHash($utf8.GetBytes([string]::Join([char]10, [string[]]$canonical))))).Replace('-', '').ToLowerInvariant()
    } finally {
        $algorithm.Dispose()
    }
}

# Parses and validates one reviewed scenario manifest against its pinned external contract copy.
function Get-ValidatedScenarioManifest {
    param(
        [Parameter(Mandatory = $true)][string]$BundlePath,
        [Parameter(Mandatory = $true)][string]$SchemaFileName
    )

    $manifestPath = Join-Path $BundlePath 'manifest.json'
    $manifest = Get-Content -LiteralPath $manifestPath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
    $errors = @(Invoke-JsonSchemaValidation -Instance $manifest -SchemaPath (Join-Path $script:SchemaRoot $SchemaFileName))
    Assert-Equal -Expected 0 -Actual $errors.Count -Message "$BundlePath manifest matches $SchemaFileName"
    return $manifest
}

# Checks one fixture asmdef for the verifier harness and ColorGateRush public runtime references.
function Assert-ScenarioAssemblyContract {
    param(
        [Parameter(Mandatory = $true)][string]$BundlePath,
        [Parameter(Mandatory = $true)][string]$HarnessAssembly,
        [Parameter(Mandatory = $true)][bool]$RequiresTestAssembly
    )

    $asmdefPath = @(Get-ChildItem -LiteralPath $BundlePath -Filter '*.asmdef' -File)
    Assert-Equal -Expected 1 -Actual $asmdefPath.Count -Message "$BundlePath contains one scenario asmdef"
    $asmdef = Get-Content -LiteralPath $asmdefPath[0].FullName -Raw | ConvertFrom-Json
    Assert-True -Condition (@($asmdef.references) -contains $HarnessAssembly) -Message "$BundlePath references $HarnessAssembly"
    Assert-True -Condition (@($asmdef.references) -contains 'ColorGateRush.Runtime') -Message "$BundlePath references the public ColorGateRush runtime assembly"
    Assert-True -Condition (-not [bool]$asmdef.allowUnsafeCode) -Message "$BundlePath does not enable unsafe code"
    Assert-True -Condition (-not [bool]$asmdef.overrideReferences) -Message "$BundlePath does not override managed references"
    Assert-Equal -Expected 0 -Actual @($asmdef.precompiledReferences).Count -Message "$BundlePath has no precompiled references"
    Assert-True -Condition (@($asmdef.includePlatforms) -notcontains 'Editor') -Message "$BundlePath is not accidentally Editor-only"
    $hasTestAssemblyReference = $null -ne $asmdef.PSObject.Properties['optionalUnityReferences'] -and @($asmdef.optionalUnityReferences) -contains 'TestAssemblies'
    Assert-Equal -Expected $RequiresTestAssembly -Actual $hasTestAssemblyReference -Message "$BundlePath TestAssemblies declaration matches its execution mode"
}

# Checks one scenario source for the reviewed public API seam and forbidden private-state or OS-input techniques.
function Assert-ScenarioSourceContract {
    param([Parameter(Mandatory = $true)][string]$BundlePath)

    $sourceFiles = @(Get-ChildItem -LiteralPath $BundlePath -Filter '*.cs' -File)
    Assert-True -Condition ($sourceFiles.Count -ge 1) -Message "$BundlePath contains scenario source"
    $source = [string]::Join("`n", [string[]]@($sourceFiles | ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw }))
    foreach ($token in @('GameManager.Instance', 'StartRun(', 'FindFirstObjectByType<LaneRunnerController>', 'FindFirstObjectByType<LevelGenerator>', 'LastReport.Seed', 'Camera.main', $script:ExpectedScene, $script:ExpectedCapture) + $script:ExpectedAssertions) {
        Assert-True -Condition $source.Contains($token) -Message "$BundlePath source contains reviewed token $token"
    }
    Assert-True -Condition ($source -notmatch 'System\.Reflection|BindingFlags|PlayerPrefs|SendKeys|user32|mouse_event|keybd_event|UnityEngine\.Input|Input\.') -Message "$BundlePath avoids reflection, private state, PlayerPrefs, OS input, and Unity input automation"
}

$treeBefore = Get-ScenarioTreeSignature -Root $script:ScenarioRoot

$provenancePath = Join-Path $script:SchemaRoot 'provenance.json'
$provenance = Get-Content -LiteralPath $provenancePath -Raw | ConvertFrom-Json
Assert-Equal -Expected 3 -Actual @($provenance.schemas).Count -Message 'Three external scenario contracts are pinned'
foreach ($record in @($provenance.schemas)) {
    $schemaPath = Join-Path $script:SchemaRoot ([string]$record.fileName)
    Assert-True -Condition (Test-Path -LiteralPath $schemaPath -PathType Leaf) -Message "Pinned schema exists: $($record.fileName)"
    Assert-Equal -Expected ([string]$record.sha256) -Actual ((Get-FileHash -LiteralPath $schemaPath -Algorithm SHA256).Hash.ToLowerInvariant()) -Message "Pinned schema digest matches: $($record.fileName)"
}

$playRoot = Join-Path $script:ScenarioRoot 'ColorGateRush\editor-playmode'
$p2Root = Join-Path $script:ScenarioRoot 'ColorGateRush\scenario-test-player'
$p3Root = Join-Path $script:ScenarioRoot 'ColorGateRush\instrumented-standalone'
$playManifest = Get-ValidatedScenarioManifest -BundlePath $playRoot -SchemaFileName 'unity-play-scenario-1.0.0.schema.json'
$p2Manifest = Get-ValidatedScenarioManifest -BundlePath $p2Root -SchemaFileName 'player-scenario-bundle-1.0.0.schema.json'
$p3Manifest = Get-ValidatedScenarioManifest -BundlePath $p3Root -SchemaFileName 'standalone-player-scenario-bundle-1.0.0.schema.json'
Assert-Equal -Expected '2358e2fa4979321304b59df661e59458de1ebdd4f2d2e6fdf8d0e0c10eb7fec5' -Actual (Get-ExternalScenarioBundleTreeSha256 -Root $playRoot) -Message 'Editor Play bundle tree identity is pinned'
Assert-Equal -Expected '20180d77028ea4c552822cc8061ae33cd0a2d8e962a8637fb78b94aa192f9cd2' -Actual (Get-ExternalScenarioBundleTreeSha256 -Root $p2Root) -Message 'Scenario Test Player bundle tree identity is pinned'
Assert-Equal -Expected '9ce78a68457f2fc7f467fc06636568aa913eb07fb769785c898750870a7b6498' -Actual (Get-ExternalScenarioBundleTreeSha256 -Root $p3Root) -Message 'Instrumented Standalone bundle tree identity is pinned'

Assert-Equal -Expected 'colorgaterush-editor-play-smoke' -Actual $playManifest.scenarioId -Message 'Editor Play scenario ID is fixed'
Assert-Equal -Expected 'colorgaterush-test-player-smoke' -Actual $p2Manifest.scenarioId -Message 'Scenario Test Player ID is fixed'
Assert-Equal -Expected 'colorgaterush-standalone-smoke' -Actual $p3Manifest.scenarioId -Message 'Instrumented Standalone ID is fixed'
foreach ($manifestRecord in @(
    [pscustomobject]@{ name = 'Editor Play'; manifest = $playManifest; captures = @($playManifest.screenshotIds) },
    [pscustomobject]@{ name = 'Scenario Test Player'; manifest = $p2Manifest; captures = @($p2Manifest.expectedCaptureIds) },
    [pscustomobject]@{ name = 'Instrumented Standalone'; manifest = $p3Manifest; captures = @($p3Manifest.expectedCaptureIds) }
)) {
    Assert-Equal -Expected $script:ExpectedScene -Actual ([string[]]@($manifestRecord.manifest.expectedScenes))[0] -Message "$($manifestRecord.name) uses the reviewed Main Scene"
    Assert-Equal -Expected ([string]::Join('|', $script:ExpectedAssertions)) -Actual ([string]::Join('|', [string[]]@($manifestRecord.manifest.expectedAssertionIds))) -Message "$($manifestRecord.name) uses the exact reviewed assertion set"
    Assert-Equal -Expected $script:ExpectedCapture -Actual ([string[]]$manifestRecord.captures)[0] -Message "$($manifestRecord.name) requests the stage-start capture"
}
Assert-Equal -Expected $script:ExpectedScene -Actual ([string[]]@($p3Manifest.buildScenes))[0] -Message 'Instrumented Standalone builds the reviewed Main Scene'

Assert-ScenarioAssemblyContract -BundlePath $playRoot -HarnessAssembly 'UnityPlayVerification.Harness' -RequiresTestAssembly $true
Assert-ScenarioAssemblyContract -BundlePath $p2Root -HarnessAssembly 'UnityPlayerVerification.Harness' -RequiresTestAssembly $false
Assert-ScenarioAssemblyContract -BundlePath $p3Root -HarnessAssembly 'UnityPlayerVerification.Harness' -RequiresTestAssembly $false
Assert-ScenarioSourceContract -BundlePath $playRoot
Assert-ScenarioSourceContract -BundlePath $p2Root
Assert-ScenarioSourceContract -BundlePath $p3Root
$p2Source = Get-Content -LiteralPath (Join-Path $p2Root 'ColorGateRushPlayerScenario.cs') -Raw
Assert-True -Condition $p2Source.Contains('Time.timeScale = 1f;') -Message 'Scenario Test Player restores scaled coroutine progress for Test Framework result transport'

$treeAfter = Get-ScenarioTreeSignature -Root $script:ScenarioRoot
Assert-Equal -Expected $treeBefore -Actual $treeAfter -Message 'Scenario validation leaves every fixture and pinned schema byte unchanged'
Write-Host "Unity verification-chain scenario tests passed. Assertions: $script:Assertions"
