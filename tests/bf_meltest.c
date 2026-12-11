#include "bf_mel.h"
#include <stdio.h>
#include <stdlib.h>
int main(int c, char **v) {
	FILE *f = fopen(v[1], "rb"); fseek(f, 0, SEEK_END); size_t n = ftell(f) / 4; rewind(f);
	float *x = malloc(n * 4); fread(x, 4, n, f); fclose(f);
	size_t fr = bf_mel_frames(n); float *o = malloc(fr * 128 * 4);
	bf_mel *m = bf_mel_create(); bf_mel_compute(m, x, n, o);
	f = fopen(v[2], "wb"); fwrite(o, 4, fr * 128, f); fclose(f); printf("%zu frames\n", fr); return 0;
}
