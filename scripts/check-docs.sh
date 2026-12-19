#!/bin/sh
set -eu

ROOT_DIR=$(CDPATH="" cd -- "$(dirname -- "$0")/.." && pwd)
status=0

echo "Checking D module headers"
for file in $(find "${ROOT_DIR}/source" -type f -name '*.d' | sort); do
	header=$(sed -n '1,40p' "${file}")
	case "${header}" in
		*"/**"*) ;;
		*)
			printf 'Missing module Ddoc header: %s\n' "${file}" >&2
			status=1
			;;
	esac
	for field in "Authors:" "Copyright:" "License:"; do
		case "${header}" in
			*"${field}"*) ;;
			*)
				printf 'Missing %s in module header: %s\n' "${field}" "${file}" >&2
				status=1
				;;
		esac
	done
done

echo "Checking internal Markdown links"
for md in $(find "${ROOT_DIR}" -maxdepth 3 -type f -name '*.md' \
	-not -path '*/.dub/*' -not -path '*/build/*' -not -path '*/.git/*' \
	-not -path '*/bak-*/*' | sort); do
	dir=$(dirname "${md}")
	links=$(grep -oE '\]\([^)]+\)' "${md}" | sed -n 's/^](\(.*\))$/\1/p' || true)
	for link in ${links}; do
		case "${link}" in
			http://*|https://*|mailto:*|'#'*) continue ;;
		esac
		target=${link%%#*}
		[ -n "${target}" ] || continue
		case "${target}" in
			/*) path="${ROOT_DIR}${target}" ;;
			*) path="${dir}/${target}" ;;
		esac
		if [ ! -e "${path}" ]; then
			printf 'Broken internal link: %s -> %s\n' "${md}" "${link}" >&2
			status=1
		fi
	done
done

exit "${status}"
