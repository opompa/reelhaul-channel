<#
  save-post.ps1 - ReelHaul's first post-type handler (the core loop of the future app, in miniature).

  What it does with one link:
    1. asks the download engine what the link is (metadata only first);
    2. if the engine has video formats, downloads the video the normal way;
    3. if the engine has none, works out whether the post is a PICTURE post and saves the pictures:
         instagram.com -> the image list inside the answer the engine already fetched
         tiktok.com    -> the imagePost list inside the page HTML the site serves
  Anonymous only: it sends no cookies and uses no account.

  Usage:
    tools\save-post.ps1 -Url https://www.instagram.com/p/BsOGulcndj-/
    tools\save-post.ps1 -Url https://www.tiktok.com/@tiktok/video/7715589198731939103 -OutDir scratch\downloads
    tools\save-post.ps1 -Url <link> -ReportJson      (one line of JSON at the end, for the app to read)
    tools\save-post.ps1 -Url <link> -Preview         (what it would fetch, with sizes; writes no media)
    tools\save-post.ps1 -Url <link> -Stream          (echo the engine's progress lines so a host app can show them)
    tools\save-post.ps1 -Url <playlist or channel link>            (saves the list into [Playlist title])
    tools\save-post.ps1 -Url <list link> -MaxItems 200             (raise or lower how many items a run takes)
    tools\save-post.ps1 -Url <list link> -NoPlaylist               (treat it as the one post the link points at)
    tools\save-post.ps1 -Url <link> -Cookies C:\path\cookies.txt   (send these cookies; ReelHaul's own file, never the browser's)

  Rules it obeys, learned the hard way today:
    - signed media addresses are used exactly as given: dropping or rewriting the size instruction in an
      Instagram address returns 403, and dropping the query from a TikTok address returns 403.
    - one picture per distinct address, keeping the variant with no size cap in its signature.
#>
param(
  [Parameter(Mandatory = $true)][string]$Url,
  [string]$OutDir = 'scratch\downloads',
  [string]$Engine = '',
  [string]$Cookies = '',
  [switch]$ReportJson,
  [switch]$WithSound,
  [switch]$Stream,
  [switch]$Preview,
  [switch]$ForceRedownload,
  [switch]$Playlist,
  [switch]$NoPlaylist,
  [int]$MaxItems = 50,
  [int]$MaxHeight = 0,
  [string]$Format = '',
  [string]$ThumbDir = '',
  [int]$StartItem = 1,
  [string]$NamePrefix = '',
  [switch]$Quiet
)

# native tools (the engine, curl, ffprobe) put progress and warnings on standard error. under Windows
# PowerShell 5.1 that becomes a terminating error when the preference is Stop, which killed the whole
# script on a routine "there is no video in this post" warning. failures here are detected by the exit
# code and by whether the file actually arrived, not by the preference.
$ErrorActionPreference = 'Continue'
$PSNativeCommandUseErrorActionPreference = $false
$ua = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/122.0.0.0 Safari/537.36'
$curl = 'C:\WINDOWS\system32\curl.exe'
# ReelHaul needs ffmpeg to fuse a separate video track and audio track into one file. A test, or a copy the app
# ships later, points both tools elsewhere with this variable. When ffmpeg is missing the engine chooses a
# single file that already carries its sound - lower quality, never silent - and the run says so out loud.
# ffmpeg, in the order the app itself uses (main.rs ffmpeg_path, changed 2026-12-05 step 6f): first the directory
# the app passes down - it hands the helper the very copy it chose, so a merge and a picture never disagree about
# which ffmpeg on this machine is the right one - then the copy the app owns under %LOCALAPPDATA%\ReelHaul\ffmpeg,
# then the usual machine places, then PATH. Step 6e measured the need: an installed build shipped ffmpeg beside its
# own exe and nothing on the app side knew to look there. The helper has no exe to be beside, so it does not try.
function Resolve-FfmpegDir {
  $cands = @()
  if ($env:REELHAUL_FFMPEG_DIR) { $cands += $env:REELHAUL_FFMPEG_DIR }
  if ($env:LOCALAPPDATA) { $cands += (Join-Path $env:LOCALAPPDATA 'ReelHaul\ffmpeg') }
  $cands += 'C:\FFMPEG\bin'
  $cands += 'C:\Program Files\ffmpeg\bin'
  foreach ($d in ($env:PATH -split ';')) { $t = "$d".Trim().TrimEnd('\'); if ($t) { $cands += $t } }
  foreach ($d in $cands) { if (Test-Path -LiteralPath (Join-Path $d 'ffmpeg.exe')) { return $d } }
  'C:\FFMPEG\bin'
}
$ffmpegDir = Resolve-FfmpegDir
$ffprobe = Join-Path $ffmpegDir 'ffprobe.exe'
$ffmpegPresent = Test-Path -LiteralPath (Join-Path $ffmpegDir 'ffmpeg.exe')
$fmtNote = ''
$root = (Resolve-Path '.').Path
if (-not $Engine) { $Engine = Join-Path $root 'scratch\engine\yt-dlp.exe' }
$out = if ([System.IO.Path]::IsPathRooted($OutDir)) { $OutDir } else { Join-Path $root $OutDir }
if (-not (Test-Path -LiteralPath $out)) { New-Item -ItemType Directory -Path $out -Force | Out-Null }
$host_ = ([System.Uri]$Url).Host
# Sign-in belongs to ReelHaul: this takes a cookies file the app or the person chose and never goes looking in
# a browser's own cookie store (Chrome keeps that database locked while it runs, so a borrowed cookie fails at
# the worst possible moment). With no file, or one with nothing usable in it, every call below stays anonymous
# and the reason is reported instead of left to guesswork.
$cookieFile = ''
$cookieNote = ''
if ($Cookies) {
  if (Test-Path -LiteralPath $Cookies -PathType Leaf) { $cookieFile = (Resolve-Path -LiteralPath $Cookies).Path }
  else { $cookieNote = 'the cookies file named here is not there, so this run stayed anonymous' }
}
$ck = if ($cookieFile) { @('--cookies', $cookieFile) } else { @() }
# YouTube now sets an "n challenge" that yt-dlp can only solve by running a JavaScript runtime, and
# yt-dlp permits deno by default alone. With no runtime the engine comes back with storyboards only
# and a video download fails with "No video formats found" (measured 2026-12-08 on engine build
# 2026.12.07.232651; the same download with --js-runtimes node succeeds). Find a runtime - on PATH,
# or bundled beside the engine - and permit it by name and full path, so the fix never depends on
# how the app's environment happens to be set up. When none is found the run stays as it was and
# the report says so, so the window can explain it instead of blaming the site.
$jsRuntime = ''
foreach ($jc in @('deno', 'node')) {
  $cmd = Get-Command $jc -EA SilentlyContinue
  if ($cmd -and $cmd.Source -and [System.IO.Path]::GetExtension($cmd.Source) -eq '.exe') { $jsRuntime = $jc + ':' + $cmd.Source; break }
}
if (-not $jsRuntime) {
  $engineDir = Split-Path $Engine -EA SilentlyContinue
  if ($engineDir) {
    foreach ($jc in @('deno', 'node')) {
      $jp = Join-Path $engineDir ($jc + '.exe')
      if (Test-Path -LiteralPath $jp) { $jsRuntime = $jc + ':' + $jp; break }
    }
  }
}
$jsRuntimeName = ''
if ($jsRuntime) { $jsRuntimeName = ($jsRuntime -split ':')[0]; $ck = @($ck) + @('--js-runtimes', $jsRuntime) }
$jsRuntimeNote = if ($jsRuntimeName) { '' } else { 'no JavaScript runtime (deno or node) was found on this PC, so YouTube video downloads may come back empty until one is installed' }
$ckCurl = if ($cookieFile) { @('--cookie', $cookieFile) } else { @() }
$cookieCount = 0
$cookieDomains = @()
if ($cookieFile) {
  $doms = New-Object System.Collections.Generic.HashSet[string]
  foreach ($cline in @(Get-Content -LiteralPath $cookieFile -EA SilentlyContinue)) {
    $t = "$cline".Trim()
    if (-not $t -or $t.StartsWith('#')) { continue }
    $cf = @($t -split "`t")
    if ($cf.Count -ge 7) { $cookieCount++; [void]$doms.Add(("$($cf[0])" -replace '^\.', '')) }
  }
  $cookieDomains = @($doms) | Sort-Object
  $coverHost = (@($cookieDomains | Where-Object { $host_ -eq $_ -or $host_.EndsWith(('.' + $_)) }).Count -gt 0)
  if ($cookieCount -eq 0) {
    $cookieNote = 'that cookies file has no tab-separated cookie lines; it is still handed to the engine, which may read it another way'
  } elseif (-not $coverHost) {
    $shown = (@($cookieDomains) | Select-Object -First 3) -join ', '
    $cookieNote = 'the cookies file covers ' + $shown + ', not this site, so a post that needs a sign-in still will not open'
  }
}
$started = Get-Date
$notes = New-Object System.Collections.Generic.List[string]
$saved = New-Object System.Collections.Generic.List[object]
$gate = ''
$throttle = ''
$unreadable = ''
$chosen = $null
$ladderRows = @()
$postId = ''        # the site's own id for this post: it is what lets two posts share a title

# Thumbnails are ordinary picture files in the folder the app names with -ThumbDir, never rows in its history
# table and never loose files in the user's download folder. A run without -ThumbDir simply keeps no pictures,
# and deleting the cache loses nothing but pictures. The app's own panel draws them from there.
$thumbsDir = ''
$thumbPath = ''
if ($ThumbDir) {
  try {
    if (-not (Test-Path -LiteralPath $ThumbDir)) { New-Item -ItemType Directory -Path $ThumbDir -Force | Out-Null }
    if (Test-Path -LiteralPath $ThumbDir -PathType Container) { $thumbsDir = (Resolve-Path -LiteralPath $ThumbDir).Path }
  } catch { $thumbsDir = '' }
}

function Save-Thumb {
  # takes the site's own list of pictures and keeps one as <post id>.jpg. The engine sorts these by how well it
  # thinks each suits a preview, so its order is trusted; a mid-size one is preferred because it is only ever
  # shown in a list row, and a failed picture fetch must never fail a download.
  param($ids, $thumbnails)
  if (-not $script:thumbsDir) { return '' }
  $id = ''
  foreach ($cand in @($ids)) { if ("$cand" -match '^[A-Za-z0-9_.\-]{4,120}$') { $id = "$cand"; break } }
  if (-not $id) { return '' }
  $cands = @($thumbnails | Where-Object { "$($_.format)" -eq 'jpg' -and $_.url })
  if (-not $cands.Count) { $cands = @($thumbnails | Where-Object { $_.url }) }
  if (-not $cands.Count) { return '' }
  $fit = @($cands | Where-Object { ($_.width -as [int]) -ge 320 -and ($_.width -as [int]) -le 720 })
  $pool = $cands
  if ($fit.Count) { $pool = $fit }
  $plain = @($pool | Where-Object { "$($_.url)" -notmatch '\?' })
  if ($plain.Count) { $pool = $plain }
  $pick = @($pool | Sort-Object { [int]($_.preference -as [int]) } -Descending | Select-Object -First 1)
  if (-not $pick.Count -or -not $pick[0].url) { return '' }
  $tmp = Join-Path $script:thumbsDir ($id + '.part')
  $curlExe = 'C:\WINDOWS\system32\curl.exe'
  $cookiesForCurl = @(Get-Variable -Name ckCurl -ValueOnly -EA SilentlyContinue)
  $args = @('-sS', '--fail', '--location', '--max-time', '25', '-o', $tmp)
  if ($cookiesForCurl.Count -gt 0 -and $cookiesForCurl[0] -and (Test-Path -LiteralPath $cookiesForCurl[0] -PathType Leaf)) { $args += @('-b', $cookiesForCurl[0]) }
  Remove-Item -LiteralPath $tmp -Force -EA SilentlyContinue
  $null = & $curlExe @($args + @("$($pick[0].url)")) 2>$null
  if (-not (Test-Path -LiteralPath $tmp -PathType Leaf) -or (Get-Item -LiteralPath $tmp).Length -le 1200) {
    Remove-Item -LiteralPath $tmp -Force -EA SilentlyContinue
    return ''
  }
  # a url ending .jpg is not a promise: the sized preview links come back as WebP whatever they are called, so
  # the file is named for the bytes it holds and the app reads the type off the name
  $head = @(Get-Content -LiteralPath $tmp -AsByteStream -TotalCount 12 -EA SilentlyContinue)
  $ext = '.jpg'
  if ($head.Count -ge 12 -and $head[0] -eq 0x52 -and $head[1] -eq 0x49 -and $head[2] -eq 0x46 -and $head[3] -eq 0x46 -and
      $head[8] -eq 0x57 -and $head[9] -eq 0x45 -and $head[10] -eq 0x42 -and $head[11] -eq 0x50) { $ext = '.webp' }
  elseif ($head.Count -ge 4 -and $head[0] -eq 0x89 -and $head[1] -eq 0x50 -and $head[2] -eq 0x4E -and $head[3] -eq 0x47) { $ext = '.png' }
  elseif ($head.Count -ge 3 -and $head[0] -eq 0x47 -and $head[1] -eq 0x49 -and $head[2] -eq 0x46) { $ext = '.gif' }
  Remove-Item -LiteralPath (Join-Path $script:thumbsDir ($id + '.jpg')) -Force -EA SilentlyContinue
  Remove-Item -LiteralPath (Join-Path $script:thumbsDir ($id + '.webp')) -Force -EA SilentlyContinue
  Remove-Item -LiteralPath (Join-Path $script:thumbsDir ($id + '.png')) -Force -EA SilentlyContinue
  Remove-Item -LiteralPath (Join-Path $script:thumbsDir ($id + '.gif')) -Force -EA SilentlyContinue
  $dest = Join-Path $script:thumbsDir ($id + $ext)
  Move-Item -LiteralPath $tmp -Destination $dest -Force
  return $dest
}
$mediaDir = ''      # the directory the files actually land in
$alreadySaved = ''  # set when a copy was found first, so nothing was fetched again
$savesAs = ''       # what the window promises before anyone presses Download

# Titles carry curly quotes, ellipses and emoji. Written as themselves they survive my own terminal but can
# arrive at the app as plain quote marks, which ends a JSON string early and the window then cannot read the
# answer at all (seen 2026-12-05 03:23: "Expected ',' or '}' after property value in JSON at position 1450"
# on a title that read  you searched "queer icon" and "yacht rock.").  Escaping every non-ascii character
# leaves nothing for any code page to reinterpret, and file names never contain a raw quote anyway.
function Json-Ascii([string]$s) {
  $sb = New-Object System.Text.StringBuilder
  foreach ($ch in "$s".ToCharArray()) {
    $code = [int]$ch
    if ($code -lt 32 -or $code -gt 126) { [void]$sb.Append('\u').Append(('{0:X4}' -f $code)) }
    else { [void]$sb.Append($ch) }
  }
  return $sb.ToString()
}
function Say([string]$m) { if (-not $Quiet) { Write-Output $m }; [void]$notes.Add($m) }
function Json([string]$path) {
  $t = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8)
  return ($t -replace '\\u002F', '/' -replace '\\u0026', '&' -replace '\\u0022', '"' -replace '\\u0025', '%' -replace '\\"', '"')
}
function Pixels([string]$file) {
  if (-not (Test-Path -LiteralPath $ffprobe)) { return '' }
  $o = & $ffprobe -v error -select_streams v:0 -show_entries stream=width,height -of default=noprint_wrappers=1 $file 2>&1 | ForEach-Object { "$_" }
  $dims = @($o | ForEach-Object { if ($_ -match '^(?:width|height)=(\d+)') { $Matches[1] } })
  return ($dims -join 'x')
}
# progress that a host application can read while we are still working: straight to standard output,
# not through the pipeline, so lines arrive as they happen instead of at the end
function Tell([string]$m) { [void]$notes.Add($m); if (-not $Quiet) { [Console]::Out.WriteLine($m) } }
function Probe-Pic([string]$u, [string]$referer) {
  # ask the content server how big the picture is without pulling it down
  $txt = ((& $curl -sS -I --max-time 25 -A $ua @ckCurl -H "referer: $referer" $u 2>&1 | ForEach-Object { "$_" }) -join "`n")
  $code = 0; $m = [regex]::Match($txt, '(?im)^HTTP/[0-9.]+ +(\d{3})'); if ($m.Success) { $code = [int]$m.Groups[1].Value }
  $len = [int64]0; $m = [regex]::Match($txt, '(?im)^content-length: *(\d+)'); if ($m.Success) { $len = [int64]$m.Groups[1].Value }
  if ($code -eq 200 -and $len -eq 0) {
    # a server that refuses HEAD still reports the full length in a one-byte range request
    $dump = [System.IO.Path]::GetTempFileName()
    try {
      $null = & $curl -sS -r 0-0 -o NUL -D $dump --max-time 25 -A $ua @ckCurl -H "referer: $referer" $u 2>&1
      $txt = [System.IO.File]::ReadAllText($dump, [System.Text.Encoding]::UTF8)
      $m = [regex]::Match($txt, '(?im)^content-range: *bytes +[0-9]+-[0-9]+/(\d+)'); if ($m.Success) { $len = [int64]$m.Groups[1].Value }
      $m = [regex]::Match($txt, '(?im)^HTTP/[0-9.]+ +(\d{3})'); if ($m.Success) { $code = [int]$m.Groups[1].Value }
    } finally { Remove-Item -LiteralPath $dump -Force -EA SilentlyContinue }
  }
  return [pscustomobject]@{ code = $code; bytes = $len }
}
function PickOnePerPicture([string[]]$urls) {
  $groups = [ordered]@{}
  foreach ($u in $urls) {
    if (-not $u) { continue }
    # two content servers can carry the same picture: key on the path, not on the host
    $path = ([regex]::Match($u, '^https?://[^/]+(/[^?]*)')).Groups[1].Value
    if (-not $groups.Contains($path)) { $groups[$path] = New-Object System.Collections.Generic.List[string] }
    $groups[$path].Add($u)
  }
  $picked = New-Object System.Collections.Generic.List[string]
  foreach ($path in $groups.Keys) {
    $list = $groups[$path]
    $nocap = @($list | Where-Object { $_ -notmatch '_s\d+x\d+' })
    if ($nocap.Count -gt 0) { $picked.Add($nocap[0]) } else { $picked.Add($list[0]) }
  }
  return $picked
}
# Naming follows PART 4 E: the title plus the site's own id. Titles-only naming is what the app the user
# already pays for does, and on this PC that produced 474 files renamed "title (1)" through "title (474)"
# in one channel because the uploader repeats its own titles. The id makes that impossible.
function Clean-Name([string]$text, [int]$max = 96) {
  # Windows bans these characters in a name, and a name may not end in a dot or a space
  $t = ($text -replace '[\\/:*?"<>|\x00-\x1f]', ' ') -replace '\s{2,}', ' '
  $t = $t.Trim().TrimEnd('.', ' ')
  if (-not $t) { return 'post' }
  if ($t.Length -gt $max) { $t = $t.Substring(0, $max).TrimEnd('.', ' ') }
  return $t
}
function Id-From($meta, [string]$url) {
  if ($meta -and $meta.id) { return ("$($meta.id)" -replace '[^\w.\-]', '') }
  # no id from the engine: the last real segment of the link is the shortcode or the number
  $segs = @(@([System.Uri]$url).AbsolutePath -split '/') | Where-Object { $_ }
  if ($segs.Count -gt 0) { return "$($segs[-1])" -replace '[^\w.\-]', '' }
  return ''
}
function Target-Base([string]$dir, [string]$title, [string]$id) {
  # a run that is one item of a list carries that item's place in the list in front of the title, so a nested
  # call does not have to know it is part of a list. illegal characters are stripped before anything is used.
  if ($NamePrefix) { $title = ('{0}{1}' -f ($NamePrefix -replace '[\\/:*?"<>|]', ''), $title) }
  $t = Clean-Name $title
  if ($t -eq 'post' -and -not $id) { $t = ('post-{0}' -f (Get-Date).ToString('yyyyMMdd-HHmmss')) }
  if ($id) { return (Join-Path $dir ('{0} ({1})' -f $t, $id)) }
  return (Join-Path $dir $t)
}
function Unique-Path([string]$base) {
  # a collision never overwrites. the check has to look at the name with an extension on it too: the file
  # in the way is "Title (id).jpg" while the name being planned is "Title (id)"
  if (-not (Test-Path -LiteralPath $base) -and @(Existing-Copies $base).Count -eq 0) { return $base }
  for ($i = 1; $i -lt 2000; $i++) {
    $alt = ('{0} ({1})' -f $base, $i)
    if (-not (Test-Path -LiteralPath $alt) -and @(Existing-Copies $alt).Count -eq 0) { return $alt }
  }
  return $base
}
function Existing-Copies([string]$base) {
  # same base name, any extension: that is what "already saved" means here
  $dir = Split-Path -Parent $base
  $leaf = Split-Path -Leaf $base
  if (-not (Test-Path -LiteralPath $dir)) { return @() }
  # BaseName rather than a -Filter wildcard: titles are full of [ and ] and those are wildcard characters
  return @(Get-ChildItem -LiteralPath $dir -File -EA SilentlyContinue | Where-Object { $_.BaseName -eq $leaf })
}
# The one place the answer is built. Both the single-post path and the list path call it, because a host app
# reading this must never see two different shapes for the same question. Extra fields go in as a hashtable so
# the list path can add playlist facts without inventing a second report.
function Emit-Report([string]$dir, [hashtable]$extra) {
  if (-not $ReportJson) { return }
  $secs = [Math]::Round(((Get-Date) - $started).TotalSeconds, 1)
  $sum = 0; foreach ($s in $saved) { $sum += $s.bytes }
  # PowerShell 7.7 on this host throws "Argument types do not match" from ConvertTo-Json when given an
  # array of custom objects; .ToArray() on the list produces a form it accepts.
  $report = @{
    url             = $Url
    site            = $host_
    mode            = $(if ($Preview) { 'preview' } else { 'save' })
    title           = $(if ($meta -and $meta.title) { "$($meta.title)" } else { '' })
    uploader        = $(if ($meta -and $meta.uploader) { "$($meta.uploader)" } else { '' })
    duration        = $(if ($meta) { [int]$meta.duration } else { 0 })
    files           = $saved.ToArray()
    chosen          = $chosen
    ladder          = $ladderRows
    id              = $postId
    folder          = $dir
    saves_as        = $savesAs
    already_saved   = ($alreadySaved -ne '')
    sizes_partly_unknown = (@($saved | Where-Object { $_.estimated -and $_.bytes -eq 0 }).Count -gt 0)
    total_bytes     = $sum
    seconds         = $secs
    gated           = ($gate -ne '')
    gate_note       = $gate
    throttled       = ($throttle -ne '')
    throttle_note   = $throttle
    unreadable      = ($unreadable -ne '')
    unreadable_note = $unreadable
    engine_warnings = $warn
    cookies_used    = $cookieCount
    cookies_note    = $cookieNote
    js_runtime      = $jsRuntimeName
    js_runtime_note = $jsRuntimeNote
    max_height      = $MaxHeight
    format          = $Format
    ffmpeg_present  = $ffmpegPresent
    ffmpeg_note     = $fmtNote
    thumb_path      = $thumbPath
  }
  if ($extra) { foreach ($k in $extra.Keys) { $report[$k] = $extra[$k] } }
  Write-Output (Json-Ascii ($report | ConvertTo-Json -Compress -Depth 6))
}

function Report-Already($files) {
  # the user's rule: a link already saved is reported, not quietly fetched a second time
  $dir = $files[0].DirectoryName
  $script:mediaDir = $dir
  $script:alreadySaved = $files[0].Name
  foreach ($f in $files) {
    [void]$saved.Add([pscustomobject]@{ file = $f.Name; bytes = $f.Length; pixels = ''; kind = 'already'; estimated = $false })
  }
  Say ("  this link was saved before: {0} file(s) already in {1}" -f $files.Count, $dir)
  Say '  nothing was fetched again. pass -ForceRedownload to fetch it anyway.'
}
function Save-Pics($picked, [string]$referer) {
  $list = @($picked)
  # a slideshow means one size probe per picture. twelve slow probes back to back is what makes a lookup
  # stall, so measuring has a budget: past it a size is reported as unknown instead of holding the answer.
  $probeDeadline = $started.AddSeconds(18)
  $base = Target-Base $out $meta.title $postId
  if ($list.Count -eq 1) {
    $seen = Existing-Copies $base
    if ($seen.Count -gt 0 -and -not $ForceRedownload) { Report-Already $seen; return }
    $targetDir = $out
    $leaf = Split-Path -Leaf (Unique-Path $base)
  } else {
    # several pictures from one link need a folder of their own: twelve files loose in the user's
    # folder named "Title.jpg, Title (1).jpg …" is what titles-only naming leaves behind
    $inside = @(Get-ChildItem -LiteralPath $base -File -EA SilentlyContinue)
    if ($inside.Count -gt 0 -and -not $ForceRedownload) { Report-Already $inside; return }
    $targetDir = Unique-Path $base
    $leaf = ''
    if (-not $Preview) { $null = New-Item -ItemType Directory -Force -Path $targetDir | Out-Null }
  }
  $script:mediaDir = $targetDir
  $n = 0
  foreach ($u in $list) {
    $n++
    $ext = 'img'
    if ($u -match '\.jpe?g') { $ext = 'jpg' } elseif ($u -match '\.png') { $ext = 'png' } elseif ($u -match '\.webp') { $ext = 'webp' }
    $name = if ($leaf) { "$leaf.$ext" } else { ('{0:D2}.{1}' -f $n, $ext) }
    if ($Preview) {
      if ((Get-Date) -ge $probeDeadline) {
        Say ("    picture $n : the site is being slow, so its size is not measured. it will still be saved.")
        [void]$saved.Add([pscustomobject]@{ file = $name; bytes = 0; pixels = ''; kind = 'photo'; estimated = $true })
        continue
      }
      $probe = Probe-Pic $u $referer
      if ($probe.code -eq 200 -and $probe.bytes -gt 0) {
        Say ("    picture $n : would save {0}  {1:N0} bytes" -f $name, $probe.bytes)
        [void]$saved.Add([pscustomobject]@{ file = $name; bytes = $probe.bytes; pixels = ''; kind = 'photo'; estimated = $true })
      } else {
        Say ("    picture $n : the site refused this address (HTTP {0})" -f $probe.code)
      }
      continue
    }
    $file = Join-Path $targetDir $name
    $cargs = @('-sS', '-L', '-o', $file, '-w', '%{http_code} %{size_download} %{content_type}', '-A', $ua, '-H', "referer: $referer", '-H', 'accept: image/avif,image/webp,image/*,*/*;q=0.8', '--max-time', '60') + $ckCurl + @($u)
    $r = ((& $curl @cargs 2>&1 | ForEach-Object { "$_" }) -join ' ')
    $parts = $r -split ' '
    $code = 0; [void][int]::TryParse($parts[0], [ref]$code)
    if (-not (Test-Path -LiteralPath $file)) { Say "    picture $n : HTTP $code, nothing written"; continue }
    $item = Get-Item -LiteralPath $file
    if ($code -ne 200 -or $item.Length -lt 800) { Remove-Item -LiteralPath $file -Force; Say "    picture $n : HTTP $code, refused"; continue }
    $px = Pixels $file
    Say ("    picture $n : saved {0}  {1:N0} bytes  {2}" -f $item.Name, $item.Length, $px)
    [void]$saved.Add([pscustomobject]@{ file = $item.Name; bytes = $item.Length; pixels = $px; kind = 'photo'; estimated = $false })
  }
}

Say ("link   : " + $Url)
Say ("site   : " + $host_)
$audioOnly = 0

# ---- 0. is this a list of posts rather than one post? ----
# A bare playlist or channel link used to be handed to the engine whole: no numbering, no folder of its own,
# and however many hundred items the site felt like returning. E settled the shape: a bracketed folder named
# after the list, holding 001. Title (id).ext in the site's own order. A link is taken as a list when it is
# shaped like one - a playlist address, an account root, an instagram username - or when -Playlist says so.
# -NoPlaylist forces the single-post path, which is what "just this one video" will use later.
# What decides it is the shape of the address, not the presence of a word in it: a watch link that carries a
# list along with it still points at one video, and a tiktok address with /video/<id> after the handle is one
# post, not the account. Reading only "does it contain @handle" is what sent a single TikTok post down the
# list path and made the first window case run past its time limit.
function Looks-Like-List([string]$u) {
  try { $uri = [System.Uri]$u } catch { return $false }
  $h = "$($uri.Host)".ToLower()
  $p = "$($uri.AbsolutePath)"
  $q = "$($uri.Query)".ToLower()
  $segs = @($p.Split('/') | Where-Object { $_ })
  if ($h -match 'youtube') {
    if ($p -match '/playlist' -or $q -match '(^|&)list=') { return ($p -notmatch '/watch') }
    if ($segs.Count -ge 1 -and $segs[0] -match '^@') { return $true }
    if ($segs.Count -ge 2 -and ($segs[0] -eq 'channel' -or $segs[0] -eq 'user' -or $segs[0] -eq 'c')) { return $true }
    return $false
  }
  if ($h -match 'tiktok') {
    if ($segs.Count -ge 1 -and $segs[0] -match '^@') {
      return ($segs.Count -le 1 -or ($segs.Count -eq 2 -and "$($segs[1])".ToLower() -eq 'video'))
    }
    return $false
  }
  if ($h -match 'instagram') {
    if ($segs.Count -eq 0) { return $false }
    return ("$($segs[0])".ToLower() -notin @('p','reel','reels','tv','stories','explore','accounts'))
  }
  return ($p -match '/playlist' -or $q -match '(^|&)list=')
}

$looksLikeList = [bool]$Playlist -or ((-not $NoPlaylist) -and (Looks-Like-List $Url))

# A YouTube channel root (@handle, /channel/ID, /user/X, /c/name) answers as the channel's own tabs -
# "Videos", "Shorts" - rather than the posts inside them, which made a followed creator look like two
# empty folders. Pointing the flat read at the Videos tab is what turns a channel into a feed of the
# creator's newest posts.
if ($looksLikeList -and $Url -match '(?i)youtube') {
  try {
    $u2 = [System.Uri]$Url
    $segs2 = @($u2.AbsolutePath.Split('/') | Where-Object { $_ })
    $isRoot = ($segs2.Count -ge 1 -and $segs2[0] -match '^@') -or
              ($segs2.Count -eq 2 -and ($segs2[0] -eq 'channel' -or $segs2[0] -eq 'user' -or $segs2[0] -eq 'c'))
    $hasTab = $segs2.Count -ge 2 -and ($segs2[1] -in @('videos', 'shorts', 'streams', 'playlists', 'community'))
    if ($isRoot -and -not $hasTab) {
      $Url = $u2.AbsoluteUri.TrimEnd('/') + '/videos'
      Say ("  a channel root lists its own tabs, so reading the Videos tab instead")
    }
  } catch { }
}

if ($looksLikeList) {
  $cap = if ($MaxItems -gt 0) { $MaxItems } else { 50 }
  $from = if ($StartItem -gt 0) { $StartItem } else { 1 }
  $to = $from + $cap - 1
  Say ("  asking the site for items $from to $to of this list")
  # -J (one document for the whole list) and not -j (one document per item): the list title and the item
  # count only exist in the single document, and reading the per-item form is what made a channel look like
  # one post and set the engine chewing through the whole channel.
  $flatRaw = & $Engine @ck --flat-playlist --playlist-items "$from-$to" --socket-timeout 20 -J $Url 2>&1 | ForEach-Object { "$_" }
  $flatLine = (@($flatRaw | Where-Object { $_.TrimStart().StartsWith('{') }) | Select-Object -First 1)
  $flatWarn = (@($flatRaw | Where-Object { $_ -match '^(ERROR|WARNING)' }) -join ' | ')
  if ($flatWarn -match "(?i)not granting access|rate.?limit|too many requests|http 429|\b429\b|temporarily blocked|ip address is blocked|blocked from accessing") {
    $throttle = 'the site is refusing anonymous lookups right now: this usually clears within a few minutes'
  }
  if ($flatWarn -match "(?i)private|login required|sign in") {
    $gate = 'the site gated this list: a signed-in session is needed'
  }
  $flat = $null
  if ($flatLine) { try { $flat = $flatLine | ConvertFrom-Json -EA Stop } catch { Say '    the list answer was not readable as data' } }

  $entries = @()
  $listTitle = ''; $listTotal = -1; $listId = ''
  if ($flat) {
    if ($flat.entries) { $entries = @($flat.entries) }
    $listTitle = "$(if ($flat.title) { $flat.title } elseif ($flat.channel) { $flat.channel } elseif ($flat.uploader) { $flat.uploader } else { '' })"
    $listId = "$(if ($flat.id) { $flat.id } else { '' })"
    # -1 means the site would not say how long the list is, which is not the same as saying it is empty or
    # as long as the handful of items this call asked for.
    $listTotal = [int]$flat.n_entries
    if ($listTotal -le 0 -and $flat.playlist_count) { $listTotal = [int]$flat.playlist_count }
    if ($listTotal -le 0) { $listTotal = -1 }
  }
  if (-not $entries) {
    # belt and braces: some sites answer as one document per item instead. each line that parses as an item
    # with an address is an entry, so a list still reads as a list.
    $gathered = New-Object System.Collections.Generic.List[object]
    foreach ($line in $flatRaw) {
      $t = "$line".TrimStart()
      if (-not $t.StartsWith('{')) { continue }
      try { $one = $t | ConvertFrom-Json -EA Stop } catch { continue }
      if ($one.entries) { $entries = @($one.entries); if ($one.title) { $listTitle = "$($one.title)" }; if ($one.id) { $listId = "$($one.id)" }; break }
      if ($one.url -or $one.webpage_url -or ($one.id -and $host_ -match 'youtube')) { [void]$gathered.Add($one) }
    }
    if (-not $entries -and $gathered.Count -gt 0) { $entries = @($gathered.ToArray()) }
  }

  # an address can carry a list while pointing at one video inside it. if the site returned no items, this is
  # just a video, and the normal path below handles it.
  if ($entries.Count -eq 0) {
    Say '  the site returned no list of items: treating it as a single post'
  } else {
    if ($listId) { $postId = $listId }
    $leafTitle = Clean-Name $listTitle 80
    if (-not $leafTitle) { $leafTitle = Clean-Name $host_ 40 }
    $folderBase = Join-Path $out ('[' + $leafTitle + ']')
    if ((Test-Path -LiteralPath $folderBase) -and -not (Test-Path -LiteralPath $folderBase -PathType Container)) {
      $folderBase = Unique-Path $folderBase
    }
    # the same list keeps the same folder, so a second run that raises -MaxItems adds the next items rather
    # than making a second copy of the whole list beside it.
    if (-not (Test-Path -LiteralPath $folderBase)) { New-Item -ItemType Directory -Path $folderBase -Force | Out-Null }
    $listDir = $folderBase
    $folderName = Split-Path -Leaf $listDir
    Say ("  list title : " + $listTitle)
    if ($listTotal -gt 0) { Say ("  list holds : $listTotal post(s)   reading: " + $entries.Count) }
    else { Say ("  list holds : the site would not say   reading: " + $entries.Count) }
    Say ("  saving into: " + $folderName)

    $n = 0
    foreach ($e in $entries) {
      $n += 1
      $iT = Clean-Name "$(if ($e.title) { $e.title } else { 'item' })" 88
      $iId = "$(if ($e.id) { $e.id } else { '' })"
      $iUrl = "$(if ($e.url) { $e.url } elseif ($e.webpage_url) { $e.webpage_url } else { '' })"
      if (-not $iUrl -and $iId -and $host_ -match 'youtube') { $iUrl = 'https://www.youtube.com/watch?v=' + $iId }
      if (-not $iUrl) { Say ("    item $n : the site gave no address for it, skipped"); continue }

      # the number in front of the title is the item's own place in the list, not a count of what this run
      # happened to fetch, so a second run that asks for the next items does not renumber the folder.
      $stem = ('{0:D3}. {1}' -f ($from + $n - 1), $iT)
      if ($iId) { $stem += ' (' + $iId + ')' }
      # a filter would read the brackets in a title as a wildcard, so names are matched by plain prefix
      $have = @(Get-ChildItem -LiteralPath $listDir -File -EA SilentlyContinue |
        Where-Object { $_.Name.StartsWith($stem + '.', [System.StringComparison]::OrdinalIgnoreCase) -or $_.Name -eq $stem })
      if ($have.Count -gt 0 -and -not $ForceRedownload) {
        foreach ($h in $have) {
          [void]$saved.Add([pscustomobject]@{ file = $h.Name; bytes = $h.Length; pixels = ''; kind = 'already'; estimated = $false })
        }
        Say ("    item $n : already there - " + $have[0].Name + '  ' + ('{0:N0}' -f $have[0].Length) + ' bytes')
        continue
      }
      if ($Preview) {
        $dur = [int]$e.duration
        Say ("    item $n : would save " + $stem + '.(ext)   ' + $(if ($dur) { 'length ' + $dur + ' s' } else { 'length not given by the site' }))
        # a list cannot quote a size, and it cannot know yet whether this item is a video or a set of photos:
        # that only shows up when the item is fetched. the length is the one real number the site gives.
        [void]$saved.Add([pscustomobject]@{ file = ($stem + '.*'); bytes = 0; pixels = ''; kind = 'item'; estimated = $true; duration = $dur })
        continue
      }
      Say ("    item $n of " + $entries.Count + ': fetching')
      $tpl = Join-Path $listDir ($stem + '.%(ext)s')
      # the engine's own percentages are what make a long item visibly move, so they are kept here and passed on
      # the same way the single-video path passes them. yt-dlp restarts its percent for every stream it pulls
      # (the picture, then the sound), so the host has to add the pieces together rather than trust one run.
      $rc = & $Engine @ck --ffmpeg-location $ffmpegDir --newline --ignore-no-formats-error -o $tpl $iUrl 2>&1 | ForEach-Object { $l = "$_"; if ($l -match '^\[(download|Merger)\]') { Tell $l }; $l }
      $code = $LASTEXITCODE
      $got = @(Get-ChildItem -LiteralPath $listDir -File -EA SilentlyContinue |
        Where-Object { $_.Name.StartsWith($stem + '.', [System.StringComparison]::OrdinalIgnoreCase) -and $_.LastWriteTime -ge $started })
      if ($got.Count -eq 0) {
        # a tiktok account's feed and an instagram profile are full of photo posts, and the engine's video
        # path has nothing to fetch for those. rather than copy the picture logic into this branch, the item
        # is handed back to this same script with its list number in front, which is what the single-post
        # path already knows how to do. -NoPlaylist stops that call from mistaking its own item for a list.
        $noVideo = (@($rc | Where-Object { $_ -match '(?i)no video formats' }) | Select-Object -First 1)
        if ($noVideo) {
          Say '    this post has no video: running the picture route on it'
          $selfShell = Join-Path $PSHOME 'pwsh.exe'
          if (-not (Test-Path -LiteralPath $selfShell)) { $selfShell = 'powershell.exe' }
          $selfArgs = @('-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass','-File', $PSCommandPath,
                        '-Url', $iUrl, '-OutDir', $listDir, '-NoPlaylist', '-Engine', $Engine,
                        '-ReportJson', '-Quiet', '-Cookies', $cookieFile,
                        '-NamePrefix', ('{0:D3}. ' -f ($from + $n - 1)))
          if ($WithSound) { $selfArgs += '-WithSound' }
          if ($ForceRedownload) { $selfArgs += '-ForceRedownload' }
          $selfOut = & $selfShell @selfArgs 2>&1 | ForEach-Object { "$_" }
          $selfCode = $LASTEXITCODE
          $selfJson = (@($selfOut | Where-Object { $_.TrimStart().StartsWith('{') }) | Select-Object -Last 1)
          $sub = $null
          if ($selfJson) { try { $sub = $selfJson | ConvertFrom-Json -EA Stop } catch { $sub = $null } }
          if ($sub -and @($sub.files).Count -gt 0) {
            $subLeaf = ''
            if ($sub.folder -and ("$($sub.folder)" -ne "$listDir")) { $subLeaf = (Split-Path -Leaf "$($sub.folder)") + '\' }
            foreach ($sf in @($sub.files)) {
              $sz = [int64]$sf.bytes
              [void]$saved.Add([pscustomobject]@{ file = ($subLeaf + "$($sf.file)"); bytes = $sz; pixels = "$($sf.pixels)"; kind = "$($sf.kind)"; estimated = [bool]$sf.estimated })
              Say ('    item ' + $n + ' : saved ' + $subLeaf + $sf.file + '  ' + ('{0:N0}' -f $sz) + ' bytes  ' + "$($sf.pixels)")
            }
            if ($sub.already_saved) { Say ("    item $n : " + $(if ($sub.saves_as) { $sub.saves_as } else { 'already there' })) }
          } else {
            $why2 = (@($selfOut | Where-Object { $_ -match '^(ERROR|WARNING)' }) | Select-Object -First 1)
            Say ("    item $n : its pictures did not arrive either (exit $selfCode)" + $(if ($why2) { '  ' + $why2 } else { '' }))
          }
          continue
        }
        $why = (@($rc | Where-Object { $_ -match '^(ERROR|WARNING)' }) | Select-Object -First 1)
        Say ("    item $n : nothing arrived (engine exit $code)" + $(if ($why) { '  ' + $why } else { '' }))
        continue
      }
      foreach ($g in $got) {
        $px = Pixels $g.FullName
        Say ('    item ' + $n + ' : saved ' + $g.Name + '  ' + ('{0:N0}' -f $g.Length) + ' bytes  ' + $px)
        [void]$saved.Add([pscustomobject]@{ file = $g.Name; bytes = $g.Length; pixels = $px; kind = 'video'; estimated = $false })
      }
    }

    if ($listTotal -gt $entries.Count) {
      Say ("    stopped at item $to of $listTotal posts; run again with -StartItem " + ($to + 1) + ' for the rest')
    }
    if ($listTotal -lt 0 -and $entries.Count -ge $cap) {
      Say ("    the site would not say how many posts this list holds; this run took items $from to $to. run again with -StartItem " + ($to + 1) + ' for the next ones')
    }
    $mins = [Math]::Round(((Get-Date) - $started).TotalSeconds, 1)
    $mediaDir = $listDir
    $freshCount = @($saved | Where-Object { $_.kind -ne 'already' }).Count
    if ($saved.Count -gt 0 -and $freshCount -eq 0) { $alreadySaved = 'every item in this list was already there' }
    if ($saved.Count -gt 0) {
      $names = @($saved | ForEach-Object { $_.file })
      if ($names.Count -eq 1) { $savesAs = "$($names[0])" }
      else { $savesAs = ('{0} … {1}  ({2} files)' -f $names[0], $names[-1], $names.Count) }
      $savesAs = $folderName + '\' + $savesAs
    }
    $totalBytes = 0; foreach ($s in $saved) { $totalBytes += $s.bytes }
    Say ("result : " + $saved.Count + " file(s), {0:N0} bytes, {1} s" -f $totalBytes, $mins)
    Say ("saved to : " + $listDir)
    if ($saved.Count -eq 0 -and $throttle) { Say ("reason : " + $throttle) }
    elseif ($saved.Count -eq 0 -and $gate) { Say ("reason : " + $gate) }
    if ($saved.Count -eq 0 -and $flatWarn) { Say ("engine said : " + $flatWarn.Substring(0, [Math]::Min(200, $flatWarn.Length))) }
    $warn = $flatWarn
    Emit-Report $listDir @{
      title             = $listTitle
      is_playlist       = $true
      playlist_title    = $listTitle
      playlist_count    = $listTotal
      items_read        = $entries.Count
      items_saved       = $freshCount
      items_already_there = @($saved | Where-Object { $_.kind -eq 'already' }).Count
      max_items         = $cap
    }
    exit $(if ($saved.Count -gt 0) { 0 } else { 2 })
  }
}

# ---- 1. ask the engine what this is ----
$raw = & $Engine @ck --ffmpeg-location $ffmpegDir --ignore-no-formats-error -j $Url 2>&1 | ForEach-Object { "$_" }
$jsonLine = (@($raw | Where-Object { $_.TrimStart().StartsWith('{') }) | Select-Object -First 1)
$warn = (@($raw | Where-Object { $_ -match '^(ERROR|WARNING)' }) -join ' | ')
if ($warn -match "(?i)available to everyone|gated|this account is private|login required|sign in") { $gate = 'the site gated this post: a signed-in session is needed' }
# a site that is refusing us right now is a different fault from a post that wants a sign-in: one clears
# by itself in a few minutes, the other needs the user to hand ReelHaul a session
$throttleNote = "(?i)not granting access|empty media response|rate.?limit|too many requests|http 429|\b429\b|temporarily blocked|login required to continue|ip address is blocked|blocked from accessing"
if ($warn -match $throttleNote) { $throttle = 'the site is refusing anonymous lookups right now: this usually clears within a few minutes' }
$meta = $null
if ($jsonLine) { try { $meta = $jsonLine | ConvertFrom-Json -EA Stop } catch { Say '    the engine answer was not readable as data' } }
# a site that changed its page and the reading tool cannot parse it is a third fault, distinct from a
# sign-in gate and from a rate limit: the fix is on ReelHaul's side (a newer engine or rule pack), not
# something the user can do by signing in or waiting a few minutes. Saying so plainly is the blocking rule.
if (-not $meta -and $warn -match "(?i)unable to extract|marked as broken|no video formats found|unsupported site|is not a valid url") {
  $unreadable = 'the site changed its page and the reading tool cannot parse this link right now. This is a known issue and the fix is on the way - ReelHaul updates its reading tool on its own. A specific post link from the same site may still work.'
}
$postId = Id-From $meta $Url
if ($meta) {
  $fmts = @($meta.formats)
  # a picture post with a soundtrack still offers a format: it is audio-only, so counting formats is not
  # enough to tell the two apart. only formats that carry picture pixels mean a video post.
  $videoFormats = @($fmts | Where-Object { [int]$_.height -gt 0 -or ($_.vcodec -and "$($_.vcodec)" -ne 'none') })
  Say ("title  : " + $(if ($meta.title) { $meta.title } else { '(none given)' }))
  Say ("engine : " + $(if ($meta.extractor_key) { $meta.extractor_key } else { $meta.extractor }) + "   formats offered: " + $fmts.Count + " (with picture: " + $videoFormats.Count + ')')
} else {
  Say ("    the engine gave no answer. what it said: " + $warn.Substring(0, [Math]::Min(160, $warn.Length)))
}

# ---- 2. video path ----
if ($meta -and $videoFormats.Count -gt 0) {
  Say '  this is a video post: handing it to the engine'
  if ($Preview) {
    # no download: report the resolution ladder, sized from whatever the engine itself states
    $ladder = [ordered]@{}
    # the engine merges an audio track into the finished file, so the best audio belongs in every size
    $audioBest = [int64]0; $audioApprox = $false
    foreach ($f in @($fmts | Where-Object { "$($_.vcodec)" -eq 'none' -or -not $_.vcodec })) {
      $asize = [int64]0; $aapprox = $false
      if ($f.filesize -gt 0) { $asize = [int64]$f.filesize }
      elseif ($f.tbr -gt 0 -and $meta.duration -gt 0) { $asize = [int64]([double]$f.tbr * 1000 * [double]$meta.duration / 8); $aapprox = $true }
      if ($asize -gt $audioBest) { $audioBest = $asize; $audioApprox = $aapprox }
    }
    foreach ($f in $videoFormats) {
      $w = [int]$f.width; $h = [int]$f.height
      $size = [int64]0; $approx = $false
      if ($f.filesize -gt 0) { $size = [int64]$f.filesize }
      elseif ($f.tbr -gt 0 -and $meta.duration -gt 0) { $size = [int64]([double]$f.tbr * 1000 * [double]$meta.duration / 8); $approx = $true }
      $key = ('{0}p' -f $h)
      $combined = $size + $audioBest
      if (-not $ladder.Contains($key) -or $combined -gt $ladder[$key].bytes) {
        $ladder[$key] = [pscustomobject]@{ file = ('video-{0}.{1}' -f $key, $f.ext); bytes = $combined; pixels = ('{0}x{1}' -f $w, $h); kind = 'video'; estimated = ($approx -or $audioApprox -or $size -eq 0) }
      }
    }
    $ladderRows = @(foreach ($k in @($ladder.Keys | Sort-Object { [int]($_ -replace 'p$', '') } -Descending)) { $ladder[$k] })
    Say ('    on offer, best first: ' + (($ladderRows | ForEach-Object { $_.pixels }) -join ', '))
    Say '    each size is the video plus the audio track the engine merges into it'
    # the engine states the file it would actually produce; its own number beats our arithmetic
    $chosen = [pscustomobject]@{
      format     = $(if ($meta.format) { "$($meta.format)" } else { '' })
      format_id  = $(if ($meta.format_id) { "$($meta.format_id)" } else { '' })
      ext        = $(if ($meta.ext) { "$($meta.ext)" } else { '' })
      resolution = $(if ($meta.resolution) { "$($meta.resolution)" } else { '' })
      bytes      = $(if ($meta.filesize -gt 0) { [int64]$meta.filesize } elseif ($meta.filesize_approx -gt 0) { [int64]$meta.filesize_approx } else { [int64]0 })
      exact      = ($meta.filesize -gt 0)
    }
    Say ('    what the engine says it will save: ' + $chosen.resolution + ' as ' + $chosen.ext + ', ' + ('{0:N0}' -f $chosen.bytes) + ' bytes' + $(if ($chosen.exact) { '' } else { ' (its own estimate)' }))
    # the number the window promises is the one file the engine would build, not the sum of every offer
    $preLeaf = Split-Path -Leaf (Target-Base $out $meta.title $postId)
    [void]$saved.Add([pscustomobject]@{
      file      = ('{0}.{1}' -f $preLeaf, $(if ($chosen.ext) { "$($chosen.ext)" } else { 'mp4' }))
      bytes     = $chosen.bytes
      pixels    = $chosen.resolution
      kind      = 'video'
      estimated = (-not [bool]$chosen.exact)
    })
  } else {
    # PART 4 E: the title plus the id, straight into the folder the user chose. --restrict-filenames is
    # left off here on purpose: it would strip a foreign-language title down to plain ASCII.
    $base = Target-Base $out $meta.title $postId
    $seen = Existing-Copies $base
    if ($seen.Count -gt 0 -and -not $ForceRedownload) {
      Report-Already $seen
    } else {
    $target = Unique-Path $base
    $script:mediaDir = $out
    $ea = @('--ffmpeg-location', $ffmpegDir, '-o', ('{0}.%(ext)s' -f $target)) + $ck
    # The format the person picked in the window is asked for here. mp3 means sound only, so the quality does
    # not apply to it. mkv and mp4 mean the container of the merged file, so they are asked for on top of the
    # quality. Left alone, the engine takes whatever it likes.
    if ($Format -eq 'mp3') {
      if ($ffmpegPresent) {
        $ea = @('-f', 'bestaudio/best', '-x', '--audio-format', 'mp3') + $ea
        Say '    asked for the sound only, encoded as mp3'
      } else {
        # mp3 encoding needs ffmpeg; without it the best sound track is saved as it is, and the window is told.
        $ea = @('-f', 'bestaudio/best') + $ea
        Say '    asked for the sound only, but this PC has no ffmpeg to encode it to mp3, so the best sound track is saved as it is'
      }
    } else {
      # A picked quality has to be asked for by name: video at or under that height plus the best audio track,
      # merged into one file. Without ffmpeg the engine falls back to one file that already carries sound, so the
      # promise becomes "best single file at that size", not a lie.
      if ($MaxHeight -gt 0) {
        if ($ffmpegPresent) {
          # ffmpeg here, so a picked quality arrives as one file: video at or under that height plus the best audio
          $ea = @('-f', ('bestvideo*[height<={0}]+bestaudio/best[height<={0}]/best' -f $MaxHeight)) + $ea
          Say ('    asked for the best video at or under ' + $MaxHeight + 'p with its sound merged in')
        } else {
          # Nothing can be joined without ffmpeg, and sites like YouTube no longer offer a file that carries both
          # picture and sound, so asking for one fails outright. Take the two pieces at the size the person asked
          # for and say plainly that they are pieces, not a video.
          $ea = @('-f', ('bestvideo*[height<={0}]+bestaudio' -f $MaxHeight)) + $ea
          Say ('    asked for the best picture at or under ' + $MaxHeight + 'p plus the best sound; this PC has no ffmpeg, so they arrive as separate files')
        }
      } elseif ($ffmpegPresent) {
        # no quality picked but a container was: still merge picture and sound, so the container request has a
        # merge to act on. The /best fallback keeps a single-file site working.
        $ea = @('-f', 'bestvideo*+bestaudio/best') + $ea
        Say '    asked for the best video with its sound merged in'
      }
      if ($Format -eq 'mkv' -or $Format -eq 'mp4') {
        $ea = @('--merge-output-format', $Format) + $ea
        Say ('    asked for the file as ' + $Format)
      }
    }
    if (-not $ffmpegPresent) {
      $fmtNote = 'this PC has no ffmpeg to join picture and sound into one file, so they were saved as separate files; several sites no longer offer a single file that carries both'
      Say ('    note : ' + $fmtNote)
    }
    # --newline makes the engine print each progress step as its own line, which a host can read live
    if ($Stream) { $ea = @('--newline') + $ea } else { $ea = @('--no-progress') + $ea }
    $vid = @(& $Engine @ea $Url 2>&1 | ForEach-Object { $l = "$_"; if ($Stream -and $l -match '^\[(download|Merger)\]') { Tell ('[engine] ' + $l) }; $l })
    $code = $LASTEXITCODE
    $dest = @($vid | ForEach-Object { $mm = [regex]::Match($_, '\[download\] Destination: (.+)$'); if ($mm.Success) { $mm.Groups[1].Value } }) | Select-Object -Last 1
    $newest = $null
    if ($dest -and (Test-Path -LiteralPath $dest)) { $newest = Get-Item -LiteralPath $dest }
    if (-not $newest) {
      $want = Split-Path -Leaf $target
      $stem = if ($want.Length -gt 24) { $want.Substring(0, 24) } else { $want }
      $cand = @(Get-ChildItem -LiteralPath $out -File -EA SilentlyContinue | Where-Object { $_.LastWriteTime -gt $started -and $_.BaseName.StartsWith($stem) } | Sort-Object Length -Descending)
      if ($cand.Count -gt 0) { $newest = $cand[0] }
    }
    # yt-dlp names the pieces it could not join .f251 and .f395. If any of those survive, the "one video" promise
    # did not come true, so the run says how many pieces it got instead of calling one of them a video.
    $fragments = @(Get-ChildItem -LiteralPath $out -File -EA SilentlyContinue | Where-Object { $_.LastWriteTime -gt $started -and $_.Name -match '\.f[0-9]+\.[A-Za-z0-9]+$' })
    if ($fragments.Count -gt 0) {
      $fmtNote = ('the site sent this as ' + $fragments.Count + ' separate files and this PC has no ffmpeg to join them, so ReelHaul saved the pieces instead of one video; get ffmpeg and the same link saves as one file with sound')
      Say ('    note : ' + $fmtNote)
    }
    if ($code -eq 0 -and $newest) {
      # report what the file actually turned out to be: measured picture size, and whether it carries sound
      $gotPx = 'video'; $gotSound = $false
      if (Test-Path -LiteralPath $ffprobe -PathType Leaf) {
        $pjk = ((& $ffprobe -v error -select_streams v:0 -show_entries stream=width,height -of csv=p=0:s=x "$($newest.FullName)" 2>&1 | ForEach-Object { "$_" }) -join '').Trim()
        if ($pjk -match '^([0-9]+)x([0-9]+)') { $gotPx = ($Matches[1] + 'x' + $Matches[2]) }
        $ajk = ((& $ffprobe -v error -select_streams a:0 -show_entries stream=codec_name -of csv=p=0 "$($newest.FullName)" 2>&1 | ForEach-Object { "$_" }) -join '').Trim()
        if ($ajk) { $gotSound = $true }
      }
      $thumbPath = Save-Thumb @($postId, $(if ($meta) { $meta.id } else { '' })) $(if ($meta) { $meta.thumbnails } else { $null })
      Say ('    video saved: ' + $newest.Name + '  ' + ('{0:N1}' -f ($newest.Length / 1MB)) + ' MB  ' + $gotPx + $(if ($gotSound) { '  with sound' } else { '  NO sound track' }))
      # list every piece that landed: calling one fragment "the video" while a second file sits beside it is
      # the same kind of lie as a silent file
      $pieces = @($newest)
      if ($fragments.Count -gt 0) { $pieces = @($fragments | Sort-Object -Property Name) }
      foreach ($pc in $pieces) {
        [void]$saved.Add([pscustomobject]@{ file = $pc.Name; bytes = $pc.Length; pixels = $(if ($fragments.Count -gt 0) { 'part' } else { $gotPx }); kind = $(if ($fragments.Count -gt 0) { 'video part' } else { 'video' }); estimated = $false })
      }
    } else {
      Say ("    engine exit $code : " + ((@($vid | Where-Object { $_ -match '^ERROR' }) | Select-Object -First 1) -join ''))
    }
    }
  }
}
elseif ($host_ -like '*instagram.com') {
  # ---- 3a. Instagram pictures: read the answer the engine already fetched ----
  Say '  no video formats: trying the picture route through Instagram'
  $dumpDir = Join-Path $root ('scratch\probe\dumps-now-' + $PID)
  if (-not (Test-Path -LiteralPath $dumpDir)) { New-Item -ItemType Directory -Path $dumpDir -Force | Out-Null }
  @(Get-ChildItem -LiteralPath $dumpDir -File -EA SilentlyContinue) | Remove-Item -Force -EA SilentlyContinue
  Push-Location $dumpDir
  try {
    # the engine writes its page dumps into the current directory, whatever -o says
    $null = & $Engine @ck --ffmpeg-location $ffmpegDir --ignore-no-formats-error --skip-download --write-pages --restrict-filenames -o 'page.%(ext)s' $Url 2>&1
  } finally { Pop-Location }
  $fresh = @(Get-ChildItem -LiteralPath $dumpDir -File | Where-Object { $_.LastWriteTime -ge $started.AddSeconds(-2) })
  $dumps = @($fresh | Where-Object { $_.Name -like '*graphql*' } | Sort-Object Length -Descending)
  if ($dumps.Count -eq 0) { $dumps = @($fresh | Sort-Object Length -Descending) }
  $urls = New-Object System.Collections.Generic.List[string]
  foreach ($d in $dumps) {
    $t = Json $d.FullName
    # the candidate list runs past 7,000 characters: a bounded pattern misses its closing brace
    foreach ($blk in @([regex]::Matches($t, '(?s)"image_versions2":\{.*?\]\}'))) {
      foreach ($m in @([regex]::Matches($blk.Value, '"url":"(https://[^"]+)"'))) { [void]$urls.Add($m.Groups[1].Value) }
    }
  }
  Say ("    picture addresses in the engine's own answer: " + $urls.Count)
  $picked = PickOnePerPicture $urls
  Say ("    distinct pictures, largest variant each: " + $picked.Count)
  Save-Pics $picked 'https://www.instagram.com/'
}
elseif ($host_ -like '*tiktok.com') {
  # ---- 3b. TikTok slideshows: read the page the site serves ----
  Say '  no video formats: trying the picture route through TikTok'
  # the page embeds only part of a slideshow, and a different part for each ?image_index= value,
  # so walk the indexes until two in a row bring nothing new
  $urls = New-Object System.Collections.Generic.List[string]
  $seen = @{}
  $idx = 0
  $miss = 0
  # measured on three posts: whatever the page embeds arrives at index 0, so fetch that first and only
  # go poking at other indexes when it turns out to hold nothing at all
  $maxIdx = 0
  while ($idx -le $maxIdx) {
    $page = Join-Path $out ("tt-page-{0}.html" -f $idx)
    $target = $Url
    if ($idx -gt 0) { $target = $Url + '?image_index=' + $idx }
    $cargs = @('-sS', '-L', '-o', $page, '-w', '%{http_code} %{size_download}', '-A', $ua, '-H', 'accept-language: en-US,en;q=0.9', '--max-time', '60') + $ckCurl + @($target)
    $r = ((& $curl @cargs 2>&1 | ForEach-Object { "$_" }) -join ' ')
    if (-not (Test-Path -LiteralPath $page)) { $miss++; continue }
    $t = Json $page
    $block = [regex]::Match($t, '(?s)"imagePost":\{.{0,80000}').Value
    $before = $urls.Count
    foreach ($u in @([regex]::Matches($block, 'https://[A-Za-z0-9._\-\/~%]+\.(?:jpeg|jpg|png|webp|image)[A-Za-z0-9._\-\/~%?=&;:,]{0,400}'))) {
      $val = $u.Value
      if ($val -notlike '*photomode*') { continue }
      $key = ([regex]::Match($val, '^https?://[^/]+(/[^?]*)')).Groups[1].Value
      if (-not $seen.ContainsKey($key)) { $seen[$key] = $true; [void]$urls.Add($val) }
    }
    $new = $urls.Count - $before
    Say ("    index {0} : page {1}  new pictures {2}" -f $idx, $r, $new)
    if ($new -eq 0 -and $maxIdx -lt 5) { $maxIdx = 5 }
    Remove-Item -LiteralPath $page -Force -EA SilentlyContinue
    $idx++
  }
  Say ("    distinct picture addresses found: " + $urls.Count)
  $picked = PickOnePerPicture $urls
  Say ("    distinct pictures, one variant each: " + $picked.Count)
  Save-Pics $picked 'https://www.tiktok.com/'
}
else {
  Say '  this site has no picture route yet'
}

# a picture post can carry music. the engine sees that as an audio-only format, so it is fetched
# separately and only when asked for: -WithSound
if ($WithSound -and -not $Preview -and $saved.Count -gt 0 -and $fmts.Count -gt 0 -and $videoFormats.Count -eq 0) {
  Say '  the post also carries a soundtrack: fetching it'
  $soundDir = if ($mediaDir) { $mediaDir } else { $out }
  $aud = & $Engine @ck --ffmpeg-location $ffmpegDir --no-progress -f 'bestaudio/best' -o (Join-Path $soundDir 'sound.%(ext)s') $Url 2>&1 | ForEach-Object { "$_" }
  $acode = $LASTEXITCODE
  $cand = @(Get-ChildItem -LiteralPath $soundDir -File -EA SilentlyContinue | Where-Object { $_.BaseName -eq 'sound' -and $_.LastWriteTime -gt $started })
  if ($acode -eq 0 -and $cand.Count -gt 0) {
    $af = $cand[0]
    Say ("    soundtrack saved: {0}  {1:N0} bytes" -f $af.Name, $af.Length)
    [void]$saved.Add([pscustomobject]@{ file = $af.Name; bytes = $af.Length; pixels = 'sound'; kind = 'sound'; estimated = $false })
  } else {
    Say ("    soundtrack fetch failed (engine exit $acode)")
  }
}

$mins = [Math]::Round(((Get-Date) - $started).TotalSeconds, 1)
$totalBytes = 0; foreach ($s in $saved) { $totalBytes += $s.bytes }
$finalDir = if ($mediaDir) { $mediaDir } else { $out }
if ($saved.Count -gt 0) {
  $names = @($saved | ForEach-Object { $_.file })
  if ($names.Count -eq 1) { $savesAs = "$($names[0])" }
  else { $savesAs = ('{0} … {1}  ({2} files)' -f $names[0], $names[-1], $names.Count) }
  # say which folder, when the files did not land in the folder the user named
  if ((Split-Path -Leaf $finalDir) -ne (Split-Path -Leaf $out)) { $savesAs = (Split-Path -Leaf $finalDir) + '\' + $savesAs }
}
Say ("result : " + $saved.Count + " file(s), {0:N0} bytes, {1} s" -f $totalBytes, $mins)
Say ("saved to : " + $finalDir)
if ($saved.Count -eq 0 -and $throttle) { Say ("reason : " + $throttle) }
elseif ($saved.Count -eq 0 -and $gate) { Say ("reason : " + $gate) }
if ($saved.Count -eq 0 -and $warn) { Say ("engine said : " + $warn.Substring(0, [Math]::Min(200, $warn.Length))) }
if ($ReportJson) { Emit-Report $finalDir @{} }
exit $(if ($saved.Count -gt 0) { 0 } else { 2 })
