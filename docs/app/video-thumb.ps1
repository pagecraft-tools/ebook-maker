<#
  MP4 영상의 한 장면을 그림 파일로 저장한다. 윈도우 탐색기의 미리보기 그림을 그대로 쓴다.
  pdf2ebook.py가 영상 썸네일을 만들 때 부른다. 인터넷으로 아무것도 보내지 않는다.
#>
param([string]$In, [string]$Out)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Runtime.WindowsRuntime
[void][Windows.Storage.StorageFile, Windows.Foundation.UniversalApiContract, ContentType = WindowsRuntime]
[void][Windows.Storage.FileProperties.StorageItemThumbnail, Windows.Foundation.UniversalApiContract, ContentType = WindowsRuntime]

$asTask = [System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
    $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and
    $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1' } | Select-Object -First 1
function Wait-Op($op, [type]$type) {
    $t = $asTask.MakeGenericMethod($type).Invoke($null, @($op))
    $t.Wait()
    $t.Result
}

$f = Wait-Op ([Windows.Storage.StorageFile]::GetFileFromPathAsync($In)) ([Windows.Storage.StorageFile])
$t = Wait-Op ($f.GetThumbnailAsync([Windows.Storage.FileProperties.ThumbnailMode]::SingleItem, 1280)) ([Windows.Storage.FileProperties.StorageItemThumbnail])
if (-not $t -or "$($t.Type)" -ne 'Image') { exit 3 }      # 장면을 못 뽑으면 파일 아이콘이 온다
$s = [System.IO.WindowsRuntimeStreamExtensions]::AsStreamForRead($t)
$o = [IO.File]::Create($Out)
$s.CopyTo($o)
$o.Dispose(); $s.Dispose()
