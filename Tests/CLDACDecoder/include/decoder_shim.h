#include <stdint.h>
void *ccdec_new(void);
/// Decodes one LDAC frame; returns samples per channel or -1, and the bytes it consumed.
int ccdec_decode(void *d, const uint8_t *data, int len, int16_t *pcm, int *used);
