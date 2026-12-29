<#
  링크·영상 넣기 창.  ebook-gui.ps1 이 읽어 들인다(단독으로 실행하지 않는다).

  쪽 그림 위에 마우스로 네모를 그리고 주소를 적는다. 그림은 pdf2ebook.py --page-previews 가
  앞쪽부터 한 장씩 만들어 두고, 창은 다 된 것부터 보여 준다.

  $script:hot   이북에 넣을 목록 {page, box(0~1), kind, to, thumb}. pdf2ebook.py load_hotspots 와 같은 모양
  $script:hf    창이 열려 있는 동안의 상태
#>

$script:hot = @()
$script:hotArgs = ''         # 자리를 그릴 때의 쪽 나누기 설정. 바뀌면 쪽 번호가 어긋난다

function Set-Hot($items) {
    $script:hot = @($items)
    $script:hotArgs = (Get-PageArgs) -join ' '
    $btnHot.Text = if ($script:hot.Count) { "링크·영상 $($script:hot.Count)개 넣음 ✓" } else { '링크·영상 넣기' }
    Update-Summary
}

# 잘못 적은 것이 있으면 이유를, 괜찮으면 빈 값을 돌려준다
function Test-Hot($h, [int]$pages) {
    $to = $h.to.Trim()
    if (-not $to) { return '주소를 적어 주세요.' }
    if ($h.kind -eq 'link') {
        if ($to -match '^\d+$') { if ([int64]$to -lt 1 -or [int64]$to -gt $pages) { return "이 책에는 $to`쪽이 없습니다." }; return '' }
        if ($to -match '^(mailto:.+@|tel:[\d+])') { return '' }
        if ($to -match '\s' -or $to -notmatch '^(https?://)?[^/:]+\.[^/]+') { return '링크 주소를 확인해 주세요.  예) https://도메인/신청' }
        return ''
    }
    if ($to -match '(youtu\.be/|youtube(-nocookie)?\.com/(watch\?([^#]*&)?v=|shorts/|embed/|live/))[\w-]{11}(?![\w-])') { return '' }
    if ($to -notmatch '\.mp4$') { return '영상은 유튜브 주소나 MP4 파일만 됩니다.' }
    if (-not (Test-Path -LiteralPath $to)) { return 'MP4 파일을 찾을 수 없습니다. 다시 골라 주세요.' }
    return ''
}

function Say-Hot($msg, $isError = $false) {
    $script:hf.msg.Text = $msg
    $script:hf.msg.ForeColor = if ($isError) { [System.Drawing.Color]::FromArgb(200, 40, 40) } else { $gray }
}

# 만들어진 쪽 그림을 읽어 보여 준다. 아직이면 $false
function Show-HotPage {
    $s = $script:hf
    $f = Join-Path $s.dir "$($s.page).png"
    if ($s.pic.Image) { $old = $s.pic.Image; $s.pic.Image = $null; $old.Dispose() }
    $s.no.Text = "$($s.page) / $(if ($s.pages) { $s.pages } else { '…' })"
    $s.prev.Enabled = $s.page -gt 1
    $s.next.Enabled = $s.page -lt $s.pages
    if (-not (Test-Path -LiteralPath $f)) { $s.pic.Invalidate(); return $false }
    # 파일에서 바로 열면 창을 닫을 때까지 파일이 잠긴다
    $ms = New-Object IO.MemoryStream (, [IO.File]::ReadAllBytes($f))
    $img = [System.Drawing.Image]::FromStream($ms)
    $s.pic.Image = New-Object System.Drawing.Bitmap $img
    $img.Dispose(); $ms.Dispose()
    $s.pic.Invalidate()
    return $true
}

# 그림이 칸 안에서 실제로 놓인 자리
function Get-HotRect {
    $s = $script:hf
    if (-not $s.pic.Image) { return $null }
    $k = [Math]::Min($s.pic.Width / $s.pic.Image.Width, $s.pic.Height / $s.pic.Image.Height)
    $w = $s.pic.Image.Width * $k; $h = $s.pic.Image.Height * $k
    New-Object System.Drawing.RectangleF (($s.pic.Width - $w) / 2), (($s.pic.Height - $h) / 2), $w, $h
}

function Get-HotBox($h) {
    $r = Get-HotRect
    New-Object System.Drawing.RectangleF ($r.X + $h.box[0] * $r.Width), ($r.Y + $h.box[1] * $r.Height),
        (($h.box[2] - $h.box[0]) * $r.Width), (($h.box[3] - $h.box[1]) * $r.Height)
}

function Update-HotRow($row) {
    $h = $row.Tag
    $row.Text = "$($h.page)쪽"
    $row.SubItems[1].Text = if ($h.kind -eq 'link') { '링크' } else { '영상' }
    $row.SubItems[2].Text = if ($h.to -match '^[A-Za-z]:\\') { Split-Path $h.to -Leaf } elseif ($h.to) { $h.to } else { '(주소 없음)' }
}

function Add-HotRow($h) {
    $row = New-Object System.Windows.Forms.ListViewItem ''
    $null = $row.SubItems.Add(''); $null = $row.SubItems.Add('')
    $row.Tag = $h
    Update-HotRow $row
    $null = $script:hf.list.Items.Add($row)
    return $row
}

function Get-HotRow {
    $l = $script:hf.list
    if ($l.SelectedItems.Count -eq 1) { $l.SelectedItems[0] } else { $null }
}

function Show-HotItem {
    $s = $script:hf
    $row = Get-HotRow
    $s.loading = $true
    $s.kind.SelectedIndex = if ($row -and $row.Tag.kind -eq 'video') { 1 } else { 0 }
    $s.to.Text = if ($row) { $row.Tag.to } else { '' }
    $s.loading = $false
    foreach ($c in $s.kind, $s.to, $s.del) { $c.Enabled = [bool]$row }
    $s.thumb.Visible = [bool]($row -and $row.Tag.kind -eq 'video')
    if ($row) { $s.loading = $true; $s.thumb.Checked = $row.Tag.thumb; $s.loading = $false }
    $s.mp4.Enabled = $row -and $row.Tag.kind -eq 'video'
    $s.hint.Text = if (-not $row) { '' }
        elseif ($row.Tag.kind -eq 'video') { "유튜브 주소를 붙여 넣거나, «MP4 고르기»로`r`n영상 파일을 고르세요. 책 위에서 재생됩니다." }
        else { "https:// 주소를 붙여 넣으세요. 새 창으로 열립니다.`r`n숫자만 적으면 이 책의 그 쪽으로 갑니다.  예) 12" }
    if ($row -and $row.Tag.page -ne $s.page) { $s.page = $row.Tag.page; $s.wait = -not (Show-HotPage) }
    $s.pic.Invalidate()
}

function Select-HotRow($row) {
    $script:hf.list.SelectedItems.Clear()
    if ($row) { $row.Selected = $true; $row.EnsureVisible() } else { Show-HotItem }
}

function Move-HotPage([int]$to) {
    $s = $script:hf
    if ($to -lt 1 -or ($s.pages -and $to -gt $s.pages) -or $to -eq $s.page) { return }
    $s.page = $to
    Select-HotRow $null
    $s.wait = -not (Show-HotPage)
}

# 마우스를 놓을 때: 네모를 새로 만들거나, 옮기던 것을 내려놓는다
function Complete-HotDrag([int]$x, [int]$y) {
    $s = $script:hf
    $d = $s.drag; $s.drag = $null
    $r = Get-HotRect
    if (-not $d -or $d.row -or -not $r) { return }
    $nx = { param($v) [Math]::Round([Math]::Max(0.0, [Math]::Min(1.0, ($v - $r.X) / $r.Width)), 5) }
    $ny = { param($v) [Math]::Round([Math]::Max(0.0, [Math]::Min(1.0, ($v - $r.Y) / $r.Height)), 5) }
    $box = @((& $nx ([Math]::Min($d.x, $x))), (& $ny ([Math]::Min($d.y, $y))), (& $nx ([Math]::Max($d.x, $x))), (& $ny ([Math]::Max($d.y, $y))))
    if (($box[2] - $box[0]) * $r.Width -lt 10 -or ($box[3] - $box[1]) * $r.Height -lt 10) { $s.pic.Invalidate(); return }
    # 가로로 넓은 큰 네모는 대개 사진 자리라 영상으로 시작한다
    $kind = if (($box[3] - $box[1]) -gt 0.12) { 'video' } else { 'link' }
    Select-HotRow (Add-HotRow ([pscustomobject]@{ page = $s.page; box = $box; kind = $kind; to = ''; thumb = $true }))
    $null = $s.to.Focus()
    Say-Hot '오른쪽에서 종류를 확인하고 주소를 넣으세요.'
}

function Start-HotDrag([int]$x, [int]$y) {
    $s = $script:hf
    if (-not $s.pic.Image) { return }
    $hit = $null
    foreach ($row in $s.list.Items) {
        if ($row.Tag.page -eq $s.page -and (Get-HotBox $row.Tag).Contains($x, $y)) { $hit = $row }
    }
    if ($hit) { Select-HotRow $hit }
    $s.drag = @{ x = $x; y = $y; cx = $x; cy = $y; row = $hit; box = $(if ($hit) { @($hit.Tag.box) }) }
}

function Move-HotDrag([int]$x, [int]$y) {
    $s = $script:hf; $d = $s.drag
    if (-not $d) { return }
    $d.cx = $x; $d.cy = $y
    if ($d.row) {
        $r = Get-HotRect; $b = $d.box
        $dx = [Math]::Max(-$b[0], [Math]::Min(1 - $b[2], ($x - $d.x) / $r.Width))
        $dy = [Math]::Max(-$b[1], [Math]::Min(1 - $b[3], ($y - $d.y) / $r.Height))
        $d.row.Tag.box = @([Math]::Round($b[0] + $dx, 5), [Math]::Round($b[1] + $dy, 5), [Math]::Round($b[2] + $dx, 5), [Math]::Round($b[3] + $dy, 5))
    }
    $s.pic.Invalidate()
}

function Write-HotBoxes($g) {
    $s = $script:hf
    if (-not $s.pic.Image) {
        $g.DrawString('쪽 그림을 만드는 중입니다…', $form.Font, [System.Drawing.Brushes]::Gray, 150, 270)
        return
    }
    $sel = Get-HotRow
    foreach ($row in $s.list.Items) {
        if ($row.Tag.page -ne $s.page) { continue }
        $b = Get-HotBox $row.Tag
        $c = if ($row -eq $sel) { [System.Drawing.Color]::FromArgb(230, 40, 40) } else { $accent }
        $fill = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(40, $c))
        $pen = New-Object System.Drawing.Pen $c, 2
        $tag = New-Object System.Drawing.SolidBrush $c
        $g.FillRectangle($fill, $b)
        $g.DrawRectangle($pen, $b.X, $b.Y, $b.Width, $b.Height)
        $g.FillRectangle($tag, $b.X, $b.Y, 36, 18)
        $g.DrawString($row.SubItems[1].Text, $fontHint, [System.Drawing.Brushes]::White, ($b.X + 3), ($b.Y + 1))
        $fill.Dispose(); $pen.Dispose(); $tag.Dispose()
    }
    $d = $s.drag
    if ($d -and -not $d.row) {
        $pen = New-Object System.Drawing.Pen ([System.Drawing.Color]::FromArgb(230, 40, 40)), 2
        $g.DrawRectangle($pen, [Math]::Min($d.x, $d.cx), [Math]::Min($d.y, $d.cy), [Math]::Abs($d.cx - $d.x), [Math]::Abs($d.cy - $d.y))
        $pen.Dispose()
    }
}

function New-HotForm {
    $f = New-Object System.Windows.Forms.Form
    $f.Text = '링크·영상 넣기'
    $f.ClientSize = New-Object System.Drawing.Size(900, 660)
    $f.StartPosition = 'CenterParent'
    $f.FormBorderStyle = 'FixedDialog'
    $f.MaximizeBox = $false; $f.MinimizeBox = $false
    $f.BackColor = [System.Drawing.Color]::White
    $f.Font = $form.Font

    $s = $script:hf = @{ form = $f; page = 1; pages = 0; drag = $null; loading = $false; wait = $true; ok = $false; proc = $null
        dir = Join-Path $env:TEMP ('pdf2ebook-pages-' + [guid]::NewGuid().ToString('N')) }
    $put = { param($kind, $x, $y, $w, $h, $text)
        $c = New-Object "System.Windows.Forms.$kind"
        $c.SetBounds($x, $y, $w, $h)
        if ($text) { $c.Text = $text }
        $f.Controls.Add($c)
        $c }

    $s.prev = & $put 'Button' 20 12 80 32 '◀ 이전'
    $s.no = & $put 'Label' 104 12 110 32 ''
    $s.no.TextAlign = 'MiddleCenter'; $s.no.Font = $fontStep
    $s.next = & $put 'Button' 218 12 80 32 '다음 ▶'
    $l = & $put 'Label' 312 12 208 32 '쪽으로 바로 가기'
    $l.TextAlign = 'MiddleRight'; $l.Font = $fontHint; $l.ForeColor = $gray
    $s.jump = & $put 'TextBox' 526 15 54 28 ''

    $s.pic = & $put 'PictureBox' 20 54 560 590 ''
    $s.pic.SizeMode = 'Zoom'
    $s.pic.BackColor = [System.Drawing.Color]::FromArgb(232, 235, 239)
    $s.pic.Cursor = 'Cross'

    $l = & $put 'Label' 600 12 280 48 "그림 위를 마우스로 끌어 네모를 그린 뒤`r`n아래에 주소를 넣으세요."
    $l.Font = $fontHint; $l.ForeColor = $gray
    $s.list = & $put 'ListView' 600 66 280 206 ''
    $s.list.View = 'Details'; $s.list.FullRowSelect = $true; $s.list.HideSelection = $false
    $s.list.MultiSelect = $false; $s.list.HeaderStyle = 'Nonclickable'
    $null = $s.list.Columns.Add('쪽', 52); $null = $s.list.Columns.Add('종류', 52); $null = $s.list.Columns.Add('주소', 152)
    $s.del = & $put 'Button' 780 280 100 32 '지우기'

    $l = & $put 'Label' 600 326 100 24 '종류'; $l.Font = $fontStep
    $s.kind = & $put 'ComboBox' 600 352 170 30 ''
    $s.kind.DropDownStyle = 'DropDownList'
    $null = $s.kind.Items.AddRange(@('링크', '영상'))
    $s.mp4 = & $put 'Button' 780 350 100 32 'MP4 고르기'
    $l = & $put 'Label' 600 396 100 24 '주소'; $l.Font = $fontStep
    $s.to = & $put 'TextBox' 600 422 280 30 ''
    $s.hint = & $put 'Label' 600 456 280 44 ''
    $s.hint.Font = $fontHint; $s.hint.ForeColor = $gray
    $s.thumb = & $put 'CheckBox' 600 502 280 26 '영상 썸네일 보이기'

    $s.msg = & $put 'Label' 600 530 280 64 ''
    $s.msg.Font = $fontHint; $s.msg.TextAlign = 'BottomLeft'
    $ok = & $put 'Button' 600 604 176 40 '이대로 넣기'
    $ok.BackColor = $accent; $ok.ForeColor = [System.Drawing.Color]::White
    $ok.FlatStyle = 'Flat'; $ok.FlatAppearance.BorderSize = 0; $ok.Font = $fontStep
    $no = & $put 'Button' 784 604 96 40 '취소'
    $no.DialogResult = 'Cancel'; $f.CancelButton = $no

    foreach ($h in $script:hot) { $null = Add-HotRow ([pscustomobject]@{ page = $h.page; box = @($h.box); kind = $h.kind; to = $h.to; thumb = $h.thumb }) }

    $s.prev.Add_Click({ Move-HotPage ($script:hf.page - 1) })
    $s.next.Add_Click({ Move-HotPage ($script:hf.page + 1) })
    $s.jump.Add_KeyDown({
        if ($_.KeyCode -eq 'Return') {
            $_.SuppressKeyPress = $true
            $n = 0
            if ([int]::TryParse($this.Text, [ref]$n)) { Move-HotPage $n }
            $this.Text = '' } })
    $s.pic.Add_MouseDown({ if ($_.Button -eq 'Left') { Start-HotDrag $_.X $_.Y } })
    $s.pic.Add_MouseMove({ Move-HotDrag $_.X $_.Y })
    $s.pic.Add_MouseUp({ Complete-HotDrag $_.X $_.Y })
    $s.pic.Add_Paint({ Write-HotBoxes $_.Graphics })
    $s.list.Add_SelectedIndexChanged({ Show-HotItem })
    $s.del.Add_Click({ $r = Get-HotRow; if ($r) { $r.Remove(); Show-HotItem; Say-Hot '' } })
    $s.kind.Add_SelectedIndexChanged({
        $r = Get-HotRow
        if (-not $script:hf.loading -and $r) {
            $r.Tag.kind = @('link', 'video')[$script:hf.kind.SelectedIndex]; Update-HotRow $r; Show-HotItem } })
    $s.thumb.Add_CheckedChanged({
        $r = Get-HotRow
        if (-not $script:hf.loading -and $r) { $r.Tag.thumb = $script:hf.thumb.Checked } })
    $s.to.Add_TextChanged({
        $r = Get-HotRow
        if (-not $script:hf.loading -and $r) { $r.Tag.to = $script:hf.to.Text.Trim().Trim('"'); Update-HotRow $r; Say-Hot '' } })
    $s.mp4.Add_Click({
        $d = New-Object System.Windows.Forms.OpenFileDialog
        $d.Filter = 'MP4 영상 (*.mp4)|*.mp4'; $d.Title = '넣을 영상을 고르세요'
        if ($d.ShowDialog($script:hf.form) -eq 'OK') { $script:hf.to.Text = $d.FileName } })
    $ok.Add_Click({
        $s = $script:hf
        if (-not $s.pages) { return }
        foreach ($r in $s.list.Items) {
            $why = if ($r.Tag.page -gt $s.pages) { "이 책은 $($s.pages)쪽입니다. 이 항목을 지워 주세요." } else { Test-Hot $r.Tag $s.pages }
            if ($why) { Select-HotRow $r; Say-Hot "$($r.Tag.page)쪽: $why" $true; return }
        }
        $s.ok = $true
        $s.form.DialogResult = 'OK' })

    # 쪽 그림을 뒤에서 만들게 하고, 되는 대로 보여 준다
    $a = @('-u', "`"$pyScript`"", "`"$($script:pdfPath)`"", '-o', "`"$($s.dir)`"", '--page-previews') + (Get-PageArgs)
    $s.err = [IO.Path]::GetTempFileName()
    $s.proc = Start-Process -FilePath $script:py -WindowStyle Hidden -PassThru -RedirectStandardError $s.err -ArgumentList $a
    $null = $s.proc.Handle
    $s.timer = New-Object System.Windows.Forms.Timer
    $s.timer.Interval = 200
    $s.timer.Add_Tick({
        $s = $script:hf
        if (-not $s.pages) {
            $n = Read-Log (Join-Path $s.dir 'count.txt')
            if ($n -match '^\d+$') { $s.pages = [int]$n; $null = Show-HotPage }
        }
        if ($s.wait) { $s.wait = -not (Show-HotPage) }
        if ($s.proc.HasExited -and $s.wait) {
            $s.timer.Stop()
            Say-Hot "쪽 그림을 만들지 못했습니다.  $(@((Read-Log $s.err) -split "`r?`n" | Where-Object { $_.Trim() })[-1])" $true
        } })
    $s.timer.Start()
    Show-HotItem
    return $f
}

function Close-HotForm {
    $s = $script:hf
    $s.timer.Stop(); $s.timer.Dispose()
    if (-not $s.proc.HasExited) { try { $s.proc.Kill(); $null = $s.proc.WaitForExit(2000) } catch {} }
    if ($s.pic.Image) { $s.pic.Image.Dispose() }
    $s.form.Dispose()
    # 고객사 원고 그림이 임시 폴더에 남지 않게 한다
    Remove-Item -LiteralPath $s.dir, $s.err -Recurse -Force -ErrorAction SilentlyContinue
}

$btnHot.Add_Click({
    if (-not $script:pdfPath) {
        [System.Windows.Forms.MessageBox]::Show('먼저 변환할 PDF를 고르세요.', '이북 만들기', 'OK', 'Information') | Out-Null
        return
    }
    Set-Busy $true
    if (-not (Initialize-Py)) { return }
    Set-Busy $false
    Say ''
    $f = New-HotForm
    [void]$f.ShowDialog($form)
    if ($script:hf.ok) { Set-Hot @($script:hf.list.Items | ForEach-Object { $_.Tag }) }
    Close-HotForm
})
