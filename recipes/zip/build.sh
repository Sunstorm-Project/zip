PKG_CODE="SSTzip"
VERSION="3.0"
URL="https://downloads.sourceforge.net/infozip/zip30.tar.gz"
SHA256="f0e8bb1f9b7eb0b01285495a2699df3a4b766784c1765a8f1aeedf63c0806369"

build_zip() {
    banner "Building: zip ${VERSION}"
    local dest="${STAGING}/zip"
    rm -rf "$dest" "${WORK}/zip30"

    download "${URL}" "${SOURCES}/zip30.tar.gz"
    verify_sha256 "${SOURCES}/zip30.tar.gz" "${SHA256}"
    cd "$WORK" && tar xf "${SOURCES}/zip30.tar.gz"

    cd "${WORK}/zip30"

    # UPSTREAM BUG (zip 3.0): unix/Makefile's generic_gcc target hardcodes
    # `gcc` in compile rules (same as unzip 6.0). `make CC=...` overrides
    # only propagate to the link step, so .c → .o compiles run with host
    # gcc (x86_64) while link uses cross-gcc; wrong-arch failures
    # downstream. Rewrite standalone `gcc` tokens to the cross compiler
    # basename. ERE avoids \b-boundary idempotency trap
    # (sparc-sun-solaris2.7-gcc would re-match on rerun with \b). Require
    # pre-count > 0 so upstream format drift is loud. Remove when
    # upstream uses $(CC) properly.
    local cross_cc_path="${CC%% *}"
    local before_count
    before_count="$(grep -cE '(^|[^-a-zA-Z0-9_])gcc([^a-zA-Z0-9_]|$)' unix/Makefile || true)"
    # Use full path (not basename) so the inner $(MAKE) in `generic_gcc:` —
    # which hardcodes CC=gcc on the command line — produces a CC value that
    # exec() can find without depending on PATH.  Use `#` as the sed
    # delimiter since the replacement contains slashes; can't use `|` because
    # the regex itself uses `|` for alternation in `-E` mode.
    sed -i -E "s#(^|[^-a-zA-Z0-9_])gcc([^a-zA-Z0-9_]|\$)#\1${cross_cc_path}\2#g" unix/Makefile
    if [ "${before_count}" = "0" ]; then
        log "WARNING: zip gcc-rewrite sed matched nothing in unix/Makefile — upstream format changed"
        return 1
    fi

    # zip's `unix/configure` for memset/memmove/strerror runs probes as
    # `$CC -o conftest conftest.c` *without* $CFLAGS.  Under gcc 15 those
    # tests fail (implicit-function-declaration is now a hard error) even
    # though the libc symbols exist, and configure sets -DZMEM /
    # -DNEED_MEMMOVE / -DNEED_STRERROR.  -DZMEM in particular activates
    # zip.h's K&R-style `char *memset(char *, int, unsigned int)`
    # redeclaration which conflicts with <string.h>'s prototype.
    # Patch the three probe lines to include $CFLAGS so they actually use
    # our compat flags.
    sed -i -E '/Check for (memset|memmove|strerror)/,/CFLAGS="\$\{CFLAGS\}/{
        s|\$CC -o conftest conftest\.c|\$CC \$CFLAGS -o conftest conftest.c|
    }' unix/configure

    # unix/unix.c line 65 has `#ifdef NO_DIR  #include <sys/dir.h>` — but
    # Solaris 7 lacks <sys/dir.h>, and we've also got HAVE_DIRENT_H set.
    # zip's configure can produce both -DNO_DIR and -DHAVE_DIRENT_H
    # simultaneously (different probes that don't talk to each other).
    # Gate the legacy include on !defined(HAVE_DIRENT_H) so the modern
    # path wins when both fire.
    sed -i 's|^#ifdef NO_DIR                    /\* for AT&T 3B1 \*/$|#if defined(NO_DIR) \&\& !defined(HAVE_DIRENT_H)  /* for AT\&T 3B1 */|' \
        unix/unix.c

    # unix/configure writes its own LFLAGS2 to a `flags` file at the end,
    # which `make generic` reads via `eval make zips $(cat flags)`.  Make-
    # command-line `LFLAGS2=...` overrides are wiped by that eval.  Inject
    # our COMMON_LDFLAGS (-L paths) + COMMON_LIBS (-l libs) into LFLAGS2
    # inside configure so the final link step carries both the -L for
    # /opt/sysroot-build/opt/sst/lib and the -lsolcompat etc. needed for
    # POSIX 2008 symbols (stpcpy, ...) that Solaris 7's libc lacks.
    sed -i "s|echo CC=|LFLAGS2=\"\${LFLAGS2} ${COMMON_LDFLAGS} ${COMMON_LIBS}\"; echo CC=|" unix/configure

    # zip uses a non-standard Makefile build system (same pattern as unzip)
    # The generic_gcc target invokes a sub-make, so pass overrides via
    # environment to ensure they propagate through both make levels.
    #
    # zip 3.0 (2008) is deeply pre-C99 K&R code.  Override -std=gnu17
    # with -std=gnu89 for the same reasons as unzip.
    # LD must be set to CC so the cross-compiler is used for linking
    # (the Makefile defaults LD to "cc" which doesn't exist in the
    # cross-build container).
    local zip_cflags="${COMMON_CFLAGS//-std=gnu17/-std=gnu89}"

    # zip's unix/configure auto-detects libc functions with `int main(){ strrchr(); }`
    # tests.  gcc 15 promotes implicit-function-declaration to a hard error by
    # default, so every detection probe fails and configure emits spurious
    # -DNO_STRRCHR / -DNO_RENAME / -DNO_MKTIME / etc.  -DNO_STRRCHR activates
    # tailor.h's `#define strrchr rindex`, and rindex itself is then
    # implicit-declared at use sites → fatal.
    #
    # unix/Makefile's `flags:` rule passes ${CFLAGS_NOOPT} as configure's $2;
    # configure uses positional $2 for its tests, ignoring env CFLAGS.  So
    # override CFLAGS_NOOPT on the make command line to inject our compat
    # flags into the detection probes.
    local zip_noopt="-I. -DUNIX ${zip_cflags} ${COMMON_CPPFLAGS}"

    log "  Building zip..."
    # Variables zip's Makefile actually consumes (verified against
    # unix/Makefile): CFLAGS_NOOPT, CF, LFLAGS1, LFLAGS2.  The earlier
    # `LF2=` was a typo — the real var is `LFLAGS2` and without it the
    # final link runs as `gcc -o zip *.o` with no libraries, hitting
    # `undefined reference to stpcpy` (libsolcompat-provided).
    CC="${CC}" \
    LD="${CC}" \
    CF="${zip_cflags} ${COMMON_CPPFLAGS} -DUNIX -I." \
    LFLAGS2="${COMMON_LDFLAGS} ${COMMON_LIBS}" \
    logged_make "${LOGS}/zip-make.log" -f unix/Makefile generic_gcc \
        CC="${CC}" \
        LD="${CC}" \
        CFLAGS_NOOPT="${zip_noopt}" \
        CF="${zip_cflags} ${COMMON_CPPFLAGS} -DUNIX -I." \
        LFLAGS2="${COMMON_LDFLAGS} ${COMMON_LIBS}"

    log "  Installing zip..."
    # zip's `install:` rule compiles utility programs (zipcloak,
    # zipnote, zipsplit) using bare `cc` (not $(CC)). Override CC at
    # install time so the host gcc isn't used for SPARC binaries.
    logged_make "${LOGS}/zip-install.log" -f unix/Makefile install \
        prefix="${dest}${PREFIX}" \
        CC="${CC}" \
        LD="${CC}"

    pkg_staging "${PKG_CODE}" "${VERSION}" "${dest}" "${PACKAGES_DIR}/zip"
}
