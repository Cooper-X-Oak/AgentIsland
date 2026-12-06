param(
    [string]$ConfigPath = ""
)

$ErrorActionPreference = "Stop"

$Root = Resolve-Path (Join-Path (Split-Path -Parent $MyInvocation.MyCommand.Path) "..\..")
$HookExe = Join-Path $Root "bin\island-hook.exe"
if (-not (Test-Path $HookExe)) {
    throw "island-hook.exe not found at $HookExe. Please run .\build.ps1 first."
}

$HooksPath = if ([string]::IsNullOrWhiteSpace($ConfigPath)) {
    Join-Path $env:USERPROFILE ".codex\hooks.json"
} else {
    $ConfigPath
}
New-Item -ItemType Directory -Force -Path (Split-Path -Parent $HooksPath) | Out-Null

$rootObj = @{}
if (Test-Path $HooksPath) {
    $raw = Get-Content $HooksPath -Raw -Encoding UTF8
    if (-not [string]::IsNullOrWhiteSpace($raw)) {
        $parsed = $raw | ConvertFrom-Json
        foreach ($prop in $parsed.PSObject.Properties) {
            $rootObj[$prop.Name] = $prop.Value
        }
    }
}

$hooksObj = @{}
if ($rootObj.ContainsKey("hooks") -and $rootObj["hooks"]) {
    foreach ($prop in $rootObj["hooks"].PSObject.Properties) {
        $hooksObj[$prop.Name] = @($prop.Value)
    }
}

function Resolve-UnquotedHookExe([string]$ExePath) {
    $resolved = [string]$ExePath
    if ($resolved -match '\s') {
        try {
            $fso = New-Object -ComObject Scripting.FileSystemObject
            $short = $fso.GetFile($resolved).ShortPath
            if (-not [string]::IsNullOrWhiteSpace($short) -and ($short -notmatch '\s')) {
                $resolved = $short
            }
        } catch {}
    }
    return $resolved
}

$SafeHookExe = Resolve-UnquotedHookExe $HookExe

$EventMap = @{
    "UserPromptSubmit"  = "user_prompt_submit"
    "PreToolUse"        = "pre_tool_use"
    "PermissionRequest" = "permission_request"
    "Stop"              = "stop"
    "Interrupt"         = "interrupt"
}

function Escape-JsonStr([string]$Text) {
    $sb = New-Object System.Text.StringBuilder
    foreach ($ch in $Text.ToCharArray()) {
        switch ([int]$ch) {
            34 { [void]$sb.Append('\"') }
            92 { [void]$sb.Append('\\') }
            8  { [void]$sb.Append('\b') }
            12 { [void]$sb.Append('\f') }
            10 { [void]$sb.Append('\n') }
            13 { [void]$sb.Append('\r') }
            9  { [void]$sb.Append('\t') }
            default {
                if ([int]$ch -lt 32) {
                    [void]$sb.Append(('\u{0:x4}' -f [int]$ch))
                } else {
                    [void]$sb.Append($ch)
                }
            }
        }
    }
    return $sb.ToString()
}

function Get-CodexHookTrustHash([string]$EventLabel, [string]$Command, [int]$TimeoutSec) {
    $normTimeout = if ($EventLabel -eq "interrupt") {
        [Math]::Min(3, [Math]::Max(1, $TimeoutSec))
    } else {
        [Math]::Max(1, $TimeoutSec)
    }
    $escEv = Escape-JsonStr $EventLabel
    $escCmd = Escape-JsonStr $Command
    $canonical = '{"event_name":"' + $escEv + '","hooks":[{"async":false,"command":"' + $escCmd + '","timeout":' + $normTimeout + ',"type":"command"}]}'
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($canonical)
        $hashBytes = $sha.ComputeHash($bytes)
        $hex = -join ($hashBytes | ForEach-Object { $_.ToString("x2") })
        return "sha256:$hex"
    } finally {
        $sha.Dispose()
    }
}

function Update-CodexConfigTomlTrust([string]$TomlPath, [string]$HooksFullPath, [array]$TrustEntries) {
    $content = if (Test-Path $TomlPath) {
        Get-Content $TomlPath -Raw -Encoding UTF8
    } else {
        ""
    }
    if ($null -eq $content) { $content = "" }
    $nl = if ($content -match "`r`n") { "`r`n" } else { "`n" }
    $lines = New-Object 'System.Collections.Generic.List[string]'
    if ($content.Length -gt 0) {
        $lines.AddRange([string[]]($content -split "\r?\n"))
    }

    $slashPath = $HooksFullPath -replace '\\', '/'
    foreach ($item in $TrustEntries) {
        $keyLiteral = "$HooksFullPath`:$($item.EventLabel):$($item.GroupIndex):0"
        $keySlash = "$slashPath`:$($item.EventLabel):$($item.GroupIndex):0"
        $escapedLit = [Regex]::Escape($keyLiteral)
        $escapedSlash = [Regex]::Escape($keySlash)
        $headerRegex = "^\s*\[hooks\.state\.(?:'$escapedLit'|`"$escapedLit`"|'$escapedSlash'|`"$escapedSlash`")\]\s*$"

        $foundStart = -1
        for ($i = 0; $i -lt $lines.Count; $i++) {
            if ($lines[$i] -match $headerRegex) {
                $foundStart = $i
                break
            }
        }

        $block = @(
            "[hooks.state.'$keyLiteral']"
            "enabled = true"
            "trusted_hash = `"$($item.TrustHash)`""
        )

        if ($foundStart -ge 0) {
            $foundEnd = $lines.Count
            for ($j = $foundStart + 1; $j -lt $lines.Count; $j++) {
                if ($lines[$j] -match '^\s*\[') {
                    $foundEnd = $j
                    break
                }
            }
            $lines.RemoveRange($foundStart, $foundEnd - $foundStart)
            for ($k = 0; $k -lt $block.Count; $k++) {
                $lines.Insert($foundStart + $k, $block[$k])
            }
            if ($foundStart + $block.Count -lt $lines.Count -and $lines[$foundStart + $block.Count] -ne "") {
                $lines.Insert($foundStart + $block.Count, "")
            }
        } else {
            if ($lines.Count -gt 0 -and $lines[$lines.Count - 1] -ne "") {
                $lines.Add("")
            }
            foreach ($bLine in $block) {
                $lines.Add($bLine)
            }
        }
    }

    $outText = ($lines -join $nl).TrimEnd("`r", "`n") + $nl
    [System.IO.File]::WriteAllText($TomlPath, $outText, (New-Object System.Text.UTF8Encoding($false)))
}

$trustEntries = @()

function Add-OrReplaceCodexHook($Map, [string]$EventName) {
    $cmd = if ($SafeHookExe -match '\s') {
        "& `"$SafeHookExe`" --adapter codex --event $EventName"
    } else {
        "$SafeHookExe --adapter codex --event $EventName"
    }
    $existing = @()
    if ($Map.ContainsKey($EventName)) {
        $existing = @($Map[$EventName] | Where-Object { ($_ | ConvertTo-Json -Depth 6 -Compress) -notmatch "island-hook\.exe" })
    }
    $timeoutSec = if ($EventName -eq "PermissionRequest") { 65 } elseif ($EventName -eq "Interrupt") { 3 } else { 5 }
    $entry = @{
        hooks = @(
            @{
                type    = "command"
                command = $cmd
                timeout = $timeoutSec
            }
        )
    }
    $Map[$EventName] = @($existing + $entry)
    $evLabel = $EventMap[$EventName]
    $groupIdx = $existing.Count
    return [PSCustomObject]@{
        EventLabel = $evLabel
        GroupIndex = $groupIdx
        TrustHash  = (Get-CodexHookTrustHash $evLabel $cmd $timeoutSec)
    }
}

foreach ($ev in @("UserPromptSubmit", "PreToolUse", "PermissionRequest", "Stop", "Interrupt")) {
    $trustEntries += (Add-OrReplaceCodexHook $hooksObj $ev)
}

$rootObj["hooks"] = $hooksObj
$json = $rootObj | ConvertTo-Json -Depth 12
[System.IO.File]::WriteAllText($HooksPath, $json + "`n", (New-Object System.Text.UTF8Encoding($false)))

$TomlPath = Join-Path (Split-Path -Parent $HooksPath) "config.toml"
if ([string]::IsNullOrWhiteSpace($ConfigPath) -or (Test-Path $TomlPath)) {
    $fullHooksPath = [System.IO.Path]::GetFullPath($HooksPath)
    Update-CodexConfigTomlTrust $TomlPath $fullHooksPath $trustEntries
    Write-Host "CODEX_HOOK_TRUST_UPDATED: $TomlPath"
}

Write-Host "CODEX_ADAPTER_INSTALLED: $HooksPath"
