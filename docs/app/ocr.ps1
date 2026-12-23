<#
  그림 파일의 글자를 윈도우 내장 글자 인식(OCR)으로 읽어 JSON으로 저장한다.
  목차 자동 읽기(toc_reader.py)가 부른다. 인터넷으로 아무것도 보내지 않는다.
#>
param([string]$List, [string]$Out)   # List: 그림 경로를 한 줄에 하나씩 적은 UTF-8 파일
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Runtime.WindowsRuntime
[void][Windows.Media.Ocr.OcrEngine, Windows.Foundation.UniversalApiContract, ContentType = WindowsRuntime]
[void][Windows.Graphics.Imaging.BitmapDecoder, Windows.Foundation.UniversalApiContract, ContentType = WindowsRuntime]
[void][Windows.Storage.StorageFile, Windows.Foundation.UniversalApiContract, ContentType = WindowsRuntime]
[void][Windows.Globalization.Language, Windows.Foundation.UniversalApiContract, ContentType = WindowsRuntime]

$asTask = [System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
    $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and
    $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1' } | Select-Object -First 1
function Wait-Op($op, [type]$type) {
    $t = $asTask.MakeGenericMethod($type).Invoke($null, @($op))
    $t.Wait()
    $t.Result
}

$engine = [Windows.Media.Ocr.OcrEngine]::TryCreateFromLanguage((New-Object Windows.Globalization.Language 'ko'))
if (-not $engine) { exit 3 }        # 한국어 글자 인식이 설치되지 않은 윈도우

$pages = @()
foreach ($path in [IO.File]::ReadAllLines($List)) {
    if (-not $path) { continue }
    $f = Wait-Op ([Windows.Storage.StorageFile]::GetFileFromPathAsync($path)) ([Windows.Storage.StorageFile])
    $s = Wait-Op ($f.OpenAsync([Windows.Storage.FileAccessMode]::Read)) ([Windows.Storage.Streams.IRandomAccessStream])
    $d = Wait-Op ([Windows.Graphics.Imaging.BitmapDecoder]::CreateAsync($s)) ([Windows.Graphics.Imaging.BitmapDecoder])
    $b = Wait-Op ($d.GetSoftwareBitmapAsync()) ([Windows.Graphics.Imaging.SoftwareBitmap])
    $r = Wait-Op ($engine.RecognizeAsync($b)) ([Windows.Media.Ocr.OcrResult])
    $s.Dispose()
    $words = @(foreach ($l in $r.Lines) { foreach ($w in $l.Words) {
        $q = $w.BoundingRect
        , @($w.Text, $q.X, $q.Y, $q.Width, $q.Height) } })
    $pages += , @{ words = $words }
}
[IO.File]::WriteAllText($Out, (ConvertTo-Json @($pages) -Depth 6 -Compress), (New-Object Text.UTF8Encoding($false)))
