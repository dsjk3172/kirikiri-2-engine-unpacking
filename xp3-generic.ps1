[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$ArchivePath,

    [Parameter(Mandatory = $true)]
    [string]$PluginPath,

    [Parameter(Mandatory = $true)]
    [string]$ExecutablePath,

    [string]$OutputDirectory,

    [switch]$Force
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

trap {
    Write-Host ("오류: " + $_.Exception.Message) -ForegroundColor Red
    exit 1
}

function Read-U16([byte[]]$Bytes, [int64]$Offset) {
    return [BitConverter]::ToUInt16($Bytes, [int]$Offset)
}

function Read-U32([byte[]]$Bytes, [int64]$Offset) {
    return [BitConverter]::ToUInt32($Bytes, [int]$Offset)
}

function Read-U64([byte[]]$Bytes, [int64]$Offset) {
    return [BitConverter]::ToUInt64($Bytes, [int]$Offset)
}

function Copy-ByteRange([byte[]]$Bytes, [int64]$Offset, [int64]$Length) {
    if ($Length -gt [int32]::MaxValue) {
        throw "너무 큰 데이터 범위입니다: $Length"
    }
    $result = New-Object byte[] ([int]$Length)
    [Array]::Copy($Bytes, [int]$Offset, $result, 0, [int]$Length)
    return ,$result
}

function Read-Chunk([byte[]]$Bytes, [int64]$Offset, [int64]$Limit) {
    if ($Offset + 12 -gt $Limit) {
        throw "XP3 청크 헤더 위치가 잘못되었습니다: $Offset"
    }
    $length = Read-U64 $Bytes ($Offset + 4)
    $dataOffset = $Offset + 12
    $end = $dataOffset + $length
    if ($end -gt $Limit) {
        throw "XP3 청크가 범위를 벗어났습니다: $Offset"
    }
    [pscustomobject]@{
        Tag        = [Text.Encoding]::ASCII.GetString($Bytes, [int]$Offset, 4)
        Offset     = $Offset
        DataOffset = $dataOffset
        Length     = $length
        End        = $end
    }
}

function Expand-Zlib([byte[]]$Bytes) {
    if ($Bytes.Length -lt 6) {
        throw 'zlib 데이터가 너무 짧습니다.'
    }
    $input = New-Object IO.MemoryStream
    try {
        $input.Write($Bytes, 2, $Bytes.Length - 6)
        $input.Position = 0
        $deflate = New-Object IO.Compression.DeflateStream(
            $input,
            [IO.Compression.CompressionMode]::Decompress
        )
        try {
            $output = New-Object IO.MemoryStream
            try {
                $deflate.CopyTo($output)
                return ,([byte[]]$output.ToArray())
            }
            finally {
                $output.Dispose()
            }
        }
        finally {
            $deflate.Dispose()
        }
    }
    finally {
        $input.Dispose()
    }
}

function Get-Adler32([byte[]]$Bytes) {
    [uint32]$a = 1
    [uint32]$b = 0
    foreach ($value in $Bytes) {
        $a = [uint32](($a + $value) % 65521)
        $b = [uint32](($b + $a) % 65521)
    }
    return [uint32](($b -shl 16) -bor $a)
}

function Get-SafeOutputPath([string]$Root, [string]$EntryName) {
    $relative = $EntryName.Replace('/', '\')
    if ([IO.Path]::IsPathRooted($relative) -or $relative -match '(^|\\)\.\.(\\|$)') {
        throw "위험한 아카이브 경로를 거부했습니다: $EntryName"
    }
    if ($relative -like '$$$ This is a protected archive. $$$*') {
        $relative = '_protected_archive_notice.txt'
    }
    $rootFull = [IO.Path]::GetFullPath($Root)
    $candidate = [IO.Path]::GetFullPath((Join-Path $rootFull $relative))
    $rootPrefix = $rootFull.TrimEnd('\') + '\'
    if (-not $candidate.StartsWith($rootPrefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw "출력 폴더 밖의 경로를 거부했습니다: $EntryName"
    }
    return $candidate
}

function Get-AsciiMarkers([string]$Path, [string[]]$Markers) {
    $bytes = [IO.File]::ReadAllBytes($Path)
    $text = [Text.Encoding]::ASCII.GetString($bytes)
    $hits = New-Object 'System.Collections.Generic.List[string]'
    foreach ($marker in $Markers) {
        if ($text.IndexOf($marker, [StringComparison]::OrdinalIgnoreCase) -ge 0) {
            $hits.Add($marker)
        }
    }
    return ,([string[]]$hits)
}

function Get-EntryData([byte[]]$Archive, [object]$Entry) {
    [uint32]$keyState = 0
    if ($Entry.Protected) {
        # Candidate protection used by the supplied krflash.tpm family.
        $keyState = [uint32]($Entry.FileHash -band 0x7fffffff)
        $keyState = [uint32](($keyState -shl 31) -bor $keyState)
    }

    $fileStream = New-Object IO.MemoryStream
    try {
        foreach ($segment in $Entry.Segments) {
            $segmentPayload = Copy-ByteRange $Archive $segment.ArchiveOffset $segment.ArchiveSize
            if (($segment.Flags -band 1) -ne 0) {
                $segmentData = Expand-Zlib $segmentPayload
            }
            else {
                $segmentData = $segmentPayload
            }

            if ($Entry.Protected) {
                for ($i = 0; $i -lt $segmentData.Length; $i++) {
                    $segmentData[$i] = [byte](([int]$segmentData[$i]) -bxor ([int]($keyState -band 0xff)))
                    $keyState = [uint32]((($keyState -band 0xfffffffe) -shl 23) -bor ($keyState -shr 8))
                }
            }

            if ($segmentData.Length -ne $segment.OriginalSize) {
                throw "세그먼트 크기가 일치하지 않습니다: $($Entry.Name)"
            }
            $fileStream.Write($segmentData, 0, $segmentData.Length)
        }

        $fileData = [byte[]]$fileStream.ToArray()
        if ($fileData.Length -ne $Entry.OriginalSize) {
            throw "파일 크기가 일치하지 않습니다: $($Entry.Name)"
        }
        if ($Entry.Protected) {
            $actualHash = Get-Adler32 $fileData
            if ($actualHash -ne $Entry.FileHash) {
                throw "현재 지원하는 복호화 방식과 다릅니다: $($Entry.Name) (Adler32 불일치)"
            }
        }
        return ,$fileData
    }
    finally {
        $fileStream.Dispose()
    }
}

$archiveFullPath = [IO.Path]::GetFullPath($ArchivePath)
$pluginFullPath = [IO.Path]::GetFullPath($PluginPath)
$executableFullPath = [IO.Path]::GetFullPath($ExecutablePath)
foreach ($required in @(
    [pscustomobject]@{ Label = 'XP3'; Path = $archiveFullPath },
    [pscustomobject]@{ Label = 'TPM'; Path = $pluginFullPath },
    [pscustomobject]@{ Label = 'EXE'; Path = $executableFullPath }
)) {
    if (-not (Test-Path -LiteralPath $required.Path -PathType Leaf)) {
        throw "$($required.Label) 파일을 찾을 수 없습니다: $($required.Path)"
    }
}

if ([string]::IsNullOrWhiteSpace($OutputDirectory)) {
    $OutputDirectory = Join-Path ([IO.Path]::GetDirectoryName($archiveFullPath)) (
        [IO.Path]::GetFileName($archiveFullPath) + ' unpacked'
    )
}
$outputFullPath = [IO.Path]::GetFullPath($OutputDirectory)

Write-Host 'XP3/TPM/EXE 분석을 시작합니다.'
Write-Host ("XP3: {0}" -f $archiveFullPath)
Write-Host ("TPM: {0}" -f $pluginFullPath)
Write-Host ("EXE: {0}" -f $executableFullPath)

$markers = @('xp3dec.pdb', 'TVPSetXP3ArchiveExtractionFilter', 'V2Link', 'V2Unlink', 'adlr')
$pluginHits = Get-AsciiMarkers $pluginFullPath $markers
$exeHits = Get-AsciiMarkers $executableFullPath $markers
if ($pluginHits.Count -gt 0) {
    Write-Host ("TPM 확인 문자열: {0}" -f ($pluginHits -join ', '))
}
else {
    Write-Host 'TPM에서 알려진 XP3 필터 문자열을 찾지 못했습니다.'
}
if ($exeHits.Count -gt 0) {
    Write-Host ("EXE 확인 문자열: {0}" -f ($exeHits -join ', '))
}

$archive = [IO.File]::ReadAllBytes($archiveFullPath)
if ($archive.Length -lt 32) {
    throw '파일이 XP3 헤더를 담기에는 너무 짧습니다.'
}
$expectedMagic = [byte[]](0x58, 0x50, 0x33, 0x0d, 0x0a, 0x20, 0x0a, 0x1a, 0x8b, 0x67, 0x01)
for ($i = 0; $i -lt $expectedMagic.Length; $i++) {
    if ($archive[$i] -ne $expectedMagic[$i]) {
        throw 'XP3 파일 헤더가 아닙니다.'
    }
}

$infoOffset = Read-U64 $archive 0x0b
if ($infoOffset -ge $archive.Length) {
    throw "XP3 인덱스 포인터가 범위를 벗어났습니다: $infoOffset"
}
if ($archive[[int]$infoOffset] -eq 0x80) {
    $indexOffset = Read-U64 $archive ($infoOffset + 9)
}
else {
    $indexOffset = $infoOffset
}
if ($indexOffset + 17 -gt $archive.Length) {
    throw "XP3 인덱스 위치가 범위를 벗어났습니다: $indexOffset"
}

$indexMethod = $archive[[int]$indexOffset]
$indexCompressedSize = Read-U64 $archive ($indexOffset + 1)
$indexOriginalSize = Read-U64 $archive ($indexOffset + 9)
$indexPayloadOffset = $indexOffset + 17
if ($indexPayloadOffset + $indexCompressedSize -gt $archive.Length) {
    throw 'XP3 인덱스 데이터가 파일 끝을 넘어갑니다.'
}
$indexPayload = Copy-ByteRange $archive $indexPayloadOffset $indexCompressedSize
if (($indexMethod -band 1) -ne 0) {
    $index = Expand-Zlib $indexPayload
}
else {
    $index = $indexPayload
}
if ($index.Length -ne $indexOriginalSize) {
    throw "XP3 인덱스 크기가 일치하지 않습니다: 실제 $($index.Length), 예상 $indexOriginalSize"
}

$entries = New-Object 'System.Collections.Generic.List[object]'
$position = [int64]0
while ($position -lt $index.Length) {
    $fileChunk = Read-Chunk $index $position $index.Length
    $position = $fileChunk.End
    if ($fileChunk.Tag -ne 'File') { continue }

    $subPosition = $fileChunk.DataOffset
    $infoChunk = $null
    $segmentsChunk = $null
    $adlrChunk = $null
    while ($subPosition -lt $fileChunk.End) {
        $subChunk = Read-Chunk $index $subPosition $fileChunk.End
        $subPosition = $subChunk.End
        if ($subChunk.Tag -eq 'info') { $infoChunk = $subChunk }
        if ($subChunk.Tag -eq 'segm') { $segmentsChunk = $subChunk }
        if ($subChunk.Tag -eq 'adlr') { $adlrChunk = $subChunk }
    }
    if ($null -eq $infoChunk -or $null -eq $segmentsChunk) {
        throw '파일 항목에 info 또는 segm 청크가 없습니다.'
    }
    if ($infoChunk.Length -lt 22) {
        throw 'info 청크가 너무 짧습니다.'
    }

    $infoData = $infoChunk.DataOffset
    $fileFlags = Read-U32 $index $infoData
    $originalSize = Read-U64 $index ($infoData + 4)
    $archiveSize = Read-U64 $index ($infoData + 12)
    $nameLength = Read-U16 $index ($infoData + 20)
    $nameByteLength = [int64]$nameLength * 2
    if (22 + $nameByteLength -gt $infoChunk.Length) {
        throw 'info 청크의 파일명이 범위를 벗어났습니다.'
    }
    $name = [Text.Encoding]::Unicode.GetString($index, [int]($infoData + 22), [int]$nameByteLength)
    $isProtected = (($fileFlags -band 0x80000000) -ne 0)
    $fileHash = [uint32]0
    if ($null -ne $adlrChunk -and $adlrChunk.Length -ge 4) {
        $fileHash = Read-U32 $index $adlrChunk.DataOffset
    }
    if ($isProtected -and $null -eq $adlrChunk) {
        throw "보호된 파일에 adlr 청크가 없습니다: $name"
    }

    $segments = New-Object 'System.Collections.Generic.List[object]'
    $segmentPosition = $segmentsChunk.DataOffset
    while ($segmentPosition -lt $segmentsChunk.End) {
        if ($segmentPosition + 28 -gt $segmentsChunk.End) {
            throw "segm 청크 길이가 28바이트 단위가 아닙니다: $name"
        }
        $segmentFlags = Read-U32 $index $segmentPosition
        $segmentArchiveOffset = Read-U64 $index ($segmentPosition + 4)
        $segmentOriginalSize = Read-U64 $index ($segmentPosition + 12)
        $segmentArchiveSize = Read-U64 $index ($segmentPosition + 20)
        $segmentPosition += 28
        if ($segmentArchiveOffset + $segmentArchiveSize -gt $archive.Length) {
            throw "파일 세그먼트가 아카이브 범위를 벗어났습니다: $name"
        }
        $segments.Add([pscustomobject]@{
            Flags         = $segmentFlags
            ArchiveOffset = $segmentArchiveOffset
            OriginalSize  = $segmentOriginalSize
            ArchiveSize   = $segmentArchiveSize
        })
    }

    $entries.Add([pscustomobject]@{
        Name          = $name
        Flags         = $fileFlags
        Protected     = $isProtected
        FileHash      = $fileHash
        OriginalSize  = $originalSize
        ArchiveSize   = $archiveSize
        Segments      = $segments.ToArray()
    })
}

$protectedCount = @($entries | Where-Object Protected).Count
Write-Host ("XP3 항목: {0}개 (보호됨: {1}개)" -f $entries.Count, $protectedCount)
Write-Host '복호화 방식 검증 중입니다. 검증이 끝나기 전에는 출력 파일을 만들지 않습니다.'

# Full preflight prevents an unknown protection method from leaving partial output.
$verified = New-Object 'System.Collections.Generic.List[object]'
$entryNumber = 0
foreach ($entry in $entries) {
    $entryNumber++
    $data = Get-EntryData $archive $entry
    $verified.Add([pscustomobject]@{ Entry = $entry; Data = $data })
    Write-Host ("검증 [{0}/{1}] {2}" -f $entryNumber, $entries.Count, $entry.Name)
}

$seenPaths = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
$fileCount = 0
$totalBytes = [int64]0
foreach ($item in $verified) {
    $outputPath = Get-SafeOutputPath $outputFullPath $item.Entry.Name
    if (-not $seenPaths.Add($outputPath)) {
        throw "중복되는 출력 경로가 있습니다: $outputPath"
    }
    $parent = [IO.Path]::GetDirectoryName($outputPath)
    if ($parent) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
    if ((Test-Path -LiteralPath $outputPath) -and -not $Force) {
        throw "출력 파일이 이미 존재합니다. 덮어쓰려면 -Force를 사용하세요: $outputPath"
    }
    [IO.File]::WriteAllBytes($outputPath, $item.Data)
    $fileCount++
    $totalBytes += $item.Data.Length
}

Write-Host ("범용 XP3 추출 완료: {0}개 파일, {1} bytes -> {2}" -f $fileCount, $totalBytes, $outputFullPath)
