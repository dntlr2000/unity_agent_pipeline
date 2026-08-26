[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [AllowEmptyString()]
    [string]$ProjectRoot = (Get-Location).Path,

    [Parameter(Mandatory = $true)]
    [string]$EditModeResultPath,

    [Parameter(Mandatory = $true)]
    [string]$PlayResultPath,

    [Parameter(Mandatory = $true)]
    [string]$ScenarioTestPlayerResultPath,

    [Parameter(Mandatory = $true)]
    [string]$InstrumentedStandaloneResultPath,

    [Parameter(Mandatory = $true)]
    [string]$PrebuiltStandaloneResultPath,

    [Parameter()]
    [AllowNull()]
    [string]$ArtifactsRoot,

    [Parameter()]
    [switch]$Pretty
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$script:SchemaVersion = '1.0.0'
$script:ComponentVersion = '0.1.0'
$script:VerifierVersion = '0.1.0'
$script:ExpectedUnityVersion = '6000.0.69f1'
$script:SkillRoot = Split-Path -Parent $PSScriptRoot
$script:CoreLibraryPath = Join-Path $PSScriptRoot 'lib\unity-verification-report-core.ps1'
$script:ValidatorLibraryPath = Join-Path $PSScriptRoot 'lib\json-schema-validator.ps1'
$script:SchemaRoot = Join-Path $script:SkillRoot 'schemas'
$script:VendorSchemaRoot = Join-Path $script:SchemaRoot 'vendor'
$script:ProvenancePath = Join-Path $script:SchemaRoot 'provenance.json'
$script:ResultSchemaPath = Join-Path $script:SchemaRoot 'unity-verification-chain-result-1.0.0.schema.json'
$script:Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$script:Warnings = New-Object System.Collections.ArrayList
$script:Failures = New-Object System.Collections.ArrayList
$script:Blockers = New-Object System.Collections.ArrayList
$script:Evidence = New-Object System.Collections.ArrayList
$script:EvidenceSequence = 0
$script:InputObjects = @{}
$script:InputMetadata = @{}
$script:DoctorObjects = @{}
$script:DoctorMetadata = @{}

[Console]::OutputEncoding = $script:Utf8NoBom

foreach ($libraryPath in @($script:CoreLibraryPath, $script:ValidatorLibraryPath)) {
    if (-not [System.IO.File]::Exists($libraryPath)) {
        throw "Required Unity Verification Report library was not found: $libraryPath"
    }
    . $libraryPath
}

# Creates the complete stable report shape before any untrusted input is inspected.
function New-UvrResult {
    return [ordered]@{
        schemaVersion = $script:SchemaVersion
        componentVersion = $script:ComponentVersion
        verifierVersion = $script:VerifierVersion
        projectRoot = $null
        artifacts = [ordered]@{
            root = $null
            sessionRoot = $null
            resultPath = $null
            resultWritten = $false
        }
        schemaProvenance = @()
        inputs = @()
        snapshotBinding = [ordered]@{ status = 'NOT_VERIFIED'; reference = $null; observations = @(); mismatches = @() }
        unityBinding = [ordered]@{ status = 'NOT_VERIFIED'; reference = $null; observations = @(); mismatches = @() }
        buildBinding = [ordered]@{ status = 'NOT_VERIFIED'; reference = $null; observations = @(); mismatches = @() }
        stages = @()
        warnings = @()
        failures = @()
        blockers = @()
        finalStatus = 'CHAIN_BLOCKED'
        evidence = @()
    }
}

$script:Result = New-UvrResult

# Appends one stable machine-readable finding to a selected result collection.
function Add-UvrFinding {
    param(
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][System.Collections.ArrayList]$Collection,
        [Parameter(Mandatory = $true)][string]$Stage,
        [Parameter(Mandatory = $true)][string]$Code,
        [Parameter(Mandatory = $true)][string]$Check,
        [Parameter()][AllowNull()][string]$Path,
        [Parameter(Mandatory = $true)][string]$Message
    )

    [void]$Collection.Add([ordered]@{
        stage = $Stage
        code = $Code
        check = $Check
        path = $Path
        message = $Message
    })
}

# Appends one ordered evidence statement without changing a verification verdict.
function Add-UvrEvidence {
    param(
        [Parameter(Mandatory = $true)][string]$Check,
        [Parameter(Mandatory = $true)][string]$Status,
        [Parameter()][AllowNull()][string]$Source,
        [Parameter(Mandatory = $true)][string]$Detail
    )

    $script:EvidenceSequence++
    [void]$script:Evidence.Add([ordered]@{
        sequence = $script:EvidenceSequence
        check = $Check
        status = $Status
        source = $Source
        detail = $Detail
    })
}

# Writes one verifier-owned UTF-8 artifact outside the source project.
function Write-UvrText {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Content
    )

    $reparsePoint = Get-UvrReparsePointOnPath -Path $Path
    if ($null -ne $reparsePoint) {
        throw "Artifact path traverses a reparse point: $reparsePoint"
    }
    [System.IO.File]::WriteAllText((Get-UvrExtendedIoPath -Path $Path), $Content, $script:Utf8NoBom)
}

# Copies already-read immutable evidence bytes into the report session.
function Write-UvrBytes {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][byte[]]$Bytes
    )

    $reparsePoint = Get-UvrReparsePointOnPath -Path $Path
    if ($null -ne $reparsePoint) {
        throw "Artifact path traverses a reparse point: $reparsePoint"
    }
    [System.IO.File]::WriteAllBytes((Get-UvrExtendedIoPath -Path $Path), $Bytes)
}

# Converts schema errors into deterministic single-line validation messages.
function ConvertTo-UvrValidationMessages {
    param([Parameter()][AllowEmptyCollection()][object[]]$Errors)

    return @($Errors | ForEach-Object { "$($_.path) [$($_.keyword)] $($_.message)" })
}

# Extracts the public mode value from one parsed stage result.
function Get-UvrResultMode {
    param(
        [Parameter(Mandatory = $true)][string]$Stage,
        [Parameter(Mandatory = $true)][object]$Result
    )

    if ($Stage -eq 'playMode') {
        return Get-UvrProperty -Object (Get-UvrProperty -Object $Result -Name 'selection') -Name 'mode'
    }
    if ($Stage -in @('scenarioTestPlayer', 'instrumentedStandalone', 'prebuiltStandalone')) {
        return Get-UvrProperty -Object (Get-UvrProperty -Object $Result -Name 'input') -Name 'mode'
    }
    return $null
}

# Preserves stage-owned warnings, failures, and blockers with their originating stage label.
function Add-UvrStageFindings {
    param(
        [Parameter(Mandatory = $true)][string]$Stage,
        [Parameter(Mandatory = $true)][object]$Result
    )

    foreach ($mapping in @(
        [pscustomobject]@{ property = 'warnings'; collection = $script:Warnings },
        [pscustomobject]@{ property = 'failures'; collection = $script:Failures },
        [pscustomobject]@{ property = 'blockers'; collection = $script:Blockers }
    )) {
        $findings = Get-UvrProperty -Object $Result -Name ([string]$mapping.property)
        foreach ($finding in @($findings)) {
            Add-UvrFinding -Collection $mapping.collection -Stage $Stage -Code ([string](Get-UvrProperty -Object $finding -Name 'code')) -Check ([string](Get-UvrProperty -Object $finding -Name 'check')) -Path (Get-UvrProperty -Object $finding -Name 'path') -Message ([string](Get-UvrProperty -Object $finding -Name 'message'))
        }
    }
}

# Locates the persisted Doctor evidence path and expected digest embedded by one source stage.
function Get-UvrDoctorReference {
    param(
        [Parameter(Mandatory = $true)][string]$Stage,
        [Parameter(Mandatory = $true)][object]$Result
    )

    $doctor = Get-UvrProperty -Object $Result -Name 'doctor'
    $path = Get-UvrProperty -Object $doctor -Name 'sourcePath'
    if ([string]::IsNullOrWhiteSpace([string]$path) -and $Stage -in @('scenarioTestPlayer', 'instrumentedStandalone')) {
        $path = Get-UvrProperty -Object (Get-UvrProperty -Object $Result -Name 'artifacts') -Name 'doctorResultPath'
    }
    return [pscustomobject][ordered]@{
        path = $path
        sha256 = Get-UvrProperty -Object $doctor -Name 'sha256'
    }
}

# Builds one source-snapshot observation from a stage result and its validated Doctor JSON.
function New-UvrSnapshotObservation {
    param(
        [Parameter(Mandatory = $true)][string]$Stage,
        [Parameter(Mandatory = $true)][object]$Result,
        [Parameter(Mandatory = $true)][object]$Doctor,
        [Parameter(Mandatory = $true)][object]$DoctorMetadata
    )

    $fingerprint = Get-UvrProperty -Object $Doctor -Name 'projectFingerprint'
    $integrity = Get-UvrProperty -Object $Result -Name 'originalProjectIntegrity'
    return [pscustomobject][ordered]@{
        stage = $Stage
        projectRoot = Get-UvrStageProjectRoot -Stage $Stage -Result $Result
        doctorProjectRoot = Get-UvrProperty -Object $Doctor -Name 'projectRoot'
        doctorPath = $DoctorMetadata.sourcePath
        doctorCopyPath = $DoctorMetadata.copyPath
        doctorSha256 = $DoctorMetadata.sha256
        treeSha256 = Get-UvrProperty -Object $fingerprint -Name 'treeSha256'
        directoryCount = Get-UvrProperty -Object $fingerprint -Name 'directoryCount'
        fileCount = Get-UvrProperty -Object $fingerprint -Name 'fileCount'
        integrityBeforeTreeSha256 = Get-UvrProperty -Object $integrity -Name 'beforeTreeSha256'
        integrityAfterTreeSha256 = Get-UvrProperty -Object $integrity -Name 'afterTreeSha256'
        integrityBeforeDirectoryCount = Get-UvrProperty -Object $integrity -Name 'beforeDirectoryCount'
        integrityAfterDirectoryCount = Get-UvrProperty -Object $integrity -Name 'afterDirectoryCount'
        integrityBeforeFileCount = Get-UvrProperty -Object $integrity -Name 'beforeFileCount'
        integrityAfterFileCount = Get-UvrProperty -Object $integrity -Name 'afterFileCount'
        git = Get-UvrGitSnapshot -Doctor $Doctor
    }
}

# Builds one exact Unity executable trust observation from a source-backed stage result.
function New-UvrUnityObservation {
    param(
        [Parameter(Mandatory = $true)][string]$Stage,
        [Parameter(Mandatory = $true)][object]$Result
    )

    $unity = Get-UvrProperty -Object $Result -Name 'unity'
    return [pscustomobject][ordered]@{
        stage = $Stage
        executablePath = Get-UvrProperty -Object $unity -Name 'executablePath'
        executableSha256 = Get-UvrProperty -Object $unity -Name 'executableSha256'
        fileVersion = Get-UvrProperty -Object $unity -Name 'fileVersion'
        productVersion = Get-UvrProperty -Object $unity -Name 'productVersion'
        detectedExecutableVersion = Get-UvrProperty -Object $unity -Name 'detectedExecutableVersion'
        signatureStatus = Get-UvrProperty -Object $unity -Name 'signatureStatus'
        signerSubject = Get-UvrProperty -Object $unity -Name 'signerSubject'
        certificateThumbprint = Get-UvrProperty -Object $unity -Name 'certificateThumbprint'
        publisherMatched = Get-UvrProperty -Object $unity -Name 'publisherMatched'
    }
}

# Removes the stage label from an observation before strict cross-stage identity comparison.
function Get-UvrUnityIdentity {
    param([Parameter(Mandatory = $true)][object]$Observation)

    return [pscustomobject][ordered]@{
        executablePath = $Observation.executablePath
        executableSha256 = $Observation.executableSha256
        fileVersion = $Observation.fileVersion
        productVersion = $Observation.productVersion
        detectedExecutableVersion = $Observation.detectedExecutableVersion
        signatureStatus = $Observation.signatureStatus
        signerSubject = $Observation.signerSubject
        certificateThumbprint = $Observation.certificateThumbprint
        publisherMatched = $Observation.publisherMatched
    }
}

$sessionReady = $false
$inputsRoot = $null
$evidenceRoot = $null
try {
    try {
        $script:Result.projectRoot = Get-UvrNormalizedPath -Path $ProjectRoot
        if (-not [System.IO.Directory]::Exists($script:Result.projectRoot)) {
            Add-UvrFinding -Collection $script:Blockers -Stage 'report' -Code 'PROJECT_ROOT_NOT_FOUND' -Check 'projectRoot' -Path $script:Result.projectRoot -Message 'The requested project root is not an existing directory.'
        }
        $projectReparse = Get-UvrReparsePointOnPath -Path $script:Result.projectRoot
        if ($null -ne $projectReparse) {
            Add-UvrFinding -Collection $script:Blockers -Stage 'report' -Code 'PROJECT_ROOT_REPARSE_POINT' -Check 'projectRoot' -Path $projectReparse -Message 'The project root path traverses a reparse point.'
        }
    } catch {
        Add-UvrFinding -Collection $script:Blockers -Stage 'report' -Code 'PROJECT_ROOT_INVALID' -Check 'projectRoot' -Path $ProjectRoot -Message $_.Exception.Message
    }

    try {
        $requestedArtifactsRoot = if ([string]::IsNullOrWhiteSpace($ArtifactsRoot)) {
            Join-Path ([System.IO.Path]::GetTempPath()) 'uvr'
        } else {
            $ArtifactsRoot
        }
        $normalizedArtifactsRoot = Get-UvrNormalizedPath -Path $requestedArtifactsRoot
        $script:Result.artifacts.root = $normalizedArtifactsRoot
        if ($null -ne $script:Result.projectRoot -and (Test-UvrPathWithin -Candidate $normalizedArtifactsRoot -Root $script:Result.projectRoot)) {
            throw 'The artifact root must remain outside the Unity project.'
        }
        $artifactReparse = Get-UvrReparsePointOnPath -Path $normalizedArtifactsRoot
        if ($null -ne $artifactReparse) {
            throw "The artifact root traverses a reparse point: $artifactReparse"
        }
        [void][System.IO.Directory]::CreateDirectory((Get-UvrExtendedIoPath -Path $normalizedArtifactsRoot))
        $sessionRoot = Join-Path $normalizedArtifactsRoot ('s-' + [guid]::NewGuid().ToString('N'))
        $inputsRoot = Join-Path $sessionRoot 'inputs'
        $evidenceRoot = Join-Path $sessionRoot 'evidence'
        [void][System.IO.Directory]::CreateDirectory((Get-UvrExtendedIoPath -Path $inputsRoot))
        [void][System.IO.Directory]::CreateDirectory((Get-UvrExtendedIoPath -Path $evidenceRoot))
        $script:Result.artifacts.sessionRoot = $sessionRoot
        $script:Result.artifacts.resultPath = Join-Path $sessionRoot 'unity-verification-report.json'
        $sessionReady = $true
        Add-UvrEvidence -Check 'artifact-boundary' -Status 'PASSED' -Source $sessionRoot -Detail 'The report session is external to the source project and traverses no reparse point.'
    } catch {
        Add-UvrFinding -Collection $script:Blockers -Stage 'report' -Code 'ARTIFACT_ROOT_REJECTED' -Check 'artifacts' -Path $ArtifactsRoot -Message $_.Exception.Message
        Add-UvrEvidence -Check 'artifact-boundary' -Status 'BLOCKED' -Source $ArtifactsRoot -Detail $_.Exception.Message
    }

    try {
        $provenance = Get-Content -LiteralPath $script:ProvenancePath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        $provenanceResults = New-Object System.Collections.ArrayList
        foreach ($record in @($provenance.schemas)) {
            $vendorPath = Join-Path $script:VendorSchemaRoot ([string]$record.fileName)
            $actualSha256 = if ([System.IO.File]::Exists($vendorPath)) { Get-UvrFileSha256 -Path $vendorPath } else { $null }
            $verified = $null -ne $actualSha256 -and $actualSha256 -ceq [string]$record.sha256
            [void]$provenanceResults.Add([ordered]@{
                role = [string]$record.role
                fileName = [string]$record.fileName
                sourceRepository = [string]$record.sourceRepository
                sourceRevision = [string]$record.sourceRevision
                sourcePath = [string]$record.sourcePath
                expectedSha256 = [string]$record.sha256
                actualSha256 = $actualSha256
                verified = $verified
            })
            if (-not $verified) {
                Add-UvrFinding -Collection $script:Blockers -Stage 'report' -Code 'SCHEMA_PROVENANCE_MISMATCH' -Check 'schemaProvenance' -Path $vendorPath -Message 'A vendored input schema does not match its pinned SHA-256 provenance.'
            }
        }
        $script:Result.schemaProvenance = @($provenanceResults.ToArray())
        Add-UvrEvidence -Check 'schema-provenance' -Status $(if (@($provenanceResults | Where-Object { -not $_.verified }).Count -eq 0) { 'PASSED' } else { 'BLOCKED' }) -Source $script:ProvenancePath -Detail 'Every vendored schema was compared with its pinned source digest.'
    } catch {
        Add-UvrFinding -Collection $script:Blockers -Stage 'report' -Code 'SCHEMA_PROVENANCE_UNAVAILABLE' -Check 'schemaProvenance' -Path $script:ProvenancePath -Message $_.Exception.Message
    }

    $inputSpecs = @(
        [pscustomobject]@{ stage = 'editMode'; path = $EditModeResultPath; schema = 'unity-editmode-verification-result-1.0.0.schema.json'; copy = '01-editmode.json' },
        [pscustomobject]@{ stage = 'playMode'; path = $PlayResultPath; schema = 'unity-play-verification-result-1.0.0.schema.json'; copy = '02-playmode.json' },
        [pscustomobject]@{ stage = 'scenarioTestPlayer'; path = $ScenarioTestPlayerResultPath; schema = 'unity-player-verification-result-1.0.0.schema.json'; copy = '03-scenario-test-player.json' },
        [pscustomobject]@{ stage = 'instrumentedStandalone'; path = $InstrumentedStandaloneResultPath; schema = 'unity-player-verification-result-1.0.0.schema.json'; copy = '04-instrumented-standalone.json' },
        [pscustomobject]@{ stage = 'prebuiltStandalone'; path = $PrebuiltStandaloneResultPath; schema = 'unity-player-verification-result-1.0.0.schema.json'; copy = '05-prebuilt-standalone.json' }
    )
    $inputRecords = New-Object System.Collections.ArrayList
    foreach ($spec in $inputSpecs) {
        $record = [ordered]@{
            stage = $spec.stage
            sourcePath = $null
            copyPath = $null
            byteLength = $null
            sha256 = $null
            schemaVersion = $null
            componentVersion = $null
            verifierVersion = $null
            mode = $null
            finalStatus = $null
            parsed = $false
            schemaAccepted = $false
            validationErrors = @()
        }
        try {
            $record.sourcePath = Get-UvrNormalizedPath -Path $spec.path
            $reparsePoint = Get-UvrReparsePointOnPath -Path $record.sourcePath
            if ($null -ne $reparsePoint) {
                throw "Input path traverses a reparse point: $reparsePoint"
            }
            if (-not [System.IO.File]::Exists($record.sourcePath)) {
                throw "Input result file was not found: $($record.sourcePath)"
            }
            $bytes = [System.IO.File]::ReadAllBytes((Get-UvrExtendedIoPath -Path $record.sourcePath))
            $record.byteLength = [long]$bytes.LongLength
            $record.sha256 = Get-UvrFileSha256 -Path $record.sourcePath
            $parsed = $script:Utf8NoBom.GetString($bytes) | ConvertFrom-Json -ErrorAction Stop
            $record.parsed = $true
            $record.schemaVersion = Get-UvrProperty -Object $parsed -Name 'schemaVersion'
            $record.componentVersion = Get-UvrProperty -Object $parsed -Name 'componentVersion'
            $record.verifierVersion = Get-UvrProperty -Object $parsed -Name 'verifierVersion'
            $record.mode = Get-UvrResultMode -Stage $spec.stage -Result $parsed
            $record.finalStatus = Get-UvrProperty -Object $parsed -Name 'finalStatus'
            $schemaPath = Join-Path $script:VendorSchemaRoot $spec.schema
            $schemaErrors = @(Invoke-JsonSchemaValidation -Instance $parsed -SchemaPath $schemaPath)
            $record.validationErrors = @(ConvertTo-UvrValidationMessages -Errors $schemaErrors)
            $record.schemaAccepted = $schemaErrors.Count -eq 0
            if (-not $record.schemaAccepted) {
                throw "Input result failed schema validation: $([string]::Join('; ', [string[]]$record.validationErrors))"
            }
            $script:InputObjects[$spec.stage] = $parsed
            if ($sessionReady) {
                $copyPath = Join-Path $inputsRoot $spec.copy
                Write-UvrBytes -Path $copyPath -Bytes $bytes
                $record.copyPath = $copyPath
            }
            Add-UvrStageFindings -Stage $spec.stage -Result $parsed
            Add-UvrEvidence -Check 'input-result' -Status 'PASSED' -Source $record.sourcePath -Detail "$($spec.stage) result parsed, matched its vendored schema, and was hashed."
        } catch {
            if ($record.parsed -and @($record.validationErrors).Count -eq 0) {
                $record.validationErrors = @($_.Exception.Message)
            }
            Add-UvrFinding -Collection $script:Blockers -Stage $spec.stage -Code 'INPUT_RESULT_REJECTED' -Check 'input' -Path $record.sourcePath -Message $_.Exception.Message
            Add-UvrEvidence -Check 'input-result' -Status 'BLOCKED' -Source $record.sourcePath -Detail $_.Exception.Message
        }
        $script:InputMetadata[$spec.stage] = [pscustomobject]$record
        [void]$inputRecords.Add([pscustomobject]$record)
    }
    $script:Result.inputs = @($inputRecords.ToArray())

    $stageResults = New-Object System.Collections.ArrayList
    foreach ($spec in $inputSpecs) {
        if ($script:InputObjects.ContainsKey($spec.stage)) {
            $assessment = Get-UvrStageAssessment -Stage $spec.stage -Result $script:InputObjects[$spec.stage]
            [void]$stageResults.Add($assessment)
            if (-not $assessment.accepted) {
                Add-UvrFinding -Collection $script:Blockers -Stage $spec.stage -Code 'STAGE_CONTRACT_NOT_ACCEPTED' -Check 'stageContract' -Path $script:InputMetadata[$spec.stage].sourcePath -Message ([string]::Join(' ', [string[]]$assessment.violations))
            }
        } else {
            [void]$stageResults.Add([pscustomobject][ordered]@{
                stage = $spec.stage
                schemaVersion = $script:InputMetadata[$spec.stage].schemaVersion
                componentVersion = $script:InputMetadata[$spec.stage].componentVersion
                verifierVersion = $script:InputMetadata[$spec.stage].verifierVersion
                mode = $script:InputMetadata[$spec.stage].mode
                finalStatus = $script:InputMetadata[$spec.stage].finalStatus
                requiredScopes = @()
                warningCount = 0
                failureCount = 0
                blockerCount = 1
                accepted = $false
                violations = @('The result was not accepted by its input schema.')
            })
        }
    }
    $script:Result.stages = @($stageResults.ToArray())

    $sourceStages = @('editMode', 'playMode', 'scenarioTestPlayer', 'instrumentedStandalone')
    foreach ($stage in $sourceStages) {
        if (-not $script:InputObjects.ContainsKey($stage)) {
            continue
        }
        $reference = Get-UvrDoctorReference -Stage $stage -Result $script:InputObjects[$stage]
        $metadata = [ordered]@{ sourcePath = $null; copyPath = $null; sha256 = $null; hashMatched = $false; schemaAccepted = $false; validationErrors = @() }
        try {
            $metadata.sourcePath = Get-UvrNormalizedPath -Path ([string]$reference.path)
            $reparsePoint = Get-UvrReparsePointOnPath -Path $metadata.sourcePath
            if ($null -ne $reparsePoint) {
                throw "Doctor path traverses a reparse point: $reparsePoint"
            }
            if (-not [System.IO.File]::Exists($metadata.sourcePath)) {
                throw "Doctor result was not found: $($metadata.sourcePath)"
            }
            $doctorBytes = [System.IO.File]::ReadAllBytes((Get-UvrExtendedIoPath -Path $metadata.sourcePath))
            $metadata.sha256 = Get-UvrFileSha256 -Path $metadata.sourcePath
            $metadata.hashMatched = $metadata.sha256 -ceq [string]$reference.sha256
            if (-not $metadata.hashMatched) {
                throw 'Doctor result SHA-256 does not match the stage result reference.'
            }
            $doctor = $script:Utf8NoBom.GetString($doctorBytes) | ConvertFrom-Json -ErrorAction Stop
            $doctorSchema = Join-Path $script:VendorSchemaRoot 'unity-project-audit-1.1.0.schema.json'
            $doctorErrors = @(Invoke-JsonSchemaValidation -Instance $doctor -SchemaPath $doctorSchema)
            $metadata.validationErrors = @(ConvertTo-UvrValidationMessages -Errors $doctorErrors)
            $metadata.schemaAccepted = $doctorErrors.Count -eq 0
            if (-not $metadata.schemaAccepted) {
                throw "Doctor result failed schema validation: $([string]::Join('; ', [string[]]$metadata.validationErrors))"
            }
            if ([string]$doctor.schemaVersion -cne '1.1.0' -or [string]$doctor.scannerVersion -cne '0.2.1') {
                throw 'Doctor result must use schema 1.1.0 and scanner 0.2.1.'
            }
            if ([string]$doctor.finalStatus -notin @('STATIC_AUDIT_COMPLETE', 'STATIC_AUDIT_COMPLETE_WITH_WARNINGS') -or @($doctor.blockedChecks).Count -ne 0 -or [string]$doctor.projectFingerprint.status -cne 'COMPUTED') {
                throw 'Doctor result is not an accepted complete static audit with a computed fingerprint.'
            }
            if ($sessionReady) {
                $doctorCopyPath = Join-Path $evidenceRoot ("doctor-$stage.json")
                Write-UvrBytes -Path $doctorCopyPath -Bytes $doctorBytes
                $metadata.copyPath = $doctorCopyPath
            }
            $script:DoctorObjects[$stage] = $doctor
            Add-UvrEvidence -Check 'doctor-evidence' -Status 'PASSED' -Source $metadata.sourcePath -Detail "$stage Doctor JSON matched its recorded hash and the pinned Doctor contract."
        } catch {
            Add-UvrFinding -Collection $script:Blockers -Stage $stage -Code 'DOCTOR_EVIDENCE_REJECTED' -Check 'doctor' -Path $metadata.sourcePath -Message $_.Exception.Message
            Add-UvrEvidence -Check 'doctor-evidence' -Status 'BLOCKED' -Source $metadata.sourcePath -Detail $_.Exception.Message
        }
        $script:DoctorMetadata[$stage] = [pscustomobject]$metadata
    }

    $snapshotObservations = New-Object System.Collections.ArrayList
    $snapshotMismatches = New-Object System.Collections.ArrayList
    foreach ($stage in $sourceStages) {
        if (-not $script:InputObjects.ContainsKey($stage) -or -not $script:DoctorObjects.ContainsKey($stage)) {
            continue
        }
        $observation = New-UvrSnapshotObservation -Stage $stage -Result $script:InputObjects[$stage] -Doctor $script:DoctorObjects[$stage] -DoctorMetadata $script:DoctorMetadata[$stage]
        [void]$snapshotObservations.Add($observation)
        if (-not (Test-UvrPathEqual -Left $observation.projectRoot -Right $observation.doctorProjectRoot)) {
            [void]$snapshotMismatches.Add("$stage result projectRoot differs from its Doctor projectRoot.")
        }
        if (-not (Test-UvrPathEqual -Left $observation.projectRoot -Right $script:Result.projectRoot)) {
            [void]$snapshotMismatches.Add("$stage projectRoot differs from the requested projectRoot.")
        }
        if (
            [string]$observation.treeSha256 -cne [string]$observation.integrityBeforeTreeSha256 -or
            [string]$observation.treeSha256 -cne [string]$observation.integrityAfterTreeSha256 -or
            [long]$observation.directoryCount -ne [long]$observation.integrityBeforeDirectoryCount -or
            [long]$observation.directoryCount -ne [long]$observation.integrityAfterDirectoryCount -or
            [long]$observation.fileCount -ne [long]$observation.integrityBeforeFileCount -or
            [long]$observation.fileCount -ne [long]$observation.integrityAfterFileCount
        ) {
            [void]$snapshotMismatches.Add("$stage Doctor fingerprint contradicts its original-integrity counts or SHA-256.")
        }
        if ($null -eq $observation.git -or -not $observation.git.gitAvailable -or -not $observation.git.worktree -or [string]$observation.git.metadataStatus -cne 'SAFE') {
            Add-UvrFinding -Collection $script:Blockers -Stage $stage -Code 'DOCTOR_GIT_EVIDENCE_UNAVAILABLE' -Check 'snapshotBinding' -Path $observation.doctorPath -Message 'The strict chain requires safe project-root Git worktree evidence.'
        } elseif (-not (Test-UvrPathEqual -Left $observation.git.topLevel -Right $script:Result.projectRoot)) {
            [void]$snapshotMismatches.Add("$stage Doctor Git topLevel differs from the requested projectRoot.")
        }
    }
    $snapshotReference = $null
    if ($snapshotObservations.Count -gt 0) {
        $snapshotReference = @($snapshotObservations | Where-Object { $_.stage -eq 'editMode' }) | Select-Object -First 1
        if ($null -eq $snapshotReference) {
            $snapshotReference = $snapshotObservations[0]
        }
        foreach ($observation in @($snapshotObservations | Where-Object { $_.stage -ne $snapshotReference.stage })) {
            if (
                [string]$observation.treeSha256 -cne [string]$snapshotReference.treeSha256 -or
                [long]$observation.directoryCount -ne [long]$snapshotReference.directoryCount -or
                [long]$observation.fileCount -ne [long]$snapshotReference.fileCount
            ) {
                [void]$snapshotMismatches.Add("$($observation.stage) copy-set fingerprint differs from $($snapshotReference.stage).")
            }
            if ((ConvertTo-UvrCanonicalJson -Value $observation.git) -cne (ConvertTo-UvrCanonicalJson -Value $snapshotReference.git)) {
                [void]$snapshotMismatches.Add("$($observation.stage) Git branch, HEAD, dirty state, or changed paths differ from $($snapshotReference.stage).")
            }
        }
    }
    $script:Result.snapshotBinding.reference = $snapshotReference
    $script:Result.snapshotBinding.observations = @($snapshotObservations.ToArray())
    $script:Result.snapshotBinding.mismatches = @($snapshotMismatches.ToArray())
    if ($snapshotMismatches.Count -gt 0) {
        $script:Result.snapshotBinding.status = 'MISMATCH'
        foreach ($message in @($snapshotMismatches)) {
            Add-UvrFinding -Collection $script:Blockers -Stage 'report' -Code 'SOURCE_SNAPSHOT_MISMATCH' -Check 'snapshotBinding' -Path $script:Result.projectRoot -Message $message
        }
    } elseif ($snapshotObservations.Count -eq $sourceStages.Count) {
        $script:Result.snapshotBinding.status = 'MATCHED'
    } else {
        $script:Result.snapshotBinding.status = 'BLOCKED'
        Add-UvrFinding -Collection $script:Blockers -Stage 'report' -Code 'SOURCE_SNAPSHOT_INCOMPLETE' -Check 'snapshotBinding' -Path $script:Result.projectRoot -Message 'Not every source-backed stage supplied accepted Doctor snapshot evidence.'
    }
    Add-UvrEvidence -Check 'snapshot-binding' -Status $script:Result.snapshotBinding.status -Source $script:Result.projectRoot -Detail 'Project root, copy-set fingerprint, counts, and complete Doctor Git state were compared across all source stages.'

    $unityObservations = New-Object System.Collections.ArrayList
    $unityMismatches = New-Object System.Collections.ArrayList
    foreach ($stage in $sourceStages) {
        if (-not $script:InputObjects.ContainsKey($stage)) {
            continue
        }
        $observation = New-UvrUnityObservation -Stage $stage -Result $script:InputObjects[$stage]
        [void]$unityObservations.Add($observation)
        if (
            [string]$observation.detectedExecutableVersion -cne $script:ExpectedUnityVersion -or
            [string]$observation.executableSha256 -notmatch '^[0-9a-f]{64}$' -or
            [string]$observation.signatureStatus -cne 'Valid' -or
            $observation.publisherMatched -ne $true -or
            [string]::IsNullOrWhiteSpace([string]$observation.signerSubject) -or
            [string]::IsNullOrWhiteSpace([string]$observation.certificateThumbprint)
        ) {
            [void]$unityMismatches.Add("$stage does not contain complete trusted Unity $($script:ExpectedUnityVersion) identity evidence.")
        }
    }
    $unityReference = $null
    if ($unityObservations.Count -gt 0) {
        $unityReference = $unityObservations[0]
        $referenceIdentity = ConvertTo-UvrCanonicalJson -Value (Get-UvrUnityIdentity -Observation $unityReference)
        foreach ($observation in @($unityObservations | Select-Object -Skip 1)) {
            if ((ConvertTo-UvrCanonicalJson -Value (Get-UvrUnityIdentity -Observation $observation)) -cne $referenceIdentity) {
                [void]$unityMismatches.Add("$($observation.stage) Unity executable identity differs from $($unityReference.stage).")
            }
        }
    }
    $script:Result.unityBinding.reference = $unityReference
    $script:Result.unityBinding.observations = @($unityObservations.ToArray())
    $script:Result.unityBinding.mismatches = @($unityMismatches.ToArray())
    if ($unityMismatches.Count -gt 0) {
        $script:Result.unityBinding.status = 'MISMATCH'
        foreach ($message in @($unityMismatches)) {
            Add-UvrFinding -Collection $script:Blockers -Stage 'report' -Code 'UNITY_IDENTITY_MISMATCH' -Check 'unityBinding' -Path $null -Message $message
        }
    } elseif ($unityObservations.Count -eq $sourceStages.Count) {
        $script:Result.unityBinding.status = 'MATCHED'
    } else {
        $script:Result.unityBinding.status = 'BLOCKED'
        Add-UvrFinding -Collection $script:Blockers -Stage 'report' -Code 'UNITY_IDENTITY_INCOMPLETE' -Check 'unityBinding' -Path $null -Message 'Not every source-backed stage supplied Unity identity evidence.'
    }
    Add-UvrEvidence -Check 'unity-binding' -Status $script:Result.unityBinding.status -Source $(if ($null -eq $unityReference) { $null } else { $unityReference.executablePath }) -Detail 'Exact Unity version, executable SHA-256, file identity, signature, signer, and certificate were compared.'

    $buildObservations = New-Object System.Collections.ArrayList
    $buildMismatches = New-Object System.Collections.ArrayList
    $buildInspectionBlocked = $false
    if ($script:InputObjects.ContainsKey('instrumentedStandalone') -and $script:InputObjects.ContainsKey('prebuiltStandalone')) {
        try {
            $instrumented = $script:InputObjects['instrumentedStandalone']
            $prebuilt = $script:InputObjects['prebuiltStandalone']
            $instrumentedReceipt = Get-UvrProperty -Object $instrumented -Name 'buildReceipt'
            $instrumentedIdentity = Get-UvrProperty -Object $instrumentedReceipt -Name 'identity'
            $prebuiltReceipt = Get-UvrProperty -Object $prebuilt -Name 'buildReceipt'
            $prebuiltIdentity = Get-UvrProperty -Object $prebuilt -Name 'prebuiltIdentity'
            $prebuiltInput = Get-UvrProperty -Object $prebuilt -Name 'input'
            $receiptPath = Get-UvrNormalizedPath -Path ([string](Get-UvrProperty -Object $instrumentedReceipt -Name 'resolvedPath'))
            $receiptReparse = Get-UvrReparsePointOnPath -Path $receiptPath
            if ($null -ne $receiptReparse -or -not [System.IO.File]::Exists($receiptPath)) {
                throw 'The instrumented build receipt is missing or traverses a reparse point.'
            }
            $receiptBytes = [System.IO.File]::ReadAllBytes((Get-UvrExtendedIoPath -Path $receiptPath))
            $actualReceiptSha256 = Get-UvrFileSha256 -Path $receiptPath
            $buildRoot = Get-UvrNormalizedPath -Path ([string](Get-UvrProperty -Object $instrumentedIdentity -Name 'buildRoot'))
            $executablePath = Get-UvrNormalizedPath -Path ([string](Get-UvrProperty -Object $instrumentedIdentity -Name 'executablePath'))
            if (-not [System.IO.File]::Exists($executablePath)) {
                throw 'The receipt-bound Standalone executable no longer exists.'
            }
            $actualExecutableSha256 = Get-UvrFileSha256 -Path $executablePath
            $actualTree = Get-UvrTreeSnapshot -Root $buildRoot
            $instrumentedObservation = [pscustomobject][ordered]@{
                stage = 'instrumentedStandalone'
                receiptPath = $receiptPath
                receiptSha256 = $actualReceiptSha256
                buildRoot = $buildRoot
                executablePath = $executablePath
                executableSha256 = $actualExecutableSha256
                buildTreeSha256 = $actualTree.treeSha256
                fileCount = $actualTree.fileCount
                directoryCount = $actualTree.directoryCount
            }
            $prebuiltObservation = [pscustomobject][ordered]@{
                stage = 'prebuiltStandalone'
                receiptPath = Get-UvrProperty -Object $prebuiltInput -Name 'buildReceiptPath'
                receiptSha256 = Get-UvrProperty -Object $prebuiltReceipt -Name 'sha256'
                buildRoot = Get-UvrProperty -Object $prebuiltInput -Name 'buildRoot'
                executablePath = Get-UvrProperty -Object $prebuiltInput -Name 'playerExecutable'
                executableSha256 = Get-UvrProperty -Object $prebuiltIdentity -Name 'executableSha256'
                buildTreeSha256 = Get-UvrProperty -Object $prebuiltIdentity -Name 'treeSha256'
                beforeTreeSha256 = Get-UvrProperty -Object $prebuiltIdentity -Name 'beforeTreeSha256'
                afterTreeSha256 = Get-UvrProperty -Object $prebuiltIdentity -Name 'afterTreeSha256'
            }
            [void]$buildObservations.Add($instrumentedObservation)
            [void]$buildObservations.Add($prebuiltObservation)
            if (
                $actualReceiptSha256 -cne [string](Get-UvrProperty -Object $instrumentedReceipt -Name 'sha256') -or
                $actualReceiptSha256 -cne [string](Get-UvrProperty -Object $prebuiltReceipt -Name 'sha256') -or
                $actualReceiptSha256 -cne [string](Get-UvrProperty -Object $instrumentedIdentity -Name 'sha256')
            ) {
                [void]$buildMismatches.Add('Instrumented and Prebuilt build receipt SHA-256 values do not match the persisted receipt bytes.')
            }
            if (-not (Test-UvrPathEqual -Left $receiptPath -Right (Get-UvrProperty -Object $prebuiltInput -Name 'buildReceiptPath'))) {
                [void]$buildMismatches.Add('Prebuilt input does not reference the exact instrumented build receipt path.')
            }
            if (-not (Test-UvrPathEqual -Left $buildRoot -Right (Get-UvrProperty -Object $prebuiltInput -Name 'buildRoot')) -or -not (Test-UvrPathEqual -Left $buildRoot -Right (Get-UvrProperty -Object $prebuiltIdentity -Name 'buildRoot'))) {
                [void]$buildMismatches.Add('Prebuilt build root does not match the instrumented receipt build root.')
            }
            if (-not (Test-UvrPathEqual -Left $executablePath -Right (Get-UvrProperty -Object $prebuiltInput -Name 'playerExecutable')) -or -not (Test-UvrPathEqual -Left $executablePath -Right (Get-UvrProperty -Object $prebuiltIdentity -Name 'executablePath'))) {
                [void]$buildMismatches.Add('Prebuilt executable path does not match the instrumented receipt executable path.')
            }
            if (
                $actualExecutableSha256 -cne [string](Get-UvrProperty -Object $instrumentedIdentity -Name 'executableSha256') -or
                $actualExecutableSha256 -cne [string](Get-UvrProperty -Object $prebuiltIdentity -Name 'executableSha256')
            ) {
                [void]$buildMismatches.Add('Prebuilt executable SHA-256 does not match the current receipt-bound executable bytes.')
            }
            if (
                $actualTree.treeSha256 -cne [string](Get-UvrProperty -Object $instrumentedIdentity -Name 'buildTreeSha256') -or
                $actualTree.treeSha256 -cne [string](Get-UvrProperty -Object $prebuiltIdentity -Name 'treeSha256') -or
                $actualTree.treeSha256 -cne [string](Get-UvrProperty -Object $prebuiltIdentity -Name 'beforeTreeSha256') -or
                $actualTree.treeSha256 -cne [string](Get-UvrProperty -Object $prebuiltIdentity -Name 'afterTreeSha256')
            ) {
                [void]$buildMismatches.Add('Prebuilt full-tree identity does not match the instrumented build receipt and current build bytes.')
            }
            if ([string](Get-UvrProperty -Object $instrumentedIdentity -Name 'scriptingBackend') -cne 'Mono') {
                [void]$buildMismatches.Add('The instrumented build receipt is not bound to the required Mono backend.')
            }
            if ($sessionReady) {
                $receiptCopyPath = Join-Path $evidenceRoot 'instrumented-build-receipt.json'
                Write-UvrBytes -Path $receiptCopyPath -Bytes $receiptBytes
            }
        } catch {
            $buildInspectionBlocked = $true
            Add-UvrFinding -Collection $script:Blockers -Stage 'report' -Code 'BUILD_BINDING_UNAVAILABLE' -Check 'buildBinding' -Path $null -Message $_.Exception.Message
        }
    } else {
        $buildInspectionBlocked = $true
        Add-UvrFinding -Collection $script:Blockers -Stage 'report' -Code 'BUILD_BINDING_INCOMPLETE' -Check 'buildBinding' -Path $null -Message 'Instrumented and Prebuilt result JSON are both required for build binding.'
    }
    $script:Result.buildBinding.reference = if ($buildObservations.Count -gt 0) { $buildObservations[0] } else { $null }
    $script:Result.buildBinding.observations = @($buildObservations.ToArray())
    $script:Result.buildBinding.mismatches = @($buildMismatches.ToArray())
    if ($buildMismatches.Count -gt 0) {
        $script:Result.buildBinding.status = 'MISMATCH'
        foreach ($message in @($buildMismatches)) {
            Add-UvrFinding -Collection $script:Blockers -Stage 'report' -Code 'BUILD_IDENTITY_MISMATCH' -Check 'buildBinding' -Path $null -Message $message
        }
    } elseif ($buildInspectionBlocked) {
        $script:Result.buildBinding.status = 'BLOCKED'
    } elseif ($buildObservations.Count -eq 2) {
        $script:Result.buildBinding.status = 'MATCHED'
    } else {
        $script:Result.buildBinding.status = 'BLOCKED'
    }
    Add-UvrEvidence -Check 'build-binding' -Status $script:Result.buildBinding.status -Source $(if ($null -eq $script:Result.buildBinding.reference) { $null } else { $script:Result.buildBinding.reference.buildRoot }) -Detail 'Instrumented receipt, full build tree, and executable bytes were rebound to the Prebuilt result.'

    $originalProjectChanged = $false
    $concreteFailure = $false
    foreach ($stage in $inputSpecs.stage) {
        if (-not $script:InputObjects.ContainsKey($stage)) {
            continue
        }
        $stageObject = $script:InputObjects[$stage]
        $stageFinal = [string](Get-UvrProperty -Object $stageObject -Name 'finalStatus')
        if ($stageFinal -ceq 'ORIGINAL_PROJECT_CHANGED' -or [string](Get-UvrProperty -Object (Get-UvrProperty -Object $stageObject -Name 'originalProjectIntegrity') -Name 'status') -ceq 'CHANGED' -or [string](Get-UvrProperty -Object (Get-UvrProperty -Object $stageObject -Name 'gitMetadataIntegrity') -Name 'status') -ceq 'CHANGED') {
            $originalProjectChanged = $true
        }
        if ($stageFinal -in @('EDITMODE_FAILED', 'PLAY_FAILED', 'PLAYER_FAILED')) {
            $concreteFailure = $true
        }
    }
    $snapshotMismatch = $script:Result.snapshotBinding.status -eq 'MISMATCH' -or $script:Result.unityBinding.status -eq 'MISMATCH' -or $script:Result.buildBinding.status -eq 'MISMATCH'
    $completeSuccess = @($stageResults | Where-Object { -not $_.accepted }).Count -eq 0 -and $script:Result.snapshotBinding.status -eq 'MATCHED' -and $script:Result.unityBinding.status -eq 'MATCHED' -and $script:Result.buildBinding.status -eq 'MATCHED'
    $blocked = $script:Blockers.Count -gt 0
    $script:Result.finalStatus = Get-UvrFinalStatus -OriginalProjectChanged $originalProjectChanged -SnapshotMismatch $snapshotMismatch -ConcreteFailure $concreteFailure -Blocked $blocked -CompleteSuccess $completeSuccess
} catch {
    [Console]::Error.WriteLine("Unity Verification Report internal error: $($_.Exception.Message)`n$($_.ScriptStackTrace)")
    Add-UvrFinding -Collection $script:Blockers -Stage 'report' -Code 'REPORT_INTERNAL_ERROR' -Check 'report' -Path $null -Message $_.Exception.Message
    Add-UvrEvidence -Check 'report' -Status 'BLOCKED' -Source $null -Detail $_.Exception.Message
    $script:Result.finalStatus = 'CHAIN_BLOCKED'
} finally {
    $script:Result.warnings = @($script:Warnings.ToArray())
    $script:Result.failures = @($script:Failures.ToArray())
    $script:Result.blockers = @($script:Blockers.ToArray())
    $script:Result.evidence = @($script:Evidence.ToArray())

    if ($sessionReady) {
        $script:Result.artifacts.resultWritten = $true
    }
    $schemaErrors = @(Invoke-JsonSchemaValidation -Instance ([pscustomobject]$script:Result) -SchemaPath $script:ResultSchemaPath)
    if ($schemaErrors.Count -gt 0) {
        $script:Result.artifacts.resultWritten = $false
        $script:Result.finalStatus = 'CHAIN_BLOCKED'
        foreach ($message in @(ConvertTo-UvrValidationMessages -Errors $schemaErrors)) {
            Add-UvrFinding -Collection $script:Blockers -Stage 'report' -Code 'REPORT_SCHEMA_INVALID' -Check 'resultSchema' -Path $script:ResultSchemaPath -Message $message
        }
        $script:Result.blockers = @($script:Blockers.ToArray())
    }

    $json = if ($Pretty) { ConvertTo-Json -InputObject ([pscustomobject]$script:Result) -Depth 100 } else { ConvertTo-Json -InputObject ([pscustomobject]$script:Result) -Depth 100 -Compress }
    if ($sessionReady -and $schemaErrors.Count -eq 0) {
        try {
            Write-UvrText -Path $script:Result.artifacts.resultPath -Content $json
        } catch {
            [Console]::Error.WriteLine("Unity Verification Report could not persist its result artifact: $($_.Exception.Message)")
            $script:Result.artifacts.resultWritten = $false
            Add-UvrFinding -Collection $script:Blockers -Stage 'report' -Code 'RESULT_ARTIFACT_WRITE_FAILED' -Check 'artifacts' -Path $script:Result.artifacts.resultPath -Message $_.Exception.Message
            Add-UvrEvidence -Check 'result-artifact' -Status 'BLOCKED' -Source $script:Result.artifacts.resultPath -Detail $_.Exception.Message
            $script:Result.blockers = @($script:Blockers.ToArray())
            $script:Result.evidence = @($script:Evidence.ToArray())
            if ($script:Result.finalStatus -ceq 'CHAIN_VERIFIED') {
                $script:Result.finalStatus = 'CHAIN_BLOCKED'
            }
            $json = if ($Pretty) { ConvertTo-Json -InputObject ([pscustomobject]$script:Result) -Depth 100 } else { ConvertTo-Json -InputObject ([pscustomobject]$script:Result) -Depth 100 -Compress }
        }
    }
    foreach ($blocker in @($script:Result.blockers)) {
        [Console]::Error.WriteLine("[$($blocker.code)] $($blocker.message)")
    }
    [Console]::Out.Write($json)
}
