#!/usr/bin/env bash
# Throwaway: generates the format matrix into $1. Every clip carries a moving picture and a tone.
set -uo pipefail
d="$1"; mkdir -p "$d"; cd "$d"; T="${T:-10}"
ff() { ffmpeg -hide_banner -loglevel error -nostdin -y "$@" || echo "GENFAIL ${*: -1}"; }
src() { echo "testsrc2=size=$1:rate=$2,noise=alls=${3:-14}:allf=t"; }
tone="sine=frequency=440:sample_rate=48000"
hdr=(-color_primaries bt2020 -color_trc smpte2084 -colorspace bt2020nc)
x5="log-level=error:repeat-headers=1"; pq="$x5:hdr10=1:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc:master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,1):max-cll=1000,400"
v4() { local out=$1 rate=$2 ac="aac"; shift 2; case $out in *.webm) ac=libopus;; esac; ff -f lavfi -i "$(src 3840x2160 "$rate")" -f lavfi -i "$tone" -t "$T" "$@" -g 48 -c:a $ac -b:a 128k "$out"; }
v1() { local out=$1; shift; ff -f lavfi -i "$(src 1920x1080 24 6)" -f lavfi -i "$tone" -t "$T" "$@"  "$out"; }
v4 v01_h264_4k8.mp4 24 -c:v libx264 -preset ultrafast -b:v 25M -maxrate 25M -bufsize 25M -pix_fmt yuv420p &
v4 v02_h264_4k10.mkv 24 -c:v libx264 -preset ultrafast -b:v 25M -maxrate 25M -bufsize 25M -pix_fmt yuv420p10le &
wait
v4 v03_hevc_4k10_hdr10.mkv 24 -c:v libx265 -preset ultrafast -b:v 20M -pix_fmt yuv420p10le "${hdr[@]}" -x265-params "$pq" &
v4 v06_av1_4k10.mkv 24 -c:v libsvtav1 -preset 12 -b:v 12M -pix_fmt yuv420p10le "${hdr[@]}" &
wait
T=6 v4 v04_hevc_4k60_60M.mkv 60 -c:v libx265 -preset ultrafast -b:v 60M -pix_fmt yuv420p10le "${hdr[@]}" -x265-params "$pq" &
v4 v07_vp9_4k8.webm 24 -c:v libvpx-vp9 -deadline realtime -cpu-used 8 -row-mt 1 -tile-columns 3 -b:v 15M -pix_fmt yuv420p &
wait
v1 v05_hevc_hlg.mkv -c:v libx265 -preset ultrafast -b:v 6M -pix_fmt yuv420p10le -color_primaries bt2020 -color_trc arib-std-b67 -colorspace bt2020nc -x265-params "$x5:colorprim=bt2020:transfer=arib-std-b67:colormatrix=bt2020nc" -c:a aac &
v1 v08_vp9p2_10.mkv -c:v libvpx-vp9 -deadline realtime -cpu-used 8 -b:v 5M -pix_fmt yuv420p10le -profile:v 2 -c:a libopus &
v1 v09_hevc_422.mkv -c:v libx265 -preset ultrafast -b:v 8M -pix_fmt yuv422p10le -x265-params "$x5" -c:a aac &
v1 v10_h264_hi10p.mkv -c:v libx264 -preset ultrafast -b:v 6M -pix_fmt yuv420p10le -c:a flac &
wait
v1 v11_mpeg2.ts -c:v mpeg2video -b:v 12M -pix_fmt yuv420p -c:a mp2 &
v1 v12_xvid.avi -c:v mpeg4 -vtag XVID -bf 2 -b:v 4M -c:a libmp3lame &
v1 v13_wmv2.wmv -c:v wmv2 -b:v 4M -c:a wmav2 &
v1 base.mkv -c:v libx264 -preset ultrafast -b:v 6M -pix_fmt yuv420p -g 48 -c:a aac &
wait
# audio on the same picture
a() { local out=$1 ch=$2; shift 2; ff -i base.mkv -map 0:v -map 0:a -c:v copy -ac "$ch" "$@" "$out"; }
a a01_aac51.mkv 6 -c:a aac & a a02_ac3.mkv 6 -c:a ac3 & a a03_eac3.mkv 6 -c:a eac3 & a a04_truehd.mkv 6 -c:a truehd -strict -2 & wait
a a05_dts.mkv 6 -c:a dca -strict -2 & a a06_flac71.mkv 8 -c:a flac & a a07_opus51.mkv 6 -c:a libopus & a a08_pcm24_71.mkv 8 -c:a pcm_s24le & a a09_alac.mp4 2 -c:a alac & wait
# subtitles
printf '1\n00:00:00,500 --> 00:00:09,000\nHello World\n' > s.srt
printf 'WEBVTT\n\n00:00.500 --> 00:09.000\nHello World\n' > s.vtt
ffmpeg -loglevel error -y -i s.srt s.ass
printf '<?xml version="1.0"?><tt xmlns="http://www.w3.org/ns/ttml"><body><div><p begin="00:00:00.500" end="00:00:09.000">Hello World</p></div></body></tt>' > s.ttml
ff -i base.mkv -i s.srt -i s.ass -map 0 -map 1 -map 2 -c copy -c:s:0 srt -c:s:1 ass s01_srt_ass.mkv
ff -i base.mkv -i s.srt -map 0 -map 1 -c copy -c:s mov_text s02_movtext.mp4
# containers and streaming
ff -i base.mkv -c copy c01.ts; ff -i base.mkv -c copy c02.mov; ff -i base.mkv -c copy c03.flv
mkdir -p hls hlsf dash hlsa hlsp hlsm
ff -i base.mkv -c copy -f hls -hls_time 2 -hls_playlist_type vod -hls_segment_filename hls/%d.ts hls/i.m3u8
ff -i base.mkv -c copy -f hls -hls_time 2 -hls_segment_type fmp4 -hls_playlist_type vod hlsf/i.m3u8
ff -i base.mkv -c copy -f dash -seg_duration 2 dash/i.mpd
openssl rand 16 > hlsa/k; printf 'k\n%s/hlsa/k\n' "$PWD" > ki
ff -i base.mkv -c copy -f hls -hls_time 2 -hls_playlist_type vod -hls_key_info_file ki -hls_segment_filename hlsa/%d.ts hlsa/i.m3u8
# segments disguised as pictures: a whole PNG in front of each
ff -f lavfi -i color=red:size=16x16 -frames:v 1 p.png
for f in hls/*.ts; do cat p.png "$f" > "hlsp/$(basename "${f%.ts}").png"; done; sed 's/\.ts/.png/' hls/i.m3u8 > hlsp/i.m3u8
cp hls/* hlsm/; rm hlsm/2.ts
# broken and odd files
ff -i base.mkv -c copy b01_moov_end.mp4
ff -i base.mkv -c copy -cues_to_front 0 -f matroska - 2>/dev/null | cat > b02_nocues.mkv
ffmpeg -hide_banner -loglevel error -y -i base.mkv -c copy -f matroska pipe:1 > b02_nocues.mkv
python3 -I - <<'P'
import random
d=open('base.mkv','rb').read(); open('b03_truncated.mkv','wb').write(d[:len(d)*7//10])
m=open('c01.ts','rb').read(); open('b04_midpacket.ts','wb').write(m[len(m)//4+77:])
b=bytearray(d); random.seed(1)
for _ in range(60): i=random.randrange(len(b)//10,len(b)); b[i:i+40]=bytes(random.randrange(256) for _ in range(40))
open('b05_corrupt.mkv','wb').write(bytes(b)[:len(d)])
open('b06_wrong_ext.txt','wb').write(d)
open('b07_ts_as.mp4','wb').write(m)
mm=open('b01_moov_end.mp4','rb').read(); open('b08_mp4_no_moov.mp4','wb').write(mm[:len(mm)*7//10])
open('b10_html.mp4','wb').write(b'<!doctype html><html><body>Just a moment</body></html>')
P
ffmpeg -hide_banner -loglevel error -y -i base.mkv -c copy -copyts -output_ts_offset 95000 -f mpegts b09_bigpts.ts
ls -la . | awk '{print $5,$9}'
