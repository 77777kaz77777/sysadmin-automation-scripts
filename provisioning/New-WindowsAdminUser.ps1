# Interactively provisions a local Windows administrative account and decommissions default/temporary profiles safely.
<#
.SYNOPSIS
    Creates a local administrator account, then optionally disables the account
    you are signed in with and removes a default/temporary account.

.DESCRIPTION
    Nothing is disabled or removed until the new account exists and is confirmed
    to be in the local Administrators group, and every destructive step asks first
    (unless -Force). Supports -WhatIf to preview.

    Profiles are removed through Win32_UserProfile, which deletes both the folder
    and the registry entry, so Windows doesn't end up with a broken "TEMP" profile.

.PARAMETER Username
    New account name. Prompted for if omitted.

.PARAMETER DefaultUsername
    Default/temporary account to remove (e.g. "user"). Skipped if omitted.

.PARAMETER DisableCurrentUser
    Disable the account running this script. It stays signed in until you sign out.

.PARAMETER NoRestart
    Don't offer to restart at the end.

.PARAMETER Force
    Don't ask for confirmation.

.EXAMPLE
    .\New-WindowsAdminUser.ps1 -Username kaz -DefaultUsername user -DisableCurrentUser -WhatIf
#>
#Requires -RunAsAdministrator
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param (
    [string]$Username,
    [string]$DefaultUsername,
    [switch]$DisableCurrentUser,
    [switch]$NoRestart,
    [switch]$Force
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Built-in Administrators group by SID, so it works on non-English Windows too
$AdminsSid = 'S-1-5-32-544'

function ConvertFrom-SecureStringPlain {
    param ([Parameter(Mandatory)][securestring]$Secure)
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($Secure)
    try { [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
}

function Test-PasswordStrength {
    param ([Parameter(Mandatory)][securestring]$Password)

    $plain = ConvertFrom-SecureStringPlain $Password
    $problems = @()
    if ($plain.Length -lt 8) { $problems += 'at least 8 characters' }
    if ($plain -cnotmatch '[A-Z]') { $problems += 'an uppercase letter' }
    if ($plain -cnotmatch '[a-z]') { $problems += 'a lowercase letter' }
    if ($plain -notmatch '[0-9]') { $problems += 'a number' }
    if ($plain -notmatch '[^a-zA-Z0-9]') { $problems += 'a special character' }
    $plain = $null

    if ($problems) {
        Write-Warning "Password needs: $($problems -join ', ')."
        return $false
    }
    return $true
}

function Read-NewPassword {
    while ($true) {
        $first = Read-Host 'Password' -AsSecureString
        if (-not (Test-PasswordStrength -Password $first)) { continue }
        $second = Read-Host 'Repeat password' -AsSecureString
        if ((ConvertFrom-SecureStringPlain $first) -ceq (ConvertFrom-SecureStringPlain $second)) {
            return $first
        }
        Write-Warning "Passwords don't match, try again."
    }
}

function Test-IsLocalAdmin {
    param ([Parameter(Mandatory)][string]$Name)
    $members = Get-LocalGroupMember -SID $AdminsSid -ErrorAction SilentlyContinue
    return [bool]($members | Where-Object { ($_.Name -split '\\')[-1] -eq $Name })
}

function New-LocalAdmin {
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param (
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][securestring]$Password
    )

    if (Get-LocalUser -Name $Name -ErrorAction SilentlyContinue) {
        throw "User '$Name' already exists."
    }
    if ($PSCmdlet.ShouldProcess($Name, 'Create local administrator')) {
        New-LocalUser -Name $Name -Password $Password -PasswordNeverExpires | Out-Null
        Add-LocalGroupMember -SID $AdminsSid -Member $Name
        Write-Host "Created '$Name' and added it to Administrators." -ForegroundColor Green
    }
}

function Remove-LocalAccountAndProfile {
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param ([Parameter(Mandatory)][string]$Name)

    $user = Get-LocalUser -Name $Name -ErrorAction SilentlyContinue
    if (-not $user) {
        Write-Host "Account '$Name' doesn't exist, nothing to remove."
        return
    }

    $userProfile = Get-CimInstance -ClassName Win32_UserProfile |
        Where-Object { $_.SID -eq $user.SID.Value }
    if ($userProfile -and $userProfile.Loaded) {
        Write-Warning "'$Name' is signed in right now. Sign it out (or reboot) and run this again to remove it."
        return
    }

    if ($PSCmdlet.ShouldProcess($Name, 'Delete account and its profile folder')) {
        if ($userProfile) {
            # Removes C:\Users\<name> and the ProfileList registry entry together
            $userProfile | Remove-CimInstance
            Write-Host "Removed profile $($userProfile.LocalPath)."
        }
        Remove-LocalUser -Name $Name
        Write-Host "Deleted account '$Name'." -ForegroundColor Green
    }
}

# --- Main -------------------------------------------------------------------

$currentUser = ([Security.Principal.WindowsIdentity]::GetCurrent().Name -split '\\')[-1]
if ($Force) { $ConfirmPreference = 'None' }

try {
    if (-not $Username) { $Username = Read-Host 'New username' }
    if ($Username -notmatch '^[A-Za-z0-9._-]{1,20}$') {
        throw 'Username must be 1-20 characters: letters, digits, . _ or -'
    }
    $password = Read-NewPassword

    New-LocalAdmin -Name $Username -Password $password
    $password = $null

    # Safety net: never take away the current/default accounts unless the new admin really exists.
    if (-not $WhatIfPreference -and -not (Test-IsLocalAdmin -Name $Username)) {
        throw "Couldn't confirm '$Username' is in Administrators; leaving other accounts untouched."
    }

    if ($DisableCurrentUser) {
        if ($currentUser -eq $Username) {
            Write-Warning 'You are running as the new account; not disabling it.'
        }
        elseif (-not (Get-LocalUser -Name $currentUser -ErrorAction SilentlyContinue)) {
            Write-Warning "'$currentUser' isn't a local account (domain/Microsoft account?); skipping."
        }
        elseif ($PSCmdlet.ShouldProcess($currentUser, 'Disable the account running this script')) {
            Disable-LocalUser -Name $currentUser
            Write-Host "Disabled '$currentUser'. It stays signed in until you sign out." -ForegroundColor Yellow
        }
    }

    if ($DefaultUsername) {
        if ($DefaultUsername -in @($Username, $currentUser)) {
            Write-Warning "Not removing '$DefaultUsername': it's the new account or the one running this script."
        }
        else {
            Remove-LocalAccountAndProfile -Name $DefaultUsername
        }
    }
}
catch {
    Write-Error $_.Exception.Message -ErrorAction Continue
    exit 1
}

Write-Host "Done. Sign in as '$Username' from now on."
if (-not $NoRestart -and $PSCmdlet.ShouldProcess($env:COMPUTERNAME, 'Restart the computer')) {
    Restart-Computer -Force
}
