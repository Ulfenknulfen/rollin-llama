#include <stdlib.h>
#include "86box/86box.h"
#include "86box/sound.h"
#include "86box/timer.h"
#include "86box/snd_emu8k.h"
void dbg_voices(emu8k_t *e) { (void)e; }
void dbg_v0(emu8k_t *e, long f) { extern int dbgf; extern void *dbgv; dbgf = getenv("DBGF") != 0; dbgv = &e->voice[0]; emu8k_voice_t *v=&e->voice[0]; fprintf(stderr,"86 f%ld vol %04x tgt %04x st %d amp %d pend %d addr %06x pitch %04x\n", f, v->cvcf_curr_volume, v->vtft_vol_target, v->vol_envelope.state, v->vol_envelope.value_amp_hz, v->vol_trigger_pending, v->addr.int_address, v->cpf_curr_pitch); }
int dbgf; void *dbgv;   /* set by awehost; read by an instrumented snd_emu8k.c, if any */
