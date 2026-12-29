#!/bin/bash
# Time file-heavy developer workloads in one directory. Run it once on the
# distribution's ext4.vhdx and once on the dedicated disk, with the same
# options, and compare the medians:
#
#   bash tools/benchmark.sh ~/benchmark-scratch
#   bash tools/benchmark.sh /data/benchmark-scratch
#
# Options: --files N small files (20000), --build N C files to compile
# (2000), --mb N MiB of sequential direct I/O (512), --runs N (3), and
# --docker to time a COPY of the small files into an image under Docker's
# current data root. Everything written is removed at the end, but writes to
# the distribution root still grow ext4.vhdx until it is compacted.
set -euo pipefail
usage() { echo "usage: $0 DIRECTORY [--files N] [--build N] [--mb N] [--runs N] [--docker]" >&2; exit 2; }
[ "$#" -ge 1 ] || usage
target=$1; shift
files=20000 build=2000 mb=512 runs=3 docker=no
while [ "$#" -gt 0 ]; do
    case "$1" in
        --files|--build|--mb|--runs)
            [[ "${2-}" =~ ^[1-9][0-9]*$ ]] || usage
            declare "${1#--}=$2"; shift 2 ;;
        --docker) docker=yes; shift ;;
        *) usage ;;
    esac
done
for cmd in awk cc dd git make tar; do command -v "$cmd" >/dev/null || { echo "Missing $cmd" >&2; exit 1; }; done
mkdir -p "$target"
work=$(mktemp -d "$target/wsl-automount-benchmark.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
results=$work/results

now() { date +%s%N; }
# Flush earlier writes first, so they are not billed to the next step.
timed() {
    local name=$1 start end; shift
    sync -f "$work"
    start=$(now)
    if "$@" >/dev/null 2>&1; then
        end=$(now)
        echo "$name $(( (end - start) / 1000000 ))" >> "$results"
    else
        echo "$name n/a" >> "$results"
    fi
}
create_files() {
    local d=0
    mkdir -p "$1"
    while [ $((d * 500)) -lt "$2" ]; do mkdir -p "$1/d$d"; d=$((d + 1)); done
    # ENVIRON keeps backslashes and spaces in the path as they are.
    DIR=$1 awk -v n="$2" 'BEGIN {
        dir = ENVIRON["DIR"]
        for (i = 0; i < n; i++) {
            f = dir "/d" int(i / 500) "/f" i ".c"
            printf "int f%d(int x) { return x * %d + %d; }\n", i, i % 97, i > f
            close(f)
        }
    }'
}
make_build_tree() {
    create_files "$1" "$2"
    # shellcheck disable=SC2016 # Make variables, not shell variables.
    printf 'SRC := $(wildcard d*/*.c)\nall: $(SRC:.c=.o)\n%%.o: %%.c\n\t$(CC) -O1 -c $< -o $@\n' > "$1/Makefile"
}
git_commit() { git -C "$1" init -q && git -C "$1" add -A && git -C "$1" -c user.name=bench -c user.email=bench@localhost commit -qm bench; }

for run in $(seq "$runs"); do
    r=$work/run$run
    mkdir -p "$r"
    timed 'create small files' create_files "$r/tree" "$files"
    timed 'git add and commit' git_commit "$r/tree"
    timed 'git status' git -C "$r/tree" status --porcelain
    timed 'git clone and checkout' git clone -q --no-local --no-hardlinks "$r/tree" "$r/clone"
    # shellcheck disable=SC2016 # Expanded by the inner shell.
    timed 'tar copy of the tree' sh -c 'tar -C "$1" -cf - . | (mkdir -p "$2" && tar -C "$2" -xf -)' sh "$r/tree" "$r/copy"
    make_build_tree "$r/build" "$build"
    timed "parallel C build ($(nproc) jobs)" make -s -C "$r/build" -j "$(nproc)"
    timed 'fsync writes (2000 x 4 KiB)' dd if=/dev/zero of="$r/sync.bin" bs=4k count=2000 oflag=dsync
    timed "direct sequential write ($mb MiB)" dd if=/dev/zero of="$r/big.bin" bs=1M count="$mb" oflag=direct conv=fsync
    timed "direct sequential read ($mb MiB)" dd if="$r/big.bin" of=/dev/null bs=1M iflag=direct
    if [ "$docker" = yes ]; then
        printf 'FROM scratch\nCOPY tree /tree\n' > "$r/Dockerfile"
        tag=wsl-automount-benchmark:$$-$run
        timed 'docker build, COPY small files' docker build -q --no-cache -t "$tag" -f "$r/Dockerfile" "$r"
        docker image rm -f "$tag" >/dev/null 2>&1 || :
    fi
    timed 'delete everything' rm -rf "$r"
done

source=$(findmnt -no SOURCE,FSTYPE -T "$work" | head -n 1)
echo "Directory: $target ($source)"
echo "Kernel $(uname -r), $(nproc) CPUs, $(date -u +%Y-%m-%dT%H:%MZ). $runs run(s), $files files, $build C files, $mb MiB."
if [ "$docker" = yes ]; then echo "Docker data root: $(docker info -f '{{.DockerRootDir}}' 2>/dev/null || echo unknown)"; fi
echo
printf '| %-36s | %12s |\n| %s | %s |\n' Workload 'Median, ms' "$(printf -- '-%.0s' {1..36})" '-----------:'
awk '{ name = $0; sub(/ [^ ]+$/, "", name); value = $NF
       if (!(name in seen)) { seen[name] = 1; order[++n] = name }
       list[name] = list[name] " " value }
     END { for (i = 1; i <= n; i++) print order[i] "\t" list[order[i]] }' "$results" |
while IFS="$(printf '\t')" read -r name values; do
    # shellcheck disable=SC2086 # One value per word.
    median=$(printf '%s\n' $values | sort -n | awk '{ v[NR] = $1 } END { if (v[1] == "n/a") print "n/a"; else print v[int((NR + 1) / 2)] }')
    printf '| %-36s | %12s |\n' "$name" "$median"
done
