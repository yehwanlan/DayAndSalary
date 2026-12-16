# ==============================================================================
# 即時薪水計時器：Windows 系統列圖示 + 右下角懸浮看板
# 零依賴：只用 Windows 內建的 PowerShell 5.1 與 .NET Windows Forms
#
# 功能
#   - 即時累積：本月 / 今日 / 今日剩餘 / 每秒，午休暫停計薪，週末依計算模式處理
#   - 當月請假扣薪：病假扣「時數 ÷ 2」小時薪，事假扣「時數」小時薪，換月自動歸零
#   - 圓夢計算 (🎯)：想買的東西要工作幾小時、約幾個工作天、從現在起哪天幾點賺到
#   - 摸魚膠囊：縮成一條膠囊，每兩秒輪播當日 / 本月
#   - 系統列圖示：工時進度環 + 金額，滑鼠移上去顯示本月 / 當日
#
# 計薪公式 (集中在 Get-PayModel)
#   時薪 = 月薪 ÷ 應上班天數 (workdays) ÷ 每日淨工時 (上下班時段扣掉午休)：請假扣薪、圓夢計算用
#   看板每日累積 = 月薪 ÷ 當月計薪天數 (日曆制為當月實際天數，工作日制為當月平日天數)，月底剛好等於月薪
#
# 設定存在同資料夾的 config.json，執行中修改會自動重新載入；欄位說明見 README.md。
# 本檔必須以「UTF-8 含 BOM」儲存：Windows PowerShell 5.1 讀無 BOM 的檔案時用系統字碼頁
# (繁中 Windows 預設 Big5)，中文會變亂碼並造成語法錯誤，程式無法啟動。
# ==============================================================================

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

[System.Windows.Forms.Application]::EnableVisualStyles()

# ------------------------------------------------------------------------------
# 1. 單一實例互斥鎖 (Single Instance Mutex) 與喚醒機制 (EventWaitHandle)
# ------------------------------------------------------------------------------
$currentPid = $PID
$currentSession = (Get-Process -Id $PID).SessionId

# 清理舊的重複殘留進程（若先前使用者連點產生的幽靈行程）
# 只結束自己這個登入工作階段裡的，不動同一台電腦上其他使用者的執行個體
try {
    Get-CimInstance Win32_Process -Filter "Name = 'powershell.exe' AND SessionId = $currentSession" -ErrorAction SilentlyContinue | ForEach-Object {
        if ($_.ProcessId -ne $currentPid -and $_.CommandLine -like "*tray_salary.ps1*") {
            Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue
        }
    }
} catch {}

# Local\ 命名空間只在目前工作階段可見，加上使用者 SID 區分同一工作階段內的不同帳號；
# 不用 Global\ 與使用者名稱：其他使用者可先建立同名物件，中文帳號名稱過濾後也會變成空字串而互相衝突
$userSid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$mutexName = "Local\RealTimeSalary_TrayApp_Mutex_" + $userSid
$wakeEventName = "Local\RealTimeSalary_WakeHUD_Event_" + $userSid

$createdNew = $false
$mutex = New-Object System.Threading.Mutex($true, $mutexName, [ref]$createdNew)

if (-not $createdNew) {
    # 已經有實例在運行！向現有實例發送喚醒訊號，將看板浮至頂端
    try {
        $wakeEvent = [System.Threading.EventWaitHandle]::OpenExisting($wakeEventName)
        $wakeEvent.Set() | Out-Null
    } catch {}
    # 退出當前進程，絕不開啟多個重疊視窗
    exit
}

# 建立喚醒事件供後續點擊時觸發
$wakeEvent = New-Object System.Threading.EventWaitHandle($false, [System.Threading.EventResetMode]::AutoReset, $wakeEventName)

# ------------------------------------------------------------------------------
# 2. 設定檔載入與初始化
# ------------------------------------------------------------------------------
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Definition
if (-not $ScriptDir) { $ScriptDir = Get-Location }
$ConfigFile = Join-Path $ScriptDir "config.json"

# ------------------------------------------------------------------------------
# 執行環境防護：PowerShell pipeline 被停止 (Ctrl+C、關閉執行它的終端機、主機關閉…) 時，
# WinForms 訊息迴圈仍在跑，之後每個 Timer / Paint 事件都會因為「找不到 Runspace / pipeline 已停止」
# 而跳出 .NET 未處理例外對話框，程式變成殭屍。這裡用「編譯過的 C#」接住 (不依賴 runspace)：
# 偵測到這類例外就移除托盤圖示並結束行程，其他例外只寫 log 後繼續。
# ------------------------------------------------------------------------------
if (-not ([System.Management.Automation.PSTypeName]'TrayRunspaceGuard').Type) {
    Add-Type -ReferencedAssemblies "System.Windows.Forms.dll" -TypeDefinition @"
    using System;
    using System.IO;
    using System.Windows.Forms;

    public static class TrayRunspaceGuard {
        public static NotifyIcon Icon;
        static string logPath;
        static bool exiting;

        public static void Install(string path) {
            logPath = path;
            try { Application.SetUnhandledExceptionMode(UnhandledExceptionMode.CatchException); } catch (Exception) { }
            Application.ThreadException += OnThreadException;
        }

        static bool IsRunspaceGone(Exception ex) {
            for (Exception e = ex; e != null; e = e.InnerException) {
                string type = e.GetType().Name;
                if (type == "PipelineStoppedException") return true;
                if (type == "PSInvalidOperationException" && e.Message != null &&
                    e.Message.IndexOf("Runspace", StringComparison.OrdinalIgnoreCase) >= 0) return true;
            }
            return false;
        }

        static void Log(string text) {
            try {
                if (logPath != null)
                    File.AppendAllText(logPath, DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss") + "  " + text + Environment.NewLine);
            } catch (Exception) { }
        }

        static void OnThreadException(object sender, System.Threading.ThreadExceptionEventArgs e) {
            if (IsRunspaceGone(e.Exception)) {
                if (exiting) return;
                exiting = true;
                Log("PowerShell pipeline stopped (Ctrl+C / host closed); tray app exits. " + e.Exception.GetType().Name + ": " + e.Exception.Message);
                try { if (Icon != null) { Icon.Visible = false; Icon.Dispose(); } } catch (Exception) { }
                Environment.Exit(0);
                return;
            }
            Log("UI exception ignored: " + e.Exception.GetType().Name + ": " + e.Exception.Message);
        }
    }
"@
}
[TrayRunspaceGuard]::Install((Join-Path $ScriptDir "tray_salary_error.log"))
$StartupShortcut = Join-Path ([Environment]::GetFolderPath("Startup")) "即時薪水計時器.lnk"

function Write-AppLog ([string]$text) {
    try {
        Add-Content -Path (Join-Path $ScriptDir "tray_salary_error.log") -Encoding UTF8 `
            -Value ("{0}  {1}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $text)
    } catch {}
}

# 沒有 config.json、或檔案缺欄位時使用的預設值 (月薪為範例值，第一次開啟 ⚙️ 設定改成自己的)
function New-DefaultConfig {
    return [PSCustomObject]@{
        monthlySalary = 30000
        calcMode = "calendar"
        workdays = 30
        daysInMonth = 30
        workStart = "08:30"
        workEnd = "17:30"
        lunchStart = "12:00"
        lunchEnd = "13:00"
        currency = "NT$"
        topMost = $true
        showFloatingWidget = $true
        leaveMonth = ""
        sickLeaveHours = 0
        personalLeaveHours = 0
    }
}

# 讀取 config.json：先放預設值再用檔案內容覆蓋，確保每個欄位都存在
# (舊版或手寫的設定檔缺欄位時，之後 $cfg.欄位 = 值 的指派才不會失敗)。
# 檔案不存在回傳預設值；檔案存在但格式錯誤回傳 $null，由呼叫端決定沿用哪一份設定。
function Load-Config {
    $cfg = New-DefaultConfig
    if (-not (Test-Path $ConfigFile)) { return $cfg }
    try {
        $json = Get-Content $ConfigFile -Raw -Encoding UTF8 | ConvertFrom-Json
    } catch {
        return $null
    }
    if ($json -isnot [System.Management.Automation.PSCustomObject]) { return $null }
    foreach ($p in $json.PSObject.Properties) {
        $cfg | Add-Member -NotePropertyName $p.Name -NotePropertyValue $p.Value -Force
    }
    return $cfg
}

# config.json 格式錯誤 (例如手動編輯打錯字) 時不改用預設值，而是沿用目前的設定；
# 之後第一次存檔前先把壞掉的檔案備份成 config.json.bad，覆寫後內容也不會遺失。
$script:configBroken = $false

function Save-Config ($cfg) {
    try {
        if ($script:configBroken -and (Test-Path $ConfigFile)) {
            Copy-Item $ConfigFile "$ConfigFile.bad" -Force
            Write-AppLog "config.json 格式錯誤，覆寫前已備份為 config.json.bad"
        }
        $cfg | ConvertTo-Json -Depth 4 | Set-Content $ConfigFile -Encoding UTF8
        $script:configBroken = $false
    } catch {}
}

# ------------------------------------------------------------------------------
# 當月請假扣薪：病假扣「時數 ÷ 2」小時薪，事假扣「時數」小時薪。
# 時數只對 leaveMonth 記載的月份 (yyyy-MM) 有效，換月後自動視為 0，不需手動清除。
# ------------------------------------------------------------------------------
function Get-MonthKey ([DateTime]$dt) {
    return $dt.ToString("yyyy-MM")
}

# config.json 可手動編輯：非數字、負數、NaN、無限大一律視為 0，避免計時器每次更新都拋例外。
function ConvertTo-LeaveHours ($value) {
    $h = 0.0
    $ok = [double]::TryParse([string]$value, [System.Globalization.NumberStyles]::Float,
        [System.Globalization.CultureInfo]::InvariantCulture, [ref]$h)
    if ($ok -and $h -gt 0 -and -not [double]::IsInfinity($h)) { return $h }
    return 0.0
}

function Get-LeaveHours ($cfg, [DateTime]$now) {
    $result = @{ Sick = 0.0; Personal = 0.0 }
    if ($cfg.leaveMonth -eq (Get-MonthKey $now)) {
        $result.Sick = ConvertTo-LeaveHours $cfg.sickLeaveHours
        $result.Personal = ConvertTo-LeaveHours $cfg.personalLeaveHours
    }
    return $result
}

function Get-LeaveDeduction ([double]$hourlyWage, [double]$sickHours, [double]$personalHours) {
    return $hourlyWage * (($sickHours / 2.0) + $personalHours)
}

function Format-Hours ([double]$hours) {
    return $hours.ToString("0.##", [System.Globalization.CultureInfo]::InvariantCulture)
}

# ------------------------------------------------------------------------------
# 計薪模型：看板、請假扣薪、圓夢計算共用
#   時薪 (Hourly、RatePerDay、RatePerSec) = 月薪 ÷ 應上班天數 (D) ÷ 每日淨工時 (上下班時段扣掉午休)
#     D 設 30 時就是勞動部「月薪 ÷ 30 ÷ 8」；請假扣薪與圓夢計算用這組，不因月份大小而變動。
#   看板累積 (AccrualPerDay、AccrualPerSec) = 月薪 ÷ 當月計薪天數 ÷ 每日淨工時
#     計薪天數：日曆制是當月實際天數 (28–31)，工作日制是當月週一到週五的天數；
#     固定除以 D 的話，31 天的月份月底會超過月薪、2 月會不足，所以累積改用當月實際天數。
# ------------------------------------------------------------------------------
function Get-PayModel ($cfg, [DateTime]$now) {
    $parseSec = {
        param($str)
        $parts = ([string]$str).Split(':')
        return ([int]$parts[0] * 3600) + ([int]$parts[1] * 60)
    }

    $N = [double]$cfg.monthlySalary
    $calcMode = if ($cfg.calcMode) { $cfg.calcMode } else { "calendar" }
    $daysInMonth = [DateTime]::DaysInMonth($now.Year, $now.Month)
    $D = if ($cfg.workdays) { [int]$cfg.workdays } elseif ($cfg.daysInMonth) { [int]$cfg.daysInMonth } else { $daysInMonth }
    if ($D -le 0) { $D = $daysInMonth }

    $tStart = & $parseSec $cfg.workStart
    $tEnd = & $parseSec $cfg.workEnd
    $tLunchStart = & $parseSec $cfg.lunchStart
    $tLunchEnd = & $parseSec $cfg.lunchEnd

    $morningSec = [Math]::Max(0, $tLunchStart - $tStart)
    $afternoonSec = [Math]::Max(0, $tEnd - $tLunchEnd)
    $netWorkSec = $morningSec + $afternoonSec
    if ($netWorkSec -le 0) { $netWorkSec = 28800 }

    $ratePerDay = $N / $D
    $ratePerSec = $ratePerDay / $netWorkSec

    $accrualDays = $daysInMonth
    if ($calcMode -ne "calendar") {
        $accrualDays = 0
        for ($d = 1; $d -le $daysInMonth; $d++) {
            $dow = [DateTime]::new($now.Year, $now.Month, $d).DayOfWeek
            if ($dow -ne 'Saturday' -and $dow -ne 'Sunday') { $accrualDays++ }
        }
    }
    $accrualPerDay = $N / $accrualDays
    return @{
        N = $N; CalcMode = $calcMode; D = $D
        RatePerDay = $ratePerDay; RatePerSec = $ratePerSec; Hourly = $ratePerSec * 3600
        AccrualDays = $accrualDays; AccrualPerDay = $accrualPerDay; AccrualPerSec = $accrualPerDay / $netWorkSec
        Start = $tStart; End = $tEnd; LunchStart = $tLunchStart; LunchEnd = $tLunchEnd
        MorningSec = $morningSec; AfternoonSec = $afternoonSec; NetWorkSec = $netWorkSec
        TotalDaySpan = [Math]::Max(1, $tEnd - $tStart)
    }
}

# ------------------------------------------------------------------------------
# 圓夢計算：想買的東西要工作多久
# 有填每月固定開銷時，每賺 1 元只存得到 (月薪 − 開銷) ÷ 月薪 元，所以要賺的總額會放大
# ------------------------------------------------------------------------------
function Get-GoalPlan ($pay, [double]$price, [double]$expense) {
    $saveRatio = if ($pay.N -gt 0) { ($pay.N - $expense) / $pay.N } else { 0.0 }
    if ($saveRatio -le 0) { return @{ Feasible = $false } }
    $grossNeeded = $price / $saveRatio
    $hours = $grossNeeded / $pay.Hourly
    return @{
        Feasible = $true
        EffectiveHourly = $pay.Hourly * $saveRatio
        GrossNeeded = $grossNeeded
        Hours = $hours
        Workdays = $hours / ($pay.NetWorkSec / 3600.0)
        MonthPercent = $price / ($pay.N - $expense) * 100.0
    }
}

# 當天從第 $sec 秒起，到下班前還剩幾秒工時 (跳過午休)
function Get-WorkSecLeft ($pay, [int]$sec) {
    $morning = [Math]::Max(0, $pay.LunchStart - [Math]::Max($sec, $pay.Start))
    $afternoon = [Math]::Max(0, $pay.End - [Math]::Max($sec, $pay.LunchEnd))
    return $morning + $afternoon
}

# 當天從第 $sec 秒起再上 $workSec 秒的班，會到當天第幾秒 (跳過午休)
function Get-ClockAfterWork ($pay, [int]$sec, [double]$workSec) {
    $s = [Math]::Max($sec, $pay.Start)
    if ($s -lt $pay.LunchStart) {
        $morningLeft = $pay.LunchStart - $s
        if ($workSec -le $morningLeft) { return $s + $workSec }
        $workSec -= $morningLeft
    }
    return [Math]::Max($s, $pay.LunchEnd) + $workSec
}

# 從現在起累積到 $amount 元是什麼時候：用時薪 (RatePerSec，與「需要工作 X 小時」同一費率) 往後推，
# 平日只在上班時段累積；日曆制 (calendar) 的週末整天有薪，當天 00:00 就整筆入帳。
# 回傳 @{ Time; PaidRestDay }。沒有工時或沒有薪水時回傳 $null。
# 日期超出 DateTime 範圍 (金額大到要推算幾千年) 時 AddDays 會拋例外，由呼叫端處理。
function Get-GoalReachTime ($pay, [DateTime]$now, [double]$amount) {
    if ($pay.MorningSec + $pay.AfternoonSec -le 0 -or $pay.RatePerSec -le 0) { return $null }
    if ($amount -le 0) { return @{ Time = $now; PaidRestDay = $false } }

    $isWeekend = { param([DateTime]$d) $d.DayOfWeek -eq 'Saturday' -or $d.DayOfWeek -eq 'Sunday' }
    $paidWeekend = ($pay.CalcMode -eq 'calendar')
    $day = $now.Date
    $sec = [int][Math]::Floor($now.TimeOfDay.TotalSeconds)
    # 金額剛好是整天／整週薪水時 (例如剛好一個月薪水)，連續相減的浮點尾數會讓結果多推一天；
    # 容許 1 毫秒的薪水誤差，遠小於顯示精度 (分鐘)。工時也夾在當天可用範圍內，避免尾數算出下班後的時間。
    $eps = $pay.RatePerSec * 0.001

    # 今天：平日還剩的工時。週末不論哪種制度，今天能入帳的都已入帳。
    if (-not (& $isWeekend $day)) {
        $todayWorkSec = Get-WorkSecLeft $pay $sec
        $todayLeft = $todayWorkSec * $pay.RatePerSec
        if ($amount -le $todayLeft + $eps) {
            $workSec = [Math]::Min($amount / $pay.RatePerSec, $todayWorkSec)
            return @{ Time = $day.AddSeconds((Get-ClockAfterWork $pay $sec $workSec)); PaidRestDay = $false }
        }
        $amount -= $todayLeft
    }

    # 任何連續 7 天都是 5 個平日加 2 個週末，整週直接跳過，剩下不到兩週再逐日推
    $perWeek = $pay.RatePerDay * $(if ($paidWeekend) { 7 } else { 5 })
    $weeks = [Math]::Floor($amount / $perWeek) - 1
    if ($weeks -gt 0) {
        $day = $day.AddDays(7 * $weeks)
        $amount -= $weeks * $perWeek
    }

    while ($true) {
        $day = $day.AddDays(1)
        if (& $isWeekend $day) {
            if (-not $paidWeekend) { continue }
            if ($amount -le $pay.RatePerDay + $eps) { return @{ Time = $day; PaidRestDay = $true } }
            $amount -= $pay.RatePerDay
            continue
        }
        if ($amount -le $pay.RatePerDay + $eps) {
            $workSec = [Math]::Min($amount / $pay.RatePerSec, $pay.MorningSec + $pay.AfternoonSec)
            return @{ Time = $day.AddSeconds((Get-ClockAfterWork $pay 0 $workSec)); PaidRestDay = $false }
        }
        $amount -= $pay.RatePerDay
    }
}

$global:cfg = Load-Config
if ($null -eq $global:cfg) {
    # 啟動時就讀不到：只能先用預設值；存檔前 Save-Config 會先備份壞掉的檔案
    $script:configBroken = $true
    Write-AppLog "config.json 格式錯誤，暫用預設值"
    $global:cfg = New-DefaultConfig
}
# 確保啟動時看板預設呈現
if ($null -eq $global:cfg.showFloatingWidget) {
    $global:cfg.showFloatingWidget = $true
}

# 雙緩衝輔助函式（防止繪圖閃爍）
function Enable-DoubleBuffering ($ctrl) {
    $prop = [System.Windows.Forms.Control].GetProperty("DoubleBuffered", [System.Reflection.BindingFlags]"Instance,NonPublic")
    if ($prop) { $prop.SetValue($ctrl, $true, $null) }
}

# 建立 Font。注意：`New-Font "名稱" 9 "Bold"` 這種寫法
# (argument mode) 會把 [System.Drawing.FontStyle]::Bold 與 [float]8.5 當成「字串」傳入，
# 找不到符合的建構子而失敗 (Font 變 null、emoji 變方框)。一律經由這個 helper，參數才會是正確型別。
function New-Font ([string]$name, [double]$size, [System.Drawing.FontStyle]$style = [System.Drawing.FontStyle]::Regular) {
    return [System.Drawing.Font]::new($name, [single]$size, $style)
}

# GDI+ 圓角區域輔助函式
function New-RoundRectPath ([System.Drawing.RectangleF]$rect, [float]$radius) {
    $path = New-Object System.Drawing.Drawing2D.GraphicsPath
    $d = $radius * 2
    if ($d -le 0) { $d = 1 }
    $arc = New-Object System.Drawing.RectangleF ($rect.X, $rect.Y, $d, $d)

    $path.AddArc($arc, 180, 90)
    $arc.X = $rect.Right - $d
    $path.AddArc($arc, 270, 90)
    $arc.Y = $rect.Bottom - $d
    $path.AddArc($arc, 0, 90)
    $arc.X = $rect.Left
    $path.AddArc($arc, 90, 90)
    $path.CloseFigure()
    return $path
}

function Apply-RoundedRegion ($control, [int]$radius) {
    $rect = New-Object System.Drawing.RectangleF 0, 0, $control.Width, $control.Height
    $path = New-RoundRectPath $rect $radius
    $control.Region = New-Object System.Drawing.Region $path
    $path.Dispose()
}

# Windows 系統原生 DestroyIcon P/Invoke (徹底杜絕 GDI 圖示控制代碼流失)
if (-not ([System.Management.Automation.PSTypeName]'NativeMethods').Type) {
    Add-Type @"
    using System;
    using System.Runtime.InteropServices;
    public class NativeMethods {
        [DllImport("user32.dll", SetLastError = true)]
        public static extern bool DestroyIcon(IntPtr hIcon);
    }
"@
}

$script:prevHIcon = [IntPtr]::Zero
$script:trayAnimBeat = 0

# 系統托盤高畫質動態圖示繪製核心 (工時進度環 + 「金額+秒速」雙行跳動)
function Update-DynamicTrayIcon ($topText, $bottomText, [float]$pct, $statusKey, $topColor, $bottomColor) {
    try {
        if (-not $bottomColor) { $bottomColor = $topColor }
        # 繪製 32x32 高清圖示（Windows 工作列將自動無損抗鋸齒縮放至 16x16 / 24x24 / 32x32）
        $bmp = New-Object System.Drawing.Bitmap 32, 32
        $g = [System.Drawing.Graphics]::FromImage($bmp)
        $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::AntiAliasGridFit

        # 1. 內底深沉暗色圓心 (微透背景，適配 Windows 深色與淺色工作列)
        $innerBrush = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(13, 17, 26))
        $g.FillEllipse($innerBrush, 2, 2, 28, 28)
        $innerBrush.Dispose()

        # 2. 進度底軌 (深色軌道) - 必須使用 [float] 避免 PowerShell 5.1 找不到 Single 建構子
        $trackPen = New-Object System.Drawing.Pen ([System.Drawing.Color]::FromArgb(35, 45, 66), [float]2.0)
        $g.DrawEllipse($trackPen, 2, 2, 27, 27)
        $trackPen.Dispose()

        # 3. 外圈動態工時進度環 (隨工時累積填滿，午休轉橘)
        $sweepAngle = [Math]::Max(4.0, [Math]::Min(360.0, (360.0 * $pct / 100.0)))
        $ringColor = [System.Drawing.Color]::FromArgb(16, 185, 129) # 正常翠綠
        if ($statusKey -like "*午休*" -or $statusKey -like "*暫停*") {
            $ringColor = [System.Drawing.Color]::FromArgb(249, 115, 22) # 午休溫暖橘
        } elseif ($statusKey -like "*下班*" -or $statusKey -like "*週末*") {
            $ringColor = [System.Drawing.Color]::FromArgb(96, 165, 250) # 下班科技藍
        }

        $arcPen = New-Object System.Drawing.Pen ($ringColor, [float]2.5)
        $arcPen.StartCap = [System.Drawing.Drawing2D.LineCap]::Round
        $arcPen.EndCap = [System.Drawing.Drawing2D.LineCap]::Round
        $g.DrawArc($arcPen, [float]2.0, [float]2.0, [float]27.0, [float]27.0, [float]-90.0, [float]$sweepAngle)
        $arcPen.Dispose()

        # 4. 中央實時跳動內容 (支援單行置中或雙行「金額+秒速」排版)
        $sf = New-Object System.Drawing.StringFormat
        $sf.Alignment = [System.Drawing.StringAlignment]::Center
        $sf.LineAlignment = [System.Drawing.StringAlignment]::Center

        if ([string]::IsNullOrEmpty($bottomText)) {
            $fontSize = if ($topText.Length -ge 4) { [float]6.5 } elseif ($topText.Length -eq 3) { [float]7.2 } else { [float]8.2 }
            $font = New-Font "Arial" $fontSize "Bold"
            $textBrush = New-Object System.Drawing.SolidBrush $topColor
            $rect = [System.Drawing.RectangleF]::FromLTRB(2, 2, 30, 30)
            $g.DrawString($topText, $font, $textBrush, $rect, $sf)
            $font.Dispose(); $textBrush.Dispose()
        } else {
            # 上方：金額 (例如 1.2k 或 38k)
            $topFontSize = if ($topText.Length -ge 4) { [float]6.5 } else { [float]7.2 }
            $topFont = New-Font "Arial" $topFontSize "Bold"
            $topBrush = New-Object System.Drawing.SolidBrush $topColor
            $topRect = [System.Drawing.RectangleF]::new(2.0, 3.5, 28.0, 13.5)
            $g.DrawString($topText, $topFont, $topBrush, $topRect, $sf)
            $topFont.Dispose(); $topBrush.Dispose()

            # 下方：秒速 (例如 +.05)
            $botFontSize = [float]6.0
            $botFont = New-Font "Arial" $botFontSize "Bold"
            $botBrush = New-Object System.Drawing.SolidBrush $bottomColor
            $botRect = [System.Drawing.RectangleF]::new(2.0, 16.5, 28.0, 11.5)
            $g.DrawString($bottomText, $botFont, $botBrush, $botRect, $sf)
            $botFont.Dispose(); $botBrush.Dispose()
        }

        $sf.Dispose()
        $g.Dispose()

        # 5. 轉換為 Icon 並安全替換，釋放舊句柄
        $newHIcon = $bmp.GetHicon()
        $newIcon = [System.Drawing.Icon]::FromHandle($newHIcon)

        $oldIcon = $trayIcon.Icon
        $trayIcon.Icon = $newIcon

        if ($oldIcon) { $oldIcon.Dispose() }
        if ($script:prevHIcon -ne [IntPtr]::Zero) {
            try { [NativeMethods]::DestroyIcon($script:prevHIcon) | Out-Null } catch {}
        }
        $script:prevHIcon = $newHIcon
        $bmp.Dispose()
    } catch {}
}

# 初始預設圖示產生函式
function New-TrayIcon {
    $bmp = New-Object System.Drawing.Bitmap 32, 32
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::AntiAliasGridFit
    $brush = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(16, 185, 129))
    $g.FillEllipse($brush, 2, 2, 28, 28)
    $brush.Dispose()
    $font = New-Font "Arial" 14 "Bold"
    $textBrush = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::White)
    $sf = New-Object System.Drawing.StringFormat
    $sf.Alignment = [System.Drawing.StringAlignment]::Center
    $sf.LineAlignment = [System.Drawing.StringAlignment]::Center
    $g.DrawString("$", $font, $textBrush, [System.Drawing.RectangleF]::FromLTRB(0, 0, 32, 32), $sf)
    $font.Dispose(); $textBrush.Dispose(); $sf.Dispose(); $g.Dispose()
    $hIcon = $bmp.GetHicon()
    $icon = [System.Drawing.Icon]::FromHandle($hIcon)
    $bmp.Dispose()
    return $icon
}

# ------------------------------------------------------------------------------
# 3. 狀態變數與視窗佈局定義 (深色卡片 + 全本體互動)
# ------------------------------------------------------------------------------
# 顯示模式：0=本月累積, 1=今日累積, 2=今日下班剩餘, 3=每秒速率
$script:displayMode = 0
$script:isStealthMode = $false
$script:lastConfigFileWrite = [DateTime]::MinValue
$script:timelinePercent = 0.0

# 建立主懸浮窗 HUD
$hud = New-Object System.Windows.Forms.Form
$hud.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
$hud.ShowInTaskbar = $false
$hud.TopMost = [bool]$global:cfg.topMost
$hud.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
$hud.Size = New-Object System.Drawing.Size 290, 182
$hud.BackColor = [System.Drawing.Color]::FromArgb(13, 17, 26) # 深深藍灰
$hud.Opacity = 0.95
Enable-DoubleBuffering $hud

# 視窗外框彩繪（圓角翠綠微光邊框）；摸魚膠囊面板蓋滿視窗，也掛同一支畫外框
$hudBorderPaint = {
    param($sender, $e)
    $g = $e.Graphics
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $rect = New-Object System.Drawing.RectangleF 0.5, 0.5, ($sender.Width - 1), ($sender.Height - 1)
    $radius = if ($script:isStealthMode) { 19 } else { 16 }
    $path = New-RoundRectPath $rect $radius
    $pen = New-Object System.Drawing.Pen ([System.Drawing.Color]::FromArgb(16, 185, 129), 1.4)
    $g.DrawPath($pen, $path)
    $pen.Dispose()
    $path.Dispose()
}
$hud.Add_Paint($hudBorderPaint)

# 初始貼齊右下角
$workArea = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
$hud.Location = New-Object System.Drawing.Point ($workArea.Right - 290 - 18), ($workArea.Bottom - 182 - 18)

# 支援全視窗流暢拖曳
$script:isDragging = $false
$script:dragStart = [System.Drawing.Point]::Empty

$dragMouseDown = {
    param($sender, $e)
    if ($e.Button -eq [System.Windows.Forms.MouseButtons]::Left) {
        $script:isDragging = $true
        $script:dragStart = $e.Location
    }
}
$dragMouseMove = {
    param($sender, $e)
    if ($script:isDragging) {
        $p = [System.Windows.Forms.Cursor]::Position
        $hud.Location = New-Object System.Drawing.Point ($p.X - $script:dragStart.X), ($p.Y - $script:dragStart.Y)
    }
}
$dragMouseUp = {
    param($sender, $e)
    $script:isDragging = $false
}

$hud.Add_MouseDown($dragMouseDown)
$hud.Add_MouseMove($dragMouseMove)
$hud.Add_MouseUp($dragMouseUp)

# 建立 ToolTip 物件
$toolTip = New-Object System.Windows.Forms.ToolTip
$toolTip.AutoPopDelay = 5000
$toolTip.InitialDelay = 400
$toolTip.ReshowDelay = 200

# ------------------------------------------------------------------------------
# 4. 頂部直覺操作握把列 (Header Quick Action Bar)
# ------------------------------------------------------------------------------
$pnlHeader = New-Object System.Windows.Forms.Panel
$pnlHeader.Location = New-Object System.Drawing.Point 0, 0
$pnlHeader.Size = New-Object System.Drawing.Size 290, 32
$pnlHeader.BackColor = [System.Drawing.Color]::FromArgb(21, 27, 40)
Enable-DoubleBuffering $pnlHeader
$pnlHeader.Add_MouseDown($dragMouseDown)
$pnlHeader.Add_MouseMove($dragMouseMove)
$pnlHeader.Add_MouseUp($dragMouseUp)

# 頂部底部分隔線
$pnlHeader.Add_Paint({
    param($sender, $e)
    $pen = New-Object System.Drawing.Pen ([System.Drawing.Color]::FromArgb(36, 47, 70), 1)
    $e.Graphics.DrawLine($pen, 0, ($sender.Height - 1), $sender.Width, ($sender.Height - 1))
    $pen.Dispose()
})
$hud.Controls.Add($pnlHeader)

# 拖曳點符號
$lblDragDots = New-Object System.Windows.Forms.Label
$lblDragDots.Text = "⋮⋮"
$lblDragDots.ForeColor = [System.Drawing.Color]::FromArgb(100, 116, 139)
$lblDragDots.Font = New-Font "Segoe UI" 9 "Bold"
$lblDragDots.Location = New-Object System.Drawing.Point 10, 6
$lblDragDots.Size = New-Object System.Drawing.Size 16, 20
$lblDragDots.Cursor = [System.Windows.Forms.Cursors]::SizeAll
$lblDragDots.Add_MouseDown($dragMouseDown)
$lblDragDots.Add_MouseMove($dragMouseMove)
$lblDragDots.Add_MouseUp($dragMouseUp)
$pnlHeader.Controls.Add($lblDragDots)

# 標題文字
$lblHeaderTitle = New-Object System.Windows.Forms.Label
$lblHeaderTitle.Text = "即時薪資看板"
$lblHeaderTitle.ForeColor = [System.Drawing.Color]::FromArgb(148, 163, 184)
$lblHeaderTitle.Font = New-Font "Microsoft JhengHei UI" 8.5 "Bold"
$lblHeaderTitle.Location = New-Object System.Drawing.Point 28, 7
$lblHeaderTitle.AutoSize = $true
$lblHeaderTitle.Cursor = [System.Windows.Forms.Cursors]::SizeAll
$lblHeaderTitle.Add_MouseDown($dragMouseDown)
$lblHeaderTitle.Add_MouseMove($dragMouseMove)
$lblHeaderTitle.Add_MouseUp($dragMouseUp)
$pnlHeader.Controls.Add($lblHeaderTitle)

# 快捷按鈕輔助產生函式
function New-HeaderButton ($text, $x, $tip, $color) {
    $btn = New-Object System.Windows.Forms.Label
    $btn.Text = $text
    $btn.Font = New-Font "Segoe UI Emoji" 9 "Regular"
    $btn.ForeColor = $color
    $btn.Location = New-Object System.Drawing.Point $x, 5
    $btn.Size = New-Object System.Drawing.Size 22, 22
    $btn.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
    $btn.Cursor = [System.Windows.Forms.Cursors]::Hand
    $toolTip.SetToolTip($btn, $tip)
    
    $btn.Add_MouseEnter({
        param($s, $e)
        $s.BackColor = [System.Drawing.Color]::FromArgb(35, 45, 66)
    })
    $btn.Add_MouseLeave({
        param($s, $e)
        $s.BackColor = [System.Drawing.Color]::Transparent
    })
    return $btn
}

# 快捷按鈕 1: 置頂釘選切換
$btnPin = New-HeaderButton "📌" 170 "切換永遠置頂 / 取消置頂" $(if ($hud.TopMost) { [System.Drawing.Color]::FromArgb(16, 185, 129) } else { [System.Drawing.Color]::FromArgb(100, 116, 139) })
$btnPin.Add_Click({
    $hud.TopMost = -not $hud.TopMost
    $global:cfg.topMost = $hud.TopMost
    Save-Config $global:cfg
    if ($hud.TopMost) {
        $btnPin.ForeColor = [System.Drawing.Color]::FromArgb(16, 185, 129)
        $toolTip.SetToolTip($btnPin, "目前狀態：永遠置頂中 (點擊取消)")
    } else {
        $btnPin.ForeColor = [System.Drawing.Color]::FromArgb(100, 116, 139)
        $toolTip.SetToolTip($btnPin, "目前狀態：未置頂 (點擊開啟置頂)")
    }
})
$pnlHeader.Controls.Add($btnPin)

# 快捷按鈕 2: 直接開啟薪資設定 (免去右下角找圖示)
$btnSettings = New-HeaderButton "⚙️" 194 "薪資與工時參數設定 (免找系統列)" ([System.Drawing.Color]::FromArgb(148, 163, 184))
$btnSettings.Add_Click({
    Show-SettingsDialog
})
$pnlHeader.Controls.Add($btnSettings)

# 快捷按鈕 3: 圓夢計算 (想買的東西要工作多久)
$btnGoal = New-HeaderButton "🎯" 218 "想買的東西要工作多久" ([System.Drawing.Color]::FromArgb(6, 182, 212))
$btnGoal.Add_Click({
    Show-GoalDialog
})
$pnlHeader.Controls.Add($btnGoal)

# 快捷按鈕 4: 切換極簡摸魚膠囊 (Stealth Mode)
$btnStealthToggle = New-HeaderButton "💊" 242 "切換極簡摸魚膠囊 / 完整看板" ([System.Drawing.Color]::FromArgb(245, 158, 11))
$btnStealthToggle.Add_Click({
    Toggle-StealthMode
})
$pnlHeader.Controls.Add($btnStealthToggle)

# 快捷按鈕 5: 隱藏看板至系統列
$btnClose = New-HeaderButton "✕" 266 "隱藏至系統列 (點系統列圖示可隨時叫出)" ([System.Drawing.Color]::FromArgb(148, 163, 184))
$btnClose.Add_Click({
    $hud.Hide()
    $global:cfg.showFloatingWidget = $false
    Save-Config $global:cfg
})
$pnlHeader.Controls.Add($btnClose)

# ------------------------------------------------------------------------------
# 5. 完整展開卡片內容區 ($pnlExpandedBody)
# ------------------------------------------------------------------------------
$pnlExpandedBody = New-Object System.Windows.Forms.Panel
$pnlExpandedBody.Location = New-Object System.Drawing.Point 0, 32
$pnlExpandedBody.Size = New-Object System.Drawing.Size 290, 150
$pnlExpandedBody.BackColor = [System.Drawing.Color]::Transparent
Enable-DoubleBuffering $pnlExpandedBody
$pnlExpandedBody.Add_MouseDown($dragMouseDown)
$pnlExpandedBody.Add_MouseMove($dragMouseMove)
$pnlExpandedBody.Add_MouseUp($dragMouseUp)
$hud.Controls.Add($pnlExpandedBody)

# 狀態藥丸標籤 (Pill Badge)
$pnlStatusPill = New-Object System.Windows.Forms.Panel
$pnlStatusPill.Location = New-Object System.Drawing.Point 14, 10
$pnlStatusPill.Size = New-Object System.Drawing.Size 96, 22
$pnlStatusPill.BackColor = [System.Drawing.Color]::FromArgb(18, 42, 36)
Enable-DoubleBuffering $pnlStatusPill

$lblStatusText = New-Object System.Windows.Forms.Label
$lblStatusText.Text = "🟢 上班賺錢中"
$lblStatusText.ForeColor = [System.Drawing.Color]::FromArgb(52, 211, 153)
$lblStatusText.Font = New-Font "Microsoft JhengHei UI" 8 "Bold"
# PowerShell 主機內 Label 預設 UseCompatibleTextRendering=True (GDI+ DrawString)，非 BMP emoji (🟢🍱🌙…) 沒有替代字型會變方框；
# 關閉後改走 GDI TextRenderer，Windows 字型連結會自動借用 Segoe UI Emoji。
$lblStatusText.UseCompatibleTextRendering = $false
$lblStatusText.Dock = [System.Windows.Forms.DockStyle]::Fill
$lblStatusText.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter

$pnlStatusPill.Controls.Add($lblStatusText)
$pnlExpandedBody.Controls.Add($pnlStatusPill)

# 藥丸邊框繪製
$pnlStatusPill.Add_Paint({
    param($sender, $e)
    $g = $e.Graphics
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $r = New-Object System.Drawing.RectangleF 0.5, 0.5, ($sender.Width - 1), ($sender.Height - 1)
    $p = New-RoundRectPath $r 10
    $pen = New-Object System.Drawing.Pen ($lblStatusText.ForeColor, 1)
    $g.DrawPath($pen, $p)
    $pen.Dispose(); $p.Dispose()
})

# 右側時鐘
$lblTime = New-Object System.Windows.Forms.Label
$lblTime.Text = "00:00:00"
$lblTime.ForeColor = [System.Drawing.Color]::FromArgb(100, 116, 139)
$lblTime.Font = New-Font "Consolas" 9
$lblTime.Location = New-Object System.Drawing.Point 200, 12
$lblTime.Size = New-Object System.Drawing.Size 76, 18
$lblTime.TextAlign = [System.Drawing.ContentAlignment]::TopRight
$lblTime.Add_MouseDown($dragMouseDown)
$lblTime.Add_MouseMove($dragMouseMove)
$lblTime.Add_MouseUp($dragMouseUp)
$pnlExpandedBody.Controls.Add($lblTime)

# 主金額跳動區 (可點擊循環切換維度)
$cycleDisplayModeClick = {
    $script:displayMode = ($script:displayMode + 1) % 4
    Update-SalaryState
}

$lblCurrency = New-Object System.Windows.Forms.Label
$lblCurrency.Text = "NT$"
$lblCurrency.ForeColor = [System.Drawing.Color]::FromArgb(16, 185, 129)
$lblCurrency.Font = New-Font "Segoe UI" 12 "Bold"
$lblCurrency.Location = New-Object System.Drawing.Point 12, 38
$lblCurrency.Size = New-Object System.Drawing.Size 38, 26
$lblCurrency.Cursor = [System.Windows.Forms.Cursors]::Hand
$toolTip.SetToolTip($lblCurrency, "點擊切換顯示維度：本月累積 ⇄ 今日累積 ⇄ 今日剩餘 ⇄ 即時秒薪")
$lblCurrency.Add_Click($cycleDisplayModeClick)
$pnlExpandedBody.Controls.Add($lblCurrency)

$lblMainAmount = New-Object System.Windows.Forms.Label
$lblMainAmount.Text = "0.00"
$lblMainAmount.ForeColor = [System.Drawing.Color]::White
$lblMainAmount.Font = New-Font "Consolas" 19 "Bold"
$lblMainAmount.Location = New-Object System.Drawing.Point 48, 33
$lblMainAmount.Size = New-Object System.Drawing.Size 228, 32
$lblMainAmount.Cursor = [System.Windows.Forms.Cursors]::Hand
$toolTip.SetToolTip($lblMainAmount, "點擊切換顯示維度：本月累積 ⇄ 今日累積 ⇄ 今日剩餘 ⇄ 即時秒薪")
$lblMainAmount.Add_Click($cycleDisplayModeClick)
$pnlExpandedBody.Controls.Add($lblMainAmount)

# 金額副標籤說明
$lblAmountSub = New-Object System.Windows.Forms.Label
$lblAmountSub.Text = "本月累積薪資 (點擊可切換)"
$lblAmountSub.ForeColor = [System.Drawing.Color]::FromArgb(100, 116, 139)
$lblAmountSub.Font = New-Font "Microsoft JhengHei UI" 7.8
$lblAmountSub.Location = New-Object System.Drawing.Point 14, 66
$lblAmountSub.Size = New-Object System.Drawing.Size 180, 14
$lblAmountSub.Cursor = [System.Windows.Forms.Cursors]::Hand
$lblAmountSub.Add_Click($cycleDisplayModeClick)
$pnlExpandedBody.Controls.Add($lblAmountSub)

# 右上方動態跳躍速率
$lblRateHint = New-Object System.Windows.Forms.Label
$lblRateHint.Text = "⚡ +0.000/s"
$lblRateHint.ForeColor = [System.Drawing.Color]::FromArgb(16, 185, 129)
$lblRateHint.Font = New-Font "Consolas" 8.5 "Bold"
$lblRateHint.Location = New-Object System.Drawing.Point 190, 65
$lblRateHint.Size = New-Object System.Drawing.Size 86, 16
$lblRateHint.TextAlign = [System.Drawing.ContentAlignment]::TopRight
$lblRateHint.Cursor = [System.Windows.Forms.Cursors]::Hand
$lblRateHint.Add_Click($cycleDisplayModeClick)
$pnlExpandedBody.Controls.Add($lblRateHint)

# 右上方動態浮動 "+錢" 粒子動畫標籤 (Floating Money Particle)
$lblMoneyParticle = New-Object System.Windows.Forms.Label
$lblMoneyParticle.Text = '+0.00'
$lblMoneyParticle.ForeColor = [System.Drawing.Color]::FromArgb(251, 191, 36)
$lblMoneyParticle.Font = New-Font "Consolas" 8.5 "Bold"
$lblMoneyParticle.Location = New-Object System.Drawing.Point 206, 36
$lblMoneyParticle.Size = New-Object System.Drawing.Size 70, 16
$lblMoneyParticle.TextAlign = [System.Drawing.ContentAlignment]::MiddleRight
$lblMoneyParticle.Visible = $false
$lblMoneyParticle.Cursor = [System.Windows.Forms.Cursors]::Hand
$lblMoneyParticle.Add_Click($cycleDisplayModeClick)
$pnlExpandedBody.Controls.Add($lblMoneyParticle)

# 今日進帳專屬內凹暗色卡片 (Today Inset Card)
$pnlTodayCard = New-Object System.Windows.Forms.Panel
$pnlTodayCard.Location = New-Object System.Drawing.Point 14, 84
$pnlTodayCard.Size = New-Object System.Drawing.Size 262, 26
$pnlTodayCard.BackColor = [System.Drawing.Color]::FromArgb(8, 11, 17)
Enable-DoubleBuffering $pnlTodayCard
$pnlTodayCard.Cursor = [System.Windows.Forms.Cursors]::Hand
$pnlTodayCard.Add_Click($cycleDisplayModeClick)

$pnlTodayCard.Add_Paint({
    param($sender, $e)
    $g = $e.Graphics
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $r = New-Object System.Drawing.RectangleF 0.5, 0.5, ($sender.Width - 1), ($sender.Height - 1)
    $p = New-RoundRectPath $r 6
    $pen = New-Object System.Drawing.Pen ([System.Drawing.Color]::FromArgb(30, 41, 59), 1)
    $g.DrawPath($pen, $p)
    $pen.Dispose(); $p.Dispose()
})

$lblTodayTitle = New-Object System.Windows.Forms.Label
$lblTodayTitle.Text = "今日累積進帳："
$lblTodayTitle.ForeColor = [System.Drawing.Color]::FromArgb(148, 163, 184)
$lblTodayTitle.Font = New-Font "Microsoft JhengHei UI" 8
$lblTodayTitle.Location = New-Object System.Drawing.Point 8, 5
$lblTodayTitle.AutoSize = $true
$lblTodayTitle.Cursor = [System.Windows.Forms.Cursors]::Hand
$lblTodayTitle.Add_Click($cycleDisplayModeClick)
$pnlTodayCard.Controls.Add($lblTodayTitle)

$lblTodayVal = New-Object System.Windows.Forms.Label
$lblTodayVal.Text = "NT$ 0.00"
$lblTodayVal.ForeColor = [System.Drawing.Color]::FromArgb(52, 211, 153)
$lblTodayVal.Font = New-Font "Consolas" 9 "Bold"
$lblTodayVal.Location = New-Object System.Drawing.Point 140, 5
$lblTodayVal.Size = New-Object System.Drawing.Size 114, 16
$lblTodayVal.TextAlign = [System.Drawing.ContentAlignment]::MiddleRight
$lblTodayVal.Cursor = [System.Windows.Forms.Cursors]::Hand
$lblTodayVal.Add_Click($cycleDisplayModeClick)
$pnlTodayCard.Controls.Add($lblTodayVal)

$pnlExpandedBody.Controls.Add($pnlTodayCard)

# 翠綠 → 青藍 線性漸層進度條 (LinearGradient)
$pnlProgressBar = New-Object System.Windows.Forms.Panel
$pnlProgressBar.Location = New-Object System.Drawing.Point 14, 118
$pnlProgressBar.Size = New-Object System.Drawing.Size 262, 5
$pnlProgressBar.BackColor = [System.Drawing.Color]::FromArgb(28, 36, 52)
Enable-DoubleBuffering $pnlProgressBar

$pnlProgressBar.Add_Paint({
    param($sender, $e)
    $g = $e.Graphics
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias

    $pct = [Math]::Max(0.0, [Math]::Min(100.0, $script:timelinePercent))
    $fillWidth = [int]($sender.Width * $pct / 100.0)

    if ($fillWidth -gt 2) {
        $fillRec = New-Object System.Drawing.Rectangle 0, 0, $fillWidth, $sender.Height
        if ($lblStatusText.Text -like "*午休*") {
            $brush = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(249, 115, 22))
            $g.FillRectangle($brush, $fillRec)
            $brush.Dispose()
        } else {
            # 翠綠到青藍漸層
            $gradBrush = New-Object System.Drawing.Drawing2D.LinearGradientBrush (
                $fillRec,
                [System.Drawing.Color]::FromArgb(16, 185, 129),
                [System.Drawing.Color]::FromArgb(6, 182, 212),
                [System.Drawing.Drawing2D.LinearGradientMode]::Horizontal
            )
            $g.FillRectangle($gradBrush, $fillRec)
            $gradBrush.Dispose()
        }
    }
})
$pnlExpandedBody.Controls.Add($pnlProgressBar)

# 底部狀態小字
$script:footerDefaultText = "💡 直接在視窗點右鍵可叫出完整功能"
$lblFooterHint = New-Object System.Windows.Forms.Label
$lblFooterHint.Text = $script:footerDefaultText
$lblFooterHint.ForeColor = [System.Drawing.Color]::FromArgb(100, 116, 139)
$lblFooterHint.Font = New-Font "Microsoft JhengHei UI" 7.5
$lblFooterHint.Location = New-Object System.Drawing.Point 14, 128
$lblFooterHint.UseCompatibleTextRendering = $false
$lblFooterHint.AutoSize = $true
$lblFooterHint.Add_MouseDown($dragMouseDown)
$lblFooterHint.Add_MouseMove($dragMouseMove)
$lblFooterHint.Add_MouseUp($dragMouseUp)
$pnlExpandedBody.Controls.Add($lblFooterHint)

# ------------------------------------------------------------------------------
# ------------------------------------------------------------------------------
# 6. 極簡摸魚膠囊模式區塊 ($pnlStealthBody) & 原生標籤直連數據流 (Rock-Solid Data Flow)
# ------------------------------------------------------------------------------
$script:flipIndex = 0 # 0: 當日累積, 1: 每秒累積, 2: 這個月已累積
$script:flipPhase = 0 # 0: idle, 1: 摺起收合, 2: 展開新面
$script:isFlipping = $false
$script:autoFlipEnabled = $true
$script:nextFlipTime = [DateTime]::Now.AddMilliseconds(1400)

$script:cacheToday = 0.0
$script:cacheRate = 0.0
$script:cacheTotal = 0.0
$script:cacheHourly = 0.0
$script:stealthDotColor = [System.Drawing.Color]::FromArgb(52, 211, 153)

# 面板跟著視窗大小填滿：先前寫死 248 寬，比膠囊視窗窄，右側的「展開」按鈕被切到只剩 2px
$pnlStealthBody = New-Object System.Windows.Forms.Panel
$pnlStealthBody.Dock = [System.Windows.Forms.DockStyle]::Fill
$pnlStealthBody.BackColor = [System.Drawing.Color]::FromArgb(13, 17, 26)
$pnlStealthBody.Add_Paint($hudBorderPaint)
$pnlStealthBody.Visible = $false
Enable-DoubleBuffering $pnlStealthBody
$pnlStealthBody.Add_MouseDown($dragMouseDown)
$pnlStealthBody.Add_MouseMove($dragMouseMove)
$pnlStealthBody.Add_MouseUp($dragMouseUp)
$hud.Controls.Add($pnlStealthBody)

# 膠囊狀態發光 LED 圓點 (原生 GDI+ 翠綠微光，杜絕黑圈符號)
$pnlStealthDot = New-Object System.Windows.Forms.Panel
$pnlStealthDot.Location = New-Object System.Drawing.Point 10, 15
$pnlStealthDot.Size = New-Object System.Drawing.Size 11, 11
$pnlStealthDot.BackColor = [System.Drawing.Color]::Transparent
Enable-DoubleBuffering $pnlStealthDot
$pnlStealthDot.Add_MouseDown($dragMouseDown)
$pnlStealthDot.Add_MouseMove($dragMouseMove)
$pnlStealthDot.Add_MouseUp($dragMouseUp)

$pnlStealthDot.Add_Paint({
    param($s, $e)
    $g = $e.Graphics
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    # 外層光暈
    $glowBrush = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(55, $script:stealthDotColor.R, $script:stealthDotColor.G, $script:stealthDotColor.B))
    $g.FillEllipse($glowBrush, 0, 0, 10, 10)
    $glowBrush.Dispose()
    # 內核亮點
    $coreBrush = New-Object System.Drawing.SolidBrush $script:stealthDotColor
    $g.FillEllipse($coreBrush, 2, 2, 6, 6)
    $coreBrush.Dispose()
})
$pnlStealthBody.Controls.Add($pnlStealthDot)

# 經典 Split-Flap 3D 翻牌容器面板 ($pnlFlipCard)
$pnlFlipCard = New-Object System.Windows.Forms.Panel
$pnlFlipCard.Location = New-Object System.Drawing.Point 26, 6
$pnlFlipCard.Size = New-Object System.Drawing.Size 186, 28
$pnlFlipCard.BackColor = [System.Drawing.Color]::FromArgb(16, 21, 32)
$pnlFlipCard.Cursor = [System.Windows.Forms.Cursors]::Hand
Enable-DoubleBuffering $pnlFlipCard
$toolTip.SetToolTip($pnlFlipCard, "每兩秒輪播：當日 (金額+秒速) ⇄ 本月 (金額+秒速)`n(點擊可立即翻牌切換)")

# 翻牌容器底框與中央水平刻線彩繪
$pnlFlipCard.Add_Paint({
    param($sender, $e)
    $g = $e.Graphics
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $cardRect = New-Object System.Drawing.RectangleF 0.5, 0.5, ($sender.Width - 1), ($sender.Height - 1)
    $cardPath = New-RoundRectPath $cardRect 5
    $bgBrush = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(18, 24, 38))
    $g.FillPath($bgBrush, $cardPath)
    $borderPen = New-Object System.Drawing.Pen ([System.Drawing.Color]::FromArgb(42, 54, 78), 1)
    $g.DrawPath($borderPen, $cardPath)
    $bgBrush.Dispose(); $borderPen.Dispose(); $cardPath.Dispose()

    # 經典 split-flap 中央水平刻線
    $midY = [int]($sender.Height / 2)
    $creasePen = New-Object System.Drawing.Pen ([System.Drawing.Color]::FromArgb(8, 12, 18), 1)
    $g.DrawLine($creasePen, 2, $midY, ($sender.Width - 2), $midY)
    $creasePen.Dispose()
})

# 1. 膠囊模式標籤 ($lblFlipTag，原生 Label 控制項，排版絕對精準)
$lblFlipTag = New-Object System.Windows.Forms.Label
$lblFlipTag.Location = New-Object System.Drawing.Point 5, 4
$lblFlipTag.Size = New-Object System.Drawing.Size 34, 20
$lblFlipTag.Text = "當日"
$lblFlipTag.Font = New-Font "Microsoft JhengHei UI" 8 "Bold"
$lblFlipTag.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
$lblFlipTag.ForeColor = [System.Drawing.Color]::FromArgb(52, 211, 153)
$lblFlipTag.BackColor = [System.Drawing.Color]::FromArgb(35, 52, 211, 153)
$lblFlipTag.Cursor = [System.Windows.Forms.Cursors]::Hand
$toolTip.SetToolTip($lblFlipTag, "點擊可立即翻牌切換 (當日 / 本月)")
$lblFlipTag.Add_Click({ Trigger-FlipAnimation })
$pnlFlipCard.Controls.Add($lblFlipTag)

# 2. 膠囊數值文字 ($lblFlipVal，原生 Label 控制項，直接資料流綁定，絕不丟失數字)
$lblFlipVal = New-Object System.Windows.Forms.Label
$lblFlipVal.Location = New-Object System.Drawing.Point 41, 0
$lblFlipVal.Size = New-Object System.Drawing.Size 141, 28
$lblFlipVal.Text = "NT$ 0.00"
$script:fontFlipNormal = New-Font "Consolas" 8.2 "Bold"
$script:fontFlipSmall = New-Font "Consolas" 7.6 "Bold"
$lblFlipVal.Font = $script:fontFlipNormal
$lblFlipVal.TextAlign = [System.Drawing.ContentAlignment]::MiddleRight
$lblFlipVal.ForeColor = [System.Drawing.Color]::FromArgb(52, 211, 153)
$lblFlipVal.BackColor = [System.Drawing.Color]::Transparent
$lblFlipVal.Cursor = [System.Windows.Forms.Cursors]::Hand
$toolTip.SetToolTip($lblFlipVal, "點擊可立即翻牌切換 (當日 / 本月)")
$lblFlipVal.Add_Click({ Trigger-FlipAnimation })
$pnlFlipCard.Controls.Add($lblFlipVal)

# 點擊容器空白區亦可翻牌
$pnlFlipCard.Add_Click({ Trigger-FlipAnimation })

# 核心數據流即時更新函式 (Direct Data Flow Binding: 金額 + 秒速，每兩秒本月/當日切換)
function Update-StealthPillDisplay {
    $cur = if ($global:cfg.currency) { $global:cfg.currency } else { "NT$" }
    $rateStr = "+$([Math]::Round($script:cacheRate, 2))/s"
    switch ($script:flipIndex % 2) {
        0 {
            # 當日累積 + 秒速 (例如：NT$ 1,234 (+0.05/s))
            $lblFlipTag.Text = "當日"
            $lblFlipTag.ForeColor = [System.Drawing.Color]::FromArgb(52, 211, 153)
            $lblFlipTag.BackColor = [System.Drawing.Color]::FromArgb(35, 52, 211, 153)
            $amtStr = if ($script:cacheToday -lt 1000) {
                $script:cacheToday.ToString("N1")
            } else {
                [int]$script:cacheToday
            }
            $v = if ($lblStatusText.Text -like "*上班賺錢*") {
                "$cur $amtStr ($rateStr)"
            } else {
                "$cur $amtStr"
            }
            $lblFlipVal.Text = $v
            $lblFlipVal.ForeColor = [System.Drawing.Color]::FromArgb(52, 211, 153)
            if ($v.Length -gt 19) {
                $lblFlipVal.Font = $script:fontFlipSmall
            } else {
                $lblFlipVal.Font = $script:fontFlipNormal
            }
        }
        1 {
            # 本月累積 + 秒速 (例如：NT$ 38,500 (+0.05/s))
            $lblFlipTag.Text = "本月"
            $lblFlipTag.ForeColor = [System.Drawing.Color]::FromArgb(245, 158, 11)
            $lblFlipTag.BackColor = [System.Drawing.Color]::FromArgb(35, 245, 158, 11)
            $v = if ($lblStatusText.Text -like "*上班賺錢*") {
                "$cur $([int]$script:cacheTotal) ($rateStr)"
            } else {
                "$cur $([int]$script:cacheTotal)"
            }
            $lblFlipVal.Text = $v
            $lblFlipVal.ForeColor = [System.Drawing.Color]::FromArgb(251, 191, 36)
            if ($v.Length -gt 19) {
                $lblFlipVal.Font = $script:fontFlipSmall
            } else {
                $lblFlipVal.Font = $script:fontFlipNormal
            }
        }
    }
}

# 膠囊專屬高幀率翻牌動畫定時器 (~60 FPS，每 2 秒切換本月/當日)
$flipAnimTimer = New-Object System.Windows.Forms.Timer
$flipAnimTimer.Interval = 18

$flipAnimTimer.Add_Tick({
    if ($script:flipPhase -eq 1) {
        # 翻起 (向上向中央摺線摺收)
        $lblFlipTag.Height = [Math]::Max(2, $lblFlipTag.Height - 4)
        $lblFlipTag.Top = [Math]::Min(14, $lblFlipTag.Top + 2)
        $lblFlipVal.Height = [Math]::Max(2, $lblFlipVal.Height - 5)
        $lblFlipVal.Top = [Math]::Min(14, $lblFlipVal.Top + 2)
        if ($lblFlipTag.Height -le 4 -or $lblFlipVal.Height -le 4) {
            $script:flipIndex = ($script:flipIndex + 1) % 2
            Update-StealthPillDisplay
            $script:flipPhase = 2
        }
    } elseif ($script:flipPhase -eq 2) {
        # 翻下 (從中央摺線向下展開新牌面)
        $lblFlipTag.Height = [Math]::Min(20, $lblFlipTag.Height + 4)
        $lblFlipTag.Top = [Math]::Max(4, $lblFlipTag.Top - 2)
        $lblFlipVal.Height = [Math]::Min(28, $lblFlipVal.Height + 5)
        $lblFlipVal.Top = [Math]::Max(0, $lblFlipVal.Top - 2)
        if ($lblFlipTag.Height -ge 20 -and $lblFlipVal.Height -ge 28) {
            $lblFlipTag.Height = 20
            $lblFlipTag.Top = 4
            $lblFlipVal.Height = 28
            $lblFlipVal.Top = 0
            $script:flipPhase = 0
            $script:isFlipping = $false
            $flipAnimTimer.Stop()
            $script:nextFlipTime = [DateTime]::Now.AddMilliseconds(2000) # 每 2 秒 (2000ms) 自動翻牌切換
        }
    }
})

function Trigger-FlipAnimation {
    if (-not $script:isFlipping) {
        $script:isFlipping = $true
        $script:flipPhase = 1
        $flipAnimTimer.Start()
    }
}

$pnlStealthBody.Controls.Add($pnlFlipCard)

# 膠囊設定按鈕
$btnStealthSettings = New-Object System.Windows.Forms.Label
$btnStealthSettings.Text = "⚙️"
$btnStealthSettings.Font = New-Font "Segoe UI Emoji" 8.5
$btnStealthSettings.ForeColor = [System.Drawing.Color]::FromArgb(148, 163, 184)
$btnStealthSettings.Location = New-Object System.Drawing.Point 216, 10
$btnStealthSettings.Size = New-Object System.Drawing.Size(22, 20)
$btnStealthSettings.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
$btnStealthSettings.Cursor = [System.Windows.Forms.Cursors]::Hand
$toolTip.SetToolTip($btnStealthSettings, "參數設定")
$btnStealthSettings.Add_Click({ Show-SettingsDialog })
$pnlStealthBody.Controls.Add($btnStealthSettings)

# 膠囊展開按鈕：有底色、外框的「展開」字樣，一眼看得出可以點
$script:expandChipBack = [System.Drawing.Color]::FromArgb(35, 52, 211, 153)
$script:expandChipHover = [System.Drawing.Color]::FromArgb(90, 52, 211, 153)
$btnStealthExpand = New-Object System.Windows.Forms.Label
$btnStealthExpand.Text = "展開"
$btnStealthExpand.Font = New-Font "Microsoft JhengHei UI" 8 "Bold"
$btnStealthExpand.ForeColor = [System.Drawing.Color]::FromArgb(52, 211, 153)
$btnStealthExpand.BackColor = $script:expandChipBack
$btnStealthExpand.Location = New-Object System.Drawing.Point 242, 9
$btnStealthExpand.Size = New-Object System.Drawing.Size(40, 22)
$btnStealthExpand.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
$btnStealthExpand.Cursor = [System.Windows.Forms.Cursors]::Hand
Apply-RoundedRegion $btnStealthExpand 6
$btnStealthExpand.Add_Paint({
    param($s, $e)
    $e.Graphics.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $r = New-Object System.Drawing.RectangleF 0.5, 0.5, ($s.Width - 1), ($s.Height - 1)
    $p = New-RoundRectPath $r 6
    $pen = New-Object System.Drawing.Pen ([System.Drawing.Color]::FromArgb(52, 211, 153), 1)
    $e.Graphics.DrawPath($pen, $p)
    $pen.Dispose(); $p.Dispose()
})
$btnStealthExpand.Add_MouseEnter({ param($s, $e) $s.BackColor = $script:expandChipHover })
$btnStealthExpand.Add_MouseLeave({ param($s, $e) $s.BackColor = $script:expandChipBack })
$toolTip.SetToolTip($btnStealthExpand, "展開完整看板")
$btnStealthExpand.Add_Click({ Toggle-StealthMode })
$pnlStealthBody.Controls.Add($btnStealthExpand)

# 摸魚膠囊切換函式
function Toggle-StealthMode {
    $script:isStealthMode = -not $script:isStealthMode
    if ($script:isStealthMode) {
        $pnlHeader.Visible = $false
        $pnlExpandedBody.Visible = $false
        $pnlStealthBody.Visible = $true
        $hud.Size = New-Object System.Drawing.Size 290, 40   # 與完整看板同寬，右側放得下「展開」按鈕
        Apply-RoundedRegion $hud 20
        # 確保進入極簡模式時牌面處於完全展開狀態
        $lblFlipTag.Height = 20
        $lblFlipTag.Top = 4
        $lblFlipVal.Height = 28
        $lblFlipVal.Top = 0
        $script:flipPhase = 0
        $script:isFlipping = $false
        $flipAnimTimer.Stop()
        $script:nextFlipTime = [DateTime]::Now.AddMilliseconds(2000)
        Update-StealthPillDisplay
    } else {
        $pnlStealthBody.Visible = $false
        $pnlHeader.Visible = $true
        $pnlExpandedBody.Visible = $true
        $hud.Size = New-Object System.Drawing.Size 290, 182
        Apply-RoundedRegion $hud 16
    }
    $hud.Invalidate()
}

# 初始圓角套用
Apply-RoundedRegion $hud 16

# ------------------------------------------------------------------------------
# 7. 完整右鍵快捷選單 (本體與系統列同步綁定)
# ------------------------------------------------------------------------------
$contextMenu = New-Object System.Windows.Forms.ContextMenuStrip

$menuToggleHUD = $contextMenu.Items.Add("📊 顯示 / 隱藏右下角看板")
$menuToggleHUD.Add_Click({
    if ($hud.Visible) {
        $hud.Hide()
        $global:cfg.showFloatingWidget = $false
    } else {
        $hud.Show()
        $hud.BringToFront()
        $global:cfg.showFloatingWidget = $true
    }
    Save-Config $global:cfg
})

$menuStealth = $contextMenu.Items.Add("💊 切換極簡摸魚膠囊 / 展開完整看板")
$menuStealth.Add_Click({
    if (-not $hud.Visible) {
        $hud.Show()
        $global:cfg.showFloatingWidget = $true
        Save-Config $global:cfg
    }
    Toggle-StealthMode
})

$menuAutoFlip = $contextMenu.Items.Add("🔁 摸魚膠囊自動翻牌 (每兩秒切換 本月 ⇄ 當日)")
$menuAutoFlip.Checked = $script:autoFlipEnabled
$menuAutoFlip.Add_Click({
    $script:autoFlipEnabled = -not $script:autoFlipEnabled
    $menuAutoFlip.Checked = $script:autoFlipEnabled
})

$menuCycleMode = $contextMenu.Items.Add("🔄 切換數值視角 (本月/今日/剩餘/秒薪)")
$menuCycleMode.Add_Click({
    $cycleDisplayModeClick.Invoke($null, $null)
})

$contextMenu.Items.Add("-") | Out-Null

$menuSettings = $contextMenu.Items.Add("⚙️ 設定薪資與工時參數...")
$menuSettings.Add_Click({
    Show-SettingsDialog
})

$menuGoal = $contextMenu.Items.Add("🎯 想買的東西要工作多久...")
$menuGoal.Add_Click({
    Show-GoalDialog
})

$menuTopMost = $contextMenu.Items.Add("📌 懸浮看板永遠置頂")
$menuTopMost.Checked = [bool]$global:cfg.topMost
$menuTopMost.Add_Click({
    $hud.TopMost = -not $hud.TopMost
    $global:cfg.topMost = $hud.TopMost
    $menuTopMost.Checked = $hud.TopMost
    Save-Config $global:cfg
    if ($hud.TopMost) {
        $btnPin.ForeColor = [System.Drawing.Color]::FromArgb(16, 185, 129)
    } else {
        $btnPin.ForeColor = [System.Drawing.Color]::FromArgb(100, 116, 139)
    }
})

$contextMenu.Items.Add("-") | Out-Null

$isStartup = Test-Path $StartupShortcut
$menuStartup = $contextMenu.Items.Add("🚀 開機自動啟動")
$menuStartup.Checked = $isStartup
$menuStartup.Add_Click({
    if (Test-Path $StartupShortcut) {
        Remove-Item $StartupShortcut -Force -ErrorAction SilentlyContinue
        $menuStartup.Checked = $false
        [System.Windows.Forms.MessageBox]::Show("已取消開機自動啟動。", "即時薪水計時器")
    } else {
        $wsh = New-Object -ComObject WScript.Shell
        $sc = $wsh.CreateShortcut($StartupShortcut)
        $vbsPath = Join-Path $ScriptDir "啟動薪水小工具.vbs"
        $sc.TargetPath = $vbsPath
        $sc.WorkingDirectory = $ScriptDir
        $sc.Description = "即時薪水計時器常駐程式"
        $sc.Save()
        $menuStartup.Checked = $true
        [System.Windows.Forms.MessageBox]::Show("已設定為開機自動啟動！", "即時薪水計時器")
    }
})

$menuRestart = $contextMenu.Items.Add("🔄 重新載入 / 重啟看板")
$menuRestart.Add_Click({
    $trayIcon.Visible = $false
    $trayIcon.Dispose()
    $timer.Stop()
    $hud.Close()
    if ($script:prevHIcon -ne [IntPtr]::Zero) {
        try { [NativeMethods]::DestroyIcon($script:prevHIcon) | Out-Null } catch {}
    }
    if ($mutex) {
        try { $mutex.ReleaseMutex() } catch {}
        $mutex.Dispose()
    }
    if ($wakeEvent) { $wakeEvent.Dispose() }
    $vbsPath = Join-Path $ScriptDir "啟動薪水小工具.vbs"
    Start-Process wscript.exe "`"$vbsPath`""
    [System.Windows.Forms.Application]::Exit()
})

$menuExit = $contextMenu.Items.Add("❌ 結束離開")
$menuExit.Add_Click({
    $trayIcon.Visible = $false
    $trayIcon.Dispose()
    $timer.Stop()
    $hud.Close()
    if ($script:prevHIcon -ne [IntPtr]::Zero) {
        try { [NativeMethods]::DestroyIcon($script:prevHIcon) | Out-Null } catch {}
    }
    if ($mutex) {
        try { $mutex.ReleaseMutex() } catch {}
        $mutex.Dispose()
    }
    if ($wakeEvent) { $wakeEvent.Dispose() }
    [System.Windows.Forms.Application]::Exit()
})

# 將選單直接綁定給懸浮看板本體與所有子容器（隨手右鍵即可使用，免找系統列）
$hud.ContextMenuStrip = $contextMenu
$pnlHeader.ContextMenuStrip = $contextMenu
$pnlExpandedBody.ContextMenuStrip = $contextMenu
$pnlStealthBody.ContextMenuStrip = $contextMenu

# ------------------------------------------------------------------------------
# 8. 系統托盤圖示與點擊事件
# ------------------------------------------------------------------------------
$trayIcon = New-Object System.Windows.Forms.NotifyIcon
$trayIcon.Icon = New-TrayIcon
$trayIcon.Text = "即時薪水計時器"
$trayIcon.Visible = $true
[TrayRunspaceGuard]::Icon = $trayIcon   # 供 Guard 在異常結束時移除托盤圖示
$trayIcon.ContextMenuStrip = $contextMenu

$trayIcon.Add_Click({
    param($sender, $e)
    if ($e.Button -eq [System.Windows.Forms.MouseButtons]::Left) {
        if ($hud.Visible) {
            $hud.Hide()
            $global:cfg.showFloatingWidget = $false
        } else {
            $hud.Show()
            $hud.BringToFront()
            $global:cfg.showFloatingWidget = $true
        }
        Save-Config $global:cfg
    }
})

# ------------------------------------------------------------------------------
# 9. 參數設定視窗
# ------------------------------------------------------------------------------
function Show-SettingsDialog {
    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = "設定薪資與工時參數"
    $dlg.Size = New-Object System.Drawing.Size 370, 470
    $dlg.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
    $dlg.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedDialog
    $dlg.MaximizeBox = $false
    $dlg.MinimizeBox = $false
    $dlg.TopMost = $true

    $script:isUpdatingWorkTime = $false

    $parseMinutes = {
        param([string]$val)
        if ([string]::IsNullOrWhiteSpace($val)) { return $null }
        $s = $val.Trim()
        # 支援標準 HH:mm 格式 (例如 08:30, 8:30, 17:30)
        if ($s -match '^(\d{1,2}):(\d{2})$') {
            $h = [int]$matches[1]
            $m = [int]$matches[2]
            if ($h -ge 0 -and $h -lt 24 -and $m -ge 0 -and $m -lt 60) {
                return ($h * 60 + $m)
            }
        }
        # 支援純數字 4 碼或 3 碼格式 (例如 0830, 830, 1730)
        if ($s -match '^(\d{1,2})(\d{2})$') {
            $h = [int]$matches[1]
            $m = [int]$matches[2]
            if ($h -ge 0 -and $h -lt 24 -and $m -ge 0 -and $m -lt 60) {
                return ($h * 60 + $m)
            }
        }
        return $null
    }

    $formatTime = {
        param([int]$totalMinutes)
        $m = (($totalMinutes % 1440) + 1440) % 1440
        $h = [Math]::Floor($m / 60)
        $min = $m % 60
        return ("{0:D2}:{1:D2}" -f [int]$h, [int]$min)
    }

    $y = 16
    $lbl1 = New-Object System.Windows.Forms.Label
    $lbl1.Text = "每月全薪總額 (N):"
    $lbl1.Location = New-Object System.Drawing.Point 20, $y
    $lbl1.AutoSize = $true
    $dlg.Controls.Add($lbl1)

    $txtSalary = New-Object System.Windows.Forms.TextBox
    $txtSalary.Text = $global:cfg.monthlySalary
    $txtSalary.Location = New-Object System.Drawing.Point 180, $y
    $txtSalary.Width = 140
    $dlg.Controls.Add($txtSalary)

    $y += 34
    $lbl2 = New-Object System.Windows.Forms.Label
    $lbl2.Text = "當月應上班天數 (D):"
    $lbl2.Location = New-Object System.Drawing.Point 20, $y
    $lbl2.AutoSize = $true
    $dlg.Controls.Add($lbl2)

    $txtDays = New-Object System.Windows.Forms.TextBox
    $txtDays.Text = $global:cfg.workdays
    $txtDays.Location = New-Object System.Drawing.Point 180, $y
    $txtDays.Width = 140
    $dlg.Controls.Add($txtDays)

    $y += 34
    $lbl3 = New-Object System.Windows.Forms.Label
    $lbl3.Text = "上班時間 (HH:mm):"
    $lbl3.Location = New-Object System.Drawing.Point 20, $y
    $lbl3.AutoSize = $true
    $dlg.Controls.Add($lbl3)

    $txtStart = New-Object System.Windows.Forms.TextBox
    $txtStart.Text = $global:cfg.workStart
    $txtStart.Location = New-Object System.Drawing.Point 180, $y
    $txtStart.Width = 140
    $dlg.Controls.Add($txtStart)

    $y += 34
    $lbl4 = New-Object System.Windows.Forms.Label
    $lbl4.Text = "下班時間 (HH:mm):"
    $lbl4.Location = New-Object System.Drawing.Point 20, $y
    $lbl4.AutoSize = $true
    $dlg.Controls.Add($lbl4)

    $txtEnd = New-Object System.Windows.Forms.TextBox
    $txtEnd.Text = $global:cfg.workEnd
    $txtEnd.Location = New-Object System.Drawing.Point 180, $y
    $txtEnd.Width = 140
    $dlg.Controls.Add($txtEnd)

    $y += 34
    $lbl5 = New-Object System.Windows.Forms.Label
    $lbl5.Text = "午休開始 (暫停計薪):"
    $lbl5.Location = New-Object System.Drawing.Point 20, $y
    $lbl5.AutoSize = $true
    $dlg.Controls.Add($lbl5)

    $txtLunchStart = New-Object System.Windows.Forms.TextBox
    $txtLunchStart.Text = $global:cfg.lunchStart
    $txtLunchStart.Location = New-Object System.Drawing.Point 180, $y
    $txtLunchStart.Width = 140
    $dlg.Controls.Add($txtLunchStart)

    $y += 34
    $lbl6 = New-Object System.Windows.Forms.Label
    $lbl6.Text = "午休結束 (恢復計薪):"
    $lbl6.Location = New-Object System.Drawing.Point 20, $y
    $lbl6.AutoSize = $true
    $dlg.Controls.Add($lbl6)

    $txtLunchEnd = New-Object System.Windows.Forms.TextBox
    $txtLunchEnd.Text = $global:cfg.lunchEnd
    $txtLunchEnd.Location = New-Object System.Drawing.Point 180, $y
    $txtLunchEnd.Width = 140
    $dlg.Controls.Add($txtLunchEnd)

    $getSpanMinutes = {
        $lStart = & $parseMinutes $txtLunchStart.Text
        $lEnd = & $parseMinutes $txtLunchEnd.Text
        $lunchSpan = 60 # 預設午休 1 小時 (60分鐘)
        if ($null -ne $lStart -and $null -ne $lEnd -and $lEnd -gt $lStart) {
            $lunchSpan = $lEnd - $lStart
        }
        # 8 小時法定工時 (480 分鐘) + 午休時間
        return (480 + $lunchSpan)
    }

    # 上班時間輸入事件（支援 0830 或 08:30，自動推算下班為 17:30）
    $txtStart.Add_TextChanged({
        if ($script:isUpdatingWorkTime) { return }
        $t = $txtStart.Text.Trim()
        if ($t -match '^\d{4}$' -or $t -match '^\d{1,2}:\d{2}$') {
            $startMin = & $parseMinutes $t
            if ($null -ne $startMin) {
                $script:isUpdatingWorkTime = $true
                try {
                    $span = & $getSpanMinutes
                    $txtEnd.Text = & $formatTime ($startMin + $span)
                } finally {
                    $script:isUpdatingWorkTime = $false
                }
            }
        }
    })

    $txtStart.Add_Leave({
        if ($script:isUpdatingWorkTime) { return }
        $startMin = & $parseMinutes $txtStart.Text
        if ($null -ne $startMin) {
            $script:isUpdatingWorkTime = $true
            try {
                $txtStart.Text = & $formatTime $startMin
                $span = & $getSpanMinutes
                $txtEnd.Text = & $formatTime ($startMin + $span)
            } finally {
                $script:isUpdatingWorkTime = $false
            }
        }
    })

    # 下班時間輸入事件（支援 1730 或 17:30，自動調整上班為 08:30）
    $txtEnd.Add_TextChanged({
        if ($script:isUpdatingWorkTime) { return }
        $t = $txtEnd.Text.Trim()
        if ($t -match '^\d{4}$' -or $t -match '^\d{1,2}:\d{2}$') {
            $endMin = & $parseMinutes $t
            if ($null -ne $endMin) {
                $script:isUpdatingWorkTime = $true
                try {
                    $span = & $getSpanMinutes
                    $txtStart.Text = & $formatTime ($endMin - $span)
                } finally {
                    $script:isUpdatingWorkTime = $false
                }
            }
        }
    })

    $txtEnd.Add_Leave({
        if ($script:isUpdatingWorkTime) { return }
        $endMin = & $parseMinutes $txtEnd.Text
        if ($null -ne $endMin) {
            $script:isUpdatingWorkTime = $true
            try {
                $txtEnd.Text = & $formatTime $endMin
                $span = & $getSpanMinutes
                $txtStart.Text = & $formatTime ($endMin - $span)
            } finally {
                $script:isUpdatingWorkTime = $false
            }
        }
    })

    # 午休時間失焦時格式化並同步重算
    $txtLunchStart.Add_Leave({
        $lsMin = & $parseMinutes $txtLunchStart.Text
        if ($null -ne $lsMin) {
            $txtLunchStart.Text = & $formatTime $lsMin
            if (-not $script:isUpdatingWorkTime) {
                $startMin = & $parseMinutes $txtStart.Text
                if ($null -ne $startMin) {
                    $span = & $getSpanMinutes
                    $txtEnd.Text = & $formatTime ($startMin + $span)
                }
            }
        }
    })

    $txtLunchEnd.Add_Leave({
        $leMin = & $parseMinutes $txtLunchEnd.Text
        if ($null -ne $leMin) {
            $txtLunchEnd.Text = & $formatTime $leMin
            if (-not $script:isUpdatingWorkTime) {
                $startMin = & $parseMinutes $txtStart.Text
                if ($null -ne $startMin) {
                    $span = & $getSpanMinutes
                    $txtEnd.Text = & $formatTime ($startMin + $span)
                }
            }
        }
    })

    # 當月請假時數 (月份在開啟對話框時固定，儲存時寫入同一個月份)
    $leaveMonthKey = Get-MonthKey (Get-Date)
    $leaveMonthNum = (Get-Date).Month
    $currentLeave = Get-LeaveHours $global:cfg (Get-Date)

    $y += 34
    $lblSick = New-Object System.Windows.Forms.Label
    $lblSick.Text = "$leaveMonthNum 月病假時數 (扣半薪):"
    $lblSick.Location = New-Object System.Drawing.Point 20, $y
    $lblSick.AutoSize = $true
    $dlg.Controls.Add($lblSick)

    $txtSickLeave = New-Object System.Windows.Forms.TextBox
    $txtSickLeave.Text = Format-Hours $currentLeave.Sick
    $txtSickLeave.Location = New-Object System.Drawing.Point 180, $y
    $txtSickLeave.Width = 140
    $dlg.Controls.Add($txtSickLeave)

    $y += 34
    $lblPersonal = New-Object System.Windows.Forms.Label
    $lblPersonal.Text = "$leaveMonthNum 月事假時數 (扣全薪):"
    $lblPersonal.Location = New-Object System.Drawing.Point 20, $y
    $lblPersonal.AutoSize = $true
    $dlg.Controls.Add($lblPersonal)

    $txtPersonalLeave = New-Object System.Windows.Forms.TextBox
    $txtPersonalLeave.Text = Format-Hours $currentLeave.Personal
    $txtPersonalLeave.Location = New-Object System.Drawing.Point 180, $y
    $txtPersonalLeave.Width = 140
    $dlg.Controls.Add($txtPersonalLeave)

    # 空白視為 0；非數字或負數回傳 $null (儲存時保留原值)
    $parseHours = {
        param([string]$val)
        if ([string]::IsNullOrWhiteSpace($val)) { return 0.0 }
        $h = 0.0
        if ([double]::TryParse($val.Trim(), [System.Globalization.NumberStyles]::Float,
                [System.Globalization.CultureInfo]::InvariantCulture, [ref]$h) -and
            $h -ge 0 -and -not [double]::IsInfinity($h)) {
            return $h
        }
        return $null
    }

    $y += 30
    $lblLeavePreview = New-Object System.Windows.Forms.Label
    $lblLeavePreview.Location = New-Object System.Drawing.Point 20, $y
    $lblLeavePreview.Size = New-Object System.Drawing.Size 320, 18
    $lblLeavePreview.ForeColor = [System.Drawing.Color]::FromArgb(194, 65, 12)
    $dlg.Controls.Add($lblLeavePreview)

    # 以看板目前使用的時薪試算 (時薪 = 日薪 ÷ 每日淨工時)；改了月薪或工時，儲存後看板會依新時薪重算
    $updateLeavePreview = {
        $sick = & $parseHours $txtSickLeave.Text
        $personal = & $parseHours $txtPersonalLeave.Text
        $cur = $global:cfg.currency
        if ($null -eq $sick -or $null -eq $personal) {
            $lblLeavePreview.Text = "請輸入 0 以上的數字 (可含小數，例如 1.5)"
            return
        }
        $deduct = Get-LeaveDeduction $script:cacheHourly $sick $personal
        $lblLeavePreview.Text = "時薪 $cur $($script:cacheHourly.ToString('N2'))，本月請假扣薪 $cur $($deduct.ToString('N2'))"
    }
    $txtSickLeave.Add_TextChanged($updateLeavePreview)
    $txtPersonalLeave.Add_TextChanged($updateLeavePreview)
    & $updateLeavePreview

    $y += 26
    $chkTopMost = New-Object System.Windows.Forms.CheckBox
    $chkTopMost.Text = "懸浮看板永遠置頂 (TopMost)"
    $chkTopMost.Checked = [bool]$global:cfg.topMost
    $chkTopMost.Location = New-Object System.Drawing.Point 20, $y
    $chkTopMost.Width = 240
    $dlg.Controls.Add($chkTopMost)

    $y += 28
    $lblHint = New-Object System.Windows.Forms.Label
    $lblHint.Text = "💡 支援 0830 或 08:30 格式，上下班時間自動雙向連動推算 (8小時+午休)。"
    $lblHint.Location = New-Object System.Drawing.Point 20, $y
    $lblHint.Size = New-Object System.Drawing.Size 320, 28
    $lblHint.ForeColor = [System.Drawing.Color]::FromArgb(100, 116, 139)
    $lblHint.Font = New-Object System.Drawing.Font($dlg.Font.FontFamily, 8.25, [System.Drawing.FontStyle]::Regular)
    $dlg.Controls.Add($lblHint)

    $y += 36
    $btnSave = New-Object System.Windows.Forms.Button
    $btnSave.Text = "儲存"
    $btnSave.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $btnSave.Location = New-Object System.Drawing.Point(160, $y)
    $btnSave.Width = 80
    $dlg.Controls.Add($btnSave)

    $btnCancel = New-Object System.Windows.Forms.Button
    $btnCancel.Text = "取消"
    $btnCancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $btnCancel.Location = New-Object System.Drawing.Point(250, $y)
    $btnCancel.Width = 80
    $dlg.Controls.Add($btnCancel)

    $dlg.AcceptButton = $btnSave
    $dlg.CancelButton = $btnCancel

    if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
        $parsedSalary = 0.0
        if ([double]::TryParse($txtSalary.Text.Trim(), [ref]$parsedSalary) -and $parsedSalary -gt 0) {
            $global:cfg.monthlySalary = $parsedSalary
        }
        $parsedDays = 0
        if ([int]::TryParse($txtDays.Text.Trim(), [ref]$parsedDays) -and $parsedDays -gt 0) {
            $global:cfg.workdays = $parsedDays
        }
        $sMin = & $parseMinutes $txtStart.Text
        if ($null -ne $sMin) { $global:cfg.workStart = & $formatTime $sMin }
        $eMin = & $parseMinutes $txtEnd.Text
        if ($null -ne $eMin) { $global:cfg.workEnd = & $formatTime $eMin }
        $lsMin = & $parseMinutes $txtLunchStart.Text
        if ($null -ne $lsMin) { $global:cfg.lunchStart = & $formatTime $lsMin }
        $leMin = & $parseMinutes $txtLunchEnd.Text
        if ($null -ne $leMin) { $global:cfg.lunchEnd = & $formatTime $leMin }
        $sickVal = & $parseHours $txtSickLeave.Text
        if ($null -eq $sickVal) { $sickVal = $currentLeave.Sick }
        $personalVal = & $parseHours $txtPersonalLeave.Text
        if ($null -eq $personalVal) { $personalVal = $currentLeave.Personal }
        # 舊版 config.json 沒有這些欄位，PSCustomObject 不能直接指派不存在的屬性，所以用 Add-Member -Force
        $global:cfg | Add-Member -NotePropertyName leaveMonth -NotePropertyValue $leaveMonthKey -Force
        $global:cfg | Add-Member -NotePropertyName sickLeaveHours -NotePropertyValue $sickVal -Force
        $global:cfg | Add-Member -NotePropertyName personalLeaveHours -NotePropertyValue $personalVal -Force
        $global:cfg.topMost = [bool]$chkTopMost.Checked
        $hud.TopMost = $global:cfg.topMost
        $menuTopMost.Checked = $hud.TopMost
        if ($hud.TopMost) {
            $btnPin.ForeColor = [System.Drawing.Color]::FromArgb(16, 185, 129)
        } else {
            $btnPin.ForeColor = [System.Drawing.Color]::FromArgb(100, 116, 139)
        }
        Save-Config $global:cfg
        Update-SalaryState
    }
}

# ------------------------------------------------------------------------------
# 9-1. 圓夢計算視窗：想買的東西要工作多久 (上次輸入的內容存在 config.json)
# ------------------------------------------------------------------------------
function Show-GoalDialog {
    $cur = $global:cfg.currency
    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = "想買的東西要工作多久"
    $dlg.Size = New-Object System.Drawing.Size 400, 330
    $dlg.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
    $dlg.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedDialog
    $dlg.MaximizeBox = $false
    $dlg.MinimizeBox = $false
    $dlg.TopMost = $true

    $addRow = {
        param([string]$labelText, [int]$y, $value)
        $lbl = New-Object System.Windows.Forms.Label
        $lbl.Text = $labelText
        $lbl.Location = New-Object System.Drawing.Point 20, $y
        $lbl.AutoSize = $true
        $dlg.Controls.Add($lbl)
        $txt = New-Object System.Windows.Forms.TextBox
        $txt.Text = [string]$value
        $txt.Location = New-Object System.Drawing.Point 190, $y
        $txt.Width = 170
        $dlg.Controls.Add($txt)
        return $txt
    }
    $txtName = & $addRow "想買的東西:" 18 $global:cfg.goalName
    $txtPrice = & $addRow "金額 ($cur):" 52 $global:cfg.goalPrice
    $txtExpense = & $addRow "每月固定開銷 (選填):" 86 $global:cfg.goalExpense

    $lblExpenseHint = New-Object System.Windows.Forms.Label
    $lblExpenseHint.Text = "填了開銷，就只用「月薪 − 開銷」存得到的部分來算"
    $lblExpenseHint.Location = New-Object System.Drawing.Point 20, 116
    $lblExpenseHint.Size = New-Object System.Drawing.Size 350, 18
    $lblExpenseHint.ForeColor = [System.Drawing.Color]::FromArgb(100, 116, 139)
    $lblExpenseHint.Font = New-Object System.Drawing.Font($dlg.Font.FontFamily, 8.25, [System.Drawing.FontStyle]::Regular)
    $dlg.Controls.Add($lblExpenseHint)

    $lblResult = New-Object System.Windows.Forms.Label
    $lblResult.Location = New-Object System.Drawing.Point 20, 142
    $lblResult.Size = New-Object System.Drawing.Size 350, 92
    $lblResult.ForeColor = [System.Drawing.Color]::FromArgb(15, 118, 110)
    $lblResult.Font = New-Font "Microsoft JhengHei UI" 9.75 "Bold"
    $lblResult.UseCompatibleTextRendering = $false
    $dlg.Controls.Add($lblResult)

    $btnClose = New-Object System.Windows.Forms.Button
    $btnClose.Text = "關閉"
    $btnClose.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $btnClose.Location = New-Object System.Drawing.Point(280, 244)
    $btnClose.Width = 80
    $dlg.Controls.Add($btnClose)
    $dlg.AcceptButton = $btnClose
    $dlg.CancelButton = $btnClose

    # 允許千分位逗號 (36,900)；非數字、負數回傳 $null
    $parseAmount = {
        param([string]$val)
        $v = 0.0
        if ([double]::TryParse($val.Trim().Replace(',', ''), [System.Globalization.NumberStyles]::Float,
                [System.Globalization.CultureInfo]::InvariantCulture, [ref]$v) -and
            $v -ge 0 -and -not [double]::IsInfinity($v)) {
            return $v
        }
        return $null
    }
    $readExpense = {
        if ([string]::IsNullOrWhiteSpace($txtExpense.Text)) { return 0.0 }
        return (& $parseAmount $txtExpense.Text)
    }

    $updateGoal = {
        $price = & $parseAmount $txtPrice.Text
        $expense = & $readExpense
        if ($null -eq $price -or $price -le 0) { $lblResult.Text = "請輸入金額 (大於 0 的數字)"; return }
        if ($null -eq $expense) { $lblResult.Text = "每月固定開銷請輸入 0 以上的數字"; return }

        $now = Get-Date
        $pay = Get-PayModel $global:cfg $now
        $plan = Get-GoalPlan $pay $price $expense
        if (-not $plan.Feasible) { $lblResult.Text = "每月固定開銷已經大於或等於月薪，沒有結餘可以存。"; return }

        $lines = New-Object System.Collections.Generic.List[string]
        if ($expense -gt 0) {
            $lines.Add("時薪 $cur $($pay.Hourly.ToString('N2'))，扣掉開銷後每小時存 $cur $($plan.EffectiveHourly.ToString('N2'))")
        } else {
            $lines.Add("時薪 $cur $($pay.Hourly.ToString('N2')) (月薪 ÷ $($pay.D) 天 ÷ $(Format-Hours ($pay.NetWorkSec / 3600.0)) 小時)")
        }
        $lines.Add("需要工作 $($plan.Hours.ToString('N1')) 小時，約 $($plan.Workdays.ToString('N1')) 個工作天")
        $lines.Add("佔$(if ($expense -gt 0) { '每月可存金額' } else { '月薪' }) $($plan.MonthPercent.ToString('N1'))%")

        $item = $txtName.Text.Trim()
        $what = if ($item) { "就能買 $item" } elseif ($expense -gt 0) { "就能存到" } else { "就能賺到" }
        try {
            $reach = Get-GoalReachTime $pay $now $plan.GrossNeeded
            if ($null -eq $reach) {
                $lines.Add("上下班時間設定沒有工時，無法推算日期")
            } elseif ($reach.PaidRestDay) {
                $t = $reach.Time
                $lines.Add("從現在起，$($t.ToString('yyyy/MM/dd', [System.Globalization.CultureInfo]::InvariantCulture)) ($('日一二三四五六'[[int]$t.DayOfWeek])) 週末有薪日入帳後$what")
            } else {
                # 進位到整分鐘：顯示的時間點一定已經賺到
                $t = $reach.Time
                $t = $t.AddTicks(-($t.Ticks % [TimeSpan]::TicksPerMinute))
                if ($t -lt $reach.Time) { $t = $t.AddMinutes(1) }
                $lines.Add("從現在起，約 $($t.ToString('yyyy/MM/dd', [System.Globalization.CultureInfo]::InvariantCulture)) ($('日一二三四五六'[[int]$t.DayOfWeek])) $($t.ToString('HH:mm')) $what")
            }
        } catch {
            $lines.Add("金額太大，超出可推算的日期範圍")
        }
        $lblResult.Text = $lines -join "`r`n"
    }
    $txtName.Add_TextChanged($updateGoal)
    $txtPrice.Add_TextChanged($updateGoal)
    $txtExpense.Add_TextChanged($updateGoal)
    & $updateGoal

    $dlg.ShowDialog() | Out-Null

    # 不論怎麼關閉都記住這次輸入，下次打開直接接著算
    $price = & $parseAmount $txtPrice.Text
    $expense = & $readExpense
    $global:cfg | Add-Member -NotePropertyName goalName -NotePropertyValue $txtName.Text.Trim() -Force
    if ($null -ne $price) { $global:cfg | Add-Member -NotePropertyName goalPrice -NotePropertyValue $price -Force }
    if ($null -ne $expense) { $global:cfg | Add-Member -NotePropertyName goalExpense -NotePropertyValue $expense -Force }
    Save-Config $global:cfg
    $dlg.Dispose()
}

# ------------------------------------------------------------------------------
# 10. 核心薪資計算、數值更新與喚醒訊號監聽
# ------------------------------------------------------------------------------
function Update-SalaryState {
    # 檢查是否收到外部重複點擊的喚醒訊號
    if ($wakeEvent.WaitOne(0)) {
        if (-not $hud.Visible) {
            $hud.Show()
            $global:cfg.showFloatingWidget = $true
            Save-Config $global:cfg
        }
        $hud.WindowState = [System.Windows.Forms.FormWindowState]::Normal
        $hud.BringToFront()
        $hud.Activate()
        $trayIcon.ShowBalloonTip(2000, "即時薪水計時器", "看板已在右下角為您開啟！直接點擊看板即可操作。", [System.Windows.Forms.ToolTipIcon]::Info)
    }

    $now = Get-Date

    # 熱重載 config.json
    if (Test-Path $ConfigFile) {
        $lastWrite = (Get-Item $ConfigFile).LastWriteTimeUtc
        if ($script:lastConfigFileWrite -ne $lastWrite) {
            $script:lastConfigFileWrite = $lastWrite
            $loaded = Load-Config
            if ($null -ne $loaded) {
                $global:cfg = $loaded
                $script:configBroken = $false
            } elseif (-not $script:configBroken) {
                # 格式錯誤：沿用目前的設定，不換成預設值 (見 Save-Config 的備份說明)
                $script:configBroken = $true
                Write-AppLog "config.json 格式錯誤，沿用目前設定"
            }
        }
    }

    $cfg = $global:cfg
    $pay = Get-PayModel $cfg $now
    $calcMode = $pay.CalcMode
    # 看板累積用當月實際計薪天數的費率，月底剛好累積到月薪 (見 Get-PayModel)
    $ratePerDay = $pay.AccrualPerDay
    $tStart = $pay.Start
    $tEnd = $pay.End
    $tLunchStart = $pay.LunchStart
    $tLunchEnd = $pay.LunchEnd
    $morningSec = $pay.MorningSec
    $totalDaySpan = $pay.TotalDaySpan
    $ratePerSec = $pay.AccrualPerSec
    $currentSec = ($now.Hour * 3600) + ($now.Minute * 60) + $now.Second
    $isWeekend = ($now.DayOfWeek -eq 'Saturday' -or $now.DayOfWeek -eq 'Sunday')

    $todayAccumulated = 0.0
    $statusText = "🟢 上班賺錢中"
    $statusDot = "🟢"
    $statusColor = [System.Drawing.Color]::FromArgb(52, 211, 153)
    $statusBg = [System.Drawing.Color]::FromArgb(18, 42, 36)
    $percent = 0.0

    if ($isWeekend) {
        if ($calcMode -eq "calendar") {
            $statusText = "🏖️ 週末休假(有薪)"
            $statusDot = "🏖️"
            $statusColor = [System.Drawing.Color]::FromArgb(52, 211, 153)
            $statusBg = [System.Drawing.Color]::FromArgb(18, 42, 36)
            $todayAccumulated = $ratePerDay
            $percent = 100.0
        } else {
            $statusText = "🏖️ 週末休假日"
            $statusDot = "🏖️"
            $statusColor = [System.Drawing.Color]::FromArgb(148, 163, 184)
            $statusBg = [System.Drawing.Color]::FromArgb(30, 41, 59)
            $todayAccumulated = 0.0
            $percent = 0.0
        }
    } elseif ($currentSec -lt $tStart) {
        $statusText = "☕ 尚未上班"
        $statusDot = "☕"
        $statusColor = [System.Drawing.Color]::FromArgb(148, 163, 184)
        $statusBg = [System.Drawing.Color]::FromArgb(30, 41, 59)
        $todayAccumulated = 0.0
        $percent = 0.0
    } elseif ($currentSec -ge $tStart -and $currentSec -lt $tLunchStart) {
        $statusText = "🟢 上班賺錢中"
        $statusDot = "🟢"
        $statusColor = [System.Drawing.Color]::FromArgb(52, 211, 153)
        $statusBg = [System.Drawing.Color]::FromArgb(18, 42, 36)
        $elapsed = $currentSec - $tStart
        $todayAccumulated = $elapsed * $ratePerSec
        $percent = ($elapsed / $totalDaySpan) * 100.0
    } elseif ($currentSec -ge $tLunchStart -and $currentSec -lt $tLunchEnd) {
        $statusText = "🍱 午休暫停計薪"
        $statusDot = "🍱"
        $statusColor = [System.Drawing.Color]::FromArgb(251, 146, 60)
        $statusBg = [System.Drawing.Color]::FromArgb(51, 31, 20)
        $todayAccumulated = $morningSec * $ratePerSec
        $percent = (($currentSec - $tStart) / $totalDaySpan) * 100.0
    } elseif ($currentSec -ge $tLunchEnd -and $currentSec -lt $tEnd) {
        $statusText = "🟢 上班賺錢中"
        $statusDot = "🟢"
        $statusColor = [System.Drawing.Color]::FromArgb(52, 211, 153)
        $statusBg = [System.Drawing.Color]::FromArgb(18, 42, 36)
        $afternoonElapsed = $currentSec - $tLunchEnd
        $todayAccumulated = ($morningSec + $afternoonElapsed) * $ratePerSec
        $percent = (($currentSec - $tStart) / $totalDaySpan) * 100.0
    } else {
        $statusText = "🌙 已下班全領取"
        $statusDot = "🌙"
        $statusColor = [System.Drawing.Color]::FromArgb(96, 165, 250)
        $statusBg = [System.Drawing.Color]::FromArgb(22, 34, 56)
        $todayAccumulated = $ratePerDay
        $percent = 100.0
    }

    # 本月累積
    $pastDays = 0
    if ($calcMode -eq "calendar") {
        $pastDays = [Math]::Max(0, $now.Day - 1)
    } else {
        for ($d = 1; $d -lt $now.Day; $d++) {
            $checkDt = Get-Date -Year $now.Year -Month $now.Month -Day $d
            if ($checkDt.DayOfWeek -ne 'Saturday' -and $checkDt.DayOfWeek -ne 'Sunday') {
                $pastDays++
            }
        }
    }
    # 當月請假扣薪：時薪取自 Get-PayModel (月薪 ÷ D ÷ 每日淨工時，不隨月份大小變動)，從本月累積扣除，不低於 0
    $hourlyWage = $pay.Hourly
    $leave = Get-LeaveHours $cfg $now
    $leaveDeduction = Get-LeaveDeduction $hourlyWage $leave.Sick $leave.Personal
    $script:cacheHourly = $hourlyWage

    $totalAccumulated = [Math]::Max(0.0, ($pastDays * $ratePerDay) + $todayAccumulated - $leaveDeduction)
    $remainingToday = [Math]::Max(0.0, $ratePerDay - $todayAccumulated)

    $cur = $cfg.currency
    $script:timelinePercent = $percent

    # 1. 更新狀態徽章與時鐘
    $lblStatusText.Text = $statusText
    $lblStatusText.ForeColor = $statusColor
    $pnlStatusPill.BackColor = $statusBg
    $pnlStatusPill.Invalidate()

    $lblTime.Text = $now.ToString("HH:mm:ss")
    $lblCurrency.Text = $cur
    $lblRateHint.Text = "⚡ +$([Math]::Round($ratePerSec, 3))/s"

    # 2. 根據切換模式展示主金額
    switch ($script:displayMode) {
        0 {
            # 本月累積薪資
            $lblMainAmount.Text = $totalAccumulated.ToString("N2")
            $lblAmountSub.Text = "本月累積薪資 (點擊切換視角)"
            $lblCurrency.Visible = $true
        }
        1 {
            # 今日累積進帳
            $lblMainAmount.Text = $todayAccumulated.ToString("N2")
            $lblAmountSub.Text = "今日累積進帳 (點擊切換視角)"
            $lblCurrency.Visible = $true
        }
        2 {
            # 今日下班剩餘可賺
            $lblMainAmount.Text = $remainingToday.ToString("N2")
            $lblAmountSub.Text = "今日下班剩餘可賺 (點擊切換視角)"
            $lblCurrency.Visible = $true
        }
        3 {
            # 每秒進帳速率
            $lblMainAmount.Text = "+$([Math]::Round($ratePerSec, 3))/s"
            $lblAmountSub.Text = "實時秒薪跳動 (點擊切換視角)"
            $lblCurrency.Visible = $false
        }
    }

    # 3. 更新今日進帳卡片
    $lblTodayVal.Text = "$cur " + $todayAccumulated.ToString("N2")

    # 4. 更新進度條
    $pnlProgressBar.Invalidate()

    # 4-1. 底部小字：設定檔格式錯誤時優先提醒；本月有請假時改顯示扣薪金額
    if ($script:configBroken) {
        $lblFooterHint.Text = "⚠ config.json 格式有誤，修正後會自動套用"
        $lblFooterHint.ForeColor = [System.Drawing.Color]::FromArgb(248, 113, 113)
    } elseif ($leaveDeduction -gt 0) {
        $lblFooterHint.Text = "📝 本月請假扣薪 -$cur $($leaveDeduction.ToString('N2')) (病$(Format-Hours $leave.Sick)h 事$(Format-Hours $leave.Personal)h)"
        $lblFooterHint.ForeColor = [System.Drawing.Color]::FromArgb(251, 146, 60)
    } else {
        $lblFooterHint.Text = $script:footerDefaultText
        $lblFooterHint.ForeColor = [System.Drawing.Color]::FromArgb(100, 116, 139)
    }

    # 5. 更新極簡摸魚膠囊翻牌資料與自動切換 (Direct Data Binding)
    $script:cacheToday = $todayAccumulated
    $script:cacheRate = $ratePerSec
    $script:cacheTotal = $totalAccumulated

    if ($statusColor) {
        $script:stealthDotColor = $statusColor
        if ($pnlStealthDot) { $pnlStealthDot.Invalidate() }
    }

    # 非翻牌動畫過渡期，立即刷新數值標籤
    if (-not $script:isFlipping) {
        Update-StealthPillDisplay
    }

    if ($script:isStealthMode -and $hud.Visible) {
        if ($script:autoFlipEnabled -and (-not $script:isFlipping) -and ([DateTime]::Now -ge $script:nextFlipTime)) {
            Trigger-FlipAnimation
        }
    }

    # 6. 右下角桌面懸浮看板浮動 "+錢" 粒子動畫
    $script:trayAnimBeat = ($script:trayAnimBeat + 1) % 4
    if ($statusText -like "*上班賺錢*") {
        if ($lblMoneyParticle) {
            $lblMoneyParticle.Visible = $true
            $lblMoneyParticle.Text = "+$([Math]::Round($ratePerSec, 2))"
            switch ($script:trayAnimBeat) {
                0 {
                    $lblMoneyParticle.Location = New-Object System.Drawing.Point 206, 38
                    $lblMoneyParticle.ForeColor = [System.Drawing.Color]::FromArgb(52, 211, 153) # 亮綠
                    $lblRateHint.ForeColor = [System.Drawing.Color]::FromArgb(52, 211, 153)
                }
                1 {
                    $lblMoneyParticle.Location = New-Object System.Drawing.Point 206, 35
                    $lblMoneyParticle.ForeColor = [System.Drawing.Color]::FromArgb(251, 191, 36) # 金黃閃爍
                    $lblRateHint.ForeColor = [System.Drawing.Color]::FromArgb(251, 191, 36)
                }
                2 {
                    $lblMoneyParticle.Location = New-Object System.Drawing.Point 206, 32
                    $lblMoneyParticle.ForeColor = [System.Drawing.Color]::FromArgb(16, 185, 129) # 翡翠綠
                    $lblRateHint.ForeColor = [System.Drawing.Color]::FromArgb(16, 185, 129)
                }
                3 {
                    $lblMoneyParticle.Location = New-Object System.Drawing.Point 206, 29
                    $lblMoneyParticle.ForeColor = [System.Drawing.Color]::FromArgb(71, 85, 105) # 浮空淡出
                    $lblRateHint.ForeColor = [System.Drawing.Color]::FromArgb(16, 185, 129)
                }
            }
        }
    } else {
        if ($lblMoneyParticle) { $lblMoneyParticle.Visible = $false }
        $lblRateHint.ForeColor = [System.Drawing.Color]::FromArgb(148, 163, 184)
    }

    # 7. 動態繪製右下角系統托盤小圖示 (工時進度環 + 「金額+秒速」每兩秒切換本月/當日)
    $trayTop = ""
    $trayBottom = ""
    $trayTopColor = [System.Drawing.Color]::White
    $trayBotColor = [System.Drawing.Color]::FromArgb(56, 189, 248) # 科技青藍秒速

    if ($isWeekend) {
        $trayTop = "休"
        $trayBottom = ""
        $trayTopColor = [System.Drawing.Color]::FromArgb(96, 165, 250)
    } elseif ($statusText -like "*下班*") {
        $trayTop = "OK"
        $trayBottom = ""
        $trayTopColor = [System.Drawing.Color]::FromArgb(96, 165, 250)
    } elseif ($statusText -like "*尚未*") {
        $trayTop = "☕"
        $trayBottom = ""
        $trayTopColor = [System.Drawing.Color]::FromArgb(148, 163, 184)
    } elseif ($statusText -like "*午休*") {
        $trayTop = "休"
        $trayBottom = "午休"
        $trayTopColor = [System.Drawing.Color]::FromArgb(249, 115, 22)
        $trayBotColor = [System.Drawing.Color]::FromArgb(249, 115, 22)
    } else {
        # 上班賺錢中：每兩秒切換「當日 (金額+秒速)」與「本月 (金額+秒速)」
        $rateShort = "+$([Math]::Round($ratePerSec, 2))".Replace("0.", ".")
        $trayBottom = $rateShort

        # 4 ticks (500ms * 4 = 2000ms = 2 秒) 切換一次
        $cyclePhase = [int](($script:trayAnimBeat % 8) / 4)
        if ($cyclePhase -eq 0) {
            # 當日金額 (例如 850, 1.2k)
            if ($todayAccumulated -lt 1000) {
                $trayTop = "$([int]$todayAccumulated)"
            } else {
                $trayTop = "$([Math]::Round($todayAccumulated / 1000, 1))k"
            }
            $trayTopColor = [System.Drawing.Color]::FromArgb(52, 211, 153) # 翠綠金額
        } else {
            # 本月金額 (例如 15k, 42k)
            if ($totalAccumulated -lt 1000) {
                $trayTop = "$([int]$totalAccumulated)"
            } else {
                $trayTop = "$([int]($totalAccumulated / 1000))k"
            }
            $trayTopColor = [System.Drawing.Color]::FromArgb(251, 191, 36) # 金黃金額
        }
    }

    # 繪製動態圖示 (含外圈進度環與中央雙行「金額+秒速」)
    Update-DynamicTrayIcon $trayTop $trayBottom $percent $statusText $trayTopColor $trayBotColor

    # 8. 更新系統列 Tooltip 即時金額看板 (滑鼠游標移上去浮現)
    $trayTooltip = "本月:$cur$([int]$totalAccumulated) | 當日:$cur$([int]$todayAccumulated) (+$([Math]::Round($ratePerSec,3))/s)"
    if ($trayTooltip.Length -gt 63) {
        $trayTooltip = "本月:$cur$([int]$totalAccumulated) 當日:$cur$([int]$todayAccumulated)"
    }
    $trayIcon.Text = $trayTooltip
}

# ------------------------------------------------------------------------------
# 11. 定時器與主循環啟動
# ------------------------------------------------------------------------------
$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 500 # 500ms 快速絲滑刷新與喚醒檢測
$timer.Add_Tick({
    Update-SalaryState
})
$timer.Start()

# 首次計算
Update-SalaryState

# 根據設定呈現視窗
if ($global:cfg.showFloatingWidget) {
    $hud.Show()
    $hud.BringToFront()
} else {
    $hud.Hide()
}

# 進入 Windows 訊息循環
[System.Windows.Forms.Application]::Run()
