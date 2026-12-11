/*
 * forge-job.exe: the Windows worker's one native helper (docs/design/worker-windows.md).
 *
 * Six subcommands, one file and one header, Win32 only. The worker is Elixir and Erlang has no Windows
 * process-tree primitive: a port kills the program it started and nothing that program started.
 * This is what closes the tree, and it is also how the worker's own core limit is set and how
 * its CPU, memory and disk are read.
 *
 *   run [--cores N] [--stdout FILE] [--stderr FILE] [--stdin FILE | --relay] --parent PID
 *       -- EXE [ARGS...]
 *       Runs EXE inside a Job Object that kills everything in it when the object closes, and
 *       closes it when EXE ends or when the process PID does. Exits with EXE's status.
 *   affinity PID N       limits process PID to the first N logical processors
 *   stats DIR            one line of integers: the machine's CPU times, memory and DIR's disk
 *   alive PID            prints "alive" (exit 0) or "gone" (exit 1)
 *   mask                 prints this process's affinity mask and how many processors it holds
 *   version              prints "forge-job 1"
 *
 * Exit statuses of its own: 127 EXE was not found, 126 it could not be started, 2 usage, 1
 * anything else. Every message is `forge-job: <what>` on stderr. It is built by the gate with
 * -Wall -Wextra -Werror (`bin/check`) and cannot be run there: the self test runs it on the PC.
 */

#ifndef _WIN32_WINNT
#define _WIN32_WINNT 0x0A00
#endif
#ifndef UNICODE
#define UNICODE
#endif
#ifndef _UNICODE
#define _UNICODE
#endif
#define WIN32_LEAN_AND_MEAN

#include <windows.h>
#include <shellapi.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>

#include "relay_filter.h"

#define EXIT_NOT_FOUND 127
#define EXIT_NOT_STARTED 126
#define EXIT_USAGE 2
#define EXIT_FAILED 1

/* Messages ---------------------------------------------------------------------------------- */

/* Where a failure before the program has started is also written: the job's own log (`--stdout`, or
 * `--stderr` when only that is given), so that a command that could not even start shows *why* in its
 * log and not an empty one with an exit status. The helper's stderr is the port's, which nothing
 * reads. Cleared once the program is running, when the file is the program's. */
static const wchar_t *g_note_file = NULL;

/* Appends `src` to `dst` (of `cap` bytes), cut short rather than overrun. */
static void cat(char *dst, size_t cap, const char *src) {
  size_t len = strlen(dst);
  if (len + 1 >= cap) return;
  size_t room = cap - len - 1;
  size_t n = strlen(src);
  if (n > room) n = room;
  memcpy(dst + len, src, n);
  dst[len + n] = 0;
}

static void cat_utf8(char *dst, size_t cap, const wchar_t *w) {
  size_t len = strlen(dst);
  if (len + 1 >= cap) return;
  /* A cut-short conversion fails and adds nothing, which is the better of the two. */
  if (WideCharToMultiByte(CP_UTF8, 0, w, -1, dst + len, (int)(cap - len), NULL, NULL) <= 0) {
    dst[len] = 0;
  }
}

/* `forge-job: what [detail][: the system's words for err]`; returns code so a caller can
 * `return fail(...)`. */
static int fail(int code, const char *what, const wchar_t *detail, DWORD err) {
  char msg[4096];
  msg[0] = 0;
  cat(msg, sizeof msg, "forge-job: ");
  cat(msg, sizeof msg, what);
  if (detail != NULL) {
    cat(msg, sizeof msg, " ");
    cat_utf8(msg, sizeof msg, detail);
  }
  if (err != 0) {
    wchar_t *text = NULL;
    DWORD n = FormatMessageW(
        FORMAT_MESSAGE_ALLOCATE_BUFFER | FORMAT_MESSAGE_FROM_SYSTEM | FORMAT_MESSAGE_IGNORE_INSERTS,
        NULL, err, 0, (LPWSTR)&text, 0, NULL);
    cat(msg, sizeof msg, ": ");
    if (n > 0 && text != NULL) {
      while (n > 0 && (text[n - 1] == L'\r' || text[n - 1] == L'\n' || text[n - 1] == L' ')) {
        text[--n] = 0;
      }
      cat_utf8(msg, sizeof msg, text);
    } else {
      char code_text[32];
      snprintf(code_text, sizeof code_text, "error %lu", (unsigned long)err);
      cat(msg, sizeof msg, code_text);
    }
    if (text != NULL) LocalFree(text);
  }
  cat(msg, sizeof msg, "\n");
  fputs(msg, stderr);
  fflush(stderr);
  if (g_note_file != NULL) {
    HANDLE h = CreateFileW(g_note_file, FILE_APPEND_DATA, FILE_SHARE_READ | FILE_SHARE_WRITE, NULL,
                           OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
    if (h != INVALID_HANDLE_VALUE) {
      DWORD wrote = 0;
      WriteFile(h, msg, (DWORD)strlen(msg), &wrote, NULL);
      CloseHandle(h);
    }
  }
  return code;
}

static int usage(void) {
  return fail(EXIT_USAGE,
              "usage: forge-job run [--cores N] [--stdout FILE] [--stderr FILE] "
              "[--stdin FILE | --relay] --parent PID -- EXE [ARGS...] | affinity PID N | "
              "stats DIR | alive PID | mask | version",
              NULL, 0);
}

/* Small helpers ----------------------------------------------------------------------------- */

static int parse_uint(const wchar_t *s, unsigned long *out) {
  wchar_t *end = NULL;
  if (s == NULL || *s < L'0' || *s > L'9') return 0;
  unsigned long v = wcstoul(s, &end, 10);
  if (end == s || *end != 0) return 0;
  *out = v;
  return 1;
}

static DWORD logical_count(void) {
  SYSTEM_INFO si;
  memset(&si, 0, sizeof si);
  GetSystemInfo(&si);
  return si.dwNumberOfProcessors;
}

/* The first n logical processors as an affinity mask; n at or past the word's width is all. */
static ULONG_PTR first_cores_mask(DWORD n) {
  const DWORD bits = (DWORD)(sizeof(ULONG_PTR) * 8);
  if (n >= bits) return ~(ULONG_PTR)0;
  return (((ULONG_PTR)1) << n) - 1;
}

typedef struct {
  wchar_t *p;
  size_t len;
  size_t cap;
} wbuf;

static int wb_put(wbuf *b, wchar_t c) {
  if (b->len + 2 > b->cap) {
    size_t nc = b->cap != 0 ? b->cap * 2 : 256;
    wchar_t *np = (wchar_t *)realloc(b->p, nc * sizeof(wchar_t));
    if (np == NULL) return 0;
    b->p = np;
    b->cap = nc;
  }
  b->p[b->len++] = c;
  b->p[b->len] = 0;
  return 1;
}

static int wb_puts(wbuf *b, const wchar_t *s) {
  for (; *s != 0; s++) {
    if (!wb_put(b, *s)) return 0;
  }
  return 1;
}

/* One argument quoted so that CommandLineToArgvW (and the C runtime) read back exactly it: the
 * inverse of that parser, with backslashes doubled only where a quote follows them. */
static int wb_quote_arg(wbuf *b, const wchar_t *a) {
  /* `* ? [` are quoted too: Git for Windows' bash is an MSYS program, and the MSYS runtime globs an
   * unquoted argument when it was not started by another MSYS program (`*.cs` would become the file
   * names of the directory). Quoted, it is one argument; to any other program the quotes are removed
   * by the same rules and change nothing. */
  if (*a != 0 && wcspbrk(a, L" \t\n\v\"*?[") == NULL) return wb_puts(b, a);
  if (!wb_put(b, L'"')) return 0;
  for (;;) {
    size_t slashes = 0;
    while (*a == L'\\') {
      a++;
      slashes++;
    }
    if (*a == 0) {
      for (size_t i = 0; i < slashes * 2; i++) {
        if (!wb_put(b, L'\\')) return 0;
      }
      break;
    }
    if (*a == L'"') {
      for (size_t i = 0; i < slashes * 2 + 1; i++) {
        if (!wb_put(b, L'\\')) return 0;
      }
      if (!wb_put(b, L'"')) return 0;
    } else {
      for (size_t i = 0; i < slashes; i++) {
        if (!wb_put(b, L'\\')) return 0;
      }
      if (!wb_put(b, *a)) return 0;
    }
    a++;
  }
  return wb_put(b, L'"');
}

/* A handle a child may inherit. */
static HANDLE open_inheritable(const wchar_t *path, DWORD access, DWORD disposition) {
  SECURITY_ATTRIBUTES sa;
  memset(&sa, 0, sizeof sa);
  sa.nLength = sizeof sa;
  sa.bInheritHandle = TRUE;
  return CreateFileW(path, access, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, &sa,
                     disposition, FILE_ATTRIBUTE_NORMAL, NULL);
}

/* A file the child writes its output to, kept as it is and added to.
 *
 * **Opened for writing, not for appending only.** A handle with FILE_APPEND_DATA and no
 * FILE_WRITE_DATA always appends and is what a native program wants, but the MSYS2 and Cygwin
 * programs that Git for Windows ships (its bash, usr\bin\echo.exe) read its access mask and take
 * it for a read-only file: every write ended with "write error: Bad file descriptor". With
 * GENERIC_WRITE they write, at the handle's position, so the position is moved to the end once
 * here. That is where an append-only handle would have written, and the one handle the two streams
 * of a command share (below) keeps them from overwriting each other. What a handle at a position
 * does not do is follow the file back if the job truncates it: the next write lands where it left
 * off, with zeros before it.
 *
 * The worker writes to such a file before the helper starts and after it has ended, never while a
 * job runs (ForgeWorker.Job.Command before, ForgeWorker.Link after), so nothing else's position is
 * in play. */
static HANDLE open_log(const wchar_t *path) {
  HANDLE h = open_inheritable(path, GENERIC_WRITE | FILE_READ_ATTRIBUTES, OPEN_ALWAYS);
  if (h == INVALID_HANDLE_VALUE) return h;
  LARGE_INTEGER zero;
  zero.QuadPart = 0;
  if (!SetFilePointerEx(h, zero, NULL, FILE_END)) {
    DWORD e = GetLastError();
    CloseHandle(h);
    SetLastError(e);
    return INVALID_HANDLE_VALUE;
  }
  return h;
}

/* Whether two open handles are one file: the volume and the index NTFS gives it. */
static int same_file(HANDLE a, HANDLE b) {
  BY_HANDLE_FILE_INFORMATION x, y;
  if (!GetFileInformationByHandle(a, &x) || !GetFileInformationByHandle(b, &y)) return 0;
  return x.dwVolumeSerialNumber == y.dwVolumeSerialNumber && x.nFileIndexHigh == y.nFileIndexHigh &&
         x.nFileIndexLow == y.nFileIndexLow;
}

/* This process's own standard handle as one a child may inherit, or NUL when it has none. */
static HANDLE inheritable_std(DWORD which) {
  HANDLE h = GetStdHandle(which);
  HANDLE copy = NULL;
  if (h != NULL && h != INVALID_HANDLE_VALUE &&
      DuplicateHandle(GetCurrentProcess(), h, GetCurrentProcess(), &copy, 0, TRUE,
                      DUPLICATE_SAME_ACCESS)) {
    return copy;
  }
  return open_inheritable(L"NUL", which == STD_INPUT_HANDLE ? GENERIC_READ : GENERIC_WRITE,
                          OPEN_EXISTING);
}

/* run --------------------------------------------------------------------------------------- */

typedef struct {
  unsigned long cores; /* 0: no limit */
  const wchar_t *out;
  const wchar_t *err;
  const wchar_t *in;
  int relay;
  unsigned long parent;
  int have_parent;
  int exe_index; /* index in argv of EXE */
} run_opts;

/* Feeds the helper's own stdin to the child's until it ends, or until the worker writes the close
 * line (relay_filter.h: the line is not passed on), then closes the child's end so the child sees
 * the end of its input. */
static DWORD WINAPI relay_main(LPVOID arg) {
  HANDLE in = GetStdHandle(STD_INPUT_HANDLE);
  HANDLE out = (HANDLE)arg;
  char buf[8192];
  char pass[sizeof buf + RELAY_FILTER_SLACK];
  relay_filter filter;
  relay_filter_init(&filter);
  int ok = (in != NULL && in != INVALID_HANDLE_VALUE);
  int closed = 0;
  while (ok && !closed) {
    DWORD got = 0;
    DWORD off = 0;
    if (!ReadFile(in, buf, (DWORD)sizeof buf, &got, NULL) || got == 0) break;
    size_t n = relay_filter_feed(&filter, buf, got, pass, &closed);
    while (off < n) {
      DWORD wrote = 0;
      if (!WriteFile(out, pass + off, (DWORD)(n - off), &wrote, NULL) || wrote == 0) {
        ok = 0;
        break;
      }
      off += wrote;
    }
  }
  if (ok && !closed) {
    /* The input ended: what was held back was not a whole close line. */
    size_t n = relay_filter_finish(&filter, pass);
    DWORD wrote = 0;
    if (n > 0) WriteFile(out, pass, (DWORD)n, &wrote, NULL);
  }
  CloseHandle(out);
  return 0;
}

static int parse_run(int argc, wchar_t **argv, run_opts *o) {
  memset(o, 0, sizeof *o);
  o->exe_index = -1;
  for (int i = 2; i < argc; i++) {
    const wchar_t *a = argv[i];
    if (wcscmp(a, L"--") == 0) {
      o->exe_index = i + 1;
      break;
    } else if (wcscmp(a, L"--relay") == 0) {
      o->relay = 1;
    } else if (i + 1 < argc && wcscmp(a, L"--cores") == 0) {
      if (!parse_uint(argv[++i], &o->cores) || o->cores == 0) return 0;
    } else if (i + 1 < argc && wcscmp(a, L"--parent") == 0) {
      if (!parse_uint(argv[++i], &o->parent)) return 0;
      o->have_parent = 1;
    } else if (i + 1 < argc && wcscmp(a, L"--stdout") == 0) {
      o->out = argv[++i];
    } else if (i + 1 < argc && wcscmp(a, L"--stderr") == 0) {
      o->err = argv[++i];
    } else if (i + 1 < argc && wcscmp(a, L"--stdin") == 0) {
      o->in = argv[++i];
    } else {
      return 0;
    }
  }
  if (o->exe_index < 0 || o->exe_index >= argc) return 0;
  if (!o->have_parent) return 0;
  if (o->in != NULL && o->relay) return 0;
  return 1;
}

static int cmd_run(int argc, wchar_t **argv) {
  run_opts o;
  if (!parse_run(argc, argv, &o)) return usage();
  g_note_file = o.out != NULL ? o.out : o.err;

  /* The parent first: one already gone leaves nobody to report to, and nothing is started. */
  HANDLE parent = OpenProcess(SYNCHRONIZE, FALSE, (DWORD)o.parent);
  if (parent == NULL) return fail(EXIT_FAILED, "the parent process is gone", NULL, 0);

  /* **A bare name is looked for on PATH and nowhere else.** SearchPathW with no path searches the
   * current directory first, which is the job's checkout: a `claude.exe` or `powershell.exe` at
   * the repository's root would run in place of the real one, with the job's credential in its
   * environment, and on Linux the name is resolved through the allowlisted PATH, never the working
   * directory. A name with a directory in it is the caller's own path and is left as it is. */
  wchar_t found[32768];
  wchar_t pathv[32768];
  const wchar_t *search = NULL;
  if (wcspbrk(argv[o.exe_index], L"\\/:") == NULL) {
    DWORD plen = GetEnvironmentVariableW(L"PATH", pathv, (DWORD)(sizeof pathv / sizeof pathv[0]));
    if (plen == 0 || plen >= (DWORD)(sizeof pathv / sizeof pathv[0])) {
      return fail(EXIT_NOT_FOUND, "program not found:", argv[o.exe_index], 0);
    }
    search = pathv;
  }
  DWORD flen = SearchPathW(search, argv[o.exe_index], L".exe",
                           (DWORD)(sizeof found / sizeof found[0]), found, NULL);
  if (flen == 0 || flen >= (DWORD)(sizeof found / sizeof found[0])) {
    return fail(EXIT_NOT_FOUND, "program not found:", argv[o.exe_index], 0);
  }

  wbuf cmd;
  memset(&cmd, 0, sizeof cmd);
  for (int i = o.exe_index; i < argc; i++) {
    if ((i > o.exe_index && !wb_put(&cmd, L' ')) || !wb_quote_arg(&cmd, argv[i])) {
      return fail(EXIT_FAILED, "out of memory", NULL, 0);
    }
  }
  if (cmd.len >= 32767) return fail(EXIT_NOT_STARTED, "the command line is too long", NULL, 0);

  /* The Job Object: everything the child starts joins it, and closing it kills them all. */
  HANDLE job = CreateJobObjectW(NULL, NULL);
  if (job == NULL) return fail(EXIT_FAILED, "cannot create the job object", NULL, GetLastError());
  JOBOBJECT_EXTENDED_LIMIT_INFORMATION li;
  memset(&li, 0, sizeof li);
  li.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
  if (o.cores != 0) {
    DWORD n = (DWORD)o.cores;
    DWORD have = logical_count();
    if (n > have) n = have;
    li.BasicLimitInformation.LimitFlags |= JOB_OBJECT_LIMIT_AFFINITY;
    li.BasicLimitInformation.Affinity = first_cores_mask(n);
  }
  if (!SetInformationJobObject(job, JobObjectExtendedLimitInformation, &li, sizeof li)) {
    return fail(EXIT_FAILED, "cannot set the job object's limits", NULL, GetLastError());
  }

  /* The child's three standard handles, and only those: a handle list keeps it from inheriting
   * whatever else this process holds. */
  HANDLE hin = NULL;
  HANDLE hout = NULL;
  HANDLE herr = NULL;
  HANDLE relay_write = NULL;
  if (o.relay) {
    SECURITY_ATTRIBUTES sa;
    HANDLE r = NULL;
    memset(&sa, 0, sizeof sa);
    sa.nLength = sizeof sa;
    sa.bInheritHandle = TRUE;
    if (!CreatePipe(&r, &relay_write, &sa, 0)) {
      return fail(EXIT_FAILED, "cannot create a pipe", NULL, GetLastError());
    }
    /* Only the read end goes to the child; the write end is ours, or it would never see the end. */
    if (!SetHandleInformation(relay_write, HANDLE_FLAG_INHERIT, 0)) {
      return fail(EXIT_FAILED, "cannot set a pipe's inheritance", NULL, GetLastError());
    }
    hin = r;
  } else if (o.in != NULL) {
    hin = open_inheritable(o.in, GENERIC_READ, OPEN_EXISTING);
    if (hin == INVALID_HANDLE_VALUE) {
      return fail(EXIT_FAILED, "cannot open the input file", o.in, GetLastError());
    }
  } else {
    hin = open_inheritable(L"NUL", GENERIC_READ, OPEN_EXISTING);
    if (hin == INVALID_HANDLE_VALUE) {
      return fail(EXIT_FAILED, "cannot open NUL", NULL, GetLastError());
    }
  }

  int own_err = 1;
  if (o.out != NULL) {
    hout = open_log(o.out);
    if (hout == INVALID_HANDLE_VALUE) {
      return fail(EXIT_FAILED, "cannot open the output file", o.out, GetLastError());
    }
  } else {
    hout = inheritable_std(STD_OUTPUT_HANDLE);
  }
  if (o.err != NULL) {
    herr = open_log(o.err);
    if (herr == INVALID_HANDLE_VALUE) {
      return fail(EXIT_FAILED, "cannot open the error file", o.err, GetLastError());
    }
    if (o.out != NULL && same_file(hout, herr)) {
      /* `--stdout F --stderr F` is `> F 2>&1`: one handle, so one position. Two handles with a
       * position each would write over each other. */
      CloseHandle(herr);
      herr = hout;
      own_err = 0;
    }
  } else if (o.out != NULL) {
    herr = hout; /* one file takes both streams */
    own_err = 0;
  } else {
    herr = inheritable_std(STD_ERROR_HANDLE);
  }
  if (hin == INVALID_HANDLE_VALUE || hout == INVALID_HANDLE_VALUE || herr == INVALID_HANDLE_VALUE) {
    return fail(EXIT_FAILED, "cannot prepare the standard handles", NULL, GetLastError());
  }

  /* The handle list may not hold one handle twice. */
  HANDLE list[3];
  DWORD nlist = 0;
  list[nlist++] = hin;
  if (hout != hin) list[nlist++] = hout;
  if (herr != hin && herr != hout) list[nlist++] = herr;

  SIZE_T asize = 0;
  InitializeProcThreadAttributeList(NULL, 1, 0, &asize); /* fails by design: it sizes the list */
  if (asize == 0) return fail(EXIT_FAILED, "cannot size the attribute list", NULL, GetLastError());
  LPPROC_THREAD_ATTRIBUTE_LIST attrs =
      (LPPROC_THREAD_ATTRIBUTE_LIST)HeapAlloc(GetProcessHeap(), 0, asize);
  if (attrs == NULL) return fail(EXIT_FAILED, "out of memory", NULL, 0);
  if (!InitializeProcThreadAttributeList(attrs, 1, 0, &asize)) {
    return fail(EXIT_FAILED, "cannot build the attribute list", NULL, GetLastError());
  }
  if (!UpdateProcThreadAttribute(attrs, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST, list,
                                 nlist * sizeof(HANDLE), NULL, NULL)) {
    return fail(EXIT_FAILED, "cannot restrict the inherited handles", NULL, GetLastError());
  }

  STARTUPINFOEXW si;
  PROCESS_INFORMATION pi;
  memset(&si, 0, sizeof si);
  memset(&pi, 0, sizeof pi);
  si.StartupInfo.cb = sizeof si;
  si.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
  si.StartupInfo.hStdInput = hin;
  si.StartupInfo.hStdOutput = hout;
  si.StartupInfo.hStdError = herr;
  si.lpAttributeList = attrs;

  /* Suspended, so that it is in the job before it runs a single instruction and nothing it starts
   * can have escaped. No console window of its own: a GUI program is unaffected. */
  if (!CreateProcessW(found, cmd.p, NULL, NULL, TRUE,
                      CREATE_SUSPENDED | CREATE_NO_WINDOW | EXTENDED_STARTUPINFO_PRESENT, NULL,
                      NULL, &si.StartupInfo, &pi)) {
    DWORD e = GetLastError();
    return fail(e == ERROR_FILE_NOT_FOUND || e == ERROR_PATH_NOT_FOUND ? EXIT_NOT_FOUND
                                                                       : EXIT_NOT_STARTED,
                "cannot start", argv[o.exe_index], e);
  }
  DeleteProcThreadAttributeList(attrs);
  HeapFree(GetProcessHeap(), 0, attrs);

  if (!AssignProcessToJobObject(job, pi.hProcess)) {
    DWORD e = GetLastError();
    TerminateProcess(pi.hProcess, 1);
    return fail(EXIT_NOT_STARTED, "cannot put the program in its job object", NULL, e);
  }

  /* The child has its own copies now; ours would only keep a pipe or a file open. */
  CloseHandle(hin);
  if (hout != hin) CloseHandle(hout);
  if (own_err) CloseHandle(herr);

  if (relay_write != NULL) {
    HANDLE t = CreateThread(NULL, 0, relay_main, relay_write, 0, NULL);
    if (t == NULL) {
      /* No relay: close the write end so the child sees the end of its input at once. */
      CloseHandle(relay_write);
    } else {
      CloseHandle(t);
    }
  }

  if (ResumeThread(pi.hThread) == (DWORD)-1) {
    DWORD e = GetLastError();
    TerminateJobObject(job, 1);
    return fail(EXIT_NOT_STARTED, "cannot resume the program", NULL, e);
  }
  CloseHandle(pi.hThread);
  g_note_file = NULL; /* running: the file is the program's now */

  HANDLE waits[2];
  waits[0] = pi.hProcess;
  waits[1] = parent;
  DWORD which = WaitForMultipleObjects(2, waits, FALSE, INFINITE);

  int status = EXIT_FAILED;
  if (which == WAIT_OBJECT_0) {
    DWORD code = 0;
    if (GetExitCodeProcess(pi.hProcess, &code)) status = (int)code;
  }
  /* Whatever ended it, nothing it started stays: this is the whole of the helper's purpose. */
  TerminateJobObject(job, 1);
  CloseHandle(job);
  return status;
}

/* affinity, stats, alive, mask -------------------------------------------------------------- */

static int cmd_affinity(int argc, wchar_t **argv) {
  unsigned long pid = 0;
  unsigned long n = 0;
  if (argc != 4 || !parse_uint(argv[2], &pid) || !parse_uint(argv[3], &n) || n == 0) {
    return usage();
  }
  DWORD have = logical_count();
  if (n > have) {
    fprintf(stderr, "forge-job: %lu is above the machine's %lu logical processors\n", n,
            (unsigned long)have);
    return EXIT_FAILED;
  }
  HANDLE p = OpenProcess(PROCESS_SET_INFORMATION | PROCESS_QUERY_INFORMATION, FALSE, (DWORD)pid);
  if (p == NULL) return fail(EXIT_FAILED, "cannot open the process", NULL, GetLastError());
  if (!SetProcessAffinityMask(p, first_cores_mask((DWORD)n))) {
    DWORD e = GetLastError();
    CloseHandle(p);
    return fail(EXIT_FAILED, "cannot set the affinity", NULL, e);
  }
  CloseHandle(p);
  return 0;
}

static unsigned long long filetime_value(FILETIME ft) {
  ULARGE_INTEGER u;
  u.LowPart = ft.dwLowDateTime;
  u.HighPart = ft.dwHighDateTime;
  return (unsigned long long)u.QuadPart;
}

static int cmd_stats(int argc, wchar_t **argv) {
  if (argc != 3) return usage();
  FILETIME idle;
  FILETIME kernel;
  FILETIME user;
  if (!GetSystemTimes(&idle, &kernel, &user)) {
    return fail(EXIT_FAILED, "cannot read the CPU times", NULL, GetLastError());
  }
  MEMORYSTATUSEX mem;
  memset(&mem, 0, sizeof mem);
  mem.dwLength = sizeof mem;
  if (!GlobalMemoryStatusEx(&mem)) {
    return fail(EXIT_FAILED, "cannot read the memory", NULL, GetLastError());
  }
  ULARGE_INTEGER avail;
  ULARGE_INTEGER total;
  ULARGE_INTEGER free_bytes;
  memset(&avail, 0, sizeof avail);
  memset(&total, 0, sizeof total);
  memset(&free_bytes, 0, sizeof free_bytes);
  if (!GetDiskFreeSpaceExW(argv[2], &avail, &total, &free_bytes)) {
    return fail(EXIT_FAILED, "cannot read the disk of", argv[2], GetLastError());
  }
  printf("%llu %llu %llu %llu %llu %llu %llu\n", filetime_value(idle), filetime_value(kernel),
         filetime_value(user), (unsigned long long)mem.ullTotalPhys,
         (unsigned long long)mem.ullAvailPhys, (unsigned long long)total.QuadPart,
         (unsigned long long)avail.QuadPart);
  return 0;
}

static int cmd_alive(int argc, wchar_t **argv) {
  unsigned long pid = 0;
  if (argc != 3 || !parse_uint(argv[2], &pid)) return usage();
  HANDLE p = OpenProcess(SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION, FALSE, (DWORD)pid);
  if (p == NULL) {
    /* A process that exists but is not ours to open is alive; one that does not exist is gone. */
    if (GetLastError() == ERROR_ACCESS_DENIED) {
      puts("alive");
      return 0;
    }
    puts("gone");
    return 1;
  }
  /* A process that has ended can still be opened while something holds a handle to it. */
  DWORD r = WaitForSingleObject(p, 0);
  CloseHandle(p);
  if (r == WAIT_TIMEOUT) {
    puts("alive");
    return 0;
  }
  puts("gone");
  return 1;
}

static int cmd_mask(void) {
  DWORD_PTR process_mask = 0;
  DWORD_PTR system_mask = 0;
  if (!GetProcessAffinityMask(GetCurrentProcess(), &process_mask, &system_mask)) {
    return fail(EXIT_FAILED, "cannot read the affinity", NULL, GetLastError());
  }
  int bits = 0;
  for (DWORD_PTR m = process_mask; m != 0; m >>= 1) {
    if ((m & 1) != 0) bits++;
  }
  printf("%llu %d\n", (unsigned long long)process_mask, bits);
  return 0;
}

int main(void) {
  int argc = 0;
  LPWSTR *argv = CommandLineToArgvW(GetCommandLineW(), &argc);
  if (argv == NULL) return fail(EXIT_FAILED, "cannot read the command line", NULL, GetLastError());
  if (argc < 2) return usage();

  if (wcscmp(argv[1], L"run") == 0) return cmd_run(argc, argv);
  if (wcscmp(argv[1], L"affinity") == 0) return cmd_affinity(argc, argv);
  if (wcscmp(argv[1], L"stats") == 0) return cmd_stats(argc, argv);
  if (wcscmp(argv[1], L"alive") == 0) return cmd_alive(argc, argv);
  if (wcscmp(argv[1], L"mask") == 0 && argc == 2) return cmd_mask();
  if (wcscmp(argv[1], L"version") == 0 && argc == 2) {
    puts("forge-job 1");
    return 0;
  }
  return usage();
}
