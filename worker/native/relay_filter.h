/*
 * The relay's line filter (docs/design/worker-windows.md § The process tree): plain C with no
 * Win32 in it, so that the suite can build it for the machine it runs on and hold it
 * (worker/test/forge_worker/relay_filter_e2e_test.exs). forge_job.c includes it.
 *
 * `forge-job.exe run --relay` copies the worker's input to the child's. The worker ends a
 * conversation's input by writing one line, RELAY_CLOSE_LINE, which the Linux wrapper's read loop
 * stops on; here this filter does: the line is **not passed on**, and `closed` says the child's
 * input is to end. Every other byte goes through unchanged, in order, whatever way the input
 * was cut into reads. A line that only begins like the sentinel is held back until it is known
 * not to be one, and passed on whole; so is what is held when the input ends.
 */
#ifndef FORGE_RELAY_FILTER_H
#define FORGE_RELAY_FILTER_H

#include <stddef.h>
#include <string.h>

#define RELAY_CLOSE_LINE "__FORGE_CLOSE__"
#define RELAY_CLOSE_LEN (sizeof(RELAY_CLOSE_LINE) - 1)
/* What the output may hold beyond the input's length: the sentinel's bytes held back, and a CR. */
#define RELAY_FILTER_SLACK (RELAY_CLOSE_LEN + 2)

typedef struct {
  size_t matched; /* bytes of the sentinel matched on the current line; held back, not yet passed on */
  int diverged;   /* the current line is not the sentinel: its bytes are passed on as they come */
  int cr;         /* the sentinel and a CR have been seen: only the LF can end the line now */
} relay_filter;

static void relay_filter_init(relay_filter *f) {
  f->matched = 0;
  f->diverged = 0;
  f->cr = 0;
}

/* Feeds `n` bytes from `in`; writes what is to be passed on to `out`, which must hold n +
 * RELAY_FILTER_SLACK bytes, and returns its length. Sets *closed and stops reading `in` when the
 * sentinel line is complete (the bytes after it are not looked at). */
static size_t relay_filter_feed(relay_filter *f, const char *in, size_t n, char *out, int *closed) {
  size_t w = 0;
  *closed = 0;
  for (size_t i = 0; i < n; i++) {
    char b = in[i];
    if (f->diverged) {
      out[w++] = b;
      if (b == '\n') f->diverged = 0; /* a new line begins */
    } else if (f->cr) {
      if (b == '\n') {
        *closed = 1;
        return w;
      }
      /* A CR not followed by LF (LF returned above): the line was not the sentinel; pass on what
       * was held. The line goes on, so its bytes are passed on as they come. */
      memcpy(out + w, RELAY_CLOSE_LINE, RELAY_CLOSE_LEN);
      w += RELAY_CLOSE_LEN;
      out[w++] = '\r';
      out[w++] = b;
      f->matched = 0;
      f->cr = 0;
      f->diverged = 1;
    } else if (f->matched < RELAY_CLOSE_LEN) {
      if (b == RELAY_CLOSE_LINE[f->matched]) {
        f->matched++;
      } else {
        memcpy(out + w, RELAY_CLOSE_LINE, f->matched);
        w += f->matched;
        out[w++] = b;
        f->matched = 0;
        f->diverged = (b != '\n');
      }
    } else if (b == '\n') {
      *closed = 1;
      return w;
    } else if (b == '\r') {
      f->cr = 1;
    } else {
      memcpy(out + w, RELAY_CLOSE_LINE, RELAY_CLOSE_LEN);
      w += RELAY_CLOSE_LEN;
      out[w++] = b;
      f->matched = 0;
      f->diverged = 1;
    }
  }
  return w;
}

/* The input ended: what is still held is passed on (it was not a whole sentinel line). A line that
 * has diverged holds nothing (every path that sets `diverged` has cleared `matched` and `cr`), so
 * there is no need to ask. */
static size_t relay_filter_finish(relay_filter *f, char *out) {
  size_t w = 0;
  if (f->matched > 0 || f->cr) {
    memcpy(out, RELAY_CLOSE_LINE, f->matched);
    w = f->matched;
    if (f->cr) out[w++] = '\r';
  }
  f->matched = 0;
  f->cr = 0;
  return w;
}

#endif
