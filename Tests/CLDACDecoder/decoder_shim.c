#include "ldacdec.h"
#include <stdlib.h>
#include <string.h>
#include "include/decoder_shim.h"
void *ccdec_new(void) { ldacdec_t *d = calloc(1, sizeof *d); ldacdecInit(d); return d; }
int ccdec_decode(void *d, const uint8_t *data, int len, int16_t *pcm, int *used) {
    uint8_t buf[2048] = {0};
    memcpy(buf, data, len > 2000 ? 2000 : len);
    if (ldacDecode(d, buf, pcm, used)) return -1;
    return ((ldacdec_t *)d)->frame.frameSamples;
}
