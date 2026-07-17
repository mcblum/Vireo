#!/usr/bin/env bash
# Build the bundled CLI helpers (mbsync, notmuch, bogofilter) and every non-system
# dylib they need FROM SOURCE, targeting Vireo's real minimum macOS.
#
# WHY THIS EXISTS (2026-07-16, the Kess notmuch crashes): Homebrew binaries target
# the BUILD machine's OS. Copying them into the bundle shipped helpers with
# LC_BUILD_VERSION minos=26.0 into an app that declares LSMinimumSystemVersion=14.0.
# On macOS 15, xapian's query parser called std::from_chars<double> — a libc++
# symbol that doesn't exist there — and every range-bearing notmuch query jumped
# to NULL. Building from source with MACOSX_DEPLOYMENT_TARGET=14.0 makes the
# compiler use availability-guarded fallbacks instead.
#
# Output: $TOOLS_PREFIX (default ~/Code/Vireo/.tools/prefix). build-helpers.sh
# stages from there. Each package leaves a stamp file; re-runs skip built
# packages (rm .tools/stamps/<pkg> to force one, rm -rf .tools to start over).
#
# These sources are also what we publish for GPL compliance — see Packaging/README.md.
set -euo pipefail

DEPLOYMENT_TARGET="14.0"   # keep in sync with LSMinimumSystemVersion in Info.plist
TOOLS_ROOT="${VIREO_TOOLS_ROOT:-$HOME/Code/Vireo/.tools}"
PREFIX="$TOOLS_ROOT/prefix"
SRC="$TOOLS_ROOT/src"
STAMPS="$TOOLS_ROOT/stamps"
LOGS="$TOOLS_ROOT/logs"
JOBS="$(sysctl -n hw.ncpu)"
mkdir -p "$PREFIX" "$SRC" "$STAMPS" "$LOGS"

# ---- pinned versions (match the Homebrew set we previously bundled) ----
V_LIBFFI=3.5.2        ; ALT_LIBFFI=3.4.6
V_PCRE2=10.47
V_GETTEXT=1.0         ; ALT_GETTEXT=0.26
V_GLIB=2.88.1
V_UNISTRING=1.4.2     ; ALT_UNISTRING=1.3
V_IDN2=2.3.8
V_GMIME=3.2.15
V_TALLOC=2.4.4
V_XAPIAN=2.0.0
V_NOTMUCH=0.40
V_OPENSSL=3.6.2
V_BDB=5.3.28
V_ISYNC=1.5.1
V_BOGOFILTER=1.2.5

# ---- toolchain isolation ----
# Build tools (meson/ninja/cmake/pkg-config) may come from Homebrew, but LIBRARIES
# must never resolve there: PKG_CONFIG_LIBDIR (not _PATH) makes our prefix the ONLY
# pkg-config universe, and CPPFLAGS/LDFLAGS point only at it.
export MACOSX_DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET"
export CFLAGS="-arch arm64 -O2 -mmacos-version-min=$DEPLOYMENT_TARGET"
export CXXFLAGS="$CFLAGS"
export LDFLAGS="-arch arm64 -mmacos-version-min=$DEPLOYMENT_TARGET -L$PREFIX/lib"
export CPPFLAGS="-I$PREFIX/include"
# Our prefix + the macOS SDK's own .pc files (zlib etc.) — never Homebrew's.
SDKROOT="$(xcrun --show-sdk-path --sdk macosx)"
export PKG_CONFIG_LIBDIR="$PREFIX/lib/pkgconfig:$PREFIX/share/pkgconfig:$SDKROOT/usr/lib/pkgconfig"
export PATH="$PREFIX/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"
export MAKEFLAGS="-j$JOBS"

for tool in pkg-config meson ninja; do
  command -v "$tool" >/dev/null || { echo "!! need $tool (brew install $tool)" >&2; exit 1; }
done

# The macOS SDK provides zlib (-lz) but ships no .pc for it — give configure
# scripts one that points at the SDK library.
mkdir -p "$PREFIX/lib/pkgconfig"
cat > "$PREFIX/lib/pkgconfig/zlib.pc" <<'PC'
Name: zlib
Description: zlib from the macOS SDK
Version: 1.2.12
Libs: -lz
Cflags:
PC

log()  { printf '\n==> %s\n' "$*"; }

# fetch <name> <url> [alt-url...] — download to $SRC, print extracted dir
fetch() {
  local name="$1"; shift
  local tarball dir url
  for url in "$@"; do
    tarball="$SRC/${url##*/}"; tarball="${tarball%\?*}"; tarball="${tarball%/download}"
    [ -s "$tarball" ] && break
    echo "   fetching $url" >&2
    if curl -fsSL --retry 3 -o "$tarball.part" "$url"; then mv "$tarball.part" "$tarball"; break; fi
    rm -f "$tarball.part"; tarball=""
  done
  [ -n "$tarball" ] && [ -s "$tarball" ] || { echo "!! download failed: $name" >&2; return 1; }
  shasum -a 256 "$tarball" | tee -a "$TOOLS_ROOT/SOURCES.sha256" >&2
  dir="$SRC/build-$name"
  rm -rf "$dir"; mkdir -p "$dir"
  tar -xf "$tarball" -C "$dir" --strip-components=1
  echo "$dir"
}

# built <pkg> — returns 0 (skip) if the stamp exists
built() { [ -e "$STAMPS/$1" ] && { log "$1 (cached)"; return 0; } || return 1; }
stamp() { touch "$STAMPS/$1"; }

# run <pkg> <cmd...> — run in a subshell, tee to per-package log
run_logged() {
  local pkg="$1"; shift
  ( "$@" ) >"$LOGS/$pkg.log" 2>&1 || { echo "!! $pkg failed — tail of $LOGS/$pkg.log:" >&2; tail -30 "$LOGS/$pkg.log" >&2; return 1; }
}

autotools_build() {  # autotools_build <pkg> <srcdir> [configure args...]
  local pkg="$1" dir="$2"; shift 2
  run_logged "$pkg" bash -c "cd '$dir' && ./configure --prefix='$PREFIX' \"\$@\" && make && make install" -- "$@"
}

# ---------------------------------------------------------------- libffi
pkg=libffi
if ! built $pkg; then
  log "$pkg $V_LIBFFI"
  dir=$(fetch $pkg \
    "https://github.com/libffi/libffi/releases/download/v$V_LIBFFI/libffi-$V_LIBFFI.tar.gz" \
    "https://github.com/libffi/libffi/releases/download/v$ALT_LIBFFI/libffi-$ALT_LIBFFI.tar.gz")
  autotools_build $pkg "$dir" --disable-docs
  stamp $pkg
fi

# ---------------------------------------------------------------- pcre2
pkg=pcre2
if ! built $pkg; then
  log "$pkg $V_PCRE2"
  dir=$(fetch $pkg "https://github.com/PCRE2Project/pcre2/releases/download/pcre2-$V_PCRE2/pcre2-$V_PCRE2.tar.bz2")
  autotools_build $pkg "$dir" --enable-pcre2-16 --enable-pcre2-32
  stamp $pkg
fi

# ---------------------------------------------------------------- libintl (gettext runtime only)
pkg=gettext-runtime
if ! built $pkg; then
  log "$pkg $V_GETTEXT"
  dir=$(fetch gettext \
    "https://ftp.gnu.org/gnu/gettext/gettext-$V_GETTEXT.tar.gz" \
    "https://ftp.gnu.org/gnu/gettext/gettext-$ALT_GETTEXT.tar.gz")
  run_logged $pkg bash -c "cd '$dir/gettext-runtime' && ./configure --prefix='$PREFIX' --disable-java --disable-csharp && make && make install"
  stamp $pkg
fi

# ---------------------------------------------------------------- glib (meson)
pkg=glib
if ! built $pkg; then
  log "$pkg $V_GLIB"
  dir=$(fetch $pkg "https://download.gnome.org/sources/glib/${V_GLIB%.*}/glib-$V_GLIB.tar.xz")
  run_logged $pkg bash -c "cd '$dir' && meson setup _build --prefix='$PREFIX' --buildtype=release \
      -Dtests=false -Dintrospection=disabled \
      -Dc_args='$CFLAGS $CPPFLAGS' -Dc_link_args='$LDFLAGS' \
    && ninja -C _build && ninja -C _build install"
  stamp $pkg
fi

# ---------------------------------------------------------------- libunistring + libidn2 (gmime IDN)
pkg=libunistring
if ! built $pkg; then
  log "$pkg $V_UNISTRING"
  dir=$(fetch $pkg \
    "https://ftp.gnu.org/gnu/libunistring/libunistring-$V_UNISTRING.tar.gz" \
    "https://ftp.gnu.org/gnu/libunistring/libunistring-$ALT_UNISTRING.tar.gz")
  autotools_build $pkg "$dir"
  stamp $pkg
fi

pkg=libidn2
if ! built $pkg; then
  log "$pkg $V_IDN2"
  dir=$(fetch $pkg "https://ftp.gnu.org/gnu/libidn/libidn2-$V_IDN2.tar.gz")
  autotools_build $pkg "$dir" --disable-doc
  stamp $pkg
fi

# ---------------------------------------------------------------- gpgme chain (gmime crypto)
# notmuch's configure REFUSES a gmime without crypto (its session-key and X.509
# checks are fatal), so gmime needs gpgme. Pin gpgme 1.24.x: unlike 2.x it needs
# only libgpg-error + libassuan (no libsexp), one dylib fewer than the old
# Homebrew bundle. Runtime still degrades gracefully without a gpg binary —
# we don't ship one, same as every release to date.
pkg=libgpg-error
if ! built $pkg; then
  log "$pkg"
  dir=$(fetch $pkg "https://www.gnupg.org/ftp/gcrypt/libgpg-error/libgpg-error-1.61.tar.bz2" \
                   "https://www.gnupg.org/ftp/gcrypt/libgpg-error/libgpg-error-1.55.tar.bz2")
  autotools_build $pkg "$dir" --disable-doc
  stamp $pkg
fi

pkg=libassuan
if ! built $pkg; then
  log "$pkg"
  dir=$(fetch $pkg "https://www.gnupg.org/ftp/gcrypt/libassuan/libassuan-3.0.2.tar.bz2")
  autotools_build $pkg "$dir" --disable-doc
  stamp $pkg
fi

pkg=gpgme
if ! built $pkg; then
  log "$pkg"
  dir=$(fetch $pkg "https://www.gnupg.org/ftp/gcrypt/gpgme/gpgme-1.24.4.tar.bz2" \
                   "https://www.gnupg.org/ftp/gcrypt/gpgme/gpgme-1.24.3.tar.bz2")
  autotools_build $pkg "$dir" --enable-languages= --disable-gpg-test --disable-gpgsm-test
  stamp $pkg
fi

# ---------------------------------------------------------------- gmime
pkg=gmime
if ! built $pkg; then
  log "$pkg $V_GMIME"
  dir=$(fetch $pkg "https://github.com/jstedfast/gmime/releases/download/$V_GMIME/gmime-$V_GMIME.tar.xz")
  autotools_build $pkg "$dir" --enable-crypto --enable-introspection=no --disable-vala
  stamp $pkg
fi

# ---------------------------------------------------------------- talloc (waf)
pkg=talloc
if ! built $pkg; then
  log "$pkg $V_TALLOC"
  dir=$(fetch $pkg "https://www.samba.org/ftp/talloc/talloc-$V_TALLOC.tar.gz")
  run_logged $pkg bash -c "cd '$dir' && ./configure --prefix='$PREFIX' --disable-python && make && make install"
  stamp $pkg
fi

# ---------------------------------------------------------------- xapian-core  (THE fix)
pkg=xapian
if ! built $pkg; then
  log "$pkg $V_XAPIAN"
  dir=$(fetch $pkg "https://oligarchy.co.uk/xapian/$V_XAPIAN/xapian-core-$V_XAPIAN.tar.xz")
  autotools_build $pkg "$dir"
  stamp $pkg
fi

# ---------------------------------------------------------------- notmuch
pkg=notmuch
if ! built $pkg; then
  log "$pkg $V_NOTMUCH"
  dir=$(fetch $pkg "https://notmuchmail.org/releases/notmuch-$V_NOTMUCH.tar.xz")
  run_logged $pkg bash -c "cd '$dir' && ./configure --prefix='$PREFIX' \
      --without-emacs --without-ruby --without-docs --without-api-docs \
      --without-bash-completion --without-zsh-completion \
    && make && make install"
  stamp $pkg
fi

# ---------------------------------------------------------------- openssl (mbsync TLS)
pkg=openssl
if ! built $pkg; then
  log "$pkg $V_OPENSSL"
  dir=$(fetch $pkg "https://github.com/openssl/openssl/releases/download/openssl-$V_OPENSSL/openssl-$V_OPENSSL.tar.gz")
  run_logged $pkg bash -c "cd '$dir' && ./Configure darwin64-arm64-cc --prefix='$PREFIX' --libdir=lib no-tests no-docs shared && make && make install_sw"
  stamp $pkg
fi

# ---------------------------------------------------------------- berkeley-db (mbsync)
# mbsync links libdb (the Homebrew build always had it) — build BEFORE isync so
# its configure finds it. bogofilter does NOT use this (it's sqlite3-backed).
pkg=berkeley-db
if ! built $pkg; then
  log "$pkg $V_BDB"
  dir=$(fetch $pkg "https://download.oracle.com/berkeley-db/db-$V_BDB.tar.gz")
  # classic clang fix: db 5.3's __atomic_compare_exchange collides with the compiler builtin
  sed -i '' 's/__atomic_compare_exchange(/__atomic_compare_exchange_db(/g' "$dir/src/dbinc/atomic.h"
  # db 5.3's configure predates arm64 AND modern clang: its mutex test programs
  # use implicit ints, which clang now rejects, so every probe "fails" and it
  # lands on fcntl mutexes it then refuses. Pin the answer (POSIX pthreads) and
  # relax the two new-clang errors for this package only.
  run_logged $pkg bash -c "cd '$dir/build_unix' && \
    CFLAGS='$CFLAGS -Wno-implicit-function-declaration -Wno-implicit-int' \
    db_cv_mutex='POSIX/pthreads/library' \
    ../dist/configure --prefix='$PREFIX' --disable-cxx --disable-java --disable-sql && make && make install"
  stamp $pkg
fi

# ---------------------------------------------------------------- isync / mbsync
pkg=isync
if ! built $pkg; then
  log "$pkg $V_ISYNC"
  dir=$(fetch $pkg "https://downloads.sourceforge.net/project/isync/isync/$V_ISYNC/isync-$V_ISYNC.tar.gz")
  autotools_build $pkg "$dir"
  stamp $pkg
fi


# ---------------------------------------------------------------- bogofilter
# sqlite3 backend via the SYSTEM libsqlite3 — that's what Homebrew's bogofilter
# used, and every user's wordlist.db on disk is a SQLite file. Never switch the
# backend: it would orphan existing spam training.
pkg=bogofilter
if ! built $pkg; then
  log "$pkg $V_BOGOFILTER"
  dir=$(fetch $pkg "https://downloads.sourceforge.net/project/bogofilter/bogofilter-stable/bogofilter-$V_BOGOFILTER.tar.xz")
  # bogofilter's Makefiles hardcode the ancient `-I-` flag, which modern clang
  # rejects outright — strip it after configure.
  run_logged $pkg bash -c "cd '$dir' && ./configure --prefix='$PREFIX' --with-database=sqlite3 \
    && find . -name Makefile -exec sed -i '' 's/ -I- / /g' {} + \
    && make && make install"
  stamp $pkg
fi

# ---------------------------------------------------------------- verify
log "verifying minos <= $DEPLOYMENT_TARGET on everything we built"
bad=0
while IFS= read -r -d '' f; do
  file -b "$f" | grep -q Mach-O || continue
  minos=$(otool -l "$f" 2>/dev/null | awk '/LC_BUILD_VERSION/{f=1} f && /minos/{print $2; exit}')
  [ -z "$minos" ] && continue
  if [ "$(printf '%s\n' "$minos" "$DEPLOYMENT_TARGET" | sort -V | tail -1)" != "$DEPLOYMENT_TARGET" ]; then
    echo "!! $f has minos $minos > $DEPLOYMENT_TARGET" >&2; bad=1
  fi
done < <(find "$PREFIX/bin" "$PREFIX/lib" -type f \( -perm -111 -o -name '*.dylib' \) -print0 2>/dev/null)
[ "$bad" = 0 ] || exit 1

log "all tools built into $PREFIX with minos <= $DEPLOYMENT_TARGET"
echo "next: VIREO_TOOLS_PREFIX=$PREFIX Packaging/build-helpers.sh path/to/Vireo.app"
