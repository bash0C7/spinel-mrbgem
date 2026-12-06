#include <stdio.h>
#include "spinel_mrbgem/calc.h"
static void raised(const char *label, int r) {
  printf("%s raised %d %s: %s\n", label, r, calc_error_class(), calc_error_message());
}
int main(void) {
  intptr_t i; double d; bool b; const char *s; size_t n;
  calc_init();
  int r = calc_Calc_add(40, 2, &i); printf("add %d %ld\n", r, (long)i);
  r = calc_Calc_half(3.0, &d); printf("half %d %g\n", r, d);
  r = calc_Calc_greet("world", 5, &s, &n); printf("greet %d %.*s\n", r, (int)n, s);
  r = calc_Calc_even_p(4, &b); printf("even? %d %d\n", r, b);
  raised("check", calc_Calc_check(-1, &i));
  r = calc_Calc_check(7, &i); printf("check %d %ld [%s] [%s]\n", r, (long)i, calc_error_class(), calc_error_message());
  r = calc_Calc_nully(&s, &n); printf("nully %d %d %d\n", r, (int)n, s[1]);
  r = calc_Calc_blen("a\0bc", 4, &i); printf("blen %d %ld\n", r, (long)i);
  r = calc_Calc_ignore(1); printf("ignore %d\n", r);
  printf("big %d\n", calc_Calc_add(INTPTR_MAX, 1, &i));
  r = calc_Calc_slot(1, &d); printf("slot %d %g\n", r, d);
  raised("slot nil", calc_Calc_slot(5, &d));
  r = calc_Calc_count(0, &i); printf("count %d %ld\n", r, (long)i);
  raised("count nil", calc_Calc_count(5, &i));
  return 0;
}
