#Requires -Version 7.0

param(
    [Parameter(Mandatory = $true)]
    [AllowEmptyCollection()]
    [object[]]$Dependencies
)

$ErrorActionPreference = 'Stop'

# Initialize counters
$summary = [ordered]@{
    totalDependencies           = $Dependencies.Count
    direct                      = 0
    transitive                  = 0
    unknownDependencyType       = 0
    uniquePackages              = 0
    uniquePackageVersions       = 0
    duplicateOccurrences        = 0
    production                  = 0
    development                 = 0
    mixed                       = 0
    unknownScope                = 0
    optional                    = 0
    peer                        = 0
    unknownOptional             = 0
    unknownPeer                 = 0
    requestedVersionAvailable   = 0
    requestedVersionUnavailable = 0
    totalProjects               = 0
    nuget                       = 0
    npm                         = 0
}

# Track unique package identities
$uniquePackages = [System.Collections.Generic.HashSet[string]]::new(
    [System.StringComparer]::Ordinal
)

# Track unique package versions
$uniquePackageVersions = [System.Collections.Generic.HashSet[string]]::new(
    [System.StringComparer]::Ordinal
)

# Track unique projects
$uniqueProjects = [System.Collections.Generic.HashSet[string]]::new(
    [System.StringComparer]::Ordinal
)

foreach ($dependency in $Dependencies) {

    # Validate dependency record
    if ($null -eq $dependency) {
        throw "Dependency record cannot be null."
    }

    $package = ([string]$dependency.package).Trim()
    $ecosystem = ([string]$dependency.ecosystem).Trim()
    $resolvedVersion = ([string]$dependency.resolvedVersion).Trim()
    $projectFile = ([string]$dependency.projectFile).Trim()

    if ([string]::IsNullOrWhiteSpace($package)) {
        throw "Dependency package name is missing."
    }

    if ([string]::IsNullOrWhiteSpace($ecosystem)) {
        throw "Dependency ecosystem is missing: $package"
    }

    if ([string]::IsNullOrWhiteSpace($resolvedVersion)) {
        throw "Resolved version is missing: $package"
    }

    if ([string]::IsNullOrWhiteSpace($projectFile)) {
        throw "Project file is missing: $package"
    }

    # Normalize ecosystem and package identity
    $ecosystemKey = $ecosystem.ToLowerInvariant()

    switch ($ecosystemKey) {

        'nuget' {
            $summary.nuget++

            # NuGet package IDs are case-insensitive
            $packageKey = $package.ToLowerInvariant()
        }

        'npm' {
            $summary.npm++

            # Preserve npm package identity
            $packageKey = $package
        }

        default {
            throw "Unsupported dependency ecosystem: $ecosystem"
        }
    }

    # Register unique package identity
    $packageIdentity = ConvertTo-Json -InputObject @(
        $ecosystemKey
        $packageKey
    ) -Compress

    [void]$uniquePackages.Add($packageIdentity)

    # Register unique package version
    $versionIdentity = ConvertTo-Json -InputObject @(
        $ecosystemKey
        $packageKey
        $resolvedVersion
    ) -Compress

    [void]$uniquePackageVersions.Add($versionIdentity)

    # Normalize project path separators
    $normalizedProjectFile = $projectFile.Replace('\', '/')

    $projectIdentity = ConvertTo-Json -InputObject @(
        $ecosystemKey
        $normalizedProjectFile
    ) -Compress

    [void]$uniqueProjects.Add($projectIdentity)

    # Count dependency types
    $dependencyType = (
        [string]$dependency.dependencyType
    ).Trim().ToLowerInvariant()

    switch ($dependencyType) {

        'direct' {
            $summary.direct++
        }

        'transitive' {
            $summary.transitive++
        }

        default {
            $summary.unknownDependencyType++
        }
    }

    # Count dependency scopes
    $dependencyScope = (
        [string]$dependency.dependencyScope
    ).Trim().ToLowerInvariant()

    switch ($dependencyScope) {

        'production' {
            $summary.production++
        }

        'development' {
            $summary.development++
        }

        'mixed' {
            $summary.mixed++
        }

        default {
            $summary.unknownScope++
        }
    }

    # Preserve unavailable optional metadata
    if ($null -eq $dependency.isOptional) {
        $summary.unknownOptional++
    }
    elseif ($dependency.isOptional -isnot [bool]) {
        throw "Invalid optional metadata: $package"
    }
    elseif ($dependency.isOptional) {
        $summary.optional++
    }

    # Preserve unavailable peer metadata
    if ($null -eq $dependency.isPeer) {
        $summary.unknownPeer++
    }
    elseif ($dependency.isPeer -isnot [bool]) {
        throw "Invalid peer metadata: $package"
    }
    elseif ($dependency.isPeer) {
        $summary.peer++
    }

    # Count requested version availability
    if (
        [string]::IsNullOrWhiteSpace(
            [string]$dependency.requestedVersion
        )
    ) {
        $summary.requestedVersionUnavailable++
    }
    else {
        $summary.requestedVersionAvailable++
    }
}

# Finalize unique identity counters
$summary.uniquePackages = $uniquePackages.Count

$summary.uniquePackageVersions = (
    $uniquePackageVersions.Count
)

$summary.totalProjects = $uniqueProjects.Count

# Count repeated package-version occurrences
$summary.duplicateOccurrences = (
    $summary.totalDependencies -
    $summary.uniquePackageVersions
)

# Validate dependency type consistency
$typeTotal = (
    $summary.direct +
    $summary.transitive +
    $summary.unknownDependencyType
)

if ($typeTotal -ne $summary.totalDependencies) {
    throw "Dependency type count mismatch."
}

# Validate dependency scope consistency
$scopeTotal = (
    $summary.production +
    $summary.development +
    $summary.mixed +
    $summary.unknownScope
)

if ($scopeTotal -ne $summary.totalDependencies) {
    throw "Dependency scope count mismatch."
}

# Validate ecosystem consistency
$ecosystemTotal = (
    $summary.nuget +
    $summary.npm
)

if ($ecosystemTotal -ne $summary.totalDependencies) {
    throw "Dependency ecosystem count mismatch."
}

# Validate requested version consistency
$requestedVersionTotal = (
    $summary.requestedVersionAvailable +
    $summary.requestedVersionUnavailable
)

if (
    $requestedVersionTotal -ne
    $summary.totalDependencies
) {
    throw "Requested version count mismatch."
}

# Validate optional metadata consistency
if (
    ($summary.optional + $summary.unknownOptional) -gt
    $summary.totalDependencies
) {
    throw "Optional dependency count mismatch."
}

# Validate peer metadata consistency
if (
    ($summary.peer + $summary.unknownPeer) -gt
    $summary.totalDependencies
) {
    throw "Peer dependency count mismatch."
}

# Validate unique package counters
if (
    $summary.uniquePackages -gt
    $summary.uniquePackageVersions
) {
    throw "Unique package count mismatch."
}

if (
    $summary.uniquePackageVersions -gt
    $summary.totalDependencies
) {
    throw "Unique package version count mismatch."
}

if ($summary.duplicateOccurrences -lt 0) {
    throw "Invalid duplicate occurrence count."
}

# Return standardized dependency summary
[PSCustomObject]$summary
