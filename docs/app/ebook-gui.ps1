<#
  PDF → 웹 이북 만들기 (버튼 화면)

  이북만들기.vbs 로 실행합니다. 검은 명령창 없이 이 창만 뜹니다.
  터미널이 익숙한 사람은 기존 이북만들기.bat 을 그대로 써도 됩니다.
#>

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

# 앱 이름표. 창이 하나라도 만들어지기 전에 붙여야 한다.
#
# 이게 없으면 윈도우는 이 창을 그냥 "PowerShell"로 본다. 그래서 작업표시줄에
# 고정하면 이북 제조기가 아니라 PowerShell이 고정되어 버렸다. 설치할 때
# 바로가기에도 같은 이름표를 심어 두므로, 이제 둘이 한 프로그램으로 묶인다.
try {
    Add-Type -Namespace Shell -Name Aumid -MemberDefinition @'
[DllImport("shell32.dll", CharSet = CharSet.Unicode)]
public static extern int SetCurrentProcessExplicitAppUserModelID(string appId);
'@
    [void][Shell.Aumid]::SetCurrentProcessExplicitAppUserModelID('EbookMaker')
} catch { }

$root     = Split-Path -Parent $MyInvocation.MyCommand.Path
$pyScript = Join-Path $root 'pdf2ebook.py'
$outRoot  = $null   # 아래 Get-OutRoot 로 정한다
$logFile = Join-Path $env:TEMP 'pdf2ebook-gui.out.log'
$errFile = Join-Path $env:TEMP 'pdf2ebook-gui.err.log'

$env:PYTHONIOENCODING = 'utf-8'   # 진행 상황의 한글이 깨지지 않도록

$script:py      = $null
$script:proc    = $null
$script:srv     = $null
$script:outDir  = $null
$script:pdfPath = $null

# --------------------------------------------------------------------- 도구

<#
  결과물을 어디에 저장할지 정한다.

  ① settings.json에 outRoot를 적어 두었으면 그 자리   (직접 지정)
  ② 프로그램 폴더 바로 옆에 ebook-out이 이미 있으면 그 자리   (예전 방식 그대로)
  ③ 둘 다 아니면 내 문서\이북출력

  ②가 필요한 이유: 예전에는 프로그램을 작업 폴더 안에 두고 썼기 때문에 결과가
  `...\e-book\ebook-out`에 쌓여 있다. 그 폴더가 보이면 하던 대로 이어 간다.
  새로 설치한 경우에는 프로그램이 AppData 안에 들어가므로, 결과까지 거기 쌓이면
  찾을 수가 없다. 그래서 ③으로 보낸다.
#>
function Get-OutRoot([string]$appDir) {
    $cfg = Join-Path $appDir 'settings.json'
    if (Test-Path -LiteralPath $cfg) {
        try {
            $j = Get-Content -LiteralPath $cfg -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($j.outRoot) { return [Environment]::ExpandEnvironmentVariables($j.outRoot) }
        } catch {}
    }
    $legacy = Join-Path (Split-Path $appDir -Parent) 'ebook-out'
    if (Test-Path -LiteralPath $legacy) { return $legacy }
    return (Join-Path ([Environment]::GetFolderPath('MyDocuments')) '이북출력')
}

<#
  화면에서 고른 결과 폴더를 settings.json에 적어 둔다.

  이 파일은 릴리스 목록(version.json)에 들어 있지 않으므로 자동 업데이트가
  건드리지 않는다. 그래서 한 번 정해 두면 프로그램을 새로 받아도 그대로 유지된다.
  이 컴퓨터에만 저장되므로, 다른 사람 컴퓨터는 영향을 받지 않는다.
#>
function Save-OutRoot([string]$appDir, [string]$dir) {
    $cfg = Join-Path $appDir 'settings.json'
    $obj = [ordered]@{}
    if (Test-Path -LiteralPath $cfg) {
        try {
            $ex = Get-Content -LiteralPath $cfg -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($p in $ex.PSObject.Properties) { $obj[$p.Name] = $p.Value }
        } catch {}
    }
    $obj['outRoot'] = $dir
    # BOM 없이 UTF-8로. (Get-OutRoot가 UTF8로 읽으므로 한글 경로도 안전)
    [IO.File]::WriteAllText($cfg, ($obj | ConvertTo-Json), (New-Object Text.UTF8Encoding($false)))
}

$outRoot = Get-OutRoot $root
# '결과 폴더 열기' 버튼이 없는 폴더를 여는 일이 없도록 미리 만들어 둔다
if (-not (Test-Path -LiteralPath $outRoot)) {
    New-Item -ItemType Directory -Path $outRoot -Force | Out-Null
}

# WindowsApps 아래의 python.exe는 실제 파이썬이 아니라 스토어로 보내는 껍데기다.
function Find-Python {
    $names = @('Python313', 'Python312', 'Python311')
    foreach ($n in $names) {
        $p = Join-Path $env:LOCALAPPDATA "Programs\Python\$n\python.exe"
        if (Test-Path $p) { return $p }
    }
    foreach ($n in @('py', 'python')) {
        $c = Get-Command $n -ErrorAction SilentlyContinue
        if ($c -and $c.Source -notlike '*\WindowsApps\*') { return $c.Source }
    }
    return $null
}

<#
  파이썬 명령을 조용히 돌리고 종료 코드만 돌려준다.

  함정 1. `& $py -c "..." 2>$null` 방식은 쓰면 안 된다. PowerShell 5.1은 네이티브
  프로그램이 stderr에 뭔가를 쓰면 그것을 오류 객체로 감싸는데, ErrorActionPreference
  ='Stop'과 만나면 "설치할까요" 분기로 가기도 전에 스크립트가 통째로 죽는다.

  함정 2. `Start-Process -PassThru`를 `-Wait` 없이 쓰면 PowerShell이 프로세스
  핸들을 놓아 버려 **ExitCode가 빈 값**이 된다. 빈 값은 0이 아니므로 멀쩡히 성공한
  명령도 실패로 판정된다. 시작 직후 `$p.Handle`을 한 번 건드려 핸들을 붙잡아 둔다.
#>
function Invoke-Py {
    param([string[]]$Arguments)
    $o = [System.IO.Path]::GetTempFileName()
    $e = [System.IO.Path]::GetTempFileName()
    try {
        $p = Start-Process -FilePath $script:py -ArgumentList $Arguments `
                 -WindowStyle Hidden -PassThru -RedirectStandardOutput $o -RedirectStandardError $e
        $null = $p.Handle       # ★ 아래 주석 참고. 이 줄이 없으면 ExitCode가 빈 값이 된다
        # 기다리는 동안에도 창이 멎지 않도록 메시지를 계속 처리한다
        while (-not $p.HasExited) {
            [System.Windows.Forms.Application]::DoEvents()
            Start-Sleep -Milliseconds 80
        }
        return $p.ExitCode
    } catch {
        return 1
    } finally {
        Remove-Item $o, $e -Force -ErrorAction SilentlyContinue
    }
}

function Test-Libs {
    $probe = Join-Path $env:TEMP 'pdf2ebook-probe.py'
    Set-Content -LiteralPath $probe -Value 'import fitz, PIL' -Encoding UTF8
    $code = Invoke-Py -Arguments @("`"$probe`"")
    Remove-Item $probe -Force -ErrorAction SilentlyContinue
    return ($code -eq 0)
}

function Say($msg, $isError = $false) {
    $lblStatus.Text = $msg
    if ($isError) { $lblStatus.ForeColor = [System.Drawing.Color]::FromArgb(200, 40, 40) }
    else          { $lblStatus.ForeColor = [System.Drawing.Color]::FromArgb(90, 96, 106) }
    $form.Refresh()
}

function New-Slug([string]$pdfPath) {
    $base = [IO.Path]::GetFileNameWithoutExtension($pdfPath)
    $s = ($base -replace '[^A-Za-z0-9]+', '-').Trim('-').ToLower()
    if ($s.Length -lt 2) { $s = 'ebook-' + (Get-Date -Format 'yyyyMMdd') }
    return $s
}

# --------------------------------------------------------------------- 화면

$form                 = New-Object System.Windows.Forms.Form
$form.Text            = 'PDF → 웹 이북 만들기'
$form.ClientSize      = New-Object System.Drawing.Size(660, 990)
$form.StartPosition   = 'CenterScreen'
$form.FormBorderStyle = 'FixedSingle'
$form.MaximizeBox     = $false
$form.BackColor       = [System.Drawing.Color]::White
$form.Font            = New-Object System.Drawing.Font('맑은 고딕', 11)
$form.AllowDrop       = $true

# 창 왼쪽 위와 작업표시줄에 붙는 아이콘.
# 지정하지 않으면 PowerShell 아이콘이 그대로 나와 남의 프로그램처럼 보인다.
$icoPath = Join-Path $root 'icon.ico'
if (Test-Path -LiteralPath $icoPath) {
    try { $form.Icon = New-Object System.Drawing.Icon($icoPath) } catch {}
}

$fontTitle = New-Object System.Drawing.Font('맑은 고딕', 18, [System.Drawing.FontStyle]::Bold)
$fontStep  = New-Object System.Drawing.Font('맑은 고딕', 11, [System.Drawing.FontStyle]::Bold)
$fontHint  = New-Object System.Drawing.Font('맑은 고딕', 9)
$fontBig   = New-Object System.Drawing.Font('맑은 고딕', 14, [System.Drawing.FontStyle]::Bold)
$gray      = [System.Drawing.Color]::FromArgb(120, 126, 136)
$accent    = [System.Drawing.Color]::FromArgb(47, 111, 228)

function New-Label($text, $x, $y, $w, $h, $font, $color) {
    $l = New-Object System.Windows.Forms.Label
    $l.Text = $text; $l.AutoSize = $false
    $l.Location = New-Object System.Drawing.Point($x, $y)
    $l.Size = New-Object System.Drawing.Size($w, $h)
    if ($font)  { $l.Font = $font }
    if ($color) { $l.ForeColor = $color }
    $form.Controls.Add($l)
    return $l
}

$null = New-Label 'PDF → 웹 이북 만들기' 32 24 500 40 $fontTitle $null
$null = New-Label 'PDF 파일을 고르고 아래 큰 버튼을 누르면 됩니다.' 34 64 560 24 $fontHint $gray

# 결과 폴더를 지정하는 버튼. '이북 만들기' 버튼 바로 위에 놓인다(위치는 아래 좌표로 정함).
# 지금 폴더는 마우스를 올리면 말풍선으로 보이고, 고른 폴더는 settings.json에
# 저장되어 다음에 켤 때도 그대로 유지된다.
$btnOut = New-Object System.Windows.Forms.Button
$btnOut.Text = '결과 폴더 지정하기'
$btnOut.Location = New-Object System.Drawing.Point(336, 804)
$btnOut.Size = New-Object System.Drawing.Size(292, 40)
$form.Controls.Add($btnOut)

$btnToc = New-Object System.Windows.Forms.Button
$btnToc.Text = '⑨ 목차 넣기 (선택)'
$btnToc.Location = New-Object System.Drawing.Point(32, 804)
$btnToc.Size = New-Object System.Drawing.Size(292, 40)
$form.Controls.Add($btnToc)

$tipOut = New-Object System.Windows.Forms.ToolTip
$tipOut.InitialDelay = 300
$tipOut.AutoPopDelay = 30000
$tipOut.SetToolTip($btnOut, "지금 결과 폴더:`r`n$outRoot")

$btnOut.Add_Click({
    $d = New-Object System.Windows.Forms.FolderBrowserDialog
    $d.Description = '완성된 이북(ZIP·폴더)을 저장할 위치를 고르세요'
    if (Test-Path -LiteralPath $outRoot) { $d.SelectedPath = $outRoot }
    if ($d.ShowDialog() -eq 'OK') {
        $script:outRoot = $d.SelectedPath
        if (-not (Test-Path -LiteralPath $script:outRoot)) {
            New-Item -ItemType Directory -Path $script:outRoot -Force | Out-Null
        }
        Save-OutRoot $root $script:outRoot
        $tipOut.SetToolTip($btnOut, "지금 결과 폴더:`r`n$($script:outRoot)")
        Say "결과 폴더를 지정했습니다. 다음에 켤 때도 유지됩니다.`r`n$($script:outRoot)"
    }
})

# ① PDF
$null = New-Label '① 변환할 PDF 파일' 32 106 300 24 $fontStep $null

$txtPdf = New-Object System.Windows.Forms.TextBox
$txtPdf.Location = New-Object System.Drawing.Point(32, 134)
$txtPdf.Size = New-Object System.Drawing.Size(450, 32)
$txtPdf.ReadOnly = $true
$txtPdf.BackColor = [System.Drawing.Color]::FromArgb(246, 247, 249)
$txtPdf.Text = '아직 고르지 않았습니다'
$txtPdf.ForeColor = $gray
$txtPdf.TabStop = $false        # 첫 포커스가 여기 잡히면 안내문이 선택된 채로 뜬다
$form.Controls.Add($txtPdf)

$btnPick = New-Object System.Windows.Forms.Button
$btnPick.Text = '찾아보기'
$btnPick.Location = New-Object System.Drawing.Point(492, 132)
$btnPick.Size = New-Object System.Drawing.Size(136, 36)
$form.Controls.Add($btnPick)

$null = New-Label '이 창 위로 PDF 파일을 끌어다 놓아도 됩니다.' 34 174 330 22 $fontHint $gray

# 인쇄용 표지를 낱장으로 나눈 PDF는 뒤표지가 첫 장으로 온다. 책마다 다르므로
# '다른 PDF 변환'을 누르면 다시 꺼진다.
$chkBack = New-Object System.Windows.Forms.CheckBox
$chkBack.Text = '첫 장이 뒤표지예요 (맨 뒤로 보내기)'
$chkBack.Font = $fontHint
$chkBack.Location = New-Object System.Drawing.Point(372, 172)
$chkBack.Size = New-Object System.Drawing.Size(256, 26)
$form.Controls.Add($chkBack)

$tipBack = New-Object System.Windows.Forms.ToolTip
$tipBack.InitialDelay = 300
$tipBack.AutoPopDelay = 30000
$tipBack.SetToolTip($chkBack, @'
PDF를 열었을 때 1쪽이 뒤표지, 2쪽이 앞표지이면 켜세요.
1쪽을 맨 뒤로 보내서 앞표지부터 시작하게 합니다.
PDF 원본은 바뀌지 않습니다.
'@)

# 가로로 넓은 PDF는 두 쪽을 펼치면 작아진다. 책마다 다르므로 이것도 다음 책에서는 꺼진다.
$chkSlide = New-Object System.Windows.Forms.CheckBox
$chkSlide.Text = '한 쪽씩 슬라이드로 넘기기 (가로형)'
$chkSlide.Font = $fontHint
$chkSlide.Location = New-Object System.Drawing.Point(372, 200)
$chkSlide.Size = New-Object System.Drawing.Size(256, 26)
$form.Controls.Add($chkSlide)
$tipBack.SetToolTip($chkSlide, @'
가로로 넓은 PDF라서 두 쪽을 펼치면 작게 보일 때 켜세요.
PC와 휴대폰 모두 한 쪽씩, 옆으로 미는 슬라이드로 넘어갑니다.
끄면 지금까지처럼 책장을 넘기는 펼침 보기입니다.
'@)

# ② 제목
$null = New-Label '② 이북 제목' 32 212 300 24 $fontStep $null
$txtTitle = New-Object System.Windows.Forms.TextBox
$txtTitle.Location = New-Object System.Drawing.Point(32, 240)
$txtTitle.Size = New-Object System.Drawing.Size(596, 32)
$form.Controls.Add($txtTitle)
$null = New-Label '이북 위쪽과 브라우저 탭에 표시됩니다.  예) ○○소식지 8월호' 34 276 560 22 $fontHint $gray

# ③ 폴더 이름
$null = New-Label '③ 폴더 이름' 32 314 300 24 $fontStep $null
$txtSlug = New-Object System.Windows.Forms.TextBox
$txtSlug.Location = New-Object System.Drawing.Point(32, 342)
$txtSlug.Size = New-Object System.Drawing.Size(596, 32)
$form.Controls.Add($txtSlug)
$null = New-Label '영문·숫자만.  인터넷 주소에 그대로 쓰입니다.  예) fruit-2608' 34 378 560 22 $fontHint $gray

# ④ 이미지 형식
#
# WebP는 용량이 확실히 작지만, 서버가 .webp를 모르는 확장자로 보면 이미지 요청을
# 통째로 404로 막아 버린다(윈도우 IIS 기본 설정이 그렇다). 그러면 뷰어는 멀쩡히
# 뜨는데 쪽 그림만 전부 엑스박스가 된다. 남의 서버에 올릴 이북은 PNG나 JPG.
$null = New-Label '④ 이미지 형식' 32 418 200 26 $fontStep $null

$cboFmt = New-Object System.Windows.Forms.ComboBox
$cboFmt.DropDownStyle = 'DropDownList'
$cboFmt.Location = New-Object System.Drawing.Point(240, 416)
$cboFmt.Size = New-Object System.Drawing.Size(388, 30)
$null = $cboFmt.Items.AddRange(@(
    '자동  —  지면을 보고 PNG/JPG 중 고름 (권장)',
    'PNG  —  글자가 가장 선명 (무손실)',
    'JPG  —  사진 많은 사보에서 작음',
    'WebP  —  가장 작지만 서버 설정 필요'))
$cboFmt.SelectedIndex = 0
$form.Controls.Add($cboFmt)

# 한 줄에 들어가는 길이로 자를 것. 폭을 넘기면 두 번째 줄이 잘려 안 보인다.
# (맑은 고딕 9pt 기준 576px = 한글 약 40자)
$null = New-Label '자동으로 두면 지면을 보고 알아서 고릅니다.  WebP는 내가 관리하는 서버일 때만.' 52 450 576 20 $fontHint $gray

# 자세한 설명은 말풍선으로. 화면에 다 적으면 넘친다.
$tipFmt = New-Object System.Windows.Forms.ToolTip
$tipFmt.InitialDelay = 300
$tipFmt.AutoPopDelay = 30000
$tipFmt.SetToolTip($cboFmt, @'
자동  지면을 몇 장 실제로 구워 보고 PNG와 JPG 중 나은 쪽을 고릅니다.

PNG   무손실이라 글자가 가장 선명합니다. 글자·도형 위주의 회보라면
      JPG보다 선명하면서 용량도 절반입니다.
JPG   사진이 많은 사보에서 가장 균형이 좋습니다.
WebP  가장 작지만, 서버가 .webp를 모르면 쪽 그림이 전부 안 뜹니다.
      (윈도우 IIS 서버 기본 설정이 그렇습니다)
      내가 관리하는 서버가 아니면 쓰지 마세요.
'@)

# ⑤ 화질
#
# 서버 용량이 부담스러운 곳이 있어 상황에 따라 고른다. (72쪽 소식지 기준 실측)
$null = New-Label '⑤ 화질' 32 488 200 26 $fontStep $null

$cboMode = New-Object System.Windows.Forms.ComboBox
$cboMode.DropDownStyle = 'DropDownList'
$cboMode.Location = New-Object System.Drawing.Point(240, 486)
$cboMode.Size = New-Object System.Drawing.Size(388, 30)
$null = $cboMode.Items.AddRange(@(
    '고화질  —  가장 선명 (용량 가장 큼)',
    '중간 화질  —  고화질의 약 1/3 용량',
    '가벼움  —  예전 이북과 비슷한 용량'))
$cboMode.SelectedIndex = 0
$form.Controls.Add($cboMode)

$null = New-Label '서버 용량이 부담된다는 곳이면 중간 화질이나 가벼움으로 바꾸세요.' 52 520 576 20 $fontHint $gray

$tipMode = New-Object System.Windows.Forms.ToolTip
$tipMode.InitialDelay = 300
$tipMode.AutoPopDelay = 30000
$tipMode.SetToolTip($cboMode, @'
72쪽 잡지 기준 대략적인 용량입니다.

고화질     약 340MB   글자를 아주 크게 키워도 선명합니다.
중간 화질  약 115MB   평소 화면과 확대는 고화질과 같습니다.
                      아주 크게 키울 때만 차이가 납니다.
가벼움     약 65MB    예전에 쓰던 이북 프로그램과 비슷한 용량.
                      그래도 해상도는 예전 것보다 높습니다.
'@)

# ⑥ 한 장을 여러 쪽으로 나누기 (양면 원고 · 리플렛)
$chkSplit = New-Object System.Windows.Forms.CheckBox
$chkSplit.Text = '⑥ 한 장을 나누기'
$chkSplit.Font = $fontStep
$chkSplit.Location = New-Object System.Drawing.Point(32, 558)
$chkSplit.Size = New-Object System.Drawing.Size(200, 26)
$form.Controls.Add($chkSplit)

# 칸 수는 "PDF 한 장이 몇 칸이냐 → 결과가 몇 면이냐"로 읽히게 적는다.
# '2등분'만 써 두면 무엇을 등분한다는 뜻인지 알아보기 어렵다.
$cboCols = New-Object System.Windows.Forms.ComboBox
$cboCols.DropDownStyle = 'DropDownList'
$cboCols.Location = New-Object System.Drawing.Point(240, 556)
$cboCols.Size = New-Object System.Drawing.Size(388, 30)
$null = $cboCols.Items.AddRange(@(
    '양면 원고  →  한 쪽씩 (낱장은 그대로)',
    '한 장에 2칸  →  4면 리플렛',
    '한 장에 3칸  →  6면 리플렛',
    '한 장에 4칸  →  8면 리플렛'))
$cboCols.SelectedIndex = 0
$cboCols.Enabled = $false
$form.Controls.Add($cboCols)

$null = New-Label '두 쪽이 한 장에 붙은 양면 원고나 리플렛일 때 켜세요. 재단여백은 알아서 떼어냅니다.' 52 590 576 20 $fontHint $gray

$tipSplit = New-Object System.Windows.Forms.ToolTip
$tipSplit.InitialDelay = 300
$tipSplit.AutoPopDelay = 30000
$tipSplitText = @'
양면 원고  PDF 한 장에 왼쪽·오른쪽 두 쪽이 붙어 있을 때 고르세요.
           양면인 장만 반으로 나누고, 낱장으로 된 표지는 자르지 않습니다.
           첫 장이 [뒤표지 | 앞표지]로 붙어 있으면 위쪽의
           «첫 장이 뒤표지예요»도 함께 켜세요.

리플렛     한 장이 2~4칸으로 접히는 인쇄물일 때 고르세요.
           모든 장을 같은 칸 수로 나누고, 쪽 순서를 적을 수 있습니다.

PDF 원본은 바뀌지 않습니다.
'@
$tipSplit.SetToolTip($chkSplit, $tipSplitText)
$tipSplit.SetToolTip($cboCols, $tipSplitText)

$lblOrder = New-Label '쪽 순서' 52 618 66 24 $fontHint $gray
$txtOrder = New-Object System.Windows.Forms.TextBox
$txtOrder.Location = New-Object System.Drawing.Point(122, 614)
$txtOrder.Size = New-Object System.Drawing.Size(506, 30)
$txtOrder.Enabled = $false
$form.Controls.Add($txtOrder)
$null = New-Label '리플렛만.  비우면 자른 그대로.  왼쪽 칸부터 그 칸이 몇 쪽인지:  6,7,8,1,2,3,4,5' 122 648 506 20 $fontHint $gray

# 쪽 순서는 리플렛에서만 쓴다 (목록의 첫 칸이 양면 원고)
function Update-Split {
    $cboCols.Enabled  = $chkSplit.Enabled -and $chkSplit.Checked
    $txtOrder.Enabled = $cboCols.Enabled -and $cboCols.SelectedIndex -gt 0
}
$chkSplit.Add_CheckedChanged({ Update-Split })
$cboCols.Add_SelectedIndexChanged({ Update-Split })

# ⑦ 올릴 주소 — 카카오톡 등의 공유 미리보기는 그림 주소가 https://로 시작해야 뜬다.
$null = New-Label '⑦ 올릴 주소 (선택)' 32 684 200 26 $fontStep $null
$txtUrl = New-Object System.Windows.Forms.TextBox
$txtUrl.Location = New-Object System.Drawing.Point(240, 682)
$txtUrl.Size = New-Object System.Drawing.Size(388, 30)
$form.Controls.Add($txtUrl)
$null = New-Label '적어 두면 링크를 공유할 때 표지 그림이 뜹니다.  예) https://도메인/ebook/vol1/' 52 712 576 20 $fontHint $gray

# ⑧ 비밀번호 — 적으면 파일 자체를 암호화한다. 어디에도 저장하지 않는다.
# 가리지 않고 그대로 보여 준다. 잊으면 되찾을 길이 없어 옮겨 적을 수 있어야 한다.
$null = New-Label '⑧ 비밀번호 (선택)' 32 750 200 26 $fontStep $null
$txtPw = New-Object System.Windows.Forms.TextBox
$txtPw.Location = New-Object System.Drawing.Point(240, 748)
$txtPw.Size = New-Object System.Drawing.Size(388, 30)
$form.Controls.Add($txtPw)
$null = New-Label '적으면 비밀번호를 넣어야 열립니다. 4자 이상.  잊으면 되찾을 수 없으니 꼭 적어 두세요.' 52 778 576 20 $fontHint $gray

$tipPw = New-Object System.Windows.Forms.ToolTip
$tipPw.InitialDelay = 300
$tipPw.AutoPopDelay = 30000
$tipPw.SetToolTip($txtPw, @'
비워 두면 지금까지처럼 누구나 볼 수 있는 이북이 됩니다.

· https:// 로 시작하는 주소에 올려야 열립니다.
· 비밀번호를 바꾸려면 이북을 다시 만들어 올려야 합니다.
· 제목은 비밀번호 창에 보이고, 공유 미리보기에 표지 그림은 안 뜹니다.
· 비밀번호는 파일과 따로 전달하세요.
· 짧은 비밀번호는 작정하면 풀립니다. 대외비·개인정보가 든 자료는 길게 정하세요.
'@)

# 실행 버튼
$btnGo = New-Object System.Windows.Forms.Button
$btnGo.Text = '이북 만들기'
$btnGo.Location = New-Object System.Drawing.Point(32, 856)
$btnGo.Size = New-Object System.Drawing.Size(596, 56)
$btnGo.Font = $fontBig
$btnGo.BackColor = $accent
$btnGo.ForeColor = [System.Drawing.Color]::White
$btnGo.FlatStyle = 'Flat'
$btnGo.FlatAppearance.BorderSize = 0
$form.Controls.Add($btnGo)

$bar = New-Object System.Windows.Forms.ProgressBar
$bar.Location = New-Object System.Drawing.Point(32, 856)
$bar.Size = New-Object System.Drawing.Size(596, 22)
$bar.Visible = $false
$form.Controls.Add($bar)

$lblStatus = New-Label '' 32 880 596 48 $null $gray

# 완료 뒤 버튼들
$btnOpen = New-Object System.Windows.Forms.Button
$btnOpen.Text = '결과 폴더 열기'
$btnOpen.Location = New-Object System.Drawing.Point(32, 928)
$btnOpen.Size = New-Object System.Drawing.Size(190, 36)
$btnOpen.Visible = $false
$form.Controls.Add($btnOpen)

$btnView = New-Object System.Windows.Forms.Button
$btnView.Text = '미리 보기'
$btnView.Location = New-Object System.Drawing.Point(235, 928)
$btnView.Size = New-Object System.Drawing.Size(190, 36)
$btnView.Visible = $false
$form.Controls.Add($btnView)

$btnAgain = New-Object System.Windows.Forms.Button
$btnAgain.Text = '다른 PDF 변환'
$btnAgain.Location = New-Object System.Drawing.Point(438, 928)
$btnAgain.Size = New-Object System.Drawing.Size(190, 36)
$btnAgain.Visible = $false
$form.Controls.Add($btnAgain)

<#
  맨 아래 버전 표시.

  업데이트는 실패해도 조용히 넘어가게 되어 있어서, 이게 없으면 지금 쓰는 것이
  최신인지 알 길이 없다. 그래서 번호만 적지 않고 사이트의 번호와 견줘 보여 준다.
  업데이트 자체는 launcher.ps1이 한다. 여기서는 확인만 한다.
#>
$lblVer = New-Label '' 32 968 596 20 $fontHint $gray
$lblVer.TextAlign = 'MiddleRight'

function Read-AppJson([string]$name) {
    try {
        Get-Content -LiteralPath (Join-Path $root $name) -Raw -Encoding UTF8 -ErrorAction Stop |
            ConvertFrom-Json
    } catch { $null }
}
$script:myVer = [string](Read-AppJson 'version.json').version
$srcBase      = [string](Read-AppJson 'source.json').base

function Show-Version([string]$note, $color) {
    $v = if ($script:myVer) { $script:myVer } else { '알 수 없음' }
    $lblVer.Text = "버전 $v" + $(if ($note) { "   ·   $note" })
    $lblVer.ForeColor = $color
}

$verTimer = New-Object System.Windows.Forms.Timer
$verTimer.Interval = 200
$verTimer.Add_Tick({
    if (-not $script:verJob.IsCompleted) { return }
    $verTimer.Stop()
    $latest = ''
    try { $latest = [string]($script:verPs.EndInvoke($script:verJob) | Select-Object -Last 1) } catch {}
    $script:verPs.Dispose()
    if (-not $latest) {
        Show-Version '인터넷에 연결되지 않아 최신인지 확인하지 못했습니다' $gray
    } elseif ($latest -eq $script:myVer) {
        Show-Version '✓ 최신 버전입니다' ([System.Drawing.Color]::FromArgb(30, 132, 73))
    } else {
        Show-Version "새 버전 $latest 있음 — 창을 닫고 다시 실행하세요" ([System.Drawing.Color]::FromArgb(200, 60, 40))
    }
})

if ($srcBase) {
    Show-Version '최신인지 확인하는 중…' $gray
    # 따로 돌린다. 인터넷이 느려도 창이 멈추면 안 된다.
    $script:verPs = [PowerShell]::Create().AddScript({
        param($base)
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $u = $base.TrimEnd('/') + '/version.json?t=' + [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
        $r = Invoke-WebRequest -Uri $u -TimeoutSec 8 -UseBasicParsing
        $s = [Text.Encoding]::UTF8.GetString($r.RawContentStream.ToArray()).TrimStart([char]0xFEFF)
        ($s | ConvertFrom-Json).version
    }).AddArgument($srcBase)
    $script:verJob = $script:verPs.BeginInvoke()
    $verTimer.Start()
} else {
    Show-Version '' $gray      # 설치본이 아니면(개발 폴더) 번호만
}

# ----------------------------------------------------------------- 동작

function Set-Pdf([string]$path) {
    if (-not (Test-Path -LiteralPath $path)) { return }
    if ([IO.Path]::GetExtension($path).ToLower() -ne '.pdf') {
        [System.Windows.Forms.MessageBox]::Show(
            'PDF 파일만 변환할 수 있습니다.', '이북 만들기',
            'OK', 'Warning') | Out-Null
        return
    }
    $picked = (Resolve-Path -LiteralPath $path).Path
    if ($picked -ne $script:pdfPath) { Set-Toc '' }     # 앞 책의 목차가 따라오면 안 된다
    $script:pdfPath = $picked
    $txtPdf.Text = [IO.Path]::GetFileName($script:pdfPath)
    $txtPdf.ForeColor = [System.Drawing.Color]::Black
    if (-not $txtTitle.Text.Trim()) {
        $txtTitle.Text = [IO.Path]::GetFileNameWithoutExtension($script:pdfPath)
    }
    if (-not $txtSlug.Text.Trim()) { $txtSlug.Text = New-Slug $script:pdfPath }
    Say ''
}

$btnPick.Add_Click({
    $d = New-Object System.Windows.Forms.OpenFileDialog
    $d.Filter = 'PDF 파일 (*.pdf)|*.pdf'
    $d.Title = '변환할 PDF를 고르세요'
    if ($d.ShowDialog() -eq 'OK') { Set-Pdf $d.FileName }
})

$form.Add_DragEnter({
    if ($_.Data.GetDataPresent([System.Windows.Forms.DataFormats]::FileDrop)) {
        $_.Effect = [System.Windows.Forms.DragDropEffects]::Copy
    }
})
$form.Add_DragDrop({
    $files = $_.Data.GetData([System.Windows.Forms.DataFormats]::FileDrop)
    if ($files -and $files.Count -gt 0) { Set-Pdf $files[0] }
})

function Set-Busy([bool]$busy) {
    $btnPick.Enabled  = -not $busy
    $btnOut.Enabled   = -not $busy
    $btnToc.Enabled   = -not $busy
    $chkBack.Enabled  = -not $busy
    $chkSlide.Enabled = -not $busy
    $chkSplit.Enabled = -not $busy
    Update-Split
    $txtTitle.Enabled = -not $busy
    $txtSlug.Enabled  = -not $busy
    $txtUrl.Enabled   = -not $busy
    $txtPw.Enabled    = -not $busy
    $cboFmt.Enabled   = -not $busy
    $cboMode.Enabled  = -not $busy
    $btnGo.Visible    = -not $busy
    $bar.Visible      = $busy
}

# 로그 파일은 파이썬이 계속 쓰는 중이므로 공유 모드로 열어야 읽힌다
function Read-Log([string]$path) {
    if (-not (Test-Path -LiteralPath $path)) { return '' }
    try {
        $fs = [System.IO.File]::Open($path, 'Open', 'Read', 'ReadWrite')
        $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8)
        $t = $sr.ReadToEnd()
        $sr.Close(); $fs.Close()
        return $t
    } catch { return '' }
}

$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 250

$timer.Add_Tick({
    $log = Read-Log $logFile

    $m = [regex]::Matches($log, '렌더링 \[[^\]]*\]\s*(\d+)/(\d+)')
    if ($m.Count -gt 0) {
        $last = $m[$m.Count - 1]
        $done = [int]$last.Groups[1].Value
        $all  = [int]$last.Groups[2].Value
        if ($all -gt 0) {
            $bar.Value = [Math]::Min(85, 5 + [int](80 * $done / $all))
            Say "이미지를 만드는 중입니다…   $done / $all 쪽"
        }
    }
    if ($log -match '배포용 ZIP')      { $bar.Value = 95; Say '전달용 압축 파일을 만드는 중입니다…' }
    elseif ($log -match '텍스트·링크') { if ($bar.Value -lt 90) { $bar.Value = 90; Say '본문 검색 색인을 만드는 중입니다…' } }

    if ($script:proc -and $script:proc.HasExited) {
        $timer.Stop()
        $code = $script:proc.ExitCode
        $script:proc = $null
        Set-Busy $false

        if ($code -eq 0) {
            $bar.Visible = $true
            $bar.Value = 100
            $pages = ''
            if ($log -match '페이지\s*:\s*(\d+)쪽') { $pages = $Matches[1] + '쪽 · ' }
            $zip = Join-Path $outRoot ($txtSlug.Text + '.zip')
            $size = ''
            if (Test-Path -LiteralPath $zip) {
                $size = '{0:N0} MB' -f ((Get-Item -LiteralPath $zip).Length / 1MB)
            }
            Say "완성되었습니다.   $pages$size`r`n퍼블리셔에게는 결과 폴더의 ZIP 파일 하나만 보내면 됩니다."
            if ($txtPw.Text.Trim()) {
                Say "완성되었습니다 (비밀번호 잠금).   $pages$size`r`nZIP 파일과 비밀번호를 따로 전달하세요. 비밀번호는 꼭 적어 두세요."
            }
            if ($log -match '목차 정보가 없습니다') {
                Say ((($lblStatus.Text -split "`r`n")[0]) + "`r`n※ 목차를 찾지 못했습니다. «⑨ 목차 넣기»에서 넣고 다시 만들 수 있습니다.")
            }
            $btnOpen.Visible = $true
            $btnView.Visible = $true
            $btnAgain.Visible = $true
        } else {
            $bar.Visible = $false
            $tail = (Read-Log $errFile)
            if (-not $tail.Trim()) { $tail = $log }
            $tail = ($tail -split "`n" | Where-Object { $_.Trim() } | Select-Object -Last 6) -join "`r`n"
            Say '변환에 실패했습니다.' $true
            [System.Windows.Forms.MessageBox]::Show(
                "변환에 실패했습니다.`r`n`r`n$tail", '이북 만들기', 'OK', 'Error') | Out-Null
        }
    }
})

# 파이썬과 필요한 부품이 있는지 보고, 없으면 설치한다. 못 갖추면 $false
function Initialize-Py {
    # --- 최초 1회 준비 ---
    $script:py = Find-Python
    if (-not $script:py) {
        $ans = [System.Windows.Forms.MessageBox]::Show(
            "이북 변환에 필요한 프로그램(Python)이 설치되어 있지 않습니다.`r`n" +
            "지금 설치할까요?  몇 분 걸리며, 한 번만 하면 됩니다.",
            '이북 만들기', 'YesNo', 'Question')
        if ($ans -ne 'Yes') { Set-Busy $false; Say '설치를 취소했습니다.' $true; return $false }
        Say '필요한 프로그램을 설치하는 중입니다…  (몇 분 걸립니다)'
        $wg = Start-Process -FilePath 'winget' -WindowStyle Hidden -PassThru -Wait -ArgumentList @(
            'install', '--id', 'Python.Python.3.12', '-e', '--source', 'winget',
            '--accept-source-agreements', '--accept-package-agreements',
            '--scope', 'user', '--disable-interactivity')
        $script:py = Find-Python
        if (-not $script:py) {
            Set-Busy $false
            Say '설치에 실패했습니다.' $true
            [System.Windows.Forms.MessageBox]::Show(
                "Python 설치에 실패했습니다.`r`nhttps://www.python.org/downloads/ 에서 직접 설치한 뒤 다시 시도해 주세요.",
                '이북 만들기', 'OK', 'Error') | Out-Null
            return $false
        }
    }

    if (-not (Test-Libs)) {
        Say '변환에 필요한 부품을 내려받는 중입니다…  (최초 1회, 1분쯤)'
        $null = Invoke-Py -Arguments @('-m', 'pip', 'install', '--quiet',
                                       '--disable-pip-version-check', 'pymupdf', 'pillow')
        if (-not (Test-Libs)) {
            Set-Busy $false
            Say '준비에 실패했습니다.' $true
            [System.Windows.Forms.MessageBox]::Show(
                "변환에 필요한 라이브러리를 설치하지 못했습니다.`r`n인터넷 연결을 확인한 뒤 다시 시도해 주세요.",
                '이북 만들기', 'OK', 'Error') | Out-Null
            return $false
        }
    }
    return $true
}

<#
  목차 창.  비워 두면 PDF의 북마크나 목차 페이지 글자로 자동 생성된다.
  글자를 윤곽선으로 바꾼 PDF는 그게 안 되므로, 그림에서 읽어 와 사람이 확인한다.
#>
$script:tocText = ''
function Set-Toc([string]$text) {
    $script:tocText = $text.Trim()
    $n = @($script:tocText -split "`n" | Where-Object { $_ -match '^\s*\d' }).Count
    $btnToc.Text = if ($n) { "⑨ 목차 $n`개 넣음 ✓" } else { '⑨ 목차 넣기 (선택)' }
}

function Read-Toc([string]$pages) {
    $tmp = [IO.Path]::GetTempFileName()
    try {
        $a = @("`"$pyScript`"", "`"$($script:pdfPath)`"", '-o', "`"$tmp`"", "--read-toc=$pages") + (Get-PageArgs)
        $code = Invoke-Py -Arguments $a
        if ($code -ne 0) { return $null }
        return [IO.File]::ReadAllText($tmp, [Text.Encoding]::UTF8)
    } finally { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
}

# 쪽 순서를 바꾸는 선택들. 목차를 읽을 때와 만들 때가 같아야 쪽번호가 맞는다
function Get-PageArgs {
    $a = @()
    if ($chkBack.Checked) { $a += '--back-first' }
    if ($chkSplit.Checked -and $cboCols.SelectedIndex -eq 0) {
        $a += '--split-spreads'
    } elseif ($chkSplit.Checked) {
        $a += @('--split', "$($cboCols.SelectedIndex + 1)")
        $ord = $txtOrder.Text.Trim()
        if ($ord) { $a += @('--split-order', "`"$ord`"") }
    }
    return $a
}

function New-TocForm {
    $f = New-Object System.Windows.Forms.Form
    $f.Text = '목차 넣기'
    $f.ClientSize = New-Object System.Drawing.Size(620, 640)
    $f.StartPosition = 'CenterParent'
    $f.FormBorderStyle = 'FixedDialog'
    $f.MaximizeBox = $false; $f.MinimizeBox = $false
    $f.BackColor = [System.Drawing.Color]::White
    $f.Font = $form.Font

    $l1 = New-Object System.Windows.Forms.Label
    $l1.Text = "① 아래 버튼을 누르면 목차를 읽어 옵니다.   ② 틀린 글자만 고칩니다.`r`n③ «이 목차로 하기»를 누르면 끝입니다."
    $l1.Font = $fontHint; $l1.ForeColor = $gray
    $l1.SetBounds(20, 14, 580, 40)

    $b1 = New-Object System.Windows.Forms.Button
    $b1.Name = 'read'; $b1.Text = 'PDF에서 자동으로 읽기'
    $b1.SetBounds(20, 60, 220, 36)
    $l2 = New-Object System.Windows.Forms.Label
    $l2.Text = '못 찾을 때만: 목차가 있는 쪽'
    $l2.Font = $fontHint; $l2.ForeColor = $gray; $l2.TextAlign = 'MiddleRight'
    $l2.SetBounds(256, 60, 200, 36)
    $p = New-Object System.Windows.Forms.TextBox
    $p.Name = 'pages'; $p.SetBounds(464, 64, 136, 30)

    $t = New-Object System.Windows.Forms.TextBox
    $t.Name = 'text'; $t.Multiline = $true; $t.ScrollBars = 'Both'; $t.WordWrap = $false
    $t.AcceptsReturn = $true
    $t.Font = New-Object System.Drawing.Font('맑은 고딕', 10)
    $t.SetBounds(20, 108, 580, 420)
    $t.Text = $script:tocText -replace "`r?`n", "`r`n"

    # 칸이 비어 있을 때만 보이는 예시. 글자를 적거나 읽어 오면 사라진다
    $eg = New-Object System.Windows.Forms.Label
    $eg.Name = 'example'; $eg.ForeColor = $gray; $eg.BackColor = [System.Drawing.Color]::White
    $eg.Cursor = 'IBeam'
    $eg.SetBounds(6, 6, 540, 380)
    $eg.Text = @'
직접 적을 때는 이렇게 쓰면 됩니다.


      3  인사말
      5  올해의 주요 소식
    12  직원 인터뷰
    20  행사 안내


앞의 숫자는 그 글이 시작하는 쪽입니다.  (이북 아래쪽에 나오는 쪽번호)
숫자를 쓰고 한 칸 띄운 뒤 제목을 적고, 줄을 바꿔 다음 것을 적습니다.

목차가 필요 없으면 비워 두고 닫아도 이북은 만들어집니다.
'@
    $eg.Visible = -not $t.Text
    $eg.Add_Click({ $this.Parent.Focus() })
    $t.Controls.Add($eg)
    $t.Add_TextChanged({ $this.Controls['example'].Visible = -not $this.Text })

    $m = New-Object System.Windows.Forms.Label
    $m.Name = 'msg'; $m.Font = $fontHint; $m.ForeColor = $gray
    $m.SetBounds(20, 534, 580, 42)

    $ok = New-Object System.Windows.Forms.Button
    $ok.Name = 'ok'; $ok.Text = '이 목차로 하기'; $ok.DialogResult = 'OK'
    $ok.SetBounds(320, 586, 170, 38)
    $no = New-Object System.Windows.Forms.Button
    $no.Name = 'no'; $no.Text = '취소'; $no.DialogResult = 'Cancel'
    $no.SetBounds(500, 586, 100, 38)
    $f.Controls.AddRange(@($l1, $b1, $l2, $p, $t, $m, $ok, $no))
    $f.CancelButton = $no

    $b1.Add_Click({
        $f = $this.FindForm(); $c = $f.Controls
        if ($c['text'].Text.Trim()) {
            $ans = [System.Windows.Forms.MessageBox]::Show('지금 적힌 목차를 지우고 새로 읽을까요?',
                '목차 넣기', 'YesNo', 'Question')
            if ($ans -ne 'Yes') { return }
        }
        foreach ($n in 'read', 'pages', 'text', 'ok', 'no') { $c[$n].Enabled = $false }
        $script:tocBusy = $true
        $c['msg'].Text = '목차를 읽는 중입니다…  (10초쯤)'
        $f.Refresh()
        try { $got = Read-Toc ($c['pages'].Text -replace '[^\d,~–-]', '') } catch { $got = $null }
        $script:tocBusy = $false
        foreach ($n in 'read', 'pages', 'text', 'ok', 'no') { $c[$n].Enabled = $true }
        if ($got) {
            $c['text'].Text = $got -replace "`r?`n", "`r`n"
            $n = @($got -split "`n" | Where-Object { $_ -match '^\d' }).Count
            $c['msg'].Text = "$n`개를 읽었습니다.  틀린 글자가 있을 수 있으니 꼭 훑어보고 고쳐 주세요. (예: AI → 시)`r`n숫자 없는 줄은 묶음 제목입니다. 필요 없으면 지워도 됩니다."
        } elseif ($null -eq $got) {
            $c['msg'].Text = "이 PDF에서는 글자를 읽지 못했습니다.`r`n위 예시처럼 직접 적거나, 비워 두고 닫아도 됩니다."
        } else {
            $c['msg'].Text = "목차를 찾지 못했습니다.  목차 페이지가 있으면 오른쪽 위 칸에 쪽을 적고 다시 눌러 보세요.  예) 4-5`r`n목차 페이지가 없는 책이면 위 예시처럼 직접 적거나, 비워 두고 닫아도 됩니다."
        }
    })
    # 읽는 도중에 닫으면 사라진 창에 결과를 쓰려다 오류가 난다
    $f.Add_FormClosing({ if ($script:tocBusy) { $_.Cancel = $true } })
    return $f
}

$btnToc.Add_Click({
    if (-not $script:pdfPath) {
        [System.Windows.Forms.MessageBox]::Show('먼저 변환할 PDF를 고르세요.', '이북 만들기', 'OK', 'Information') | Out-Null
        return
    }
    Set-Busy $true
    $ready = Initialize-Py
    if (-not $ready) { return }
    Set-Busy $false
    Say ''
    $f = New-TocForm
    # 처음 열 때는 누르지 않아도 바로 읽는다
    if (-not $script:tocText) { $f.Add_Shown({ $this.Controls['read'].PerformClick() }) }
    if ($f.ShowDialog($form) -eq 'OK') { Set-Toc $f.Controls['text'].Text }
    $f.Dispose()
})

$btnGo.Add_Click({
    if (-not $script:pdfPath) {
        [System.Windows.Forms.MessageBox]::Show('먼저 변환할 PDF를 고르세요.', '이북 만들기', 'OK', 'Information') | Out-Null
        return
    }
    $title = $txtTitle.Text.Trim()
    if (-not $title) { $title = [IO.Path]::GetFileNameWithoutExtension($script:pdfPath) }

    $slug = ($txtSlug.Text.Trim() -replace '[^A-Za-z0-9._-]', '-').Trim('-')
    if (-not $slug) { $slug = New-Slug $script:pdfPath }
    if ($slug -ne $txtSlug.Text.Trim()) { $txtSlug.Text = $slug }

    $url = $txtUrl.Text.Trim()
    if ($url -and $url -notmatch '^[a-zA-Z][a-zA-Z0-9+.-]*://') { $url = "https://$url" }
    if ($url -and $url -notmatch '^https?://[^\s"/]+\.[^\s"]+$') {
        [System.Windows.Forms.MessageBox]::Show(
            "올릴 주소를 확인해 주세요.`r`n예) https://도메인/ebook/vol1/`r`n`r`n아직 모르면 비워 두어도 됩니다.",
            '이북 만들기', 'OK', 'Information') | Out-Null
        return
    }
    $txtUrl.Text = $url

    $pw = $txtPw.Text.Trim()
    if ($pw -and $pw.Length -lt 4) {
        [System.Windows.Forms.MessageBox]::Show(
            "비밀번호는 4자 이상으로 적어 주세요.`r`n잠그지 않으려면 비워 두면 됩니다.",
            '이북 만들기', 'OK', 'Information') | Out-Null
        return
    }

    $script:outDir = Join-Path $outRoot $slug
    if ((Test-Path -LiteralPath $script:outDir) -and
        (Get-ChildItem -LiteralPath $script:outDir -Force -ErrorAction SilentlyContinue)) {
        $ans = [System.Windows.Forms.MessageBox]::Show(
            "'$slug' 이름의 이북이 이미 있습니다.`r`n덮어쓸까요?",
            '이북 만들기', 'YesNo', 'Warning')
        if ($ans -ne 'Yes') { return }
    }

    $btnOpen.Visible = $false; $btnView.Visible = $false; $btnAgain.Visible = $false
    Set-Busy $true
    $bar.Value = 3
    Say 'PDF를 읽는 중입니다…'

    if (-not (Initialize-Py)) { return }

    # --- 변환 시작 ---
    Remove-Item $logFile, $errFile -Force -ErrorAction SilentlyContinue
    Say '이미지를 만드는 중입니다…'
    $fmt = @('auto', 'png', 'jpg', 'webp')[$cboFmt.SelectedIndex]
    $pyArgs = @('-u', "`"$pyScript`"", "`"$($script:pdfPath)`"", '-o', "`"$($script:outDir)`"",
                '--title', "`"$title`"", '--format', $fmt, '--clean', '--zip',
                '--mode', @('high', 'medium', 'light')[$cboMode.SelectedIndex])
    if ($url) { $pyArgs += @('--deploy-url', "`"$url`"") }
    if ($chkSlide.Checked) { $pyArgs += @('--view', 'slide') }
    $pyArgs += Get-PageArgs
    if ($script:tocText) {
        $tocFile = Join-Path $env:TEMP 'pdf2ebook-toc.txt'
        [IO.File]::WriteAllText($tocFile, $script:tocText, (New-Object Text.UTF8Encoding($false)))
        $pyArgs += @('--toc-text', "`"$tocFile`"")
    }
    # 비밀번호는 명령줄에 적으면 다른 프로그램에 보이므로 환경변수로 넘기고 바로 지운다
    if ($pw) { $pyArgs += '--lock'; $env:EBOOK_PASSWORD = $pw }
    # -u : 진행 상황이 버퍼에 갇히지 않고 바로 나오도록 (막대가 멈춰 보이지 않게)
    $script:proc = Start-Process -FilePath $script:py -WindowStyle Hidden -PassThru `
        -RedirectStandardOutput $logFile -RedirectStandardError $errFile `
        -ArgumentList $pyArgs
    Remove-Item Env:EBOOK_PASSWORD -ErrorAction SilentlyContinue
    $null = $script:proc.Handle     # ★ 아래 주석 참고. 없으면 성공해도 ExitCode가 비어 실패로 보인다
    $timer.Start()
})

$btnOpen.Add_Click({
    if ($script:outDir) { Start-Process explorer.exe $outRoot }
})

$btnView.Add_Click({
    if (-not $script:outDir) { return }
    if ($script:srv -and -not $script:srv.HasExited) {
        Start-Process 'http://localhost:8765/'
        return
    }
    # 이북은 웹 서버로 열어야 한다 (파일을 그냥 더블클릭하면 동작하지 않는다)
    #
    # --bind 127.0.0.1 을 반드시 붙일 것. 이게 없으면 파이썬이 모든 네트워크
    # 카드에 열어 버려서, 같은 사무실 와이파이에 있는 사람이 IP만 알면
    # 아직 공개하지 않은 원고를 그대로 들여다볼 수 있다.
    $script:srv = Start-Process -FilePath $script:py -WindowStyle Hidden -PassThru `
        -ArgumentList @('-m', 'http.server', '8765', '--bind', '127.0.0.1',
                        '--directory', "`"$($script:outDir)`"")
    Start-Sleep -Milliseconds 700
    Start-Process 'http://localhost:8765/'
    Say '미리 보기 창을 열었습니다.  이 창을 닫으면 미리 보기도 함께 꺼집니다.'
})

$btnAgain.Add_Click({
    $script:pdfPath = $null
    $txtPdf.Text = '아직 고르지 않았습니다'
    $txtPdf.ForeColor = $gray
    $txtTitle.Text = ''
    $txtSlug.Text = ''
    $txtUrl.Text = ''
    $txtPw.Text = ''
    Set-Toc ''
    $chkBack.Checked = $false
    $chkSlide.Checked = $false
    $chkSplit.Checked = $false
    $cboCols.SelectedIndex = 0
    $txtOrder.Text = ''
    $bar.Visible = $false
    $bar.Value = 0
    $btnGo.Visible = $true
    $btnOpen.Visible = $false; $btnView.Visible = $false; $btnAgain.Visible = $false
    Say ''
})

$form.Add_FormClosing({
    if ($script:srv -and -not $script:srv.HasExited) {
        try { $script:srv.Kill() } catch {}
    }
    if ($script:proc -and -not $script:proc.HasExited) {
        $ans = [System.Windows.Forms.MessageBox]::Show(
            "변환이 아직 끝나지 않았습니다.`r`n정말 닫을까요?", '이북 만들기', 'YesNo', 'Warning')
        if ($ans -ne 'Yes') { $_.Cancel = $true; return }
        try { $script:proc.Kill() } catch {}
    }
})

# 명령줄로 PDF를 넘겨받았으면 (파일을 아이콘에 끌어다 놓은 경우) 바로 채운다
if ($args.Count -gt 0 -and $args[0]) { Set-Pdf $args[0] }

<#
  검은 명령창을 숨기고 띄우면(WindowStyle Hidden) 그 '숨김' 상태를 프로세스가
  처음 만드는 창까지 물려받는다. 그대로 두면 창이 아예 안 뜨고 프로세스만
  남는다. 메시지 루프가 돌기 시작한 직후에 한 번 명시적으로 보여 준다.
#>
Add-Type -Namespace Win32 -Name Ui -MemberDefinition @'
[DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
[DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
'@

$show = New-Object System.Windows.Forms.Timer
$show.Interval = 60
$show.Add_Tick({
    $show.Stop()
    [void][Win32.Ui]::ShowWindow($form.Handle, 5)          # SW_SHOW
    [void][Win32.Ui]::SetForegroundWindow($form.Handle)
    $form.ActiveControl = $btnPick
})
$show.Start()

# 화면이 낮은 노트북에서는 창이 잘리지 않도록 높이를 맞추고 스크롤을 켠다
$wa = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
if ($form.Height -gt $wa.Height) {
    $form.AutoScroll = $true
    $form.Size = New-Object System.Drawing.Size(($form.Width + 20), $wa.Height)
}

[void]$form.ShowDialog()
