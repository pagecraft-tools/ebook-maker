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
$form.ClientSize      = New-Object System.Drawing.Size(660, 690)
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

<#
  화면은 [제목] [탭 다섯 개] [탭 내용] [이북 만들기] 순서다.

  평소에는 첫 탭만 쓰면 되고, 가끔 쓰는 선택은 나머지 탭에 나눠 둔다. 다른 탭에서 켠
  것이 안 보인 채 넘어가지 않도록, 켜 둔 설정을 «이북 만들기» 위에 한 줄로 적는다(Update-Summary).

  $pane 은 지금 채우는 자리다. 새 칸을 넣을 때는 $pane = $tabs[번호].Pane 으로 바꾸고 넣는다.
#>
$pane = $form

function Add-Ctl($c, $x, $y, $w, $h) {
    $c.SetBounds($x, $y, $w, $h)
    $pane.Controls.Add($c)
}

function New-Label($text, $x, $y, $w, $h, $font, $color) {
    $l = New-Object System.Windows.Forms.Label
    $l.Text = $text; $l.AutoSize = $false
    $l.Location = New-Object System.Drawing.Point($x, $y)
    $l.Size = New-Object System.Drawing.Size($w, $h)
    if ($font)  { $l.Font = $font }
    if ($color) { $l.ForeColor = $color }
    $pane.Controls.Add($l)
    return $l
}

$null = New-Label 'PDF → 웹 이북 만들기' 32 18 500 40 $fontTitle $null

# 여러 권을 묶는 일이라 탭에 넣지 않고 따로 창을 연다 (shelf-gui.ps1)
$btnShelf = New-Object System.Windows.Forms.Button
$btnShelf.Text = '책장 만들기'
Add-Ctl $btnShelf 500 20 128 36
$btnShelf.Add_Click({
    $f = New-ShelfForm
    [void]$f.ShowDialog($form)
    $f.Dispose()
})

# --- 탭 ---
$tabs = @(foreach ($name in '기본', '보기·화질', '꾸미기', '소리', '공유·보안') {
    $i = [array]::IndexOf(@('기본', '보기·화질', '꾸미기', '소리', '공유·보안'), $name)
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $name; $b.Tag = $i
    $b.FlatStyle = 'Flat'; $b.FlatAppearance.BorderSize = 0
    $b.BackColor = [System.Drawing.Color]::White
    Add-Ctl $b (32 + 119 * $i) 66 119 38
    $line = New-Object System.Windows.Forms.Panel
    Add-Ctl $line (32 + 119 * $i) 104 119 3
    $box = New-Object System.Windows.Forms.Panel
    $box.Visible = $false
    Add-Ctl $box 0 118 660 330
    [pscustomobject]@{ Button = $b; Line = $line; Pane = $box }
})

function Show-Tab([int]$index) {
    for ($i = 0; $i -lt $tabs.Count; $i++) {
        $on = $i -eq $index
        $tabs[$i].Pane.Visible = $on
        $tabs[$i].Button.Font = if ($on) { $fontStep } else { $form.Font }
        $tabs[$i].Button.ForeColor = if ($on) { $accent } else { $gray }
        $tabs[$i].Line.BackColor = if ($on) { $accent } else { [System.Drawing.Color]::FromArgb(226, 229, 234) }
    }
}
foreach ($tab in $tabs) { $tab.Button.Add_Click({ Show-Tab $this.Tag }) }

# --- 아래쪽: 어느 탭에서나 보인다 ---
$lblSet = New-Label '' 32 462 410 40 $fontHint $gray
$lblSet.TextAlign = 'MiddleLeft'
$lblSet.AutoEllipsis = $true

# 지금 폴더는 마우스를 올리면 말풍선으로 보이고, 고른 폴더는 settings.json에
# 저장되어 다음에 켤 때도 그대로 유지된다.
$btnOut = New-Object System.Windows.Forms.Button
$btnOut.Text = '결과 폴더 지정하기'
Add-Ctl $btnOut 452 464 176 36

$tipOut = New-Object System.Windows.Forms.ToolTip
$tipOut.InitialDelay = 300
$tipOut.AutoPopDelay = 30000
$tipOut.SetToolTip($btnOut, "지금 결과 폴더:`r`n$outRoot")

# 탐색기 모양의 폴더 선택 창. 고른 경로들을 돌려주고, 취소하면 빈 목록.
# FolderBrowserDialog 는 PowerShell 5.1에서 작은 옛날 창으로만 떠서 윈도우 기능을 직접 부른다.
function Select-Folders([string]$title, [string]$start, [bool]$many = $false, $owner = $form) {
    try {
        if (-not ('Shell.FolderPicker' -as [type])) {
            Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
namespace Shell {
    [ComImport, Guid("43826d1e-e718-42ee-bc55-a1e261c37bfe"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IShellItem {
        void BindToHandler(IntPtr pbc, ref Guid bhid, ref Guid riid, out IntPtr ppv);
        void GetParent(out IShellItem ppsi);
        void GetDisplayName(uint sigdn, [MarshalAs(UnmanagedType.LPWStr)] out string name);
    }
    // 순서가 곧 규약이다. 안 쓰는 것도 빼거나 옮기면 안 된다.
    [ComImport, Guid("d57c7288-d4ad-4768-be02-9d969532d960"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IFileOpenDialog {
        [PreserveSig] int Show(IntPtr owner);
        void SetFileTypes(uint count, IntPtr types);
        void SetFileTypeIndex(uint index);
        void GetFileTypeIndex(out uint index);
        void Advise(IntPtr events, out uint cookie);
        void Unadvise(uint cookie);
        void SetOptions(uint options);
        void GetOptions(out uint options);
        void SetDefaultFolder(IShellItem item);
        void SetFolder(IShellItem item);
        void GetFolder(out IShellItem item);
        void GetCurrentSelection(out IShellItem item);
        void SetFileName([MarshalAs(UnmanagedType.LPWStr)] string name);
        void GetFileName([MarshalAs(UnmanagedType.LPWStr)] out string name);
        void SetTitle([MarshalAs(UnmanagedType.LPWStr)] string title);
        void SetOkButtonLabel([MarshalAs(UnmanagedType.LPWStr)] string text);
        void SetFileNameLabel([MarshalAs(UnmanagedType.LPWStr)] string text);
        void GetResult(out IShellItem item);
        void AddPlace(IShellItem item, int where);
        void SetDefaultExtension([MarshalAs(UnmanagedType.LPWStr)] string ext);
        void Close(int hr);
        void SetClientGuid(ref Guid guid);
        void ClearClientData();
        void SetFilter(IntPtr filter);
        void GetResults(out IShellItemArray items);
    }
    [ComImport, Guid("b63ea76d-1f85-456f-a19c-48159efa858b"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IShellItemArray {
        void BindToHandler(IntPtr pbc, ref Guid bhid, ref Guid riid, out IntPtr ppv);
        void GetPropertyStore(int flags, ref Guid riid, out IntPtr ppv);
        void GetPropertyDescriptionList(IntPtr key, ref Guid riid, out IntPtr ppv);
        void GetAttributes(int flags, uint mask, out uint attribs);
        void GetCount(out uint count);
        void GetItemAt(uint index, out IShellItem item);
    }
    public static class FolderPicker {
        [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
        static extern int SHCreateItemFromParsingName(string path, IntPtr pbc, ref Guid riid, out IShellItem item);

        public static string[] Pick(IntPtr owner, string title, string start, bool many) {
            var dlg = (IFileOpenDialog)Activator.CreateInstance(
                Type.GetTypeFromCLSID(new Guid("DC1C5A9C-E88A-4dde-A5A1-60F82A20AEF7")));
            try {
                uint opt;
                dlg.GetOptions(out opt);
                dlg.SetOptions(opt | 0x20 | 0x40 | (many ? 0x200u : 0u));   // 폴더만, 실제 경로가 있는 것만
                dlg.SetTitle(title);
                IShellItem item;
                var iid = typeof(IShellItem).GUID;
                if (!String.IsNullOrEmpty(start) && SHCreateItemFromParsingName(start, IntPtr.Zero, ref iid, out item) == 0)
                    dlg.SetFolder(item);
                int hr = dlg.Show(owner);
                if (hr == unchecked((int)0x800704C7)) return new string[0];     // 취소
                Marshal.ThrowExceptionForHR(hr);
                IShellItemArray items;
                uint n;
                dlg.GetResults(out items);
                items.GetCount(out n);
                var paths = new string[n];
                for (uint i = 0; i < n; i++) {
                    items.GetItemAt(i, out item);
                    item.GetDisplayName(0x80058000, out paths[i]);
                }
                return paths;
            } finally { Marshal.FinalReleaseComObject(dlg); }
        }
    }
}
'@
        }
        $from = ''
        if (Test-Path -LiteralPath $start) { $from = (Get-Item -LiteralPath $start -Force).FullName }
        return [Shell.FolderPicker]::Pick($owner.Handle, $title, $from, $many)
    } catch {
        # 새 창을 못 여는 PC에서는 옛날 창이라도 띄운다
        $d = New-Object System.Windows.Forms.FolderBrowserDialog
        $d.Description = $title
        if (Test-Path -LiteralPath $start) { $d.SelectedPath = $start }
        if ($d.ShowDialog($owner) -eq 'OK') { return $d.SelectedPath }
    }
}

$btnOut.Add_Click({
    $picked = @(Select-Folders '완성된 이북(ZIP·폴더)을 저장할 폴더를 고르세요' $outRoot)[0]
    if ($picked) {
        $script:outRoot = $picked
        if (-not (Test-Path -LiteralPath $script:outRoot)) {
            New-Item -ItemType Directory -Path $script:outRoot -Force | Out-Null
        }
        Save-OutRoot $root $script:outRoot
        $tipOut.SetToolTip($btnOut, "지금 결과 폴더:`r`n$($script:outRoot)")
        Say "결과 폴더를 지정했습니다. 다음에 켤 때도 유지됩니다.`r`n$($script:outRoot)"
    }
})

# ================================================================ 탭 1. 기본
$pane = $tabs[0].Pane

$null = New-Label '변환할 PDF 파일' 32 8 300 24 $fontStep $null
$txtPdf = New-Object System.Windows.Forms.TextBox
$txtPdf.ReadOnly = $true
$txtPdf.BackColor = [System.Drawing.Color]::FromArgb(246, 247, 249)
$txtPdf.Text = '아직 고르지 않았습니다'
$txtPdf.ForeColor = $gray
$txtPdf.TabStop = $false        # 첫 포커스가 여기 잡히면 안내문이 선택된 채로 뜬다
Add-Ctl $txtPdf 32 36 450 32
$btnPick = New-Object System.Windows.Forms.Button
$btnPick.Text = '찾아보기'
Add-Ctl $btnPick 492 34 136 36
$null = New-Label '이 창 위로 PDF 파일을 끌어다 놓아도 됩니다.' 34 74 560 22 $fontHint $gray

$null = New-Label '이북 제목' 32 116 300 24 $fontStep $null
$txtTitle = New-Object System.Windows.Forms.TextBox
Add-Ctl $txtTitle 32 144 596 32
$null = New-Label '이북 위쪽과 브라우저 탭에 표시됩니다.  예) ○○소식지 8월호' 34 180 560 22 $fontHint $gray

$null = New-Label '폴더 이름' 32 222 300 24 $fontStep $null
$txtSlug = New-Object System.Windows.Forms.TextBox
Add-Ctl $txtSlug 32 250 596 32
$null = New-Label '영문·숫자만.  인터넷 주소에 그대로 쓰입니다.  예) fruit-2608' 34 286 560 22 $fontHint $gray

# =========================================================== 탭 2. 보기·화질
$pane = $tabs[1].Pane

# WebP는 용량이 확실히 작지만, 서버가 .webp를 모르는 확장자로 보면 이미지 요청을
# 통째로 404로 막아 버린다(윈도우 IIS 기본 설정이 그렇다). 그러면 뷰어는 멀쩡히
# 뜨는데 쪽 그림만 전부 엑스박스가 된다. 남의 서버에 올릴 이북은 PNG나 JPG.
$null = New-Label '이미지 형식' 32 10 200 26 $fontStep $null
$cboFmt = New-Object System.Windows.Forms.ComboBox
$cboFmt.DropDownStyle = 'DropDownList'
$null = $cboFmt.Items.AddRange(@(
    '자동  —  지면을 보고 PNG/JPG 중 고름 (권장)',
    'PNG  —  글자가 가장 선명 (무손실)',
    'JPG  —  사진 많은 사보에서 작음',
    'WebP  —  가장 작지만 서버 설정 필요'))
$cboFmt.SelectedIndex = 0
Add-Ctl $cboFmt 240 8 388 30

# 한 줄에 들어가는 길이로 자를 것. 폭을 넘기면 두 번째 줄이 잘려 안 보인다.
# (맑은 고딕 9pt 기준 576px = 한글 약 40자)
$null = New-Label '자동으로 두면 지면을 보고 알아서 고릅니다.  WebP는 내가 관리하는 서버일 때만.' 34 42 594 20 $fontHint $gray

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

# 서버 용량이 부담스러운 곳이 있어 상황에 따라 고른다. (72쪽 소식지 기준 실측)
$null = New-Label '화질' 32 78 200 26 $fontStep $null
$cboMode = New-Object System.Windows.Forms.ComboBox
$cboMode.DropDownStyle = 'DropDownList'
$null = $cboMode.Items.AddRange(@(
    '고화질  —  가장 선명 (용량 가장 큼)',
    '중간 화질  —  고화질의 약 1/3 용량',
    '가벼움  —  예전 이북과 비슷한 용량'))
$cboMode.SelectedIndex = 0
Add-Ctl $cboMode 240 76 388 30
$null = New-Label '서버 용량이 부담된다는 곳이면 중간 화질이나 가벼움으로 바꾸세요.' 34 110 594 20 $fontHint $gray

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

# 아래 선택들은 책마다 다르므로 '다른 PDF 변환'을 누르면 꺼진다.
$null = New-Label '넘기는 방식' 32 146 200 26 $fontStep $null

# 가로로 넓은 PDF는 두 쪽을 펼치면 작아진다.
$chkSlide = New-Object System.Windows.Forms.CheckBox
$chkSlide.Text = '한 쪽씩 슬라이드로 넘기기 (가로형)'
$chkSlide.Font = $fontHint
Add-Ctl $chkSlide 240 146 388 26

# 인쇄용 표지를 낱장으로 나눈 PDF는 뒤표지가 첫 장으로 온다.
$chkBack = New-Object System.Windows.Forms.CheckBox
$chkBack.Text = '첫 장이 뒤표지예요 (맨 뒤로 보내기)'
$chkBack.Font = $fontHint
Add-Ctl $chkBack 240 174 388 26

$tipBack = New-Object System.Windows.Forms.ToolTip
$tipBack.InitialDelay = 300
$tipBack.AutoPopDelay = 30000
$tipBack.SetToolTip($chkBack, @'
PDF를 열었을 때 1쪽이 뒤표지, 2쪽이 앞표지이면 켜세요.
1쪽을 맨 뒤로 보내서 앞표지부터 시작하게 합니다.
PDF 원본은 바뀌지 않습니다.
'@)
$tipBack.SetToolTip($chkSlide, @'
가로로 넓은 PDF라서 두 쪽을 펼치면 작게 보일 때 켜세요.
PC와 휴대폰 모두 한 쪽씩, 옆으로 미는 슬라이드로 넘어갑니다.
끄면 지금까지처럼 책장을 넘기는 펼침 보기입니다.
'@)

# 한 장을 여러 쪽으로 나누기 (양면 원고 · 리플렛)
$chkSplit = New-Object System.Windows.Forms.CheckBox
$chkSplit.Text = '한 장을 나누기'
$chkSplit.Font = $fontStep
Add-Ctl $chkSplit 34 216 200 26

# 칸 수는 "PDF 한 장이 몇 칸이냐 → 결과가 몇 면이냐"로 읽히게 적는다.
# '2등분'만 써 두면 무엇을 등분한다는 뜻인지 알아보기 어렵다.
$cboCols = New-Object System.Windows.Forms.ComboBox
$cboCols.DropDownStyle = 'DropDownList'
$null = $cboCols.Items.AddRange(@(
    '양면 원고  →  한 쪽씩 (낱장은 그대로)',
    '한 장에 2칸  →  4면 리플렛',
    '한 장에 3칸  →  6면 리플렛',
    '한 장에 4칸  →  8면 리플렛'))
$cboCols.SelectedIndex = 0
$cboCols.Enabled = $false
Add-Ctl $cboCols 240 214 388 30
$null = New-Label '두 쪽이 한 장에 붙은 양면 원고나 리플렛일 때 켜세요. 재단여백은 알아서 떼어냅니다.' 34 248 594 20 $fontHint $gray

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

$null = New-Label '리플렛 쪽 순서' 34 280 200 24 $fontHint $gray
$txtOrder = New-Object System.Windows.Forms.TextBox
$txtOrder.Enabled = $false
Add-Ctl $txtOrder 240 276 388 30
$null = New-Label '비우면 자른 그대로.  왼쪽 칸부터 그 칸이 몇 쪽인지:  6,7,8,1,2,3,4,5' 240 308 388 20 $fontHint $gray

# 쪽 순서는 리플렛에서만 쓴다 (목록의 첫 칸이 양면 원고)
function Update-Split {
    $cboCols.Enabled  = $chkSplit.Enabled -and $chkSplit.Checked
    $txtOrder.Enabled = $cboCols.Enabled -and $cboCols.SelectedIndex -gt 0
}

# ============================================================== 탭 3. 꾸미기
$pane = $tabs[2].Pane

# 고객사마다 다르므로 '다른 PDF 변환'을 누르면 비운다. 앞 고객사 로고가 따라가면 안 된다.
$null = New-Label '시작 로고 (선택)' 32 10 200 26 $fontStep $null
$txtLogo = New-Object System.Windows.Forms.TextBox
$txtLogo.ReadOnly = $true
$txtLogo.TabStop = $false
$txtLogo.BackColor = [System.Drawing.Color]::FromArgb(246, 247, 249)
Add-Ctl $txtLogo 240 10 220 30
$btnLogo = New-Object System.Windows.Forms.Button
$btnLogo.Text = '고르기'
Add-Ctl $btnLogo 468 8 84 34
$btnNoLogo = New-Object System.Windows.Forms.Button
$btnNoLogo.Text = '빼기'
Add-Ctl $btnNoLogo 558 8 70 34
$null = New-Label "이북을 열면 로고가 2초쯤 보인 뒤 책이 나옵니다. 누르면 바로 넘어갑니다.`r`nSVG·PNG·JPG를 고르세요. SVG나 배경이 투명한 PNG가 가장 깔끔합니다." 34 50 594 40 $fontHint $gray

$null = New-Label '목차 (선택)' 32 116 200 26 $fontStep $null
$btnToc = New-Object System.Windows.Forms.Button
Add-Ctl $btnToc 240 112 388 36
$null = New-Label '비워 두면 PDF에서 자동으로 찾습니다. 못 찾거나 틀릴 때 직접 넣으세요.' 34 156 594 20 $fontHint $gray

$null = New-Label '링크·영상 (선택)' 32 202 200 26 $fontStep $null
$btnHot = New-Object System.Windows.Forms.Button
Add-Ctl $btnHot 240 198 388 36
$null = New-Label "쪽 위에 네모를 그려 홈페이지 링크나 유튜브·MP4 영상을 넣습니다.`r`nPDF에 원래 있던 링크는 저절로 들어갑니다." 34 242 594 36 $fontHint $gray

# ================================================================ 탭 4. 소리
$pane = $tabs[3].Pane

$null = New-Label '배경음악 (선택)' 32 10 200 26 $fontStep $null
$txtBgm = New-Object System.Windows.Forms.TextBox
$txtBgm.ReadOnly = $true; $txtBgm.TabStop = $false
$txtBgm.BackColor = [System.Drawing.Color]::FromArgb(246, 247, 249)
Add-Ctl $txtBgm 240 10 220 30
$btnBgm = New-Object System.Windows.Forms.Button
$btnBgm.Text = '고르기'
Add-Ctl $btnBgm 468 8 84 34
$btnNoBgm = New-Object System.Windows.Forms.Button
$btnNoBgm.Text = '빼기'
Add-Ctl $btnNoBgm 558 8 70 34
$null = New-Label "MP3·M4A·WAV.  책을 처음 누르면 시작해 되풀이됩니다.  사용 허락을 받은 음악만 쓰세요." 34 48 594 20 $fontHint $gray

$null = New-Label '읽어주기 (선택)' 32 92 200 26 $fontStep $null
$cboRead = New-Object System.Windows.Forms.ComboBox
$cboRead.DropDownStyle = 'DropDownList'
$null = $cboRead.Items.AddRange(@('넣지 않기', '기기 음성으로 본문 읽기', '녹음한 파일로 읽기'))
$cboRead.SelectedIndex = 0
Add-Ctl $cboRead 240 90 388 30
$txtRead = New-Object System.Windows.Forms.TextBox
$txtRead.ReadOnly = $true; $txtRead.TabStop = $false
$txtRead.BackColor = [System.Drawing.Color]::FromArgb(246, 247, 249)
Add-Ctl $txtRead 240 130 296 30
$btnRead = New-Object System.Windows.Forms.Button
$btnRead.Text = '폴더 고르기'
Add-Ctl $btnRead 544 128 84 34
$btnRead.Font = $fontHint
$lblRead = New-Label '' 34 168 594 40 $fontHint $gray

$null = New-Label '넘김 소리 (선택)' 32 226 200 26 $fontStep $null
$chkFlip = New-Object System.Windows.Forms.CheckBox
$chkFlip.Text = '책장을 넘길 때 종이 소리 내기'
Add-Ctl $chkFlip 240 224 388 30

$null = New-Label '넣은 소리는 보는 사람이 이북 위쪽 스피커 버튼에서 각각 끌 수 있습니다.' 34 280 594 20 $fontHint $gray

# =========================================================== 탭 5. 공유·보안
$pane = $tabs[4].Pane

# 올릴 주소 — 카카오톡 등의 공유 미리보기는 그림 주소가 https://로 시작해야 뜬다.
$null = New-Label '올릴 주소 (선택)' 32 10 200 26 $fontStep $null
$txtUrl = New-Object System.Windows.Forms.TextBox
Add-Ctl $txtUrl 240 8 388 30
$null = New-Label '적어 두면 링크를 공유할 때 표지 그림이 뜹니다.  예) https://도메인/ebook/vol1/' 34 46 594 20 $fontHint $gray

# 비밀번호 — 적으면 파일 자체를 암호화한다. 어디에도 저장하지 않는다.
# 가리지 않고 그대로 보여 준다. 잊으면 되찾을 길이 없어 옮겨 적을 수 있어야 한다.
$null = New-Label '비밀번호 (선택)' 32 92 200 26 $fontStep $null
$txtPw = New-Object System.Windows.Forms.TextBox
Add-Ctl $txtPw 240 90 388 30
$null = New-Label '적으면 비밀번호를 넣어야 열립니다. 4자 이상.  잊으면 되찾을 수 없으니 꼭 적어 두세요.' 34 128 594 20 $fontHint $gray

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

# ================================================================ 아래쪽 버튼
$pane = $form

$btnGo = New-Object System.Windows.Forms.Button
$btnGo.Text = '이북 만들기'
$btnGo.Font = $fontBig
$btnGo.BackColor = $accent
$btnGo.ForeColor = [System.Drawing.Color]::White
$btnGo.FlatStyle = 'Flat'
$btnGo.FlatAppearance.BorderSize = 0
Add-Ctl $btnGo 32 510 596 56

# 만드는 동안 «이북 만들기» 자리에 보인다
$bar = New-Object System.Windows.Forms.ProgressBar
$bar.Visible = $false
Add-Ctl $bar 32 527 596 22

$lblStatus = New-Label '' 32 572 596 44 $null $gray

# 완료 뒤 버튼들
$btnOpen = New-Object System.Windows.Forms.Button
$btnOpen.Text = '결과 폴더 열기'
$btnOpen.Visible = $false
Add-Ctl $btnOpen 32 622 190 36
$btnView = New-Object System.Windows.Forms.Button
$btnView.Text = '미리 보기'
$btnView.Visible = $false
Add-Ctl $btnView 235 622 190 36
$btnAgain = New-Object System.Windows.Forms.Button
$btnAgain.Text = '다른 PDF 변환'
$btnAgain.Visible = $false
Add-Ctl $btnAgain 438 622 190 36

# 다른 탭에서 켜 둔 것을 잊지 않도록 한 줄로 보여 준다
function Update-Summary {
    $on = @()
    if ($cboFmt.SelectedIndex -gt 0)  { $on += ($cboFmt.Text -split '\s')[0] }
    if ($cboMode.SelectedIndex -gt 0) { $on += ($cboMode.Text -split '  ')[0] }
    if ($chkSlide.Checked) { $on += '슬라이드' }
    if ($chkBack.Checked)  { $on += '뒤표지 옮기기' }
    if ($chkSplit.Checked) { $on += @('양면 나누기', '리플렛 2칸', '리플렛 3칸', '리플렛 4칸')[$cboCols.SelectedIndex] }
    if ($script:logoPath)  { $on += '시작 로고' }
    if ($script:tocText)   { $on += '목차' }
    if ($script:hot)       { $on += '링크·영상' }
    if ($script:bgmPath)   { $on += '배경음악' }
    if ($cboRead.SelectedIndex -gt 0) { $on += '읽어주기' }
    if ($chkFlip.Checked)  { $on += '넘김 소리' }
    if ($txtUrl.Text.Trim()) { $on += '올릴 주소' }
    if ($txtPw.Text.Trim())  { $on += '비밀번호' }
    $lblSet.Text = if ($on) { '켜 둔 설정:  ' + ($on -join ' · ') } else { '기본 설정입니다. 바꿀 것이 있으면 위 탭에서 고르세요.' }
    $lblSet.ForeColor = if ($on) { $accent } else { $gray }
}
foreach ($c in $chkSlide, $chkBack, $chkSplit) { $c.Add_CheckedChanged({ Update-Split; Update-Summary }) }
foreach ($c in $cboFmt, $cboMode, $cboCols) { $c.Add_SelectedIndexChanged({ Update-Split; Update-Summary }) }
foreach ($c in $txtUrl, $txtPw) { $c.Add_TextChanged({ Update-Summary }) }

# 로고 파일을 고르게 하고 경로를 돌려준다. 취소하면 빈 값
function Select-LogoFile($owner) {
    $d = New-Object System.Windows.Forms.OpenFileDialog
    $d.Filter = '그림 파일 (*.svg;*.png;*.jpg;*.jpeg;*.webp)|*.svg;*.png;*.jpg;*.jpeg;*.webp'
    $d.Title = '로고 그림을 고르세요'
    if ($d.ShowDialog($owner) -ne 'OK') { return '' }
    Test-LogoSvg $d.FileName
    return $d.FileName
}

# SVG 안의 글자는 보는 사람 PC의 글꼴로 바뀌고, 파일 밖에 따로 둔 그림은 안 나온다
function Test-LogoSvg([string]$path) {
    if ($path -notlike '*.svg') { return }
    try { $svg = [IO.File]::ReadAllText($path) } catch { return }
    if ($svg -match '<(\w+:)?text[\s>]' -or $svg -match '<(\w+:)?image\b[^>]*href\s*=\s*["''](?!data:)') {
        [System.Windows.Forms.MessageBox]::Show(
            "이 SVG에는 윤곽선으로 바꾸지 않은 글자나, 따로 연결된 그림이 들어 있습니다.`r`n" +
            "보는 사람에게는 글꼴이 달라 보이거나 그림이 빠질 수 있습니다.`r`n`r`n" +
            "글자는 윤곽선으로 바꾸고 그림은 포함해서 저장한 SVG나, PNG를 쓰세요.",
            '이북 만들기', 'OK', 'Warning') | Out-Null
    }
}

$script:logoPath = ''
function Set-Logo([string]$path) {
    $script:logoPath = $path
    $txtLogo.Text = if ($path) { [IO.Path]::GetFileName($path) } else { '' }
    $btnNoLogo.Enabled = [bool]$path
    Update-Summary
}
$btnLogo.Add_Click({
    $got = Select-LogoFile $form
    if ($got) { Set-Logo $got }
})
$btnNoLogo.Add_Click({ Set-Logo '' })

# --- 소리 ---
$script:bgmPath = ''
function Set-Bgm([string]$path) {
    $script:bgmPath = $path
    $txtBgm.Text = if ($path) { [IO.Path]::GetFileName($path) } else { '' }
    $btnNoBgm.Enabled = [bool]$path
    Update-Summary
}
$btnBgm.Add_Click({
    $d = New-Object System.Windows.Forms.OpenFileDialog
    $d.Filter = '소리 파일 (*.mp3;*.m4a;*.wav)|*.mp3;*.m4a;*.wav'
    $d.Title = '배경음악을 고르세요'
    if ($d.ShowDialog($form) -eq 'OK') { Set-Bgm $d.FileName }
})
$btnNoBgm.Add_Click({ Set-Bgm '' })

# 녹음 폴더. 파일 이름의 마지막 숫자를 쪽 번호로 본다 (pdf2ebook.py find_recordings와 같은 규칙)
$script:readDir = ''
function Set-ReadDir([string]$dir) {
    $script:readDir = $dir
    $txtRead.Text = if ($dir) { Split-Path $dir -Leaf } else { '' }
    Update-Read
}
function Update-Read {
    $rec = $cboRead.SelectedIndex -eq 2
    $txtRead.Visible = $rec; $btnRead.Visible = $rec
    $lblRead.ForeColor = $gray
    $lblRead.Top = if ($rec) { 168 } else { 128 }
    $lblRead.Text = switch ($cboRead.SelectedIndex) {
        0 { '' }
        1 { "PDF의 글자를 보는 사람의 휴대폰·PC 음성이 읽습니다. 기기마다 목소리가 다릅니다.`r`n글자를 윤곽선으로 바꾼 PDF는 읽을 수 없습니다." }
        2 { "쪽마다 파일 하나씩, 이름에 쪽 번호를 넣어 한 폴더에 모아 주세요.  예) 01.mp3, 02.mp3`r`n쪽 번호는 이북 아래쪽에 나오는 번호입니다. 녹음이 없는 쪽은 3초 뒤 넘어갑니다." }
    }
    if ($rec -and $script:readDir) {
        $nums = @(Get-ChildItem -LiteralPath $script:readDir -File -ErrorAction SilentlyContinue |
            Where-Object { $_.Extension -match '^\.(mp3|m4a|wav)$' } |
            ForEach-Object { $m = [regex]::Matches($_.BaseName, '\d+'); if ($m.Count) { [int64]$m[$m.Count - 1].Value } else { 0 } } | Sort-Object)
        $dup = @($nums | Group-Object | Where-Object { $_.Count -gt 1 } | ForEach-Object { $_.Name })
        $bad = if (-not $nums) { '이 폴더에 소리 파일(MP3·M4A·WAV)이 없습니다.' }
               elseif ($nums -contains 0) { '쪽 번호가 없는 파일이 있습니다. 이름에 번호를 넣어 주세요.  예) 03.mp3' }
               elseif ($dup) { "같은 쪽 번호의 파일이 두 개 이상입니다: $($dup -join ', ')쪽" }
        if ($bad) { $lblRead.Text = $bad; $lblRead.ForeColor = [System.Drawing.Color]::FromArgb(200, 40, 40) }
        else { $lblRead.Text = "녹음 $($nums.Count)개를 찾았습니다.  $($nums[0])쪽 ~ $($nums[-1])쪽`r`n녹음이 없는 쪽은 3초 뒤 넘어갑니다." }
    }
    Update-Summary
}
$cboRead.Add_SelectedIndexChanged({ Update-Read })
$chkFlip.Add_CheckedChanged({ Update-Summary })
$btnRead.Add_Click({
    $start = if ($script:readDir) { $script:readDir } elseif ($script:pdfPath) { Split-Path $script:pdfPath } else { $outRoot }
    $got = @(Select-Folders '녹음 파일이 들어 있는 폴더를 고르세요' $start)[0]
    if ($got) { Set-ReadDir $got }
})

<#
  맨 아래 버전 표시.

  업데이트는 실패해도 조용히 넘어가게 되어 있어서, 이게 없으면 지금 쓰는 것이
  최신인지 알 길이 없다. 그래서 번호만 적지 않고 사이트의 번호와 견줘 보여 준다.
  업데이트 자체는 launcher.ps1이 한다. 여기서는 확인만 한다.
#>
$lblVer = New-Label '' 32 664 596 20 $fontHint $gray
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
    if ($picked -ne $script:pdfPath) { Set-Toc ''; Set-Hot @() }     # 앞 책의 것이 따라오면 안 된다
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
    if (-not $files -or $script:proc) { return }        # 만드는 중에는 바꾸지 않는다
    if ($files[0] -match '\.(svg|png|jpe?g|webp)$') { Test-LogoSvg $files[0]; Set-Logo $files[0]; Show-Tab 2 }
    elseif ($files[0] -match '\.(mp3|m4a|wav)$') { Set-Bgm $files[0]; Show-Tab 3 }
    else { Set-Pdf $files[0]; Show-Tab 0 }
})

function Set-Busy([bool]$busy) {
    foreach ($tab in $tabs) { $tab.Pane.Enabled = -not $busy }
    $btnOut.Enabled   = -not $busy
    $btnShelf.Enabled = -not $busy
    Update-Split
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
                Say ((($lblStatus.Text -split "`r`n")[0]) + "`r`n※ 목차를 찾지 못했습니다. «꾸미기» 탭에서 넣고 다시 만들 수 있습니다.")
            }
            if ($log -match '읽을글자없음: (\d+)/(\d+)') {
                Say ((($lblStatus.Text -split "`r`n")[0]) + "`r`n※ $($Matches[2])쪽 중 $($Matches[1])쪽은 글자가 없어 읽지 못합니다(윤곽선 PDF). 녹음 파일을 쓰세요.")
            }
            $btnOpen.Visible = $true
            $btnView.Visible = $true
            $btnAgain.Visible = $true
        } else {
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
    $btnToc.Text = if ($n) { "목차 $n`개 넣음 ✓" } else { '목차 넣기' }
    Update-Summary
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
        Show-Tab 4
        [System.Windows.Forms.MessageBox]::Show(
            "올릴 주소를 확인해 주세요.`r`n예) https://도메인/ebook/vol1/`r`n`r`n아직 모르면 비워 두어도 됩니다.",
            '이북 만들기', 'OK', 'Information') | Out-Null
        return
    }
    $txtUrl.Text = $url

    $pw = $txtPw.Text.Trim()
    if ($pw -and $pw.Length -lt 4) {
        Show-Tab 4
        [System.Windows.Forms.MessageBox]::Show(
            "비밀번호는 4자 이상으로 적어 주세요.`r`n잠그지 않으려면 비워 두면 됩니다.",
            '이북 만들기', 'OK', 'Information') | Out-Null
        return
    }

    if ($script:logoPath -and -not (Test-Path -LiteralPath $script:logoPath)) {
        Show-Tab 2
        [System.Windows.Forms.MessageBox]::Show(
            "로고 파일을 찾을 수 없습니다. 다시 고르거나 빼 주세요.`r`n$($script:logoPath)",
            '이북 만들기', 'OK', 'Information') | Out-Null
        return
    }

    if ($script:hot -and $script:hotArgs -ne ((Get-PageArgs) -join ' ')) {
        Show-Tab 2
        [System.Windows.Forms.MessageBox]::Show(
            "링크·영상을 넣은 뒤에 쪽 나누기 설정이 바뀌어 자리가 어긋날 수 있습니다.`r`n«링크·영상 넣기»를 다시 열어 자리를 확인하고 «이대로 넣기»를 눌러 주세요.",
            '이북 만들기', 'OK', 'Information') | Out-Null
        return
    }

    $wrong = if ($script:bgmPath -and -not (Test-Path -LiteralPath $script:bgmPath)) { "배경음악 파일을 찾을 수 없습니다. 다시 고르거나 빼 주세요.`r`n$($script:bgmPath)" }
             elseif ($cboRead.SelectedIndex -eq 2 -and -not ($script:readDir -and (Test-Path -LiteralPath $script:readDir))) { '읽어주기에 쓸 녹음 폴더를 골라 주세요.' }
    if ($wrong) {
        Show-Tab 3
        [System.Windows.Forms.MessageBox]::Show($wrong, '이북 만들기', 'OK', 'Information') | Out-Null
        return
    }

    # 이북을 만들 때 폴더를 비우므로, 책장 폴더와 이름이 같으면 안의 책까지 모두 사라진다
    if (Test-Path -LiteralPath (Join-Path $outRoot "$slug\shelf.json")) {
        Show-Tab 0
        [System.Windows.Forms.MessageBox]::Show(
            "'$slug' 은(는) 책장이 쓰고 있는 폴더 이름입니다.`r`n이북의 폴더 이름을 다르게 적어 주세요.",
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
    if ($script:logoPath) { $pyArgs += @('--logo', "`"$($script:logoPath)`"") }
    if ($chkSlide.Checked) { $pyArgs += @('--view', 'slide') }
    if ($script:bgmPath) { $pyArgs += @('--bgm', "`"$($script:bgmPath)`"") }
    if ($chkFlip.Checked) { $pyArgs += '--flip-sound' }
    if ($cboRead.SelectedIndex -eq 1) { $pyArgs += '--read-aloud' }
    if ($cboRead.SelectedIndex -eq 2) { $pyArgs += @('--read-dir', "`"$($script:readDir.TrimEnd('\'))`"") }
    $pyArgs += Get-PageArgs
    if ($script:tocText) {
        $tocFile = Join-Path $env:TEMP 'pdf2ebook-toc.txt'
        [IO.File]::WriteAllText($tocFile, $script:tocText, (New-Object Text.UTF8Encoding($false)))
        $pyArgs += @('--toc-text', "`"$tocFile`"")
    }
    if ($script:hot) {
        $hotFile = Join-Path $env:TEMP 'pdf2ebook-hot.json'
        [IO.File]::WriteAllText($hotFile, (ConvertTo-Json -InputObject @($script:hot) -Depth 4), (New-Object Text.UTF8Encoding($false)))
        $pyArgs += @('--hotspots', "`"$hotFile`"")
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

# 결과 폴더 안의 이북·책장을 브라우저로 연다
function Open-Preview([string]$target) {
    if (-not $target) { return }
    # 결과 폴더를 통째로 띄우고 책마다 다른 주소로 연다. 책 하나만 띄우면 다음 책을
    # 만들어도 앞 책이 열리고, 메모·북마크도 책끼리 섞인다.
    $dir = Split-Path $target -Parent
    $url = "http://localhost:8765/$(Split-Path $target -Leaf)/"
    if ($script:srv -and -not $script:srv.HasExited) {
        if ($script:srvDir -eq $dir) { Start-Process $url; return }
        try { $script:srv.Kill(); $script:srv.WaitForExit(2000) | Out-Null } catch {}
    }
    $script:srvDir = $dir
    # 이북은 웹 서버로 열어야 한다 (파일을 그냥 더블클릭하면 동작하지 않는다)
    #
    # --bind 127.0.0.1 을 반드시 붙일 것. 이게 없으면 파이썬이 모든 네트워크
    # 카드에 열어 버려서, 같은 사무실 와이파이에 있는 사람이 IP만 알면
    # 아직 공개하지 않은 원고를 그대로 들여다볼 수 있다.
    $script:srv = Start-Process -FilePath $script:py -WindowStyle Hidden -PassThru `
        -ArgumentList @('-m', 'http.server', '8765', '--bind', '127.0.0.1',
                        '--directory', "`"$($dir.TrimEnd('\'))`"")
    Start-Sleep -Milliseconds 700
    Start-Process $url
    Say '미리 보기 창을 열었습니다.  이 창을 닫으면 미리 보기도 함께 꺼집니다.'
}
$btnView.Add_Click({ Open-Preview $script:outDir })

$btnAgain.Add_Click({
    $script:pdfPath = $null
    $txtPdf.Text = '아직 고르지 않았습니다'
    $txtPdf.ForeColor = $gray
    $txtTitle.Text = ''
    $txtSlug.Text = ''
    $txtUrl.Text = ''
    $txtPw.Text = ''
    Set-Toc ''
    Set-Hot @()
    Set-Logo ''
    Set-Bgm ''
    Set-ReadDir ''
    $cboRead.SelectedIndex = 0
    $chkFlip.Checked = $false
    $chkBack.Checked = $false
    $chkSlide.Checked = $false
    $chkSplit.Checked = $false
    $cboCols.SelectedIndex = 0
    $txtOrder.Text = ''
    Show-Tab 0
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

. (Join-Path $root 'shelf-gui.ps1')
. (Join-Path $root 'hotspot-gui.ps1')

Set-Toc ''
Set-Hot @()
Set-Logo ''
Set-Bgm ''
Set-ReadDir ''
Show-Tab 0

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
