#requires -Version 5.1
<#
.SYNOPSIS
  Unified PowerShell configuration & shared helper library for AI Short-Drama Workbench.
  Dot-source this file from any script:  . (Join-Path $PSScriptRoot 'WorkbenchConfig.ps1')
  Resolution order: explicit parameter > H3_* env var > workbench.config.json > portable auto-discovery.
#>

function Format-InvariantFloat {
    param([double]$Value, [int]$Decimals = 3)
    $fmt = if ($Decimals -ge 0) { "F$Decimals" } else { "G" }
    return $Value.ToString($fmt, [System.Globalization.CultureInfo]::InvariantCulture)
}

function Resolve-WorkbenchPath {
    param(
        [string]$Path,
        [string]$BaseDir = $PSScriptRoot
    )
    if ([string]::IsNullOrWhiteSpace($Path)) { return '' }
    $expanded = [Environment]::ExpandEnvironmentVariables($Path.Trim())
    if ([IO.Path]::IsPathRooted($expanded)) { return [IO.Path]::GetFullPath($expanded) }
    $root = if ($BaseDir) { $BaseDir } else { $PSScriptRoot }
    return [IO.Path]::GetFullPath((Join-Path $root $expanded))
}

function Find-WinGetFfmpegBinary {
    param([Parameter(Mandatory = $true)][string]$ExeName)
    $cmd = Get-Command $ExeName -ErrorAction SilentlyContinue
    if ($cmd -and $cmd.Source -and (Test-Path -LiteralPath $cmd.Source)) { return $cmd.Source }
    if ($env:LOCALAPPDATA) {
        $pat = Join-Path $env:LOCALAPPDATA "Microsoft\WinGet\Packages\Gyan.FFmpeg*\*\bin\$ExeName"
        $found = @(Get-ChildItem -Path $pat -File -ErrorAction SilentlyContinue | Sort-Object FullName -Descending)
        if ($found.Count -gt 0) { return $found[0].FullName }
    }
    return $ExeName
}

function Get-WorkbenchConfig {
    param(
        [string]$RootDir = $PSScriptRoot,
        [string]$ConfigPath = ''
    )
    $root = if ($RootDir) { [IO.Path]::GetFullPath($RootDir) } else { [IO.Path]::GetFullPath($PSScriptRoot) }

    $candidates = @()
    if ($ConfigPath) { $candidates += $ConfigPath }
    if ($env:H3_WORKBENCH_CONFIG) { $candidates += $env:H3_WORKBENCH_CONFIG }
    $candidates += (Join-Path $root 'workbench.config.json')
    $candidates += (Join-Path $root 'workbench.config.example.json')

    $raw = $null
    $loadedFrom = ''
    foreach ($c in $candidates) {
        if ($c -and (Test-Path -LiteralPath $c)) {
            try {
                $raw = Get-Content -LiteralPath $c -Raw -Encoding UTF8 | ConvertFrom-Json
                $loadedFrom = $c
                break
            } catch {}
        }
    }

    $getVal = {
        param($obj, [string[]]$keys, $def)
        $cur = $obj
        foreach ($k in $keys) {
            if ($null -eq $cur -or -not ($cur.PSObject.Properties.Name -contains $k)) { return $def }
            $cur = $cur.$k
        }
        if ($null -eq $cur -or ([string]::IsNullOrWhiteSpace([string]$cur) -and $cur -is [string])) { return $def }
        return $cur
    }

    # Resolve ComfyUI portable runtime
    $comfyRuntime = if ($env:H3_COMFY_RUNTIME) { Resolve-WorkbenchPath $env:H3_COMFY_RUNTIME $root } else {
        $cv = & $getVal $raw @('paths', 'comfy_runtime') ''
        if ($cv) { Resolve-WorkbenchPath $cv $root } else {
            # Portable auto-discovery: local ./runtime/ComfyUI_windows_portable or sibling
            $cands = @(
                (Join-Path $root 'runtime\ComfyUI_windows_portable'),
                (Join-Path (Split-Path (Split-Path $root -Parent) -Parent) 'image-generation\runtime\ComfyUI_windows_portable')
            )
            $hit = ''
            foreach ($cand in $cands) { if (Test-Path -LiteralPath $cand) { $hit = $cand; break } }
            $hit
        }
    }

    # Resolve Python
    $pythonExe = if ($env:H3_PYTHON) { Resolve-WorkbenchPath $env:H3_PYTHON $root } else {
        $cv = & $getVal $raw @('paths', 'python_exe') ''
        if ($cv) { Resolve-WorkbenchPath $cv $root }
        elseif ($comfyRuntime -and (Test-Path -LiteralPath (Join-Path $comfyRuntime 'python_embeded\python.exe'))) {
            Join-Path $comfyRuntime 'python_embeded\python.exe'
        } else {
            $pc = Get-Command python -ErrorAction SilentlyContinue
            if ($pc) { $pc.Source } else { 'python' }
        }
    }

    # Resolve FFmpeg / FFprobe (PATH -> config -> dynamic WinGet)
    $ffmpegExe = if ($env:H3_FFMPEG) { Resolve-WorkbenchPath $env:H3_FFMPEG $root } else {
        $cv = & $getVal $raw @('paths', 'ffmpeg') ''
        if ($cv -and (Test-Path -LiteralPath (Resolve-WorkbenchPath $cv $root))) { Resolve-WorkbenchPath $cv $root }
        else { Find-WinGetFfmpegBinary 'ffmpeg.exe' }
    }
    $ffprobeExe = if ($env:H3_FFPROBE) { Resolve-WorkbenchPath $env:H3_FFPROBE $root } else {
        $cv = & $getVal $raw @('paths', 'ffprobe') ''
        if ($cv -and (Test-Path -LiteralPath (Resolve-WorkbenchPath $cv $root))) { Resolve-WorkbenchPath $cv $root }
        else { Find-WinGetFfmpegBinary 'ffprobe.exe' }
    }

    # Image generation companion paths (optional)
    $imgRoot = if ($env:H3_IMAGE_GEN_DIR) { Resolve-WorkbenchPath $env:H3_IMAGE_GEN_DIR $root } else {
        $cv = & $getVal $raw @('paths', 'image_gen_root') ''
        if ($cv) { Resolve-WorkbenchPath $cv $root } else { '' }
    }
    $imgIn = & $getVal $raw @('paths', 'image_gen_inputs') ''
    $imgIn = if ($imgIn) { Resolve-WorkbenchPath $imgIn $root } elseif ($imgRoot) { Join-Path $imgRoot 'inputs' } else { '' }
    $imgOut = & $getVal $raw @('paths', 'image_gen_outputs') ''
    $imgOut = if ($imgOut) { Resolve-WorkbenchPath $imgOut $root } elseif ($imgRoot) { Join-Path $imgRoot 'outputs' } else { '' }

    # InsightFace buffalo_l model dir
    $insightDir = if ($env:H3_INSIGHTFACE_DIR) { Resolve-WorkbenchPath $env:H3_INSIGHTFACE_DIR $root } else {
        $cv = & $getVal $raw @('paths', 'insightface_model_dir') ''
        if ($cv) { Resolve-WorkbenchPath $cv $root }
        elseif (Test-Path -LiteralPath (Join-Path $root 'models\insightface\models\buffalo_l')) { Join-Path $root 'models\insightface\models\buffalo_l' }
        else { Join-Path $env:USERPROFILE '.insightface\models\buffalo_l' }
    }

    # Breeze TTS paths (optional)
    $breezeExe = if ($env:H3_BREEZE_EXE) { Resolve-WorkbenchPath $env:H3_BREEZE_EXE $root } else {
        $cv = & $getVal $raw @('paths', 'breeze_exe') ''
        if ($cv) { Resolve-WorkbenchPath $cv $root } else { '' }
    }
    $breezeModel = if ($env:H3_BREEZE_MODEL) { Resolve-WorkbenchPath $env:H3_BREEZE_MODEL $root } else {
        $cv = & $getVal $raw @('paths', 'breeze_model') ''
        if ($cv) { Resolve-WorkbenchPath $cv $root } else { '' }
    }
    $voicesDir = if ($env:H3_VOICES_DIR) { Resolve-WorkbenchPath $env:H3_VOICES_DIR $root } else {
        Resolve-WorkbenchPath (& $getVal $raw @('paths', 'voices_dir') 'assets/voices') $root
    }
    $gpuLock = if ($env:H3_GPU_LOCK_FILE) { Resolve-WorkbenchPath $env:H3_GPU_LOCK_FILE $root } else {
        $cv = & $getVal $raw @('paths', 'gpu_lock_file') ''
        if ($cv) { Resolve-WorkbenchPath $cv $root } else { Join-Path $env:TEMP 'ai-shortdrama-gpu.lock.json' }
    }

    # Character refs & extensible multi-character registry (explicit registered file allowlist, zero name-pattern wildcards)
    $maleRefs = @(& $getVal $raw @('characters', 'male_refs') @() | Where-Object { $_ } | ForEach-Object { Resolve-WorkbenchPath $_ $root })
    $femaleRefs = @(& $getVal $raw @('characters', 'female_refs') @() | Where-Object { $_ } | ForEach-Object { Resolve-WorkbenchPath $_ $root })

    $rootFullPrefix = ([IO.Path]::GetFullPath($root).TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar)
    $toCanonRel = {
        param([string]$pVal)
        if ([string]::IsNullOrWhiteSpace($pVal)) { return '' }
        try {
            $abs = Resolve-WorkbenchPath $pVal $root
            if (-not $abs.StartsWith($rootFullPrefix, [StringComparison]::OrdinalIgnoreCase)) { return '' }
            $rel = [regex]::Replace($abs.Substring($rootFullPrefix.Length).Replace('\', '/').TrimStart('/'), '/+', '/')
            return $rel.ToLowerInvariant()
        } catch { return '' }
    }

    $defaultApprovedFiles = @(
        'assets/examples/female_lead/tight_face_9x16.png',
        'assets/examples/female_lead/front.png',
        'assets/examples/female_lead/3q_left.png',
        'assets/examples/female_lead/3q_right.png',
        'assets/examples/female_lead/side_3q_right.png',
        'assets/examples/female_lead/side_profile_right.png',
        'assets/examples/male_lead/tight_face_9x16.png',
        'assets/examples/male_lead/front.png',
        'assets/examples/male_lead/3q_left.png',
        'assets/examples/male_lead/3q_right.png',
        'assets/examples/male_lead/side_3q_left.png',
        'assets/examples/male_lead/side_profile_left.png'
    )
    $defaultBannedPatterns = @(
        '(?i)(^|/)wardrobe/',
        '(?i)(^|/)anatomy-ref/'
    )

    $approvedFileList = New-Object System.Collections.Generic.List[string]
    $approvedFileToCharId = @{}
    $approvedPatSet = New-Object System.Collections.Generic.List[string]
    $bannedSet = New-Object System.Collections.Generic.List[string]
    $addUnique = {
        param([System.Collections.Generic.List[string]]$List, [object[]]$Items)
        foreach ($it in @($Items)) {
            $s = if ($null -ne $it) { [string]$it } else { '' }
            if ($s -and -not $List.Contains($s)) { $List.Add($s) }
        }
    }
    $addApprovedFile = {
        param([string]$pRaw, [string]$ownerCid)
        $cRel = & $toCanonRel $pRaw
        if (-not $cRel) { return }
        if (-not $approvedFileList.Contains($cRel)) { $approvedFileList.Add($cRel) }
        if ($ownerCid -and -not $approvedFileToCharId.ContainsKey($cRel)) {
            $approvedFileToCharId[$cRel] = $ownerCid
        }
        $exactPat = '(?i)^' + [regex]::Escape($cRel) + '$'
        if (-not $approvedPatSet.Contains($exactPat)) { $approvedPatSet.Add($exactPat) }
    }

    foreach ($af in @(& $getVal $raw @('characters', 'approved_identity_files') @() | Where-Object { $_ })) {
        & $addApprovedFile ([string]$af) ''
    }
    $cfgBanned = @(& $getVal $raw @('characters', 'banned_identity_patterns') @() | Where-Object { $_ })
    & $addUnique $bannedSet $cfgBanned

    $characterRegistry = [ordered]@{}
    $regRaw = & $getVal $raw @('characters', 'registry') $null
    if ($null -ne $regRaw -and $regRaw.PSObject) {
        foreach ($prop in $regRaw.PSObject.Properties) {
            $cid = [string]$prop.Name
            $ent = $prop.Value
            if (-not $cid -or $null -eq $ent) { continue }
            $role = if ($ent.PSObject.Properties['role'] -and $ent.role) { [string]$ent.role } else { $cid }
            $dname = if ($ent.PSObject.Properties['display_name'] -and $ent.display_name) { [string]$ent.display_name } else { $cid }
            $voice = if ($ent.PSObject.Properties['voice'] -and $ent.voice) { [string]$ent.voice } else { '' }
            $famTokens = @(if ($ent.PSObject.Properties['family_tokens'] -and $ent.family_tokens) { @($ent.family_tokens | Where-Object { $_ } | ForEach-Object { [string]$_ }) } else { @($cid, $role) })
            $idRefsRaw = @(if ($ent.PSObject.Properties['identity_refs'] -and $ent.identity_refs) { @($ent.identity_refs | Where-Object { $_ } | ForEach-Object { [string]$_ }) } else { @() })
            $profRefsRaw = @(if ($ent.PSObject.Properties['profile_refs'] -and $ent.profile_refs) { @($ent.profile_refs | Where-Object { $_ } | ForEach-Object { [string]$_ }) } else { @() })
            $extraFilesRaw = @(if ($ent.PSObject.Properties['approved_files'] -and $ent.approved_files) { @($ent.approved_files | Where-Object { $_ } | ForEach-Object { [string]$_ }) } else { @() })
            $idRefs = @($idRefsRaw | ForEach-Object { Resolve-WorkbenchPath $_ $root })
            $profRefs = @($profRefsRaw | ForEach-Object { Resolve-WorkbenchPath $_ $root })
            $entBanned = @(if ($ent.PSObject.Properties['banned_patterns'] -and $ent.banned_patterns) { @($ent.banned_patterns | Where-Object { $_ } | ForEach-Object { [string]$_ }) } else { @() })
            $entCanonFiles = New-Object System.Collections.Generic.List[string]
            foreach ($rf in ($idRefsRaw + $profRefsRaw + $extraFilesRaw)) {
                $cr = & $toCanonRel $rf
                if ($cr) {
                    if (-not $entCanonFiles.Contains($cr)) { $entCanonFiles.Add($cr) }
                    & $addApprovedFile $rf $cid
                }
            }
            & $addUnique $bannedSet $entBanned
            $characterRegistry[$cid] = [pscustomobject]@{
                Id             = $cid
                Role           = $role
                DisplayName    = $dname
                Voice          = $voice
                FamilyTokens   = $famTokens
                IdentityRefs   = $idRefs
                ProfileRefs    = $profRefs
                ApprovedFiles  = @($entCanonFiles.ToArray())
                BannedPatterns = $entBanned
            }
            if ($maleRefs.Count -eq 0 -and $role -eq 'male' -and $idRefs.Count -gt 0) { $maleRefs = $idRefs }
            if ($femaleRefs.Count -eq 0 -and $role -eq 'female' -and $idRefs.Count -gt 0) { $femaleRefs = $idRefs }
        }
    }
    if ($approvedFileList.Count -eq 0) {
        foreach ($df in $defaultApprovedFiles) {
            $owner = if ($df -match 'female_lead') { 'female_lead' } elseif ($df -match 'male_lead') { 'male_lead' } else { '' }
            & $addApprovedFile $df $owner
        }
    }
    if ($bannedSet.Count -eq 0) { & $addUnique $bannedSet $defaultBannedPatterns }
    $approvedIdFiles    = @($approvedFileList.ToArray())
    $approvedIdPatterns = @($approvedPatSet.ToArray())
    $bannedIdPatterns   = @($bannedSet.ToArray())

    return [pscustomobject]@{
        Root                 = $root
        ConfigFile           = $loadedFrom
        ComfyRuntime         = $comfyRuntime
        PythonExe            = $pythonExe
        FfmpegExe            = $ffmpegExe
        FfprobeExe           = $ffprobeExe
        ImageGenRoot         = $imgRoot
        ImageGenInputs       = $imgIn
        ImageGenOutputs      = $imgOut
        InsightFaceDir       = $insightDir
        BreezeExe            = $breezeExe
        BreezeModel          = $breezeModel
        VoicesDir            = $voicesDir
        GpuLockFile          = $gpuLock
        VideoHost            = [string](& $getVal $raw @('services', 'video_host') '127.0.0.1')
        VideoPort            = [int](& $getVal $raw @('services', 'video_port') 8190)
        ImageHost            = [string](& $getVal $raw @('services', 'image_host') '127.0.0.1')
        ImagePort            = [int](& $getVal $raw @('services', 'image_port') 8189)
        ConflictPorts        = @(& $getVal $raw @('services', 'conflict_ports') @(8189, 8190))
        ConflictProcesses    = @(& $getVal $raw @('services', 'conflict_processes') @('llama-server'))
        VramGb               = [int](& $getVal $raw @('hardware', 'vram_gb') 8)
        MaxSafeDenseTokens   = [int](& $getVal $raw @('hardware', 'max_safe_dense_tokens') 145000)
        MaxSafePixels        = [int](& $getVal $raw @('hardware', 'max_safe_pixels') 950000)
        ReserveVramGb        = [double](& $getVal $raw @('hardware', 'reserve_vram_gb') 1.0)
        VramHeadroomGb       = [double](& $getVal $raw @('hardware', 'vram_headroom_gb') 1.5)
        UseSageAttention     = [bool](& $getVal $raw @('hardware', 'use_sage_attention') $true)
        FastMode             = [bool](& $getVal $raw @('hardware', 'fast_mode') $true)
        WhitelistCustomNodes = @(& $getVal $raw @('hardware', 'whitelist_custom_nodes') @('ComfyUI-ClipProj'))
        Models               = [pscustomobject]@{
            VideoUnet        = [string](& $getVal $raw @('models', 'video_unet') 'minimax_h3_8b_int8.safetensors')
            VideoTextEncoder = [string](& $getVal $raw @('models', 'video_text_encoder') 'qwen3vl_8b_fp8.safetensors')
            VideoVae         = [string](& $getVal $raw @('models', 'video_vae') 'minimax_h3_video_vae_int8_convrot.safetensors')
            AudioVae         = [string](& $getVal $raw @('models', 'audio_vae') 'minimax_h3_audio_vae_fp32.safetensors')
            ClipProj         = [string](& $getVal $raw @('models', 'clip_proj') 'mmh3-8b-ClipProj-v3.1.safetensors')
            ControlNet       = [string](& $getVal $raw @('models', 'controlnet') 'minimax_h3_fun_controlnet_union_pruned_int8_convrot.safetensors')
            Upscale2x        = [string](& $getVal $raw @('models', 'upscale_2x') '2xNomosUni_span_multijpg_ldl.safetensors')
            Upscale4x        = [string](& $getVal $raw @('models', 'upscale_4x') '4xNomosWebPhoto_RealPLKSR.safetensors')
            VfiRife          = [string](& $getVal $raw @('models', 'vfi_rife') 'rife_v4.26_heavy.safetensors')
            ImageUnet        = [string](& $getVal $raw @('models', 'image_unet') 'qwen_image_2.1_int8_convrot.safetensors')
            ImageVae         = [string](& $getVal $raw @('models', 'image_vae') 'qwen_image_2.1_vae_bf16.safetensors')
        }
        DefaultLanguage       = [string](& $getVal $raw @('defaults', 'language') 'auto')
        DefaultTextureLook    = [string](& $getVal $raw @('defaults', 'texture_look') 'shot on a 35mm cinema prime lens, authentic unretouched natural skin pores, distinct individual eyelashes, clear iris catchlights, natural hair strands catching light, fine fabric weave, subtle organic film grain, anatomy-correct hands, no airbrushed plastic skin, no beauty-filter smoothing, no watermark, no text')
        DefaultUpscaleProfile = [string](& $getVal $raw @('defaults', 'upscale_profile') 'cinema')
        DefaultAudioMode      = [string](& $getVal $raw @('defaults', 'audio_mode') 'breeze_lipsync')
        RecommendedPreset     = [string](& $getVal $raw @('defaults', 'recommended_preset') '9x16-576x1024')
        RecommendedPreset16x9 = [string](& $getVal $raw @('defaults', 'recommended_preset_16x9') '16x9-1024x576')
        RecommendedMaxRefs    = [int](& $getVal $raw @('defaults', 'recommended_max_refs') 2)
        RecommendedSteps      = [int](& $getVal $raw @('defaults', 'recommended_steps') 8)
        RecommendedImageRes   = [int](& $getVal $raw @('defaults', 'recommended_image_res') 1024)
        RecommendedRefPolicy  = [string](& $getVal $raw @('defaults', 'recommended_ref_policy') 'Keep <=2 refs per segment; use off-camera side refs for side/dialogue shots')
        MaleRefs                 = $maleRefs
        FemaleRefs               = $femaleRefs
        ApprovedIdentityFiles    = $approvedIdFiles
        ApprovedFileToCharId     = $approvedFileToCharId
        ApprovedIdentityPatterns = $approvedIdPatterns
        BannedIdentityPatterns   = $bannedIdPatterns
        CharacterRegistry        = $characterRegistry
        Geometry             = [pscustomobject]@{
            EyeDeltaMin      = [double](& $getVal $raw @('characters', 'couple_geometry', 'eye_delta_min') 0.15)
            EyeDeltaMax      = [double](& $getVal $raw @('characters', 'couple_geometry', 'eye_delta_max') 0.38)
            MaleNeckMax      = [double](& $getVal $raw @('characters', 'couple_geometry', 'male_neck_max') 0.42)
            FaceScaleMin     = [double](& $getVal $raw @('characters', 'couple_geometry', 'face_scale_min') 0.80)
            FaceScaleMax     = [double](& $getVal $raw @('characters', 'couple_geometry', 'face_scale_max') 1.15)
            SimMin           = [double](& $getVal $raw @('characters', 'couple_geometry', 'sim_min') 0.72)
        }
    }
}

function Invoke-PythonJson {
    <#
    .SYNOPSIS
      Safely executes a Python script returning JSON on stdout while isolating stderr into a temp file
      and enforcing UTF-8 encoding (prevents ONNX/OpenCV/FFmpeg stderr warnings from corrupting JSON).
    #>
    param(
        [Parameter(Mandatory = $true)][string]$PythonExe,
        [Parameter(Mandatory = $true)][string]$ScriptPath,
        [string[]]$Arguments = @()
    )
    $prevOut = [Console]::OutputEncoding
    $prevIo = $env:PYTHONIOENCODING
    $prevUtf8 = $env:PYTHONUTF8
    $errFile = [IO.Path]::Combine([IO.Path]::GetTempPath(), "h3-pyerr-$([guid]::NewGuid().ToString('N').Substring(0,8)).log")
    try {
        [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
        $env:PYTHONIOENCODING = 'utf-8'
        $env:PYTHONUTF8 = '1'
        $prevEap = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        $raw = & $PythonExe $ScriptPath @Arguments 2> $errFile
        $code = $LASTEXITCODE
        $ErrorActionPreference = $prevEap
        $stderrTxt = if (Test-Path -LiteralPath $errFile) { (Get-Content -LiteralPath $errFile -Raw -ErrorAction SilentlyContinue) } else { '' }
        $stdoutTxt = if ($null -ne $raw) { (@($raw) -join "`n").Trim() } else { '' }
        $parsed = $null
        if ($stdoutTxt) {
            try { $parsed = $stdoutTxt | ConvertFrom-Json } catch {}
        }
        return [pscustomobject]@{
            ExitCode = $code
            Stdout   = $stdoutTxt
            Stderr   = $stderrTxt
            Data     = $parsed
        }
    } finally {
        [Console]::OutputEncoding = $prevOut
        if ($null -eq $prevIo) { Remove-Item Env:PYTHONIOENCODING -ErrorAction SilentlyContinue } else { $env:PYTHONIOENCODING = $prevIo }
        if ($null -eq $prevUtf8) { Remove-Item Env:PYTHONUTF8 -ErrorAction SilentlyContinue } else { $env:PYTHONUTF8 = $prevUtf8 }
        Remove-Item -LiteralPath $errFile -Force -ErrorAction SilentlyContinue
    }
}
