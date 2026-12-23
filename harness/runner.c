#define _GNU_SOURCE
#include <errno.h>
#include <signal.h>
#include <spawn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/time.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#ifdef __APPLE__
#include <libproc.h>
#include <sys/resource.h>
#endif

/*
 * runner: spawn one command, measure it precisely, print one JSON line on fd 3
 * (or stderr when fd 3 is closed).
 *
 *   runner [-s <sample_ms>] [-k <signal_after_ms>:<signo>] -- cmd args...
 *
 * Fields:
 *   wall_us      monotonic wall time from posix_spawn to reap
 *   user_us/sys_us  CPU time from wait4 rusage (microsecond resolution, includes
 *                reaped descendants)
 *   tree_maxrss_kb  ru_maxrss from wait4 (max over the process tree)
 *   self_peak_kb macOS: lifetime max phys_footprint of the direct child only
 *                Linux: VmHWM of the direct child only
 *   live_med_kb / live_max_kb  sampled RSS of the direct child while it runs
 *   minflt/majflt/nvcsw/nivcsw  page faults and context switches
 */

extern char **environ;

static uint64_t now_us(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (uint64_t)ts.tv_sec * 1000000ull + (uint64_t)ts.tv_nsec / 1000ull;
}

static long sample_rss_kb(pid_t pid) {
#ifdef __APPLE__
  struct rusage_info_v4 ri;
  if (proc_pid_rusage(pid, RUSAGE_INFO_V4, (rusage_info_t *)&ri) != 0) return -1;
  return (long)(ri.ri_resident_size / 1024);
#else
  char path[64];
  snprintf(path, sizeof path, "/proc/%d/statm", (int)pid);
  FILE *f = fopen(path, "r");
  if (!f) return -1;
  long size = 0, resident = 0;
  int ok = fscanf(f, "%ld %ld", &size, &resident);
  fclose(f);
  if (ok != 2) return -1;
  return resident * (sysconf(_SC_PAGESIZE) / 1024);
#endif
}

static long self_peak_kb(pid_t pid) {
#ifdef __APPLE__
  struct rusage_info_v4 ri;
  if (proc_pid_rusage(pid, RUSAGE_INFO_V4, (rusage_info_t *)&ri) != 0) return -1;
  return (long)(ri.ri_lifetime_max_phys_footprint / 1024);
#else
  char path[64];
  snprintf(path, sizeof path, "/proc/%d/status", (int)pid);
  FILE *f = fopen(path, "r");
  if (!f) return -1;
  char line[256];
  long hwm = -1;
  while (fgets(line, sizeof line, f)) {
    if (strncmp(line, "VmHWM:", 6) == 0) {
      hwm = strtol(line + 6, NULL, 10);
      break;
    }
  }
  fclose(f);
  return hwm;
#endif
}

static int cmp_long(const void *a, const void *b) {
  long x = *(const long *)a, y = *(const long *)b;
  return (x > y) - (x < y);
}

int main(int argc, char **argv) {
  long sample_ms = 0;
  long kill_after_ms = -1;
  int kill_sig = 0;
  int i = 1;
  for (; i < argc; i++) {
    if (strcmp(argv[i], "--") == 0) { i++; break; }
    if (strcmp(argv[i], "-s") == 0 && i + 1 < argc) { sample_ms = atol(argv[++i]); continue; }
    if (strcmp(argv[i], "-k") == 0 && i + 1 < argc) {
      char *spec = argv[++i];
      kill_after_ms = strtol(spec, &spec, 10);
      if (*spec == ':') kill_sig = atoi(spec + 1);
      continue;
    }
    fprintf(stderr, "runner: bad arg %s\n", argv[i]);
    return 2;
  }
  if (i >= argc) { fprintf(stderr, "runner: no command\n"); return 2; }

  FILE *out = fdopen(3, "w");
  if (!out) out = stderr;

  long samples[4096];
  int nsamples = 0;
  uint64_t t0 = now_us();
  pid_t pid;
  int rc = posix_spawn(&pid, argv[i], NULL, NULL, &argv[i], environ);
  if (rc != 0) { fprintf(stderr, "runner: spawn %s: %s\n", argv[i], strerror(rc)); return 127; }

  int killed = 0;
  siginfo_t info;
  if (sample_ms > 0 || kill_after_ms >= 0) {
    long tick_ms = sample_ms > 0 ? sample_ms : 5;
    if (kill_after_ms >= 0 && kill_after_ms < tick_ms) tick_ms = kill_after_ms > 0 ? kill_after_ms : 1;
    for (;;) {
      memset(&info, 0, sizeof info);
      if (waitid(P_PID, (id_t)pid, &info, WEXITED | WNOHANG | WNOWAIT) == 0 && info.si_pid == pid) break;
      uint64_t elapsed_ms = (now_us() - t0) / 1000;
      if (!killed && kill_after_ms >= 0 && (long)elapsed_ms >= kill_after_ms) {
        kill(pid, kill_sig);
        killed = 1;
      }
      if (sample_ms > 0 && nsamples < 4096) {
        long kb = sample_rss_kb(pid);
        if (kb > 0) samples[nsamples++] = kb;
      }
      struct timespec ts = { tick_ms / 1000, (tick_ms % 1000) * 1000000L };
      nanosleep(&ts, NULL);
    }
  } else {
    memset(&info, 0, sizeof info);
    while (waitid(P_PID, (id_t)pid, &info, WEXITED | WNOWAIT) != 0 && errno == EINTR) {}
  }
  uint64_t t1 = now_us();
  long peak = self_peak_kb(pid);

  int status = 0;
  struct rusage ru;
  memset(&ru, 0, sizeof ru);
  while (wait4(pid, &status, 0, &ru) < 0 && errno == EINTR) {}

#ifdef __APPLE__
  long tree_maxrss_kb = ru.ru_maxrss / 1024;
#else
  long tree_maxrss_kb = ru.ru_maxrss;
#endif
  long med = 0, mx = 0;
  if (nsamples > 0) {
    qsort(samples, (size_t)nsamples, sizeof(long), cmp_long);
    med = samples[nsamples / 2];
    mx = samples[nsamples - 1];
  }
  int code = WIFEXITED(status) ? WEXITSTATUS(status) : -1;
  int sig = WIFSIGNALED(status) ? WTERMSIG(status) : 0;
  fprintf(out,
          "{\"wall_us\":%llu,\"user_us\":%ld,\"sys_us\":%ld,\"tree_maxrss_kb\":%ld,"
          "\"self_peak_kb\":%ld,\"live_med_kb\":%ld,\"live_max_kb\":%ld,\"samples\":%d,"
          "\"minflt\":%ld,\"majflt\":%ld,\"nvcsw\":%ld,\"nivcsw\":%ld,\"code\":%d,\"signal\":%d}\n",
          (unsigned long long)(t1 - t0),
          (long)(ru.ru_utime.tv_sec * 1000000L + ru.ru_utime.tv_usec),
          (long)(ru.ru_stime.tv_sec * 1000000L + ru.ru_stime.tv_usec), tree_maxrss_kb, peak, med, mx,
          nsamples, ru.ru_minflt, ru.ru_majflt, ru.ru_nvcsw, ru.ru_nivcsw, code, sig);
  fflush(out);
  return code < 0 ? 128 + sig : code;
}
