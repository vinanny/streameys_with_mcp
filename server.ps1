# 网页和 MCP 共用这一个进程。分析只调用官方 ffmpeg / ffprobe，不改解码器。
$ErrorActionPreference = "Stop"
$Port = 8767
$Prefix = "http://127.0.0.1:$Port/"
$PublicDir = Join-Path $PSScriptRoot "public"
$TempRoot = Join-Path $env:TEMP "streameyes-mcp"
$Sessions = @{}
$Ffmpeg = $null
$Ffprobe = $null

$UnitTitle = @{
    "Sequence Parameter Set" = "序列参数集"
    "Sequence Parameter Set Extension" = "序列参数集扩展"
    "Picture Parameter Set" = "图像参数集"
    "Slice Header" = "片头"
}

function Fail([string]$Message) {
    throw "STREAMEYES:$Message"
}

function As-List($Value) {
    # 调用方会再用 @() 接住。这里直接把元素写进管道，不要再套一层。
    # Generic.List 不能写 @($list)，那会报参数类型不匹配。
    if ($null -eq $Value) { return @() }
    if ($Value -is [System.Array]) {
        foreach ($item in $Value) { $item }
        return
    }
    if ($Value -is [System.Collections.IList]) {
        foreach ($item in $Value) { $item }
        return
    }
    return $Value
}

function Has-Value($Value) {
    return $null -ne $Value -and "$Value" -ne ""
}

function Prop($Obj, [string]$Name) {
    if ($null -eq $Obj) { return $null }
    $p = $Obj.PSObject.Properties[$Name]
    if (-not $p) { return $null }
    return $p.Value
}

function As-Int64($Value) {
    if (-not (Has-Value $Value)) { return $null }
    $text = "$Value"
    if ($text -eq "N/A") { return $null }
    return [int64]$text
}

function As-Double($Value) {
    if (-not (Has-Value $Value)) { return $null }
    $text = "$Value"
    if ($text -eq "N/A") { return $null }
    return [double]$text
}

function Quote-CmdArg([string]$Value) {
    if ($null -eq $Value) { return '""' }
    if ($Value -match '[\s"]') {
        return '"' + ($Value.Replace('"', '\"')) + '"'
    }
    return $Value
}

function Find-Exe([string]$Name) {
    $cmd = Get-Command $Name -ErrorAction SilentlyContinue
    if (-not $cmd) { return $null }
    return $cmd.Source
}

function Invoke-Native([string]$Exe, [string[]]$ArgumentList) {
    if (-not (Test-Path -LiteralPath $Exe)) { Fail "没有找到 ffmpeg" }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $Exe
    $psi.Arguments = (($ArgumentList | ForEach-Object { Quote-CmdArg $_ }) -join " ")
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    [void]$proc.Start()
    # 两边同时读，避免 ffmpeg 把其中一边写满后卡住。
    $outTask = $proc.StandardOutput.ReadToEndAsync()
    $errTask = $proc.StandardError.ReadToEndAsync()
    try {
        $proc.WaitForExit()
        return @{
            ExitCode = $proc.ExitCode
            Stdout   = $outTask.Result
            Stderr   = $errTask.Result
        }
    } finally {
        $proc.Dispose()
    }
}

function Parse-Rate($Text) {
    if (-not (Has-Value $Text) -or "$Text" -eq "0/0" -or "$Text" -eq "N/A") { return $null }
    $parts = "$Text" -split "/"
    if ($parts.Count -eq 2) {
        $den = [double]$parts[1]
        if ($den -eq 0) { return $null }
        return [double]$parts[0] / $den
    }
    return As-Double $Text
}

function Format-Level($Level) {
    if (-not (Has-Value $Level)) { return $null }
    $n = [int]$Level
    if ($n -ge 10) {
        return "{0}.{1}" -f [Math]::Floor($n / 10), ($n % 10)
    }
    return "$n"
}

function Format-Chroma([string]$PixFmt) {
    if (-not $PixFmt) { return $null }
    if ($PixFmt.StartsWith("yuv420")) { return "4:2:0" }
    if ($PixFmt.StartsWith("yuv422")) { return "4:2:2" }
    if ($PixFmt.StartsWith("yuv444")) { return "4:4:4" }
    return $PixFmt
}

function Test-FullRange($Value) {
    $text = "$Value".ToLowerInvariant()
    return $text -eq "pc" -or $text -eq "jpeg"
}

function Read-Probe([string]$Path, [string]$FormatName) {
    # 临时文件没有 .h264 后缀时，Annex-B 只能靠 -f h264 认出来。
    $probeArgs = @("-hide_banner", "-loglevel", "error")
    if ($FormatName) { $probeArgs += @("-f", $FormatName) }
    $probeArgs += @(
        "-print_format", "json", "-show_format", "-show_streams",
        "-show_frames", "-show_packets", "-select_streams", "v:0", $Path
    )
    $run = Invoke-Native $Ffprobe $probeArgs
    $text = $run.Stdout
    if (-not $text -or -not $text.Trim().StartsWith("{")) {
        $preview = ""
        if ($text) { $preview = $text.Substring(0, [Math]::Min(120, $text.Length)) }
        Write-Host ("probe-bad exit={0} out={1} err={2} head={3}" -f $run.ExitCode, $(if ($text) { $text.Length } else { 0 }), $run.Stderr, $preview)
        Fail "无法解析这个文件"
    }
    try {
        $parsed = $text | ConvertFrom-Json
    } catch {
        Write-Host "probe-json $($_.Exception.Message)"
        Fail "无法解析这个文件"
    }
    # 同时要包和帧时，ffprobe 把它们合成 packets_and_frames，而不是两个数组。
    $packets = New-Object System.Collections.Generic.List[object]
    $frames = New-Object System.Collections.Generic.List[object]
    $mixed = $parsed.packets_and_frames
    if ($mixed) {
        foreach ($item in @(As-List $mixed)) {
            if ("$($item.type)" -eq "packet") { $packets.Add($item) }
            elseif ("$($item.type)" -eq "frame") { $frames.Add($item) }
        }
    } else {
        foreach ($item in @(As-List $parsed.packets)) { if ($null -ne $item) { $packets.Add($item) } }
        foreach ($item in @(As-List $parsed.frames)) { if ($null -ne $item) { $frames.Add($item) } }
    }
    return @{
        streams = @(As-List $parsed.streams)
        format  = $parsed.format
        packets = $packets.ToArray()
        frames  = $frames.ToArray()
    }
}

function Build-Index($Probe, [int64]$ByteOffset) {
    $streams = @(As-List $Probe.streams)
    if ($streams.Count -eq 0) { Fail "这个文件里没有视频" }
    $stream = $streams[0]
    $codec = [string](Prop $stream "codec_name")
    if ($codec -ne "h264") { Fail "这个文件里没有 H.264 视频" }

    $width = As-Int64 (Prop $stream "width")
    $height = As-Int64 (Prop $stream "height")
    $rawFrames = @(As-List $Probe.frames)
    if (-not $width -or -not $height -or $rawFrames.Count -eq 0) {
        Write-Host "index-bad codec=$codec width=$width height=$height frames=$($rawFrames.Count)"
        Fail "无法解析这个文件"
    }

    $pixFmt = [string](Prop $stream "pix_fmt")
    if (-not $pixFmt) { $pixFmt = [string](Prop $rawFrames[0] "pix_fmt") }
    $bits = As-Int64 (Prop $stream "bits_per_raw_sample")
    $fieldOrder = [string](Prop $stream "field_order")
    $interlaced = $fieldOrder -in @("tt", "bb", "tb", "bt")
    $fullRange = Test-FullRange (Prop $stream "color_range")

    $frames = New-Object System.Collections.Generic.List[object]
    $countI = 0
    $countP = 0
    $countB = 0
    $byteSum = [int64]0
    $hasTimestamps = $true
    $index = 0
    foreach ($frame in $rawFrames) {
        if ([int](Prop $frame "interlaced_frame") -eq 1) { $interlaced = $true }
        if (-not $fullRange) { $fullRange = Test-FullRange (Prop $frame "color_range") }
        $type = [string](Prop $frame "pict_type")
        if ($type -eq "I") { $countI++ }
        elseif ($type -eq "P") { $countP++ }
        elseif ($type -eq "B") { $countB++ }
        $bytes = As-Int64 (Prop $frame "pkt_size")
        if ($null -eq $bytes) { $bytes = [int64]0 }
        $byteSum += $bytes
        $rawOffset = As-Int64 (Prop $frame "pkt_pos")
        $pts = As-Int64 (Prop $frame "pts")
        $ptsTime = Prop $frame "pts_time"
        if ($null -eq $pts -or -not (Has-Value $ptsTime) -or "$ptsTime" -eq "N/A") { $hasTimestamps = $false }
        $displayOffset = $null
        if ($null -ne $rawOffset) { $displayOffset = $rawOffset + $ByteOffset }
        $frames.Add(([ordered]@{
            index    = $index
            type     = $type
            keyFrame = ([int](Prop $frame "key_frame")) -eq 1
            bytes    = $bytes
            offset   = $displayOffset
            pts      = $pts
            ptsTime  = $(if ($hasTimestamps -or (Has-Value $ptsTime)) { "$ptsTime" } else { $null })
        }))
        $index++
    }
    if (-not $hasTimestamps) {
        foreach ($frame in $frames) { $frame.ptsTime = $null }
    }

    $format = $Probe.format
    $formatName = [string](Prop $format "format_name")
    $duration = As-Double (Prop $stream "duration")
    if ($null -eq $duration) { $duration = As-Double (Prop $format "duration") }
    $frameRate = Parse-Rate (Prop $stream "avg_frame_rate")
    if ($null -eq $frameRate) { $frameRate = Parse-Rate (Prop $stream "r_frame_rate") }
    $level = Prop $stream "level"
    $average = $null
    if ($frames.Count -gt 0) { $average = [math]::Round($byteSum / $frames.Count, 1) }

    return @{
        AnnexB        = ($formatName -eq "h264")
        Width         = [int]$width
        Height        = [int]$height
        PixFmt        = $pixFmt
        Bits          = $bits
        Interlaced    = [bool]$interlaced
        FullRange     = [bool]$fullRange
        HasTimestamps = [bool]$hasTimestamps
        Frames        = $frames.ToArray()
        Packets       = @(As-List $Probe.packets)
        Summary       = [ordered]@{
            profile           = Prop $stream "profile"
            level             = $(if (Has-Value $level) { [int]$level } else { $null })
            levelText         = Format-Level $level
            chroma            = Format-Chroma $pixFmt
            pixFmt            = $pixFmt
            width             = [int]$width
            height            = [int]$height
            frameRate         = $frameRate
            duration          = $duration
            frameCount        = $frames.Count
            countI            = $countI
            countP            = $countP
            countB            = $countB
            averageFrameBytes = $average
            qpMin             = $null
            qpMax             = $null
            interlaced        = [bool]$interlaced
            fullRange         = [bool]$fullRange
        }
    }
}

function Copy-ByteRange([string]$Source, [string]$Dest, [int64]$Start, [int64]$End) {
    $length = $End - $Start + 1
    if ($length -le 0) { Fail "字节范围无效" }
    $input = [IO.File]::OpenRead($Source)
    try {
        if ($Start -ge $input.Length -or $End -ge $input.Length) { Fail "字节范围超出文件" }
        $input.Position = $Start
        $output = [IO.File]::Create($Dest)
        try {
            $buffer = New-Object byte[] 65536
            $left = $length
            while ($left -gt 0) {
                $take = [Math]::Min($buffer.Length, [int]$left)
                $read = $input.Read($buffer, 0, $take)
                if ($read -le 0) { break }
                $output.Write($buffer, 0, $read)
                $left -= $read
            }
        } finally {
            $output.Close()
        }
    } finally {
        $input.Close()
    }
}

function Get-Session([string]$SessionId) {
    if (-not (Has-Value $SessionId) -or -not $Sessions.ContainsKey($SessionId)) { Fail "还没有打开文件" }
    return $Sessions[$SessionId]
}

function Reset-Active($Session) {
    if ($Session.ActivePath -ne $Session.OriginalPath) {
        if ($Session.SlicePath -and (Test-Path -LiteralPath $Session.SlicePath)) {
            Remove-Item -LiteralPath $Session.SlicePath -Force -ErrorAction SilentlyContinue
        }
        $Session.SlicePath = $null
        $Session.ActivePath = $Session.OriginalPath
        $Session.ByteOffset = [int64]0
        $Session.Index = $Session.FullIndex
        $Session.Syntax = $null
    }
}

function New-IndexResponse($Session, $FrameStart, $FrameEnd) {
    $built = $Session.Index
    $frames = @($built.Frames)
    if ((Has-Value $FrameStart) -or (Has-Value $FrameEnd)) {
        if (-not (Has-Value $FrameStart) -or -not (Has-Value $FrameEnd)) { Fail "帧范围无效" }
        $start = [int]$FrameStart
        $end = [int]$FrameEnd
        if ($start -lt 0 -or $end -lt $start -or $start -ge $frames.Count) { Fail "帧范围无效" }
        $frames = @($frames | Where-Object { $_.index -ge $start -and $_.index -le $end })
        if ($frames.Count -eq 0) { Fail "帧范围无效" }
    }
    return [ordered]@{
        sessionId     = $Session.Id
        fileName      = $Session.FileName
        annexB        = [bool]$built.AnnexB
        hasTimestamps = [bool]$built.HasTimestamps
        summary       = $built.Summary
        frames        = @($frames)
    }
}

function Open-Stream($ToolArgs) {
    $path = Prop $ToolArgs "path"
    $content = Prop $ToolArgs "contentBase64"
    $fileName = Prop $ToolArgs "fileName"
    $hasPath = Has-Value $path
    $hasContent = Has-Value $content
    if ($hasPath -and $hasContent) { Fail "请只提供路径或文件内容" }
    if (-not $hasPath -and -not $hasContent) { Fail "无法打开文件" }

    $id = [guid]::NewGuid().ToString("n")
    $dir = Join-Path $TempRoot $id
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $media = Join-Path $dir "media.bin"
    $hint = $null
    $hintName = if ($hasPath) { [string]$path } else { [string]$fileName }
    $hintExt = [IO.Path]::GetExtension($hintName).ToLowerInvariant()
    if ($hintExt -in @(".h264", ".264")) { $hint = "h264" }
    try {
        if ($hasPath) {
            if (-not (Test-Path -LiteralPath $path)) { Fail "无法打开文件" }
            Copy-Item -LiteralPath $path -Destination $media -Force
            if (-not (Has-Value $fileName)) { $fileName = [IO.Path]::GetFileName($path) }
        } else {
            $clean = ("$content" -replace '\s', "")
            try {
                [IO.File]::WriteAllBytes($media, [Convert]::FromBase64String($clean))
            } catch {
                Fail "无法打开文件"
            }
            if (-not (Has-Value $fileName)) { $fileName = "未命名" }
        }
        $probe = Read-Probe $media $hint
        $built = Build-Index $probe 0
    } catch {
        Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
        throw
    }

    $session = @{
        Id           = $id
        FileName     = [string]$fileName
        Dir          = $dir
        OriginalPath = $media
        ActivePath   = $media
        FormatHint   = $hint
        SlicePath    = $null
        ByteOffset   = [int64]0
        FullIndex    = $built
        Index        = $built
        Syntax       = $null
    }
    $Sessions[$id] = $session
    return [ordered]@{
        sessionId = $id
        fileName  = $session.FileName
        annexB    = [bool]$built.AnnexB
    }
}

function Get-Index($ToolArgs) {
    $session = Get-Session (Prop $ToolArgs "sessionId")
    $frameStart = Prop $ToolArgs "frameStart"
    $frameEnd = Prop $ToolArgs "frameEnd"
    $byteStart = Prop $ToolArgs "byteStart"
    $byteEnd = Prop $ToolArgs "byteEnd"
    $hasFrame = (Has-Value $frameStart) -or (Has-Value $frameEnd)
    $hasByte = (Has-Value $byteStart) -or (Has-Value $byteEnd)
    if ($hasFrame -and $hasByte) { Fail "请只指定帧范围或字节范围" }

    if ($hasByte) {
        if (-not (Has-Value $byteStart) -or -not (Has-Value $byteEnd)) { Fail "字节范围无效" }
        $start = As-Int64 $byteStart
        $end = As-Int64 $byteEnd
        if ($null -eq $start -or $null -eq $end -or $start -lt 0 -or $end -lt $start) { Fail "字节范围无效" }
        # MP4 从中间切开就不是完整样本表，官方探测读不了，只接受 Annex-B。
        if (-not $session.FullIndex.AnnexB) { Fail "MP4 不支持按字节范围分析" }
        $slice = Join-Path $session.Dir "slice.bin"
        Copy-ByteRange $session.OriginalPath $slice $start $end
        try {
            $probe = Read-Probe $slice $session.FormatHint
            $built = Build-Index $probe $start
        } catch {
            if (Test-Path -LiteralPath $slice) { Remove-Item -LiteralPath $slice -Force -ErrorAction SilentlyContinue }
            throw
        }
        if ($session.SlicePath -and $session.SlicePath -ne $slice -and (Test-Path -LiteralPath $session.SlicePath)) {
            Remove-Item -LiteralPath $session.SlicePath -Force -ErrorAction SilentlyContinue
        }
        $session.SlicePath = $slice
        $session.ActivePath = $slice
        $session.ByteOffset = $start
        $session.Index = $built
        $session.Syntax = $null
        return New-IndexResponse $session $null $null
    }

    Reset-Active $session
    return New-IndexResponse $session $frameStart $frameEnd
}

function Get-FieldValue($Fields, [string]$Name) {
    foreach ($field in $Fields) {
        if ($field.name -eq $Name) { return [int64]$field.value }
    }
    return $null
}

function Close-TraceUnit($State) {
    # 状态放在哈希里改，避免嵌套函数写不回外层变量。
    if (-not $State.Keep -or $null -eq $State.Unit) { return }
    $unit = $State.Unit
    $fields = $unit.fields
    if ($unit.kind -eq "pps") {
        $id = Get-FieldValue $fields "pic_parameter_set_id"
        $init = Get-FieldValue $fields "pic_init_qp_minus26"
        if ($null -ne $id -and $null -ne $init) {
            $State.PpsQp["$id"] = $init
            $State.LastInit = $init
        }
    }
    $placed = $false
    if ($unit.kind -eq "slice" -and $null -ne $unit.frameIndex) {
        $nal = Get-FieldValue $fields "nal_unit_type"
        $ppsId = Get-FieldValue $fields "pic_parameter_set_id"
        $delta = Get-FieldValue $fields "slice_qp_delta"
        $key = "$($unit.frameIndex)"
        if ($null -ne $nal -and $nal -eq 5) { $State.IdrByFrame[$key] = $true }
        if (-not $State.SliceCount.ContainsKey($key)) { $State.SliceCount[$key] = 0 }
        $State.SliceCount[$key] = $State.SliceCount[$key] + 1
        if ($null -ne $delta -and -not $State.QpByFrame.ContainsKey($key)) {
            $init = 0
            if ($null -ne $ppsId -and $State.PpsQp.ContainsKey("$ppsId")) { $init = $State.PpsQp["$ppsId"] }
            elseif ($null -ne $State.LastInit) { $init = $State.LastInit }
            # 帧 QP 取片头：pic_init_qp_minus26 + 26 + slice_qp_delta。
            $State.QpByFrame[$key] = [int]($init + 26 + $delta)
        }
        if (-not $State.FrameNodes.ContainsKey($key)) {
            $frameNode = [ordered]@{
                title      = "第 $($unit.frameIndex) 帧"
                kind       = "frame"
                offset     = $unit.offset
                bytes      = $unit.bytes
                frameIndex = $unit.frameIndex
                children   = (New-Object System.Collections.Generic.List[object])
            }
            $State.FrameNodes[$key] = $frameNode
            $State.Output.Add($frameNode)
        }
        $State.FrameNodes[$key].children.Add($unit.node)
        $placed = $true
    }
    if (-not $placed) { $State.Output.Add($unit.node) }
    $State.Unit = $null
    $State.Keep = $false
}

function Parse-Trace([string]$Log, $Packets, $Frames, [int64]$ByteOffset) {
    $packetList = @(As-List $Packets)
    $frameByPos = @{}
    foreach ($frame in @(As-List $Frames)) {
        $raw = $null
        if ($null -ne $frame.offset) { $raw = [int64]$frame.offset - $ByteOffset }
        if ($null -ne $raw) { $frameByPos["$raw"] = $frame.index }
    }

    $state = @{
        PpsQp      = @{}
        LastInit   = $null
        Output     = (New-Object System.Collections.Generic.List[object])
        FrameNodes = @{}
        QpByFrame  = @{}
        IdrByFrame = @{}
        SliceCount = @{}
        PacketIndex = -1
        Packet     = $null
        Unit       = $null
        Keep       = $false
    }

    foreach ($rawLine in ($Log -split "`r?`n")) {
        if ($rawLine -notmatch '^\[trace_headers @[^\]]+\]\s?(.*)$') { continue }
        $line = $Matches[1].TrimEnd()
        if (-not $line) { continue }
        if ($line -match '^Packet:\s+(\d+)\s+bytes') {
            Close-TraceUnit $state
            $state.PacketIndex = [int]$state.PacketIndex + 1
            $packetIndex = $state.PacketIndex
            $pos = $null
            $size = [int64]$Matches[1]
            if ($packetIndex -ge 0 -and $packetIndex -lt $packetList.Count) {
                $pos = As-Int64 (Prop $packetList[$packetIndex] "pos")
                $packetSize = As-Int64 (Prop $packetList[$packetIndex] "size")
                if ($null -ne $packetSize) { $size = $packetSize }
            }
            $frameIndex = $null
            $display = $null
            if ($null -ne $pos) {
                $display = $pos + $ByteOffset
                if ($frameByPos.ContainsKey("$pos")) { $frameIndex = $frameByPos["$pos"] }
            }
            $state.Packet = @{ Offset = $display; Bytes = $size; FrameIndex = $frameIndex }
            continue
        }
        if ($line -match '^(\d+)\s+(.+?)\s+[01]+\s+=\s+(-?\d+)\s*$') {
            if ($state.Keep -and $null -ne $state.Unit) {
                $state.Unit.fields.Add(([ordered]@{
                    name  = $Matches[2].Trim()
                    value = [int64]$Matches[3]
                }))
            }
            continue
        }
        Close-TraceUnit $state
        if ($UnitTitle.ContainsKey($line)) {
            $kind = "other"
            if ($line -eq "Sequence Parameter Set") { $kind = "sps" }
            elseif ($line -eq "Sequence Parameter Set Extension") { $kind = "sps_ext" }
            elseif ($line -eq "Picture Parameter Set") { $kind = "pps" }
            elseif ($line -eq "Slice Header") { $kind = "slice" }
            $offset = $null
            $bytes = $null
            $frameIndex = $null
            if ($null -ne $state.Packet) {
                $offset = $state.Packet.Offset
                $bytes = $state.Packet.Bytes
                $frameIndex = $state.Packet.FrameIndex
            }
            $fields = New-Object System.Collections.Generic.List[object]
            $node = [ordered]@{
                title      = $UnitTitle[$line]
                kind       = $kind
                offset     = $offset
                bytes      = $bytes
                frameIndex = $frameIndex
                fields     = $fields
            }
            $state.Unit = @{
                kind       = $kind
                offset     = $offset
                bytes      = $bytes
                frameIndex = $frameIndex
                fields     = $fields
                node       = $node
            }
            $state.Keep = $true
        } else {
            # SEI 会把载荷逐字节打出来，树里只留参数集和片头。
            $state.Keep = $false
            $state.Unit = $null
        }
    }
    Close-TraceUnit $state
    $output = $state.Output
    $qpByFrame = $state.QpByFrame
    $idrByFrame = $state.IdrByFrame
    $sliceCount = $state.SliceCount

    $qpValues = @($qpByFrame.Values)
    $qpMin = $null
    $qpMax = $null
    if ($qpValues.Count -gt 0) {
        $qpMin = ($qpValues | Measure-Object -Minimum).Minimum
        $qpMax = ($qpValues | Measure-Object -Maximum).Maximum
    }
    $frameInfo = New-Object System.Collections.Generic.List[object]
    $keys = @($sliceCount.Keys + $qpByFrame.Keys + $idrByFrame.Keys | Select-Object -Unique)
    foreach ($key in ($keys | Sort-Object { [int]$_ })) {
        $qp = $null
        if ($qpByFrame.ContainsKey($key)) { $qp = $qpByFrame[$key] }
        $count = 0
        if ($sliceCount.ContainsKey($key)) { $count = $sliceCount[$key] }
        $frameInfo.Add(([ordered]@{
            index      = [int]$key
            qp         = $qp
            idr        = [bool]$idrByFrame.ContainsKey($key)
            sliceCount = $count
        }))
    }
    return [ordered]@{
        nodes  = $output
        qpMin  = $qpMin
        qpMax  = $qpMax
        frames = $frameInfo
    }
}

function Get-Syntax($ToolArgs) {
    $session = Get-Session (Prop $ToolArgs "sessionId")
    if ($null -ne $session.Syntax) { return $session.Syntax }
    $traceArgs = @("-hide_banner", "-loglevel", "info", "-nostdin")
    if ($session.FormatHint) { $traceArgs += @("-f", $session.FormatHint) }
    $traceArgs += @(
        "-i", $session.ActivePath, "-map", "0:v:0", "-c", "copy",
        "-bsf:v", "trace_headers", "-f", "null", "-"
    )
    $run = Invoke-Native $Ffmpeg $traceArgs
    $built = $session.Index
    # 包顺序和 trace_headers 的 Packet 行一致，偏移用同一次 ffprobe 的 pos。
    $syntax = Parse-Trace $run.Stderr $built.Packets $built.Frames $session.ByteOffset
    if ($syntax.nodes.Count -eq 0 -and $run.ExitCode -ne 0) { Fail "无法解析这个文件" }
    $session.Syntax = $syntax
    return $syntax
}

function Get-Bytes($ToolArgs) {
    $session = Get-Session (Prop $ToolArgs "sessionId")
    $offset = As-Int64 (Prop $ToolArgs "offset")
    $length = As-Int64 (Prop $ToolArgs "length")
    if ($null -eq $offset -or $offset -lt 0) { Fail "字节范围无效" }
    if ($null -eq $length -or $length -le 0) { $length = 256 }
    if ($length -gt 65536) { $length = 65536 }
    $file = [IO.File]::OpenRead($session.OriginalPath)
    $fileLength = $file.Length
    try {
        if ($offset -ge $fileLength) { Fail "字节范围超出文件" }
        $file.Position = $offset
        $count = [int]([Math]::Min($length, $fileLength - $offset))
        $buffer = New-Object byte[] $count
        $read = 0
        while ($read -lt $count) {
            $n = $file.Read($buffer, $read, $count - $read)
            if ($n -le 0) { break }
            $read += $n
        }
    } finally {
        $file.Close()
    }
    $sb = New-Object System.Text.StringBuilder
    for ($i = 0; $i -lt $read; $i += 16) {
        $n = [Math]::Min(16, $read - $i)
        [void]$sb.AppendFormat("{0:X8}  ", $offset + $i)
        $ascii = ""
        for ($j = 0; $j -lt 16; $j++) {
            if ($j -lt $n) {
                $b = $buffer[$i + $j]
                [void]$sb.AppendFormat("{0:X2} ", $b)
                if ($b -ge 32 -and $b -le 126) { $ascii += [char]$b } else { $ascii += "." }
            } else {
                [void]$sb.Append("   ")
            }
            if ($j -eq 7) { [void]$sb.Append(" ") }
        }
        [void]$sb.Append(" ")
        [void]$sb.AppendLine($ascii)
    }
    return [ordered]@{
        offset    = $offset
        length    = $read
        truncated = ($read -lt $length -and ($offset + $length) -gt $fileLength)
        hex       = $sb.ToString()
    }
}

function Get-Picture($ToolArgs) {
    $session = Get-Session (Prop $ToolArgs "sessionId")
    $built = $session.Index
    $index = As-Int64 (Prop $ToolArgs "index")
    if ($null -eq $index -or $index -lt 0 -or $index -ge $built.Frames.Count) { Fail "没有这一帧" }
    if ($built.PixFmt -ne "yuv420p" -or ($null -ne $built.Bits -and $built.Bits -ne 8)) {
        Fail "只支持 8 比特 4:2:0"
    }
    if ($built.Interlaced) { Fail "暂不支持场编码" }

    $out = Join-Path $session.Dir "frame.yuv"
    if (Test-Path -LiteralPath $out) { Remove-Item -LiteralPath $out -Force }
    # 逗号要转义，否则滤镜图会把 eq 的参数切开。
    $filter = "select=eq(n\,$index)"
    $pictureArgs = @("-hide_banner", "-loglevel", "error", "-nostdin", "-y")
    if ($session.FormatHint) { $pictureArgs += @("-f", $session.FormatHint) }
    $pictureArgs += @(
        "-i", $session.ActivePath, "-map", "0:v:0",
        "-vf", $filter, "-fps_mode", "passthrough", "-frames:v", "1", "-an",
        "-f", "rawvideo", "-pix_fmt", "yuv420p", $out
    )
    $run = Invoke-Native $Ffmpeg $pictureArgs
    if (-not (Test-Path -LiteralPath $out)) { Fail "无法解码这一帧" }
    $bytes = [IO.File]::ReadAllBytes($out)
    $expected = [int]($built.Width * $built.Height * 3 / 2)
    if ($bytes.Length -ne $expected -or $run.ExitCode -ne 0) { Fail "无法解码这一帧" }
    return [ordered]@{
        index       = [int]$index
        width       = $built.Width
        height      = $built.Height
        fullRange   = [bool]$built.FullRange
        i420Base64  = [Convert]::ToBase64String($bytes)
    }
}

function To-Json($Obj) {
    return ($Obj | ConvertTo-Json -Depth 12 -Compress)
}

function Tool-Result($Payload, [bool]$IsError) {
    $text = $Payload
    if ($Payload -isnot [string]) { $text = To-Json $Payload }
    return [ordered]@{
        content = @([ordered]@{ type = "text"; text = $text })
        isError = $IsError
    }
}

function Invoke-Tool([string]$Name, $ToolArgs) {
    switch ($Name) {
        "open_stream" { return Tool-Result (Open-Stream $ToolArgs) $false }
        "get_index" { return Tool-Result (Get-Index $ToolArgs) $false }
        "get_syntax" { return Tool-Result (Get-Syntax $ToolArgs) $false }
        "get_bytes" { return Tool-Result (Get-Bytes $ToolArgs) $false }
        "get_picture" { return Tool-Result (Get-Picture $ToolArgs) $false }
        default { Fail "没有这个工具" }
    }
}

function Get-ToolList {
    return @(
        [ordered]@{
            name = "open_stream"
            description = "打开一个 H.264 文件并建立会话。助手传 path，网页传 contentBase64。"
            inputSchema = [ordered]@{
                type = "object"
                properties = [ordered]@{
                    path = [ordered]@{ type = "string"; description = "本地文件路径" }
                    contentBase64 = [ordered]@{ type = "string"; description = "文件内容的 Base64" }
                    fileName = [ordered]@{ type = "string"; description = "显示用文件名" }
                }
            }
        },
        [ordered]@{
            name = "get_index"
            description = "返回流摘要和逐帧索引。帧范围含两端。字节范围只接受 Annex-B，也含两端。"
            inputSchema = [ordered]@{
                type = "object"
                properties = [ordered]@{
                    sessionId = [ordered]@{ type = "string" }
                    frameStart = [ordered]@{ type = "integer" }
                    frameEnd = [ordered]@{ type = "integer" }
                    byteStart = [ordered]@{ type = "integer" }
                    byteEnd = [ordered]@{ type = "integer" }
                }
                required = @("sessionId")
            }
        },
        [ordered]@{
            name = "get_syntax"
            description = "用 trace_headers 读取 SPS、PPS 和片头，并给出帧 QP。"
            inputSchema = [ordered]@{
                type = "object"
                properties = [ordered]@{ sessionId = [ordered]@{ type = "string" } }
                required = @("sessionId")
            }
        },
        [ordered]@{
            name = "get_bytes"
            description = "按文件偏移读取原始字节，供十六进制视图使用。"
            inputSchema = [ordered]@{
                type = "object"
                properties = [ordered]@{
                    sessionId = [ordered]@{ type = "string" }
                    offset = [ordered]@{ type = "integer" }
                    length = [ordered]@{ type = "integer" }
                }
                required = @("sessionId", "offset")
            }
        },
        [ordered]@{
            name = "get_picture"
            description = "解码指定帧，返回 8 比特 4:2:0 的 I420。"
            inputSchema = [ordered]@{
                type = "object"
                properties = [ordered]@{
                    sessionId = [ordered]@{ type = "string" }
                    index = [ordered]@{ type = "integer" }
                }
                required = @("sessionId", "index")
            }
        }
    )
}

function Handle-Mcp($Message) {
    $method = [string](Prop $Message "method")
    $id = Prop $Message "id"
    $hasId = $null -ne $id
    $params = Prop $Message "params"
    if ($method -eq "notifications/initialized" -or $method -like "notifications/*") {
        return @{ Notification = $true }
    }
    if (-not $hasId -and $method -eq "initialized") {
        return @{ Notification = $true }
    }
    try {
        $result = $null
        switch ($method) {
            "initialize" {
                $requested = [string](Prop $params "protocolVersion")
                $version = "2024-11-05"
                if ($requested -in @("2024-11-05", "2025-03-26", "2025-06-18")) { $version = $requested }
                $result = [ordered]@{
                    protocolVersion = $version
                    capabilities = [ordered]@{ tools = [ordered]@{ listChanged = $false } }
                    serverInfo = [ordered]@{ name = "streameyes"; version = "1.0.0" }
                }
            }
            "ping" { $result = [ordered]@{} }
            "tools/list" { $result = [ordered]@{ tools = @(Get-ToolList) } }
            "tools/call" {
                $name = [string](Prop $params "name")
                $arguments = Prop $params "arguments"
                try {
                    $result = Invoke-Tool $name $arguments
                } catch {
                    $text = $_.Exception.Message
                    if ($text -like "STREAMEYES:*") { $text = $text.Substring(11) }
                    else { $text = "无法解析这个文件" }
                    $result = Tool-Result $text $true
                }
            }
            default { throw "UNKNOWN" }
        }
        return @{
            Notification = $false
            Body = [ordered]@{ jsonrpc = "2.0"; id = $id; result = $result }
        }
    } catch {
        $code = -32603
        $text = "无法解析这个文件"
        if ("$($_.Exception.Message)" -eq "UNKNOWN") {
            $code = -32601
            $text = "没有这个方法"
        }
        return @{
            Notification = $false
            Body = [ordered]@{
                jsonrpc = "2.0"
                id = $id
                error = [ordered]@{ code = $code; message = $text }
            }
        }
    }
}

function Send-Bytes($Response, [int]$Status, [string]$ContentType, [byte[]]$Bytes) {
    $Response.StatusCode = $Status
    $Response.ContentType = $ContentType
    $Response.Headers["Cache-Control"] = "no-store"
    $Response.ContentLength64 = $Bytes.Length
    $Response.OutputStream.Write($Bytes, 0, $Bytes.Length)
    $Response.OutputStream.Close()
}

function Send-Text($Response, [int]$Status, [string]$ContentType, [string]$Text) {
    Send-Bytes $Response $Status $ContentType ([Text.Encoding]::UTF8.GetBytes($Text))
}

function Read-Body($Request) {
    $reader = New-Object IO.StreamReader($Request.InputStream, [Text.Encoding]::UTF8, $false, 1024, $true)
    try { return $reader.ReadToEnd() }
    finally { $reader.Dispose() }
}

function Serve-Static($Response, [string]$Relative) {
    $name = [IO.Path]::GetFileName($Relative)
    $path = Join-Path $PublicDir $name
    if (-not (Test-Path -LiteralPath $path)) {
        Send-Text $Response 404 "text/plain; charset=utf-8" "没有这个页面"
        return
    }
    $type = "application/octet-stream"
    switch ([IO.Path]::GetExtension($name).ToLowerInvariant()) {
        ".html" { $type = "text/html; charset=utf-8" }
        ".css" { $type = "text/css; charset=utf-8" }
        ".js" { $type = "text/javascript; charset=utf-8" }
    }
    Send-Bytes $Response 200 $type ([IO.File]::ReadAllBytes($path))
}

function Start-StreamEyesServer {
    $script:Ffmpeg = Find-Exe "ffmpeg"
    $script:Ffprobe = Find-Exe "ffprobe"
    if (-not $Ffmpeg -or -not $Ffprobe) {
        Write-Host "没有找到 ffmpeg"
        exit 1
    }
    New-Item -ItemType Directory -Path $TempRoot -Force | Out-Null
    $listener = New-Object System.Net.HttpListener
    $listener.Prefixes.Add($Prefix)
    try {
        $listener.Start()
    } catch {
        Write-Host "无法监听 $Prefix"
        exit 1
    }
    Write-Host "StreamEyes 正在监听 $Prefix"
    try {
        while ($listener.IsListening) {
            $context = $listener.GetContext()
            $request = $context.Request
            $response = $context.Response
            try {
                $path = $request.Url.AbsolutePath
                if ($request.HttpMethod -eq "OPTIONS") {
                    $response.StatusCode = 204
                    $response.Headers["Access-Control-Allow-Methods"] = "GET, POST, OPTIONS"
                    $response.Headers["Access-Control-Allow-Headers"] = "Content-Type, Accept, Mcp-Session-Id"
                    $response.OutputStream.Close()
                    continue
                }
                if ($path -eq "/mcp") {
                    if ($request.HttpMethod -ne "POST") {
                        Send-Text $response 405 "application/json; charset=utf-8" '{"jsonrpc":"2.0","error":{"code":-32601,"message":"请使用 POST"}}'
                        continue
                    }
                    $raw = Read-Body $request
                    try { $message = $raw | ConvertFrom-Json } catch {
                        Send-Text $response 400 "application/json; charset=utf-8" '{"jsonrpc":"2.0","id":null,"error":{"code":-32700,"message":"无法解析请求"}}'
                        continue
                    }
                    $handled = Handle-Mcp $message
                    if ($handled.Notification) {
                        $response.StatusCode = 202
                        $response.OutputStream.Close()
                        continue
                    }
                    $response.Headers["Mcp-Session-Id"] = "streameyes"
                    Send-Text $response 200 "application/json; charset=utf-8" (To-Json $handled.Body)
                    continue
                }
                if ($request.HttpMethod -ne "GET") {
                    Send-Text $response 405 "text/plain; charset=utf-8" "请使用 GET"
                    continue
                }
                if ($path -eq "/") { Serve-Static $response "index.html" }
                else { Serve-Static $response $path }
            } catch {
                Write-Host $_.Exception.Message
                try { Send-Text $response 500 "text/plain; charset=utf-8" "无法解析这个文件" } catch {}
            }
        }
    } finally {
        $listener.Stop()
        $listener.Close()
    }
}

if ($MyInvocation.InvocationName -ne ".") {
    Start-StreamEyesServer
}
