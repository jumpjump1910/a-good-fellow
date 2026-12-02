#!/usr/bin/env bash
# Enumerate the complete open-PR inventory and fail if GitHub search is partial.
set -Eeuo pipefail

export GH_PROMPT_DISABLED=1
export NO_COLOR=1
export LC_ALL=C

INVENTORY_LIB="$(CDPATH='' cd "$(dirname "$0")" && pwd -P)/lib.sh"
[ -f "$INVENTORY_LIB" ] && [ ! -L "$INVENTORY_LIB" ] || { printf 'pr-inventory: lib.sh is missing or unsafe\n' >&2; exit 64; }
LIB_TOOL='pr-inventory'
. "$INVENTORY_LIB"

viewer=$(gh api user --jq .login)
case "$viewer" in ''|*[!A-Za-z0-9_.-]*) printf 'pr-inventory: invalid viewer login\n' >&2; exit 64 ;; esac

FILTER='
(["META",(.total_count|tostring),(.incomplete_results|tostring),(.items|length|tostring)] | @tsv),
(.items[] | ["ITEM",.repository_url,(.number|tostring),(.user.login // ""),.html_url,((.draft // false)|tostring)] | @tsv)'

# REST search has its own secondary rate limit that can block every sweep for hours
# while GraphQL search keeps working, so a rate-limited REST search switches the rest
# of the run to GraphQL. Both emit the same META/ITEM stream and pass the same checks.
RATE_LIMITED=75
SEARCH_BACKEND=rest
INVENTORY_TMP=$(mktemp -d "${TMPDIR:-/tmp}/good-fellow-pr-inventory-tmp.XXXXXX")
SEARCH_ERR="$INVENTORY_TMP/search.err"
# A file, not a variable: rounds run in command substitutions, and the cache must
# survive them so each bot author costs one REST lookup per run.
AUTHOR_CACHE="$INVENTORY_TMP/authors.tsv"
: > "$AUTHOR_CACHE"
trap 'rm -f "$SEARCH_ERR" "$AUTHOR_CACHE"; rmdir "$INVENTORY_TMP"' EXIT

GRAPHQL_QUERY='query($q: String!, $endCursor: String) {
  search(query: $q, type: ISSUE, first: 100, after: $endCursor) {
    issueCount
    pageInfo { hasNextPage endCursor }
    nodes { ... on PullRequest { number url isDraft author { __typename login } repository { nameWithOwner } } }
  }
}'
# GraphQL names bots and deleted users differently from REST (copilot-swe-agent vs
# Copilot, null vs ghost), so those authors are marked with a leading "-" and their
# GraphQL identity (empty for a deleted user) for a REST lookup that keeps rows identical.
GRAPHQL_FILTER='
(["META",(.data.search.issueCount|tostring),"false",(.data.search.nodes|length|tostring)] | @tsv),
(.data.search.nodes[] | ["ITEM","https://api.github.com/repos/"+.repository.nameWithOwner,(.number|tostring),
  (if .author.__typename == "User" then .author.login
   elif .author == null then "-" else "-"+.author.__typename+":"+.author.login end),
  .url,(.isDraft|tostring)] | @tsv)'

rest_search() {
  gh api -X GET search/issues -f q="$1" -f per_page=100 \
    -f sort=created -f order=asc \
    --paginate --jq "$FILTER" 2> "$SEARCH_ERR" && return 0
  local status=$?
  cat "$SEARCH_ERR" >&2
  if grep -qi 'rate limit' "$SEARCH_ERR"; then return "$RATE_LIMITED"; fi
  return "$status"
}

graphql_search() {
  local payload line kind a b c d e key
  payload=$(gh api graphql --paginate -f q="$1" -f query="$GRAPHQL_QUERY" \
    --jq "$GRAPHQL_FILTER") || return $?
  while IFS= read -r line; do
    IFS=$'\t' read -r kind a b c d e <<EOF
$line
EOF
    if [ "$kind" = ITEM ]; then
      case "$c" in
        -) key="pr:$a/$b" ;;
        -*) key=${c#-} ;;
        *) key='' ;;
      esac
      if [ -n "$key" ]; then
        c=$(awk -F '\t' -v key="$key" '$1 == key { print $2; exit }' "$AUTHOR_CACHE")
        if [ -z "$c" ]; then
          c=$(gh api "repos/${a#https://api.github.com/repos/}/pulls/$b" --jq '.user.login') || return $?
          [ -n "$c" ] || { printf 'pr-inventory: empty REST author login\n' >&2; return 1; }
          printf '%s\t%s\n' "$key" "$c" >> "$AUTHOR_CACHE"
        fi
        line="$kind"$'\t'"$a"$'\t'"$b"$'\t'"$c"$'\t'"$d"$'\t'"$e"
      fi
    fi
    printf '%s\n' "$line"
  done <<EOF
$payload
EOF
}

search_once() {
  local query=$1 payload expected='' fetched=0 kind a b c d e items='' rendered unique_count
  payload=$("${SEARCH_BACKEND}_search" "$query") || return $?
  while IFS=$'\t' read -r kind a b c d e; do
    case "$kind" in
      META)
        case "$a" in ''|*[!0-9]*) printf 'pr-inventory: invalid total_count\n' >&2; return 1 ;; esac
        case "$c" in ''|*[!0-9]*) printf 'pr-inventory: invalid page count\n' >&2; return 1 ;; esac
        [ "$b" = false ] || { printf 'pr-inventory: GitHub reported incomplete search results\n' >&2; return 1; }
        [ "$a" -le 1000 ] || { printf 'pr-inventory: GitHub search exceeds the 1000-result API cap\n' >&2; return 1; }
        if [ -z "$expected" ]; then expected=$a; else [ "$expected" = "$a" ] || { printf 'pr-inventory: total_count changed during pagination\n' >&2; return 1; }; fi
        fetched=$((fetched + c))
        ;;
      ITEM)
        items="${items}${items:+
}${a}\t${b}\t${c}\t${d}\t${e}"
        ;;
      *) printf 'pr-inventory: malformed search page\n' >&2; return 1 ;;
    esac
  done <<EOF
$payload
EOF
  [ -n "$expected" ] || { printf 'pr-inventory: search returned no response page\n' >&2; return 1; }
  [ "$fetched" -eq "$expected" ] || { printf 'pr-inventory: fetched item count does not match total_count\n' >&2; return 1; }
  rendered=$(printf '%b\n' "$items" | sed '/^$/d' | sort -u)
  unique_count=$(printf '%s\n' "$rendered" | awk 'NF { count++ } END { print count+0 }')
  [ "$unique_count" -eq "$expected" ] || { printf 'pr-inventory: duplicate/missing items across search pages\n' >&2; return 1; }
  [ -z "$rendered" ] || printf '%s\n' "$rendered"
}

inventory_round() {
  # `involves:` already covers author, assignee, mention, and commenter, so a
  # separate `author:` search can never add a row; `review-requested:` is the
  # only qualifier not covered.
  local involves requested
  involves=$(search_once "is:pr is:open involves:$viewer") || return $?
  requested=$(search_once "is:pr is:open review-requested:$viewer") || return $?
  printf '%s\n%s\n' "$involves" "$requested" \
    | sed '/^$/d' \
    | sort \
    | validate_dedupe_rows
}

run_round() {
  local status=0
  ROUND=$(inventory_round) || status=$?
  if [ "$status" -eq "$RATE_LIMITED" ] && [ "$SEARCH_BACKEND" = rest ]; then
    printf 'pr-inventory: REST search is rate limited; using GraphQL search for the rest of this run\n' >&2
    SEARCH_BACKEND=graphql
    status=0
    ROUND=$(inventory_round) || status=$?
  fi
  return "$status"
}

run_round
first_round=$ROUND
run_round
second_round=$ROUND
if [ "$first_round" = "$second_round" ]; then
  [ -z "$first_round" ] || printf '%s\n' "$first_round"
else
  # Live churn between the rounds (a PR opened, closed, or redrafted) must not
  # zero out the whole tick: rows identical in both rounds are individually
  # safe — every mutation is still guarded per-PR downstream — so emit the
  # intersection and let the differing rows surface on the next tick.
  printf 'pr-inventory: membership changed between verification rounds; emitting the stable intersection\n' >&2
  comm -12 \
    <(printf '%s\n' "$first_round") \
    <(printf '%s\n' "$second_round")
fi
