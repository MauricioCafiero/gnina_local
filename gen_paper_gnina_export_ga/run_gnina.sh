#!/usr/bin/env bash
# GNINA CNN rescoring of the saved Vina pose ensembles. RUNS ON THE LINUX BOX,
# not the Mac (no Apple Silicon GNINA build).
#
# Two runs, kept separate (agreed 2026-12-04):
#
#   MODE=score     --score_only  leaves every pose exactly where Vina put it,
#                  so Vina and GNINA are compared on the SAME pose set. This is
#                  the clean head-to-head.
#   MODE=minimize  --minimize    locally relaxes each pose in the CNN/Vina
#                  potential. The poses MOVE, so its numbers are not a
#                  like-for-like rescore -- they are a second, separate result.
#                  minimizedRMSD says how far each pose travelled.
#
# Usage, from the unpacked export directory:
#     MODE=score    ./run_gnina.sh
#     MODE=minimize ./run_gnina.sh
#     CNN=dense MODE=score ./run_gnina.sh
#
# Pose sets are kept in SEPARATE directories throughout. The same mol_id exists
# at exhaustiveness 8 and 32 with the same filename, so flattening them into
# one directory would overwrite 307 ensembles and silently mix two protocols.
#
# Outputs, per mode, so the two runs do not collide:
#     gnina_raw_<MODE>/<pose_set>/<mol_id>.sdf
#     gnina_scores_<MODE>.csv     <- carries pose_set, so it joins manifest.csv
#
# Resumable: molecules whose output SDF already exists are skipped.
#
# This is the version that actually produced the committed results
# (parallel workers, default model ensemble). The copy brought back
# from the Linux box is kept verbatim as run_gnina_linux_patched.sh.

set -u

RECEPTOR="${RECEPTOR:-receptor/sult1a3_2A3R_chainA_pap.pdb}"
CNN="${CNN:-}"   # default: gnina's built-in default model ensemble; pass e.g. CNN=dense for a single model
case "$CNN" in
    "") CNN_ARG_STR="" ; CNN_LABEL=default_ensemble ;;
    *)  CNN_ARG_STR="--cnn $CNN" ; CNN_LABEL=$CNN ;;
esac
WORKERS="${WORKERS:-6}"   # gnina score_only is single-threaded, so run WORKERS molecules in parallel
EXTRA_FLAGS="${EXTRA_FLAGS:-}"   # e.g. EXTRA_FLAGS="--cpu 1" to cap gnina's internal thread pool per worker
GNINA="${GNINA:-gnina}"
MODE="${MODE:-score}"
case "$MODE" in
    score)    GNINA_FLAGS=(--score_only) ;;
    minimize) GNINA_FLAGS=(--minimize) ;;
    *) echo "FATAL: MODE must be 'score' or 'minimize', got '$MODE'"; exit 1 ;;
esac
GNINA_FLAGS_STR="${GNINA_FLAGS[*]}"   # array vars don't survive 'export' into xargs subshells
OUT_DIR="${OUT_DIR:-gnina_raw_$MODE}"
SCORES="${SCORES:-gnina_scores_$MODE.csv}"

command -v "$GNINA" >/dev/null 2>&1 || { echo "FATAL: $GNINA not on PATH"; exit 1; }
[ -f "$RECEPTOR" ] || { echo "FATAL: receptor not found: $RECEPTOR"; exit 1; }

# Unpack each shipped archive into its OWN directory under poses/.
for arch in poses_*.tar.gz; do
    [ -f "$arch" ] || continue
    set_name="${arch%.tar.gz}"; set_name="${set_name#poses_}"
    dest="poses/$set_name"
    if [ ! -e "$dest/.unpacked" ]; then
        mkdir -p "$dest"
        echo "unpacking $arch -> $dest"
        tar -xzf "$arch" -C "$dest" --strip-components=1 || exit 1
        touch "$dest/.unpacked"
    fi
done

echo "receptor : $RECEPTOR"
echo "mode     : $MODE  (${GNINA_FLAGS[*]})"
echo "CNN      : ${CNN_LABEL:-$CNN}"
echo "workers  : $WORKERS"
echo "gnina    : $($GNINA --version 2>&1 | head -1)"

total=0
for d in poses/*/; do
    n=$(find "$d" -name '*.sdf' | wc -l)
    echo "  $(basename "$d"): $n ensembles"
    total=$((total + n))
done
echo "total    : $total ensembles"
[ "$total" -gt 0 ] || { echo "FATAL: no pose SDFs found"; exit 1; }

run_one() {
    f="$1"
    set_name=$(basename "$(dirname "$f")")
    mol=$(basename "$f" .sdf)
    out="$OUT_DIR/$set_name/$mol.sdf"
    [ -s "$out" ] && return 0
    mkdir -p "$OUT_DIR/$set_name"
    "$GNINA" -r "$RECEPTOR" -l "$f" \
             $GNINA_FLAGS_STR --cnn_scoring rescore ${CNN_ARG_STR} ${EXTRA_FLAGS} \
             --out "$out" > "$OUT_DIR/$set_name/$mol.log" 2>&1 \
        || echo "WARN: gnina failed on $set_name/$mol (see $OUT_DIR/$set_name/$mol.log)"
}

export GNINA RECEPTOR GNINA_FLAGS_STR OUT_DIR CNN_ARG_STR EXTRA_FLAGS
export -f run_one
find poses -name '*.sdf' | xargs -P "$WORKERS" -n 1 bash -c 'run_one "$@"' _
echo "scoring done, $total ensembles"

# Flatten the scored SDFs into one CSV. GNINA writes CNNscore / CNNaffinity /
# minimizedAffinity / minimizedRMSD as SDF data fields, one record per pose, in
# input order -- so record N here is pose N of the Vina ensemble, which is what
# lets insite_mode from manifest.csv still apply.
python3 - "$OUT_DIR" "$SCORES" "$CNN_LABEL" "$MODE" <<'PY'
import csv, glob, os, sys
out_dir, scores_csv, cnn, mode = sys.argv[1:5]
DATA = ["CNNscore", "CNNaffinity", "CNN_VS", "minimizedAffinity",
        "minimizedRMSD"]
FIELDS = ["mol_id", "pose_set", "pose_index", "cnn_model", "mode"] + DATA

def records(path):
    """Yield one dict of SDF data fields per record, without RDKit."""
    cur, key = {}, None
    for line in open(path):
        if line.startswith("$$$$"):
            yield cur
            cur, key = {}, None
        elif line.startswith("> <") or line.startswith(">  <"):
            key = line[line.find("<") + 1:line.rfind(">")]
        elif key is not None and line.strip():
            cur.setdefault(key, line.strip())
            key = None

rows = []
for path in sorted(glob.glob(os.path.join(out_dir, "*", "*.sdf"))):
    pose_set = os.path.basename(os.path.dirname(path))
    mol = os.path.basename(path)[:-4]
    for n, rec in enumerate(records(path), 1):
        rows.append({"mol_id": mol, "pose_set": pose_set, "pose_index": n,
                     "cnn_model": cnn, "mode": mode,
                     **{k: rec.get(k, "") for k in DATA}})
with open(scores_csv, "w", newline="") as fh:
    w = csv.DictWriter(fh, fieldnames=FIELDS, extrasaction="ignore")
    w.writeheader()
    w.writerows(rows)
print(f"{len(rows)} pose scores -> {scores_csv}")
PY

echo "done ($MODE, CNN $CNN_LABEL). copy $SCORES back to the Mac."
if [ "$MODE" = minimize ]; then
    echo "ALSO copy back $OUT_DIR -- the minimized poses have moved, so the"
    echo "coordinates are needed to recompute centroid distances and re-apply"
    echo "the 6 A in-site filter. For MODE=score the poses are unchanged, so"
    echo "the CSV alone is enough."
fi
