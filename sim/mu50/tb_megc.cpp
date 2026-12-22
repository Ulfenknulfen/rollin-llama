// tb_megc.cpp: the MEG microcode interpreter (meg_interp.h) against
// swp00_model, from a MAME write log: the model's AWM2 buses go into the
// interpreter, its output must equal the model's.
//   tb_megc <waves 4 MB> <swp.log>
#include "swp00_model.h"
#include "meg_interp.h"
#include <cstdlib>
static std::vector<u8> slurp(const char *p) { FILE *f = fopen(p, "rb"); if (!f) { perror(p); exit(1); } std::vector<u8> d; u8 b[65536]; size_t n; while ((n = fread(b, 1, sizeof b, f)) > 0) d.insert(d.end(), b, b + n); fclose(f); return d; }
int main(int argc, char **argv) {
    auto rom = slurp(argv[1]); auto log = slurp(argv[2]);
    size_t nw = log.size() / 7, li = 0;
    const u8 *q = &log[(nw - 1) * 7]; long total = (q[0] | q[1] << 8 | q[2] << 16 | (long)q[3] << 24) + 4410;
    auto *ref = new swp00_device(rom.data(), (u32)rom.size()); auto *meg = new meg_interp;
    long bad = 0;
    for (long n = 0; n < total; n++) {
        while (li < nw) { q = &log[li * 7]; u32 at = q[0] | q[1] << 8 | q[2] << 16 | (u32)q[3] << 24; if (at > (u32)n) break; u16 a = q[4] | q[5] << 8; ref->write(a, q[6]); meg->write(a, q[6]); li++; }
        s32 l, r, ml, mr; ref->sample(l, r); meg->run(ref->rl_bus, ml, mr);
        if (l != ml || r != mr) { if (bad < 5) fprintf(stderr, "sample %ld: %d %d vs %d %d (variant %d)\n", n, ml, mr, l, r, meg->control >> 6); bad++; }
    }
    printf("%ld samples, %ld differ%s; per sample %.1f instructions, %.1f reads, %.1f writes\n", total, bad, bad ? "" : " (bit-exact)",
           meg->instrs / (double)total, meg->reads / (double)total, meg->writes / (double)total);
    return bad != 0;
}
