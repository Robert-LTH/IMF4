# Copilot Instructions — Image Factory 4 (IMF4)

Image Factory is a PowerShell automation toolchain that builds, validates, and reports on Windows deployment images using **plain Hyper-V + WinPE/DISM** (MDT-free), orchestrated from a Windows Forms GUI (`IMF.ps1`). It runs against real infrastructure (Hyper-V hosts, an SMB deployment share, optional SCVMM), so changes must preserve operator workflows.

## Environment & prerequisites

- Targets **Windows PowerShell 5.0+** on Windows only (`Functions/IMFFunctions/IMFFunctions.psd1` declares `PowerShellVersion = '5.0'`). Do not assume PowerShell Core compatibility without verifying.
- Runtime dependencies:
  - The **IMFFunctions** module, installed by copying `Functions\IMFFunctions` to `C:\Program Files\WindowsPowerShell\Modules` (see [IMF-Configure.ps1](/Scripts/IMF-Configure.ps1)).
  - `DISM.exe` (`dism.exe`) for capturing/committing WIM images.
  - The **SCVmm** module for VM-level import into System Center ([IMF-SCVMMImport.ps1](/Scripts/IMF-SCVMMImport.ps1)); without it the script exits "Fail".
  - MDT, PSINI and the MDTProvider drive are **no longer used** — settings live in [IMF.xml](/IMF.xml) and the deployment share is a plain SMB folder created by `Initialize-ImfDeploymentShare`.
- Scripts require **RunAsAdministrator** on the build host and admin access to a Hyper-V host (`Test-VIAHypervConnection`) plus write access to the deployment share (default `C:\DeployShare`, shared as its own leaf name + `$`). Several scripts create/delete VMs and touch virtual switches; keep validate-before-mutate ordering intact.
- The boot image used for WinPE capture requires a Windows ADK-built, winpeshl-launchable `boot.wim` placed in the share under `boot\`, or supplied via `IMF-UpdateBootImage.ps1 -BootWim <path>`.

## Commands

There is no formal test or lint suite. Validation is done manually:

- Run one script directly, e.g.:
  ```powershell
  # Configure settings (writes IMF.xml)
  .\Scripts\IMF-Configure.ps1 -DeploymentShare C:\DeployShare -StartUpRAM 4 -Computername $env:COMPUTERNAME

  # Full pipeline stages
  .\Scripts\IMF-ImportISO.ps1 -ISOImage <iso> -OSFolder W10x6417091 -OrgName ViaMonstra
  .\Scripts\IMF-Build.ps1 -EnableWSUS True        # -TestMode $True logs actions without executing them
  .\Scripts\IMF-VerifyBuild.ps1 -KeepVMs False
  ```
- Launch the GUI: `powershell -sta .\IMF.ps1` (loads WinForms).
- [SampleScript.ps1](/SampleScript.ps1) is a working run-order reference for the full pipeline.
- Parse-check any modified script before finishing:
  ```powershell
  pwsh -NoProfile -Command "[void][System.Management.Automation.Language.Parser]::ParseFile('full\path.ps1', [ref]$null, [ref]$err); $err"
  ```

## Architecture

### Pipeline flow
1. **`IMF-Configure.ps1`** — seeds all runtime settings into [IMF.xml](/IMF.xml) (Deployment share + boot image, Hyper-V host params, build account, SCVMM server). Every other script reads config from this single XML file; most no longer take settings as parameters.
2. **`IMF-Install.ps1`** — creates the plain SMB deployment share (`$leaf$`) and local build account; `IMF-Uninstall.ps1` tears both down.
3. **`IMF-ImportISO.ps1`** — copies OS ISOs into the deployment share's source-tree folders (`OSFolder` layout on the share) and records them in the import manifest for later builds.
4. **`IMF-UpdateBootImage.ps1`** — mounts `boot\boot.wim` with DISM and injects the WinPE engine scripts (`Scripts\WinPE\*`, `winpeshl.ini`, a bootstrap INI pointing at the share), then commits.
5. **`IMF-Build.ps1`** — core orchestrator: reads `Config\ImportManifest.ini`, spins up Gen1 Hyper-V VMs per reference image booted from the PE boot image (concurrency capped by `ConcurrentRunningVMs`), passes each VM its serial-keyed config (`Config\Images\<Serial>.ini` written via `Write-ImfImageConfig`), lets [IMFDeploy.ps1](/Scripts/WinPE/IMFDeploy.ps1) run the install + capture, and stores WIMs under `<share>\Captures\<VMName>.wim`. VM status is reported back via status files (`Logs\<Serial>.status`, read by `Get-ImfVmStatus`), not task sequences or MDT monitoring. `-TestMode $True` skips destructive VM actions.
6. **`IMF-VerifyBuild.ps1`** — polls build status files and validates captures; cleans up VMs unless `-KeepVMs`. **`IMF-GenerateReport.ps1`**, **`IMF-Archive.ps1`**, **`IMF-ConvertToVHD.ps1`**, **`IMF-SCVMMImport.ps1`** — post-build steps; SCVMMImport copies `Captures\*.wim` into a staging folder and imports them as OS profiles via the SCVmm cmdlets.

### Config: IMF.xml is the single source of truth
Sections: `ConcurrentRunningVMs`, `CustomerName`, `Deployment\*` (`DeploymentShare`, `PEBootImage`), `HyperV\*` (host, paths, RAM/CPU; note `<NoCPU>` holds a count), `Security\BuildAccount`, `SCVMM`. When editing code that reads settings, follow the existing pattern: `[xml]$Settings = Get-Content $XMLFile` then `$Settings.Settings.<Section>.<Element>`.

### GUI (`IMF.ps1` + [IMF-Display.txt](/Scripts/IMF-Display.txt))
A Windows Forms app built with hand-written `New-Object System.Windows.Forms.*` code (IDE-generated style). Button handlers dispatch to the same pipeline scripts (via the Configure script's parameters, which is what persists settings to IMF.xml). `$Global:writetoscreen` / `$Global:writetolistbox` control output routing into the log/listbox; preserve these globals when touching logging or display code.

### Shared module ([IMFFunctions.psm1](/Functions/IMFFunctions/IMFFunctions.psm1))
Exports nine functions — put new shared logic here rather than duplicating it across scripts:
- `Write-Log`, `Update-Log`, `Start-Log` — CMTrace-format logging to `$Global:ScriptLogFilePath` (`<repo root>\IMF.log`). All scripts set this global plus `$Global:writetoscreen`.
- `Test-VIAHypervConnection` — preflight check for the Hyper-V host, ISO/VHD locations, and virtual switch.
- `Read-ImfIniFile`, `Write-ImfIniFile`, `Write-ImfImageConfig` — INI read/write helpers; image configs are keyed per VM serial under `Config\Images\`.
- `Initialize-ImfDeploymentShare` — creates the SMB share for the deployment folder (named `<leaf>$`) and returns its UNC path.
- `Get-ImfVmStatus` — reads status files written by the WinPE engine from `<share>\Logs\`.

### WinPE engine ([Scripts\WinPE\](/Scripts/WinPE))
`IMFDeploy.ps1` + supporting scripts run **inside WinPE on each build VM** (booted via `winpeshl.ini` → `RunEngine.cmd`). Locate the bootstrap settings from `%SystemDrive%\IMFBootstrap.ini` first, falling back to `X:\Scripts\WinPE\IMFBootstrap.ini`; `$DeployRoot\Config\Base.ini` supplies reference-image settings. Keep these scripts WinPE-compatible (minimal OS surface, no non-PE modules); the build host never depends on them except through DISM injection.

### MDTApps folder
Legacy **MDT Deployment Workbench** action scripts, kept for historical reference only — the MDT-free pipeline does not invoke them. Post-deployment apps now live on the deployment share (`<share>\Apps\`) and are consumed at build time by `IMF-Build.ps1`. Do not extend or wire the old folder into the new flow without a deliberate design decision.

## Key conventions

- **Script headers**: every script carries comment-based help with Synopsis/Description/Created/Updated blocks; keep the version-history style (e.g. `Version: 3.1` → `3.2`) when bumping.
- **Param pattern**: `[cmdletbinding(SupportsShouldProcess=$True)]` on `param()`; `[ValidateSet($True,$False)]` for booleans (legacy idiom — don't "modernize" unrequested); defaults are sentinel strings like `"NA"` rather than values read from XML.
- **Init pattern**: scripts begin with `$CurrentPath = split-path -parent $MyInvocation.MyCommand.Path`, derive `$RootPath`, then set the same three globals (`ScriptLogFilePath`, `XMLFile`, `writetoscreen`) identically in every file.
- **Fail-fast**: preflight failures use `Write-Log ... ; break` or `Return "Fail"; Exit` (inaccessible deployment share, missing boot image, no Hyper-V host). Match this style for any new validation.
- Keep LF line endings (`.gitattributes`: `* text=auto`). Some scripts (`IMF-Configure.ps1`, `SampleScript.ps1`) carry UTF-8 BOMs; don't strip encodings when editing those files.

## Not applicable

There is no CI, Pester suite, or packaging beyond the module `.psd1`; don't add these unrequested. Never rename IMF.xml element names (e.g. `Deployment\*`, `HyperV\*`) — they are a contract consumed by every script; only add new elements through `IMF-Configure.ps1` so the seeded defaults stay in one place.