#Requires -Version 7.0

param(
    [Parameter(Mandatory = $true)]
    [string]$ProjectPath,

    [Parameter(Mandatory = $false)]
    [ValidateSet(
        'backend',
        'frontend',
        'dotnet',
        'vue',
        'mixed',
        'auto'
    )]
    [string]$ProjectType = 'auto',

    [Parameter(Mandatory = $true)]
    [string]$OutputPath,

    [Parameter(Mandatory = $false)]
    [string]$RepositoryName
)

$ErrorActionPreference = 'Stop'

# Resolve and validate output destination
$outputFullPath = [System.IO.Path]::GetFullPath(
    $OutputPath,
    (Get-Location).ProviderPath
)

if ([System.IO.Path]::GetExtension($outputFullPath) -ine '.json') {
    throw "Output path must be a JSON file: $outputFullPath"
}

$outputDirectory = Split-Path -Parent $outputFullPath

if (
    (Test-Path -LiteralPath $outputDirectory) -and
    -not (Test-Path -LiteralPath $outputDirectory -PathType Container)
) {
    throw "Invalid output directory: $outputDirectory"
}

# Safely invalidate previous dependency inventory report
if (Test-Path -LiteralPath $outputFullPath) {

    if (-not (Test-Path -LiteralPath $outputFullPath -PathType Leaf)) {
        throw "Output path is not a file: $outputFullPath"
    }

    $existingFile = Get-Item `
        -LiteralPath $outputFullPath `
        -Force

    if (
        $existingFile.Attributes -band
        [System.IO.FileAttributes]::ReparsePoint
    ) {
        throw "Output file must not be a symbolic link or reparse point: $outputFullPath"
    }

    try {

        $existingReport = Get-Content `
            -LiteralPath $outputFullPath `
            -Raw |
            ConvertFrom-Json -AsHashtable -ErrorAction Stop
    }
    catch {

        throw "Existing output is not a recognized dependency inventory report. File preserved: $outputFullPath"
    }

    $isRecognizedReport = (
        $existingReport -is [System.Collections.IDictionary] -and
        $existingReport.reportName -ceq 'Technology Dependency Inventory Report' -and
        $existingReport.schemaVersion -eq 1 -and
        -not [string]::IsNullOrWhiteSpace(
            [string]$existingReport.generatedAt
        ) -and
        $existingReport.repositories -is [System.Array] -and
        $existingReport.repositories.Count -eq 1
    )

    if (-not $isRecognizedReport) {

        throw "Existing output is not a recognized dependency inventory report. File preserved: $outputFullPath"
    }

    $existingRepository = $existingReport.repositories[0]

    $isRecognizedRepository = (
        $existingRepository -is [System.Collections.IDictionary] -and
        $existingRepository.status -in @(
            'Completed',
            'NoDependencies'
        ) -and
        $existingRepository.summary -is [System.Collections.IDictionary] -and
        $existingRepository.summary.Contains('totalDependencies') -and
        $existingRepository.dependencies -is [System.Array] -and
        $existingRepository.dependencies.Count -eq
            $existingRepository.summary.totalDependencies
    )

    if (-not $isRecognizedRepository) {

        throw "Existing output has an invalid inventory structure. File preserved: $outputFullPath"
    }

    Remove-Item `
        -LiteralPath $outputFullPath `
        -Force `
        -ErrorAction Stop

    if (Test-Path -LiteralPath $outputFullPath) {
        throw "Unable to invalidate previous dependency report: $outputFullPath"
    }

    Write-Host "Previous dependency inventory report invalidated."
}

# Validate project directory
if (-not (Test-Path -LiteralPath $ProjectPath -PathType Container)) {
    throw "Project directory not found: $ProjectPath"
}

$projectRoot = (Resolve-Path -LiteralPath $ProjectPath).Path


$excludedPattern = '[\\/](bin|obj|\.git|\.vs|node_modules|dist|coverage)[\\/]'

Write-Host ""
Write-Host "=========================================="
Write-Host "Technology Governance Dependency Inventory"
Write-Host "=========================================="
Write-Host "Project root: $projectRoot"
Write-Host "Requested project type: $ProjectType"

# Resolve required scanner scripts
$nugetScanner = Join-Path $PSScriptRoot 'get-nuget-dependencies.ps1'
$npmScanner = Join-Path $PSScriptRoot 'get-npm-dependencies.ps1'
$summaryScript = Join-Path $PSScriptRoot 'get-dependency-summary.ps1'

foreach ($script in @(
    $nugetScanner
    $npmScanner
    $summaryScript
)) {
    if (-not (Test-Path -LiteralPath $script -PathType Leaf)) {
        throw "Required script not found: $script"
    }
}

# Resolve repository name
if ([string]::IsNullOrWhiteSpace($RepositoryName)) {
    $RepositoryName = Split-Path -Leaf $projectRoot
}

# Discover supported project manifests
$dotnetProjects = @(
    Get-ChildItem `
        -LiteralPath $projectRoot `
        -Filter '*.csproj' `
        -Recurse `
        -File |
        Where-Object {
            $_.FullName -notmatch $excludedPattern
        }
)

$npmProjects = @(
    Get-ChildItem `
        -LiteralPath $projectRoot `
        -Filter 'package.json' `
        -Recurse `
        -File |
        Where-Object {
            $_.FullName -notmatch $excludedPattern
        }
)

$hasDotnet = $dotnetProjects.Count -gt 0
$hasNpm = $npmProjects.Count -gt 0

Write-Host ".NET projects discovered: $($dotnetProjects.Count)"
Write-Host "npm projects discovered: $($npmProjects.Count)"

# Normalize project type
$effectiveProjectType = switch ($ProjectType) {

    'dotnet' {
        'backend'
    }

    'vue' {
        'frontend'
    }

    'auto' {

        if ($hasDotnet -and $hasNpm) {
            'mixed'
        }
        elseif ($hasDotnet) {
            'backend'
        }
        elseif ($hasNpm) {
            'frontend'
        }
        else {
            throw "No supported dependency manifests found."
        }
    }

    default {
        $ProjectType
    }
}

Write-Host "Effective project type: $effectiveProjectType"

# Validate selected ecosystems
$scanNuget = $effectiveProjectType -in @(
    'backend'
    'mixed'
)

$scanNpm = $effectiveProjectType -in @(
    'frontend'
    'mixed'
)

if ($scanNuget -and -not $hasDotnet) {
    throw "No .NET projects found for selected project type."
}

if ($scanNpm -and -not $hasNpm) {
    throw "No npm projects found for selected project type."
}

# Retrieve Git metadata when available
$gitBranch = $null
$gitCommit = $null

if (Get-Command git -ErrorAction SilentlyContinue) {

    $insideGit = & git -C $projectRoot `
        rev-parse --is-inside-work-tree 2>$null

    if (
        $LASTEXITCODE -eq 0 -and
        $insideGit -eq 'true'
    ) {

        $branchOutput = & git -C $projectRoot `
            branch --show-current 2>$null

        if (
            $LASTEXITCODE -eq 0 -and
            -not [string]::IsNullOrWhiteSpace(
                [string]$branchOutput
            )
        ) {
            $gitBranch = [string]$branchOutput
        }

        $commitOutput = & git -C $projectRoot `
            rev-parse HEAD 2>$null

        if ($LASTEXITCODE -eq 0) {
            $gitCommit = [string]$commitOutput
        }
    }
}

# GitHub Actions may use detached HEAD
if (
    $env:GITHUB_ACTIONS -eq 'true' -and
    $env:GITHUB_REF_NAME -and
    $env:GITHUB_SHA -eq $gitCommit
) {
    $gitBranch = $env:GITHUB_REF_NAME
}

# Initialize dependency collections
$nugetDependencies = @()
$npmDependencies = @()

$scannedEcosystems = [System.Collections.Generic.List[string]]::new()

$projectInventory = [System.Collections.Generic.List[object]]::new()

# Execute NuGet scanner
if ($scanNuget) {

    Write-Host ""
    Write-Host "===== NUGET INVENTORY ====="

    $nugetDependencies = @(
        & $nugetScanner -ProjectPath $projectRoot
    )

    $scannedEcosystems.Add('NuGet')

    foreach ($project in $dotnetProjects) {

        $relativePath = [System.IO.Path]::GetRelativePath(
            $projectRoot,
            $project.FullName
        ).Replace('\', '/')

        $projectInventory.Add(
            [PSCustomObject]@{
                ecosystem   = 'NuGet'
                projectFile = $relativePath
            }
        )
    }
}

# Execute npm scanner
if ($scanNpm) {

    Write-Host ""
    Write-Host "===== NPM INVENTORY ====="

    $npmDependencies = @(
        & $npmScanner -ProjectPath $projectRoot
    )

    $scannedEcosystems.Add('npm')

    foreach ($project in $npmProjects) {

        $relativePath = [System.IO.Path]::GetRelativePath(
            $projectRoot,
            $project.FullName
        ).Replace('\', '/')

        $projectInventory.Add(
            [PSCustomObject]@{
                ecosystem   = 'npm'
                projectFile = $relativePath
            }
        )
    }
}

# Combine standardized dependency records
$allDependencies = @(
    $nugetDependencies + $npmDependencies
)

Write-Host ""
Write-Host "===== DEPENDENCY SUMMARY ====="

$summary = & $summaryScript `
    -Dependencies $allDependencies

# Validate inventory consistency
if (
    $summary.totalDependencies -ne
    $allDependencies.Count
) {
    throw "Dependency summary count mismatch."
}

if (
    $summary.nuget -ne
    $nugetDependencies.Count
) {
    throw "NuGet dependency count mismatch."
}

if (
    $summary.npm -ne
    $npmDependencies.Count
) {
    throw "npm dependency count mismatch."
}

# Preserve projects with zero dependencies separately
$projectsScanned = @(
    $projectInventory.ToArray() |
        Sort-Object ecosystem, projectFile
)

# Determine inventory status
$inventoryStatus = if ($allDependencies.Count -eq 0) {
    'NoDependencies'
}
else {
    'Completed'
}

# Build repository inventory
$repositoryInventory = [ordered]@{
    repositoryName       = $RepositoryName
    requestedProjectType = $ProjectType
    projectType          = $effectiveProjectType
    branch               = $gitBranch
    commitSha            = $gitCommit
    status               = $inventoryStatus
    ecosystems           = @(
        $scannedEcosystems.ToArray()
    )
    totalProjectsScanned = $projectsScanned.Count
    projects             = $projectsScanned
    summary              = $summary
    dependencies         = @($allDependencies)
}

# Build standardized report
$report = [ordered]@{
    reportName    = 'Technology Dependency Inventory Report'
    schemaVersion = 1
    generatedAt   = [DateTime]::UtcNow.ToString('o')
    repositories  = @(
        $repositoryInventory
    )
}

# Serialize complete report
$reportJson = ConvertTo-Json `
    -InputObject $report `
    -Depth 30

# Validate serialized JSON before saving
$validatedReport = $reportJson |
    ConvertFrom-Json -AsHashtable -ErrorAction Stop

if (
    $validatedReport.repositories[0].dependencies.Count -ne
    $allDependencies.Count
) {
    throw "Serialized dependency count mismatch."
}


# Create report output directory
if (-not (Test-Path -LiteralPath $outputDirectory)) {
    [System.IO.Directory]::CreateDirectory($outputDirectory) | Out-Null
}

if (-not (Test-Path -LiteralPath $outputDirectory -PathType Container)) {
    throw "Invalid output directory: $outputDirectory"
}

# Generate temporary report path in the same directory
$temporaryFileName = ".dependency-inventory-$([Guid]::NewGuid().ToString('N')).tmp"

$temporaryReportPath = Join-Path -Path $outputDirectory -ChildPath $temporaryFileName

# Write, validate and atomically publish report
try {

    $writeParameters = @{
        LiteralPath = $temporaryReportPath
        Value       = $reportJson
        Encoding    = 'utf8NoBOM'
        ErrorAction = 'Stop'
    }

    Set-Content @writeParameters

    # Validate the actual report written to disk
    $persistedReport = Get-Content -LiteralPath $temporaryReportPath -Raw |
        ConvertFrom-Json -AsHashtable -ErrorAction Stop

    if (
        $persistedReport.reportName -cne 'Technology Dependency Inventory Report' -or
        $persistedReport.schemaVersion -ne 1 -or
        $persistedReport.repositories.Count -ne 1
    ) {
        throw "Temporary dependency report structure validation failed."
    }

    $persistedRepository = $persistedReport.repositories[0]

    if (
        $persistedRepository.status -ne $inventoryStatus -or
        $persistedRepository.totalProjectsScanned -ne $projectsScanned.Count -or
        $persistedRepository.dependencies.Count -ne $allDependencies.Count -or
        $persistedRepository.summary.totalDependencies -ne $allDependencies.Count
    ) {
        throw "Temporary dependency report consistency validation failed."
    }

    # Do not overwrite an unexpected output file
    if (Test-Path -LiteralPath $outputFullPath) {
        throw "Output file appeared during scanning. Publishing aborted: $outputFullPath"
    }

    # Publish using a same-directory file move
    [System.IO.File]::Move(
        $temporaryReportPath,
        $outputFullPath
    )
}
finally {

    # Clean temporary output if publishing failed
    if (Test-Path -LiteralPath $temporaryReportPath) {

        $cleanupParameters = @{
            LiteralPath = $temporaryReportPath
            Force       = $true
            ErrorAction = 'Stop'
        }

        Remove-Item @cleanupParameters
    }
}
# Display execution summary
Write-Host ""
Write-Host "=========================================="
Write-Host "Dependency inventory completed"
Write-Host "=========================================="
Write-Host "Repository: $RepositoryName"
Write-Host "Project type: $effectiveProjectType"
Write-Host "Branch: $gitBranch"
Write-Host "Commit: $gitCommit"
Write-Host "Status: $inventoryStatus"
Write-Host "Projects scanned: $($projectsScanned.Count)"
Write-Host "NuGet dependencies: $($summary.nuget)"
Write-Host "npm dependencies: $($summary.npm)"
Write-Host "Total dependencies: $($summary.totalDependencies)"
Write-Host "Direct dependencies: $($summary.direct)"
Write-Host "Transitive dependencies: $($summary.transitive)"
Write-Host "Unique packages: $($summary.uniquePackages)"
Write-Host "Report saved: $outputFullPath"
