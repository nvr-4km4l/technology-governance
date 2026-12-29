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

$excludedPattern = '[\\/](node_modules|\.git|\.vs|bin|obj|dist|coverage)[\\/]'

Write-Host "Starting npm dependency inventory"
Write-Host "Project root: $projectRoot"

# Discover npm project manifests
$manifestFiles = @(
    Get-ChildItem -LiteralPath $projectRoot `
        -Filter 'package.json' `
        -Recurse `
        -File |
        Where-Object {
            $_.FullName -notmatch $excludedPattern
        } |
        Sort-Object FullName
)

if ($manifestFiles.Count -eq 0) {
    throw "No package.json files found: $projectRoot"
}

Write-Host "npm projects discovered: $($manifestFiles.Count)"

# Store dependency records
$dependencies = [System.Collections.Generic.List[object]]::new()

# Prevent duplicate dependency occurrences
$dependencyKeys = [System.Collections.Generic.HashSet[string]]::new(
    [System.StringComparer]::Ordinal
)

foreach ($manifestFile in $manifestFiles) {

    $manifestDirectory = $manifestFile.DirectoryName

    $relativeManifestPath = [System.IO.Path]::GetRelativePath(
        $projectRoot,
        $manifestFile.FullName
    ).Replace('\', '/')

    $lockFilePath = Join-Path $manifestDirectory 'package-lock.json'

    Write-Host "Scanning npm project: $relativeManifestPath"

    # Parse project manifest
    try {
        $manifest = Get-Content `
            -LiteralPath $manifestFile.FullName `
            -Raw |
            ConvertFrom-Json -AsHashtable -ErrorAction Stop
    }
    catch {
        throw "Invalid package.json: $relativeManifestPath. $($_.Exception.Message)"
    }

    if ($manifest -isnot [System.Collections.IDictionary]) {
        throw "Invalid package.json structure: $relativeManifestPath"
    }

    # Workspaces require separate resolution logic
    if ($manifest.Contains('workspaces')) {
        throw "npm workspaces are not supported yet: $relativeManifestPath"
    }

    # Validate lockfile
    if (-not (Test-Path -LiteralPath $lockFilePath -PathType Leaf)) {
        throw "package-lock.json not found for $relativeManifestPath"
    }

    try {
        $lock = Get-Content `
            -LiteralPath $lockFilePath `
            -Raw |
            ConvertFrom-Json -AsHashtable -ErrorAction Stop
    }
    catch {
        throw "Invalid package-lock.json: $relativeManifestPath. $($_.Exception.Message)"
    }

    if ($lock -isnot [System.Collections.IDictionary]) {
        throw "Invalid npm lockfile structure: $relativeManifestPath"
    }

    # Validate supported lockfile versions
    if ($lock.lockfileVersion -notin @(2, 3)) {
        throw "Unsupported npm lockfile version: $($lock.lockfileVersion)"
    }

    if ($lock.packages -isnot [System.Collections.IDictionary]) {
        throw "Lockfile packages section is missing: $relativeManifestPath"
    }

    if (-not $lock.packages.Contains('')) {
        throw "Root package entry is missing: $relativeManifestPath"
    }

    $rootPackage = $lock.packages['']

    if ($rootPackage -isnot [System.Collections.IDictionary]) {
        throw "Invalid root package entry: $relativeManifestPath"
    }

    if ($rootPackage.Contains('workspaces')) {
        throw "Workspace lockfiles are not supported yet: $relativeManifestPath"
    }

    Write-Host "Lockfile version: $($lock.lockfileVersion)"

    # Collect root dependency declarations
    $directDeclarations = [System.Collections.Generic.Dictionary[string,object]]::new(
        [System.StringComparer]::Ordinal
    )

    $declarationSections = @(
        'dependencies'
        'devDependencies'
        'optionalDependencies'
        'peerDependencies'
    )

    foreach ($section in $declarationSections) {

        $manifestSection = $manifest[$section]
        $lockSection = $rootPackage[$section]

        # Validate manifest and lockfile consistency
        $manifestNames = @()
        $lockNames = @()

        if ($null -ne $manifestSection) {
            if ($manifestSection -isnot [System.Collections.IDictionary]) {
                throw "Invalid manifest dependency section: $section"
            }

            $manifestNames = @($manifestSection.Keys)
        }

        if ($null -ne $lockSection) {
            if ($lockSection -isnot [System.Collections.IDictionary]) {
                throw "Invalid lockfile dependency section: $section"
            }

            $lockNames = @($lockSection.Keys)
        }

        if ($manifestNames.Count -ne $lockNames.Count) {
            throw "Manifest and lockfile mismatch in $section for $relativeManifestPath"
        }

        foreach ($name in $manifestNames) {

            if (
                -not $lockSection.Contains($name) -or
                [string]$manifestSection[$name] -cne
                [string]$lockSection[$name]
            ) {
                throw "Manifest and lockfile version mismatch: $name"
            }

            if (-not $directDeclarations.ContainsKey($name)) {

                $directDeclarations[$name] = [ordered]@{
                    production = $false
                    development = $false
                    optional = $false
                    peer = $false
                    requestedVersions = [ordered]@{}
                }
            }

            $declaration = $directDeclarations[$name]

            $declaration.requestedVersions[$section] = (
                [string]$manifestSection[$name]
            )

            switch ($section) {
                'dependencies' {
                    $declaration.production = $true
                }
                'devDependencies' {
                    $declaration.development = $true
                }
                'optionalDependencies' {
                    $declaration.optional = $true
                }
                'peerDependencies' {
                    $declaration.peer = $true
                }
            }
        }
    }

    # Validate required direct dependency resolutions
    foreach ($name in $directDeclarations.Keys) {

        $declaration = $directDeclarations[$name]
        $expectedPath = "node_modules/$name"

        if (-not $lock.packages.Contains($expectedPath)) {

            $optionalPeer = (
                $declaration.peer -and
                $manifest.peerDependenciesMeta -and
                $manifest.peerDependenciesMeta[$name].optional -eq $true
            )

            if (
                $declaration.optional -or
                (
                    $optionalPeer -and
                    -not $declaration.production -and
                    -not $declaration.development
                )
            ) {
                Write-Warning "Unresolved optional declaration: $name"
                continue
            }

            throw "Required direct dependency missing from lockfile: $name"
        }
    }

    $projectDependencyCount = 0

    # Process resolved package occurrences
    foreach ($entry in $lock.packages.GetEnumerator()) {

        $packagePath = [string]$entry.Key
        $packageInfo = $entry.Value

        # Exclude root project
        if ($packagePath -eq '') {
            continue
        }

        if ($packageInfo -isnot [System.Collections.IDictionary]) {
            throw "Invalid package entry: $packagePath"
        }

        # Reject unsupported linked packages
        if ($packageInfo.link -eq $true) {
            throw "Linked npm packages are not supported yet: $packagePath"
        }

        # Extract package name from its resolved location
        if ($packagePath -notmatch '(?:^|/)node_modules/((?:@[^/]+/)?[^/]+)$') {
            throw "Unsupported npm package location: $packagePath"
        }

        $installName = $Matches[1]

        # Preserve actual package name for npm aliases
        $packageName = if (
            -not [string]::IsNullOrWhiteSpace(
                [string]$packageInfo.name
            )
        ) {
            [string]$packageInfo.name
        }
        else {
            $installName
        }

        $resolvedVersion = [string]$packageInfo.version

        if ([string]::IsNullOrWhiteSpace($resolvedVersion)) {
            throw "Resolved version missing: $packagePath"
        }

        # Initialize dependency metadata
        $dependencyType = 'Transitive'
        $requestedVersion = $null
        $requestedVersions = $null

        $isOptional = [bool]$packageInfo.optional
        $isPeer = [bool]$packageInfo.peer
        $isDevOptional = [bool]$packageInfo.devOptional

        # Use lockfile scope metadata
        $dependencyScope = if ($packageInfo.dev -eq $true) {
            'Development'
        }
        elseif ($isDevOptional) {
            'Mixed'
        }
        else {
            'Production'
        }

        # Match direct declarations to root package locations
        if (
            $packagePath -ceq "node_modules/$installName" -and
            $directDeclarations.ContainsKey($installName)
        ) {

            $dependencyType = 'Direct'
            $declaration = $directDeclarations[$installName]

            $requestedVersions = $declaration.requestedVersions

            # Optional declarations override normal dependencies
            if ($declaration.optional) {
                $requestedVersion = $requestedVersions['optionalDependencies']
            }
            elseif ($declaration.production) {
                $requestedVersion = $requestedVersions['dependencies']
            }
            elseif ($declaration.development) {
                $requestedVersion = $requestedVersions['devDependencies']
            }
            elseif ($declaration.peer) {
                $requestedVersion = $requestedVersions['peerDependencies']
            }

            $isOptional = (
                $isOptional -or $declaration.optional
            )

            $isPeer = (
                $isPeer -or $declaration.peer
            )
        }

        # Identify unique package occurrence
        $dependencyKey = @(
            $relativeManifestPath
            $packagePath
        ) -join '|'

        if (-not $dependencyKeys.Add($dependencyKey)) {
            throw "Duplicate npm dependency occurrence: $dependencyKey"
        }

        # Create standardized dependency record
        $dependency = [PSCustomObject][ordered]@{
            package           = $packageName
            ecosystem         = 'npm'
            requestedVersion  = $requestedVersion
            resolvedVersion   = $resolvedVersion
            dependencyType    = $dependencyType
            dependencyScope   = $dependencyScope
            projectFile       = $relativeManifestPath
            framework         = $null
            packagePath       = $packagePath
            isOptional        = $isOptional
            isPeer            = $isPeer

            # Additional npm metadata
            installName       = $installName
            requestedVersions = $requestedVersions
            isDevOptional     = $isDevOptional
            isDevelopmentOnly = [bool]$packageInfo.dev
            lockfileVersion   = $lock.lockfileVersion
        }

        $dependencies.Add($dependency)
        $projectDependencyCount++
    }

    Write-Host "Dependencies detected: $projectDependencyCount"
}

Write-Host ""
Write-Host "npm dependency inventory completed."
Write-Host "Projects scanned: $($manifestFiles.Count)"
Write-Host "Dependencies detected: $($dependencies.Count)"

# Return standardized dependency records
$dependencies.ToArray()
