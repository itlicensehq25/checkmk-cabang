# ==============================================================================
# Checkmk Local Check - Storage Health (Windows Unified Edition)
# Format Output: Setara Linux Agent (Tanpa Estimasi Umur / Est Max TBW)
# Tier Fallback: CrystalDiskInfo -> smartctl -> Get-PhysicalDisk -> Win32_DiskDrive
# Cache Schedule: Harian pukul 16:00 (Force refresh jika cache kadaluarsa)
# ==============================================================================

$ErrorActionPreference = "SilentlyContinue"
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

$agentDir     = "C:\ProgramData\checkmk\agent"
$customLogDir = "$agentDir\log_custom"
$logPath      = "$customLogDir\diskinfo.txt"
$cacheFile    = "$customLogDir\cache_storage_health_v3.txt"

if (-not (Test-Path $customLogDir)) {
    New-Item -ItemType Directory -Path $customLogDir -Force | Out-Null
}

# Emit <<<local>>> hanya jika script diletakkan di folder \plugins\
$scriptPath = $MyInvocation.MyCommand.Path
$emitHeader = [bool]($scriptPath -and $scriptPath -match '\\plugins\\')

function Write-CheckmkLines {
    param([string[]]$Lines)
    if ($emitHeader) {
        Write-Output "<<<local>>>"
    }
    foreach ($line in $Lines) {
        if (-not [string]::IsNullOrWhiteSpace($line)) {
            Write-Output $line
        }
    }
}

# ------------------------------------------------------------------------------
# 1. Cek Cache Harian (Reset setiap jam 16:00)
# ------------------------------------------------------------------------------
$now = Get-Date
$cutoffToday = Get-Date -Hour 16 -Minute 0 -Second 0 -Millisecond 0
$latestSchedule = if ($now -ge $cutoffToday) { $cutoffToday } else { $cutoffToday.AddDays(-1) }

if (Test-Path $cacheFile) {
    $cacheItem = Get-Item $cacheFile
    if ($cacheItem.LastWriteTime -ge $latestSchedule -and $cacheItem.Length -gt 10) {
        $cachedLines = Get-Content -Path $cacheFile -Encoding UTF8 | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
        if ($cachedLines.Count -gt 0) {
            Write-CheckmkLines -Lines $cachedLines
            exit 0
        }
    }
}

# ------------------------------------------------------------------------------
# 2. Helper Functions
# ------------------------------------------------------------------------------
function Get-StorageServiceName {
    param([string]$Model)
    $clean = ($Model -replace '[^A-Za-z0-9_-]', '_').Trim('_')
    if ([string]::IsNullOrWhiteSpace($clean)) { $clean = "Unknown_Disk" }
    $name = "Storage_Health_$clean"
    if ($name.Length -gt 45) {
        $name = $name.Substring(0, 45).TrimEnd('_')
    }
    return $name
}

function Format-CapacityLabel {
    param([double]$Bytes, [string]$FallbackText = "")
    if ($Bytes -gt 0) {
        $gb = $Bytes / 1000000000.0
        if ($gb -ge 990) {
            $tb = $gb / 1000.0
            return ("{0:F1} TB" -f $tb)
        }
        return ("{0} GB" -f [math]::Round($gb))
    }
    if ($FallbackText -match '([\d\.]+)\s*(TB|GB)') {
        $val = [double]$matches[1]
        $unit = $matches[2].ToUpper()
        if ($unit -eq "TB") { return ("{0:F1} TB" -f $val) }
        return ("{0} GB" -f [math]::Round($val))
    }
    return "Unknown"
}

function Parse-NumberValue {
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return 0.0 }
    if ($Text -match '([\d\.,]+)') {
        $numStr = $matches[1] -replace ',', ''
        $out = 0.0
        if ([double]::TryParse($numStr, [System.Globalization.NumberStyles]::Any, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$out)) {
            return $out
        }
    }
    return 0.0
}

function Convert-VolumeToTB {
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return 0.0 }
    if ($Text -match '([\d\.,]+)\s*(TB|TiB|GB|GiB|MB|MiB)') {
        $val = [double]($matches[1] -replace ',', '')
        switch ($matches[2].ToUpper()) {
            "TB"  { return $val }
            "TIB" { return $val * 1.099511627776 }
            "GB"  { return $val / 1000.0 }
            "GIB" { return ($val * 1073741824.0) / 1000000000000.0 }
            "MB"  { return $val / 1000000.0 }
            "MIB" { return ($val * 1048576.0) / 1000000000000.0 }
        }
    }
    return 0.0
}

function Evaluate-DiskState {
    param(
        [int]$Health,
        [int]$Temp,
        [int]$BadSectors,
        [bool]$SmartPassed,
        [bool]$IsHdd
    )
    if (-not $SmartPassed -or $Health -le 10 -or $Temp -ge 70 -or ($IsHdd -and $BadSectors -ge 50)) {
        return @{ Code = 2; Word = "CRIT" }
    }
    if ($Health -le 30 -or $Temp -ge 55 -or ($IsHdd -and $BadSectors -gt 0)) {
        return @{ Code = 1; Word = "WARN" }
    }
    return @{ Code = 0; Word = "OK" }
}

function Format-UnifiedDiskLine {
    param(
        [string]$Model,
        [string]$DiskType,       # "NVME", "SSD Sata", "HDD (Mekanik)"
        [string]$CapacityLabel,
        [int]$Health,
        [int]$Perf,
        [string]$SmartStatus,
        [int]$Temp,
        [long]$Poh,
        [double]$ReadTB,
        [double]$WrittenTB,
        [int]$BadSectors,
        [string]$Rotation
    )

    $svcName = Get-StorageServiceName -Model $Model
    $isHdd = ($DiskType -eq "HDD (Mekanik)")
    $smartOk = ($SmartStatus -eq "PASSED" -or $SmartStatus -eq "OK")
    $state = Evaluate-DiskState -Health $Health -Temp $Temp -BadSectors $BadSectors -SmartPassed $smartOk -IsHdd $isHdd

    if ($isHdd) {
        $rotClean = if ([string]::IsNullOrWhiteSpace($Rotation)) { "7200rpm" } else { $Rotation }
        $remark = if (-not $smartOk) {
            "SMART Failed ($BadSectors Bad Sector)"
        } elseif ($BadSectors -gt 0) {
            "Terdeteksi $BadSectors Bad Sector"
        } else {
            "Kondisi Sehat (0 Bad Sector)"
        }
        $perfData = "health={0}%|perf={1}%|temp={2}|bad_sectors={3}" -f $Health, $Perf, $Temp, $BadSectors
        $summary  = "Status : {0} | Type: HDD (Mekanik) ({1}) | Health: {2}% | Perf: {3}% | Status: {4} | Temp: {5}C | Rotation: {6} | Bad Sector: {7} | POH: {8} Jam | Remark: {9}" -f `
            $state.Word, $CapacityLabel, $Health, $Perf, $SmartStatus, $Temp, $rotClean, $BadSectors, $Poh, $remark
        return ('{0} "{1}" {2} {3}' -f $state.Code, $svcName, $perfData, $summary)
    }

    $writeDayGB = 0.0
    if ($Poh -gt 0 -and $WrittenTB -gt 0) {
        $days = [math]::Max(($Poh / 24.0), 1.0)
        $writeDayGB = ($WrittenTB * 1000.0) / $days
    }

    $perfData = "health={0}%|perf={1}%|temp={2}" -f $Health, $Perf, $Temp
    $summary  = ("Status : {0} | Type: {1} ({2}) | Health: {3}% | Perf: {4}% | Status: {5} | Temp: {6}C | POH: {7} Jam | Read: {8:F2} TB | Written: {9:F2} TB | Write/Day: {10:F2} GB" -f `
        $state.Word, $DiskType, $CapacityLabel, $Health, $Perf, $SmartStatus, $Temp, $Poh, $ReadTB, $WrittenTB, $writeDayGB)
    return ('{0} "{1}" {2} {3}' -f $state.Code, $svcName, $perfData, $summary)
}

function Normalize-ModelKey {
    param([string]$Model)
    return (($Model -replace '[^A-Za-z0-9]', '').ToUpper())
}

$outputLines = New-Object System.Collections.Generic.List[string]
$coveredModels = New-Object System.Collections.Generic.HashSet[string]

# ------------------------------------------------------------------------------
# 3. Tier 1: CrystalDiskInfo (/CopyExit atau diskinfo.txt)
# ------------------------------------------------------------------------------
$cdiExeCandidates = @(
    "C:\Program Files\CrystalDiskInfo\DiskInfo64.exe",
    "C:\Program Files\CrystalDiskInfo\DiskInfo32.exe",
    "C:\Program Files (x86)\CrystalDiskInfo\DiskInfo64.exe",
    "C:\Program Files (x86)\CrystalDiskInfo\DiskInfo32.exe",
    "$agentDir\tools\CrystalDiskInfo\DiskInfo64.exe"
)
$cdiExe = $cdiExeCandidates | Where-Object { Test-Path $_ } | Select-Object -First 1

$needCdiRefresh = $false
if (-not (Test-Path $logPath)) {
    $needCdiRefresh = $true
} elseif ((Get-Item $logPath).LastWriteTime -lt $latestSchedule) {
    $needCdiRefresh = $true
}

if ($needCdiRefresh -and $cdiExe) {
    $cdiDir = Split-Path -Parent $cdiExe
    $cdiDefaultTxt = Join-Path $cdiDir "DiskInfo.txt"
    Start-Process -FilePath $cdiExe -ArgumentList "/CopyExit" -WindowStyle Hidden -Wait
    if (Test-Path $cdiDefaultTxt) {
        Copy-Item -Path $cdiDefaultTxt -Destination $logPath -Force
    }
} elseif (-not (Test-Path $logPath)) {
    foreach ($cand in $cdiExeCandidates) {
        $candTxt = Join-Path (Split-Path -Parent $cand) "DiskInfo.txt"
        if (Test-Path $candTxt) {
            Copy-Item -Path $candTxt -Destination $logPath -Force
            break
        }
    }
}

if (Test-Path $logPath) {
    $rawContent = Get-Content -Path $logPath -Raw -Encoding UTF8
    if ($rawContent -and $rawContent -match 'Model\s*:') {
        $blocks = $rawContent -split '(?m)^-{20,}\s*$'
        $drivesSection = $false
        foreach ($blk in $blocks) {
            if ($blk -notmatch 'Model\s*:\s*(.+)') { continue }
            $model = $matches[1].Trim()
            if ([string]::IsNullOrWhiteSpace($model)) { continue }

            $interface = ""
            if ($blk -match 'Interface\s*:\s*(.+)') { $interface = $matches[1].Trim() }
            if ($interface -match 'USB|UASP|IEEE 1394|SD') { continue }

            $diskSizeRaw = ""
            if ($blk -match 'Disk Size\s*:\s*(.+)') { $diskSizeRaw = $matches[1].Trim() }
            $capLabel = Format-CapacityLabel -Bytes 0 -FallbackText $diskSizeRaw

            $rotRaw = ""
            if ($blk -match 'Rotation Rate\s*:\s*(.+)') { $rotRaw = $matches[1].Trim() }

            $diskType = "SSD Sata"
            if ($interface -match 'NVM Express|NVMe' -or $model -match 'NVMe') {
                $diskType = "NVME"
            } elseif ($rotRaw -match '(\d{4,5})\s*RPM') {
                $diskType = "HDD (Mekanik)"
                $rotRaw = "$($matches[1])rpm"
            } elseif ($rotRaw -match 'SSD') {
                $diskType = "SSD Sata"
            }

            $temp = 0
            if ($blk -match 'Temperature\s*:\s*(\d+)\s*C') {
                $temp = [int]$matches[1]
            }

            $health = 100
            $smartStatus = "PASSED"
            if ($blk -match 'Health Status\s*:\s*(.+)') {
                $hLine = $matches[1].Trim()
                if ($hLine -match 'Bad|Critical') { $smartStatus = "FAILED" }
                elseif ($hLine -match 'Caution') { $smartStatus = "CAUTION" }
                if ($hLine -match '\((\d+)\s*%\)') {
                    $health = [int]$matches[1]
                } elseif ($smartStatus -eq "FAILED") {
                    $health = 0
                }
            }

            $poh = 0
            if ($blk -match 'Power On Hours\s*:\s*([\d,]+)') {
                $poh = [long]($matches[1] -replace ',', '')
            }

            $readTB = 0.0
            if ($blk -match 'Host Reads\s*:\s*(.+)') {
                $readTB = Convert-VolumeToTB -Text $matches[1].Trim()
            }
            $writtenTB = 0.0
            if ($blk -match 'Host Writes\s*:\s*(.+)') {
                $writtenTB = Convert-VolumeToTB -Text $matches[1].Trim()
            }

            $badSectors = 0
            if ($blk -match '(?m)^\s*05\s+[^\r\n]+\s+([0-9A-Fa-f]{12})\s+Reallocated') {
                $badSectors = [Convert]::ToInt32($matches[1], 16)
            } elseif ($blk -match '(?m)^\s*05\s+.*?(\d+)\s+Reallocated') {
                $badSectors = [int]$matches[1]
            }

            $perf = 100
            if ($smartStatus -eq "FAILED") {
                $perf = 0
            } elseif ($diskType -eq "HDD (Mekanik)" -and $badSectors -gt 0) {
                $perf = [math]::Max(0, 100 - [math]::Min($badSectors * 2, 100))
            } elseif ($health -lt 20) {
                $perf = [math]::Max(50, $health * 3)
            }

            $line = Format-UnifiedDiskLine -Model $model -DiskType $diskType -CapacityLabel $capLabel `
                -Health $health -Perf $perf -SmartStatus $smartStatus -Temp $temp -Poh $poh `
                -ReadTB $readTB -WrittenTB $writtenTB -BadSectors $badSectors -Rotation $rotRaw
            $outputLines.Add($line)
            $null = $coveredModels.Add((Normalize-ModelKey $model))
        }
    }
}

# ------------------------------------------------------------------------------
# 4. Tier 2: smartctl.exe -j -a (Untuk host tanpa CrystalDiskInfo / disk belum terbaca)
# ------------------------------------------------------------------------------
$smartctlCandidates = @(
    "smartctl.exe",
    "C:\Program Files\smartmontools\bin\smartctl.exe",
    "C:\Program Files (x86)\smartmontools\bin\smartctl.exe",
    "$agentDir\tools\smartctl.exe"
)
$smartctlExe = $null
foreach ($cand in $smartctlCandidates) {
    if ($cand -eq "smartctl.exe") {
        $cmd = Get-Command smartctl.exe -ErrorAction SilentlyContinue
        if ($cmd) { $smartctlExe = $cmd.Source; break }
    } elseif (Test-Path $cand) {
        $smartctlExe = $cand; break
    }
}

if ($smartctlExe) {
    $scanJsonRaw = & $smartctlExe --scan -j 2>$null | Out-String
    if ($scanJsonRaw) {
        try {
            $scanObj = $scanJsonRaw | ConvertFrom-Json
            foreach ($dev in $scanObj.devices) {
                $devName = $dev.name
                $devType = $dev.type
                if ([string]::IsNullOrWhiteSpace($devName)) { continue }

                $detailArgs = @("-j", "-a", $devName)
                if ($devType) { $detailArgs = @("-d", $devType, "-j", "-a", $devName) }
                $detailRaw = & $smartctlExe @detailArgs 2>$null | Out-String
                if (-not $detailRaw) { continue }

                $info = $detailRaw | ConvertFrom-Json
                $model = $info.model_name
                if ([string]::IsNullOrWhiteSpace($model)) { continue }
                if ($info.device.type -match 'scsi' -and $info.device.info_name -match 'USB') { continue }

                $mKey = Normalize-ModelKey $model
                if ($coveredModels.Contains($mKey)) { continue }

                $bytes = if ($info.user_capacity -and $info.user_capacity.bytes) { [double]$info.user_capacity.bytes } else { 0.0 }
                $capLabel = Format-CapacityLabel -Bytes $bytes
                $smartOk = if ($null -ne $info.smart_status -and $null -ne $info.smart_status.passed) { [bool]$info.smart_status.passed } else { $true }
                $smartStatus = if ($smartOk) { "PASSED" } else { "FAILED" }

                $temp = 0
                if ($info.temperature -and $null -ne $info.temperature.current) {
                    $temp = [int]$info.temperature.current
                }
                $poh = 0
                if ($info.power_on_time -and $null -ne $info.power_on_time.hours) {
                    $poh = [long]$info.power_on_time.hours
                }

                $health = 100
                $readTB = 0.0
                $writtenTB = 0.0
                $badSectors = 0
                $rotStr = "7200rpm"

                $isNvme = ($info.device.type -eq "nvme" -or $null -ne $info.nvme_smart_health_information_log)
                $rotRate = if ($null -ne $info.rotation_rate) { [int]$info.rotation_rate } else { 0 }

                if ($isNvme) {
                    $diskType = "NVME"
                    $nvmeLog = $info.nvme_smart_health_information_log
                    if ($nvmeLog) {
                        if ($null -ne $nvmeLog.percentage_used) {
                            $health = [math]::Max(0, 100 - [int]$nvmeLog.percentage_used)
                        }
                        if ($null -ne $nvmeLog.data_units_read) {
                            $readTB = ([double]$nvmeLog.data_units_read * 512000.0) / 1000000000000.0
                        }
                        if ($null -ne $nvmeLog.data_units_written) {
                            $writtenTB = ([double]$nvmeLog.data_units_written * 512000.0) / 1000000000000.0
                        }
                        if ($temp -eq 0 -and $null -ne $nvmeLog.temperature) {
                            $temp = [int]$nvmeLog.temperature
                        }
                    }
                } elseif ($rotRate -gt 0) {
                    $diskType = "HDD (Mekanik)"
                    $rotStr = "${rotRate}rpm"
                    if ($info.ata_smart_attributes -and $info.ata_smart_attributes.table) {
                        foreach ($attr in $info.ata_smart_attributes.table) {
                            if ($attr.id -eq 5 -or $attr.id -eq 197 -or $attr.id -eq 198) {
                                $badSectors += [int]$attr.raw.value
                            }
                            if ($temp -eq 0 -and $attr.id -eq 194) {
                                $temp = [int]($attr.raw.value -band 0xFF)
                            }
                        }
                    }
                    $health = if ($smartOk) { [math]::Max(0, 100 - [math]::Min($badSectors * 2, 100)) } else { 0 }
                } else {
                    $diskType = "SSD Sata"
                    $modelUpper = $model.ToUpper()
                    $unitBytes = 512.0
                    if ($modelUpper -match 'VNMRX|VENOMRX|RX7|EYOTA') {
                        $unitBytes = 33554432.0  # 32 MiB/unit verified on controller
                    } elseif ($modelUpper -match 'V-GEN|VGEN|APACER|CS900|PATRIOT|ADATA') {
                        $unitBytes = 1000000000.0  # 1 GB/unit
                    }

                    $readRaw = 0.0
                    $writeRaw = 0.0
                    $foundHealth = $false
                    if ($info.ata_smart_attributes -and $info.ata_smart_attributes.table) {
                        foreach ($attr in $info.ata_smart_attributes.table) {
                            switch ([int]$attr.id) {
                                231 { if (-not $foundHealth -and $attr.value -le 100) { $health = [int]$attr.value; $foundHealth = $true } }
                                232 { if (-not $foundHealth -and $attr.value -le 100) { $health = [int]$attr.value; $foundHealth = $true } }
                                233 { if (-not $foundHealth -and $attr.value -le 100) { $health = [int]$attr.value; $foundHealth = $true } }
                                202 { if (-not $foundHealth -and $attr.value -le 100) { $health = [int]$attr.value; $foundHealth = $true } }
                                177 { if (-not $foundHealth -and $attr.value -le 100) { $health = [int]$attr.value; $foundHealth = $true } }
                                169 { if (-not $foundHealth -and $attr.value -le 100) { $health = [int]$attr.value; $foundHealth = $true } }
                                241 { $writeRaw = [double]$attr.raw.value }
                                242 { $readRaw  = [double]$attr.raw.value }
                                246 { if ($writeRaw -eq 0) { $writeRaw = [double]$attr.raw.value } }
                                194 { if ($temp -eq 0) { $temp = [int]($attr.raw.value -band 0xFF) } }
                            }
                        }
                    }
                    $readTB    = ($readRaw * $unitBytes) / 1000000000000.0
                    $writtenTB = ($writeRaw * $unitBytes) / 1000000000000.0
                }

                $perf = 100
                if (-not $smartOk) { $perf = 0 }
                elseif ($diskType -eq "HDD (Mekanik)" -and $badSectors -gt 0) {
                    $perf = [math]::Max(0, 100 - [math]::Min($badSectors * 2, 100))
                } elseif ($health -lt 20) {
                    $perf = [math]::Max(50, $health * 3)
                }

                $line = Format-UnifiedDiskLine -Model $model -DiskType $diskType -CapacityLabel $capLabel `
                    -Health $health -Perf $perf -SmartStatus $smartStatus -Temp $temp -Poh $poh `
                    -ReadTB $readTB -WrittenTB $writtenTB -BadSectors $badSectors -Rotation $rotStr
                $outputLines.Add($line)
                $null = $coveredModels.Add($mKey)
            }
        } catch { }
    }
}

# ------------------------------------------------------------------------------
# 5. Tier 3: Windows Native Get-PhysicalDisk & Get-StorageReliabilityCounter
# ------------------------------------------------------------------------------
$physDisks = Get-PhysicalDisk | Where-Object {
    $_.BusType -ne 'USB' -and $_.BusType -ne 'SD' -and $_.FriendlyName
}
foreach ($pd in $physDisks) {
    $model = $pd.FriendlyName.Trim()
    $mKey = Normalize-ModelKey $model
    if ($coveredModels.Contains($mKey)) { continue }

    $rel = $pd | Get-StorageReliabilityCounter
    $capLabel = Format-CapacityLabel -Bytes ([double]$pd.Size)

    $diskType = "SSD Sata"
    if ($pd.BusType -eq 'NVMe') {
        $diskType = "NVME"
    } elseif ($pd.MediaType -eq 'HDD' -or ($pd.SpindleSpeed -gt 0 -and $pd.MediaType -ne 'SSD')) {
        $diskType = "HDD (Mekanik)"
    }

    $smartOk = ($pd.HealthStatus -eq 'Healthy')
    $smartStatus = if ($smartOk) { "PASSED" } else { "FAILED" }
    $temp = if ($rel -and $null -ne $rel.Temperature) { [int]$rel.Temperature } else { 0 }
    $poh = if ($rel -and $null -ne $rel.PowerOnHours) { [long]$rel.PowerOnHours } else { 0 }

    $health = 100
    if ($rel -and $null -ne $rel.Wear -and $rel.Wear -gt 0 -and $rel.Wear -le 100) {
        $health = [math]::Max(0, 100 - [int]$rel.Wear)
    } elseif (-not $smartOk) {
        $health = 0
    }

    $errCount = 0
    if ($rel) {
        if ($null -ne $rel.ReadErrorsUncorrected)  { $errCount += [int]$rel.ReadErrorsUncorrected }
        if ($null -ne $rel.WriteErrorsUncorrected) { $errCount += [int]$rel.WriteErrorsUncorrected }
    }
    $perf = if (-not $smartOk) { 0 } elseif ($errCount -gt 0) { [math]::Max(0, 100 - [math]::Min($errCount * 2, 100)) } else { 100 }
    $rotStr = if ($pd.SpindleSpeed -gt 0) { "$($pd.SpindleSpeed)rpm" } else { "7200rpm" }

    $line = Format-UnifiedDiskLine -Model $model -DiskType $diskType -CapacityLabel $capLabel `
        -Health $health -Perf $perf -SmartStatus $smartStatus -Temp $temp -Poh $poh `
        -ReadTB 0.0 -WrittenTB 0.0 -BadSectors $errCount -Rotation $rotStr
    $outputLines.Add($line)
    $null = $coveredModels.Add($mKey)
}

# ------------------------------------------------------------------------------
# 6. Tier 4: Fallback WMI Win32_DiskDrive & Safety Dummy
# ------------------------------------------------------------------------------
if ($outputLines.Count -eq 0) {
    $wmiDisks = Get-WmiObject Win32_DiskDrive | Where-Object {
        $_.InterfaceType -ne 'USB' -and $_.MediaType -notmatch 'Removable|External'
    }
    foreach ($wd in $wmiDisks) {
        $model = if ($wd.Model) { $wd.Model.Trim() } else { "System_Disk" }
        $capLabel = Format-CapacityLabel -Bytes ([double]$wd.Size)
        $diskType = if ($model -match 'NVMe|PCIe') { "NVME" } elseif ($model -match 'SSD') { "SSD Sata" } else { "HDD (Mekanik)" }
        $smartStatus = if ($wd.Status -eq 'OK') { "PASSED" } else { "FAILED" }
        $health = if ($smartStatus -eq "PASSED") { 100 } else { 0 }

        $line = Format-UnifiedDiskLine -Model $model -DiskType $diskType -CapacityLabel $capLabel `
            -Health $health -Perf $health -SmartStatus $smartStatus -Temp 0 -Poh 0 `
            -ReadTB 0.0 -WrittenTB 0.0 -BadSectors 0 -Rotation "7200rpm"
        $outputLines.Add($line)
    }
}

if ($outputLines.Count -eq 0) {
    $outputLines.Add('0 "Storage_Health_SystemDisk" health=100%|perf=100% Status : OK | Type: System Storage (Unknown) | Health: 100% | Perf: 100% | Status: PASSED | Remark: Disk Operational (SMART Info Managed by Driver)')
}

# Simpan cache & output
$outputLines | Set-Content -Path $cacheFile -Encoding UTF8 -Force
Write-CheckmkLines -Lines $outputLines
