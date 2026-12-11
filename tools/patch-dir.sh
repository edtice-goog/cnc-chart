#!/usr/bin/env bash
# Make and check the patch directory for one CNC version and level.
#
#   tools/patch-dir.sh <version> <level> <out-dir> [--draft] [--tgz <file>]
#
#   <level>  basic (branch cnc-<version>), secured (cnc-<version>-secured), fixed (cnc-<version>-fixed)
#   <out-dir> gets the directory cnc-<version>[-<level>]/ holding vendor.sha256 and the patches
#             (git format-patch vendor/cnc-<version>..<branch> -- cnc), each complete against the published tgz.
#
# The directory is delivered only if every check passes:
#   1. the published tgz has the sha256 that vendor/cnc-<version>'s commit message names, and its contents are exactly
#      that commit's tree;
#   2. the branch is linear from vendor/cnc-<version> (no merges: format-patch drops them);
#   3. every patch names a vendor ticket, CNC-<n> or COVERITY-<n> (the defect it works around; COVERITY tickets are
#      moving to CNC), in its message or, for a commit
#      published before the rule, in a git note (refs/notes/commits, which format-patch --notes carries);
#   4. the patches, applied in order to the published tgz, give exactly the branch's tree;
#   5. the chart's version is <version> (puppet reads it);
#   6. helm template renders with tools/check-values.yaml, then tools/check-values.d/*.yaml and global.imageVersion
#      (as puppet renders its hosts), and the images it lists are
#      printed, found as EzUpgrade's get_images finds them: every `image: <ref>` or `value: <ref>` line (a leading
#      "- " allowed, quotes stripped) whose ref looks like registry/path:tag. An image the cluster runs that isn't on
#      such a line won't be copied. Images not at check-values' imageRegistry are flagged: get_images refuses them.
#      Every POSTGRES_DATABASE is one of puppet's names (cim, cim-scan, cim-storage, and AI triage's
#      triage-suggestion-service), and each of the first three is used: if a patch moved the keys puppet sets, its
#      hosts would come up on the vendor's default names, which on an existing host are new, empty databases.
#   7. secured and fixed only: every pod the render makes meets Pod Security "restricted" (tools/pss-check.py, with
#      PyYAML), except the containers puppet's values add (a warning).
# --draft turns 3 and a missing helm into warnings; a draft directory is never delivered.
# --tgz uses a local copy of the vendor tgz instead of downloading it (it's still checked).
set -euo pipefail

die() { echo "patch-dir: $*" >&2; exit 1; }
warn() { echo "patch-dir: WARNING: $*" >&2; }

[ $# -ge 3 ] || die "usage: tools/patch-dir.sh <version> <basic|secured|fixed> <out-dir> [--draft] [--tgz <file>]"
version=$1 level=$2 out=$3; shift 3
draft=0 tgz=""
while [ $# -gt 0 ]; do
  case $1 in
    --draft) draft=1 ;;
    --tgz) tgz=$2; shift ;;
    *) die "unknown option $1" ;;
  esac
  shift
done

case $level in
  basic) branch=cnc-$version ;;
  secured|fixed) branch=cnc-$version-$level ;;
  *) die "level must be basic, secured or fixed" ;;
esac
name=$branch
g() { git -c core.autocrlf=false -c core.eol=lf "$@"; }
repo=$(g rev-parse --show-toplevel)
cd "$repo"

vendor=vendor/cnc-$version
g rev-parse -q --verify "$vendor^{commit}" >/dev/null || die "no tag $vendor"
g rev-parse -q --verify "$branch^{commit}" >/dev/null || die "no branch $branch"
g merge-base --is-ancestor "$vendor" "$branch" || die "$branch isn't built on $vendor"

# 1. The published tgz.
sha=$(g log -1 --format=%B "$vendor" | grep -oE 'sha256 [0-9a-f]{64}' | head -1 | cut -d' ' -f2) \
  || die "$vendor's commit message names no sha256"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
if [ -z "$tgz" ]; then
  tgz=$work/cnc-$version.tgz
  curl -fsSL -o "$tgz" "https://repo.blackduck.com/cloudnative/cnc-$version.tgz" || die "can't download cnc-$version.tgz"
fi
got=$(sha256sum "$tgz" | cut -d' ' -f1)
[ "$got" = "$sha" ] || die "cnc-$version.tgz has sha256 $got, not $sha"
mkdir "$work/vendor" "$work/applied" "$work/branch"
tar -xzf "$tgz" -C "$work/vendor"
g archive "$vendor" cnc | tar -x -C "$work/branch"
diff -r "$work/vendor/cnc" "$work/branch/cnc" >/dev/null || die "the tgz's contents differ from $vendor's tree"
rm -rf "$work/branch/cnc"

# 2. Linear.
[ -z "$(g rev-list --merges "$vendor..$branch")" ] || die "$branch has merge commits since $vendor; cherry-pick instead"

# The patches.
dir=$out/$name
[ ! -e "$dir" ] || die "$dir exists already"
mkdir -p "$dir"
g format-patch -q --notes --no-signature --zero-commit -o "$dir" "$vendor..$branch" -- cnc
echo "$sha  cnc-$version.tgz" > "$dir/vendor.sha256"
count=$(ls "$dir"/*.patch 2>/dev/null | wc -l)

# 3. Each patch names its vendor defect.
for p in "$dir"/*.patch; do
  [ -e "$p" ] || break
  msg=$(sed -n '/^Subject: /,/^diff --git /p' "$p")
  if ! grep -qE '(CNC|COVERITY)-[0-9]+' <<<"$msg"; then
    if [ $draft = 1 ]; then warn "$(basename "$p") names no vendor ticket (CNC-<n> or COVERITY-<n>)"
    else rm -rf "$dir"; die "$(basename "$p") names no vendor ticket (CNC-<n> or COVERITY-<n>)"; fi
  fi
done

# 4. Applied to the tgz, the patches give the branch.
cp -r "$work/vendor/cnc" "$work/applied/cnc"
for p in "$dir"/*.patch; do
  [ -e "$p" ] || break
  (cd "$work/applied" && g apply --whitespace=nowarn "$p") || { rm -rf "$dir"; die "$(basename "$p") doesn't apply"; }
done
g archive "$branch" cnc | tar -x -C "$work/branch"
diff -r "$work/applied/cnc" "$work/branch/cnc" >/dev/null || { rm -rf "$dir"; die "the patched tgz differs from $branch"; }

# 5. The version.
v=$(sed -n 's/^version:[[:space:]]*//p' "$work/applied/cnc/Chart.yaml" | tr -d "\"'\r ")
[ "$v" = "$version" ] || { rm -rf "$dir"; die "the chart's version is $v, not $version"; }

# 6. helm template.
if command -v helm >/dev/null; then
  vf=(-f "$repo/tools/check-values.yaml"); for f in "$repo"/tools/check-values.d/*.yaml; do vf+=(-f "$f"); done
  vf+=(--set "global.imageVersion=$version")      # puppet sets the version it installs
  helm template cnc "$work/applied/cnc" "${vf[@]}" > "$work/rendered.yaml" 2>"$work/helm.err" \
    || { cat "$work/helm.err" >&2; rm -rf "$dir"; die "helm template fails"; }
  # as get_images finds them: `image: <ref>` or `value: <ref>` lines whose ref is registry/path:tag or @sha256
  images=$(sed -nE 's/^[[:space:]]*(-[[:space:]]*)?(image|value):[[:space:]]*//p' "$work/rendered.yaml" | tr -d "\"'\r" \
    | grep -E '^[a-z0-9.-]+(:[0-9]+)?/[A-Za-z0-9._/-]+(:[A-Za-z0-9._-]+|@sha256:[0-9a-f]{64})$' | sort -u || true)
  registry=$(sed -n 's/^imageRegistry:[[:space:]]*//p' "$repo/tools/check-values.yaml" | tr -d "\"' \r")
  echo "images helm template lists (as get_images finds them):"; sed 's/^/  /' <<<"$images"
  elsewhere=$(grep -v "^$registry/" <<<"$images" || true)
  if [ -n "$elsewhere" ]; then
    msg="not at imageRegistry $registry, which get_images refuses: $(tr '\n' ' ' <<<"$elsewhere")"
    if [ $draft = 1 ]; then warn "$msg"; else rm -rf "$dir"; die "$msg"; fi
  fi
  # the database names puppet sets (check-values.yaml's cim, scan-service and storage-service postgres.database)
  dbs=$(grep -A1 -E '^[[:space:]]*-[[:space:]]*name:[[:space:]]*"?POSTGRES_DATABASE"?[[:space:]]*$' "$work/rendered.yaml"     | sed -nE 's/^[[:space:]]*value:[[:space:]]*//p' | tr -d "\"'" | sort -u)
  stray=$(grep -vxE 'cim|cim-scan|cim-storage|triage-suggestion-service' <<<"$dbs" || true)
  [ -z "$stray" ] || { rm -rf "$dir"; die "POSTGRES_DATABASE not one of puppet's names: $(tr '
' ' ' <<<"$stray")"; }
  for db in cim cim-scan cim-storage; do
    grep -qx "$db" <<<"$dbs" || { rm -rf "$dir"; die "no POSTGRES_DATABASE is $db, which puppet sets"; }
  done
  echo "databases: $(tr '
' ' ' <<<"$dbs")"
  # 7. secured and fixed: every pod meets Pod Security "restricted" (tools/pss-check.py, which needs PyYAML;
  # PYTHONPATH may point at it). Containers that puppet's values add, not the chart, only warn.
  if [ "$level" != basic ]; then
    py=""; for c in python3 "py -3" python; do $c -c 'import yaml' 2>/dev/null && { py=$c; break; }; done
    if [ -z "$py" ]; then
      if [ $draft = 1 ]; then warn "no Python with PyYAML: Pod Security not checked"
      else rm -rf "$dir"; die "no Python with PyYAML (set PYTHONPATH): can't check Pod Security restricted"; fi
    else
      pss=$($py "$repo/tools/pss-check.py" "$work/rendered.yaml" | tr -d '')
      echo "pod security: $(head -1 <<<"$pss")"
      fromvalues=$(tail -n +2 <<<"$pss" | grep -E ' (init:)?(minio-lifecycle|analysis-kits): ' || true)
      [ -z "$fromvalues" ] || warn "puppet's own containers aren't restricted: $(cut -d: -f1-2 <<<"$fromvalues" | sort -u | tr '
' ' ')"
      chart=$(tail -n +2 <<<"$pss" | grep -vE ' (init:)?(minio-lifecycle|analysis-kits): ' || true)
      [ -z "$chart" ] || { echo "$chart" >&2; rm -rf "$dir"; die "pods that don't meet Pod Security restricted"; }
    fi
  fi
elif [ $draft = 1 ]; then warn "no helm: images not listed"
else rm -rf "$dir"; die "no helm: can't check helm template"; fi

[ $draft = 1 ] && warn "DRAFT: $dir is not for delivery"
echo "$dir: $count patches against cnc-$version.tgz (sha256 $sha)"
