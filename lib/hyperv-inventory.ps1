# hyperv-inventory.ps1 — run on each Hyper-V host to inventory its VMs.
#
# Prints host facts, disks, and — per VM — vCPUs, startup RAM, VHDX path/size/type
# (flagging differencing/checkpoint disks), and NIC switch + MAC + current IP.
# Use the MAC and MemGB/ProcessorCount columns to build the argument list for
# migrate-vm.sh. Run it over SSH, e.g.:
#
#   ssh Administrator@hyperv-a 'powershell -NoProfile -File -' < lib/hyperv-inventory.ps1
#
$ErrorActionPreference = 'SilentlyContinue'
"##HOST## " + $env:COMPUTERNAME
(Get-CimInstance Win32_OperatingSystem).Caption
(Get-CimInstance Win32_ComputerSystem) | Select-Object -ExpandProperty Model
"CPU: " + (Get-CimInstance Win32_Processor | Select-Object -First 1 -ExpandProperty Name)
"RAM_GB: " + [math]::Round((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory/1GB,1)

"##DISKS##"
Get-Volume | Where-Object {$_.DriveLetter} | Select-Object DriveLetter,FileSystemLabel,
  @{n='SizeGB';e={[math]::Round($_.Size/1GB,1)}},
  @{n='FreeGB';e={[math]::Round($_.SizeRemaining/1GB,1)}} |
  Format-Table -AutoSize | Out-String -Width 200

"##VMS##"
Get-VM | Sort-Object Name | Select-Object Name,State,Generation,ProcessorCount,
  @{n='MemGB';e={[math]::Round($_.MemoryStartup/1GB,1)}},
  @{n='Days';e={[math]::Round($_.Uptime.TotalDays,1)}},
  Version,IntegrationServicesState |
  Format-Table -AutoSize | Out-String -Width 220

"##DISKUSAGE##"
Get-VM | Sort-Object Name | ForEach-Object {
  $vm = $_
  Get-VMHardDiskDrive -VMName $vm.Name | ForEach-Object {
    $v = Get-VHD -Path $_.Path
    [PSCustomObject]@{
      VM     = $vm.Name
      FileGB = [math]::Round($v.FileSize/1GB,1)
      MaxGB  = [math]::Round($v.Size/1GB,1)
      Type   = $v.VhdType
      Parent = if ($v.ParentPath) {'DIFFERENCING'} else {''}
      Path   = $_.Path
    }
  }
} | Format-Table -AutoSize | Out-String -Width 260

"##NETWORK##"
Get-VM | Sort-Object Name | ForEach-Object {
  $vm = $_
  Get-VMNetworkAdapter -VMName $vm.Name | ForEach-Object {
    [PSCustomObject]@{
      VM     = $vm.Name
      Switch = $_.SwitchName
      MAC    = $_.MacAddress
      IP     = ($_.IPAddresses | Where-Object {$_ -notmatch ':'}) -join ','
    }
  }
} | Format-Table -AutoSize | Out-String -Width 200

"##REPLICATION##"
Get-VMReplication | Select-Object VMName,State,Mode,PrimaryServer,ReplicaServer,Health |
  Format-Table -AutoSize | Out-String -Width 200

"##SWITCHES##"
Get-VMSwitch | Select-Object Name,SwitchType,NetAdapterInterfaceDescription |
  Format-Table -AutoSize | Out-String -Width 200
"##END##"
