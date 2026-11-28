# ============================================================
#  linzhiran-chat-1.x 部署硬件检测脚本
#  用途：检测本机内存/CPU/GPU 是否满足 linzhiran chat 1.x 部署条件
#  运行：powershell -ExecutionPolicy Bypass -File .\linzhiran-chat-check.ps1
#  适用：Windows PowerShell 5.1+ / PowerShell 7+
# ============================================================

# ---------- 部署要求（可按需修改） ----------
$Req = @{
    MinCpuCores      = 4        # 最低 CPU 核心数（硬性要求）
    MinRamGB         = 8        # 最低内存（GB），低于此值不建议部署
    RecommendedRamGB = 16       # 推荐内存（GB），达到此值为"流畅"
    MaxGpuTokPerSec  = 100      # GPU 模式输出速度上限 (tok/s)
    CpuTokPerSec     = 8        # 纯 CPU 模式预估输出速度 (tok/s)
}

# GPU 显存 -> 预估 tok/s 对照表（Q4 量化 7B 级模型的粗略估算）
$GpuSpeedTable = @(
    @{ MinVramGB = 16; Tok = 100 }
    @{ MinVramGB = 12; Tok = 80  }
    @{ MinVramGB = 10; Tok = 70  }
    @{ MinVramGB = 8;  Tok = 55  }
    @{ MinVramGB = 6;  Tok = 40  }
    @{ MinVramGB = 4;  Tok = 25  }
    @{ MinVramGB = 2;  Tok = 15  }
)

# ---------- 工具函数 ----------
function Write-Check($ok, $label, $detail) {
    if ($ok -eq $true)      { $tag = '[通过]'; $color = 'Green' }
    elseif ($ok -eq 'warn') { $tag = '[警告]'; $color = 'Yellow' }
    else                    { $tag = '[失败]'; $color = 'Red'   }
    Write-Host ("{0} {1}  {2}" -f $tag, $label, $detail) -ForegroundColor $color
}

function Get-GpuVramGB($gpu) {
    # Win32_VideoController 的 AdapterRAM 在部分驱动下会溢出封顶在 4GB，
    # 所以优先尝试 nvidia-smi，再回退到注册表/AdapterRAM。
    $vramBytes = $null

    # 1) nvidia-smi（NVIDIA 卡最准确）
    $smi = Get-Command nvidia-smi -ErrorAction SilentlyContinue
    if ($smi) {
        try {
            $out = & nvidia-smi --query-gpu=memory.total --format=csv,noheader,nounits 2>$null
            if ($out) {
                $mb = [double](($out | Select-Object -First 1) -replace '[^\d\.]', '')
                if ($mb -gt 0) { return [math]::Round($mb / 1024, 1) }
            }
        } catch {}
    }

    # 2) AdapterRAM（注意：32 位字段，>4GB 时可能不准）
    if ($gpu.AdapterRAM) {
        $vramBytes = [double]$gpu.AdapterRAM
        if ($vramBytes -gt 0) {
            return [math]::Round($vramBytes / 1GB, 1)
        }
    }
    return 0
}

function Estimate-GpuTok($vramGB) {
    foreach ($tier in $GpuSpeedTable) {
        if ($vramGB -ge $tier.MinVramGB) {
            return [math]::Min($tier.Tok, $Req.MaxGpuTokPerSec)
        }
    }
    return 10
}

# ---------- 开始检测 ----------
Write-Host ""
Write-Host "===== linzhiran chat 1.x 部署硬件检测 =====" -ForegroundColor Cyan
Write-Host ("检测时间: {0}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))
Write-Host ""

# 1) CPU 核心数
$cpu = Get-CimInstance Win32_Processor | Select-Object -First 1
$cores = $cpu.NumberOfCores
$logical = $cpu.NumberOfLogicalProcessors
$cpuOk = $cores -ge $Req.MinCpuCores
Write-Check $cpuOk "CPU 核心" ("{0}（{1} 核心 / {2} 线程），要求 >= {3} 核心" -f $cpu.Name.Trim(), $cores, $logical, $Req.MinCpuCores)

# 2) 内存
$ramBytes = (Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory
$ramGB = [math]::Round($ramBytes / 1GB, 1)
if ($ramGB -ge $Req.RecommendedRamGB) {
    Write-Check $true "内存" ("{0} GB，达到推荐值 {1} GB" -f $ramGB, $Req.RecommendedRamGB)
    $ramOk = $true
} elseif ($ramGB -ge $Req.MinRamGB) {
    Write-Check 'warn' "内存" ("{0} GB，满足最低 {1} GB，但未达推荐 {2} GB（可运行，大模型/长对话可能吃紧）" -f $ramGB, $Req.MinRamGB, $Req.RecommendedRamGB)
    $ramOk = $true
} else {
    Write-Check $false "内存" ("{0} GB，低于最低要求 {1} GB，不建议部署" -f $ramGB, $Req.MinRamGB)
    $ramOk = $false
}

# 3) GPU（可选）
$gpus = @(Get-CimInstance Win32_VideoController | Where-Object {
    $_.Name -notmatch 'Microsoft Basic Display|Virtual|Hyper-V'
})
$gpuMode = $false
if ($gpus.Count -gt 0) {
    foreach ($g in $gpus) {
        $vramGB = Get-GpuVramGB $g
        $isDedicated = ($g.Name -match 'NVIDIA|GeForce|RTX|GTX|Quadro|AMD|Radeon|RX \d|Intel\(R\) Arc')
        if ($isDedicated -and $vramGB -gt 0) {
            $tok = Estimate-GpuTok $vramGB
            Write-Check $true "GPU" ("{0}，显存约 {1} GB，预估输出速度 ~{2} tok/s（上限 {3} tok/s）" -f $g.Name.Trim(), $vramGB, $tok, $Req.MaxGpuTokPerSec)
            $gpuMode = $true
        } else {
            Write-Check 'warn' "GPU" ("{0}（集成/虚拟显卡或显存未知），GPU 加速有限，将回退 CPU 模式" -f $g.Name.Trim())
        }
    }
} else {
    Write-Check 'warn' "GPU" ("未检测到独立显卡。GPU 为可选项：无 GPU 可用 CPU 模式部署，预估输出速度 ~{0} tok/s" -f $Req.CpuTokPerSec)
}

# ---------- 结论 ----------
Write-Host ""
Write-Host "----- 结论 -----" -ForegroundColor Cyan

if (-not $cpuOk) {
    Write-Host "[不可部署] CPU 核心数不足（需 >= $($Req.MinCpuCores) 核）" -ForegroundColor Red
    exit 2
}
if (-not $ramOk) {
    Write-Host "[不可部署] 内存不足（需 >= $($Req.MinRamGB) GB）" -ForegroundColor Red
    exit 2
}

if ($gpuMode) {
    Write-Host "[可部署 - GPU 模式] 内存与 CPU 满足要求，且检测到可用 GPU，输出速度最高 $($Req.MaxGpuTokPerSec) tok/s" -ForegroundColor Green
} else {
    Write-Host "[可部署 - CPU 模式] 内存与 CPU 满足要求，无独立 GPU，以 CPU 模式运行（较慢，约 $($Req.CpuTokPerSec) tok/s）" -ForegroundColor Yellow
}
if ($ramGB -ge $Req.RecommendedRamGB) {
    Write-Host "  内存充裕（$ramGB GB >= 推荐 $($Req.RecommendedRamGB) GB），推荐使用默认配置部署。" -ForegroundColor Green
} else {
    Write-Host "  内存刚过最低线（$ramGB GB），建议关闭其他大内存程序，或改用更小的量化模型。" -ForegroundColor Yellow
}
exit 0
