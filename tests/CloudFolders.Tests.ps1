# CloudFolders.Tests.ps1 -- Task 2: finding the church's cloud-synced folders.
# WHY fake probes: the real lookups read Windows environment variables, the registry and
# drive labels, none of which exist in the build sandbox. Get-CloudFolders therefore takes
# its "senses" as replaceable scriptblocks, and these tests describe a pretend PC.
BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../src/CloudFolders.psm1') -Force

    # Builds a pretend PC. $Env = environment variables, $Existing = folders that exist,
    # $Files = file path -> text, $Registry = key -> list of UserFolder values, $Drives = lettered drives.
    function New-FakePc {
        param($Env = @{}, $Existing = @(), $Files = @{}, $Registry = @{}, $Drives = @(), [switch]$ThrowOnFiles)
        @{
            Env            = { param($n) $Env[$n] }.GetNewClosure()
            Exists         = { param($p) $Existing -contains $p }.GetNewClosure()
            ReadText       = { param($p) if ($ThrowOnFiles) { throw 'disk on fire' }; $Files[$p] }.GetNewClosure()
            RegistryValues = { param($k) $Registry[$k] }.GetNewClosure()
            Drives         = { $Drives }.GetNewClosure()
        }
    }
}

Describe 'Get-CloudFolders' {
    It 'lists a business OneDrive using the folder name as its label' {
        $pc = New-FakePc -Env @{ OneDriveCommercial = 'C:\Users\a\OneDrive - Contoso' } -Existing @('C:\Users\a\OneDrive - Contoso')
        $r = @(Get-CloudFolders -Probe $pc)
        $r | Should -HaveCount 1
        $r[0].Name | Should -Be 'OneDrive - Contoso'
        $r[0].Path | Should -Be 'C:\Users\a\OneDrive - Contoso'
    }
    It 'lists every business account found in the registry' {
        $reg = @{ 'HKCU:\Software\Microsoft\OneDrive\Accounts' = @('C:\Users\a\OneDrive - First Church', 'C:\Users\a\OneDrive - Youth Group') }
        $pc = New-FakePc -Registry $reg -Existing @('C:\Users\a\OneDrive - First Church', 'C:\Users\a\OneDrive - Youth Group')
        $names = @(Get-CloudFolders -Probe $pc | ForEach-Object { $_.Name })
        $names | Should -Contain 'OneDrive - First Church'
        $names | Should -Contain 'OneDrive - Youth Group'
    }
    It 'labels a personal OneDrive' {
        $pc = New-FakePc -Env @{ OneDriveConsumer = 'C:\Users\a\OneDrive' } -Existing @('C:\Users\a\OneDrive')
        @(Get-CloudFolders -Probe $pc)[0].Name | Should -Be 'OneDrive (Personal)'
    }
    It 'reads Dropbox personal and business folders from info.json' {
        $json = '{"personal":{"path":"C:\\Users\\a\\Dropbox"},"business":{"path":"C:\\Users\\a\\Dropbox (Church)"}}'
        $pc = New-FakePc -Env @{ LOCALAPPDATA = 'C:\Users\a\AppData\Local' } `
                         -Files @{ 'C:\Users\a\AppData\Local\Dropbox\info.json' = $json } `
                         -Existing @('C:\Users\a\Dropbox', 'C:\Users\a\Dropbox (Church)', 'C:\Users\a\AppData\Local\Dropbox\info.json')
        $paths = @(Get-CloudFolders -Probe $pc | ForEach-Object { $_.Path })
        $paths | Should -Contain 'C:\Users\a\Dropbox'
        $paths | Should -Contain 'C:\Users\a\Dropbox (Church)'
    }
    It 'finds Google Drive by the drive label' {
        $pc = New-FakePc -Drives @([pscustomobject]@{ Letter = 'G'; Label = 'Google Drive' }, [pscustomobject]@{ Letter = 'D'; Label = 'Data' }) `
                         -Existing @('G:\My Drive')
        $r = @(Get-CloudFolders -Probe $pc)
        $r | Should -HaveCount 1
        $r[0].Path | Should -Be 'G:\My Drive'
        $r[0].Name | Should -Be 'Google Drive'
    }
    It 'finds iCloud Drive and Box in the user profile' {
        $pc = New-FakePc -Env @{ USERPROFILE = 'C:\Users\a' } -Existing @('C:\Users\a\iCloudDrive', 'C:\Users\a\Box')
        $names = @(Get-CloudFolders -Probe $pc | ForEach-Object { $_.Name })
        $names | Should -Contain 'iCloud Drive'
        $names | Should -Contain 'Box'
    }
    It 'returns an empty list, without throwing, when nothing is installed' {
        @(Get-CloudFolders -Probe (New-FakePc)) | Should -HaveCount 0
    }
    It 'lists a folder only once even when several sources report it' {
        $p = 'C:\Users\a\OneDrive - Contoso'
        $pc = New-FakePc -Env @{ OneDriveCommercial = $p; OneDrive = $p } -Existing @($p) `
                         -Registry @{ 'HKCU:\Software\Microsoft\OneDrive\Accounts' = @($p) }
        @(Get-CloudFolders -Probe $pc) | Should -HaveCount 1
    }
    It 'does not let one broken provider hide the others' {
        $pc = New-FakePc -Env @{ OneDriveCommercial = 'C:\Users\a\OneDrive - Contoso'; LOCALAPPDATA = 'C:\x' } `
                         -Existing @('C:\Users\a\OneDrive - Contoso', 'C:\x\Dropbox\info.json') -ThrowOnFiles
        $names = @(Get-CloudFolders -Probe $pc | ForEach-Object { $_.Name })
        $names | Should -Contain 'OneDrive - Contoso'
    }
}
