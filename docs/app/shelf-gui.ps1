<#
  책장 만들기 창.  ebook-gui.ps1 이 읽어 들인다(단독으로 실행하지 않는다).

  이미 만든 이북 폴더들을 골라 순서·이름을 정하면 make_shelf.py 가 책장 페이지를 만든다.
  창의 칸들은 $script:sh 에 모아 둔다.
#>

$shelfScript = Join-Path $root 'make_shelf.py'

# 이북 폴더에서 제목 등을 읽는다. 이북이 아니면 $null
function Read-BookInfo([string]$dir) {
    $f = Join-Path $dir 'manifest.json'
    if (-not (Test-Path -LiteralPath $f)) { return $null }
    try { $t = [IO.File]::ReadAllText($f) } catch { return $null }
    # 쪽마다 링크가 든 큰 파일이라 통째로 풀지 않고 필요한 값만 찾는다
    $get = { param($key)
        if ($t -match ('"' + $key + '":("(?:[^"\\]|\\.)*")')) { [string](('[' + $Matches[1] + ']' | ConvertFrom-Json)[0]) } else { '' } }
    [pscustomobject]@{ src = $dir; dir = ''; title = (& $get 'title'); url = (& $get 'siteUrl'); locked = $t -match '"locked":\{'
        show = $false; kept = $false; pw = ''; coverFile = '' }
}

function Say-Shelf($msg, $isError = $false) {
    $script:sh.msg.Text = $msg
    $script:sh.msg.ForeColor = if ($isError) { [System.Drawing.Color]::FromArgb(200, 40, 40) } else { [System.Drawing.Color]::FromArgb(90, 96, 106) }
}

function Update-ShelfRow($row) {
    $b = $row.Tag
    $note = @()
    if ($b.locked) { $note += if (-not $b.show) { '비밀번호' } elseif ($b.kept -or $b.pw.Trim()) { '표지 보임' } else { '표지 비밀번호?' } }
    if ($script:sh.mode.SelectedIndex -eq 1 -and -not $b.url.Trim()) { $note += '주소 없음' }
    if ($script:sh.mode.SelectedIndex -eq 0 -and -not $b.src) { $note += '이북 파일 없음' }
    $row.Text = $b.title
    $row.SubItems[1].Text = if ($b.dir) { $b.dir } else { Split-Path $b.src -Leaf }
    $row.SubItems[2].Text = $note -join ' · '
}

function Add-ShelfRow($info) {
    $row = New-Object System.Windows.Forms.ListViewItem ''
    $null = $row.SubItems.Add(''); $null = $row.SubItems.Add('')
    $row.Tag = $info
    Update-ShelfRow $row
    $null = $script:sh.list.Items.Add($row)
    return $row
}

function Add-ShelfBooks([string[]]$dirs) {
    $bad = @()
    $have = @($script:sh.list.Items | ForEach-Object { $_.Tag.src })
    $last = $null
    foreach ($d in $dirs) {
        if ($have -contains $d) { continue }
        $info = Read-BookInfo $d
        if ($info) { $last = Add-ShelfRow $info } else { $bad += Split-Path $d -Leaf }
    }
    if ($last) { $script:sh.list.SelectedItems.Clear(); $last.Selected = $true; $last.EnsureVisible() }
    $n = $script:sh.list.Items.Count
    if ($bad) { Say-Shelf "이북 폴더가 아니어서 넣지 않았습니다: $($bad -join ', ')" $true }
    else { Say-Shelf "책 $n`권.  위에서부터 책장에 놓입니다." }
}

# 전에 만든 책장을 불러와 책을 더 넣거나 순서를 바꾼다
function Open-Shelf([string]$dir) {
    try { $j = [IO.File]::ReadAllText((Join-Path $dir 'shelf.json')) | ConvertFrom-Json }
    catch { Say-Shelf '책장 폴더가 아닙니다. shelf.json이 들어 있는 폴더를 고르세요.' $true; return }
    $s = $script:sh
    $s.list.Items.Clear()
    $s.opened = $dir
    $s.title.Text = $j.title
    $s.slug.Text = Split-Path $dir -Leaf
    $s.url.Text = $j.siteUrl
    $s.mode.SelectedIndex = [int]($j.mode -eq 'link')
    Set-ShelfLogo $(if ($j.logo) { 'keep' } else { '' })
    foreach ($b in $j.books) {
        $src = Join-Path $dir "books\$($b.dir)"
        if ($j.mode -eq 'link' -or -not (Test-Path -LiteralPath $src)) { $src = '' }
        $null = Add-ShelfRow ([pscustomobject]@{ src = $src; dir = $b.dir; title = $b.title; url = $b.url; locked = [bool]$b.locked
            show = $b.locked -and $b.cover; kept = $b.locked -and $b.cover; pw = ''
            coverFile = Join-Path $dir "covers\$($b.dir).jpg" })
    }
    Say-Shelf "책장을 불러왔습니다. 책 $(@($j.books).Count)권."
}

function Set-ShelfLogo([string]$path) {
    $script:sh.logo = $path
    $script:sh.logoBox.Text = if ($path -eq 'keep') { '지금 로고 그대로' } elseif ($path) { [IO.Path]::GetFileName($path) } else { '' }
    $script:sh.noLogo.Enabled = [bool]$path
}

# 고른 책의 이름·주소를 아래 칸에 보여 준다
function Show-ShelfBook {
    $s = $script:sh
    $row = if ($s.list.SelectedItems.Count -eq 1) { $s.list.SelectedItems[0] } else { $null }
    $s.loading = $true
    $s.name.Text = if ($row) { $row.Tag.title } else { '' }
    $s.bookUrl.Text = if ($row) { $row.Tag.url } else { '' }
    $locked = $row -and $row.Tag.locked
    $s.show1.Checked = $locked -and $row.Tag.show
    $s.pw.Text = if ($locked) { $row.Tag.pw } else { '' }
    $s.loading = $false
    $s.name.Enabled = [bool]$row
    $s.bookUrl.Enabled = $row -and $s.mode.SelectedIndex -eq 1
    $s.show1.Enabled = [bool]$locked
    $s.pw.Enabled = $locked -and $row.Tag.show -and -not $row.Tag.kept
}

function Move-ShelfBook([int]$step) {
    $l = $script:sh.list
    if ($l.SelectedItems.Count -ne 1) { return }
    $row = $l.SelectedItems[0]
    $to = $row.Index + $step
    if ($to -lt 0 -or $to -ge $l.Items.Count) { return }
    $l.Items.Remove($row)
    $null = $l.Items.Insert($to, $row)
    $row.Selected = $true; $row.EnsureVisible()
    $null = $l.Focus()
}

function Invoke-Shelf {
    $s = $script:sh
    $title = $s.title.Text.Trim()
    if (-not $s.list.Items.Count) { Say-Shelf '책장에 넣을 이북을 먼저 고르세요.' $true; return }
    if (-not $title) { Say-Shelf '책장 제목을 적어 주세요.' $true; $s.title.Focus(); return }
    foreach ($r in $s.list.Items) {
        if ($r.Tag.locked -and $r.Tag.show -and -not $r.Tag.kept -and -not $r.Tag.pw.Trim()) {
            $s.list.SelectedItems.Clear(); $r.Selected = $true; $null = $s.pw.Focus()
            Say-Shelf "표지를 보이려면 이 책의 비밀번호가 필요합니다: $($r.Tag.title)" $true
            return
        }
    }
    $slug = ($s.slug.Text.Trim() -replace '[^A-Za-z0-9._-]', '-').Trim('-', '.')
    if (-not $slug) { $slug = 'bookshelf' }
    $s.slug.Text = $slug

    # 불러온 책장은 그 자리에 다시 만든다. 이름을 바꿨으면 새 책장으로 만든다
    $out = Join-Path $outRoot $slug
    if ($s.opened -and (Split-Path $s.opened -Leaf) -eq $slug) { $out = $s.opened }
    elseif (Test-Path -LiteralPath (Join-Path $out 'shelf.json')) {
        $ans = [System.Windows.Forms.MessageBox]::Show(
            "'$slug' 이름의 책장이 이미 있습니다. 지금 목록으로 바꿀까요?`r`n`r`n책을 더 넣으려는 것이면 «아니요»를 누르고 «만든 책장 불러오기»를 쓰세요.",
            '책장 만들기', 'YesNo', 'Warning')
        if ($ans -ne 'Yes') { return }
    }
    # 지금 로고 그대로 = 불러온 책장에 적힌 로고. 다른 폴더에 만들면 이어받을 곳이 없다
    if ($s.logo -eq 'keep' -and $out -ne $s.opened) {
        Say-Shelf '폴더 이름을 바꿔 새로 만들 때는 로고를 다시 고르거나 빼 주세요.' $true; return
    }

    $spec = [ordered]@{
        out = $out; title = $title; siteUrl = $s.url.Text.Trim(); logo = $s.logo; zip = $true
        mode = @('folder', 'link')[$s.mode.SelectedIndex]
        books = @($s.list.Items | ForEach-Object {
            $b = $_.Tag
            # 비밀번호는 이 파일에 적지 않는다
            [ordered]@{ src = $b.src; dir = $b.dir; title = $b.title; url = $b.url; locked = $b.locked
                coverFile = $b.coverFile; cover = $(if (-not $b.show) { '' } elseif ($b.kept) { 'keep' } else { 'show' }) } })
    }
    $pws = @($s.list.Items | ForEach-Object { if ($_.Tag.locked -and $_.Tag.show -and -not $_.Tag.kept) { $_.Tag.pw } else { '' } })
    $s.busy = $true
    $s.form.UseWaitCursor = $true
    foreach ($c in $s.form.Controls) { if ($c -ne $s.msg) { $c.Enabled = $false } }
    $job = [IO.Path]::GetTempFileName(); $o = [IO.Path]::GetTempFileName(); $e = [IO.Path]::GetTempFileName()
    $ok = $false; $log = ''; $err = ''
    try {
        Say-Shelf '준비하는 중입니다…'
        if (Initialize-Py) {
            [IO.File]::WriteAllText($job, ($spec | ConvertTo-Json -Depth 5), (New-Object Text.UTF8Encoding($false)))
            # 제조기와 같은 방법: 환경변수로 넘기고 바로 지운다
            $env:EBOOK_COVER_PASSWORDS = ConvertTo-Json -InputObject $pws -Compress
            $p = Start-Process -FilePath $script:py -WindowStyle Hidden -PassThru -RedirectStandardOutput $o `
                    -RedirectStandardError $e -ArgumentList @('-u', "`"$shelfScript`"", "`"$job`"")
            Remove-Item Env:EBOOK_COVER_PASSWORDS -ErrorAction SilentlyContinue
            $null = $p.Handle       # 없으면 ExitCode가 빈 값이 된다 (Invoke-Py 참고)
            while (-not $p.HasExited) {
                [System.Windows.Forms.Application]::DoEvents()
                Start-Sleep -Milliseconds 100
                $log = Read-Log $o
                if ($log -match '(?m)^압축') { Say-Shelf '전달용 압축 파일을 만드는 중입니다…' }
                else {
                    $m = [regex]::Matches($log, '책 \[(\d+/\d+)\]')
                    if ($m.Count) { Say-Shelf "책을 담는 중입니다…   $($m[$m.Count - 1].Groups[1].Value)" }
                }
            }
            $log = Read-Log $o; $err = Read-Log $e
            $ok = $p.ExitCode -eq 0
        } else { $err = '변환에 필요한 프로그램을 준비하지 못했습니다.' }
    } catch { $err = "$_" }
    finally {
        Remove-Item Env:EBOOK_COVER_PASSWORDS -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $job, $o, $e -Force -ErrorAction SilentlyContinue
        $s.busy = $false
        $s.form.UseWaitCursor = $false
        foreach ($c in $s.form.Controls) { $c.Enabled = $true }
        $s.noLogo.Enabled = [bool]$s.logo
        Show-ShelfBook
    }
    if (-not $ok) {
        $why = @($err -split "`r?`n" | Where-Object { $_.Trim() }) | Select-Object -Last 1
        Say-Shelf "만들지 못했습니다.  $why" $true
        return
    }
    $s.done = $out
    Open-Shelf $out             # 이어서 고칠 수 있게 방금 만든 책장을 연 상태로 둔다
    $size = if ($log -match '완료 (.+)') { $Matches[1].Trim() } else { '' }
    $tail = if ($log -match '남은폴더: (.+)') { "목록에서 뺀 책의 폴더는 지우지 않았습니다(ZIP에는 없음): $($Matches[1].Trim())" }
            elseif ($log -match '덮어쓸책') { "이미 올린 이북에도 덮어쓸 파일이 있습니다. ZIP 안의 배포요청서를 확인하세요." }
            else { "$slug.zip 하나만 퍼블리셔에게 보내면 됩니다." }
    Say-Shelf "완성되었습니다.   $size`r`n$tail"
    $s.show.Visible = $true; $s.folder.Visible = $true
}

function New-ShelfForm {
    $f = New-Object System.Windows.Forms.Form
    $f.Text = '책장 만들기'
    $f.ClientSize = New-Object System.Drawing.Size(660, 688)
    $f.StartPosition = 'CenterParent'
    $f.FormBorderStyle = 'FixedDialog'
    $f.MaximizeBox = $false; $f.MinimizeBox = $false
    $f.BackColor = [System.Drawing.Color]::White
    $f.Font = $form.Font
    $f.AllowDrop = $true

    $s = $script:sh = @{ form = $f; opened = ''; done = ''; logo = ''; busy = $false; loading = $false }
    $put = { param($kind, $x, $y, $w, $h, $text)
        $c = New-Object "System.Windows.Forms.$kind"
        $c.SetBounds($x, $y, $w, $h)
        if ($text) { $c.Text = $text }
        $f.Controls.Add($c)
        $c }
    $head = { param($y, $text) $l = & $put 'Label' 32 $y 200 26 $text; $l.Font = $fontStep }
    $hint = { param($x, $y, $w, $text) $l = & $put 'Label' $x $y $w 20 $text; $l.Font = $fontHint; $l.ForeColor = $gray }

    & $hint 34 20 400 '이북 여러 권을 한 화면에 모읍니다. 표지를 누르면 그 책이 열립니다.'
    $open = & $put 'Button' 452 12 176 34 '만든 책장 불러오기'

    # --- 책 목록 ---
    $s.list = & $put 'ListView' 32 58 484 174 ''
    $s.list.View = 'Details'; $s.list.FullRowSelect = $true; $s.list.HideSelection = $false
    $s.list.HeaderStyle = 'Nonclickable'
    $null = $s.list.Columns.Add('책 이름', 195); $null = $s.list.Columns.Add('폴더', 115); $null = $s.list.Columns.Add('', 150)
    $add  = & $put 'Button' 526 58 102 40 '이북 넣기'
    $up   = & $put 'Button' 526 104 102 34 '위로'
    $down = & $put 'Button' 526 142 102 34 '아래로'
    $del  = & $put 'Button' 526 198 102 34 '빼기'

    & $head 246 '고른 책 이름'
    $s.name = & $put 'TextBox' 240 244 388 30 ''
    & $head 284 '고른 책 주소'
    $s.bookUrl = & $put 'TextBox' 240 282 388 30 ''
    & $hint 240 312 388 '«이미 올려 둔 이북에 연결»일 때만 적습니다.'
    & $head 338 '잠긴 책 표지'
    $s.show1 = & $put 'CheckBox' 240 336 130 30 '표지 보이기'
    $null = & $put 'Label' 378 340 90 26 '책 비밀번호'
    $s.pw = & $put 'TextBox' 470 336 158 30 ''
    & $hint 240 366 388 '표지 1장은 누구나 보게 됩니다. 비밀번호는 저장하지 않습니다.'

    # --- 책장 ---
    & $head 394 '책장 제목'
    $s.title = & $put 'TextBox' 240 392 388 30 ''
    & $head 432 '폴더 이름'
    $s.slug = & $put 'TextBox' 240 430 388 30 'bookshelf'
    & $head 470 '책 담는 방식'
    $s.mode = & $put 'ComboBox' 240 468 388 30 ''
    $s.mode.DropDownStyle = 'DropDownList'
    $null = $s.mode.Items.AddRange(@('책까지 한 폴더에 담기 (권장)', '이미 올려 둔 이북에 연결 (책장만 만들기)'))
    $s.mode.SelectedIndex = 0
    & $head 508 '로고 (선택)'
    $s.logoBox = & $put 'TextBox' 240 508 220 30 ''
    $s.logoBox.ReadOnly = $true; $s.logoBox.TabStop = $false
    $s.logoBox.BackColor = [System.Drawing.Color]::FromArgb(246, 247, 249)
    $pick = & $put 'Button' 468 506 84 34 '고르기'
    $s.noLogo = & $put 'Button' 558 506 70 34 '빼기'
    & $head 548 '올릴 주소 (선택)'
    $s.url = & $put 'TextBox' 240 546 388 30 ''

    $go = & $put 'Button' 32 586 596 46 '책장 만들기'
    $go.Font = $fontBig; $go.BackColor = $accent; $go.ForeColor = [System.Drawing.Color]::White
    $go.FlatStyle = 'Flat'; $go.FlatAppearance.BorderSize = 0
    $s.msg = & $put 'Label' 32 638 400 44 ''
    $s.msg.Font = $fontHint
    $s.msg.AutoEllipsis = $true
    $s.folder = & $put 'Button' 438 640 92 34 '폴더 열기'
    $s.show = & $put 'Button' 536 640 92 34 '미리 보기'
    $s.folder.Visible = $false; $s.show.Visible = $false

    $tip = New-Object System.Windows.Forms.ToolTip
    $tip.InitialDelay = 300; $tip.AutoPopDelay = 30000
    $tip.SetToolTip($s.mode, @'
책까지 한 폴더에 담기
    이북을 책장 폴더 안에 복사합니다. 그 폴더 하나만 올리면 되고,
    이북 왼쪽 위에 «책장» 버튼이 생깁니다. 원본 이북은 바뀌지 않습니다.

이미 올려 둔 이북에 연결
    이북은 그대로 두고 표지와 주소만 담습니다. 용량이 아주 작습니다.
    책마다 올라가 있는 주소를 적어야 합니다. 이북에 «책장» 버튼이
    나오려면 ZIP에 든 파일을 서버의 이북에도 덮어써야 합니다.
'@)
    $tip.SetToolTip($add, "결과 폴더에서 이북 폴더를 고르세요.`r`nCtrl을 누른 채 누르면 여러 권을 한 번에 고를 수 있습니다.`r`n이 창에 폴더를 끌어다 놓아도 됩니다.")
    $tip.SetToolTip($del, '책장에서만 빠집니다. 이북 파일은 지우지 않습니다.')

    $s.list.Add_SelectedIndexChanged({ Show-ShelfBook })
    $s.name.Add_TextChanged({
        $s = $script:sh
        if (-not $s.loading -and $s.list.SelectedItems.Count -eq 1) {
            $r = $s.list.SelectedItems[0]; $r.Tag.title = $s.name.Text; Update-ShelfRow $r } })
    $s.bookUrl.Add_TextChanged({
        $s = $script:sh
        if (-not $s.loading -and $s.list.SelectedItems.Count -eq 1) {
            $r = $s.list.SelectedItems[0]; $r.Tag.url = $s.bookUrl.Text; Update-ShelfRow $r } })
    $s.show1.Add_CheckedChanged({
        $s = $script:sh
        if (-not $s.loading -and $s.list.SelectedItems.Count -eq 1) {
            $r = $s.list.SelectedItems[0]; $r.Tag.show = $s.show1.Checked; Update-ShelfRow $r; Show-ShelfBook
            if ($s.pw.Enabled) { $null = $s.pw.Focus() } } })
    $s.pw.Add_TextChanged({
        $s = $script:sh
        if (-not $s.loading -and $s.list.SelectedItems.Count -eq 1) {
            $r = $s.list.SelectedItems[0]; $r.Tag.pw = $s.pw.Text; Update-ShelfRow $r } })
    $s.mode.Add_SelectedIndexChanged({
        foreach ($r in $script:sh.list.Items) { Update-ShelfRow $r }
        Show-ShelfBook })
    $add.Add_Click({
        $got = @(Select-Folders '책장에 넣을 이북 폴더를 고르세요 (Ctrl을 누르면 여러 개)' $outRoot $true $script:sh.form)
        if ($got) { Add-ShelfBooks $got } })
    $open.Add_Click({
        $got = @(Select-Folders '전에 만든 책장 폴더를 고르세요' $outRoot $false $script:sh.form)
        if ($got) { Open-Shelf $got[0] } })
    $up.Add_Click({ Move-ShelfBook -1 })
    $down.Add_Click({ Move-ShelfBook 1 })
    $del.Add_Click({
        foreach ($r in @($script:sh.list.SelectedItems)) { $r.Remove() }
        Show-ShelfBook })
    $pick.Add_Click({
        $got = Select-LogoFile $script:sh.form
        if ($got) { Set-ShelfLogo $got } })
    $s.noLogo.Add_Click({ Set-ShelfLogo '' })
    $go.Add_Click({ Invoke-Shelf })
    $s.show.Add_Click({ Open-Preview $script:sh.done })
    $s.folder.Add_Click({ Start-Process explorer.exe "`"$(Split-Path $script:sh.done -Parent)`"" })
    $f.Add_DragEnter({
        if ($_.Data.GetDataPresent([System.Windows.Forms.DataFormats]::FileDrop)) { $_.Effect = 'Copy' } })
    $f.Add_DragDrop({
        if ($script:sh.busy) { return }
        $got = @($_.Data.GetData([System.Windows.Forms.DataFormats]::FileDrop) | Where-Object { Test-Path -LiteralPath $_ -PathType Container })
        if ($got.Count -eq 1 -and (Test-Path -LiteralPath (Join-Path $got[0] 'shelf.json'))) { Open-Shelf $got[0] }
        elseif ($got) { Add-ShelfBooks $got } })
    # 만드는 도중에 닫으면 반쯤 복사된 책장이 남는다
    $f.Add_FormClosing({ if ($script:sh.busy) { $_.Cancel = $true } })

    Set-ShelfLogo ''
    Show-ShelfBook
    return $f
}
