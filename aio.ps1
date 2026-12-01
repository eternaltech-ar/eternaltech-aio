<#
  EternalTech AIO - preparación, optimización y prueba de PCs armadas.
  Compatible con Windows PowerShell 5.1 (Windows 10 y 11). Se ejecuta como administrador desde iniciar.cmd.

  Modos:
    iniciar.cmd            -> menú (elegís qué hacer, y en Programas qué instalar)
    iniciar.cmd -Auto      -> todo automático: diagnóstico, drivers, programas faltantes, optimización,
                              reinicio si hace falta, pruebas con Cinebench e informe.
#>
param([switch]$Auto, [switch]$Reanudar)

$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

# ------------------------------------------------------------------ salida por pantalla
function Titulo($t) { Write-Host ''; Write-Host ('=' * 70) -ForegroundColor DarkCyan; Write-Host "  $t" -ForegroundColor Cyan; Write-Host ('=' * 70) -ForegroundColor DarkCyan }
function Info($t)   { Write-Host "  $t" }
function Ok($t)     { Write-Host "  [OK] $t" -ForegroundColor Green }
function Aviso($t)  { Write-Host "  [!]  $t" -ForegroundColor Yellow }
function Falla($t)  { Write-Host "  [X]  $t" -ForegroundColor Red }


# ------------------------------------------------------------------ rutas
$Origen = $PSScriptRoot
$Base = 'C:\EternalTech\AIO'
$TareaReanudar = 'EternalTech AIO - reanudar'

function Es-Removible($ruta) {
    try {
        $letra = (Split-Path -Qualifier $ruta).TrimEnd(':')
        $vol = Get-Volume -DriveLetter $letra -ErrorAction Stop
        return $vol.DriveType -eq 'Removable'
    } catch { return $false }
}

# Si corre desde el pendrive, se copia al disco: así sobrevive a los reinicios aunque saques el USB.
if ($Origen -ne $Base) {
    New-Item -ItemType Directory -Force -Path $Base | Out-Null
    Copy-Item -Path (Join-Path $Origen '*') -Destination $Base -Recurse -Force -Exclude 'informes'
}
$CarpetaInformes = if (Es-Removible $Origen) { Join-Path $Origen 'informes' } else { Join-Path $Base 'informes' }
$ArchivoEstado = Join-Path $Base 'estado.json'
# Al reanudar después de un reinicio se usa la carpeta de informes del pendrive si sigue conectado.
if ($Reanudar -and (Test-Path $ArchivoEstado)) {
    $ci = (Get-Content -Raw -Encoding UTF8 $ArchivoEstado | ConvertFrom-Json).carpeta_informes
    if ($ci -and (Test-Path (Split-Path -Qualifier $ci))) { $CarpetaInformes = $ci }
}
New-Item -ItemType Directory -Force -Path $CarpetaInformes, (Join-Path $Base 'logs') | Out-Null

$Cfg = Get-Content -Raw -Encoding UTF8 (Join-Path $Base 'config.json') | ConvertFrom-Json
Start-Transcript -Path (Join-Path $Base ("logs\aio_{0:yyyyMMdd_HHmmss}.log" -f (Get-Date))) -Append | Out-Null


# ------------------------------------------------------------------ estado (sobrevive a reinicios)
$Estado = [ordered]@{ inicio = (Get-Date).ToString('s'); pasos = @(); hardware = $null; diagnostico = @();
                      drivers = @(); programas = @(); optimizacion = @(); pruebas = @(); undervolt = $null; reinicio_pendiente = $false; carpeta_informes = $CarpetaInformes }
if ($Reanudar -and (Test-Path $ArchivoEstado)) {
    $prev = Get-Content -Raw -Encoding UTF8 $ArchivoEstado | ConvertFrom-Json
    foreach ($p in $prev.PSObject.Properties) { if ($p.Name -ne 'carpeta_informes') { $Estado[$p.Name] = $p.Value } }
    $Estado.pasos = @($Estado.pasos)
}
function Guardar-Estado { $Estado | ConvertTo-Json -Depth 8 | Set-Content -Encoding UTF8 $ArchivoEstado }
function Paso-Hecho($p) { return @($Estado.pasos) -contains $p }
function Marcar-Paso($p) { $Estado.pasos = @(@($Estado.pasos) + $p | Select-Object -Unique); Guardar-Estado }

# ================================================================== 1. HARDWARE Y DIAGNÓSTICO
function Obtener-VRAM {
    # AdapterRAM de WMI se corta en 4 GB; el registro tiene el valor real.
    $res = @{}
    Get-ChildItem 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}' -ErrorAction SilentlyContinue |
        ForEach-Object {
            $p = Get-ItemProperty $_.PSPath -ErrorAction SilentlyContinue
            if ($p -and $p.DriverDesc -and $p.'HardwareInformation.qwMemorySize') {
                $res[$p.DriverDesc] = [math]::Round([double]$p.'HardwareInformation.qwMemorySize' / 1GB, 1)
            }
        }
    return $res
}

function Obtener-Hardware {
    $cpu = Get-CimInstance Win32_Processor | Select-Object -First 1
    $mb = Get-CimInstance Win32_BaseBoard
    $bios = Get-CimInstance Win32_BIOS
    $os = Get-CimInstance Win32_OperatingSystem
    $vram = Obtener-VRAM
    $ram = @(Get-CimInstance Win32_PhysicalMemory | ForEach-Object {
        [ordered]@{ slot = $_.DeviceLocator; gb = [math]::Round($_.Capacity / 1GB); fabricante = "$($_.Manufacturer)".Trim()
                    modelo = "$($_.PartNumber)".Trim(); mhz_nominal = $_.Speed; mhz_actual = $_.ConfiguredClockSpeed }
    })
    $gpus = @(Get-CimInstance Win32_VideoController | ForEach-Object {
        [ordered]@{ nombre = $_.Name; driver = $_.DriverVersion; vram_gb = $vram[$_.Name]
                    activa = [bool]$_.CurrentHorizontalResolution
                    resolucion = if ($_.CurrentHorizontalResolution) { "$($_.CurrentHorizontalResolution)x$($_.CurrentVerticalResolution)" } else { $null }
                    hz_actual = $_.CurrentRefreshRate; hz_max = $_.MaxRefreshRate }
    })
    $discos = @(Get-PhysicalDisk | ForEach-Object {
        [ordered]@{ nombre = $_.FriendlyName; tipo = "$($_.MediaType)"; bus = "$($_.BusType)"
                    gb = [math]::Round($_.Size / 1GB); salud = "$($_.HealthStatus)" }
    })
    $activado = $null
    try {
        $lic = Get-CimInstance SoftwareLicensingProduct -Filter "PartialProductKey IS NOT NULL AND Name LIKE 'Windows%'" -ErrorAction Stop | Select-Object -First 1
        $activado = ($lic.LicenseStatus -eq 1)
    } catch {}
    $secure = $null; try { $secure = Confirm-SecureBootUEFI -ErrorAction Stop } catch {}
    $tpm = $null; try { $t = Get-Tpm -ErrorAction Stop; $tpm = [bool]($t.TpmPresent -and $t.TpmReady) } catch {}
    return [ordered]@{
        equipo = $env:COMPUTERNAME
        serie = "$($bios.SerialNumber)".Trim()
        cpu = "$($cpu.Name)".Trim(); nucleos = $cpu.NumberOfCores; hilos = $cpu.NumberOfLogicalProcessors
        fabricante_cpu = if ($cpu.Manufacturer -match 'AMD') { 'AMD' } elseif ($cpu.Manufacturer -match 'Intel') { 'Intel' } else { "$($cpu.Manufacturer)" }
        mother = ("{0} {1}" -f $mb.Manufacturer, $mb.Product).Trim()
        bios = ("{0} ({1:yyyy-MM-dd})" -f $bios.SMBIOSBIOSVersion, $bios.ReleaseDate)
        ram_total_gb = [math]::Round(($ram | Measure-Object -Property gb -Sum).Sum)
        ram = $ram; gpus = $gpus; discos = $discos
        windows = ("{0} (compilación {1})" -f $os.Caption, $os.BuildNumber)
        activado = $activado; secure_boot = $secure; tpm = $tpm
    }
}

function Es-Notebook {
    # Tipos de chasis portátiles (SMBIOS) o batería presente
    $tipos = @((Get-CimInstance Win32_SystemEnclosure -ErrorAction SilentlyContinue).ChassisTypes)
    if ($tipos | Where-Object { $_ -in 8, 9, 10, 11, 12, 14, 18, 21, 30, 31, 32 }) { return $true }
    return [bool](Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue)
}

function Es-GpuDedicada($nombre) {
    if ($nombre -match 'NVIDIA|GeForce|RTX|GTX|Quadro') { return $true }
    if ($nombre -match 'Radeon' -and $nombre -match 'RX|PRO W|Vega 56|Vega 64') { return $true }
    if ($nombre -match 'Intel.*Arc' -and $nombre -notmatch 'Graphics$') { return $true }
    return $false
}

function Fabricante-Gpu($hw) {
    $g = @($hw.gpus | Where-Object { Es-GpuDedicada $_.nombre }) | Select-Object -First 1
    if (-not $g) { return $null }
    if ($g.nombre -match 'NVIDIA|GeForce|RTX|GTX|Quadro') { return 'NVIDIA' }
    if ($g.nombre -match 'Radeon') { return 'AMD' }
    return 'Intel'
}

# ------------------------------------------------------------------ CrystalDiskInfo (salud SMART de los discos)
function Ruta-CrystalDiskInfo {
    $c = Get-ChildItem (Join-Path $Base 'herramientas\crystaldiskinfo') -Filter 'DiskInfo64.exe' -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($c) { return $c.FullName }
    foreach ($p in "$env:ProgramFiles\CrystalDiskInfo\DiskInfo64.exe", "${env:ProgramFiles(x86)}\CrystalDiskInfo\DiskInfo64.exe") { if (Test-Path $p) { return $p } }
    # Si no está en el pendrive ni instalado, se instala con winget
    if ((Descargas-Activas) -and (Hay-Internet) -and (Asegurar-Winget)) {
        Info 'Instalando CrystalDiskInfo...'
        & winget install --id CrystalDewWorld.CrystalDiskInfo -e --silent --accept-package-agreements --accept-source-agreements --disable-interactivity 2>&1 | Out-Null
        foreach ($p in "$env:ProgramFiles\CrystalDiskInfo\DiskInfo64.exe", "${env:ProgramFiles(x86)}\CrystalDiskInfo\DiskInfo64.exe") { if (Test-Path $p) { return $p } }
    }
    return $null
}

function CrystalDisk {
    # "DiskInfo64.exe /CopyExit" escribe DiskInfo.txt (informe completo) en su carpeta y se cierra
    $exe = Ruta-CrystalDiskInfo
    if (-not $exe) { Aviso 'No está CrystalDiskInfo (herramientas\crystaldiskinfo): se usa solo la salud que informa Windows.'; return @() }
    $txt = Join-Path (Split-Path $exe) 'DiskInfo.txt'
    Remove-Item $txt -ErrorAction SilentlyContinue
    Start-Process -FilePath $exe -ArgumentList '/CopyExit' -Wait -WindowStyle Hidden
    if (-not (Test-Path $txt)) { Aviso 'CrystalDiskInfo no generó el informe.'; return @() }
    Copy-Item $txt (Join-Path $Base ("logs\DiskInfo_{0:yyyyMMdd_HHmmss}.txt" -f (Get-Date))) -Force
    $discos = New-Object System.Collections.ArrayList
    $actual = $null
    foreach ($l in (Get-Content $txt)) {
        if ($l -match '^\s*\((\d+)\)\s+(.+?)\s*$' -and $l -notmatch ':') {
            $actual = [ordered]@{ modelo = $Matches[2]; salud = $null; porcentaje = $null; temp = $null; horas = $null; encendidos = $null
                                  escrito = $null; interfaz = $null; modo = $null; tamano = $null }
            [void]$discos.Add($actual); continue
        }
        if (-not $actual -or $l -notmatch '^\s*([^:]+?)\s*:\s*(.*)$') { continue }
        $k = $Matches[1]; $v = $Matches[2].Trim()
        switch -Regex ($k) {
            '^Health Status$'   { $actual.salud = ($v -replace '\s*\(.*$', ''); if ($v -match '(\d+)\s*%') { $actual.porcentaje = [int]$Matches[1] } }
            '^Temperature$'     { if ($v -match '^(\d+)') { $actual.temp = [int]$Matches[1] } }
            '^Power On Hours$'  { if ($v -match '(\d+)') { $actual.horas = [int]$Matches[1] } }
            '^Power On Count$'  { if ($v -match '(\d+)') { $actual.encendidos = [int]$Matches[1] } }
            '^Host Writes$'     { $actual.escrito = $v }
            '^Interface$'       { $actual.interfaz = $v }
            '^Transfer Mode$'   { $actual.modo = $v }
            '^Disk Size$'       { $actual.tamano = $v }
        }
    }
    return @($discos)
}

function Diagnostico {
    Titulo 'Diagnóstico del equipo'
    $hw = Obtener-Hardware
    $Estado.hardware = $hw
    $h = New-Object System.Collections.ArrayList
    function Hallazgo($nivel, $texto) { [void]$h.Add([ordered]@{ nivel = $nivel; texto = $texto }) }

    Info "CPU:     $($hw.cpu) ($($hw.nucleos) núcleos / $($hw.hilos) hilos)"
    Info "Mother:  $($hw.mother)  -  BIOS $($hw.bios)"
    Info "RAM:     $($hw.ram_total_gb) GB en $(@($hw.ram).Count) módulo(s)"
    foreach ($g in $hw.gpus) { Info "GPU:     $($g.nombre)  (driver $($g.driver))" }
    foreach ($d in $hw.discos) { Info "Disco:   $($d.nombre)  $($d.gb) GB  $($d.bus)  salud: $($d.salud)" }
    Info "Windows: $($hw.windows)"

    # RAM: XMP/EXPO y canales
    foreach ($m in $hw.ram) {
        if ($m.mhz_nominal -and $m.mhz_actual -and $m.mhz_actual -lt $m.mhz_nominal) {
            Hallazgo 'aviso' "La RAM ($($m.slot)) trabaja a $($m.mhz_actual) MHz y soporta $($m.mhz_nominal) MHz: activar XMP/EXPO en el BIOS."
            break
        }
    }
    $actual = ($hw.ram | Select-Object -First 1).mhz_actual
    if ($actual -in 2133, 2400, 4800 -and -not ($h | Where-Object { $_.texto -match 'XMP' })) { Hallazgo 'aviso' "La RAM corre a $actual MHz (velocidad base JEDEC): revisar que XMP/EXPO esté activado." }
    if (@($hw.ram).Count -eq 1) { Hallazgo 'aviso' 'Hay un solo módulo de RAM: trabaja en un canal (menos rendimiento, sobre todo con video integrado).' }
    elseif (@($hw.ram).Count -eq 2) {
        $slots = ($hw.ram | ForEach-Object { $_.slot }) -join ' '
        Hallazgo 'info' "RAM en las ranuras: $slots (para doble canal suelen ir en A2 y B2; ver manual del mother)."
    }

    # Video: monitor en la placa dedicada y frecuencia de refresco
    $dedicadas = @($hw.gpus | Where-Object { Es-GpuDedicada $_.nombre })
    if ($dedicadas.Count -gt 0) {
        $activaIntegrada = @($hw.gpus | Where-Object { $_.activa -and -not (Es-GpuDedicada $_.nombre) })
        if ($activaIntegrada.Count -gt 0 -and -not ($dedicadas | Where-Object { $_.activa })) {
            Hallazgo 'error' 'El monitor está conectado al video integrado del mother y no a la placa de video.'
        }
    }
    foreach ($g in ($hw.gpus | Where-Object { $_.activa })) {
        if ($g.hz_max -and $g.hz_actual -and $g.hz_actual -lt $g.hz_max -and $g.hz_max -le 360) {
            Hallazgo 'aviso' "El monitor está a $($g.hz_actual) Hz y la salida permite $($g.hz_max) Hz: subir la frecuencia en Configuración > Pantalla > Pantalla avanzada."
        }
        if (-not $g.driver -or $g.nombre -match 'Microsoft Basic') { Hallazgo 'error' "Falta el driver de video ($($g.nombre))." }
    }

    # Discos: salud SMART con CrystalDiskInfo (y la de Windows como respaldo)
    $cdi = CrystalDisk
    $hw.crystaldisk = $cdi
    foreach ($d in $cdi) {
        $det = "$($d.modelo): $($d.salud)$(if ($d.porcentaje) { " ($($d.porcentaje) %)" }), $(Fmt $d.temp ' °C'), $($d.horas) h de uso, $($d.encendidos) encendidos"
        switch -Regex ("$($d.salud)") {
            'Good|Bueno'      { Hallazgo 'ok' "Disco $det" }
            'Caution|Precau'  { Hallazgo 'aviso' "Disco con advertencia - $det" }
            'Bad|Malo'        { Hallazgo 'error' "Disco en mal estado - $det" }
            default           { Hallazgo 'info' "Disco $det" }
        }
        if ($d.horas -gt [int]$Cfg.discos.horas_max_nuevo) { Hallazgo 'aviso' "$($d.modelo) tiene $($d.horas) horas de uso: no es un disco nuevo." }
        if ($d.temp -gt [int]$Cfg.discos.temp_max) { Hallazgo 'aviso' "$($d.modelo) está a $($d.temp) °C en reposo: revisar disipador o flujo de aire." }
        # Modo de transferencia "actual | máximo": si el actual es menor, está en un puerto o slot más lento
        if ($d.modo -match '^\s*(.+?)\s*\|\s*(.+?)\s*$' -and $Matches[1] -ne $Matches[2] -and $Matches[1] -notmatch '----') {
            Hallazgo 'aviso' "$($d.modelo) trabaja en $($Matches[1]) y soporta $($Matches[2]): revisar slot M.2 / puerto SATA o cable."
        }
    }
    if ($cdi.Count -eq 0) {
        foreach ($d in $hw.discos) { if ($d.salud -and $d.salud -ne 'Healthy') { Hallazgo 'error' "El disco $($d.nombre) informa salud '$($d.salud)'." } }
    }

    # Dispositivos sin driver o con error
    $malos = @(Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue | Where-Object { $_.Status -in 'Error', 'Degraded', 'Unknown' })
    foreach ($d in $malos) { Hallazgo 'error' "Dispositivo con problema: $($d.FriendlyName) [$($d.Class)] - $($d.Status)" }
    if ($malos.Count -eq 0) { Hallazgo 'ok' 'Todos los dispositivos tienen driver.' }

    # Windows
    if ($hw.activado -eq $false) { Hallazgo 'aviso' 'Windows no está activado.' }
    if ($hw.secure_boot -eq $false) { Hallazgo 'info' 'Secure Boot desactivado.' }
    if ($hw.tpm -eq $false) { Hallazgo 'aviso' 'TPM no disponible o no listo (necesario para Windows 11): activar fTPM/PTT en el BIOS.' }

    # Suspensión: en notebooks tiene que funcionar sí o sí
    $sus = Verificar-Suspension (Es-Notebook)
    Hallazgo $sus.nivel $sus.texto

    foreach ($x in $h) {
        switch ($x.nivel) { 'error' { Falla $x.texto } 'aviso' { Aviso $x.texto } 'ok' { Ok $x.texto } default { Info $x.texto } }
    }
    $Estado.diagnostico = @($h)
    Guardar-Estado
}

# ================================================================== 2. DRIVERS
function Drivers {
    Titulo 'Drivers'
    if (-not $Estado.hardware) { $Estado.hardware = Obtener-Hardware }
    $hw = $Estado.hardware
    $res = New-Object System.Collections.ArrayList

    # a) .inf del pendrive (red, wifi...) para tener internet en equipos sin driver de red
    $carpetaInf = Join-Path $Base 'herramientas\drivers'
    if (Test-Path $carpetaInf) {
        Info 'Instalando drivers del pendrive (.inf)...'
        $salida = & pnputil.exe /add-driver (Join-Path $carpetaInf '*.inf') /subdirs /install 2>&1
        $n = @($salida | Select-String -Pattern 'added|agregado|Added driver').Count
        Ok "Drivers del pendrive procesados ($n paquetes)."
        [void]$res.Add([ordered]@{ origen = 'pendrive (.inf)'; resultado = "$n paquetes" })
    }

    # b) instaladores (chipset, video) que estén en herramientas\instaladores
    $carpetaInst = Join-Path $Base 'herramientas\instaladores'
    $gpuFab = Fabricante-Gpu $hw
    foreach ($i in @($Cfg.drivers.instaladores)) {
        if ($i.si_cpu -and $i.si_cpu -ne $hw.fabricante_cpu) { continue }
        if ($i.si_gpu -and $i.si_gpu -ne $gpuFab) { continue }
        $arch = Get-ChildItem -Path $carpetaInst -Filter $i.archivo -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if (-not $arch) { continue }
        Info "Instalando $($arch.Name)..."
        $p = Start-Process -FilePath $arch.FullName -ArgumentList $i.argumentos -Wait -PassThru
        if ($p.ExitCode -in 0, 3010, 1641) { Ok "$($arch.Name) instalado."; if ($p.ExitCode -ne 0) { $Estado.reinicio_pendiente = $true } }
        else { Aviso "$($arch.Name) terminó con código $($p.ExitCode)." }
        [void]$res.Add([ordered]@{ origen = $arch.Name; resultado = "código $($p.ExitCode)" })
    }

    # c) Windows Update (solo drivers)
    if ($Cfg.drivers.windows_update) {
        if (-not (Hay-Internet)) { Aviso 'Sin internet: se saltea la búsqueda de drivers en Windows Update.' }
        else {
            Info 'Buscando drivers en Windows Update (puede tardar varios minutos)...'
            try {
                $sesion = New-Object -ComObject Microsoft.Update.Session
                $buscador = $sesion.CreateUpdateSearcher()
                $encontrados = $buscador.Search("IsInstalled=0 and Type='Driver' and IsHidden=0").Updates
                if ($encontrados.Count -eq 0) { Ok 'Windows Update no tiene drivers pendientes.' }
                else {
                    $col = New-Object -ComObject Microsoft.Update.UpdateColl
                    foreach ($u in $encontrados) { Info "  - $($u.Title)"; if (-not $u.EulaAccepted) { $u.AcceptEula() }; [void]$col.Add($u) }
                    $desc = $sesion.CreateUpdateDownloader(); $desc.Updates = $col; [void]$desc.Download()
                    $inst = $sesion.CreateUpdateInstaller(); $inst.Updates = $col; $r = $inst.Install()
                    for ($k = 0; $k -lt $col.Count; $k++) {
                        $codigo = $r.GetUpdateResult($k).ResultCode   # 2 = correcto, 3 = con errores, 4 = falló
                        [void]$res.Add([ordered]@{ origen = 'Windows Update'; resultado = $col.Item($k).Title + $(if ($codigo -eq 2) { '' } else { " (código $codigo)" }) })
                    }
                    if ($r.RebootRequired) { $Estado.reinicio_pendiente = $true }
                    Ok "Windows Update: $($col.Count) driver(s) instalados."
                }
            } catch { Falla "Windows Update: $($_.Exception.Message)" }
        }
    }
    $Estado.drivers = @($res)
    Guardar-Estado
}

# ================================================================== 3. PROGRAMAS (winget)
function Hay-Internet {
    try { if (Test-Connection -ComputerName 1.1.1.1 -Count 1 -Quiet -ErrorAction Stop) { return $true } } catch {}
    try { $r = Invoke-WebRequest -Uri 'http://www.msftconnecttest.com/connecttest.txt' -UseBasicParsing -TimeoutSec 8; return ($r.StatusCode -eq 200) } catch { return $false }
}

function Asegurar-Winget {
    if (Get-Command winget -ErrorAction SilentlyContinue) { return $true }
    Info 'winget no está disponible; intentando registrarlo...'
    try { Add-AppxPackage -RegisterByFamilyName -MainPackage Microsoft.DesktopAppInstaller_8wekyb3d8bbwe -ErrorAction Stop } catch {}
    if (Get-Command winget -ErrorAction SilentlyContinue) { return $true }
    # Instalador guardado en el pendrive: herramientas\winget\ (msixbundle + dependencias .appx)
    $carp = Join-Path $Base 'herramientas\winget'
    if (Test-Path $carp) {
        Get-ChildItem $carp -Filter *.appx | ForEach-Object { try { Add-AppxPackage $_.FullName -ErrorAction Stop } catch {} }
        Get-ChildItem $carp -Filter *.msixbundle | ForEach-Object { try { Add-AppxPackage $_.FullName -ErrorAction Stop } catch {} }
    }
    $env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' + [Environment]::GetEnvironmentVariable('Path', 'User') + ";$env:LOCALAPPDATA\Microsoft\WindowsApps"
    return [bool](Get-Command winget -ErrorAction SilentlyContinue)
}

function Programas-Instalados {
    # winget export lista los programas instalados que winget reconoce, con su ID exacto.
    $tmp = Join-Path $env:TEMP 'et_winget.json'
    Remove-Item $tmp -ErrorAction SilentlyContinue
    & winget export -o $tmp --accept-source-agreements --disable-interactivity 2>&1 | Out-Null
    $ids = @{}
    if (Test-Path $tmp) {
        $j = Get-Content -Raw $tmp | ConvertFrom-Json
        foreach ($s in $j.Sources) { foreach ($p in $s.Packages) { $ids[$p.PackageIdentifier.ToLower()] = $true } }
    }
    return $ids
}

function Instalar-Lista($lista) {
    $res = New-Object System.Collections.ArrayList
    foreach ($p in $lista) {
        Info "Instalando $($p.nombre)..."
        & winget install --id $p.id -e --silent --accept-package-agreements --accept-source-agreements --disable-interactivity 2>&1 | Out-Null
        $c = $LASTEXITCODE
        # 0 ok; -1978335189 / -1978335135 = ya instalado / sin actualización aplicable
        if ($c -eq 0) { Ok "$($p.nombre) instalado."; $r = 'instalado' }
        elseif ($c -in -1978335189, -1978335135) { Ok "$($p.nombre) ya estaba instalado."; $r = 'ya estaba' }
        elseif ($c -in 3010, 1641) { Ok "$($p.nombre) instalado (pide reinicio)."; $r = 'instalado'; $Estado.reinicio_pendiente = $true }
        else { Falla "$($p.nombre): error $c"; $r = "error $c" }
        [void]$res.Add([ordered]@{ nombre = $p.nombre; id = $p.id; resultado = $r })
    }
    return @($res)
}

function Office-Instalado {
    foreach ($r in "$env:ProgramFiles\Microsoft Office\root\Office16\WINWORD.EXE", "${env:ProgramFiles(x86)}\Microsoft Office\root\Office16\WINWORD.EXE") {
        if (Test-Path $r) { return $true }
    }
    return $false
}

function Instalar-Office {
    $o = $Cfg.office
    if (-not $o -or -not $o.instalar) { return }
    if (Office-Instalado) { Ok 'Office ya está instalado.'; return }
    Info 'Descargando el instalador de Office (Microsoft 365 Apps, español, 64 bits)...'
    $exe = Join-Path $env:TEMP 'OfficeSetup.exe'
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        Invoke-WebRequest -Uri $o.url -OutFile $exe -UseBasicParsing
        Info 'Instalando Office (tarda varios minutos, se ve la ventana de progreso de Microsoft)...'
        Start-Process -FilePath $exe -Wait
        # el instalador de clic para ejecutar termina antes que la instalación: se espera a que aparezca Word
        for ($i = 0; $i -lt 90 -and -not (Office-Instalado); $i++) { Start-Sleep -Seconds 10 }
        if (Office-Instalado) { Ok 'Office instalado.'; $r = 'instalado' } else { Aviso 'Office no terminó de instalarse todavía (revisar la ventana de Microsoft).'; $r = 'pendiente' }
    } catch { Falla "Office: $($_.Exception.Message)"; $r = 'error' }
    $Estado.programas = @(@($Estado.programas) + [ordered]@{ nombre = 'Microsoft Office'; id = 'office'; resultado = $r })
    Guardar-Estado
}

function Programas([switch]$Automatico) {
    Titulo 'Programas'
    if (-not (Hay-Internet)) { Falla 'Sin internet: no se pueden instalar programas.'; return }
    Instalar-Office
    if (-not (Asegurar-Winget)) { Falla 'No se pudo habilitar winget (actualizar "Instalador de aplicación" desde Microsoft Store).'; return }
    Info 'Revisando qué está instalado...'
    $inst = Programas-Instalados
    if (-not $Estado.hardware) { $Estado.hardware = Obtener-Hardware }
    $notebook = Es-Notebook
    $dedicada = [bool](Fabricante-Gpu $Estado.hardware)
    $todos = @($Cfg.programas | Where-Object {
        -not ($_.solo_gpu_dedicada -and -not $dedicada) -and -not ($_.omitir_notebook -and $notebook) })
    if ($notebook) { Info 'Es una notebook: no se instalan MSI Afterburner ni RivaTuner.' }
    elseif (-not $dedicada) { Info 'Sin placa de video dedicada: no se instalan MSI Afterburner ni RivaTuner.' }

    if ($Automatico) {
        $elegidos = @($todos | Where-Object { $_.auto -and -not $inst[$_.id.ToLower()] })
        $ya = @($todos | Where-Object { $_.auto -and $inst[$_.id.ToLower()] })
        foreach ($p in $ya) { Ok "$($p.nombre) ya está instalado." }
    } else {
        $elegidos = Menu-Programas $todos $inst
    }
    if (@($elegidos).Count -eq 0) { Info 'Nada para instalar.'; return }
    $r = Instalar-Lista $elegidos
    $Estado.programas = @(@($Estado.programas) + $r)
    Guardar-Estado
}

function Menu-Programas($todos, $inst) {
    $marcados = @{}
    for ($i = 0; $i -lt $todos.Count; $i++) { if ($todos[$i].auto -and -not $inst[$todos[$i].id.ToLower()]) { $marcados[$i] = $true } }
    while ($true) {
        Write-Host ''
        $grupo = ''
        for ($i = 0; $i -lt $todos.Count; $i++) {
            $p = $todos[$i]
            if ($p.grupo -ne $grupo) { $grupo = $p.grupo; Write-Host "  -- $grupo --" -ForegroundColor DarkGray }
            $ya = $inst[$p.id.ToLower()]
            $marca = if ($ya) { '[instalado]' } elseif ($marcados[$i]) { '[X]' } else { '[ ]' }
            $color = if ($ya) { 'DarkGray' } elseif ($marcados[$i]) { 'Green' } else { 'Gray' }
            Write-Host ("  {0,2}. {1,-12} {2}" -f ($i + 1), $marca, $p.nombre) -ForegroundColor $color
        }
        Write-Host ''
        Write-Host '  Números separados por coma para marcar/desmarcar (ej: 3,5,12)'
        Write-Host '  g:NOMBRE marca un grupo (ej: g:juegos)   I = instalar lo marcado   0 = volver'
        $r = (Read-Host '  Opción').Trim()
        if ($r -eq '0') { return @() }
        if ($r -match '^[iI]$') { return @($marcados.Keys | Sort-Object | ForEach-Object { $todos[$_] }) }
        if ($r -match '^g:(.+)$') {
            $g = $Matches[1].Trim()
            for ($i = 0; $i -lt $todos.Count; $i++) { if ($todos[$i].grupo -eq $g -and -not $inst[$todos[$i].id.ToLower()]) { $marcados[$i] = $true } }
            continue
        }
        foreach ($n in ($r -split '[,\s]+' | Where-Object { $_ -match '^\d+$' })) {
            $k = [int]$n - 1
            if ($k -ge 0 -and $k -lt $todos.Count -and -not $inst[$todos[$k].id.ToLower()]) {
                if ($marcados[$k]) { $marcados.Remove($k) } else { $marcados[$k] = $true }
            }
        }
    }
}

# ================================================================== 4. OPTIMIZACIÓN DE WINDOWS
# Ajustes tomados de APBOptimizer / WinUtil (Chris Titus) más los propios. Cada uno se prende o apaga en
# config.json -> optimizacion.ajustes. Los de energía se separan en escritorio y notebook: en las notebooks
# la suspensión y la hibernación tienen que funcionar siempre.

function Reg-Set($ruta, $nombre, $valor, $tipo = 'DWord') {
    if (-not (Test-Path $ruta)) { New-Item -Path $ruta -Force | Out-Null }
    New-ItemProperty -Path $ruta -Name $nombre -Value $valor -PropertyType $tipo -Force | Out-Null
}
function Reg-Del($ruta, $nombre) { Remove-ItemProperty -Path $ruta -Name $nombre -ErrorAction SilentlyContinue }
function Reg-Or($ruta, $nombre, $bits) {
    # Para DisabledComponents de IPv6: combina los bits de varios ajustes en lugar de pisarlos
    $act = 0; try { $act = [int](Get-ItemPropertyValue -Path $ruta -Name $nombre -ErrorAction Stop) } catch {}
    Reg-Set $ruta $nombre ($act -bor $bits)
}

function Servicio-Modo($nombre, $modo) {
    # $modo: Disabled o Manual. Si Set-Service no puede (servicios protegidos), se cambia en el registro.
    $s = Get-Service -Name $nombre -ErrorAction SilentlyContinue
    if (-not $s) { return }
    if ($modo -eq 'Disabled' -and $s.Status -ne 'Stopped') { Stop-Service -Name $nombre -Force -ErrorAction SilentlyContinue }
    try { Set-Service -Name $nombre -StartupType $modo -ErrorAction Stop }
    catch { Reg-Set "HKLM:\SYSTEM\CurrentControlSet\Services\$nombre" 'Start' $(if ($modo -eq 'Disabled') { 4 } else { 3 }) }
}

function Tarea-Off($ruta, $nombre) {
    Get-ScheduledTask -TaskPath $ruta -ErrorAction SilentlyContinue | Where-Object { $_.TaskName -like $nombre } |
        ForEach-Object { Disable-ScheduledTask -TaskPath $_.TaskPath -TaskName $_.TaskName -ErrorAction SilentlyContinue | Out-Null }
}

function Quitar-Appx($nombres) {
    $n = 0
    $prov = @(Get-AppxProvisionedPackage -Online -ErrorAction SilentlyContinue)
    foreach ($x in @($nombres)) {
        foreach ($pk in @(Get-AppxPackage -AllUsers -Name $x -ErrorAction SilentlyContinue)) {
            try { Remove-AppxPackage -Package $pk.PackageFullName -AllUsers -ErrorAction Stop; $n++ } catch {}
        }
        $prov | Where-Object { $_.DisplayName -like $x } |
            ForEach-Object { try { Remove-AppxProvisionedPackage -Online -PackageName $_.PackageName -ErrorAction Stop | Out-Null } catch {} }
    }
    return $n
}

function Pcfg {
    $sal = & powercfg.exe @args 2>&1
    if ($LASTEXITCODE -ne 0) { throw "powercfg $($args -join ' '): $(($sal | Out-String).Trim())" }
    return $sal
}

# ------------------------------------------------------------------ suspensión: qué estados soporta el equipo
function Estados-Suspension {
    # GetPwrCapabilities no depende del idioma de Windows (powercfg /a sí).
    if (-not ('EternalTech.Pwr' -as [type])) {
        Add-Type -Namespace EternalTech -Name Pwr -MemberDefinition '[DllImport("powrprof.dll")] public static extern bool GetPwrCapabilities([Out] byte[] c);'
    }
    $b = New-Object byte[] 128
    if (-not [EternalTech.Pwr]::GetPwrCapabilities($b)) { return $null }
    # Desplazamientos de SYSTEM_POWER_CAPABILITIES: 2 tapa, 5 S3, 6 S4 (hibernación), 8 archivo de hibernación, 20 AoAc (Modern Standby)
    return [ordered]@{ tapa = [bool]$b[2]; s3 = [bool]$b[5]; s4 = [bool]$b[6]; hiberfil = [bool]$b[8]; s0 = [bool]$b[20] }
}

function Verificar-Suspension($notebook) {
    $c = $null
    try { $c = Estados-Suspension } catch {}
    if (-not $c) { return [ordered]@{ nivel = 'info'; texto = 'No se pudo consultar qué modos de suspensión soporta el equipo.' } }
    $modo = if ($c.s0) { 'Modern Standby (S0)' } elseif ($c.s3) { 'S3' } else { $null }
    if (-not $modo) {
        $causa = if (Get-CimInstance Win32_VideoController -ErrorAction SilentlyContinue | Where-Object { $_.Name -match 'Microsoft Basic' }) {
            ' Falta el driver de video (con el adaptador básico de Microsoft Windows no deja suspender).'
        } else { ' Revisar drivers de chipset y video, y que la suspensión no esté desactivada en el BIOS.' }
        return [ordered]@{ nivel = $(if ($notebook) { 'error' } else { 'aviso' }); texto = "La suspensión no está disponible en este equipo.$causa" }
    }
    if ($notebook -and -not $c.hiberfil) {
        return [ordered]@{ nivel = 'aviso'; texto = "Suspensión disponible ($modo), pero la hibernación está desactivada: con la batería agotada se apaga sin guardar." }
    }
    $hib = if ($c.hiberfil) { 'con hibernación' } else { 'sin hibernación' }
    return [ordered]@{ nivel = 'ok'; texto = "Suspensión disponible ($modo, $hib)." }
}

# ------------------------------------------------------------------ energía
function Plan-MaximoRendimiento {
    $lista = (& powercfg.exe /list) -join "`n"
    $m = [regex]::Match($lista, '([0-9a-fA-F-]{36})\s+\((M.{1,2}ximo rendimiento|Ultimate Performance)\)')
    if ($m.Success) { return $m.Groups[1].Value }
    $sal = (& powercfg.exe /duplicatescheme e9a42b02-d5df-448d-aa00-03f14749eb61 2>&1) -join ' '
    $m = [regex]::Match($sal, '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}')
    if ($LASTEXITCODE -ne 0 -or -not $m.Success) { return $null }
    return $m.Value
}

function Energia-Escritorio($e, $hecho) {
    switch ("$($e.plan)") {
        'maximo_rendimiento' {
            $g = Plan-MaximoRendimiento
            if ($g) { Pcfg /setactive $g | Out-Null; & $hecho 'Plan de energía: Máximo rendimiento.' }
            else { try { Pcfg /setactive SCHEME_MIN | Out-Null; & $hecho 'Plan de energía: Alto rendimiento (Máximo rendimiento no está disponible).' } catch { Aviso 'Este equipo solo tiene el plan Equilibrado (Modern Standby).' } }
        }
        'alto_rendimiento' {
            try { Pcfg /setactive SCHEME_MIN | Out-Null; & $hecho 'Plan de energía: Alto rendimiento.' } catch { Aviso 'Este equipo solo tiene el plan Equilibrado (Modern Standby).' }
        }
    }
    if ($e.suspension_nunca) {
        Pcfg /change standby-timeout-ac 0 | Out-Null; Pcfg /change hibernate-timeout-ac 0 | Out-Null
        Pcfg /change monitor-timeout-ac ([int]$e.apagar_pantalla_min) | Out-Null
        & $hecho "Suspensión automática desactivada (la pantalla se apaga a los $([int]$e.apagar_pantalla_min) min)."
    }
    if ($e.hibernacion_off) {
        try { Pcfg /hibernate off | Out-Null; & $hecho 'Hibernación desactivada (libera espacio en el disco).' } catch { Aviso "No se pudo desactivar la hibernación: $($_.Exception.Message)" }
    }
    if ($e.ahorro_usb_pcie_off) {
        Pcfg /setacvalueindex SCHEME_CURRENT 2a737441-1930-4402-8d77-b2bebba308a3 48e6b7a6-50f5-4782-a5d4-53bb8f07e226 0 | Out-Null
        Pcfg /setacvalueindex SCHEME_CURRENT SUB_PCIEXPRESS ASPM 0 | Out-Null
        Pcfg /setactive SCHEME_CURRENT | Out-Null
        & $hecho 'Ahorro de energía de USB y PCIe desactivado (evita cortes de mouse, joystick y audio USB).'
    }
    if ($e.power_throttling_off) {
        Reg-Set 'HKLM:\SYSTEM\CurrentControlSet\Control\Power\PowerThrottling' 'PowerThrottlingOff' 1
        $Estado.reinicio_pendiente = $true
        & $hecho 'Power Throttling desactivado.'
    }
}

function Energia-Notebook($n, $hecho) {
    # Equilibrado: es el único plan que garantiza suspensión y batería correctas (y en Modern Standby el único que hay).
    try { Pcfg /setactive SCHEME_BALANCED | Out-Null } catch { Aviso "No se pudo activar el plan Equilibrado: $($_.Exception.Message)" }
    # Por si una versión anterior del AIO (u otro optimizador) la desactivó: Modern Standby pasa a hibernación con ella.
    $hib = $true
    try { Pcfg /hibernate on | Out-Null } catch { $hib = $false; Aviso "No se pudo activar la hibernación: $($_.Exception.Message)" }
    Pcfg /change standby-timeout-ac ([int]$n.suspender_enchufada_min) | Out-Null
    Pcfg /change standby-timeout-dc ([int]$n.suspender_bateria_min) | Out-Null
    Pcfg /change monitor-timeout-ac ([int]$n.pantalla_enchufada_min) | Out-Null
    Pcfg /change monitor-timeout-dc ([int]$n.pantalla_bateria_min) | Out-Null
    Pcfg /change hibernate-timeout-ac 0 | Out-Null
    if ($hib) { Pcfg /change hibernate-timeout-dc ([int]$n.hibernar_bateria_min) | Out-Null }
    # Cerrar la tapa y el botón de suspender = suspender (1), enchufada y con batería
    foreach ($s in 'LIDACTION', 'SBUTTONACTION') {
        try { Pcfg /setacvalueindex SCHEME_CURRENT SUB_BUTTONS $s 1 | Out-Null; Pcfg /setdcvalueindex SCHEME_CURRENT SUB_BUTTONS $s 1 | Out-Null } catch {}
    }
    # Batería crítica: hibernar (2) para no perder lo abierto
    if ($hib) { try { Pcfg /setdcvalueindex SCHEME_CURRENT SUB_BATTERY BATACTIONCRIT 2 | Out-Null } catch {} }
    # Que no se despierte sola en la mochila
    if ($n.despertadores_bateria_off) { try { Pcfg /setdcvalueindex SCHEME_CURRENT SUB_SLEEP RTCWAKE 0 | Out-Null } catch {} }
    if ($n.red_en_espera_off) {
        try { Pcfg /setdcvalueindex SCHEME_CURRENT SUB_NONE CONNECTIVITYINSTANDBY 0 | Out-Null } catch {}
    }
    Pcfg /setactive SCHEME_CURRENT | Out-Null
    $hibTxt = if ($hib) { ", hiberna después de $([int]$n.hibernar_bateria_min) min suspendida con batería" } else { '' }
    & $hecho ("Energía de notebook: plan Equilibrado, suspende a los $([int]$n.suspender_enchufada_min) min enchufada y $([int]$n.suspender_bateria_min) min con batería, " +
              "al cerrar la tapa suspende$hibTxt.")
    if ($n.forzar_s3) {
        $c = $null; try { $c = Estados-Suspension } catch {}
        if ($c -and $c.s0) {
            Reg-Set 'HKLM:\SYSTEM\CurrentControlSet\Control\Power' 'PlatformAoAcOverride' 0
            $Estado.reinicio_pendiente = $true
            & $hecho 'Suspensión S3 forzada en lugar de Modern Standby (comprobar después del reinicio que suspenda bien).'
        }
    }
}

# ------------------------------------------------------------------ tabla de ajustes
$Script:Ajustes = [ordered]@{}
function Ajuste {
    param([string]$Clave, [string]$Texto, [scriptblock]$Accion, [string]$Solo, [switch]$Reinicio)
    $Script:Ajustes[$Clave] = @{ t = $Texto; f = $Accion; solo = $Solo; r = [bool]$Reinicio }
}
function Resultado($t) { $Script:AjusteTexto = $t }

$cdm = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager'
$adv = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced'
$tcp6 = 'HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip6\Parameters'

# --- propios del AIO
Ajuste 'modo_juego' 'Modo juego activado.' {
    Reg-Set 'HKCU:\Software\Microsoft\GameBar' 'AutoGameModeEnabled' 1
    Reg-Set 'HKCU:\Software\Microsoft\GameBar' 'AllowAutoGameMode' 1
}
Ajuste 'gpu_hags' 'Programación de GPU acelerada por hardware activada.' -Reinicio {
    if (-not (Fabricante-Gpu $Estado.hardware)) { $Script:AjusteOmitido = 'no hay placa de video dedicada'; return }
    Reg-Set 'HKLM:\SYSTEM\CurrentControlSet\Control\GraphicsDrivers' 'HwSchMode' 2
}
Ajuste 'publicidad_off' 'Publicidad, sugerencias e instalación automática de apps promocionadas desactivadas.' {
    foreach ($v in 'SilentInstalledAppsEnabled', 'SystemPaneSuggestionsEnabled', 'SoftLandingEnabled', 'SubscribedContent-338388Enabled',
                   'SubscribedContent-338389Enabled', 'SubscribedContent-353694Enabled', 'SubscribedContent-353696Enabled', 'PreInstalledAppsEnabled', 'OemPreInstalledAppsEnabled') {
        Reg-Set $cdm $v 0
    }
    Reg-Set 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\CloudContent' 'DisableWindowsConsumerFeatures' 1
    Reg-Set $adv 'Start_IrisRecommendations' 0
}

# --- esenciales de APB
Ajuste 'historial_actividad_off' 'Historial de actividad desactivado.' {
    $p = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\System'
    Reg-Set $p 'EnableActivityFeed' 1; Reg-Set $p 'PublishUserActivities' 0; Reg-Set $p 'UploadUserActivities' 0
}
Ajuste 'telemetria_off' 'Telemetría de Windows desactivada.' {
    Reg-Set 'HKCU:\Software\Microsoft\Windows\CurrentVersion\AdvertisingInfo' 'Enabled' 0
    Reg-Set 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Privacy' 'TailoredExperiencesWithDiagnosticDataEnabled' 0
    Reg-Set 'HKCU:\Software\Microsoft\Speech_OneCore\Settings\OnlineSpeechPrivacy' 'HasAccepted' 0
    Reg-Set 'HKCU:\Software\Microsoft\Input\TIPC' 'Enabled' 0
    Reg-Set 'HKCU:\Software\Microsoft\InputPersonalization' 'RestrictImplicitInkCollection' 1
    Reg-Set 'HKCU:\Software\Microsoft\InputPersonalization' 'RestrictImplicitTextCollection' 1
    Reg-Set 'HKCU:\Software\Microsoft\InputPersonalization\TrainedDataStore' 'HarvestContacts' 0
    Reg-Set 'HKCU:\Software\Microsoft\Personalization\Settings' 'AcceptedPrivacyPolicy' 0
    Reg-Set 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\DataCollection' 'AllowTelemetry' 0
    Reg-Set $adv 'Start_TrackProgs' 0
    Reg-Set 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\System' 'PublishUserActivities' 0
    Reg-Set 'HKCU:\Software\Microsoft\Siuf\Rules' 'NumberOfSIUFInPeriod' 0
    Reg-Del 'HKCU:\Software\Microsoft\Siuf\Rules' 'PeriodInNanoSeconds'
    if (Get-Command Set-MpPreference -ErrorAction SilentlyContinue) { Set-MpPreference -SubmitSamplesConsent 2 -ErrorAction SilentlyContinue }
    Servicio-Modo 'DiagTrack' 'Disabled'
    if (Get-Service -Name wermgr -ErrorAction SilentlyContinue) { Servicio-Modo 'wermgr' 'Disabled' }
    [Environment]::SetEnvironmentVariable('POWERSHELL_TELEMETRY_OPTOUT', '1', 'Machine')
}
Ajuste 'optimizacion_entrega_off' 'Optimización de entrega desactivada (Windows no usa la conexión para pasar actualizaciones a otras PCs).' {
    Reg-Set 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\DeliveryOptimization' 'DODownloadMode' 0
}
Ajuste 'wpbt_off' 'WPBT desactivado (el firmware no puede instalar programas al arrancar).' {
    Reg-Set 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' 'DisableWpbtExecution' 1
}
Ajuste 'apps_de_fabricante_off' 'No se instalan apps de fabricantes al conectar dispositivos.' {
    Reg-Set 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\Device Metadata' 'PreventDeviceMetadataFromNetwork' 1
}
Ajuste 'finalizar_tarea_barra' '"Finalizar tarea" con clic derecho en la barra de tareas.' {
    Reg-Set "$adv\TaskbarDeveloperSettings" 'TaskbarEndTask' 1
}
Ajuste 'explorador_autodeteccion_off' 'El Explorador ya no adivina el tipo de cada carpeta (abre más rápido).' {
    $sh = 'HKCU:\Software\Classes\Local Settings\Software\Microsoft\Windows\Shell'
    Remove-Item "$sh\Bags", "$sh\BagMRU" -Recurse -Force -ErrorAction SilentlyContinue
    Reg-Set "$sh\Bags\AllFolders\Shell" 'FolderType' 'NotSpecified' 'String'
}
Ajuste 'widgets_off' 'Widgets quitados.' {
    Get-Process *Widget* -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    Quitar-Appx 'Microsoft.WidgetsPlatformRuntime', 'MicrosoftWindows.Client.WebExperience' | Out-Null
    Reg-Set 'HKLM:\SOFTWARE\Policies\Microsoft\Dsh' 'AllowNewsAndInterests' 0
}
Ajuste 'busqueda_store_off' 'Sin apps recomendadas de la Store al buscar en Inicio.' {
    $db = "$env:LOCALAPPDATA\Packages\Microsoft.WindowsStore_8wekyb3d8bbwe\LocalState\store.db"
    if (-not (Test-Path $db)) { $Script:AjusteOmitido = 'la Store todavía no creó su base'; return }
    & icacls.exe $db /deny '*S-1-1-0:F' | Out-Null
}
Ajuste 'servicios_manual' 'Servicios MapsBroker y StorSvc en manual; servicios agrupados según la RAM.' {
    Servicio-Modo 'MapsBroker' 'Manual'; Servicio-Modo 'StorSvc' 'Manual'
    $kb = [long]((Get-CimInstance Win32_PhysicalMemory | Measure-Object Capacity -Sum).Sum / 1KB)
    Reg-Set 'HKLM:\SYSTEM\CurrentControlSet\Control' 'SvcHostSplitThresholdInKB' $kb
}
Ajuste 'servicios_opcionales_off' 'Servicios desactivados: Archivos sin conexión, telemetría y Conexión compartida a Internet.' {
    foreach ($s in 'CscService', 'DiagTrack', 'SharedAccess') { Servicio-Modo $s 'Disabled' }
}
Ajuste 'ubicacion_off' 'Ubicación desactivada.' -Solo 'escritorio' {
    Servicio-Modo 'lfsvc' 'Disabled'
    Reg-Set 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore\location' 'Value' 'Deny' 'String'
    Reg-Set 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Sensor\Overrides\{BFA794E4-F964-4FDB-90F6-51056BFE4B44}' 'SensorPermissionState' 0
    Reg-Set 'HKLM:\SYSTEM\Maps' 'AutoUpdateEnabled' 0
}
Ajuste 'busqueda_webview2_off' 'La búsqueda de Inicio ya no deja procesos de WebView2 abiertos.' -Reinicio {
    $k = 'HKLM:\SYSTEM\CurrentControlSet\Control\FeatureManagement\Overrides\8\1694661260'
    Reg-Set $k 'EnabledState' 1; foreach ($v in 'EnabledStateOptions', 'Variant', 'VariantPayload', 'VariantPayloadKind') { Reg-Set $k $v 0 }
}
Ajuste 'edge_segundo_plano_off' 'Edge ya no queda abierto en segundo plano.' {
    Reg-Set 'HKLM:\SOFTWARE\Policies\Microsoft\Edge' 'BackgroundModeEnabled' 0
    Reg-Set 'HKLM:\SOFTWARE\Policies\Microsoft\Edge' 'StartupBoostEnabled' 0
}
Ajuste 'temporales_borrar' 'Archivos temporales borrados.' {
    Remove-Item "$env:TEMP\*", "$env:SystemRoot\Temp\*" -Recurse -Force -ErrorAction SilentlyContinue
}

# --- avanzados de APB
Ajuste 'menu_inicio_clasico' 'Menú Inicio con el diseño anterior.' -Reinicio {
    Reg-Set 'HKLM:\SYSTEM\ControlSet001\Control\FeatureManagement\Overrides\8\3036241548' 'EnabledState' 1
}
Ajuste 'indexado_off' 'Indexado de búsqueda de Windows desactivado.' { Servicio-Modo 'WSearch' 'Disabled' }
Ajuste 'tareas_telemetria_off' 'Tareas programadas de telemetría desactivadas.' {
    foreach ($t in @(
        @('\Microsoft\Windows\Application Experience\', 'Microsoft Compatibility Appraiser'),
        @('\Microsoft\Windows\Application Experience\', 'Microsoft Compatibility Appraiser Exp'),
        @('\Microsoft\Windows\Application Experience\', 'ProgramDataUpdater'),
        @('\Microsoft\Windows\Customer Experience Improvement Program\', 'Consolidator'),
        @('\Microsoft\Windows\Customer Experience Improvement Program\', 'UsbCeip'),
        @('\Microsoft\Windows\Customer Experience Improvement Program\', 'KernelCeipTask'),
        @('\Microsoft\Windows\Windows Media Sharing\', 'UpdateLibrary'),
        @('\Microsoft\Windows\Flighting\FeatureConfig\', 'UsageDataReporting'),
        @('\Microsoft\Windows\Sustainability\', 'SustainabilityTelemetry'),
        @('\Mozilla\', 'Firefox Default Browser Agent*'))) { Tarea-Off $t[0] $t[1] }
}
Ajuste 'hvci_off' 'Integridad de memoria (HVCI) desactivada.' -Reinicio {
    Reg-Set 'HKLM:\SYSTEM\CurrentControlSet\Control\DeviceGuard\Scenarios\HypervisorEnforcedCodeIntegrity' 'Enabled' 0
}
Ajuste 'mitigaciones_cpu_off' 'Protecciones Spectre/Meltdown del procesador desactivadas.' -Reinicio {
    $k = 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Memory Management'
    Reg-Set $k 'FeatureSettingsOverride' 3; Reg-Set $k 'FeatureSettingsOverrideMask' 3
}
Ajuste 'brave_debloat' 'Brave sin Rewards, Wallet, VPN, Leo ni telemetría.' {
    $k = 'HKLM:\SOFTWARE\Policies\BraveSoftware\Brave'
    foreach ($v in 'BraveRewardsDisabled', 'BraveWalletDisabled', 'BraveVPNDisabled', 'BraveNewsDisabled', 'BraveTalkDisabled', 'TorDisabled') { Reg-Set $k $v 1 }
    foreach ($v in 'BraveAIChatEnabled', 'BraveStatsPingEnabled', 'BraveP3AEnabled', 'UrlKeyedAnonymizedDataCollectionEnabled', 'SafeBrowsingExtendedReportingEnabled', 'MetricsReportingEnabled') { Reg-Set $k $v 0 }
}
Ajuste 'rdp_aviso_off' 'Sin aviso al abrir archivos RDP sin firmar.' {
    Reg-Set 'HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services\Client' 'RedirectionWarningDialogVersion' 1
    Reg-Set 'HKCU:\SOFTWARE\Microsoft\Terminal Server Client' 'RdpLaunchConsentAccepted' 1
}
Ajuste 'edge_debloat' 'Edge sin publicidad, compras, recompensas ni telemetría.' {
    $k = 'HKLM:\SOFTWARE\Policies\Microsoft\Edge'
    Reg-Set 'HKLM:\SOFTWARE\Policies\Microsoft\EdgeUpdate' 'CreateDesktopShortcutDefault' 0
    Reg-Set "$k\ExtensionInstallBlocklist" '1' 'ofefcgjbeghpigppfmkologfjadafddi' 'String'
    foreach ($v in 'PersonalizationReportingEnabled', 'ShowRecommendationsEnabled', 'UserFeedbackAllowed', 'AlternateErrorPagesEnabled', 'EdgeCollectionsEnabled',
                   'EdgeShoppingAssistantEnabled', 'MicrosoftEdgeInsiderPromotionEnabled', 'ShowMicrosoftRewards', 'WebWidgetAllowed', 'DiagnosticData',
                   'EdgeAssetDeliveryServiceEnabled', 'WalletDonationEnabled', 'DefaultBrowserSettingsCampaignEnabled') { Reg-Set $k $v 0 }
    Reg-Set $k 'HideFirstRunExperience' 1; Reg-Set $k 'ConfigureDoNotTrack' 1
}
Ajuste 'bitlocker_off' 'BitLocker / cifrado de dispositivo desactivado en el disco del sistema.' {
    $v = Get-BitLockerVolume -MountPoint $env:SystemDrive -ErrorAction SilentlyContinue
    if (-not $v -or $v.VolumeStatus -eq 'FullyDecrypted') { $Script:AjusteOmitido = 'el disco no está cifrado'; return }
    Disable-BitLocker -MountPoint $env:SystemDrive -ErrorAction Stop | Out-Null
    Resultado 'BitLocker / cifrado de dispositivo: descifrando el disco del sistema (sigue en segundo plano).'
}
Ajuste 'hora_utc' 'Reloj del BIOS en UTC (para PCs con Linux en doble arranque).' {
    Reg-Set 'HKLM:\SYSTEM\CurrentControlSet\Control\TimeZoneInformation' 'RealTimeIsUniversal' 1 'QWord'
}
Ajuste 'quitar_onedrive' 'OneDrive desinstalado.' {
    $exe = @("$env:SystemRoot\System32\OneDriveSetup.exe", "$env:SystemRoot\SysWOW64\OneDriveSetup.exe") | Where-Object { Test-Path $_ } | Select-Object -First 1
    Stop-Process -Name OneDrive -Force -ErrorAction SilentlyContinue
    if ($exe) { Start-Process -FilePath $exe -ArgumentList '/uninstall' -Wait }
    elseif (Get-Command winget -ErrorAction SilentlyContinue) { & winget uninstall --id Microsoft.OneDrive -e --silent --accept-source-agreements | Out-Null }
    else { $Script:AjusteOmitido = 'no se encontró el desinstalador'; return }
    Remove-Item "$env:LOCALAPPDATA\Microsoft\OneDrive", "$env:ProgramData\Microsoft OneDrive" -Recurse -Force -ErrorAction SilentlyContinue
    Servicio-Modo 'OneSyncSvc' 'Disabled'
}
Ajuste 'explorador_inicio_galeria_off' 'El Explorador abre en "Este equipo", sin Inicio ni Galería.' {
    Reg-Set 'HKCU:\Software\Classes\CLSID\{f874310e-b6b7-47dc-bc84-b9e6b38f5903}' 'System.IsPinnedToNameSpaceTree' 0
    Reg-Set 'HKCU:\Software\Classes\CLSID\{e88865ea-0e1c-4e20-9aa6-edcd0212c87c}' 'System.IsPinnedToNameSpaceTree' 0
    Reg-Set $adv 'LaunchTo' 1
}
Ajuste 'efectos_visuales_rendimiento' 'Efectos visuales ajustados para el mejor rendimiento.' {
    $d = 'HKCU:\Control Panel\Desktop'
    Reg-Set $d 'DragFullWindows' '0' 'String'; Reg-Set $d 'MenuShowDelay' '200' 'String'
    Reg-Set "$d\WindowMetrics" 'MinAnimate' '0' 'String'
    Reg-Set 'HKCU:\Control Panel\Keyboard' 'KeyboardDelay' 0
    foreach ($v in 'ListviewAlphaSelect', 'ListviewShadow', 'TaskbarAnimations', 'TaskbarMn', 'ShowTaskViewButton') { Reg-Set $adv $v 0 }
    Reg-Set 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\VisualEffects' 'VisualFXSetting' 3
    Reg-Set 'HKCU:\Software\Microsoft\Windows\DWM' 'EnableAeroPeek' 0
    Reg-Set 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Search' 'SearchboxTaskbarMode' 0
    Reg-Set $d 'UserPreferencesMask' ([byte[]](144, 18, 3, 128, 16, 0, 0, 0)) 'Binary'
}
Ajuste 'almacenamiento_reservado_off' 'Almacenamiento reservado de Windows desactivado.' {
    & dism.exe /Online /Set-ReservedStorageState /State:Disabled /Quiet | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "DISM devolvió $LASTEXITCODE (suele fallar si hay actualizaciones pendientes)." }
}
Ajuste 'sensor_almacenamiento_off' 'Sensor de almacenamiento desactivado.' {
    Reg-Set 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\StorageSense\Parameters\StoragePolicy' '01' 0
}
Ajuste 'windows_ia_off' 'Copilot y Recall desactivados.' -Reinicio {
    Reg-Set 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsCopilot' 'TurnOffWindowsCopilot' 1
    Reg-Set 'HKCU:\Software\Policies\Microsoft\Windows\WindowsCopilot' 'TurnOffWindowsCopilot' 1
    Reg-Set 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsAI' 'DisableAIDataAnalysis' 1
    Reg-Set 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsAI' 'AllowRecallEnablement' 0
    Reg-Set 'HKLM:\SOFTWARE\Policies\WindowsNotepad' 'DisableAIFeatures' 1
    Reg-Set 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\Explorer' 'SettingsPageVisibility' 'hide:aicomponents' 'String'
    Reg-Set $adv 'ShowCopilotButton' 0
    $n = Quitar-Appx 'Microsoft.Copilot', 'Microsoft.Windows.Ai.Copilot.Provider', 'Microsoft.MicrosoftOfficeHub'
    if (Get-WindowsOptionalFeature -Online -FeatureName Recall -ErrorAction SilentlyContinue | Where-Object { $_.State -eq 'Enabled' }) {
        Disable-WindowsOptionalFeature -Online -FeatureName Recall -NoRestart -ErrorAction SilentlyContinue | Out-Null
    }
    Resultado "Copilot y Recall desactivados ($n apps de IA quitadas)."
}
Ajuste 'bloquear_razer' 'Bloqueada la instalación automática del software de Razer.' {
    Reg-Set 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\DriverSearching' 'SearchOrderConfig' 0
    Reg-Set 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Device Installer' 'DisableCoInstallers' 1
    $r = "$env:SystemRoot\Installer\Razer"
    if (Test-Path $r) { Remove-Item "$r\*" -Recurse -Force -ErrorAction SilentlyContinue } else { New-Item -Path $r -ItemType Directory -Force | Out-Null }
    & icacls.exe $r /deny '*S-1-1-0:(W)' | Out-Null
}
Ajuste 'bloquear_logitech' 'Bloqueado el asistente de descarga de Logitech.' {
    Stop-Process -Name 'logi_download_assistant' -Force -ErrorAction SilentlyContinue
    $pf = if ($env:ProgramW6432) { $env:ProgramW6432 } else { $env:ProgramFiles }
    $l = "$pf\LogiDownloadAssistant"
    if (Test-Path $l) { Remove-Item "$l\*" -Recurse -Force -ErrorAction SilentlyContinue } else { New-Item -Path $l -ItemType Directory -Force | Out-Null }
    & icacls.exe $l /deny '*S-1-1-0:(W)' | Out-Null
}
Ajuste 'notificaciones_off' 'Notificaciones y calendario de la barra desactivados.' {
    Reg-Set 'HKCU:\Software\Policies\Microsoft\Windows\Explorer' 'DisableNotificationCenter' 1
    Reg-Set 'HKCU:\Software\Microsoft\Windows\CurrentVersion\PushNotifications' 'ToastEnabled' 0
}
Ajuste 'menu_contextual_clasico' 'Menú del clic derecho clásico.' -Reinicio {
    $k = 'HKCU:\Software\Classes\CLSID\{86ca1aa0-34aa-4e8b-a509-50c905bae2a2}\InprocServer32'
    if (-not (Test-Path $k)) { New-Item -Path $k -Force | Out-Null }
    Set-Item -Path $k -Value ''
}
Ajuste 'limpieza_disco' 'Limpieza de componentes de Windows Update hecha.' {
    & dism.exe /Online /Cleanup-Image /StartComponentCleanup /ResetBase /Quiet | Out-Null
}
Ajuste 'ipv4_preferido' 'IPv4 preferido sobre IPv6.' -Reinicio { Reg-Or $tcp6 'DisabledComponents' 32 }
Ajuste 'teredo_off' 'Teredo desactivado.' -Reinicio {
    Reg-Or $tcp6 'DisabledComponents' 1
    & netsh.exe interface teredo set state disabled | Out-Null
}
Ajuste 'apps_segundo_plano_off' 'Apps de la Store sin ejecución en segundo plano.' {
    Reg-Set 'HKCU:\Software\Microsoft\Windows\CurrentVersion\BackgroundAccessApplications' 'GlobalUserDisabled' 1
}
Ajuste 'quitar_todas_apps_store' 'Apps de la Store quitadas (lista completa de APB).' {
    $n = Quitar-Appx @('Microsoft.Microsoft3DViewer', 'Microsoft.AppConnector', 'Microsoft.BingFinance', 'Microsoft.BingNews', 'Microsoft.BingSports',
        'Microsoft.BingTranslator', 'Microsoft.BingWeather', 'Microsoft.BingFoodAndDrink', 'Microsoft.BingHealthAndFitness', 'Microsoft.BingTravel',
        'Microsoft.MinecraftUWP', 'Microsoft.GamingServices', 'Microsoft.GetHelp', 'Microsoft.Getstarted', 'Microsoft.Messaging',
        'Microsoft.MicrosoftSolitaireCollection', 'Microsoft.NetworkSpeedTest', 'Microsoft.News', 'Microsoft.Office.Lens', 'Microsoft.Office.Sway',
        'Microsoft.Office.OneNote', 'Microsoft.OneConnect', 'Microsoft.People', 'Microsoft.Print3D', 'Microsoft.SkypeApp', 'Microsoft.Wallet',
        'Microsoft.Whiteboard', 'Microsoft.WindowsAlarms', 'microsoft.windowscommunicationsapps', 'Microsoft.WindowsFeedbackHub', 'Microsoft.WindowsMaps',
        'Microsoft.WindowsSoundRecorder', 'Microsoft.ConnectivityStore', 'Microsoft.ScreenSketch', 'Microsoft.MixedReality.Portal', 'Microsoft.ZuneMusic',
        'Microsoft.ZuneVideo', 'Microsoft.MicrosoftOfficeHub', '*EclipseManager*', '*ActiproSoftwareLLC*', '*AdobePhotoshopExpress*',
        '*Duolingo-LearnLanguagesforFree*', '*PandoraMediaInc*', '*CandyCrush*', '*BubbleWitch3Saga*', '*Wunderlist*', '*Flipboard*', '*Twitter*',
        '*Facebook*', '*Royal Revolt*', '*Sway*', '*Speed Test*', '*Dolby*', '*Viber*', '*ACGMediaPlayer*', '*Netflix*', '*OneCalendar*',
        '*LinkedInforWindows*', '*HiddenCity*', '*Hulu*', '*HotspotShieldFreeVPN*')
    Resultado "Apps de la Store quitadas (lista completa de APB): $n."
}

# --- preferencias (pestaña "Customize Preferences" de APB)
Ajuste 'bsod_detallado' 'Pantalla azul con el detalle del error.' {
    Reg-Set 'HKLM:\SYSTEM\CurrentControlSet\Control\CrashControl' 'DisplayParameters' 1
    Reg-Set 'HKLM:\SYSTEM\CurrentControlSet\Control\CrashControl' 'DisableEmoticon' 1
}
Ajuste 'porcentaje_bateria' 'Porcentaje de batería visible en la barra.' -Solo 'notebook' { Reg-Set $adv 'IsBatteryPercentageEnabled' 1 }
Ajuste 'tema_oscuro' 'Tema oscuro.' {
    $k = 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Themes\Personalize'
    Reg-Set $k 'AppsUseLightTheme' 0; Reg-Set $k 'SystemUsesLightTheme' 0
}
Ajuste 'extensiones_visibles' 'Extensiones de archivo visibles.' { Reg-Set $adv 'HideFileExt' 0 }
Ajuste 'archivos_ocultos_visibles' 'Archivos ocultos visibles.' { Reg-Set $adv 'Hidden' 1 }
Ajuste 'inicio_sesion_detallado' 'Mensajes detallados al iniciar y apagar.' {
    Reg-Set 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System' 'VerboseStatus' 1
}
Ajuste 'outlook_clasico' 'Outlook clásico (sin pasar al nuevo Outlook).' {
    Reg-Set 'HKCU:\SOFTWARE\Microsoft\Office\16.0\Outlook\Preferences' 'UseNewOutlook' 0
    Reg-Set 'HKCU:\Software\Microsoft\Office\16.0\Outlook\Options\General' 'HideNewOutlookToggle' 1
    Reg-Set 'HKCU:\Software\Policies\Microsoft\Office\16.0\Outlook\Options\General' 'DoNewOutlookAutoMigration' 0
}
Ajuste 'barras_desplazamiento_visibles' 'Barras de desplazamiento siempre visibles.' { Reg-Set 'HKCU:\Control Panel\Accessibility' 'DynamicScrollbars' 0 }
Ajuste 'mpo_off' 'Multiplane Overlay desactivado (parpadeos con algunas placas de video).' -Reinicio {
    Reg-Set 'HKLM:\SOFTWARE\Microsoft\Windows\Dwm' 'OverlayTestMode' 5
}
Ajuste 'aceleracion_mouse_off' 'Aceleración del mouse desactivada.' {
    $k = 'HKCU:\Control Panel\Mouse'
    Reg-Set $k 'MouseSpeed' '0' 'String'; Reg-Set $k 'MouseThreshold1' '0' 'String'; Reg-Set $k 'MouseThreshold2' '0' 'String'
}
Ajuste 'bloq_num_activado' 'Bloq Num activado al iniciar.' {
    Reg-Set 'Registry::HKEY_USERS\.DEFAULT\Control Panel\Keyboard' 'InitialKeyboardIndicators' '2' 'String'
    Reg-Set 'HKCU:\Control Panel\Keyboard' 'InitialKeyboardIndicators' '2' 'String'
}
Ajuste 'acoplar_ventanas_off' 'Acoplar ventanas desactivado.' { Reg-Set 'HKCU:\Control Panel\Desktop' 'WindowArrangementActive' '0' 'String' }
Ajuste 'configuracion_inicio_off' 'Configuración sin la página de Inicio.' {
    Reg-Set 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Policies\Explorer' 'SettingsPageVisibility' 'hide:home' 'String'
}
Ajuste 'bing_off' 'Búsqueda de Bing quitada del menú Inicio.' {
    Reg-Set 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Search' 'BingSearchEnabled' 0
    Reg-Set 'HKCU:\Software\Policies\Microsoft\Windows\Explorer' 'DisableSearchBoxSuggestions' 1
}
Ajuste 'desenfoque_login_off' 'Fondo del inicio de sesión sin desenfoque.' {
    Reg-Set 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\System' 'DisableAcrylicBackgroundOnLogon' 1
}
Ajuste 'pantalla_bloqueo_off' 'Pantalla de bloqueo desactivada (va directo a la contraseña).' {
    Reg-Set 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\Personalization' 'NoLockScreen' 1
}
Ajuste 'recomendaciones_inicio_off' 'Sección "Recomendado" del menú Inicio oculta.' {
    Reg-Set 'HKLM:\SOFTWARE\Microsoft\PolicyManager\current\device\Start' 'HideRecommendedSection' 1
    Reg-Set 'HKLM:\SOFTWARE\Microsoft\PolicyManager\current\device\Education' 'IsEducationEnvironment' 1
    Reg-Set 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\Explorer' 'HideRecommendedSection' 1
}
Ajuste 'teclas_especiales_off' 'Sin el aviso de Teclas especiales al apretar Shift 5 veces.' {
    Reg-Set 'HKCU:\Control Panel\Accessibility\StickyKeys' 'Flags' '506' 'String'
}
Ajuste 'barra_izquierda' 'Íconos de la barra de tareas a la izquierda.' { Reg-Set $adv 'TaskbarAl' 0 }
Ajuste 'busqueda_barra_off' 'Botón de búsqueda quitado de la barra.' { Reg-Set 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Search' 'SearchboxTaskbarMode' 0 }
Ajuste 'vista_tareas_off' 'Botón Vista de tareas quitado de la barra.' { Reg-Set $adv 'ShowTaskViewButton' 0 }
Ajuste 'game_dvr_off' 'Grabación en segundo plano de la Xbox Game Bar desactivada.' {
    Reg-Set 'HKCU:\System\GameConfigStore' 'GameDVR_Enabled' 0
    Reg-Set 'HKCU:\Software\Microsoft\Windows\CurrentVersion\GameDVR' 'AppCaptureEnabled' 0
}
Ajuste 'perfil_multimedia_juegos' 'Perfil multimedia para juegos (más CPU para el juego, sin límite de red).' -Solo 'escritorio' {
    $k = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile'
    Reg-Set $k 'SystemResponsiveness' 10; Reg-Set $k 'NetworkThrottlingIndex' -1
}
Ajuste 'inicio_rapido_off' 'Inicio rápido desactivado (apagar es un apagado completo).' {
    Reg-Set 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Power' 'HiberbootEnabled' 0
}
Ajuste 'rutas_largas' 'Rutas de más de 260 caracteres habilitadas.' { Reg-Set 'HKLM:\SYSTEM\CurrentControlSet\Control\FileSystem' 'LongPathsEnabled' 1 }

$Script:DnsProveedores = @{
    Google = '8.8.8.8', '8.8.4.4', '2001:4860:4860::8888', '2001:4860:4860::8844'
    Cloudflare = '1.1.1.1', '1.0.0.1', '2606:4700:4700::1111', '2606:4700:4700::1001'
    Cloudflare_Malware = '1.1.1.2', '1.0.0.2', '2606:4700:4700::1112', '2606:4700:4700::1002'
    Cloudflare_Malware_Adult = '1.1.1.3', '1.0.0.3', '2606:4700:4700::1113', '2606:4700:4700::1003'
    Open_DNS = '208.67.222.222', '208.67.220.220', '2620:119:35::35', '2620:119:53::53'
    Quad9 = '9.9.9.9', '149.112.112.112', '2620:fe::fe', '2620:fe::9'
    AdGuard_Ads_Trackers = '94.140.14.14', '94.140.15.15', '2a10:50c0::ad1:ff', '2a10:50c0::ad2:ff'
    AdGuard_Ads_Trackers_Malware_Adult = '94.140.14.15', '94.140.15.16', '2a10:50c0::bad1:ff', '2a10:50c0::bad2:ff'
}

function Optimizar {
    Titulo 'Optimización de Windows'
    $o = $Cfg.optimizacion
    if (-not $o.energia -or -not $o.ajustes) { Aviso 'config.json es de una versión anterior: volvé a correr el instalador para que agregue las opciones nuevas.' }
    if (-not $Estado.hardware) { $Estado.hardware = Obtener-Hardware }
    $nb = Es-Notebook
    $tipo = if ($nb) { 'notebook' } else { 'escritorio' }
    Info "Equipo detectado: $tipo."
    $res = New-Object System.Collections.ArrayList
    $hecho = { param($t) Ok $t; [void]$res.Add($t) }

    if ($o.punto_de_restauracion) {
        try {
            Enable-ComputerRestore -Drive "$env:SystemDrive\" -ErrorAction Stop
            Reg-Set 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\SystemRestore' 'SystemRestorePointCreationFrequency' 0
            Checkpoint-Computer -Description 'EternalTech AIO - antes de optimizar' -RestorePointType MODIFY_SETTINGS -ErrorAction Stop
            & $hecho 'Punto de restauración creado.'
        } catch { Aviso "No se pudo crear el punto de restauración: $($_.Exception.Message)" }
    }

    # Energía
    try {
        if ($nb) { Energia-Notebook $o.energia.notebook $hecho } else { Energia-Escritorio $o.energia.escritorio $hecho }
    } catch { Aviso "Energía: $($_.Exception.Message)" }
    $s = Verificar-Suspension $nb
    switch ($s.nivel) { 'error' { Falla $s.texto } 'aviso' { Aviso $s.texto } default { Ok $s.texto } }

    # Ajustes
    $aj = $o.ajustes
    foreach ($p in @($aj.PSObject.Properties)) {
        if ($p.Name -notlike '_*' -and -not $Script:Ajustes.Contains($p.Name)) { Aviso "config.json: el ajuste '$($p.Name)' no existe (¿mal escrito?)." }
    }
    foreach ($clave in $Script:Ajustes.Keys) {
        if ($aj.$clave -ne $true) { continue }
        $a = $Script:Ajustes[$clave]
        if ($a.solo -and $a.solo -ne $tipo) { Info "Se omite '$clave': es solo para $($a.solo)."; continue }
        $Script:AjusteTexto = $null; $Script:AjusteOmitido = $null
        try {
            & $a.f | Out-Null
            if ($Script:AjusteOmitido) { Info "Se omite '$clave': $($Script:AjusteOmitido)."; continue }
            & $hecho $(if ($Script:AjusteTexto) { $Script:AjusteTexto } else { $a.t })
            if ($a.r) { $Estado.reinicio_pendiente = $true }
        } catch { Aviso "No se pudo aplicar '$clave': $($_.Exception.Message)" }
    }

    # DNS
    $dns = "$($o.dns)".Trim()
    if ($dns) {
        $srv = $Script:DnsProveedores[$dns]
        if (-not $srv) { Aviso "config.json: DNS '$dns' no existe. Opciones: $(($Script:DnsProveedores.Keys | Sort-Object) -join ', ')." }
        else {
            Get-NetAdapter -Physical -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'Up' } |
                ForEach-Object { Set-DnsClientServerAddress -InterfaceIndex $_.ifIndex -ServerAddresses $srv -ErrorAction SilentlyContinue }
            & $hecho "DNS: $dns ($($srv[0]), $($srv[1]))."
        }
    }

    if ($o.quitar_apps_preinstaladas) {
        $n = Quitar-Appx @($o.apps_a_quitar)
        & $hecho "Apps preinstaladas quitadas: $n."
    }
    if ($Estado.reinicio_pendiente) { Aviso 'Algunos cambios se aplican después de reiniciar.' }
    $Estado.optimizacion = @($res)
    Guardar-Estado
}

# ================================================================== 5. SENSORES Y PRUEBAS
$Script:LHM = $null
function Iniciar-Sensores {
    if ($Script:LHM) { return $true }
    $dll = Get-ChildItem (Join-Path $Base 'herramientas\lhm') -Filter 'LibreHardwareMonitorLib.dll' -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $dll -and (Descargas-Activas)) {
        Descargar-Zip (Url-LHM) (Join-Path $Base 'herramientas\lhm')
        $dll = Get-ChildItem (Join-Path $Base 'herramientas\lhm') -Filter 'LibreHardwareMonitorLib.dll' -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1
    }
    if (-not $dll) { Aviso 'Sin LibreHardwareMonitor en herramientas\lhm: no habrá temperatura de CPU (la de GPU NVIDIA se lee con nvidia-smi).'; return $false }
    try {
        Get-ChildItem $dll.DirectoryName -Filter *.dll | ForEach-Object { try { Add-Type -Path $_.FullName -ErrorAction Stop } catch {} }
        $c = New-Object LibreHardwareMonitor.Hardware.Computer
        $c.IsCpuEnabled = $true; $c.IsGpuEnabled = $true
        $c.Open()
        $Script:LHM = $c
        return $true
    } catch { Aviso "No se pudo iniciar LibreHardwareMonitor: $($_.Exception.Message)"; return $false }
}

function Leer-Sensores {
    $s = @{ cpu_temp = $null; cpu_w = $null; gpu_temp = $null; gpu_w = $null; gpu_mhz = $null }
    if ($Script:LHM) {
        foreach ($hw in $Script:LHM.Hardware) {
            $hw.Update()
            $tipo = "$($hw.HardwareType)"
            foreach ($x in $hw.Sensors) {
                if ($null -eq $x.Value) { continue }
                $st = "$($x.SensorType)"; $n = $x.Name; $v = [double]$x.Value
                if ($tipo -eq 'Cpu') {
                    if ($st -eq 'Temperature' -and $n -match 'Package|Tctl|Tdie|Core Max') { if ($null -eq $s.cpu_temp -or $v -gt $s.cpu_temp) { $s.cpu_temp = $v } }
                    if ($st -eq 'Power' -and $n -match 'Package') { $s.cpu_w = $v }
                } elseif ($tipo -match '^Gpu') {
                    if ($st -eq 'Temperature' -and $n -eq 'GPU Core') { $s.gpu_temp = $v }
                    if ($st -eq 'Power' -and $n -match 'GPU Package|GPU Power|Board Power|GPU Core') { if ($null -eq $s.gpu_w) { $s.gpu_w = $v } }
                    if ($st -eq 'Clock' -and $n -eq 'GPU Core') { $s.gpu_mhz = $v }
                }
            }
        }
    }
    if ($null -eq $s.gpu_temp -and (Get-Command nvidia-smi -ErrorAction SilentlyContinue)) {
        $l = (& nvidia-smi --query-gpu=temperature.gpu,power.draw,clocks.gr --format=csv,noheader,nounits 2>$null | Select-Object -First 1)
        if ($l) { $p = $l -split ',\s*'; $s.gpu_temp = [double]$p[0]; $s.gpu_w = [double]($p[1] -replace '[^\d.]', ''); $s.gpu_mhz = [double]$p[2] }
    }
    return $s
}

function Descargas-Activas { return ($Cfg.descargas.automatico -ne $false) }

function Descargar-Zip($url, $destino, $aviso = '') {
    # WebClient + ZipFile: mucho más rápidos que Invoke-WebRequest / Expand-Archive con archivos grandes (Cinebench pesa 2,5 GB).
    if (-not $url -or -not (Hay-Internet)) { return }
    $nombre = [IO.Path]::GetFileName(([uri]$url).AbsolutePath)
    $zip = Join-Path $env:TEMP ('et_' + $nombre)
    try {
        Info "Descargando $nombre $aviso..."
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $wc = New-Object System.Net.WebClient
        $wc.Headers.Add('User-Agent', 'EternalTech-AIO')
        $wc.DownloadFile($url, $zip)
        $sub = Join-Path $destino ([IO.Path]::GetFileNameWithoutExtension($nombre))
        Remove-Item $sub -Recurse -Force -ErrorAction SilentlyContinue
        New-Item -ItemType Directory -Force -Path $sub | Out-Null
        Info 'Descomprimiendo...'
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        [IO.Compression.ZipFile]::ExtractToDirectory($zip, $sub)
        Get-ChildItem $sub -Recurse -File -ErrorAction SilentlyContinue | Unblock-File -ErrorAction SilentlyContinue
        Ok "$nombre listo."
    } catch { Aviso "No se pudo descargar $($nombre): $($_.Exception.Message)" }
    finally { Remove-Item $zip -Force -ErrorAction SilentlyContinue }
}

function Url-LHM {
    # Con una URL fija en config.json se usa esa; si no, la última versión publicada en GitHub (compilación .NET 4.x,
    # la única que carga Windows PowerShell 5.1).
    if ($Cfg.descargas.librehardwaremonitor_zip) { return $Cfg.descargas.librehardwaremonitor_zip }
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $r = Invoke-RestMethod -Uri 'https://api.github.com/repos/LibreHardwareMonitor/LibreHardwareMonitor/releases/latest' -Headers @{ 'User-Agent' = 'EternalTech-AIO' } -UseBasicParsing
        $a = @($r.assets | Where-Object { $_.name -match 'net4[0-9.]*\.zip$' }) | Select-Object -First 1
        if ($a) { Info "LibreHardwareMonitor $($r.tag_name): $($a.name)"; return $a.browser_download_url }
        Aviso "La última versión de LibreHardwareMonitor ($($r.tag_name)) no trae compilación .NET 4.x: cargar una URL en config.json -> descargas."
    } catch { Aviso "No se pudo consultar GitHub: $($_.Exception.Message)" }
    return $null
}

function Ruta-Cinebench {
    $exe = Join-Path $Base $Cfg.pruebas.cinebench_exe
    if (Test-Path $exe) { return $exe }
    $alt = Get-ChildItem (Join-Path $Base 'herramientas') -Filter 'Cinebench.exe' -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($alt) { return $alt.FullName }
    if ((Descargas-Activas) -and $Cfg.descargas.cinebench_zip) {
        $libre = (Get-PSDrive -Name $env:SystemDrive.TrimEnd(':') -ErrorAction SilentlyContinue).Free
        if ($libre -and $libre -lt 8GB) { Aviso "Cinebench necesita unos 7 GB libres para bajarlo y descomprimirlo (hay $([math]::Round($libre / 1GB, 1)) GB)."; return $null }
        Descargar-Zip $Cfg.descargas.cinebench_zip (Join-Path $Base 'herramientas\cinebench') '(2,5 GB, puede tardar)' 
        $alt = Get-ChildItem (Join-Path $Base 'herramientas') -Filter 'Cinebench.exe' -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($alt) { return $alt.FullName }
    }
    return $null
}

function Prueba-Cinebench($exe, $nombre, $parametro, $duracion) {
    Info "$nombre (mínimo $duracion s, no uses la PC mientras tanto)..."
    $log = Join-Path $Base ("logs\cinebench_{0}_{1:HHmmss}.txt" -f ($nombre -replace '\W', ''), (Get-Date))
    # "start /b /wait" hace que Cinebench escriba el resultado en la consola y se pueda capturar.
    $cmd = '/c start "parentconsole" /b /wait "{0}" {1}=true g_CinebenchMinimumTestDuration={2} > "{3}" 2>&1' -f $exe, $parametro, $duracion, $log
    $proc = Start-Process -FilePath cmd.exe -ArgumentList $cmd -PassThru -WindowStyle Hidden
    $lect = New-Object System.Collections.ArrayList
    $t0 = Get-Date
    $limCpu = [double]$Cfg.pruebas.temp_max_cpu; $limGpu = [double]$Cfg.pruebas.temp_max_gpu
    $cortada = $null
    while (-not $proc.HasExited) {
        Start-Sleep -Seconds ([int]$Cfg.pruebas.intervalo_lectura_seg)
        $s = Leer-Sensores
        [void]$lect.Add($s)
        $seg = [int]((Get-Date) - $t0).TotalSeconds
        $linea = "    {0,4}s  CPU {1}  GPU {2}" -f $seg, (Fmt $s.cpu_temp '°C'), (Fmt $s.gpu_temp '°C')
        Write-Host "`r$linea      " -NoNewline
        # Corte de seguridad: 5 °C por encima del límite
        if (($s.cpu_temp -and $s.cpu_temp -gt $limCpu + 5) -or ($s.gpu_temp -and $s.gpu_temp -gt $limGpu + 5)) {
            $cortada = 'temperatura excesiva'
            Get-Process -Name 'Cinebench' -ErrorAction SilentlyContinue | Stop-Process -Force
            break
        }
    }
    Write-Host ''
    $texto = if (Test-Path $log) { Get-Content -Raw $log } else { '' }
    $m = [regex]::Matches($texto, 'CB\s*[:=]?\s*([0-9]+(?:[.,][0-9]+)?)')
    $puntaje = if ($m.Count -gt 0) { [double]($m[$m.Count - 1].Groups[1].Value -replace ',', '.') } else { $null }

    function Estad($campo) {
        $v = @($lect | ForEach-Object { $_[$campo] } | Where-Object { $null -ne $_ })
        if ($v.Count -eq 0) { return @{ max = $null; prom = $null } }
        $mm = $v | Measure-Object -Maximum -Average
        return @{ max = [math]::Round($mm.Maximum, 1); prom = [math]::Round($mm.Average, 1) }
    }
    $r = [ordered]@{
        prueba = $nombre; puntaje = $puntaje; segundos = [int]((Get-Date) - $t0).TotalSeconds
        cpu_temp_max = (Estad 'cpu_temp').max; cpu_temp_prom = (Estad 'cpu_temp').prom; cpu_w_max = (Estad 'cpu_w').max
        gpu_temp_max = (Estad 'gpu_temp').max; gpu_temp_prom = (Estad 'gpu_temp').prom; gpu_w_max = (Estad 'gpu_w').max
        gpu_mhz_prom = (Estad 'gpu_mhz').prom; cortada = $cortada; log = $log
    }
    if ($cortada) { Falla "$nombre cortada por $cortada." }
    elseif ($puntaje) { Ok ("{0}: {1} puntos" -f $nombre, $puntaje) }
    else { Aviso "$nombre terminó pero no se encontró el puntaje (ver $log)." }
    if ($r.cpu_temp_max -and $r.cpu_temp_max -gt $limCpu) { Aviso "CPU llegó a $($r.cpu_temp_max) °C (límite $limCpu °C): revisar pasta y refrigeración." }
    if ($r.gpu_temp_max -and $r.gpu_temp_max -gt $limGpu) { Aviso "GPU llegó a $($r.gpu_temp_max) °C (límite $limGpu °C): revisar flujo de aire del gabinete." }
    return $r
}

function Fmt($v, $u) { if ($null -eq $v) { return '--' } return ('{0:N0}{1}' -f $v, $u) }

function Pruebas {
    Titulo 'Pruebas de estabilidad y Cinebench 2026 (valores de fábrica)'
    $exe = Ruta-Cinebench
    if (-not $exe) { Falla 'No está Cinebench: copiar la carpeta de Cinebench 2026 a herramientas\cinebench.'; return }
    [void](Iniciar-Sensores)
    if (-not $Estado.hardware) { $Estado.hardware = Obtener-Hardware }
    $p = $Cfg.pruebas
    $res = New-Object System.Collections.ArrayList
    if ($p.cpu_single) { [void]$res.Add((Prueba-Cinebench $exe 'CPU un núcleo' 'g_CinebenchCpu1Test' 0)) }
    if ($p.cpu_multi)  { [void]$res.Add((Prueba-Cinebench $exe 'CPU multinúcleo' 'g_CinebenchCpuXTest' ([int]$p.duracion_minima_seg))) }
    if ($p.gpu) {
        $ded = @($Estado.hardware.gpus | Where-Object { Es-GpuDedicada $_.nombre }) | Select-Object -First 1
        if (-not $ded) { Info 'Sin placa de video dedicada: se saltea la prueba de GPU.' }
        elseif ($ded.vram_gb -and $ded.vram_gb -lt 8) { Info "La GPU tiene $($ded.vram_gb) GB: Cinebench 2026 pide 8 GB o más, se saltea la prueba de GPU." }
        else { [void]$res.Add((Prueba-Cinebench $exe 'GPU' 'g_CinebenchGpuTest' ([int]$p.duracion_minima_seg))) }
    }
    $Estado.pruebas = @($res)
    Guardar-Estado
}

. (Join-Path $Base 'undervolt.ps1')

# ================================================================== 6. INFORME
function Html($t) { return [System.Net.WebUtility]::HtmlEncode("$t") }

function Informe {
    Titulo 'Informe'
    if (-not $Estado.hardware) { $Estado.hardware = Obtener-Hardware }
    $hw = $Estado.hardware; $t = $Cfg.taller
    $fecha = Get-Date
    $filas = { param($pares) ($pares | ForEach-Object { "<tr><th>$(Html $_[0])</th><td>$(Html $_[1])</td></tr>" }) -join "`n" }

    $equipo = & $filas @(
        ,@('Procesador', "$($hw.cpu) - $($hw.nucleos) núcleos / $($hw.hilos) hilos")
        ,@('Mother', $hw.mother)
        ,@('BIOS', $hw.bios)
        ,@('Memoria', ("{0} GB - " -f $hw.ram_total_gb) + (($hw.ram | ForEach-Object { "$($_.gb) GB $($_.fabricante) $($_.modelo) a $($_.mhz_actual) MHz" }) -join ' + '))
        ,@('Video', (($hw.gpus | ForEach-Object { $_.nombre + $(if ($_.vram_gb) { " ($($_.vram_gb) GB)" } else { '' }) }) -join ' / '))
        ,@('Almacenamiento', (($hw.discos | ForEach-Object { "$($_.nombre) $($_.gb) GB ($($_.bus))" }) -join ' / '))
        ,@('Sistema', $hw.windows + $(if ($hw.activado) { ' - activado' } elseif ($hw.activado -eq $false) { ' - sin activar' } else { '' }))
    )
    $cdi = @($hw.crystaldisk)
    $discosHtml = if ($cdi.Count) {
        "<h2>Discos (CrystalDiskInfo)</h2><table><thead><tr><td>Disco</td><td>Salud</td><td class='num'>Temp.</td><td class='num'>Horas de uso</td><td class='num'>Encendidos</td><td>Conexión</td></tr></thead>" +
        (($cdi | ForEach-Object { "<tr><td>$(Html $_.modelo) $(Html $_.tamano)</td><td>$(Html $_.salud)$(if ($_.porcentaje) { " ($($_.porcentaje) %)" })</td><td class='num'>$(Fmt $_.temp ' °C')</td><td class='num'>$($_.horas)</td><td class='num'>$($_.encendidos)</td><td>$(Html $_.modo)</td></tr>" }) -join '') + "</table>"
    } else { '' }
    $diag = ($Estado.diagnostico | ForEach-Object { "<li class='$($_.nivel)'>$(Html $_.texto)</li>" }) -join "`n"
    $pru = ($Estado.pruebas | ForEach-Object {
        "<tr><td>$(Html $_.prueba)</td><td class='num'>$(if ($_.puntaje) { '{0:N0}' -f $_.puntaje } else { '-' })</td>" +
        "<td class='num'>$(Fmt $_.cpu_temp_max ' °C')</td><td class='num'>$(Fmt $_.gpu_temp_max ' °C')</td>" +
        "<td class='num'>$(Fmt $_.cpu_w_max ' W') / $(Fmt $_.gpu_w_max ' W')</td><td>$(if ($_.cortada) { 'Cortada: ' + $_.cortada } else { 'Estable (' + $_.segundos + ' s)' })</td></tr>"
    }) -join "`n"
    $prog = ($Estado.programas | ForEach-Object { "<li>$(Html $_.nombre) - $(Html $_.resultado)</li>" }) -join "`n"
    $opt = ($Estado.optimizacion | ForEach-Object { "<li>$(Html $_)</li>" }) -join "`n"
    $uv = $Estado.undervolt
    $uvHtml = if ($uv) {
        "<h2>Undervolt de la placa de video</h2><table><thead><tr><td></td><td class='num'>Puntaje</td><td class='num'>Consumo máx</td><td class='num'>Temp. máx</td></tr></thead>" +
        "<tr><td>De fábrica</td><td class='num'>$('{0:N0}' -f $uv.fabrica.puntaje)</td><td class='num'>$(Fmt $uv.fabrica.w_max ' W')</td><td class='num'>$(Fmt $uv.fabrica.temp_max ' °C')</td></tr>" +
        "<tr><td>Con undervolt</td><td class='num'>$('{0:N0}' -f $uv.undervolt.puntaje)</td><td class='num'>$(Fmt $uv.undervolt.w_max ' W')</td><td class='num'>$(Fmt $uv.undervolt.temp_max ' °C')</td></tr></table>" +
        "<p style='font-size:13px;color:#667'>Ajuste hecho con MSI Afterburner: rendimiento similar con menos voltaje, así la placa consume menos, calienta menos y hace menos ruido. Afterburner lo aplica solo al iniciar Windows: no hace falta tocar nada.</p>"
    } else { '' }
    $drv = ($Estado.drivers | ForEach-Object { "<li>$(Html $_.origen): $(Html $_.resultado)</li>" }) -join "`n"

    $html = @"
<!DOCTYPE html><html lang="es"><head><meta charset="utf-8"><title>Informe de tu PC - $(Html $t.nombre)</title>
<style>
body{font-family:Segoe UI,Arial,sans-serif;max-width:860px;margin:30px auto;color:#1d2330;padding:0 16px}
h1{margin:0;font-size:26px} .sub{color:#667;margin:4px 0 24px} h2{font-size:18px;border-bottom:2px solid #e3e6ee;padding-bottom:6px;margin-top:28px}
table{width:100%;border-collapse:collapse} th,td{padding:7px 8px;border-bottom:1px solid #eceef3;text-align:left;font-size:14px;vertical-align:top}
th{width:170px;color:#556} .num{text-align:right;font-variant-numeric:tabular-nums} thead td{font-weight:600;color:#556}
li{margin:4px 0;font-size:14px} li.error{color:#b42318} li.aviso{color:#a15c00} li.ok{color:#1a7f37}
.pie{margin-top:36px;color:#667;font-size:13px;border-top:1px solid #e3e6ee;padding-top:12px}
</style></head><body>
<h1>$(Html $t.nombre) - Informe de tu PC</h1>
<div class="sub">Equipo $(Html $hw.equipo) $(if ($hw.serie) { '- serie ' + (Html $hw.serie) }) - $($fecha.ToString('dd/MM/yyyy HH:mm'))</div>
<h2>Componentes</h2><table>$equipo</table>
<h2>Pruebas de rendimiento y estabilidad</h2>
$(if ($pru) { "<table><thead><tr><td>Prueba</td><td class='num'>Puntaje Cinebench 2026</td><td class='num'>Temp. máx CPU</td><td class='num'>Temp. máx GPU</td><td class='num'>Consumo máx CPU / GPU</td><td>Resultado</td></tr></thead>$pru</table><p style='font-size:13px;color:#667'>Puntajes con la configuración de fábrica, medidos en nuestro taller. Sirven como referencia si en el futuro notás que la PC rinde menos.</p>" } else { '<p>No se realizaron pruebas.</p>' })
$uvHtml
$discosHtml
<h2>Revisión</h2><ul>$diag</ul>
$(if ($drv) { "<h2>Drivers</h2><ul>$drv</ul>" })
$(if ($prog) { "<h2>Programas instalados</h2><ul>$prog</ul>" })
$(if ($opt) { "<h2>Ajustes de Windows</h2><ul>$opt</ul>" })
<div class="pie">$(Html $t.nombre) - $(Html $t.direccion) - WhatsApp $(Html $t.whatsapp) - $(Html $t.web)</div>
</body></html>
"@
    $nombre = '{0:yyyy-MM-dd_HHmm}_{1}' -f $fecha, (($hw.serie, $hw.equipo | Where-Object { $_ -and $_ -notmatch 'default|to be filled|O\.E\.M' } | Select-Object -First 1) -replace '[^\w-]', '')
    $archHtml = Join-Path $CarpetaInformes "$nombre.html"
    $html | Set-Content -Encoding UTF8 $archHtml
    $Estado | ConvertTo-Json -Depth 8 | Set-Content -Encoding UTF8 (Join-Path $CarpetaInformes "$nombre.json")
    $escritorio = [Environment]::GetFolderPath('CommonDesktopDirectory')
    Copy-Item $archHtml (Join-Path $escritorio "Informe de tu PC - $($t.nombre).html") -Force
    Ok "Informe guardado en $archHtml"
    Ok 'Copia para el cliente en el escritorio.'
}

# ================================================================== REINICIO Y REANUDACIÓN
function Programar-Reanudacion {
    $accion = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -ExecutionPolicy Bypass -File `"$Base\aio.ps1`" -Auto -Reanudar"
    $disparo = New-ScheduledTaskTrigger -AtLogOn -User "$env:USERDOMAIN\$env:USERNAME"
    $ppal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType Interactive -RunLevel Highest
    Register-ScheduledTask -TaskName $TareaReanudar -Action $accion -Trigger $disparo -Principal $ppal -Force | Out-Null
}
function Quitar-Reanudacion { Unregister-ScheduledTask -TaskName $TareaReanudar -Confirm:$false -ErrorAction SilentlyContinue }

function Reiniciar-Y-Seguir {
    Guardar-Estado
    Programar-Reanudacion
    Aviso 'Hace falta reiniciar. El script sigue solo después de iniciar sesión (Ctrl+C para cancelar).'
    for ($i = 15; $i -gt 0; $i--) { Write-Host "`r  Reiniciando en $i s...  " -NoNewline; Start-Sleep 1 }
    Stop-Transcript | Out-Null
    Restart-Computer -Force
    exit
}

# ================================================================== FINALIZAR (entrega al cliente)
function Finalizar {
    Titulo 'Finalizar: quitar herramientas de prueba'
    # Cinebench y el lector de sensores ya no hacen falta. Se conservan los informes y los registros
    # (el undervolt lo mantiene MSI Afterburner).
    foreach ($c in 'herramientas\cinebench', 'herramientas\crystaldiskinfo', 'herramientas\lhm', 'herramientas\instaladores', 'herramientas\drivers', 'herramientas\winget') {
        $p = Join-Path $Base $c
        if (Test-Path $p) { Remove-Item $p -Recurse -Force -ErrorAction SilentlyContinue; Ok "Borrado $c" }
    }
    Get-ChildItem "$env:APPDATA\Maxon", "$env:LOCALAPPDATA\Maxon" -Directory -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match 'cinebench' } | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
    Get-ChildItem "$env:PUBLIC\Desktop", ([Environment]::GetFolderPath('Desktop')) -Filter '*Cinebench*.lnk' -ErrorAction SilentlyContinue | Remove-Item -Force
    Remove-Item $ArchivoEstado -ErrorAction SilentlyContinue
    Ok 'Cinebench quitado. La PC queda lista para entregar.'
}

# ================================================================== MODOS
function Modo-Automatico {
    if ($Reanudar) { Quitar-Reanudacion; Titulo 'Reanudando después del reinicio'; $Estado.reinicio_pendiente = $false; Guardar-Estado }
    if (-not (Paso-Hecho 'diagnostico')) { Diagnostico; Marcar-Paso 'diagnostico' }
    if (-not (Paso-Hecho 'drivers'))     { Drivers; Marcar-Paso 'drivers' }
    if (-not (Paso-Hecho 'programas'))   { Programas -Automatico; Marcar-Paso 'programas' }
    if (-not (Paso-Hecho 'optimizar'))   { Optimizar; Marcar-Paso 'optimizar' }
    if ($Estado.reinicio_pendiente -and -not (Paso-Hecho 'reinicio')) { Marcar-Paso 'reinicio'; Reiniciar-Y-Seguir }
    if (-not (Paso-Hecho 'diagnostico2')) { Diagnostico; Marcar-Paso 'diagnostico2' }   # se repite con drivers ya cargados
    if (-not (Paso-Hecho 'pruebas'))     { Pruebas; Marcar-Paso 'pruebas' }
    Informe
    Remove-Item $ArchivoEstado -ErrorAction SilentlyContinue
    Titulo 'Listo'
}

function Menu {
    while ($true) {
        Titulo "$($Cfg.taller.nombre) AIO"
        Write-Host '   1. Diagnóstico (componentes, RAM/XMP, monitor, drivers faltantes)'
        Write-Host '   2. Drivers (pendrive + Windows Update)'
        Write-Host '   3. Programas (elegir qué instalar)'
        Write-Host '   4. Optimizar Windows'
        Write-Host '   5. Pruebas de estabilidad + Cinebench 2026 (CPU y GPU)'
        Write-Host '   6. Generar informe'
        Write-Host '   7. Undervolt: probar los perfiles de MSI Afterburner y elegir uno'
        Write-Host '   8. Quitar undervolt (sacar el perfil de inicio de Afterburner)'
        Write-Host '   9. Finalizar: borrar Cinebench y herramientas de prueba (al terminar los tuneos)'
        Write-Host '   A. Todo automático'
        Write-Host '   0. Salir'
        switch ((Read-Host '  Opción').Trim().ToUpper()) {
            '1' { Diagnostico }
            '2' { Drivers }
            '3' { Programas }
            '4' { Optimizar }
            '5' { Pruebas }
            '6' { Informe }
            '7' { Undervolt-Gpu }
            '8' { UV-Revertir }
            '9' { Finalizar }
            'A' { Modo-Automatico; return }
            '0' { return }
            default { }
        }
        if ($Estado.reinicio_pendiente) { Aviso 'Hay cambios que necesitan reiniciar la PC.' }
    }
}

if ($Auto) { Modo-Automatico } else { Menu }
if ($Script:LHM) { try { $Script:LHM.Close() } catch {} }
Stop-Transcript | Out-Null
