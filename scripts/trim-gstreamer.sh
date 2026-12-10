#!/bin/bash
# Removes GStreamer plugins Wine can never use, from <gstreamer dir>/lib/gstreamer-1.0.
# Why: a process's first gst_init loads every plugin once to build the registry. Under Rosetta the full set took 243 s
# cold and froze Steam's window (2026-11-07); libgstpython also starts Python and logs "No module named 'gi'".
# Wine's winegstreamer only ever builds decodebin + audio/video converters, deinterlace and videoflip, from data Windows
# code hands it. Every demuxer, parser and decoder stays. Removed: network and streaming sources, WebRTC, IPC, capture
# and on-screen sinks, DVD, ML/analytics, editing, encoders-only AV1 and effect hosts. libgst*.dylib in lib/ stay.
set -euo pipefail
P="${1:?usage: trim-gstreamer.sh <gstreamer dir>}/lib/gstreamer-1.0"
[ -d "$P" ] || { echo "FAIL  no plugin folder at $P"; exit 1; }
for n in python gtk4 opengl vulkan osxvideo jack decklink dvdread resindvd rfbsrc zbar qroverlay ladspa frei0r \
  adaptivedemux2 aws curl dash dtls elevenlabs hls hlsmultivariantsink hlssink3 icecast icydemux mpegtslive ndi nice quinn \
  raptorq reqwest rist rsonvif rsrtp rsrtsp rswebrtc rtmp rtmp2 rtp rtpmanager rtpmanagerbad rtponvif rtsp rtspclientsink \
  sctp sdpelem smoothstreaming soup speechmatics srt srtp tcp udp webrtc webrtchttp webrtcdsp netsim burn demucs \
  tensordecoders rsanalytics analyticsoverlay coretracers rstracers threadshare fallbackswitch togglerecord livesync \
  gopbuffer ges nle transcode uriplaylistbin ipcpipeline inter rsinter shm unixfd mse json regex accurip svtav1 rav1e; do
  rm -f "$P/libgst$n.dylib" "$P/libgst$n.so"
done
for n in coreelements playback typefindfunctions audioconvert audioresample videoconvertscale videofilter deinterlace \
  isomp4 matroska avi asf ogg libav applemedia audioparsers videoparsersbad; do
  ls "$P/libgst$n."* >/dev/null 2>&1 || { echo "FAIL  required plugin missing: $n"; exit 1; }
done
