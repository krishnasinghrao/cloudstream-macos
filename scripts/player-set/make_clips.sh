#!/usr/bin/env bash
# Generates the media of the player test set (docs/Maintenance.md, "Player test
# set") into a folder. Every clip is made here, from test pictures and tones;
# clips.json says what the player must make of each.
#
# usage: make_clips.sh FOLDER
# Needs an ffmpeg with x264, x265, SVT-AV1, libvpx, Opus and MP3 (Ubuntu's or
# Homebrew's), openssl and python3.
set -euo pipefail
export SVT_LOG=1 # errors only
plan="$(cd "$(dirname "$0")" && pwd)/clips.json"
folder="${1:?usage: make_clips.sh FOLDER}"
mkdir -p "$folder"
cd "$folder"

ff() { ffmpeg -hide_banner -loglevel error -nostdin -y "$@"; }
# A background job's failure must fail the script: `wait` alone forgets it.
jobs_done() { local job; for job in $(jobs -p); do wait "$job"; done; }
picture() { echo "testsrc2=size=$1:rate=$2,noise=alls=$3:allf=t"; }
tone="sine=frequency=440:sample_rate=48000"

# --- Picture formats: 4K ---------------------------------------------------------
hdr=(-color_primaries bt2020 -color_trc smpte2084 -colorspace bt2020nc)
x265="log-level=error:repeat-headers=1"
pq="$x265:hdr10=1:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc:master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,1):max-cll=1000,400"
four_k() { # file, frames a second, seconds, encoder arguments
    local out="$1" rate="$2" seconds="$3" sound=aac; shift 3
    [[ "$out" == *.webm ]] && sound=libopus
    ff -f lavfi -i "$(picture 3840x2160 "$rate" 14)" -f lavfi -i "$tone" -t "$seconds" "$@" -g 48 -c:a "$sound" -b:a 128k "$out"
}
rate25=(-b:v 25M -maxrate 25M -bufsize 25M)
four_k h264-4k.mp4 24 8 -c:v libx264 -preset ultrafast "${rate25[@]}" -pix_fmt yuv420p &
four_k h264-4k-10bit.mkv 24 8 -c:v libx264 -preset ultrafast "${rate25[@]}" -pix_fmt yuv420p10le &
jobs_done
four_k hevc-4k-hdr10.mkv 24 8 -c:v libx265 -preset ultrafast -b:v 20M -pix_fmt yuv420p10le "${hdr[@]}" -x265-params "$pq" &
four_k av1-4k-hdr10.mkv 24 8 -c:v libsvtav1 -preset 12 -b:v 12M -pix_fmt yuv420p10le "${hdr[@]}" &
jobs_done
four_k hevc-4k60-hdr10.mkv 60 6 -c:v libx265 -preset ultrafast -b:v 60M -pix_fmt yuv420p10le "${hdr[@]}" -x265-params "$pq" &
four_k vp9-4k.webm 24 8 -c:v libvpx-vp9 -deadline realtime -cpu-used 8 -row-mt 1 -tile-columns 3 -b:v 15M -pix_fmt yuv420p &
jobs_done

# --- Picture formats: 1080p ------------------------------------------------------
full_hd() { local out="$1"; shift; ff -f lavfi -i "$(picture 1920x1080 24 6)" -f lavfi -i "$tone" -t 10 "$@" "$out"; }
full_hd hevc-hlg.mkv -c:v libx265 -preset ultrafast -b:v 6M -pix_fmt yuv420p10le -color_primaries bt2020 -color_trc arib-std-b67 -colorspace bt2020nc \
    -x265-params "$x265:colorprim=bt2020:transfer=arib-std-b67:colormatrix=bt2020nc" -c:a aac &
full_hd vp9-10bit.mkv -c:v libvpx-vp9 -deadline realtime -cpu-used 8 -b:v 5M -pix_fmt yuv420p10le -profile:v 2 -c:a libopus &
full_hd hevc-422.mkv -c:v libx265 -preset ultrafast -b:v 8M -pix_fmt yuv422p10le -x265-params "$x265" -c:a aac &
jobs_done
full_hd h264-10bit.mkv -c:v libx264 -preset ultrafast -b:v 6M -pix_fmt yuv420p10le -c:a flac &
full_hd mpeg2.ts -c:v mpeg2video -b:v 12M -pix_fmt yuv420p -c:a mp2 &
full_hd xvid.avi -c:v mpeg4 -vtag XVID -bf 2 -b:v 4M -c:a libmp3lame &
full_hd wmv.wmv -c:v wmv2 -b:v 4M -c:a wmav2 &
full_hd base.mkv -c:v libx264 -preset ultrafast -b:v 6M -pix_fmt yuv420p -g 48 -c:a aac &
jobs_done

# --- Sound formats, on the same picture --------------------------------------------
sound() { local out="$1" channels="$2"; shift 2; ff -i base.mkv -map 0:v -map 0:a -c:v copy -ac "$channels" "$@" "$out"; }
sound aac-51.mkv 6 -c:a aac & sound ac3-51.mkv 6 -c:a ac3 & sound eac3-51.mkv 6 -c:a eac3 &
sound truehd-51.mkv 6 -c:a truehd -strict -2 & sound dts-51.mkv 6 -c:a dca -strict -2 & jobs_done
sound flac-71.mkv 8 -c:a flac & sound opus-51.mkv 6 -c:a libopus & sound pcm24-71.mkv 8 -c:a pcm_s24le &
sound alac.mp4 2 -c:a alac & jobs_done

# --- Subtitles, containers and streams -----------------------------------------------
printf '1\n00:00:00,500 --> 00:00:09,000\nHello World\n' > hello.srt
printf 'WEBVTT\n\n00:00.500 --> 00:09.000\nHello World\n' > hello.vtt
ff -i hello.srt hello.ass
ff -i base.mkv -i hello.srt -i hello.ass -map 0 -map 1 -map 2 -c copy -c:s:0 srt -c:s:1 ass subtitles.mkv
ff -i base.mkv -i hello.srt -map 0 -map 1 -c copy -c:s mov_text subtitles.mp4
ff -i base.mkv -c copy transport.ts
ff -i base.mkv -c copy quicktime.mov
ff -i base.mkv -c copy flash.flv
ff -i base.mkv -an -c copy -movflags +faststart split-video.mp4
ff -i base.mkv -vn -c copy -movflags +faststart split-sound.m4a
# The key belongs to this clip alone; clips.json names it for the player.
ff -i base.mkv -c copy -encryption_scheme cenc-aes-ctr -encryption_key 00112233445566778899aabbccddeeff \
    -encryption_kid ffeeddccbbaa99887766554433221100 -movflags +faststart keyed.mp4
# As a download is kept: the same key, its index at the end.
ff -i base.mkv -c copy -encryption_scheme cenc-aes-ctr -encryption_key 00112233445566778899aabbccddeeff \
    -encryption_kid ffeeddccbbaa99887766554433221100 keyed-saved.mp4

mkdir -p hls hls-mp4 dash hls-aes hls-pictures hls-gap hls-languages hls-qualities hls-long
hls() { local out="$1"; shift; ff "$@" -f hls -hls_time 2 -hls_playlist_type vod "$out"; }
hls hls/index.m3u8 -i base.mkv -c copy -hls_segment_filename 'hls/%d.ts'
hls hls-mp4/index.m3u8 -i base.mkv -c copy -hls_segment_type fmp4 -hls_segment_filename 'hls-mp4/%d.m4s'
ff -i base.mkv -c copy -f dash -seg_duration 2 dash/index.mpd
openssl rand 16 > hls-aes/key
printf 'key\nhls-aes/key\n' > hls-aes.info
hls hls-aes/index.m3u8 -i base.mkv -c copy -hls_key_info_file hls-aes.info -hls_segment_filename 'hls-aes/%d.ts'
# Pieces disguised as pictures: a whole PNG in front of each.
ff -f lavfi -i color=red:size=16x16 -frames:v 1 dot.png
for piece in hls/*.ts; do cat dot.png "$piece" > "hls-pictures/$(basename "${piece%.ts}").png"; done
sed 's/\.ts/.png/' hls/index.m3u8 > hls-pictures/index.m3u8
# A stream with a hole in it.
cp hls/* hls-gap/
rm hls-gap/2.ts
# Two qualities that share two sound languages and one subtitle.
for name in low high; do
    [[ "$name" == low ]] && size=640:360 rate=800k || size=1280:720 rate=2500k
    hls "hls-languages/$name.m3u8" -i base.mkv -an -vf "scale=$size" -c:v libx264 -preset ultrafast -b:v "$rate" -g 48 -pix_fmt yuv420p \
        -hls_segment_filename "hls-languages/$name-%d.ts"
done
for language in en de; do
    hls "hls-languages/$language.m3u8" -i base.mkv -vn -c:a copy -hls_segment_filename "hls-languages/$language-%d.ts"
done
cp hello.vtt hls-languages/sub-0.vtt
printf '#EXTM3U\n#EXT-X-TARGETDURATION:10\n#EXT-X-PLAYLIST-TYPE:VOD\n#EXTINF:10.0,\nsub-0.vtt\n#EXT-X-ENDLIST\n' > hls-languages/sub.m3u8
cat > hls-languages/index.m3u8 <<'M3U'
#EXTM3U
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="sound",NAME="English",LANGUAGE="en",DEFAULT=YES,AUTOSELECT=YES,URI="en.m3u8"
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="sound",NAME="Deutsch",LANGUAGE="de",DEFAULT=NO,AUTOSELECT=YES,URI="de.m3u8"
#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="text",NAME="English",LANGUAGE="en",DEFAULT=NO,AUTOSELECT=YES,URI="sub.m3u8"
#EXT-X-STREAM-INF:BANDWIDTH=1000000,RESOLUTION=640x360,AUDIO="sound",SUBTITLES="text"
low.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=3000000,RESOLUTION=1280x720,AUDIO="sound",SUBTITLES="text"
high.m3u8
M3U

# --- Broken and odd files ---------------------------------------------------------
ff -i base.mkv -c copy index-at-end.mp4
ffmpeg -hide_banner -loglevel error -nostdin -y -i base.mkv -c copy -f matroska pipe:1 | cat > no-index.mkv
ff -i base.mkv -c copy -copyts -output_ts_offset 95000 -f mpegts late-clock.ts
python3 -I - <<'PY'
import pathlib
import random

def read(name):
    return pathlib.Path(name).read_bytes()

def write(name, data):
    pathlib.Path(name).write_bytes(data)

base, transport, movie = read("base.mkv"), read("transport.ts"), read("index-at-end.mp4")
write("cut-short.mkv", base[:len(base) * 7 // 10])
write("starts-mid-packet.ts", transport[len(transport) // 4 + 77:])
damaged = bytearray(base)
random.seed(1)
for _ in range(60):
    at = random.randrange(len(base) // 10, len(base) - 40)
    damaged[at:at + 40] = bytes(random.randrange(256) for _ in range(40))
write("damaged.mkv", bytes(damaged))
write("video.txt", base)
write("transport-named.mp4", transport)
write("no-index-at-all.mp4", movie[:len(movie) * 7 // 10])
write("web-page.mp4", b"<!doctype html><html><body>Just a moment</body></html>")
PY

# --- Bad connections: a minute of 15 Mbit/s, as one file and in pieces -----------------
ff -f lavfi -i "$(picture 1920x1080 24 20)" -f lavfi -i "$tone" -t 60 -c:v libx264 -preset ultrafast -b:v 15M -maxrate 15M -bufsize 15M \
    -g 48 -keyint_min 48 -sc_threshold 0 -pix_fmt yuv420p -c:a aac -b:a 128k minute.mkv &
ff -f lavfi -i "$(picture 640x360 24 6)" -f lavfi -i "$tone" -t 60 -c:v libx264 -preset ultrafast -b:v 1600k -maxrate 1600k -bufsize 1600k \
    -g 48 -keyint_min 48 -sc_threshold 0 -pix_fmt yuv420p -c:a aac -b:a 128k minute-low.mkv &
jobs_done
for name in high low; do
    [[ "$name" == low ]] && from=minute-low.mkv || from=minute.mkv
    hls "hls-qualities/$name.m3u8" -i "$from" -c copy -hls_segment_filename "hls-qualities/$name-%d.ts"
done
cat > hls-qualities/index.m3u8 <<'M3U'
#EXTM3U
#EXT-X-STREAM-INF:BANDWIDTH=1900000,RESOLUTION=640x360
low.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=16500000,RESOLUTION=1920x1080
high.m3u8
M3U

# Three minutes, long enough to go up a quality and stay there.
long() { local name="$1" size="$2" cell="$3" rate="$4"; shift 4
    hls "hls-long/$name.m3u8" -f lavfi -i "$(picture "$size" 24 "$cell")" -f lavfi -i "$tone" -t 180 -c:v libx264 -preset ultrafast \
        -b:v "$rate" -maxrate "$rate" -bufsize "$rate" -g 48 -keyint_min 48 -sc_threshold 0 -pix_fmt yuv420p -c:a aac -b:a 128k \
        -hls_segment_filename "hls-long/$name-%d.ts"; }
long low 640x360 6 1300k &
long high 1280x720 12 4300k &
jobs_done
cat > hls-long/index.m3u8 <<'M3U'
#EXTM3U
#EXT-X-STREAM-INF:BANDWIDTH=1600000,RESOLUTION=640x360
low.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=4900000,RESOLUTION=1280x720
high.m3u8
M3U

# As streams often come: DASH with four qualities and the sound in two
# languages, each a list of its own, and one quality in short pieces.
ff -f lavfi -i "$(picture 1280x720 24 6)" -f lavfi -i "$tone" -t 60 -filter_complex "[0]split=4[a][b][c][d];[a]scale=640:360[l];[b]scale=854:480[m];[c]scale=960:540[n]" \
    -map '[l]' -map '[m]' -map '[n]' -map '[d]' -map 1:a -map 1:a -c:v libx264 -preset ultrafast -g 96 -keyint_min 96 -sc_threshold 0 -pix_fmt yuv420p \
    -b:v:0 500k -maxrate:v:0 500k -bufsize:v:0 500k -b:v:1 900k -maxrate:v:1 900k -bufsize:v:1 900k \
    -b:v:2 1500k -maxrate:v:2 1500k -bufsize:v:2 1500k -b:v:3 2200k -maxrate:v:3 2200k -bufsize:v:3 2200k \
    -c:a aac -b:a 128k -metadata:s:a:0 language=en -metadata:s:a:1 language=de far.mkv
mkdir -p dash-far hls-far
ff -i far.mkv -map 0 -c copy -f dash -seg_duration 4 -adaptation_sets 'id=0,streams=v id=1,streams=4 id=2,streams=5' dash-far/index.mpd
# The same with every quality in one file, which the manifest names and nothing more.
mkdir -p dash-whole
whole=(-c copy -movflags +frag_keyframe+global_sidx+dash+default_base_moof+skip_trailer)
ff -i far.mkv -map 0:3 "${whole[@]}" dash-whole/video.mp4
ff -i far.mkv -map 0:4 "${whole[@]}" -frag_duration 4000000 dash-whole/sound.mp4
cat > dash-whole/index.mpd <<'MPD'
<?xml version="1.0"?>
<MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="static" mediaPresentationDuration="PT60S" minBufferTime="PT4S" profiles="urn:mpeg:dash:profile:isoff-on-demand:2011"><Period>
<AdaptationSet mimeType="video/mp4"><Representation id="v" bandwidth="2200000" width="1280" height="720"><BaseURL>video.mp4</BaseURL></Representation></AdaptationSet>
<AdaptationSet mimeType="audio/mp4"><Representation id="a" bandwidth="128000"><BaseURL>sound.mp4</BaseURL></Representation></AdaptationSet>
</Period></MPD>
MPD
hls hls-far/index.m3u8 -i far.mkv -map 0:3 -map 0:4 -c copy -hls_segment_filename 'hls-far/%d.ts'

# --- The start: a frame number in the picture, a beep every half second -----------------
# Sixteen cells across the top tenth hold the number, lowest bit first; the
# last is always white. The quiet tone under the beeps shows where sound begins.
ff -f lavfi -i "testsrc2=size=1280x720:rate=24" \
    -f lavfi -i "color=black:size=16x1:rate=24,format=gray,geq=lum='if(eq(X,15),255,255*mod(floor(N/pow(2,X)),2))',scale=1280:72:flags=neighbor" \
    -f lavfi -i "aevalsrc='0.8*sin(2*PI*1000*t)*lt(mod(t,0.5),0.05)+0.06*sin(2*PI*3000*t)':s=48000:c=stereo" \
    -filter_complex "[0][1]overlay=0:0" -t 60 -c:v libx264 -preset veryfast -b:v 3M -maxrate 3M -bufsize 3M \
    -g 120 -keyint_min 120 -sc_threshold 0 -pix_fmt yuv420p -c:a aac -b:a 128k counted.mkv
ff -i counted.mkv -itsoffset 0.080 -i counted.mkv -map 0:v -map 1:a -c copy counted-late-sound.mkv
mkdir -p hls-counted
ff -i counted.mkv -c copy -f hls -hls_time 5 -hls_playlist_type vod -hls_segment_filename 'hls-counted/%d.ts' hls-counted/index.m3u8

python3 -I - "$plan" <<'PY'
import json
from pathlib import Path
import sys

plan = json.loads(Path(sys.argv[1]).read_text())
files = {name for clip in plan["clips"] for name in (clip["file"], clip.get("sound")) if name}
files |= {entry["path"].split("/", 1)[1] for entry in plan["connections"] + plan["starts"]}
files |= {link.split("/", 1)[1] for entry in plan["changes"] for link in entry["links"]}
if missing := sorted(file for file in files if not Path(file).is_file()):
    sys.exit(f"error: clips.json names files that this script doesn't make: {', '.join(missing)}")
PY
echo "Player clips ready: $(du -sh . | cut -f1)"
