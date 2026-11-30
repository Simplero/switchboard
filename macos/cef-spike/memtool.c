// memtool <pid>: every process that <pid> is responsible for (its children, and the WebKit XPC
// processes macOS starts for it), with resident memory and physical footprint (Activity Monitor's
// "Memory"), in MB. Totals at the end.
#include <libproc.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/resource.h>
extern int responsibility_get_pid_responsible_for_pid(pid_t);
int main(int argc, char** argv) {
  if (argc < 2) return 1;
  pid_t want = atoi(argv[1]);
  pid_t pids[8192];
  int n = proc_listallpids(pids, sizeof(pids)) ;
  double rss = 0, fp = 0;
  for (int i = 0; i < n; i++) {
    pid_t p = pids[i];
    if (p <= 0) continue;
    if (p != want && responsibility_get_pid_responsible_for_pid(p) != want) continue;
    struct rusage_info_v4 ri;
    if (proc_pid_rusage(p, RUSAGE_INFO_V4, (rusage_info_t*)&ri) != 0) continue;
    struct proc_taskinfo ti;
    double r = 0;
    if (proc_pidinfo(p, PROC_PIDTASKINFO, 0, &ti, sizeof(ti)) == sizeof(ti)) r = ti.pti_resident_size / 1048576.0;
    char name[PROC_PIDPATHINFO_MAXSIZE] = "";
    proc_pidpath(p, name, sizeof(name));
    double f = ri.ri_phys_footprint / 1048576.0;
    printf("%6d %8.1f %8.1f %s\n", p, r, f, name);
    rss += r; fp += f;
  }
  printf("TOTAL rss=%.1f footprint=%.1f\n", rss, fp);
  return 0;
}
