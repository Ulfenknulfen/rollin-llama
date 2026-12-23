// SPDX-License-Identifier: GPL-2.0-or-later
// awe_mkbank: SoundFont (SBK / SF2) -> AWEB bank table (fw/rp2040/core/awe_bank.h).
// The SoundFont is read and its generators turned into EMU8000 register
// words by awesfx's AWElib (Takashi Iwai, GPL-2.0-or-later: github.com/tiwai/awesfx),
// the same conversion the Linux AWE32 driver loads. The patches it hands to
// the "driver" are caught here and laid out as the table: zones resolved
// against their samples to absolute EMU8000 addresses, RAM samples packed
// from 0x200000 in load order.
//   awe_mkbank SYNTHGM.SBK gm.aweb
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "awe_voice.h"
#include "awebank.h"
#include "awe_bank.h"

typedef struct { int id, start, end, loopstart, loopend, size, mode; long ram; int16_t *data; } smp_t;
static smp_t smp[4096]; static int nsmp;
typedef struct { int bank, instr; awe_voice_info v; } zrec_t;
static zrec_t *zr; static int nz, capz;
static long ram_words;

static int cap_load(void *buf, int len) {
    awe_patch_info *p = buf;
    if (p->type == AWE_PROBE_DATA) return -1;
    if (p->type == AWE_LOAD_DATA) {
        awe_sample_info *s = (void *)(p + 1);
        smp_t *m = &smp[nsmp++];
        m->id = s->sample; m->start = s->start; m->end = s->end; m->loopstart = s->loopstart;
        m->loopend = s->loopend; m->size = s->size; m->mode = s->mode_flags;
        if (s->size > 0) {           /* RAM sample: rebase to 0, place at the RAM pointer */
            m->data = malloc(s->size * 2); memcpy(m->data, (char *)(s + 1), s->size * 2);
            m->end -= m->start; m->loopstart -= m->start; m->loopend -= m->start; m->start = 0;
            m->ram = ram_words; ram_words += s->size;
            m->start += AWE_RAM_BASE + m->ram; m->end += AWE_RAM_BASE + m->ram;
            m->loopstart += AWE_RAM_BASE + m->ram; m->loopend += AWE_RAM_BASE + m->ram;
        }
    } else if (p->type == AWE_LOAD_INFO) {
        awe_voice_rec_hdr *h = (void *)(p + 1);
        awe_voice_info *v = (void *)(h + 1);
        for (int i = 0; i < h->nvoices; i++) {
            if (nz == capz) { capz = capz ? 2 * capz : 1024; zr = realloc(zr, capz * sizeof *zr); }
            zr[nz].bank = h->bank; zr[nz].instr = h->instr; zr[nz].v = v[i]; nz++;
        }
    }
    return 0;
}
static int cap_avail(void) { return 64 * 1024 * 1024; }
static int cap_zero(void) { return 0; }
static int cap_atten(int v) { (void)v; return 0; }
static int cmpz(const void *a, const void *b) {
    const zrec_t *x = a, *y = b;
    if (x->bank != y->bank) return x->bank - y->bank;
    return x->instr - y->instr;
}

int main(int argc, char **argv) {
    if (argc < 3) { fprintf(stderr, "usage: awe_mkbank bank.sbk out.aweb\n"); return 2; }
    AWEOps ops = { cap_load, cap_avail, cap_zero, cap_zero, cap_atten };
    if (awe_load_bank(&ops, argv[1], NULL, 0) != 0) { fprintf(stderr, "cannot load %s\n", argv[1]); return 1; }
    /* stable sort by (bank, instr): keep the loader's zone order within a preset */
    for (int i = 0; i < nz; i++) zr[i].v.index = i;
    qsort(zr, nz, sizeof *zr, cmpz);
    for (int i = 1; i < nz; i++) if (!cmpz(&zr[i-1], &zr[i]) && zr[i-1].v.index > zr[i].v.index) { /* qsort is not stable */
        int j = i; while (j > 0 && !cmpz(&zr[j-1], &zr[j]) && zr[j-1].v.index > zr[j].v.index) { zrec_t t = zr[j]; zr[j] = zr[j-1]; zr[j-1] = t; j--; } }
    awe_zone *z = calloc(nz, sizeof *z); awe_preset *pr = calloc(nz, sizeof *pr); int np = 0, nout = 0, miss = 0;
    for (int i = 0; i < nz; i++) {
        awe_voice_info *v = &zr[i].v; smp_t *m = NULL;
        for (int k = 0; k < nsmp; k++) if (smp[k].id == v->sample) { m = &smp[k]; break; }
        if (!m) { miss++; continue; }
        if (!np || pr[np-1].bank != zr[i].bank || pr[np-1].instr != zr[i].instr) {
            pr[np].bank = zr[i].bank; pr[np].instr = zr[i].instr; pr[np].first = nout; pr[np].n = 0; np++;
        }
        awe_zone *o = &z[nout++]; pr[np-1].n++;
        o->start = v->start + m->start; o->end = v->end + m->end;
        o->loopstart = v->loopstart + m->loopstart; o->loopend = v->loopend + m->loopend;
        o->rate_offset = v->rate_offset; o->mode = v->mode; o->root = v->root; o->tune = v->tune;
        o->low = v->low; o->high = v->high; o->vellow = v->vellow; o->velhigh = v->velhigh;
        o->fixkey = v->fixkey; o->fixvel = v->fixvel; o->pan = v->pan; o->fixpan = v->fixpan;
        o->exclass = v->exclusiveClass; o->amplitude = v->amplitude; o->attenuation = v->attenuation;
        o->scale_tuning = v->scaleTuning; o->sample_mode = m->mode;
        awe_voice_parm *a = &v->parm; awe_parm *b = &o->parm;
        b->moddelay = a->moddelay; b->modatkhld = a->modatkhld; b->moddcysus = a->moddcysus; b->modrelease = a->modrelease;
        b->voldelay = a->voldelay; b->volatkhld = a->volatkhld; b->voldcysus = a->voldcysus; b->volrelease = a->volrelease;
        b->lfo1delay = a->lfo1delay; b->lfo2delay = a->lfo2delay; b->pefe = a->pefe; b->fmmod = a->fmmod;
        b->tremfrq = a->tremfrq; b->fm2frq2 = a->fm2frq2;
        b->cutoff = a->cutoff; b->filterQ = a->filterQ; b->chorus = a->chorus; b->reverb = a->reverb;
    }
    awe_bank_hdr h = { AWE_BANK_MAGIC, AWE_BANK_VER, np, nout, ram_words, 0, 0, 0, 0 };
    h.off_presets = sizeof h; h.off_zones = h.off_presets + ((np * sizeof *pr + 3) & ~3u);
    h.off_ram = h.off_zones + nout * sizeof *z;
    FILE *f = fopen(argv[2], "wb");
    fwrite(&h, sizeof h, 1, f);
    fwrite(pr, sizeof *pr, np, f); for (unsigned k = np * sizeof *pr; k & 3; k++) fputc(0, f);
    fwrite(z, sizeof *z, nout, f);
    for (int k = 0; k < nsmp; k++) if (smp[k].size > 0) fwrite(smp[k].data, 2, smp[k].size, f);
    fclose(f);
    fprintf(stderr, "%s: %d presets, %d zones (%d without a sample), %ld RAM words\n", argv[2], np, nout, miss, ram_words);
    return 0;
}
