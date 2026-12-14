#!/bin/bash
# Ganzer Auszug in einem Ordner: Download von Geofabrik, Filtern mit osmium, auszug.py.
#   auszug.sh <region> <arbeitsordner>
# Ergebnis im Arbeitsordner: ausgabe/osm-adressen.csv.gz, ausgabe/stand.json, osm-stand.txt.
# Läuft im Container aus dem Dockerfile (bau-auszug.sh), geht aber auch mit osmium-tool und
# Python (requirements.txt) direkt.
set -euo pipefail
REGION=${1:?Region fehlt, z. B. europe/germany}
HIER=$(cd "$(dirname "$0")" && pwd)
cd "${2:?Arbeitsordner fehlt}"
osmium --version | head -1
df -h . | tail -1
free -g | head -2

quelle="https://download.geofabrik.de/${REGION}-latest.osm.pbf"
cache_genutzt=0
if [ "$REGION" = "europe/germany" ] && [ -n "${OSM_CACHE_DIR:-}" ] && [ -d "$OSM_CACHE_DIR" ] && [ ! -L "$OSM_CACHE_DIR" ]; then
  cache_pbf="$OSM_CACHE_DIR/germany-latest.osm.pbf"
  cache_md5="$OSM_CACHE_DIR/germany-latest.osm.pbf.md5"
  max_alter_s=$(( ${OSM_CACHE_MAX_TAGE:-6} * 86400 ))
  if [ -f "$cache_pbf" ] && [ ! -L "$cache_pbf" ] && [ -f "$cache_md5" ] && [ ! -L "$cache_md5" ]; then
    alter_s=$(( $(date +%s) - $(stat -c %Y "$cache_pbf") ))
    soll_md5=$(awk 'NR==1{print tolower($1)}' "$cache_md5" 2>/dev/null || true)
    if [ "$alter_s" -ge 0 ] && [ "$alter_s" -le "$max_alter_s" ] && [[ "$soll_md5" =~ ^[0-9a-f]{32}$ ]]; then
      echo "== Cache ($OSM_CACHE_DIR, Alter $((alter_s / 3600)) h): $REGION"
      if cp -- "$cache_pbf" region.osm.pbf && cp -- "$cache_md5" region.osm.pbf.md5 \
        && printf '%s  region.osm.pbf\n' "$soll_md5" | md5sum -c -; then
        cache_genutzt=1
      else
        echo "Cache-Übernahme oder MD5-Prüfung fehlgeschlagen – falle auf Geofabrik-Download zurück" >&2
        rm -f region.osm.pbf region.osm.pbf.md5
      fi
    else
      echo "Cache übersprungen (Alter ${alter_s}s, Grenze ${max_alter_s}s) – lade von Geofabrik"
    fi
  fi
fi

if [ "$cache_genutzt" -ne 1 ]; then
  echo "== Download (Geofabrik): $REGION"
  # Abgebrochene Übertragungen setzen dort fort, wo sie standen (-C -). Fortschritt alle paar Sekunden,
  # damit der Bau-Server einen langsamen Download nicht für hängend hält.
  for versuch in 1 2 3 4 5; do
    curl -fSL --no-progress-meter -C - -A 'adressreferenz-osm (https://github.com/bobbykr/adressreferenz-osm)' \
      -o region.osm.pbf "$quelle" & lader=$!
    while kill -0 "$lader" 2>/dev/null; do sleep 20; kill -0 "$lader" 2>/dev/null && echo "  … $(du -h region.osm.pbf 2>/dev/null | cut -f1)"; done
    wait "$lader" && break
    [ "$versuch" = 5 ] && { echo "Download fünfmal abgebrochen" >&2; exit 1; }
    echo "Download abgebrochen (Versuch $versuch), setze fort …"; sleep 30
  done
  if curl -fsSL --retry 3 -o region.osm.pbf.md5 "${quelle}.md5"; then
    echo "$(cut -d' ' -f1 region.osm.pbf.md5)  region.osm.pbf" | md5sum -c -
  else
    echo "Keine MD5-Datei für ${REGION}, Prüfung über osmium"
  fi
fi
osmium fileinfo -g header.option.osmosis_replication_timestamp region.osm.pbf > osm-stand.txt || echo unbekannt > osm-stand.txt
ls -la region.osm.pbf
echo "OSM-Stand: $(cat osm-stand.txt)"

echo "== Filtern (osmium)"
# Adressen, alle Wege (ohne access-Filter) und PLZ-Gebiete samt referenzierter Knoten.
osmium tags-filter region.osm.pbf nwr/addr:housenumber w/highway r/boundary=postal_code -o adressen.osm.pbf
osmium tags-filter adressen.osm.pbf r/boundary=postal_code -o plz.osm.pbf
rm region.osm.pbf
ls -la ./*.osm.pbf

echo "== Auszug"
args=(--plz plz.osm.pbf --adressen adressen.osm.pbf --ziel ausgabe)
case "$REGION" in
  europe/germany)
    # Untergrenzen gegen kaputte Läufe: ein unvollständiger Auszug wird nie „latest“.
    # Erster Lauf 07.10.2026: 8.413 PLZ, 1.355.918 Straßen je PLZ, 20.037.792 Hausnummern.
    args+=(--min-plz 8000 --min-strassen 1250000 --min-hausnummern 18000000 --pruefe 'Winkelstraße|42551|10') ;;
  */duesseldorf-regbez|*/nordrhein-westfalen)
    args+=(--pruefe 'Winkelstraße|42551|10') ;;
esac
/usr/bin/time -v python3 "$HIER/auszug.py" "${args[@]}" 2> >(tee zeit.txt >&2)
grep -E 'Maximum resident|Elapsed' zeit.txt || true
rm -f ./*.osm.pbf
