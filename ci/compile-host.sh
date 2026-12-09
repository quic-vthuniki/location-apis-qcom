#!/usr/bin/env bash
# Native host build for location-apis-qcom and its source dependencies.
set -euo pipefail

mode=build
fetch_deps=false
while (($#)); do
    case "$1" in
        --dry-run)
            mode=dry-run
            ;;
        --fetch-deps)
            fetch_deps=true
            ;;
        *)
            echo "Usage: $0 [--fetch-deps] [--dry-run]" >&2
            exit 2
            ;;
    esac
    shift
done

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
dependency_cache=${HOST_DEPENDENCY_DIR:-"$repo_root/out/host-deps"}
hal_repository=${HAL_REPOSITORY:-https://github.com/qualcomm-linux/location-hal-qcom.git}
hal_ref=${HAL_REF:-location.lnx.0.0}
qmi_repository=${QMI_REPOSITORY:-https://github.com/quic/qmi-framework.git}
qmi_ref=${QMI_REF:-v0.1.3}
hal_source_dir=${HAL_SOURCE_DIR:-"$repo_root/../location-hal-qcom"}
qmi_source_dir=${QMI_SOURCE_DIR:-"$repo_root/../qmi-framework"}

fetch_hal=false
fetch_qmi=false
if [[ "$fetch_deps" == true ]]; then
    if [[ -z "${HAL_SOURCE_DIR:-}" ]]; then
        hal_source_dir="$dependency_cache/location-hal-qcom"
        fetch_hal=true
    fi
    if [[ -z "${QMI_SOURCE_DIR:-}" ]]; then
        qmi_source_dir="$dependency_cache/qmi-framework"
        fetch_qmi=true
    fi
fi

out_dir=${HOST_BUILD_DIR:-"$repo_root/out/host"}
deps_stage="$out_dir/deps/stage"
build_jobs=${BUILD_JOBS:-2}

if ! [[ "$build_jobs" =~ ^[1-9][0-9]*$ ]]; then
    echo "BUILD_JOBS must be a positive integer" >&2
    exit 2
fi

required_commands=(autoreconf automake libtoolize pkg-config gcc g++ make protoc rsync)
if [[ "$fetch_hal" == true || "$fetch_qmi" == true ]]; then
    required_commands+=(git)
fi
missing_commands=()
for command in "${required_commands[@]}"; do
    command -v "$command" >/dev/null 2>&1 || missing_commands+=("$command")
done

required_packages=(glib-2.0 gthread-2.0 libxml-2.0 sqlite3 protobuf libcap)
missing_packages=()
for package in "${required_packages[@]}"; do
    pkg-config --exists "$package" 2>/dev/null || missing_packages+=("$package")
done

echo "Host compiler: $(g++ --version 2>/dev/null | head -n 1 || echo unavailable)"
echo "Build mode: $mode"
echo "Location APIs source: $repo_root"
echo "Location HAL source: $hal_source_dir"
echo "QMI framework source: $qmi_source_dir"

if [[ "$mode" == dry-run ]]; then
    if [[ "$fetch_hal" == true || "$fetch_qmi" == true ]]; then
        cat <<EOF

Would fetch dependency sources under:
  $dependency_cache
  location-hal-qcom: $hal_repository ($hal_ref)
  qmi-framework: $qmi_repository ($qmi_ref)
EOF
    fi
    cat <<EOF

Would build and stage dependencies under:
  $deps_stage/usr

Dependency order:
  1. qmi-framework: autoreconf, configure, make, make install
  2. location-hal-qcom: autoreconf, configure --with-glib, make, make install
  3. location-apis-qcom: autoreconf, configure --with-glib, make, make install

The APIs configure step uses the staged location-hal pkg-config file and
the QMI public headers plus its internal qcci headers required by this source.

Required Ubuntu packages:
  build-essential autoconf automake libtool pkg-config rsync
  libglib2.0-dev libxml2-dev libsqlite3-dev libprotobuf-dev protobuf-compiler libcap-dev
EOF
    exit 0
fi

if ((${#missing_commands[@]})); then
    printf 'Missing build tools: %s\n' "${missing_commands[*]}" >&2
    exit 1
fi

if ((${#missing_packages[@]})); then
    printf 'Missing pkg-config dependencies: %s\n' "${missing_packages[*]}" >&2
    echo "Ubuntu: sudo apt-get install libglib2.0-dev libxml2-dev libsqlite3-dev libprotobuf-dev protobuf-compiler libcap-dev" >&2
    exit 1
fi

# glibc does not provide strlcpy/strlcat. These flags are restricted to the
# disposable host build and map the calls to GLib's compatible functions.
host_strl_cxxflags="$(pkg-config --cflags glib-2.0)${CXXFLAGS:+ $CXXFLAGS} -Dstrlcpy=g_strlcpy -Dstrlcat=g_strlcat -include glib.h"

fetch_dependency() {
    local name=$1
    local repository=$2
    local ref=$3
    local destination=$4

    if [[ -d "$destination/.git" ]]; then
        echo "Updating $name at $ref"
        git -C "$destination" fetch --depth 1 origin "$ref"
        git -C "$destination" checkout --detach FETCH_HEAD
        return
    fi

    if [[ -e "$destination" ]]; then
        echo "Dependency cache path exists but is not a Git checkout: $destination" >&2
        exit 1
    fi

    echo "Cloning $name at $ref"
    mkdir -p "$(dirname "$destination")"
    git clone --depth 1 --branch "$ref" "$repository" "$destination"
}

if [[ "$fetch_hal" == true ]]; then
    fetch_dependency location-hal-qcom "$hal_repository" "$hal_ref" "$hal_source_dir"
fi
if [[ "$fetch_qmi" == true ]]; then
    fetch_dependency qmi-framework "$qmi_repository" "$qmi_ref" "$qmi_source_dir"
fi

for source_dir in "$hal_source_dir" "$qmi_source_dir"; do
    if [[ ! -f "$source_dir/configure.ac" ]]; then
        echo "Missing dependency source tree: $source_dir" >&2
        exit 1
    fi
done

copy_source() {
    local source_dir=$1
    local destination_dir=$2

    mkdir -p "$destination_dir"
    rsync -a --delete \
        --exclude .git \
        --exclude out \
        --exclude '*.o' \
        --exclude '*.lo' \
        "$source_dir/" "$destination_dir/"
}

build_autotools_dependency() {
    local name=$1
    local source_dir=$2
    local configure_args=$3
    local dependency_root="$out_dir/deps/$name"
    local dependency_source="$dependency_root/src"
    local dependency_build="$dependency_root/build"

    copy_source "$source_dir" "$dependency_source"
    mkdir -p "$dependency_build"

    (
        cd "$dependency_source"
        autoreconf --install --force
    )
    (
        cd "$dependency_build"
        # shellcheck disable=SC2086
        # Use the staging path as the prefix. Libtool archives retain their
        # installation prefix, so installing through DESTDIR would leave
        # dependency references pointing at /usr/lib.
        "$dependency_source/configure" --prefix="$deps_stage/usr" $configure_args
        make --no-print-directory -s V=0 -j"$build_jobs"
        make install
    )
}

rm -rf "$out_dir"
mkdir -p "$deps_stage"

build_autotools_dependency qmi-framework "$qmi_source_dir" ""
CXXFLAGS="$host_strl_cxxflags" \
    build_autotools_dependency location-hal "$hal_source_dir" "--with-glib"

# location-hal hard-codes /usr/lib in its libtool archives. The host check
# links against the staged shared libraries, so keep those and discard only
# the non-relocatable .la metadata.
find "$deps_stage/usr/lib" -maxdepth 1 -type f -name '*.la' -delete

api_source="$out_dir/location-apis/src"
api_build="$out_dir/location-apis/build"
api_stage="$out_dir/location-apis/stage"
copy_source "$repo_root" "$api_source"
mkdir -p "$api_build" "$api_stage"

(
    cd "$api_source"
    autoreconf --install --force
)

export PKG_CONFIG_PATH="$deps_stage/usr/lib/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
export LDFLAGS="-L$deps_stage/usr/lib${LDFLAGS:+ $LDFLAGS}"

(
    cd "$api_build"
    "$api_source/configure" \
        --prefix=/usr \
        --with-glib \
        --with-qmi="$deps_stage/usr/include -I$out_dir/deps/qmi-framework/src/qcci" \
        CPPFLAGS="-I$deps_stage/usr/include" \
        CXXFLAGS="$host_strl_cxxflags"
    make --no-print-directory -s V=0 -j"$build_jobs"
    make DESTDIR="$api_stage" install
)

echo "Host build completed. Output: $out_dir"
