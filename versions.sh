#!/usr/bin/env bash
set -Eeuo pipefail

cd "$(dirname "$(readlink -f "$BASH_SOURCE")")"

# TODO consume https://www.php.net/releases/branches.php and https://www.php.net/pre-release-builds.php?format=json here like in Go, Julia, etc (so we can have a canonical "here's all the versions possible" mode, and more automated metadata like EOL 👀)

versions=( "$@" )
if [ ${#versions[@]} -eq 0 ]; then
	versions=( */ )
	json='{}'
else
	json="$(< versions.json)"
fi
versions=( "${versions[@]%/}" )

now="$(date --utc '+%s')"

# prints a JSON object with the "version" and "commit" of the highest "PREFIX" + "MAJOR.MINOR.PATCH" tag of a git repository
latestGitTag() {
	local repo="$1"; shift
	local prefix="$1"; shift

	local tags
	tags="$(git ls-remote --tags "$repo" "refs/tags/$prefix*")"

	jq <<<"$tags" --raw-input --slurp --arg prefix "$prefix" --arg repo "$repo" '
		split("\n")
		| map(
			select(. != "")
			| split("\t")
			| {
				commit: .[0],
				ref: (.[1] | ltrimstr("refs/tags/\($prefix)")),
			}
			| select(.ref | rtrimstr("^{}") | test("^[0-9]+[.][0-9]+[.][0-9]+$"))
		)
		# annotated tags list both the tag object and (as "^{}") the commit it points at, and we want the commit
		| group_by(.ref | rtrimstr("^{}"))
		| map({
			version: (.[0].ref | rtrimstr("^{}")),
			commit: ((map(select(.ref | endswith("^{}"))) + .)[0].commit),
		})
		| sort_by(.version | split(".") | map(tonumber))
		| last // error("no tags matching \($prefix)MAJOR.MINOR.PATCH in \($repo)")
	'
}

# FrankenPHP only supports its latest release, so that is the only one we build
# https://github.com/php/frankenphp/blob/a3663e9e2cc4c258018a28ee068e50cc12f3ed2d/SECURITY.md
frankenphp="$(latestGitTag https://github.com/php/frankenphp.git v)"
frankenphpCommit="$(jq <<<"$frankenphp" --raw-output '.commit')"
# the "golang" image we borrow the toolchain from needs to match what FrankenPHP asks for
frankenphpGoMod="$(curl -fsSL "https://github.com/php/frankenphp/raw/$frankenphpCommit/go.mod")"
frankenphpGo="$(jq <<<"$frankenphpGoMod" --raw-input --raw-output 'select(test("^go [0-9]")) | ltrimstr("go ") | split(".")[:2] | join(".")')"
watcher="$(latestGitTag https://github.com/e-dant/watcher.git release/)"
franken="$(jq --null-input --argjson frankenphp "$frankenphp" --argjson watcher "$watcher" --arg go "$frankenphpGo" '
	$frankenphp + {
		go: $go,
		watcher: $watcher,
	}
')"

for version in "${versions[@]}"; do
	rcVersion="${version%-rc}"
	export version rcVersion

	# scrape the relevant API based on whether we're looking for pre-releases
	if [ "$rcVersion" = "$version" ]; then
		apiUrl="https://www.php.net/releases/index.php?json&max=100&version=${rcVersion%%.*}"
		apiJqExpr='
			(keys[] | select(startswith(env.rcVersion))) as $version
			| [ $version, (
				.[$version].source[]
				| select(.filename | endswith(".xz"))
				|
					"https://www.php.net/distributions/" + .filename,
					"https://www.php.net/distributions/" + .filename + ".asc",
					.sha256 // ""
			) ]
		'
	else
		apiUrl='https://www.php.net/pre-release-builds.php?format=json'
		apiJqExpr='
			(.releases // [])[]
			| select(.version | startswith(env.rcVersion))
			| [
				.version,
				.files.xz.path // "",
				"",
				.files.xz.sha256 // ""
			]
		'
	fi
	apiUrl+="&cachebuster=$now" # combat over-aggressive cache on php.net
	IFS=$'\n'
	possibles=( $(
		curl -fsSL "$apiUrl" \
			| jq --raw-output "$apiJqExpr | @sh" \
			| sort -rV
	) )
	unset IFS

	if [ "${#possibles[@]}" -eq 0 ]; then
		echo >&2 "warning: skipping/removing '$version' (does not appear to exist upstream)"
		json="$(jq <<<"$json" -c '.[env.version] = null')"
		continue
	fi

	# format of "possibles" array entries is "VERSION URL.TAR.XZ URL.TAR.XZ.ASC SHA256" (each value shell quoted)
	#   see the "apiJqExpr" values above for more details
	eval "possi=( ${possibles[0]} )"
	fullVersion="${possi[0]}"
	url="${possi[1]}"
	ascUrl="${possi[2]}"
	sha256="${possi[3]}"

	if ! curl --head -fsSL "$url" -o /dev/null; then
		echo >&2 "error: '$url' appears to be missing"
		exit 1
	fi

	# if we don't have a .asc URL, let's just assume one :)
	if [ -z "$ascUrl" ]; then
		ascUrl="$url.asc"
	fi

	echo "$version: $fullVersion"

	export fullVersion url ascUrl sha256
	json="$(
		jq <<<"$json" -c --argjson franken "$franken" '
			.[env.version] = {
				version: env.fullVersion,
				url: env.url,
				ascUrl: env.ascUrl,
				sha256: env.sha256,
				variants: [
					# order here controls the order of the library/ file
					(
						"trixie",
						"bookworm",
						"alpine3.24",
						"alpine3.23",
						empty
					) as $suite
					| (
						"cli",
						"apache",
						"fpm",
						(if env.rcVersion | IN("8.2", "8.3", "8.4", "8.5") then "zts" else empty end),
						"franken",
						empty
					) as $variant
					| if
						($suite | startswith("alpine") and $variant == "apache")
						# FrankenPHP is only built for the default Debian and Alpine suites
						or ($variant == "franken" and ($suite | IN("trixie", "alpine3.24") | not))
					then empty else
						"\($suite)/\($variant)"
					end
				],
			}
			+ (if env.version == env.rcVersion then { franken: $franken } else {} end)
		'
	)"

	# make sure RCs and releases have corresponding pairs
	json="$(jq <<<"$json" -c '
		.[
			env.version
			+ if env.version == env.rcVersion then
				"-rc"
			else "" end
		] //= null
	')"
done

jq <<<"$json" 'to_entries | sort_by(.key) | from_entries' > versions.json
