#include <stdio.h>
#include <string.h>
#include "spinel_mrbgem/acc.h"

enum { N = 100000 };

int main(void) {
  int bad = 0;
  acc_init();
  for (int i = 1; i <= N; i++) {
    double sum;
    if (acc_Acc_add(0, 1.0, &sum) || sum != i) bad++;
    if (i % 100 == 0) {
      char want[64];
      const char *s;
      size_t n;
      snprintf(want, sizeof want, "slot 0: %.1f", (double)i);
      if (acc_Acc_label(0, &s, &n) || n != strlen(want) || memcmp(s, want, n)) bad++;
    }
  }
  double sum = -1, past;
  acc_Acc_at(0, &sum);
  int raised = acc_Acc_at(9, &past);
  printf("sum %.1f bad %d\n", sum, bad);
  printf("past the end %d %s\n", raised, acc_error_class());
  return 0;
}
