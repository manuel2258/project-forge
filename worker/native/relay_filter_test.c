/*
 * Drives relay_filter.h from a file, for worker/test/forge_worker/relay_filter_e2e_test.exs:
 *
 *   relay_filter_test CHUNK < input
 *
 * Reads standard input in reads of at most CHUNK bytes (the way the relay's ReadFile cuts it),
 * writes what the filter passes on to standard output, and exits 3 when the close line was seen
 * and 0 when it was not. Built for the machine the suite runs on; forge-job.exe is not.
 */
#include <stdio.h>
#include <stdlib.h>

#include "relay_filter.h"

int main(int argc, char **argv) {
  if (argc != 2) return 2;
  size_t chunk = (size_t)atol(argv[1]);
  if (chunk == 0 || chunk > 65536) return 2;

  relay_filter f;
  relay_filter_init(&f);
  char in[65536];
  char out[65536 + RELAY_FILTER_SLACK];
  int closed = 0;
  size_t got;
  while (!closed && (got = fread(in, 1, chunk, stdin)) > 0) {
    size_t n = relay_filter_feed(&f, in, got, out, &closed);
    fwrite(out, 1, n, stdout);
  }
  if (!closed) {
    size_t n = relay_filter_finish(&f, out);
    fwrite(out, 1, n, stdout);
  }
  return closed ? 3 : 0;
}
