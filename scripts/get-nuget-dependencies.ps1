#Requires -Version 7.0

param(
    [Parameter(Mandatory = $true)]
    [string]$ProjectPath
)

$ErrorActionPreference = 'Stop'

# Validate project directory
if (-not (Test-Path -LiteralPath $ProjectPath -PathType Container)) {
    throw "Project directory not found: $ProjectPath"
}

$projectRoot = (Resolve-Path -LiteralPath $ProjectPath).Path

$excludedPattern = '[\\/](bin|obj|\.git|\.vs|node_modules|dist|coverage)[\\/]'

Write-Host "Starting NuGet dependency inventory"
Write-Host "Project root: $projectRoot"

# Discover all .NET projects independently of solution membership
Write-Host "Discovery mode: Repository-wide project inventory"

$discoveredProjects = @(
    Get-ChildItem `
        -LiteralPath $projectRoot `
        -Filter '*.csproj' `
        -Recurse `
        -File |
        Where-Object {
            $_.FullName -notmatch $excludedPattern
        }
)

# Store unique project paths
$projectPaths = [System.Collections.Generic.HashSet[string]]::new(
    [System.StringComparer]::OrdinalIgnoreCase
)

foreach ($project in $discoveredProjects) {

    [void]$projectPaths.Add($project.FullName)
}

# Prevent an empty project inventory
if ($projectPaths.Count -eq 0) {

    throw "No valid .NET projects found: $projectRoot"
}

Write-Host "Total unique projects: $($projectPaths.Count)"

# Store dependency inventory
$dependencies = [System.Collections.Generic.List[object]]::new()

# Prevent duplicate dependency occurrences
$dependencyKeys = [System.Collections.Generic.HashSet[string]]::new(
    [System.StringComparer]::OrdinalIgnoreCase
)

foreach ($projectFile in ($projectPaths | Sort-Object)) {

    $relativeProjectPath = [System.IO.Path]::GetRelativePath(
        $projectRoot,
        $projectFile
    ).Replace('\', '/')

    Write-Host "Scanning project: $relativeProjectPath"

    # Execute native NuGet dependency listing
    Push-Location (Split-Path -Parent $projectFile)

    try {
        $nugetOutput = @(
            & dotnet list $projectFile package `
                --include-transitive `
                --format json `
                --output-version 1
        )

        $nugetExitCode = $LASTEXITCODE
    }
    finally {
        Pop-Location
    }

    if ($nugetExitCode -ne 0) {
        throw "NuGet inventory failed for $relativeProjectPath. Exit code: $nugetExitCode"
    }

    # Parse native JSON output
    $nugetText = $nugetOutput -join "`n"

    if ([string]::IsNullOrWhiteSpace($nugetText)) {
        throw "NuGet returned empty output: $relativeProjectPath"
    }

    try {
        $nugetReport = $nugetText |
            ConvertFrom-Json -AsHashtable -ErrorAction Stop
    }
    catch {
        throw "Unable to parse NuGet JSON for $relativeProjectPath. $($_.Exception.Message)"
    }

    # Validate JSON schema
    if ($nugetReport.version -ne 1) {
        throw "Unsupported NuGet JSON schema version: $($nugetReport.version)"
    }

    if (
        -not $nugetReport.Contains('projects') -or
        @($nugetReport.projects).Count -eq 0
    ) {
        throw "NuGet report contains no projects: $relativeProjectPath"
    }

    foreach ($nugetProject in @($nugetReport.projects)) {

        if ($null -eq $nugetProject) {
            throw "Invalid project entry: $relativeProjectPath"
        }

        if (
            -not $nugetProject.Contains('frameworks') -or
            @($nugetProject.frameworks).Count -eq 0
        ) {
            throw "No framework information: $relativeProjectPath"
        }

        foreach ($framework in @($nugetProject.frameworks)) {

            $frameworkName = [string]$framework.framework

            if ([string]::IsNullOrWhiteSpace($frameworkName)) {
                throw "Missing target framework: $relativeProjectPath"
            }

            Write-Host "Target framework: $frameworkName"

            # Classify direct and transitive dependencies
            $packageGroups = @(
                @{
                    dependencyType = 'Direct'
                    packages = @($framework.topLevelPackages)
                }
                @{
                    dependencyType = 'Transitive'
                    packages = @($framework.transitivePackages)
                }
            )

            foreach ($packageGroup in $packageGroups) {

                foreach ($package in $packageGroup.packages) {

                    if ($null -eq $package) {
                        continue
                    }

                    $packageName = [string]$package.id
                    $resolvedVersion = [string]$package.resolvedVersion

                    if ([string]::IsNullOrWhiteSpace($packageName)) {
                        throw "Package name is missing: $relativeProjectPath"
                    }

                    if ([string]::IsNullOrWhiteSpace($resolvedVersion)) {
                        throw "Resolved version is missing for $packageName"
                    }

                    # Requested version is normally available
                    # for direct package references
                    $requestedVersion = $null

                    if (
                        -not [string]::IsNullOrWhiteSpace(
                            [string]$package.requestedVersion
                        )
                    ) {
                        $requestedVersion = [string]$package.requestedVersion
                    }

                    $dependencyType = $packageGroup.dependencyType

                    # Identify unique dependency occurrence
                    $dependencyKey = @(
                        $relativeProjectPath
                        $frameworkName
                        $packageName
                        $resolvedVersion
                        $dependencyType
                    ) -join '|'

                    if (-not $dependencyKeys.Add($dependencyKey)) {
                        Write-Warning "Duplicate dependency skipped: $dependencyKey"
                        continue
                    }

                    # Standardized dependency record
                    $dependency = [PSCustomObject][ordered]@{
                        package          = $packageName
                        ecosystem        = 'NuGet'
                        requestedVersion = $requestedVersion
                        resolvedVersion  = $resolvedVersion
                        dependencyType   = $dependencyType
                        dependencyScope  = 'Unknown'
                        projectFile      = $relativeProjectPath
                        framework        = $frameworkName
                        packagePath      = $null
                        isOptional       = $null
                        isPeer           = $null
                    }

                    $dependencies.Add($dependency)
                }
            }
        }
    }
}

Write-Host ""
Write-Host "NuGet dependency inventory completed."
Write-Host "Projects scanned: $($projectPaths.Count)"
Write-Host "Dependencies detected: $($dependencies.Count)"

# Return standardized dependency records
$dependencies.ToArray()
