# shellcheck shell=bash disable=SC2034 # globals are read by the sourcing scripts
# fm-self-update-source-lib.sh - the one reader of config/self-update-source.
# Sourced by bin/fm-update.sh and bin/fm-self-follow.sh; nothing else reads the
# file (docs/configuration.md "Self-update source" owns the operator contract).
#
# The file holds exactly one line:
#   <source> <branch> [rebuilt] [auto]
# <source> is a remote that already exists in the firstmate repository, or a
# URL or absolute path git can fetch from: any value containing ":" or starting
# with "/" is a URL, because no remote name can contain either. The optional
# flags may appear in any order, each at most once:
#   rebuilt  the primary may also move to a REBUILT branch (one that is not a
#            fast-forward of its tip) when every commit it holds beyond the
#            branch is present there by patch id or subject, after saving the
#            old tip as a backup branch (bin/fm-ff-lib.sh ff_rebuilt_move).
#   auto     bin/fm-watch.sh follows the branch without a manual
#            /updatefirstmate run (bin/fm-self-follow.sh).
#
# fm_self_update_source_read <file> <repo>
#   An absent file returns 0 with SELF_UPDATE_SOURCE empty (the origin path).
#   A usable file returns 0 and sets SELF_UPDATE_SOURCE, SELF_UPDATE_BRANCH,
#   SELF_UPDATE_REF (the local ref the branch is fetched into: the remote's own
#   refs/remotes/<remote>/<branch>, or refs/fm-self-update/<branch> for a URL),
#   SELF_UPDATE_REBUILT and SELF_UPDATE_AUTO (yes or no).
#   Anything present but unusable returns 1 with the reason in SELF_UPDATE_ERROR.
# fm_self_update_source_fetch <repo>
#   Fetches exactly the configured branch into SELF_UPDATE_REF.

SELF_UPDATE_SOURCE=""
SELF_UPDATE_BRANCH=""
SELF_UPDATE_REF=""
SELF_UPDATE_REBUILT=no
SELF_UPDATE_AUTO=no
SELF_UPDATE_ERROR=""

fm_self_update_source_fail() {  # <reason>
  SELF_UPDATE_ERROR=$1
  SELF_UPDATE_SOURCE=""
  SELF_UPDATE_BRANCH=""
  SELF_UPDATE_REF=""
  SELF_UPDATE_REBUILT=no
  SELF_UPDATE_AUTO=no
  return 1
}

fm_self_update_source_read() {  # <file> <repo>
  local file=$1 repo=$2 content lines source branch flag usage
  usage='expected exactly one line "<remote-or-url> <branch> [rebuilt] [auto]"'
  SELF_UPDATE_SOURCE=""
  SELF_UPDATE_BRANCH=""
  SELF_UPDATE_REF=""
  SELF_UPDATE_REBUILT=no
  SELF_UPDATE_AUTO=no
  SELF_UPDATE_ERROR=""
  [ -e "$file" ] || [ -L "$file" ] || return 0
  if [ -L "$file" ] || [ ! -f "$file" ] || [ ! -r "$file" ]; then
    fm_self_update_source_fail "not a readable regular file"
    return 1
  fi
  content=$(cat "$file") || { fm_self_update_source_fail "cannot be read"; return 1; }
  lines=$(printf '%s\n' "$content" | grep -c '')
  [ "$lines" -eq 1 ] || { fm_self_update_source_fail "$usage"; return 1; }
  case "$content" in
    *[[:cntrl:]]*) fm_self_update_source_fail "contains a control character"; return 1 ;;
  esac
  local -a words
  read -r -a words <<EOF
$content
EOF
  source=${words[0]-}
  branch=${words[1]-}
  if [ -z "$source" ] || [ -z "$branch" ]; then
    fm_self_update_source_fail "$usage"
    return 1
  fi
  for flag in "${words[@]:2}"; do
    case "$flag" in
      rebuilt)
        [ "$SELF_UPDATE_REBUILT" = no ] || { fm_self_update_source_fail "$usage"; return 1; }
        SELF_UPDATE_REBUILT=yes
        ;;
      auto)
        [ "$SELF_UPDATE_AUTO" = no ] || { fm_self_update_source_fail "$usage"; return 1; }
        SELF_UPDATE_AUTO=yes
        ;;
      *) fm_self_update_source_fail "$usage"; return 1 ;;
    esac
  done
  case "$branch" in
    -*) fm_self_update_source_fail "invalid branch name '$branch'"; return 1 ;;
  esac
  git check-ref-format "refs/heads/$branch" >/dev/null 2>&1 \
    || { fm_self_update_source_fail "invalid branch name '$branch'"; return 1; }
  case "$source" in
    -*) fm_self_update_source_fail "invalid remote name '$source'"; return 1 ;;
    *:*|/*) SELF_UPDATE_REF="refs/fm-self-update/$branch" ;;
    */*) fm_self_update_source_fail "invalid remote name '$source'"; return 1 ;;
    *)
      git -C "$repo" remote get-url "$source" >/dev/null 2>&1 \
        || { fm_self_update_source_fail "remote '$source' does not exist in $repo"; return 1; }
      SELF_UPDATE_REF="refs/remotes/$source/$branch"
      ;;
  esac
  SELF_UPDATE_SOURCE=$source
  SELF_UPDATE_BRANCH=$branch
}

fm_self_update_source_fetch() {  # <repo>
  git -C "$1" fetch --quiet --no-tags -- "$SELF_UPDATE_SOURCE" \
    "+refs/heads/$SELF_UPDATE_BRANCH:$SELF_UPDATE_REF" 2>/dev/null
}
