#!/usr/bin/env bash
# Bring changes made in a higher (more filtered) tier back into a lower tier using the JOSH round trip.
#
# Run this from a checkout of the TARGET (lower tier) repository:
#
#   sync_tiers.sh [-b TARGET_BRANCH] [-o NEW_BRANCH] [-n] SYSTEM FROM_TIER TO_TIER SOURCE [SOURCE_BRANCH]
#
#   SYSTEM         forecasting system the tiers belong to (e.g., gcafs)
#   FROM_TIER      tier the changes were made in: 1, 2 or 3
#   TO_TIER        tier of this repository, lower than FROM_TIER (0, 1 or 2)
#   SOURCE         path or URL of the FROM_TIER repository
#   SOURCE_BRANCH  branch of SOURCE holding the changes (default: current branch)
#   -b             branch of this repository the changes are to be applied to (default: current branch)
#   -o             name of the branch to create with the changes (default: hwd/SYSTEM-tierFROM-TIMESTAMP)
#   -n             only check; do not create the branch
#   -f             force the creation of the new branch even if it already exists
#   -d             run in debug mode
#
# The FROM_TIER view of -b is compared with SOURCE_BRANCH, and the commits SOURCE_BRANCH has on top of
# it are re-applied (reverse filter) onto -b as a new branch. -b itself is never modified; review the new
# branch and merge it (or open a pull request). To go up several tiers run the script once per step,
# or go straight to the lower tier: the FROM_TIER filter works on any lower tier (e.g., tier 3 -> tier 0).
#
# Requires josh-filter (cargo install josh-cli --locked).

set -eu

usage() {
    sed -n '2,22p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
    exit 1
}

die() {
    echo "ERROR: $*" >&2
    exit 1
}

target_branch=""
new_branch=""
check_only="NO"
force_create="NO"
debug="NO"
while getopts ":b:o:nhdf" opt; do
    case "${opt}" in
        b) target_branch="${OPTARG}" ;;
        o) new_branch="${OPTARG}" ;;
        n) check_only="YES" ;;
        f) force_create="YES" ;;
        d) debug="YES" ;;
        *) usage ;;
    esac
done
shift $((OPTIND - 1))
if [[ $# -lt 4 || $# -gt 5 h
]; then
    usage
fi

if [[ "${debug}" == "YES" ]]; then
    set -x
fi

system="$1"
from_tier="$2"
to_tier="$3"
source_repo="$4"
source_branch="${5:-}"

if [[ -z "${source_branch}" ]]; then
    source_branch="$(cd "${source_repo}" && git rev-parse --abbrev-ref HEAD)" || true
    if [[ $? -ne 0 || -z "${source_branch}" ]]; then
        die "Failed to determine the current branch of the source repository"
    fi
fi

hwd_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
top_dir="$(git -C "${hwd_dir}" rev-parse --show-toplevel)"
cd "${top_dir}"

command -v josh-filter > /dev/null || die "josh-filter not found (cargo install josh-cli --locked)"

# Sets "rank" to the position of tier $1 in the hierarchy
set_rank() {
    case "$1" in
        0) rank=0 ;;
        1) rank=1 ;;
        2) rank=2 ;;
        3) rank=3 ;;
        *) die "Unknown tier '$1' (use 0, 1, 2 or 3)" ;;
    esac
}
set_rank "${from_tier}"
from_rank="${rank}"
set_rank "${to_tier}"
to_rank="${rank}"
[[ "${from_rank}" -gt "${to_rank}" ]] || die "FROM_TIER (${from_tier}) must be a higher tier than TO_TIER (${to_tier})"
[[ "${from_rank}" -gt 0 ]] || die "Tier 0 has no filter to reverse"

# Check if the target branch was supplied. If not, use the current branch
if [[ -z "${target_branch}" ]]; then
    target_branch="$(git rev-parse --abbrev-ref HEAD)"
fi

git rev-parse --verify --quiet "refs/heads/${target_branch}" > /dev/null
if [[ $? -ne 0 ]]; then
    die "Branch '${target_branch}' does not exist here"
fi

if [[ -n "$(git status --porcelain --untracked-files=no)" ]]; then
    die "Working tree has uncommitted changes"
fi

if [[ -z "${new_branch}" ]]; then
    new_branch="hwd/${system}-tier${from_tier}-$(date +%Y%m%d%H%M%S)"
fi

# If this is not a dry run, check that the new branch doesn't exist already
if [[ "${check_only}" == "NO" ]]; then
    git rev-parse --verify --quiet "refs/heads/${new_branch}" > /dev/null
    if [[ $? -eq 0 ]]; then
        if [[ "${force_create}" != "YES" ]]; then
           die "Branch '${new_branch}' already exists"
        else
            echo "Warning: Branch '${new_branch}' already exists."
            echo "This branch will be overwritten!"
            # Pause a moment to let the user ctrl-c if they want to abort
            sleep 3s
        fi
    fi
fi

# The FROM_TIER filter is valid on every lower tier: paths a lower tier already lacks are simply absent
filter="$("${hwd_dir}/make_filter.sh" "${system}" "${from_tier}")"
incoming_ref="refs/hwd/incoming/${system}-tier${from_tier}"
base_ref="refs/hwd/base/${system}-tier${from_tier}"
check_ref="refs/hwd/check/${system}-tier${from_tier}"

echo "Fetching ${source_branch} from ${source_repo} ..."
git fetch --quiet --force "${source_repo}" "${source_branch}:${incoming_ref}"

echo "Projecting ${target_branch} to tier ${from_tier} ..."
josh-filter --update "${base_ref}" "${filter}" "refs/heads/${target_branch}" > /dev/null
base_tip="$(git rev-parse "${base_ref}")"
incoming_tip="$(git rev-parse "${incoming_ref}")"

if [[ "${base_tip}" == "${incoming_tip}" ]]; then
    echo "Nothing to do: ${source_branch} has no changes relative to ${target_branch}."
    exit 0
fi
merge_base="$(git merge-base "${base_ref}" "${incoming_ref}" || true)"
if [[ -z "${merge_base}" ]]; then
    die "${source_branch} shares no history with ${target_branch} as seen from tier ${from_tier}. \
Was the tier ${from_tier} repository created from this repository with the same filter?"
if [[ "${merge_base}" != "${base_tip}" ]]; then
    echo "NOTE: ${target_branch} has changes since ${source_repo} was created; the new branch is based on the older commit and needs a merge."
fi

# The tier repository may contain bridge commits (publish_tier.sh) that join the history before a filter change
# with the current one. The old history does not exist in the target, so replay only the commits of the branch
# itself, linearly, on top of the filtered commit the branch is based on.
reverse_ref="${incoming_ref}"
work_branch=""
linear_work=""
cleanup() {
    [[ -z "${linear_work}" ]] || git branch -q -D "${linear_work}" > /dev/null 2>&1 || true
    [[ -z "${work_branch}" ]] || git branch -q -D "${work_branch}" > /dev/null 2>&1 || true
}
trap cleanup EXIT
if [[ -n "$(git rev-list --merges "${base_ref}..${incoming_ref}")" ]]; then
    echo "The history of ${source_branch} contains merges (bridge commits or merged develop): replaying its own commits linearly ..."
    exclude=()
    while read -r bridge; do
        exclude+=("^${bridge}^1")
    done < <(git rev-list --merges --grep='^H\(WD\|SD\)-Bridge:' "${incoming_ref}")

    linear_ref="refs/hwd/linear/${system}-tier${from_tier}"
    git update-ref "${linear_ref}" "${merge_base}"

    linear_work="hwd-linear-work-$$"
    git branch -q "${linear_work}" "${merge_base}"

    orig_branch="$(git symbolic-ref --quiet --short HEAD || git rev-parse HEAD)"
    git checkout -q "${linear_work}"

    while read -r commit; do
        git cherry-pick --allow-empty --keep-redundant-commits "${commit}" > /dev/null 2>&1 ||
            {
                git cherry-pick --abort > /dev/null 2>&1 || true
                git checkout -q "${orig_branch}"
                die "Could not replay commit ${commit}. Update ${source_branch} onto the published develop first (update_branch.sh) and resolve conflicts there."
            }
    done < <(git rev-list --reverse --no-merges "${incoming_ref}" "^${merge_base}" "^${base_ref}" "${exclude[@]}")

    git update-ref "${linear_ref}" "${linear_work}"
    git checkout -q "${orig_branch}"
    reverse_ref="${linear_ref}"
fi

echo "Reverse-applying the tier ${from_tier} commits ..."
work_branch="hwd-sync-work-$$"
# Start from the commit of the target that the tier repository was created from, so that changes
# made on the target since then do not stop the reverse apply (they are merged by the user afterwards).
start_commit="${target_branch}"
if [[ "${merge_base}" != "${base_tip}" ]]; then
    start_commit=""
    while read -r commit; do
        josh-filter --update "${check_ref}" "${filter}" "${commit}" > /dev/null
        if [[ "$(git rev-parse "${check_ref}")" == "${merge_base}" ]]; then
            start_commit="${commit}"
            break
        fi
    done < <(git rev-list "refs/heads/${target_branch}")
    if [[ -z "${start_commit}" ]]; then
        die "Could not find the commit of ${target_branch} that ${source_repo} was created from"
    fi
fi

git branch -q "${work_branch}" "${start_commit}"
josh-filter --reverse --update "${reverse_ref}" "${filter}" "refs/heads/${work_branch}" > /dev/null
if [[ $? -ne 0 ]]; then
    die "josh-filter could not reverse-apply the changes"
fi

# Round trip: projecting the result must give back exactly what the tier repository has
josh-filter --update "${check_ref}" "${filter}" "refs/heads/${work_branch}" > /dev/null
if [[ "$(git rev-parse "${check_ref}^{tree}")" != "$(git rev-parse "${incoming_ref}^{tree}")" ]]; then
    git diff --stat "${check_ref}" "${incoming_ref}" | tail -20 >&2 || true
    die "Round trip check failed: some changes in ${source_branch} fall outside the tier ${from_tier} view \
(for example, files added under a path that tier ${from_tier} excludes) and cannot be applied."
fi

echo
echo "Changes that would be applied to ${target_branch} (tier ${to_tier}):"
git diff --stat "${start_commit}" "${work_branch}" | tail -30

if [[ "${check_only}" == "YES" ]]; then
    echo "Check only: no branch created."
    exit 0
fi

# Delete the branch if it already exists
if git show-ref --quiet "refs/heads/${new_branch}"; then
    if [[ "${force_create}" == "YES" ]]; then
        git branch -q -D "${new_branch}" > /dev/null 2>&1 || true
    fi
fi

git branch -q "${new_branch}" "${work_branch}"
echo
echo "Created branch '${new_branch}' in ${top_dir}. Review, then merge it into ${target_branch} or push it for a pull request."
