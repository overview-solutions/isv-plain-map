#!/usr/bin/env bash
set -euo pipefail

# ---- Config (can override via env: COLS=6 ROWS=3 OUT=world.png ./world_export.sh) ----
# Default to a known-good public style. Override with STYLE_USER/STYLE_ID as needed.
STYLE_USER="${STYLE_USER:-earthadam}"
STYLE_ID="${STYLE_ID:-clz4ne82p02ig01pebh0scaz9}"
COLS="${COLS:-4}"         # more = higher detail horizontally
ROWS="${ROWS:-2}"         # more = higher detail vertically
LAT_MIN="${LAT_MIN:--85}"
LAT_MAX="${LAT_MAX:-85}"
LON_MIN="${LON_MIN:--180}"
LON_MAX="${LON_MAX:-180}"
SIZE_W="${SIZE_W:-1280}"  # Mapbox per-request hard limit
SIZE_H="${SIZE_H:-1280}"
RETINA="${RETINA:-@2x}"   # keep @2x for sharpness
# Stitch quality controls
SEAM_PX="${SEAM_PX:-2}"    # crop this many px at internal seams (left/right/top/bottom)
CROP_BOTTOM="${CROP_BOTTOM:-0}" # extra bottom crop per tile (e.g., to remove attribution if present)
OUT="${OUT:-world.png}"
FRESH="${FRESH:-1}"          # append fresh=true to bypass CDN cache
CACHEBUST="${CACHEBUST:-1}"  # append cachebust timestamp to force new URLs

# ---- Deps & env ----
for cmd in curl awk file python3; do
  command -v "$cmd" >/dev/null || { echo "Missing dep: $cmd"; exit 1; }
done
if command -v magick >/dev/null; then IM="magick"; elif command -v convert >/dev/null; then IM="convert"; else
  echo "Install ImageMagick: brew install imagemagick"; exit 1
fi
: "${MAPBOX_TOKEN:?Set MAPBOX_TOKEN first (export MAPBOX_TOKEN='...') }"

# ---- Prep ----
REUSE_TILES="${REUSE_TILES:-0}"
CROPPED_DIR="${CROPPED_DIR:-cropped}"
mkdir -p tiles rows "$CROPPED_DIR"
# Always clear cropped outputs to recalc cropping from original tiles
rm -f "$CROPPED_DIR"/*.png
if [ "$REUSE_TILES" = "1" ]; then
  rm -f rows/*.png "$OUT"
else
  rm -f tiles/*.png rows/*.png "$OUT"
fi

# ---- Helpers ----
bbox_enc () { printf "%%5B%s,%s,%s,%s%%5D" "$1" "$2" "$3" "$4"; } # URL-encode []

fetch_tile () {
  local bbox="$1" out="$2" w="$3" h="$4"
  local extras=""
  if [ "$FRESH" = "1" ]; then extras="${extras}&fresh=true"; fi
  if [ "$CACHEBUST" = "1" ]; then extras="${extras}&cachebust=$(date +%s)-$RANDOM"; fi
  local url="https://api.mapbox.com/styles/v1/${STYLE_USER}/${STYLE_ID}/static/${bbox}/${w}x${h}${RETINA}?access_token=${MAPBOX_TOKEN}&logo=false&attribution=false${extras}"
  echo "→ Fetch $out"
  curl --fail --silent --show-error -o "$out" "$url" || { echo "curl failed for: $url"; return 1; }
  if ! file "$out" | grep -q "PNG image data"; then
    echo "Tile not PNG (Mapbox error). Server said:"; head -200 "$out"; return 1
  fi
}

# Crop a tile on internal seams to hide anti-aliasing/label edges and optional bottom area
crop_tile_for_stitch () {
  local img="$1" r="$2" c="$3" dst="$4"
  local rf
  case "$RETINA" in *@3x*) rf=3;; *@2x*) rf=2;; *) rf=1;; esac
  # Get current dimensions
  local id_cmd="identify"; [ "$IM" = "magick" ] && id_cmd="magick identify"
  local dims
  if ! dims=$(sh -c "$id_cmd -format '%w %h' '$img'"); then echo "identify failed for $img"; return 1; fi
  local w h; w=$(echo "$dims" | awk '{print $1}'); h=$(echo "$dims" | awk '{print $2}')
  # Compute per-side crops
  local left=0 right=0 top=0 bottom=$((CROP_BOTTOM*rf))
  local seam=$((SEAM_PX*rf))
  [ $c -gt 0 ] && left=$seam
  [ $c -lt $((COLS-1)) ] && right=$seam
  # Vertical seams: crop top if there is a row above; crop bottom if there is a row below
  [ $r -lt $((ROWS-1)) ] && top=$seam
  [ $r -gt 0 ] && bottom=$((bottom+seam))
  # New geometry
  local new_w=$((w-left-right))
  local new_h=$((h-top-bottom))
  # Perform crop from top-left offset (left,top)
  $IM "$img" -crop ${new_w}x${new_h}+${left}+${top} +repage "$dst"
}

# ---- Grid math (equal spacing in Web Mercator Y for perfect seam alignment) ----
lon_step=$(awk -v a="$LON_MIN" -v b="$LON_MAX" -v n="$COLS" 'BEGIN{printf "%.10f",(b-a)/n}')
lon_step_rad=$(awk -v d="$lon_step" 'BEGIN{printf "%.12f",d*atan2(0,-1)/180}')

# Functions to convert between lat and Web Mercator Y
merc_y_py='import math,sys; lat=float(sys.argv[1]); lat=max(min(lat,85.05112878),-85.05112878); print(math.log(math.tan(math.pi/4 + math.radians(lat)/2)))'
inv_merc_y_py='import math,sys; y=float(sys.argv[1]); print(math.degrees(2*math.atan(math.exp(y)) - math.pi/2))'

y_min=$(python3 -c "$merc_y_py" "$LAT_MIN")
y_max=$(python3 -c "$merc_y_py" "$LAT_MAX")
y_step=$(awk -v a="$y_min" -v b="$y_max" -v n="$ROWS" 'BEGIN{printf "%.12f",(b-a)/n}')

echo "Downloading ${COLS}x${ROWS} = $((COLS*ROWS)) tiles…"
for ((r=0; r<ROWS; r++)); do
  y_lo=$(awk -v a="$y_min" -v s="$y_step" -v r="$r" 'BEGIN{printf "%.12f",a+s*r}')
  y_hi=$(awk -v lo="$y_lo" -v s="$y_step" 'BEGIN{printf "%.12f",lo+s}')
  lat_lo=$(python3 -c "$inv_merc_y_py" "$y_lo")
  lat_hi=$(python3 -c "$inv_merc_y_py" "$y_hi")
  # Compute per-row dimensions that match Mercator bbox aspect ratio and fit <= 1280x1280
  dy=$(awk -v hi="$y_hi" -v lo="$y_lo" 'BEGIN{printf "%.12f",hi-lo}')
  ratio=$(awk -v dy="$dy" -v dx="$lon_step_rad" 'BEGIN{printf "%.12f",dy/dx}')
  maxW=$SIZE_W; if [ $maxW -gt 1280 ]; then maxW=1280; fi
  maxH=$SIZE_H; if [ $maxH -gt 1280 ]; then maxH=1280; fi
  # First try using maxW
  row_w=$maxW
  row_h=$(awk -v w="$row_w" -v r="$ratio" 'BEGIN{printf "%d",(w*r+0.5)}')
  if [ $row_h -gt $maxH ]; then
    row_h=$maxH
    row_w=$(awk -v h="$row_h" -v r="$ratio" 'BEGIN{printf "%d",(h/r+0.5)}')
  fi
  if [ $row_w -lt 1 ]; then row_w=1; fi
  if [ $row_h -lt 1 ]; then row_h=1; fi
  row_pngs=()
  for ((c=0; c<COLS; c++)); do
    lon_lo=$(awk -v a="$LON_MIN" -v s="$lon_step" -v c="$c" 'BEGIN{printf "%.6f",a+s*c}')
    lon_hi=$(awk -v lo="$lon_lo" -v s="$lon_step" 'BEGIN{printf "%.6f",lo+s}')
    out="tiles/tile_r${r}_c${c}.png"
    bbox=$(bbox_enc "$lon_lo" "$lat_lo" "$lon_hi" "$lat_hi")
    if [ "$REUSE_TILES" = "1" ] && [ -f "$out" ]; then
      echo "→ Reuse $out"
      :
    else
      fetch_tile "$bbox" "$out" "$row_w" "$row_h"
    fi
    cropped_out="$CROPPED_DIR/tile_r${r}_c${c}.png"
    crop_tile_for_stitch "$out" "$r" "$c" "$cropped_out"
    row_pngs+=("$cropped_out")
  done
  # Stitch row r (inputs first, then +append)
  "$IM" "${row_pngs[@]}" +append "rows/row_${r}.png"
done

# Stitch rows into final (north → south). Build reversed list so the northernmost row is on top.
rows_to_stack=()
for ((rr=ROWS-1; rr>=0; rr--)); do
  rows_to_stack+=("rows/row_${rr}.png")
done
"$IM" "${rows_to_stack[@]}" -append "$OUT"

# Compute final pixel dimensions dynamically
case "$RETINA" in
  *@3x*) RF=3 ;;
  *@2x*) RF=2 ;;
  *)     RF=1 ;;
esac
FINAL_W=$((COLS*SIZE_W*RF))
FINAL_H=$((ROWS*SIZE_H*RF))
echo "Done: $OUT  (~${FINAL_W}x${FINAL_H} px)"