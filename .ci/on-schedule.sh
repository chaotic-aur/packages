#!/usr/bin/env bash
set -euo pipefail

# This script is triggered by a scheduled pipeline
# shellcheck source=./util.shlib
source .ci/util.shlib

# Read config file into global variables
UTIL_READ_CONFIG_FILE

export TMPDIR="${TMPDIR:-/tmp}"

# Special case: We are told to trigger a specific trigger
if [ -v TRIGGER ] && [[ "$TRIGGER" != "" ]]; then
  PACKAGES=()
  TO_BUILD=()
  UTIL_LOAD_PACKAGES
  for package in "${PACKAGES[@]}"; do
    unset VARIABLES
    declare -A VARIABLES=()
    if UTIL_READ_MANAGED_PACAKGE "$package" VARIABLES; then
      if [ -v "VARIABLES[CI_ON_TRIGGER]" ]; then
        if [ "${VARIABLES[CI_ON_TRIGGER]}" == "$TRIGGER" ]; then
          TO_BUILD+=("$package")
        fi
      fi
    fi
  done
  if [ ${#TO_BUILD[@]} -ne 0 ]; then
    .ci/schedule-packages.sh schedule "${TO_BUILD[@]}"
  fi
  exit 0
fi

UTIL_SET_GIT_IDENTITY

if [ -v TEMPLATE_ENABLE_UPDATES ] && [ "$TEMPLATE_ENABLE_UPDATES" == "true" ]; then
  { .ci/update-template.sh && UTIL_PRINT_INFO "Updated CI template." && exit 0; } || true
fi

if [[ "${SKIP_ON_COMMIT_CHECK:-false}" != "true" && -z "${CI_TEST_PACKAGE:-}" && -z "${CI_TEST_PACKAGES:-}" ]]; then
  # Check if the scheduled tag does not exist or scheduled does not point to HEAD
  if ! [ "$(git tag -l "scheduled")" ] || [ "$(git rev-parse HEAD)" != "$(git rev-parse scheduled)" ]; then
    UTIL_PRINT_ERROR "Previous on-commit pipeline did not seem to run successfully. Aborting."
    exit 1
  fi
else
  UTIL_PRINT_INFO "Skipping previous on-commit pipeline check because this is a test run or SKIP_ON_COMMIT_CHECK=true"
fi

PACKAGES=()
declare -A AUR_TIMESTAMPS
declare -A AUR_MAINTAINERS
LAST_AUR_TIMESTAMP=0
AUR_FETCH_FAILED=false
MODIFIED_PACKAGES=()
declare -A CHANGED_LIBS=()
DELETE_BRANCHES=()
UTIL_LOAD_PACKAGES
COMMIT="${COMMIT:-false}"
COMMIT_MESSAGE_PACKAGES=()

# Manage the .state worktree to confine the state of packages to a separate branch
# The goal is to keep the commit history clean
function manage_state() {
  if git show-ref --quiet "origin/state"; then
    git worktree add .state origin/state --detach -q
  else
    mkdir .state
  fi
  git worktree add .newstate -B state --orphan -q
}

# Collect timestamps and maintainer info for all AUR packages managed by this repository.
# $1 = Output associative timestamp array
# $2 = Output associative maintainers array
function collect_aur_info() {
  set -euo pipefail
  # shellcheck disable=SC2034
  local -n collect_aur_timestamps_output=$1
  # shellcheck disable=SC2034
  local -n collect_aur_maintainers_output=$2
  local AUR_PACKAGES=()

  if [ -f .ci/aur-state ]; then
    LAST_AUR_TIMESTAMP="$(<.ci/aur-state)"
  fi

  for package in "${PACKAGES[@]}"; do
    unset VARIABLES
    declare -A VARIABLES=()
    if UTIL_READ_MANAGED_PACAKGE "$package" VARIABLES; then
      if [ -v "VARIABLES[CI_PKGBUILD_SOURCE]" ]; then
        local PKGBUILD_SOURCE="${VARIABLES[CI_PKGBUILD_SOURCE]}"
        if [[ "$PKGBUILD_SOURCE" == aur ]]; then
          AUR_PACKAGES+=("$package")
        fi
      fi
    fi
  done

  # Only advance the watermark once a snapshot was actually fetched. Otherwise
  # a failed fetch would silently make the next run skip updates that happened
  # in the meantime.
  local AUR_SNAPSHOT_TIMESTAMP=""
  if UTIL_FETCH_AUR_INFO collect_aur_timestamps_output collect_aur_maintainers_output "${AUR_PACKAGES[*]}" AUR_SNAPSHOT_TIMESTAMP; then
    # Store how far the snapshot reaches instead of the wall clock. The dump lags
    # behind the live AUR, so a wall clock watermark covers packages the snapshot
    # never contained and skips them forever (e.g. zfs-dkms 2.4.4).
    if [ -n "$AUR_SNAPSHOT_TIMESTAMP" ]; then
      echo "$AUR_SNAPSHOT_TIMESTAMP" >.ci/aur-state
    fi
  else
    AUR_FETCH_FAILED=true
  fi
}

function collect_changed_libs() {
  set -euo pipefail

  if [ -z "$CI_LIB_DB" ]; then
    return 0
  fi
  if [ ! -f .state/.version-state ]; then
    touch .state/.version-state
  fi

  IFS=' ' read -r -a link_array <<<"${CI_LIB_DB//\"/}"

  local _TEMP_LIB
  _TEMP_LIB="$(mktemp -d)"

  # Parse all configured databases in parallel; each writes to its own state file
  local repo jobs=()
  for repo in "${link_array[@]}"; do
    # shellcheck disable=SC2086
    ( UTIL_PARSE_DATABASE "${repo}" "${_TEMP_LIB}" ) 2>/dev/null &
    jobs+=("$!")
  done

  for job in "${jobs[@]}"; do
    wait "$job" || true
  done

  cat "${_TEMP_LIB}"/version-state-* >"${_TEMP_LIB}/version-state" 2>/dev/null || true

  # Sort versions file in-place because comm requires it
  sort -o "${_TEMP_LIB}/version-state"{,}
  comm -13 .state/.version-state "${_TEMP_LIB}/version-state" >"$_TEMP_LIB/versions.diff"

  while IFS= read -r line; do
    IFS=':' read -r -a pkg <<<"$line"
    CHANGED_LIBS["${pkg[0]}"]="true"
  done <"$_TEMP_LIB/versions.diff"

  mv "${_TEMP_LIB}/version-state" .newstate/.version-state
  rm -rf "$_TEMP_LIB"
}

# Accumulate the update commits in memory and only commit once at the end of
# phase B, since create-pr no longer depends on the state of the main branch.
function generate-commit() {
  if [[ "$1" != ".final" ]]; then
    COMMIT_MESSAGE_PACKAGES+=("$1")
    COMMIT=true
    return
  fi

  local COMMIT_MESSAGE COMMIT_DESCRIPTION
  {
    read -r COMMIT_MESSAGE
    read -r COMMIT_DESCRIPTION
  } < <(UTIL_COMMIT_MESSAGE COMMIT_MESSAGE_PACKAGES "chore(update)" "changed")

  if [[ -v GITHUB_ACTIONS ]]; then
    COMMIT_MESSAGE+=" [skip ci]"
  fi

  local commit_args=("-q" "-m" "$COMMIT_MESSAGE")
  if [[ -n "$COMMIT_DESCRIPTION" ]]; then
    commit_args+=("-m" "$COMMIT_DESCRIPTION")
  fi

  git commit "${commit_args[@]}"
}

function update-lib-bump() {
  set -euo pipefail
  local bump=0
  local -n pkg_config=${1:-VARIABLES}

  if [[ ! -v pkg_config[CI_REBUILD_TRIGGERS] ]]; then
    return 0
  fi

  # Split the string on : into an array
  UTIL_PARSE_PACKAGELIST LIBS "${pkg_config[CI_REBUILD_TRIGGERS]}"
  for library in "${LIBS[@]}"; do
    if [[ -v CHANGED_LIBS["$library"] ]]; then
      bump=1
      break
    fi
  done

  if [ $bump -eq 1 ]; then
    UTIL_PRINT_INFO "$package: Bumping pkgrel of $package because of a detected library version change"

    local _PKGVER_IN_DB _DB_BASE _DB_BUMP

    # A package can be listed in several databases (e.g. ours and Arch extra).
    # Use the highest version, otherwise multiple lines end up in CI_PACKAGE_BUMP.
    local _candidate
    _PKGVER_IN_DB=""
    while IFS= read -r _candidate; do
      [ -n "$_candidate" ] || continue
      if [ -z "$_PKGVER_IN_DB" ] || [ "$(vercmp "$_candidate" "$_PKGVER_IN_DB")" -gt 0 ]; then
        _PKGVER_IN_DB="$_candidate"
      fi
    done < <(grep "^$package:" ".state/.version-state" | cut -d ":" -f 2 || true)

    if [[ "$_PKGVER_IN_DB" =~ ^(.+)-([0-9]+)(\.([0-9]+))?$ ]]; then
      _DB_BASE="${BASH_REMATCH[1]}-${BASH_REMATCH[2]}" # base: pkgver-pkgrel
      _DB_BUMP=$((${BASH_REMATCH[4]:-0} + 1))          # bump
    else
      UTIL_PRINT_WARNING "$package: Could not find package version in the version-state file."
      return 0
    fi

    if [[ -v pkg_config[CI_PACKAGE_BUMP] ]] && [[ "${pkg_config[CI_PACKAGE_BUMP]}" =~ ^(.+)/([0-9]+)$ ]]; then
      if [[ "${BASH_REMATCH[1]}" == "$_DB_BASE" ]] && [ "${BASH_REMATCH[2]}" -ge "$_DB_BUMP" ]; then
        _DB_BUMP=$((${BASH_REMATCH[2]} + 1))
      fi
    fi

    pkg_config[CI_PACKAGE_BUMP]="$_DB_BASE/$_DB_BUMP"
    pkg_config[CI_ANY_UPDATE]=true
  fi
}

# $1: dir1
# $2: dir2
function package_changed() {
  set -euo pipefail
  # Check if the package has changed
  # NOTE: We don't care if anything but the PKGBUILD or .SRCINFO has changed.
  # Any properly built PKGBUILD will use hashes, which will change
  if diff -q "$1/PKGBUILD" "$2/PKGBUILD" >/dev/null; then
    if [ ! -f "$1/.SRCINFO" ] && [ ! -f "$2/.SRCINFO" ]; then
      return 1
    elif [ -f "$1/.SRCINFO" ] && [ -f "$2/.SRCINFO" ]; then
      if diff -q "$1/.SRCINFO" "$2/.SRCINFO" >/dev/null; then
        return 1
      fi
    fi
  fi
  return 0
}

function package_major_change_normalize() {
  local line="$1"
  sed -Ee "s/'([a-zA-Z0-9_.+-]+)'/\1/g" -e 's/"([a-zA-Z0-9_.+-]+)"/\1/g' <<<"$line"
}

function package_major_change_sum_legal() {
  local sumline="$1"
  sumline="$(package_major_change_normalize "$sumline")"

  # Only space and tab separate words in bash. [[:space:]] would also accept \v, \f and \r, which
  # bash keeps inside the word, so "#" after them would not start a comment.
  local sum='([a-fA-F0-9]+|SKIP)'
  local sums="(${sum}([[:blank:]]+${sum})*)?"
  local comment='([[:blank:]]+#.*)?'

  local passRegex="^[[:blank:]]*(#.*|${sums}${comment}[[:blank:]]*)$"
  local endRegex="^[[:blank:]]*${sums}[[:blank:]]*\)${comment}[[:blank:]]*$"

  if [[ "$sumline" =~ $passRegex ]]; then
    # This is a legal sum line
    echo "PASS"
  elif [[ "$sumline" =~ $endRegex ]]; then
    # Legal sum line (optional) + end of sums array
    # The reason for making the sum optional is to allow for the array to end on a line that only has ")"
    echo "END"
  else
    # Illegal line in sums array
    echo "FAIL"
  fi
}

# A commit hash as pkgver would let archive/${pkgver} URLs fetch commits from forks of the upstream repo
# GitHub also resolves abbreviated hashes and the "git describe" form there, but not below archive/refs/tags/
# $1: New pkgver
# $2: Path to the new PKGBUILD
function package_major_change_fetches_commit() {
  local commitRegex='^([0-9a-fA-F]{4,}|.*[-_.+]g[0-9a-fA-F]{4,})$'
  # Any variable counts, as pkgver may reach the URL through another one
  local archiveUrl='/archive/["'\'']*\$'
  local otherUrl='/(tarball|zipball|raw|blob|(legacy\.)?(tar\.gz|zip))/(refs/tags/)?["'\'']*\$'
  local rawHostUrl='raw\.githubusercontent\.com/[^/]+/[^/]+/(refs/tags/)?["'\'']*\$'

  [[ "$1" =~ $commitRegex ]] && grep -qE "$archiveUrl|$otherUrl|$rawHostUrl" "$2"
}

# Check if the package has gotten major changes
# Any change that is not a pkgver or pkgrel bump is considered a major change
# $1: Directory containing new PKGBUILD
# $2: Directory containing old PKGBUILD
# Return code is 0 if no errors have been detected
# 0 does NOT mean no major changes.
# The string "PASS" is output if no major changes have been detected
# Otherwise, no output is given
function package_major_change() {
  set -euo pipefail
  # In UTF-8 locales, [[:blank:]] also matches Unicode spaces, which bash does not split words on
  local LC_ALL=C
  local newFileLine oldFileLine inSums allowPatterns allowRegexes
  inSums=false
  allowPatterns="${3:-}"

  # No blanks around "=": "pkgver= cmd" would run cmd with an empty pkgver in its environment
  local pkgverRegex='^_?pkgver=[a-zA-Z0-9_.+-]+[[:blank:]]*$'
  local pkgrelRegex='^pkgrel=[a-zA-Z0-9_.-]+[[:blank:]]*$'
  local sumsArrayStartRegex='^(sha(1|224|256|384|512)|md5|b2)sums(_([a-zA-Z0-9_]+))?=\((.*)$'

  IFS=';' read -ra allowRegexes <<<"$allowPatterns"

  # Compare file line by line
  while true; do
    local newFileLineCode=0 oldFileLineCode=0
    # -r: without it, a trailing backslash joins the next line, and a "#" comment would hide it from the check
    # The -n test keeps a last line without a trailing newline from being skipped
    read -r newFileLine <&3 || [[ -n "$newFileLine" ]] || newFileLineCode=1
    read -r oldFileLine <&4 || [[ -n "$oldFileLine" ]] || oldFileLineCode=1

    if [[ $newFileLineCode -ne $oldFileLineCode ]]; then
      # One file ended before the other, major change
      return 0
    fi

    if [[ $newFileLineCode -ne 0 ]]; then
      # Both files ended, done checking
      break
    fi

    if [[ "$newFileLine" =~ $sumsArrayStartRegex ]] && [[ "$inSums" == false ]]; then
      inSums=true
      newFileLine="${BASH_REMATCH[5]}"
      # Old file also has to be checked. Is this also the start of the sums array?
      if [[ "$oldFileLine" =~ $sumsArrayStartRegex ]]; then
        oldFileLine="${BASH_REMATCH[5]}"
      else
        # Old file does not have sums array start where new file has it. Major change.
        return 0
      fi
    fi

    if [[ "$inSums" == true ]]; then
        local newSumCheck oldSumCheck
        newSumCheck="$(package_major_change_sum_legal "$newFileLine")"
        oldSumCheck="$(package_major_change_sum_legal "$oldFileLine")"
        if [[ "$newSumCheck" != "$oldSumCheck" ]]; then
          # One of the files has an illegal sum line or one ended the sums while the other didn't
          return 0
        fi
        case "$newSumCheck" in
          PASS) continue ;;
          END) inSums=false; continue ;;
          FAIL) return 0 ;;
        esac
        # Failsafe
        return 0
    fi

    if [[ "$newFileLine" == "$oldFileLine" ]]; then
      # Exact match, ignore this
      continue
    fi

    # Check if the line matches a package-specific allowlist regex
    for pattern in "${allowRegexes[@]}"; do
      if [ -z "$pattern" ]; then continue; fi
      if [[ "$newFileLine" =~ $pattern ]] && [[ "$oldFileLine" =~ $pattern ]]; then
        continue 2
      fi
    done

    # Normalize any kinds of quotes in the lines for the following checks
    newFileLine="$(package_major_change_normalize "$newFileLine")"
    oldFileLine="$(package_major_change_normalize "$oldFileLine")"

    # Check if the line is a legal pkgver or pkgrel change
    # Legal means that both the line in the old file and the line in the new file are okay
    # This prevents a malicious change that changes a line that wasn't a pkgver line before
    if [[ "$newFileLine" =~ $pkgverRegex && "$oldFileLine" =~ $pkgverRegex ]] &&
      ! package_major_change_fetches_commit "${newFileLine#*=}" "$1/PKGBUILD"; then
      # A-okay
      continue
    fi

    # Check if the line is a legal pkgrel change
    # Same notes as above
    if [[ "$newFileLine" =~ $pkgrelRegex && "$oldFileLine" =~ $pkgrelRegex ]]; then
      continue
    fi

    # If we reach this point, the change is major
    return 0
  done 3<"$1/PKGBUILD" 4<"$2/PKGBUILD"

  # Check the rest of the files in the folder for changes
  # Excluding PKGBUILD .SRCINFO, .gitignore, .git .CI
  # shellcheck disable=SC2046
  if ! diff -q $(UTIL_GET_EXCLUDE_LIST "-x" "PKGBUILD .SRCINFO") -r "$1" "$2" >/dev/null; then
    return 0
  fi

  # No major changes found
  echo "PASS"
}

# $1: VARIABLES
# $2: git URL
# $3: branch
function update_via_git() {
  set -euo pipefail
  local -n VARIABLES_VIA_GIT=${1:-VARIABLES}
  local git_url="${2:-}"
  local branch="${3:-}"
  local pkgbase="${VARIABLES_VIA_GIT[PKGBASE]}"

  local pkgbuild_path=""

  UTIL_CLONE_PACKAGE pkgbuild_path "$pkgbase" "$git_url" "${branch:-}"

  # Ratelimits
  sleep "$CI_CLONE_DELAY"

  if package_changed "$pkgbuild_path" "$pkgbase"; then
    if [ -v CI_HUMAN_REVIEW ] && [ "$CI_HUMAN_REVIEW" == "true" ]; then
      local package_major_change_output allow_regex
      allow_regex="${VARIABLES_VIA_GIT[CI_PKGBUILD_CHANGE_ALLOW_REGEX]:-}"

      if ! package_major_change_output="$(package_major_change "$pkgbuild_path" "$pkgbase" "$allow_regex")"; then
        UTIL_PRINT_ERROR "$pkgbase: Error running major change check."
        return
      fi
      if [ "$package_major_change_output" != "PASS" ]; then
        UTIL_PRINT_INFO "$pkgbase: Major change detected."
        VARIABLES_VIA_GIT[CI_REQUIRES_REVIEW]=true
      fi
    fi
    # Rsync: delete files in the destination that are not in the source. Exclude deleting .CI, exclude copying .git
    # shellcheck disable=SC2046
    rsync -a --checksum --delete $(UTIL_GET_EXCLUDE_LIST "--exclude") "$pkgbuild_path/" "$pkgbase/"
    VARIABLES_VIA_GIT[CI_ANY_UPDATE]=true
  fi
}

# $1: VARIABLES
# $2: source
function update_from_gitlab_tag() {
  set -euo pipefail
  local -n VARIABLES_UPDATE_FROM_GITLAB_TAG=${1:-VARIABLES}
  local pkgbase="${VARIABLES_UPDATE_FROM_GITLAB_TAG[PKGBASE]}"
  local project_id="${2:-}"

  if [ ! -f "$pkgbase/.SRCINFO" ]; then
    UTIL_PRINT_ERROR "$pkgbase: .SRCINFO does not exist."
    return
  fi

  local TAG_OUTPUT
  if ! TAG_OUTPUT="$(curl --fail-with-body --silent "https://gitlab.com/api/v4/projects/${project_id}/repository/tags?order_by=version&per_page=1")" || [ -z "$TAG_OUTPUT" ]; then
    UTIL_PRINT_ERROR "$pkgbase: Failed to get list of tags."
    return
  fi

  local COMMIT_URL VERSION
  COMMIT_URL="$(jq -r '.[0].commit.web_url' <<<"$TAG_OUTPUT")"
  VERSION="$(jq -r '.[0].name' <<<"$TAG_OUTPUT")"

  if [ -z "$COMMIT_URL" ] || [ -z "$VERSION" ]; then
    UTIL_PRINT_ERROR "$pkgbase: Failed to get latest tag."
    return
  fi

  # Parse .SRCINFO file for PKGVER
  local SRCINFO_PKGVER
  if ! SRCINFO_PKGVER="$(grep -m 1 -oP '\tpkgver\s=\s\K.*$' "$pkgbase/.SRCINFO")"; then
    UTIL_PRINT_ERROR "$pkgbase: Failed to parse PKGVER from .SRCINFO."
    return
  fi

  # Check if the tag is different from the PKGVER
  if [ "$VERSION" == "$SRCINFO_PKGVER" ]; then
    return
  fi

  # Extract project URL and commit hash from commit URL
  # shellcheck disable=2034
  local DOWNLOAD_URL BASE_URL COMMIT PROJECT_NAME
  if [[ "$COMMIT_URL" =~ ^(.*)/([^/]+)/-/commit/([^/]+)$ ]]; then
    PROJECT_NAME="${BASH_REMATCH[2]}"
    COMMIT="${BASH_REMATCH[3]}"
    BASE_URL="${BASH_REMATCH[1]}/${PROJECT_NAME}/-/archive"
  else
    UTIL_PRINT_ERROR "$pkgbase: Failed to parse commit URL."
    return
  fi

  shfmt -w "$pkgbase/PKGBUILD"

  VARIABLES_UPDATE_FROM_GITLAB_TAG[CI_ANY_UPDATE]=true
  gawk -i inplace -f .ci/awk/update-pkgbuild.awk -v TARGET_VERSION="$VERSION" -v BASE_URL="$BASE_URL" -v TARGET_URL="${BASE_URL}/\${_commit}/${PROJECT_NAME}-\${_commit}.tar.gz" -v COMMIT="$COMMIT" "$pkgbase/PKGBUILD"
  gawk -i inplace -f .ci/awk/update-srcinfo.awk -v TARGET_VERSION="$VERSION" -v BASE_URL="$BASE_URL" -v TARGET_URL="${BASE_URL}/${COMMIT}/${PROJECT_NAME}-${COMMIT}.tar.gz" "$pkgbase/.SRCINFO"
}

function update_pkgbuild() {
  set -euo pipefail
  local -n VARIABLES_UPDATE_PKGBUILD=${1:-VARIABLES}
  local pkgbase="${VARIABLES_UPDATE_PKGBUILD[PKGBASE]}"

  if ! [ -v "VARIABLES_UPDATE_PKGBUILD[CI_PKGBUILD_SOURCE]" ] || [ -z "${VARIABLES_UPDATE_PKGBUILD[CI_PKGBUILD_SOURCE]}" ]; then
    UTIL_PRINT_WARNING "$pkgbase: CI_PKGBUILD_SOURCE is not set. If this is on purpose, please set it to 'custom'."
    return 0
  fi

  local PKGBUILD_SOURCE="${VARIABLES_UPDATE_PKGBUILD[CI_PKGBUILD_SOURCE]}"

  if [[ "$PKGBUILD_SOURCE" == "custom" ]]; then
    return 0
  # Check if the source starts with gitlab:
  elif [[ "$PKGBUILD_SOURCE" =~ ^gitlab:(.*) ]]; then
    update_from_gitlab_tag VARIABLES_UPDATE_PKGBUILD "${BASH_REMATCH[1]}"
  # Check if the package is from the AUR
  elif [[ "$PKGBUILD_SOURCE" != aur ]]; then
    update_via_git VARIABLES_UPDATE_PKGBUILD "$PKGBUILD_SOURCE"
  else
    local git_url="https://github.com/archlinux/aur.git"

    # Fetch from optimized AUR RPC call
    if ! [ -v "AUR_TIMESTAMPS[$pkgbase]" ]; then
      if [ "$AUR_FETCH_FAILED" != "true" ]; then
        UTIL_PRINT_WARNING "Could not find $pkgbase in cached AUR timestamps."
      fi
      return 0
    fi
    local NEW_TIMESTAMP="${AUR_TIMESTAMPS[$pkgbase]}"

    if ((NEW_TIMESTAMP <= LAST_AUR_TIMESTAMP)); then
      return 0
    fi
    http_proxy="$CI_AUR_PROXY" https_proxy="$CI_AUR_PROXY" update_via_git VARIABLES_UPDATE_PKGBUILD "$git_url" "$pkgbase"
  fi
}

# Ask the should-build endpoint for a package. The per-package setting
# overrides the global CI_SHOULD_BUILD_CHECK. Returns non-zero when the
# backend reports a failure loop for the package.
# $1: VARIABLES array name
function should_schedule() {
  set -euo pipefail
  local -n pkg_config=${1:-VARIABLES}
  local check="${CI_SHOULD_BUILD_CHECK:-false}"
  check="${check//\"/}"
  if [ -v "pkg_config[CI_SHOULD_BUILD_CHECK]" ]; then
    check="${pkg_config[CI_SHOULD_BUILD_CHECK]//\"/}"
  fi
  [ "$check" == "true" ] || return 0
  UTIL_SHOULD_BUILD "${pkg_config[PKGBASE]}"
}

function update_vcs() {
  set -euo pipefail
  local -n VARIABLES_UPDATE_VCS=${1:-VARIABLES}
  local pkgbase="${VARIABLES_UPDATE_VCS[PKGBASE]}"

  # Check if pkgbase ends with -git or if CI_FORCE_VCS is set
  if [[ "$pkgbase" != *-git ]] && [[ "${VARIABLES[CI_FORCE_VCS]:-false}" != "true" ]]; then
    return 0
  fi

  local _NEWEST_COMMIT
  if ! _NEWEST_COMMIT="$(UTIL_FETCH_VCS_COMMIT VARIABLES_UPDATE_VCS)"; then
    UTIL_PRINT_WARNING "Could not fetch latest commit for $pkgbase via heuristic."
    return 0
  fi

  if [ -z "$_NEWEST_COMMIT" ]; then
    unset "VARIABLES_UPDATE_VCS[CI_GIT_COMMIT]"
    return 0
  fi

  # Only this recurring git-hash update consults the endpoint. A deny keeps
  # the old hash, so the next scheduled run asks again.
  if ! should_schedule VARIABLES_UPDATE_VCS; then
    return 0
  fi

  # Check if CI_GIT_COMMIT is set
  if [ -v "VARIABLES_UPDATE_VCS[CI_GIT_COMMIT]" ]; then
    local CI_GIT_COMMIT="${VARIABLES_UPDATE_VCS[CI_GIT_COMMIT]}"
    if [ "$CI_GIT_COMMIT" != "$_NEWEST_COMMIT" ]; then
      UTIL_UPDATE_VCS_COMMIT VARIABLES_UPDATE_VCS "$_NEWEST_COMMIT"
      VARIABLES_UPDATE_VCS[CI_ANY_UPDATE]=true
    fi
  else
    UTIL_UPDATE_VCS_COMMIT VARIABLES_UPDATE_VCS "$_NEWEST_COMMIT"
    VARIABLES_UPDATE_VCS[CI_ANY_UPDATE]=true
  fi
}

function update_nvchecker() {
  set -euo pipefail
  local -n VARIABLES_UPDATE_NVCHECKER=${1:-VARIABLES}
  local pkgbase="${VARIABLES_UPDATE_NVCHECKER[PKGBASE]}"
  local config_file="${pkgbase}/nvchecker.toml"

  if [[ "${VARIABLES_UPDATE_NVCHECKER[CI_NVCHECKER]:-false}" != "true" ]]; then
    return 0
  fi

  if [[ "${VARIABLES_UPDATE_NVCHECKER[CI_PKGBUILD_SOURCE]:-}" != "custom" ]]; then
    UTIL_PRINT_WARNING "$pkgbase: CI_NVCHECKER is enabled but CI_PKGBUILD_SOURCE is not set to 'custom'"
  fi

  if [ ! -f "$config_file" ] && [ -f "${pkgbase}/.nvchecker.toml" ]; then
    config_file="${pkgbase}/.nvchecker.toml"
  fi
  if [ ! -f "$config_file" ]; then
    UTIL_PRINT_WARNING "$pkgbase: CI_NVCHECKER is enabled but neither nvchecker.toml nor .nvchecker.toml exists."
    return 0
  fi

  local json_output exit_code
  exit_code=0
  json_output="$(nvchecker --file "$config_file" --logger=json 2>/dev/null)" || exit_code=$?

  if [ "$exit_code" -eq 3 ]; then
    UTIL_PRINT_WARNING "$pkgbase: nvchecker reported failures while checking updates."
  elif [ "$exit_code" -ne 0 ]; then
    UTIL_PRINT_WARNING "$pkgbase: nvchecker failed to execute (exit code $exit_code)."
    return 0
  fi

  local version
  version=$(jq -r 'select(.event == "updated") | .version' <<<"$json_output" 2>/dev/null || true)
  [ -z "$version" ] && return 0

  local revision
  revision=$(jq -r 'select(.event == "updated") | .revision // ""' <<<"$json_output" 2>/dev/null || true)

  if [ ! -f "$pkgbase/PKGBUILD" ]; then
    return 0
  fi

  local old_version=""
  if [ -f "$pkgbase/.SRCINFO" ]; then
    old_version="$(grep -m 1 -oP '\tpkgver\s=\s\K.*$' "$pkgbase/.SRCINFO" || true)"
  fi
  if [ -z "$old_version" ]; then
    old_version="$(gawk -f .ci/awk/get-pkgver-from-pkgbuild.awk "$pkgbase/PKGBUILD" || true)"
  fi

  local target_version="${version#v}"
  if [ -n "$old_version" ] && [ "${old_version#v}" = "$target_version" ]; then
    return 0
  fi

  UTIL_PRINT_INFO "$pkgbase: nvchecker detected update to $version."

  # Backup files before modifying them so we can restore without touching the git index
  local backup_dir
  backup_dir="$(mktemp -d "${TMPDIR}/nvchecker-backup.XXXXXX")"
  cp "$pkgbase/PKGBUILD" "$backup_dir/"
  if [ -f "$pkgbase/.SRCINFO" ]; then
    cp "$pkgbase/.SRCINFO" "$backup_dir/"
  fi

  gawk -i inplace -f .ci/awk/update-pkgbuild-nvchecker.awk \
    -v TARGET_VERSION="$target_version" \
    -v TARGET_REVISION="$revision" \
    -v OLD_VERSION="$old_version" \
    "$pkgbase/PKGBUILD"

  if ! UTIL_UPDATE_CHECKSUMS "$pkgbase"; then
    UTIL_PRINT_WARNING "$pkgbase: Checksum update failed. Reverting changes."
    cp "$backup_dir/PKGBUILD" "$pkgbase/PKGBUILD"
    if [ -f "$backup_dir/.SRCINFO" ]; then
      cp "$backup_dir/.SRCINFO" "$pkgbase/.SRCINFO"
    fi
    rm -rf "$backup_dir"
    return 0
  fi
  rm -rf "$backup_dir"

  VARIABLES_UPDATE_NVCHECKER[CI_ANY_UPDATE]=true
  if [ "${CI_NVCHECKER_REVIEW:-false}" == "true" ]; then
    VARIABLES_UPDATE_NVCHECKER[CI_REQUIRES_REVIEW]=true
    VARIABLES_UPDATE_NVCHECKER[CI_NVCHECKER_REVIEW_REQUIRED]=true
  fi
  return 0
}

# Format maintainer names for display
# $1: maintainer string (comma-separated list)
# Returns formatted string like "maintainer1" or "maintainer1, maintainer2"
function format_maintainers() {
  set -euo pipefail
  local maintainers="$1"
  local -a maintainer_list

  IFS=',' read -ra maintainer_list <<<"$maintainers"

  # Remove leading/trailing whitespace from each maintainer
  for i in "${!maintainer_list[@]}"; do
    maintainer_list[$i]=$(echo "${maintainer_list[$i]}" | xargs)
  done

  if [ ${#maintainer_list[@]} -eq 1 ]; then
    printf "%s" "${maintainer_list[0]}"
  elif [ ${#maintainer_list[@]} -eq 2 ]; then
    printf "%s, %s" "${maintainer_list[0]}" "${maintainer_list[1]}"
  else
    printf "%s" "$(printf '%s, ' "${maintainer_list[@]}" | sed 's/, $//')"
  fi
}

# Check maintainer trust level for AUR packages
# $1: package name
# $2: VARIABLES array name
# Stores formatted maintainer info in VARIABLES array for later use
function check_maintainer_trust() {
  set -euo pipefail
  local package="$1"
  local -n pkg_vars=${2:-VARIABLES}

  # Only check if package is from AUR
  if ! [ -v "pkg_vars[CI_PKGBUILD_SOURCE]" ] || [ "${pkg_vars[CI_PKGBUILD_SOURCE]}" != "aur" ]; then
    UTIL_PRINT_INFO "$package: Package is not from AUR, skipping maintainer trust check."
    VARIABLES[CI_MAINTAINER_TRUSTED]=true
    return 0
  fi

  # Only check if we have maintainer info
  if ! [ -v "AUR_MAINTAINERS[$package]" ]; then
    UTIL_PRINT_WARNING "Could not find $package in cached AUR maintainers."
    VARIABLES[CI_MAINTAINER_TRUSTED]=false
    return 0
  fi

  local untrusted_maintainers
  UTIL_SET_MAINTAINER_STRATEGY VARIABLES "${AUR_MAINTAINERS[$package]}"
  untrusted_maintainers="${VARIABLES[CI_MAINTAINER_UNTRUSTED]:-}"

  # Store formatted maintainer info in VARIABLES for later use
  if [ "${VARIABLES[CI_MAINTAINER_TRUSTED]:-false}" == "true" ]; then
    VARIABLES[CI_MAINTAINER_FORMATTED]=$(format_maintainers "${AUR_MAINTAINERS[$package]}")
  else
    # Store untrusted maintainers if any
    if [ -n "$untrusted_maintainers" ]; then
      VARIABLES[CI_MAINTAINER_FORMATTED]=$(format_maintainers "$untrusted_maintainers")
    fi
  fi
}

# Create .state and .newstate worktrees
manage_state

# Collect last modified timestamps and maintainer information from AUR in an efficient way
collect_aur_info AUR_TIMESTAMPS AUR_MAINTAINERS

# Parse database files for library version changes
collect_changed_libs CHANGED_LIBS

UTIL_SETUP_CLONE

# Phase A (parallel): workers must not touch the git index/HEAD — phase B does.

UPDATE_RESULTS_DIR="${TMPDIR}/update-results"
UPDATE_LOGS_DIR="${TMPDIR}/update-logs"
mkdir -p "$UPDATE_RESULTS_DIR" "$UPDATE_LOGS_DIR"

# $1: package
function update_package_worker() {
  set -euo pipefail
  local package="$1"
  unset VARIABLES
  declare -A VARIABLES=()
  UTIL_READ_MANAGED_PACAKGE "$package" VARIABLES || true

  if [[ "${VARIABLES[CI_NVCHECKER]:-false}" == "true" ]]; then
    update_nvchecker VARIABLES || { UTIL_PRINT_ERROR "$package: nvchecker update failed with an unknown error."; return 0; }
  else
    update_pkgbuild VARIABLES
  fi

  update_vcs VARIABLES
  update-lib-bump VARIABLES

  UTIL_LOAD_CUSTOM_HOOK "./${package}" "./${package}/.CI/update.sh" && VARIABLES[CI_ANY_UPDATE]=true || true
  UTIL_WRITE_MANAGED_PACKAGE "$package" VARIABLES

  # Record the outcome so the serial phase can pick this package up
  if [ "${VARIABLES[CI_ANY_UPDATE]:-false}" == "true" ]; then
    {
      echo "CI_REQUIRES_REVIEW=${VARIABLES[CI_REQUIRES_REVIEW]:-false}"
      echo "CI_NVCHECKER_REVIEW_REQUIRED=${VARIABLES[CI_NVCHECKER_REVIEW_REQUIRED]:-false}"
    } >"${UPDATE_RESULTS_DIR}/${package}.result"
  fi
}

function update_package_worker_logged() {
  local package="$1"
  # Stream live while keeping a per-package log for the record.
  update_package_worker "$package" 2>&1 | tee "${UPDATE_LOGS_DIR}/${package}.log"
}

CI_MAX_PARALLEL="$(UTIL_RESOLVE_MAX_PARALLEL)"

UTIL_PRINT_INFO "Checking ${#PACKAGES[@]} packages for updates in parallel ($CI_MAX_PARALLEL workers)..."
UTIL_RUN_PARALLEL "$CI_MAX_PARALLEL" "${PACKAGES[@]}" -- update_package_worker_logged

# Phase B (serial): all git operations happen here.

for package in "${PACKAGES[@]}"; do
  result_file="${UPDATE_RESULTS_DIR}/${package}.result"
  [ -f "$result_file" ] || continue

  unset VARIABLES
  declare -A VARIABLES=()
  UTIL_READ_MANAGED_PACAKGE "$package" VARIABLES || true

  # Recover the transient flags recorded by the worker
  CI_REQUIRES_REVIEW=false
  CI_NVCHECKER_REVIEW_REQUIRED=false
  while IFS= read -r line; do
    case "$line" in
      CI_REQUIRES_REVIEW=*) CI_REQUIRES_REVIEW="${line#*=}" ;;
      CI_NVCHECKER_REVIEW_REQUIRED=*) CI_NVCHECKER_REVIEW_REQUIRED="${line#*=}" ;;
    esac
  done <"$result_file"

  if ! git diff --exit-code --quiet -- "$package"; then
    # shellcheck disable=SC2102
    if [ "$CI_REQUIRES_REVIEW" == "true" ]; then
      if [ "$CI_NVCHECKER_REVIEW_REQUIRED" == "true" ]; then
        UTIL_PRINT_INFO "$package: Creating PR for review due to CI_NVCHECKER_REVIEW."
        .ci/create-pr.sh "$package" "$CI_HUMAN_REVIEW_ASSIGNEE" nvchecker
        continue
      fi

      check_maintainer_trust "$package" VARIABLES
      maintainer_info=""
      if [[ -v VARIABLES[CI_MAINTAINER_FORMATTED] ]]; then
        maintainer_info=" ${VARIABLES[CI_MAINTAINER_FORMATTED]}"
      fi

      # If maintainer is trusted, skip PR creation and apply update directly
      if [ "${VARIABLES[CI_MAINTAINER_TRUSTED]:-false}" == "true" ]; then
        UTIL_PRINT_INFO "$package: Skipping PR creation due to trusted maintainer(s)$maintainer_info"
        # Drop back to normal update flow
      else
        UTIL_PRINT_INFO "$package: Creating PR for review due to untrusted maintainer(s)$maintainer_info"
        .ci/create-pr.sh "$package" "$CI_HUMAN_REVIEW_ASSIGNEE"
        # Prevent from dropping into the normal update flow, since we already created the PR
        continue
      fi
    fi

    # Normal update flow
    git add "$package"
    generate-commit "$package"

    # We don't want to schedule packages that have a specific trigger to prevent
    # large packages getting scheduled too often and wasting resources (e.g. llvm-git)
    if [[ -v "VARIABLES[CI_ON_TRIGGER]" ]]; then
      UTIL_PRINT_INFO "Will not schedule $package because it has trigger ${VARIABLES[CI_ON_TRIGGER]} set."
    else
      MODIFIED_PACKAGES+=("$package")
    fi

    if [ -v CI_HUMAN_REVIEW ] && [ "$CI_HUMAN_REVIEW" == "true" ] && git show-ref --quiet "origin/update-$package"; then
      DELETE_BRANCHES+=("update-$package")
    fi
  # We also need to check the worktree for changes, because we might have an updated git hash
  elif ! UTIL_CHECK_STATE_DIFF "$package"; then
    if [[ -v "VARIABLES[CI_ON_TRIGGER]" ]]; then
      UTIL_PRINT_INFO "Will not schedule $package because it has trigger ${VARIABLES[CI_ON_TRIGGER]} set."
    else
      MODIFIED_PACKAGES+=("$package")
    fi
  fi
done

git -C .newstate add -A
git -C .newstate commit -q -m "chore(state): update state" --allow-empty

if [ ${#MODIFIED_PACKAGES[@]} -ne 0 ]; then
  .ci/schedule-packages.sh schedule "${MODIFIED_PACKAGES[@]}"
  .ci/manage-aur.sh "${MODIFIED_PACKAGES[@]}"
fi

git_push_args=()
for branch in "${DELETE_BRANCHES[@]}"; do
  git_push_args+=(":$branch")
done
[ -v GITLAB_CI ] && git_push_args+=("-o" "ci.skip")

if [ "$COMMIT" == "true" ]; then
  git add .ci/aur-state
  generate-commit ".final"

  git tag -f scheduled >/dev/null
  if ! push_output=$(git push --quiet --atomic origin HEAD:main +state +refs/tags/scheduled "${git_push_args[@]}" 2>&1); then
    UTIL_PRINT_ERROR "Failed to push main/state/scheduled:\n$push_output"
    exit 1
  fi
  UTIL_PRINT_INFO "Pushed main, state and scheduled tag."
else
  if ! push_output=$(git push --quiet --atomic origin +state "${git_push_args[@]}" 2>&1); then
    UTIL_PRINT_ERROR "Failed to push state:\n$push_output"
    exit 1
  fi
  UTIL_PRINT_INFO "Pushed state."
fi
