#!/usr/bin/env bash
#
# Copyright (C) 2026 Tuxbox-Project (upstream watch)
#
# This file is free software; you can redistribute it and/or modify it
# under the terms of the GNU Lesser General Public License version 2.1 as
# published by the Free Software Foundation.
#
# See the file 'COPYING' in the top level directory for details.
#
# Compares the head of every repository in the watch list with the commit
# that was last looked through there and writes a report.
#
# usage: upstream-watch.sh <list file> <report file>
#
# The list holds one repository per line: URL, branch and full commit id,
# separated by tabs or blanks. Lines starting with '#' are comments. For a
# trial run, WATCH_LIST replaces the content of the list file; its entries
# are separated by ';'.
#
# Every entry ends in one of these states:
#   unchanged    the head is the recorded commit
#   changed      the head is a descendant of the recorded commit
#   rewritten    the head is another commit and the recorded one is not
#                among its ancestors, or is not in the repository at all
#   unreachable  the repository or the branch could not be read
#
# The states go to stdout, one line per entry, followed by the result:
#   clean        every entry is unchanged
#   report       at least one entry is changed or rewritten
#   unreachable  nothing changed, but at least one entry is unreachable
# With GITHUB_OUTPUT set, the result and the counts are written there too.
# Exit status 2 means the list itself is malformed.

set -euo pipefail

list=${1:?list file}
report=${2:?report file}
max_commits=40
max_files=30
tries=${WATCH_TRIES:-3}
pause=${WATCH_PAUSE:-10}

export GIT_TERMINAL_PROMPT=0
export LC_ALL=C.UTF-8

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
git init --quiet --bare --initial-branch=watch "$work/repo"

if [ -n "${WATCH_LIST:-}" ]; then
	printf '%s\n' "$WATCH_LIST" | tr ';' '\n' > "$work/entries"
else
	cat "$list" > "$work/entries"
fi

# keeps foreign text from being read as markup or as a mention
plain() {	# text, longest length
	local text=${1//$'\r'/}
	text=${text//\`/\'}
	text=${text//@/(at)}
	text=${text:0:$2}
	printf '%s' "${text:-(empty)}"
}

commit_ref() {	# URL, commit id
	case "$1" in
	https://github.com/*) printf '[`%s`](%s/commit/%s)' "${2:0:10}" "${1%.git}" "$2" ;;
	*) printf '`%s`' "${2:0:10}" ;;
	esac
}

# prints the head of the branch, or nothing when it cannot be read
remote_head() {	# URL, branch
	local try=1 out
	while :; do
		if out=$(timeout 60 git ls-remote --heads "$1" 2>/dev/null < /dev/null); then
			printf '%s\n' "$out" | awk -v ref="refs/heads/$2" '$2 == ref { print $1 }'
			return 0
		fi
		[ "$try" -lt "$tries" ] || return 0
		try=$((try + 1))
		sleep "$pause"
	done
}

# fetches the branch into the given ref of the scratch repository
fetch_branch() {	# URL, branch, ref
	local try=1
	while ! timeout 600 git -C "$work/repo" fetch --quiet --no-tags "$1" \
			"+refs/heads/$2:$3" 2>/dev/null < /dev/null; do
		[ "$try" -lt "$tries" ] || return 1
		try=$((try + 1))
		sleep "$pause"
	done
}

total=0 changed=0 rewritten=0 unreachable=0
: > "$work/body"
: > "$work/states"

while read -r url branch seen rest <&3 || [ -n "$url" ]; do
	case "$url" in '' | '#'*) continue ;; esac
	if [ -n "$rest" ] || ! [[ $url =~ ^https://[A-Za-z0-9._~/+-]+$ ]] ||
	   ! [[ $branch =~ ^[A-Za-z0-9._/-]+$ ]] || ! [[ $seen =~ ^[0-9a-f]{40}$ ]]; then
		echo "malformed entry: $url $branch $seen $rest" >&2
		exit 2
	fi
	total=$((total + 1))
	ref=refs/watch/$total

	tip=$(remote_head "$url" "$branch")
	if [ -z "$tip" ]; then
		state=unreachable
	elif [ "$tip" = "$seen" ]; then
		state=unchanged
	elif ! fetch_branch "$url" "$branch" "$ref"; then
		state=unreachable
	else
		tip=$(git -C "$work/repo" rev-parse "$ref")
		if [ "$tip" = "$seen" ]; then
			state=unchanged
		elif git -C "$work/repo" cat-file -e "$seen^{commit}" 2>/dev/null &&
		     git -C "$work/repo" merge-base --is-ancestor "$seen" "$tip"; then
			state=changed
		else
			state=rewritten
		fi
	fi
	echo "$state $url $branch" >> "$work/states"

	case $state in
	changed)
		changed=$((changed + 1))
		git -C "$work/repo" log --reverse --date=short \
			--pretty=tformat:'%H%x1f%ad%x1f%an%x1f%s' "$seen..$tip" > "$work/log"
		git -C "$work/repo" diff --name-only "$seen" "$tip" -- src include > "$work/files"
		count=$(wc -l < "$work/log")
		{
			echo "### $url ($branch)"
			echo
			echo "Moved from $(commit_ref "$url" "$seen") to $(commit_ref "$url" "$tip")."
			echo "New commits, oldest first ($count):"
			echo
			head -n "$max_commits" "$work/log" | while IFS=$'\x1f' read -r id date author subject; do
				echo "- $(commit_ref "$url" "$id") \`$(plain "$subject" 100)\` (\`$(plain "$author" 40)\`, $date)"
			done
			[ "$count" -le "$max_commits" ] || echo "- ... and $((count - max_commits)) more"
			echo
			if [ -s "$work/files" ]; then
				echo "Files under \`src\` and \`include\` that differ between the two commits:"
				echo
				head -n "$max_files" "$work/files" | while IFS= read -r name; do
					echo "- \`$(plain "$name" 120)\`"
				done
				files=$(wc -l < "$work/files")
				[ "$files" -le "$max_files" ] || echo "- ... and $((files - max_files)) more"
			else
				echo "No file under \`src\` or \`include\` differs between the two commits."
			fi
			case "$url" in
			https://github.com/*) echo; echo "Compare: ${url%.git}/compare/$seen...$tip" ;;
			esac
			echo
		} >> "$work/body"
		;;
	rewritten)
		rewritten=$((rewritten + 1))
		{
			echo "### $url ($branch)"
			echo
			echo "The head is now $(commit_ref "$url" "$tip"). The commit last looked through,"
			echo "\`${seen:0:10}\`, is not among its ancestors: the history was rewritten, or the"
			echo "recorded commit id is not from this repository."
			echo
		} >> "$work/body"
		;;
	unreachable)
		unreachable=$((unreachable + 1))
		{
			echo "### $url ($branch)"
			echo
			echo "The repository or the branch could not be read. Last looked through: \`${seen:0:10}\`."
			echo
		} >> "$work/body"
		;;
	esac
done 3< "$work/entries"

if [ "$total" -eq 0 ]; then
	echo "the list holds no repository" >&2
	exit 2
fi

if [ $((changed + rewritten)) -gt 0 ]; then
	result=report
elif [ "$unreachable" -gt 0 ]; then
	result=unreachable
else
	result=clean
fi

{
	echo "<!-- upstream-watch -->"
	if [ "$result" = clean ]; then
		echo "All $total watched repositories are at the commits last looked through."
	elif [ "$result" = unreachable ]; then
		echo "No watched repository has moved, but not all of them could be read."
		echo
		cat "$work/body"
	else
		echo "These repositories also carry libdvbsi++. Their histories are separate from this"
		echo "one, so a change worth having is taken over as a pick, not merged."
		echo
		cat "$work/body"
		echo "After looking through the changes, record the new commit ids in"
		echo "\`.github/upstream-watch.tsv\`. A run that finds every repository at its recorded"
		echo "commit closes this report."
	fi
} > "$report"

cat "$work/states"
echo "result=$result"
if [ -n "${GITHUB_OUTPUT:-}" ]; then
	{
		echo "result=$result"
		echo "total=$total"
		echo "changed=$changed"
		echo "rewritten=$rewritten"
		echo "unreachable=$unreachable"
	} >> "$GITHUB_OUTPUT"
fi
