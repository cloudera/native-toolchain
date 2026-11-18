#!/usr/bin/env bash
# Copyright 2026 Cloudera Inc.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
# http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

# Builds libpaimon_impala.so: paimon-cpp core, its file format / file system plugins,
# the Lucene full-text index and third-party dependencies that differ from Impala
# (Arrow, ORC, Protobuf, Avro, Lucene++, Boost, ...) in a single shared library that
# exports only paimon:: symbols. Those deps are built from archives in third_party/
# and hidden. glog comes from the Impala toolchain (same package Impala links) and is
# statically absorbed/hidden so it does not clash with impalad.
#
# Upstream paimon-cpp source is downloaded from S3. Bundled deps are populated by
# third_party/download_dependencies.sh. Arrow Boost/Thrift and ORC format are fetched
# by Arrow/ORC's own CMake (ARROW_BOOST_URL, ARROW_THRIFT_URL, ORC_FORMAT_URL unset).

# Exit on non-true return value
set -e
# Exit on reference to uninitialized variable
set -u

set -o pipefail

source $SOURCE_DIR/functions.sh
THIS_DIR="$( cd "$( dirname "$0" )" && pwd )"
prepare $THIS_DIR

# Fails if libpaimon_impala.so exports anything but paimon:: symbols or depends on
# libraries other than the C/C++ runtime.
function verify_bundle() {
  local LIB=$1

  local LEAKED_SYMBOLS
  LEAKED_SYMBOLS=$(nm -D --defined-only --demangle "$LIB" \
      | cut -d' ' -f3- \
      | grep -v 'paimon::' \
      | grep -v -E '^(_init|_fini|PAIMON_[A-Z0-9_]+)$' || true)
  if [[ -n "$LEAKED_SYMBOLS" ]]; then
    echo "$LIB exports non-paimon symbols:"
    echo "$LEAKED_SYMBOLS" | head -50
    return 1
  fi

  local UNEXPECTED_NEEDED
  UNEXPECTED_NEEDED=$(readelf -d "$LIB" \
      | sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p' \
      | grep -v -E '^(libc|libm|libpthread|libdl|librt|libstdc\+\+|libgcc_s|ld-linux.*)\.so' \
      || true)
  if [[ -n "$UNEXPECTED_NEEDED" ]]; then
    echo "$LIB has unexpected NEEDED entries:"
    echo "$UNEXPECTED_NEEDED"
    return 1
  fi
}

if needs_build_package ; then
  # Match Impala's toolchain glog/gflags (see buildall.sh).
  : "${GLOG_VERSION:=0.6.0-p2}"
  : "${GFLAGS_VERSION:=2.2.0-p2}"
  GLOG_HOME="$BUILD_DIR/glog-${GLOG_VERSION}"
  GFLAGS_HOME="$BUILD_DIR/gflags-${GFLAGS_VERSION}"
  if [[ ! -d "$GLOG_HOME" ]]; then
    echo "Impala toolchain glog not found at $GLOG_HOME; build glog first."
    exit 1
  fi
  if [[ ! -d "$GFLAGS_HOME" ]]; then
    echo "Impala toolchain gflags not found at $GFLAGS_HOME; build gflags first."
    exit 1
  fi

  download_dependency $PACKAGE "${PACKAGE_STRING}.tar.gz" $THIS_DIR
  setup_package_build $PACKAGE $PACKAGE_VERSION

  # Standard Apache source tree: vendored tarballs live under third_party/.
  wrap bash third_party/download_dependencies.sh third_party

  # Bundled protobuf builds protoc with the toolchain GCC. ORC invokes that protoc
  # during its build, so libstdc++ from the toolchain must be findable before the
  # package's RPATH/lib symlinks are installed (same pattern as cmake/protobuf/kudu).
  add_gcc_to_ld_library_path

  # Debug info is stripped from the bundle anyway; skip generating it for the large
  # bundled dependencies.
  CFLAGS="${CFLAGS} -g0"
  CXXFLAGS="${CXXFLAGS} -g0"

  # paimon-cpp's own dependencies are taken from third_party/. RapidJSON is vendored
  # by download_dependencies.sh. Arrow Boost/Thrift and ORC format are not; leave
  # those URLs unset so Arrow/ORC CMake downloads them.
  unset ARROW_BOOST_URL ARROW_THRIFT_URL ORC_FORMAT_URL
  export ARROW_RAPIDJSON_URL="$(pwd)/third_party/rapidjson-232389d4f1012dddec4ef84861face2d2ba85709.tar.gz"

  rm -rf build_impala_bundle
  mkdir build_impala_bundle
  pushd build_impala_bundle
  # PAIMON_DEPENDENCY_SOURCE=BUNDLED keeps CMake from picking up system packages for
  # Arrow/ORC/etc. glog_SOURCE=SYSTEM overrides that for glog so the bundle uses
  # Impala's toolchain glog (and its gflags). Force the static gflags target so the
  # absorbed glog.a does not pull in a shared libgflags NEEDED entry.
  # Jindo and Lumina are prebuilt shared libraries that cannot be hidden in the
  # bundle (Lumina is also x86_64-only). Mosaic/Lance/Vortex/full-text need Rust
  # FFI, and OSS/S3 pull extra SDKs, so they stay disabled. The Lucene full-text
  # index is built from source and bundled; it loads the jieba dictionaries
  # installed to share/paimon/dict from the directory named by PAIMON_JIEBA_DICT_DIR.
  wrap cmake \
      -DCMAKE_BUILD_TYPE=Release \
      -DCMAKE_INSTALL_PREFIX=$LOCAL_INSTALL \
      -DCMAKE_INSTALL_LIBDIR=lib \
      -DPAIMON_DEPENDENCY_SOURCE=BUNDLED \
      -Dglog_SOURCE=SYSTEM \
      -DGLOG_ROOT="$GLOG_HOME" \
      -Dgflags_DIR="$GFLAGS_HOME/lib/cmake/gflags" \
      -Dgflags_SHARED=OFF \
      -DPAIMON_BUILD_STATIC=ON \
      -DPAIMON_BUILD_SHARED=OFF \
      -DPAIMON_BUILD_IMPALA_BUNDLE=ON \
      -DPAIMON_BUILD_TESTS=OFF \
      -DPAIMON_BUILD_BENCHMARKS=OFF \
      -DPAIMON_USE_CXX11_ABI=ON \
      -DPAIMON_ENABLE_ORC=ON \
      -DPAIMON_ENABLE_AVRO=ON \
      -DPAIMON_ENABLE_JINDO=OFF \
      -DPAIMON_ENABLE_S3=OFF \
      -DPAIMON_ENABLE_OSS=OFF \
      -DPAIMON_ENABLE_LUMINA=OFF \
      -DPAIMON_ENABLE_LUCENE=ON \
      -DPAIMON_ENABLE_MOSAIC=OFF \
      -DPAIMON_ENABLE_LANCE=OFF \
      -DPAIMON_ENABLE_VORTEX=OFF \
      -DPAIMON_ENABLE_FULL_TEXT=OFF \
      ..
  wrap make VERBOSE=1 -j${BUILD_THREADS:-4} paimon_impala
  # Only the bundle, the public headers and the jieba dictionaries are installed;
  # the static archives would reintroduce the conflicting dependency symbols.
  wrap cmake --install . --component paimon_impala
  popd

  strip --strip-debug $LOCAL_INSTALL/lib/libpaimon_impala.so
  verify_bundle $LOCAL_INSTALL/lib/libpaimon_impala.so

  finalize_package_build $PACKAGE $PACKAGE_VERSION
fi
