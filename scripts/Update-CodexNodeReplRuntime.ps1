<#
.SYNOPSIS
	Repairs stale Desktop cua_node paths in Codex mcp_servers.node_repl.

.DESCRIPTION
	Recognizes only the native Desktop-generated node_repl stanza with the four
	supported string fields and refuses other TOML shapes. Dry-run is the default.
	-Apply validates with an isolated codex mcp get call, creates a restricted-ACL
	backup, and atomically replaces config.toml.

.PARAMETER RestoreBackup
	Atomically restore config.toml from a backup created by this helper.
#>

[CmdletBinding()]
param(
	[string]$ConfigPath,
	[string]$RuntimeRoot,
	[string]$RuntimePath,
	[ValidateSet('x64', 'arm64')]
	[string]$Architecture,
	[switch]$Apply,
	[string]$RestoreBackup
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$envKeys = @('NODE_REPL_NODE_MODULE_DIRS', 'NODE_REPL_NODE_PATH', 'NODE_REPL_TRUSTED_CODE_PATHS')

function Get-FullPath([string]$Path) { [System.IO.Path]::GetFullPath($Path) }

function Test-PathWithin([string]$Root, [string]$Path) {
	$rootFull = (Get-FullPath $Root).TrimEnd('\', '/')
	$pathFull = Get-FullPath $Path
	return $pathFull.Equals($rootFull, [StringComparison]::OrdinalIgnoreCase) -or
		$pathFull.StartsWith($rootFull + [System.IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)
}

function Get-LogicalValue([string]$RawValue) {
	if ($RawValue.StartsWith("'") -and $RawValue.EndsWith("'")) {
		return $RawValue.Substring(1, $RawValue.Length - 2)
	}
	if ($RawValue.StartsWith('"') -and $RawValue.EndsWith('"')) {
		return [regex]::Unescape($RawValue.Substring(1, $RawValue.Length - 2))
	}
	throw 'Unsupported node_repl string literal.'
}

function Get-PathSegments([string]$Value) {
	$segments = New-Object System.Collections.Generic.List[string]
	foreach ($part in ($Value -split ';')) {
		if ($part.Trim()) { $segments.Add($part.Trim()) }
	}
	return $segments.ToArray()
}

function Get-RuntimePathInfo([string]$PathText, [string]$RuntimeRoot) {
	if (-not [System.IO.Path]::IsPathRooted($PathText)) { return $null }
	$candidate = $PathText
	if ($candidate.StartsWith('\\?\')) { $candidate = $candidate.Substring(4) }
	try { $fullPath = Get-FullPath $candidate } catch { return $null }
	$rootFull = (Get-FullPath $RuntimeRoot).TrimEnd('\', '/')
	$prefix = $rootFull + [System.IO.Path]::DirectorySeparatorChar
	if ($fullPath.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) {
		$parts = @($fullPath.Substring($prefix.Length) -split '[\\/]')
		if ($parts.Count -lt 2 -or -not $parts[0]) { return $null }
		$relativePath = ($parts | Select-Object -Skip 1) -join '\'
		if (-not $relativePath) { return $null }
		$runtimeRootPath = Join-Path $rootFull $parts[0]
		return [pscustomobject]@{
			RuntimeKey = 'cache|' + $runtimeRootPath.ToLowerInvariant()
			RelativePath = $relativePath
			FullPath = $fullPath
			RuntimeRootPath = $runtimeRootPath
		}
	}
	$windowsApps = [regex]::Match(
		$fullPath,
		'^(?<root>[A-Za-z]:\\Program Files\\WindowsApps\\OpenAI\.Codex_[^\\]+\\app\\resources\\cua_node)(?<relative>\\.+)$',
		[System.Text.RegularExpressions.RegexOptions]::IgnoreCase
	)
	if (-not $windowsApps.Success) { return $null }
	$runtimeRootPath = $windowsApps.Groups['root'].Value
	$relativePath = $windowsApps.Groups['relative'].Value.TrimStart('\', '/') -replace '/', '\'
	if (-not $relativePath) { return $null }
	return [pscustomobject]@{
		RuntimeKey = 'windowsapps|' + $runtimeRootPath.ToLowerInvariant()
		RelativePath = $relativePath
		FullPath = $fullPath
		RuntimeRootPath = $runtimeRootPath
	}
}

function Get-SectionMatch([string]$Text, [string]$Header) {
	$pattern = '(?ms)^\[' + [regex]::Escape($Header) + '\][ \t]*(?:\r?\n|$)(?<body>.*?)(?=^\[[^\]]+\][ \t]*(?:\r?\n|$)|\z)'
	return [regex]::Match($Text, $pattern)
}

function Get-KeyLineMatch([string]$Body, [string]$Key) {
	$pattern = '(?m)^[ \t]*' + [regex]::Escape($Key) + '[ \t]*=[ \t]*(?<value>''[^'']*''|"(?:\\.|[^"\\])*")[ \t]*(?:\r?\n|$)'
	$matches = [regex]::Matches($Body, $pattern)
	if ($matches.Count -eq 0) {
		if ($Body -match ('(?m)^[ \t]*' + [regex]::Escape($Key) + '[ \t]*=')) {
			throw "Unsupported syntax for node_repl key '$Key'. No changes made."
		}
		return $null
	}
	if ($matches.Count -gt 1) { throw "Duplicate node_repl key '$Key'. No changes made." }
	return $matches[0]
}

function Get-NodeReplStanza([string]$Text) {
	$main = Get-SectionMatch $Text 'mcp_servers.node_repl'
	$env = Get-SectionMatch $Text 'mcp_servers.node_repl.env'
	if (-not $main.Success -and -not $env.Success) {
		if ($Text -match 'mcp_servers\.node_repl' -or $Text -match '(?m)^[ \t]*node_repl[ \t]*=[ \t]*\{') {
			throw 'Unsupported node_repl stanza syntax. No changes made.'
		}
		return [pscustomobject]@{ Found = $false }
	}
	if (-not $main.Success) {
		throw 'node_repl must contain [mcp_servers.node_repl]. No changes made.'
	}
	$mainBody = $main.Groups['body'].Value
	if ($mainBody -match '(?m)^[ \t]*env[ \t]*=') {
		throw 'Inline node_repl env tables are unsupported. No changes made.'
	}
	if (-not $env.Success) {
		throw 'node_repl must contain [mcp_servers.node_repl.env]. No changes made.'
	}
	$envBody = $env.Groups['body'].Value
	$commandMatch = Get-KeyLineMatch $mainBody 'command'
	if ($null -eq $commandMatch) { throw 'node_repl command is missing or unsupported. No changes made.' }
	$envMatches = @{}
	foreach ($key in $envKeys) {
		$match = Get-KeyLineMatch $envBody $key
		if ($null -eq $match) { throw "node_repl env key '$key' is missing or unsupported. No changes made." }
		$envMatches[$key] = $match
	}
	return [pscustomobject]@{
		Found = $true
		Main = $main
		Env = $env
		CommandMatch = $commandMatch
		EnvMatches = $envMatches
	}
}

function Get-NodeReplState([string]$Text, [string]$RuntimeRoot) {
	$stanza = Get-NodeReplStanza $Text
	if (-not $stanza.Found) { return [pscustomobject]@{ Found = $false } }
	$commandPaths = @(Get-PathSegments (Get-LogicalValue $stanza.CommandMatch.Groups['value'].Value))
	if ($commandPaths.Count -ne 1) { throw 'node_repl command must contain exactly one path. No changes made.' }
	$commandInfo = Get-RuntimePathInfo $commandPaths[0] $RuntimeRoot
	if ($null -eq $commandInfo) { return [pscustomobject]@{ Found = $true; RuntimeManaged = $false } }
	$relativePaths = New-Object System.Collections.Generic.List[string]
	$relativePaths.Add($commandInfo.RelativePath)
	$missingPath = -not (Test-Path -LiteralPath $commandInfo.FullPath)
	$lineMatches = @([pscustomobject]@{ Key = 'command'; Match = $stanza.CommandMatch; Body = $stanza.Main.Groups['body'] })
	foreach ($key in $envKeys) {
		$match = $stanza.EnvMatches[$key]
		$paths = @(Get-PathSegments (Get-LogicalValue $match.Groups['value'].Value))
		if ($paths.Count -eq 0) { throw "node_repl env key '$key' has no paths. No changes made." }
		foreach ($path in $paths) {
			$info = Get-RuntimePathInfo $path $RuntimeRoot
			if ($null -eq $info) {
				if ($key -eq 'NODE_REPL_TRUSTED_CODE_PATHS') { continue }
				throw "node_repl env key '$key' does not match the command runtime. No changes made."
			}
			if ($info.RuntimeKey -ne $commandInfo.RuntimeKey) {
				throw "node_repl env key '$key' does not match the command runtime. No changes made."
			}
			if (-not $relativePaths.Contains($info.RelativePath)) { $relativePaths.Add($info.RelativePath) }
			if (-not (Test-Path -LiteralPath $info.FullPath)) { $missingPath = $true }
		}
		$lineMatches += [pscustomobject]@{ Key = $key; Match = $match; Body = $stanza.Env.Groups['body'] }
	}
	$oldRoot = $commandInfo.RuntimeRootPath
	$oldRepresentations = @($oldRoot, $oldRoot.Replace('\', '\\'), $oldRoot.Replace('\', '/'))
	foreach ($body in @($stanza.Main.Groups['body'], $stanza.Env.Groups['body'])) {
		$remaining = $body.Value
		foreach ($line in ($lineMatches | Where-Object { $_.Body.Index -eq $body.Index } | Sort-Object { $_.Match.Index } -Descending)) {
			$remaining = $remaining.Remove($line.Match.Index, $line.Match.Length)
		}
		foreach ($representation in $oldRepresentations) {
			if ($remaining.IndexOf($representation, [StringComparison]::OrdinalIgnoreCase) -ge 0) {
				throw 'Stale cua_node path appears outside the four supported node_repl keys. No changes made.'
			}
		}
	}
	return [pscustomobject]@{
		Found = $true
		RuntimeManaged = $true
		Stale = $missingPath
		OldRuntimeRoot = $oldRoot
		RelativePaths = $relativePaths.ToArray()
		LineMatches = $lineMatches
	}
}

function Get-RuntimeCandidate([string]$Root, [string]$ExpectedArchitecture, [string[]]$RequiredRelativePaths) {
	if (-not (Test-Path -LiteralPath $Root -PathType Container)) { return $null }
	$manifestPath = Join-Path $Root 'manifest.json'
	if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) { return $null }
	try {
		$manifest = [System.IO.File]::ReadAllText($manifestPath) | ConvertFrom-Json
		if ($manifest.platform -ne 'windows' -or $manifest.arch -ne $ExpectedArchitecture) { return $null }
		foreach ($relative in @($manifest.node_path, $manifest.node_modules, $manifest.node_repl_path) + @($RequiredRelativePaths)) {
			if ([string]::IsNullOrWhiteSpace($relative)) { return $null }
			$candidatePath = Join-Path $Root $relative
			if (-not (Test-PathWithin $Root $candidatePath) -or -not (Test-Path -LiteralPath $candidatePath)) { return $null }
		}
		if (-not (Test-Path -LiteralPath (Join-Path $Root $manifest.node_path) -PathType Leaf)) { return $null }
		if (-not (Test-Path -LiteralPath (Join-Path $Root $manifest.node_repl_path) -PathType Leaf)) { return $null }
		if (-not (Test-Path -LiteralPath (Join-Path $Root $manifest.node_modules) -PathType Container)) { return $null }
	} catch {
		return $null
	}
	return [pscustomobject]@{
		RuntimeId = Split-Path -Leaf $Root
		Root = Get-FullPath $Root
		ManifestWriteTimeUtc = (Get-Item -LiteralPath $manifestPath).LastWriteTimeUtc
	}
}

function Get-RuntimeCandidates([string]$RuntimeRoot, [string]$ExpectedArchitecture, [string[]]$RequiredRelativePaths, [string]$ExplicitRuntimePath) {
	if ($ExplicitRuntimePath) {
		$explicitRoot = Get-FullPath $ExplicitRuntimePath
		$runtimeRootFull = Get-FullPath $RuntimeRoot
		if (-not (Split-Path -Parent $explicitRoot).Equals($runtimeRootFull, [StringComparison]::OrdinalIgnoreCase)) {
			throw "RuntimePath must be a direct child of RuntimeRoot: $RuntimeRoot"
		}
		$explicitCandidate = Get-RuntimeCandidate $explicitRoot $ExpectedArchitecture $RequiredRelativePaths
		if ($null -eq $explicitCandidate) {
			throw "RuntimePath is not a valid $ExpectedArchitecture cua_node runtime: $explicitRoot"
		}
		return @($explicitCandidate)
	}
	$candidates = New-Object System.Collections.Generic.List[object]
	if (-not (Test-Path -LiteralPath $RuntimeRoot -PathType Container)) { return @() }
	foreach ($directory in (Get-ChildItem -LiteralPath $RuntimeRoot -Directory -ErrorAction Stop)) {
		if ($directory.Attributes -band [System.IO.FileAttributes]::ReparsePoint) { continue }
		$candidate = Get-RuntimeCandidate $directory.FullName $ExpectedArchitecture $RequiredRelativePaths
		if ($null -ne $candidate) { $candidates.Add($candidate) }
	}
	return $candidates.ToArray()
}

function Replace-RootPrefix([string]$Text, [string]$OldRoot, [string]$NewRoot) {
	$result = $Text
	foreach ($pair in @(
			@{ Old = $OldRoot.Replace('\', '\\'); New = $NewRoot.Replace('\', '\\') },
			@{ Old = $OldRoot.Replace('\', '/'); New = $NewRoot.Replace('\', '/') },
			@{ Old = $OldRoot; New = $NewRoot }
		)) {
		$pattern = [regex]::Escape($pair.Old) + '(?![A-Za-z0-9._-])'
		$replacement = $pair.New.Replace('$', '$$')
		$result = [regex]::Replace($result, $pattern, $replacement, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
	}
	return $result
}

function Set-RestrictedAcl([string]$Path) {
	$identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
	$acl = New-Object System.Security.AccessControl.FileSecurity
	$acl.SetOwner($identity.User)
	$acl.SetAccessRuleProtection($true, $false)
	$rule = New-Object System.Security.AccessControl.FileSystemAccessRule(
		$identity.User,
		[System.Security.AccessControl.FileSystemRights]::FullControl,
		[System.Security.AccessControl.AccessControlType]::Allow
	)
	$acl.AddAccessRule($rule)
	Set-Acl -LiteralPath $Path -AclObject $acl
}

function Set-RestrictedDirectoryAcl([string]$Path) {
	$identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
	$acl = New-Object System.Security.AccessControl.DirectorySecurity
	$acl.SetOwner($identity.User)
	$acl.SetAccessRuleProtection($true, $false)
	$rule = New-Object System.Security.AccessControl.FileSystemAccessRule(
		$identity.User,
		[System.Security.AccessControl.FileSystemRights]::FullControl,
		[System.Security.AccessControl.AccessControlType]::Allow
	)
	$acl.AddAccessRule($rule)
	Set-Acl -LiteralPath $Path -AclObject $acl
}

function Write-RestrictedFile([string]$Path, [byte[]]$Bytes) {
	[System.IO.File]::WriteAllBytes($Path, [byte[]]@())
	try {
		Set-RestrictedAcl $Path
		[System.IO.File]::WriteAllBytes($Path, $Bytes)
	} catch {
		Remove-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
		throw
	}
}

function Get-Sha256Hex([byte[]]$Bytes) {
	$sha = [System.Security.Cryptography.SHA256]::Create()
	try {
		return -join ($sha.ComputeHash($Bytes) | ForEach-Object { $_.ToString('x2') })
	} finally {
		$sha.Dispose()
	}
}

function Write-AtomicText([string]$Path, [string]$Text) {
	$directory = Split-Path -Parent $Path
	$temporaryPath = Join-Path $directory ('.' + (Split-Path -Leaf $Path) + '.' + [guid]::NewGuid().ToString('N') + '.tmp')
	try {
		[System.IO.File]::WriteAllBytes($temporaryPath, [byte[]]@())
		Set-RestrictedAcl $temporaryPath
		[System.IO.File]::WriteAllText($temporaryPath, $Text, (New-Object System.Text.UTF8Encoding($false)))
		[System.IO.File]::Replace($temporaryPath, $Path, [NullString]::Value)
	} finally {
		if (Test-Path -LiteralPath $temporaryPath) {
			Remove-Item -LiteralPath $temporaryPath -Force -ErrorAction SilentlyContinue
		}
	}
}

function Get-ValidationStanza([string]$Text) {
	$stanza = Get-NodeReplStanza $Text
	if (-not $stanza.Found) { throw 'Updated node_repl stanza could not be isolated. No changes made.' }
	$lines = @(
		'[mcp_servers.node_repl]',
		('command = ' + $stanza.CommandMatch.Groups['value'].Value),
		'',
		'[mcp_servers.node_repl.env]'
	)
	foreach ($key in $envKeys) {
		$lines += $key + ' = ' + $stanza.EnvMatches[$key].Groups['value'].Value
	}
	return ($lines -join "`r`n") + "`r`n"
}

function Test-WithCodex([string]$CandidateText, [string]$ExpectedCommand) {
	$codex = Get-Command codex -ErrorAction Stop
	$validationRoot = Join-Path (Split-Path -Parent $ConfigPath) ('.node-repl-validation-' + [guid]::NewGuid().ToString('N'))
	$previousCodexHome = $env:CODEX_HOME
	try {
		New-Item -ItemType Directory -Path $validationRoot -ErrorAction Stop | Out-Null
		Set-RestrictedDirectoryAcl $validationRoot
		[System.IO.File]::WriteAllText((Join-Path $validationRoot 'config.toml'), $CandidateText, (New-Object System.Text.UTF8Encoding($false)))
		$env:CODEX_HOME = $validationRoot
		$output = & $codex.Source mcp get node_repl 2>$null | Out-String
		if ($LASTEXITCODE -ne 0) { throw 'Isolated codex mcp get node_repl failed. No changes made.' }
		if ($output -notmatch ('(?m)^\s*command:\s*' + [regex]::Escape($ExpectedCommand) + '\s*$')) {
			throw 'Isolated codex mcp get did not report the expected node_repl command. No changes made.'
		}
	} finally {
		$env:CODEX_HOME = $previousCodexHome
		if (Test-Path -LiteralPath $validationRoot) {
			Remove-Item -LiteralPath $validationRoot -Recurse -Force -ErrorAction SilentlyContinue
		}
	}
}

if (-not $ConfigPath) {
	$codexHome = $env:CODEX_HOME
	if (-not $codexHome) { $codexHome = Join-Path ([Environment]::GetFolderPath('UserProfile')) '.codex' }
	$ConfigPath = Join-Path $codexHome 'config.toml'
}
if (-not $RuntimeRoot) { $RuntimeRoot = Join-Path $env:LOCALAPPDATA 'OpenAI\Codex\runtimes\cua_node' }
if (-not $Architecture) {
	$Architecture = switch ($env:PROCESSOR_ARCHITECTURE) {
		'AMD64' { 'x64' }
		'ARM64' { 'arm64' }
		default { throw "Unsupported processor architecture: $env:PROCESSOR_ARCHITECTURE" }
	}
}
$ConfigPath = Get-FullPath $ConfigPath
$RuntimeRoot = Get-FullPath $RuntimeRoot
if (-not (Test-Path -LiteralPath $ConfigPath -PathType Leaf)) { throw "Codex config not found: $ConfigPath" }

if ($RestoreBackup) {
	$backupFull = Get-FullPath $RestoreBackup
	$configDirectory = Split-Path -Parent $ConfigPath
	$backupName = Split-Path -Leaf $backupFull
	$configName = Split-Path -Leaf $ConfigPath
	if (-not (Test-PathWithin $configDirectory $backupFull) -or
		-not $backupName.StartsWith($configName + '.node-repl.', [StringComparison]::OrdinalIgnoreCase) -or
		-not $backupName.EndsWith('.bak', [StringComparison]::OrdinalIgnoreCase)) {
		throw "RestoreBackup must be a node_repl backup in the config directory: $backupFull"
	}
	if (-not (Test-Path -LiteralPath $backupFull -PathType Leaf)) { throw "Backup not found: $backupFull" }
	$hashPath = $backupFull + '.sha256'
	if (-not (Test-Path -LiteralPath $hashPath -PathType Leaf)) {
		throw "Backup hash sidecar not found: $hashPath"
	}
	$expectedHash = ([System.IO.File]::ReadAllText($hashPath)).Trim()
	$currentHash = Get-Sha256Hex ([System.IO.File]::ReadAllBytes($ConfigPath))
	if ($currentHash -ne $expectedHash) {
		throw 'Codex config changed after the repair; refusing to overwrite it. No changes made.'
	}
	Write-AtomicText $ConfigPath ([System.IO.File]::ReadAllText($backupFull))
	Remove-Item -LiteralPath $hashPath -Force
	Write-Host "Restored Codex config from $backupFull"
	return
}

$originalBytes = [System.IO.File]::ReadAllBytes($ConfigPath)
$originalHash = Get-Sha256Hex $originalBytes
$text = [System.Text.Encoding]::UTF8.GetString($originalBytes)
$state = Get-NodeReplState $text $RuntimeRoot
if (-not $state.Found) { Write-Host 'No mcp_servers.node_repl stanza found; nothing changed.'; return }
if (-not $state.RuntimeManaged) { Write-Host 'node_repl does not point at a cua_node runtime; nothing changed.'; return }
if (-not $state.Stale) { Write-Host "node_repl runtime is healthy: $($state.OldRuntimeRoot)"; return }

$candidates = @(Get-RuntimeCandidates $RuntimeRoot $Architecture $state.RelativePaths $RuntimePath)
if ($candidates.Count -eq 0) { throw "No valid $Architecture cua_node runtime found under $RuntimeRoot. No changes made." }
$orderedCandidates = @($candidates | Sort-Object @{ Expression = { $_.ManifestWriteTimeUtc }; Descending = $true }, @{ Expression = { $_.RuntimeId }; Descending = $true })
if ($orderedCandidates.Count -gt 1 -and $orderedCandidates[0].ManifestWriteTimeUtc -eq $orderedCandidates[1].ManifestWriteTimeUtc) {
	throw 'Multiple cua_node runtimes have the same manifest timestamp. Re-run with -RuntimePath to choose explicitly. No changes made.'
}
$selected = $orderedCandidates[0]
if ($selected.Root.Equals($state.OldRuntimeRoot, [StringComparison]::OrdinalIgnoreCase)) {
	throw "Selected runtime is the stale runtime: $($selected.Root). No changes made."
}

$replacements = New-Object System.Collections.Generic.List[object]
foreach ($line in $state.LineMatches) {
	$valueGroup = $line.Match.Groups['value']
	$replacements.Add([pscustomobject]@{
			Index = $line.Body.Index + $valueGroup.Index
			Length = $valueGroup.Length
			Text = Replace-RootPrefix $valueGroup.Value $state.OldRuntimeRoot $selected.Root
		})
}
$updatedText = $text
foreach ($replacement in ($replacements | Sort-Object Index -Descending)) {
	$updatedText = $updatedText.Remove($replacement.Index, $replacement.Length).Insert($replacement.Index, $replacement.Text)
}
$commandLine = $state.LineMatches | Where-Object { $_.Key -eq 'command' } | Select-Object -First 1
$commandLogical = Get-LogicalValue $commandLine.Match.Groups['value'].Value
$commandInfo = Get-RuntimePathInfo $commandLogical $RuntimeRoot
Test-WithCodex (Get-ValidationStanza $updatedText) (Join-Path $selected.Root $commandInfo.RelativePath)

if (-not $Apply) {
	Write-Host "Dry run: would update node_repl runtime: $($state.OldRuntimeRoot) -> $($selected.Root)"
	Write-Host "Config: $ConfigPath"
	Write-Host 'Use -Apply to write. A restricted-ACL backup will be created first.'
	return
}

$currentBytes = [System.IO.File]::ReadAllBytes($ConfigPath)
$currentHash = Get-Sha256Hex $currentBytes
if ($currentHash -ne $originalHash) { throw 'Codex config changed while preparing the repair. No changes made.' }
$backupPath = Join-Path (Split-Path -Parent $ConfigPath) ((Split-Path -Leaf $ConfigPath) + '.node-repl.' + [DateTime]::UtcNow.ToString('yyyyMMdd-HHmmss') + '-' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.bak')
$hashPath = $backupPath + '.sha256'
Write-RestrictedFile $backupPath $originalBytes
Write-RestrictedFile $hashPath ([System.Text.Encoding]::ASCII.GetBytes((Get-Sha256Hex ([System.Text.Encoding]::UTF8.GetBytes($updatedText)))))
Write-AtomicText $ConfigPath $updatedText
Write-Host "Updated node_repl runtime: $($state.OldRuntimeRoot) -> $($selected.Root)"
Write-Host "Backup: $backupPath"
