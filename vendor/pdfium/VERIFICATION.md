# PDFium archive verification

Recorded 2026-12-07 (JST) for `vendor/pdfium/lib/libpdfium.a`.

## Pinned identity

| Layer | Bytes | SHA-256 |
| --- | --- | --- |
| Archive `pdfium-mac-arm64.tgz` | 72,741,609 | `d79776b7419e826b072bd867e381aeeb7559ed997d0fcea247924e03a679cf0f` |
| Original `libpdfium.a` | 284,909,840 | `5c08ecaf1e0009465a5d9e229400cde38941e6de8b4b12e14aeef978f074cc46` |
| Committed `lib/libpdfium.a` | 16,785,640 | `0802cb5442056b251d6677e94592e0be571b34850c70d4a777ee68c6e084af86` |

The archive was downloaded again from the URL in `README.md` during this
check; archive and original-library hashes matched the pinned values. The
committed archive is produced with `ZERO_AR_DATE=1 strip -S`, which makes the
result byte-for-byte reproducible. Without `ZERO_AR_DATE`, only the
`__.SYMDEF` member timestamp differs; all 1,019 member payloads are identical.

`fetch.sh` repeats the URL and all three hashes and exits non-zero on any
mismatch:

```sh
vendor/pdfium/fetch.sh
vendor/pdfium/fetch.sh --install
```

The linked ReleaseSafe binary is unchanged by this rebuild:
5,082,712 bytes, SHA-256
`9b54a98bb2ea13883df93e57ca711381daae9f3fd78fe1437a87fb4abe33fbe4`.

## Undefined-symbol audit

Commands:

```sh
nm -gU vendor/pdfium/lib/libpdfium.a | awk 'NF>=3 && $2 ~ /^[A-Z]$/ {print $3}' | sort -u > /tmp/defined
nm -gu vendor/pdfium/lib/libpdfium.a | grep -v ':$' | sed '/^$/d' | sort -u > /tmp/undef
comm -23 /tmp/undef /tmp/defined > /tmp/external
```

Counts:

- Defined global symbols: 17,154
- Unique undefined references inside the archive: 5,885 (these include
  references resolved by other archive members)
- External after archive resolution: 308

External symbols by family:

- libc++ / libc++abi: 103 (`std::` vtables, iostream/locale/mutex/condition
  variable, `operator new/delete`, `__cxa_*`, `__dynamic_cast`)
- libSystem C: 173 (malloc, stdio, pthread mutex/condvar, math, time, file I/O,
  `sysctl`, `signal`)
- CoreFoundation / CoreGraphics: 32 (`CFString*`, `CGBitmapContext*`,
  `CGContext*`, `CGFont*`)
- AppKit / Objective-C: 0
- Any other library family: 0

The link already proves resolution: `build.zig` adds only the PDFium archive,
libc++, and the CoreFoundation/CoreGraphics/Foundation/AppKit frameworks, and
`otool -L` on the binary lists only Apple system frameworks and
`libSystem`/`libobjc`.

## Network and process-launch check

The external list contains none of:

`socket`, `socketpair`, `connect`, `bind`, `listen`, `accept`, `getaddrinfo`,
`gethostbyname`, `gethostbyaddr`, `inet_pton`, `inet_ntop`, `send`, `sendto`,
`recv`, `recvfrom`, `setsockopt`, `getsockopt`, `shutdown`, `getifaddrs`,
`if_nametoindex`, `fork`, `vfork`, `execve`, `execv`, `execvp`, `execl`,
`execlp`, `execle`, `posix_spawn`, `posix_spawnp`, `system`, `popen`,
`pclose`, `daemon`, `setsid`, `kill`, `ptrace`, `waitpid`, `wait4`, `dlopen`,
`dlsym`, `dladdr`, `pthread_create`.

Names that look adjacent but are not process or network launch:

| Symbol | Archive object | What it is |
| --- | --- | --- |
| `_signal`, `_sigaction`, `_raise`, `_alarm` | `failure_signal_handler.o` | Abseil crash-handler setup and self-signal |
| `_pthread_sigmask` | `low_level_alloc.o` | Abseil signal-mask save/restore |
| `_sysctl`, `_sysctlbyname` | `sysinfo.o`, `cpu_detect.o`, `randen_detect.o` | CPU count and feature detection |
| `_backtrace_symbols` | `symbolize.o` | Abseil stack-trace symbolisation |
| `_remove` | `cmsio0.o` | lcms profile file removal API |
| `_open`, `_fopen`, `_readlink`, `_realpath` | file/font access objects | File and font lookup |

None of these creates a process, opens a socket, or loads a dynamic library.

## FPDF_GetVersion

The requested return value cannot be recorded because this build does not
provide the function. `fetch.sh` prints the probe result:

```text
FPDF_GetVersion: header=no symbol=no (no return value to record)
  version identity is pinned by the archive and library hashes
```

Direct checks:

```sh
$ grep -c FPDF_GetVersion <archive>/include/fpdfview.h
0
$ nm -gU <archive>/lib/libpdfium.a | grep FPDF_GetVersion
(no output)
$ nm -gU <archive>/lib/libpdfium.dylib | grep FPDF_GetVersion
(no output)
```

The header only declares `FPDF_GetLastError`. No `FPDF_GetVersion` call is
made from `src/pdfium.zig`, so nothing is silently omitted at runtime. Build
identity is pinned by the three hashes above plus the recorded
`args.static.gn` (V8 off, XFA off, complete static library, system libc++).
