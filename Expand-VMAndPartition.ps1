<#
.SYNOPSIS
    End-to-end automation for expanding a VMware VMDK and extending the Windows guest partition.
#>

# 1. Ensure vCenter Connection
if (-not $Global:DefaultVIServer) {
    Write-Host "No active vCenter connection detected." -ForegroundColor Yellow
    $vCenter = Read-Host "Enter vCenter Server FQDN or IP"
    Connect-VIServer -Server $vCenter -ErrorAction Stop
}

# 2. Get Target VM
$vmName = Read-Host "`nEnter Target VM Name"
$vm = Get-VM -Name $vmName -ErrorAction SilentlyContinue

if (-not $vm) {
    Write-Host "Error: VM '$vmName' was not found in vCenter." -ForegroundColor Red
    exit
}

# 3. Check VMware Tools Health
$toolsStatus = $vm.Guest.ExtensionData.ToolsStatus
if ($toolsStatus -ne 'toolsOk' -and $toolsStatus -ne 'toolsOld') {
    Write-Host "`n[ERROR] VMware Tools is not running on '$vmName' (Status: $toolsStatus)." -ForegroundColor Red
    Write-Host "VMware Tools is required for this automated end-to-end script." -ForegroundColor Yellow
    exit
}

# 4. Check for Active Snapshots
$snapshots = Get-Snapshot -VM $vm
if ($snapshots) {
    Write-Host "`n[ERROR] VM '$vmName' has active snapshots! Expanding disks with snapshots present is unsupported." -ForegroundColor Red
    $snapshots | Select-Object Name, Created | Format-Table -AutoSize
    exit
}

# 5. Collect Guest Credentials for Invoke-VMScript
Write-Host "`nEnter Windows Guest Administrative Credentials for ${vmName}:" -ForegroundColor Cyan
$guestCreds = Get-Credential

# 6. Retrieve VMware Hard Disks
$vmDisks = Get-HardDisk -VM $vm
Write-Host "`nFetching Windows drive layout via VMware Tools..." -ForegroundColor Cyan

# Script to query Windows drive mappings inside guest
$getWindowsDisksScript = @"
Get-Partition | Where-Object DriveLetter -ne `$null | Select-Object DiskNumber, PartitionNumber, DriveLetter, @{N='SizeGB';E={[math]::Round(`$_.Size/1GB,2)}}
"@

try {
    $winPartitionResult = Invoke-VMScript -VM $vm -GuestCredential $guestCreds -ScriptType PowerShell -ScriptText $getWindowsDisksScript -ErrorAction Stop
    $winPartitions = $winPartitionResult.ScriptOutput | Out-String
} catch {
    Write-Host "`n[ERROR] Failed to execute query inside Windows guest. Check credentials/permissions." -ForegroundColor Red
    Write-Host $_.Exception.Message -ForegroundColor Red
    exit
}

# 7. Display Available Disks & Partition Mapping
Write-Host "`n==================================================" -ForegroundColor Cyan
Write-Host " AVAILABLE VMWARE HARD DISKS FOR: $vmName " -ForegroundColor Cyan
Write-Host "==================================================" -ForegroundColor Cyan
for ($i = 0; $i -lt $vmDisks.Count; $i++) {
    Write-Host " [$i] Name: $($vmDisks[$i].Name) | Size: $($vmDisks[$i].CapacityGB) GB | File: $($vmDisks[$i].Filename)"
}

Write-Host "`nDetected Windows Partitions inside Guest:" -ForegroundColor Yellow
Write-Host $winPartitions

# 8. Prompt for User Choices
$diskIndex = Read-Host "`nSelect VMware Disk Index to expand (e.g., 0, 1, 2)"
if ($diskIndex -notmatch '^\d+$' -or [int]$diskIndex -ge $vmDisks.Count) {
    Write-Host "Invalid disk selection. Exiting." -ForegroundColor Red
    exit
}
$selectedVmDisk = $vmDisks[[int]$diskIndex]

$driveLetter = Read-Host "Enter corresponding Windows Drive Letter to extend (e.g., C, F)"
$driveLetter = $driveLetter.Replace(":", "").Trim().ToUpper()

$newSizeGBInput = Read-Host "Enter NEW Total Capacity in GB (Current: $($selectedVmDisk.CapacityGB) GB)"
$targetCapacityGB = 0

if (-not [int]::TryParse($newSizeGBInput, [ref]$targetCapacityGB) -or $targetCapacityGB -le $selectedVmDisk.CapacityGB) {
    Write-Host "Error: New size must be a whole number strictly greater than current size ($($selectedVmDisk.CapacityGB) GB)." -ForegroundColor Red
    exit
}

# 9. Summary & Final Confirmation Prompt
Write-Host "`n==================================================" -ForegroundColor Yellow
Write-Host "        PENDING EXECUTION SUMMARY                 " -ForegroundColor Yellow
Write-Host "==================================================" -ForegroundColor Yellow
Write-Host " Target VM           : $($vm.Name)"
Write-Host " VMware Disk         : $($selectedVmDisk.Name) ($($selectedVmDisk.Filename))"
Write-Host " Current Size        : $($selectedVmDisk.CapacityGB) GB"
Write-Host " New Target Size     : $targetCapacityGB GB (+ $($targetCapacityGB - $selectedVmDisk.CapacityGB) GB)"
Write-Host " Target Windows Drive: ${driveLetter}:\"
Write-Host "--------------------------------------------------" -ForegroundColor Yellow
Write-Host " QUEUED ACTIONS:" -ForegroundColor Yellow
Write-Host "  1. Call VMware API to set $($selectedVmDisk.Name) capacity to $targetCapacityGB GB."
Write-Host "  2. Run 'Update-HostStorageCache' inside Windows via VMware Tools."
Write-Host "  3. Execute 'Resize-Partition' on drive ${driveLetter}:\ to max available size."
Write-Host "==================================================" -ForegroundColor Yellow

$confirm = Read-Host "`nAre you sure you want to execute ALL these changes now? (Y/N)"

# 10. Execution Phase
if ($confirm -eq 'Y' -or $confirm -eq 'y') {
    Write-Host "`n[Step 1/2] Expanding VMDK on Hypervisor..." -ForegroundColor Cyan
    try {
        Set-HardDisk -HardDisk $selectedVmDisk -CapacityGB $targetCapacityGB -Confirm:$false -ErrorAction Stop
        Write-Host "VMware VMDK expansion complete!" -ForegroundColor Green
    } catch {
        Write-Host "`n[ERROR] Failed to expand disk in VMware." -ForegroundColor Red
        Write-Host $_.Exception.Message -ForegroundColor Red
        exit
    }

    Write-Host "`n[Step 2/2] Rescanning storage and extending partition inside Windows..." -ForegroundColor Cyan
    
    # Guest script wrapped to bypass UAC restrictions on storage CIM providers
    $extendPartitionScript = @"
    Update-HostStorageCache
    `$maxSize = (Get-PartitionSupportedSize -DriveLetter $driveLetter).SizeMax
    Resize-Partition -DriveLetter $driveLetter -Size `$maxSize
    Get-Volume -DriveLetter $driveLetter | Select-Object DriveLetter, @{N='SizeGB';E={[math]::Round(`$_.Size/1GB, 2)}}
"@

    try {
        $execResult = Invoke-VMScript -VM $vm -GuestCredential $guestCreds -ScriptType PowerShell -ScriptText $extendPartitionScript -ErrorAction Stop
        
        # Check if the guest output contains permission denied errors
        if ($execResult.ScriptOutput -match "Access to a CIM resource was not available") {
            Write-Host "`n[WARNING] VMware disk was resized to $targetCapacityGB GB, but Windows blocked partition extension." -ForegroundColor Yellow
            Write-Host "The user '$($guestCreds.UserName)' lacks local elevation rights inside $vmName." -ForegroundColor Yellow
            Write-Host "To finish extending ${driveLetter}:\, log into $vmName via RDP as local Admin and run:" -ForegroundColor Cyan
            Write-Host "  Update-HostStorageCache" -ForegroundColor White
            Write-Host "  Resize-Partition -DriveLetter $driveLetter -Size (Get-PartitionSupportedSize -DriveLetter $driveLetter).SizeMax" -ForegroundColor White
        } else {
            Write-Host "`nSUCCESS: Windows partition extended successfully!" -ForegroundColor Green
            Write-Host "Updated Volume Information:" -ForegroundColor Green
            Write-Host $execResult.ScriptOutput
        }
    } catch {
        Write-Host "`n[ERROR] VMware expansion succeeded, but failed to extend partition inside Windows." -ForegroundColor Red
        Write-Host $_.Exception.Message -ForegroundColor Red
    }
} else {
    Write-Host "`nOperation cancelled. No changes were made to the VM or Windows." -ForegroundColor Yellow
}