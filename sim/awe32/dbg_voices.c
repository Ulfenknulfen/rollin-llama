#include "86box/86box.h"
#include "86box/sound.h"
#include "86box/timer.h"
#include "86box/snd_emu8k.h"
void dbg_voices(emu8k_t *e) { for (int c=0;c<32;c++) if (e->voice[c].cvcf_curr_volume) fprintf(stderr,"v%d vol %04x env %d dcysusv %04x\n",c,e->voice[c].cvcf_curr_volume,e->voice[c].env_engine_on,e->voice[c].dcysusv); }
