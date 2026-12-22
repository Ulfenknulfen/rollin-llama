// replay.cpp: MAME's SWP00 write log (RL_SWPLOG) into swp00_model, output
// compared with MAME's own (RL_RAW).
//   replay <waverom 4 MB> <swp.log> <ref.raw|-> [out.raw]
#include "swp00_model.h"
#include <vector>
#include <cstring>
#include <cstdlib>
static std::vector<u8> slurp(const char *p) { FILE *f = fopen(p, "rb"); if (!f) { perror(p); exit(1); } std::vector<u8> d; u8 b[65536]; size_t n; while ((n = fread(b, 1, sizeof b, f)) > 0) d.insert(d.end(), b, b + n); fclose(f); return d; }
int main(int argc, char **argv) {
    auto rom = slurp(argv[1]); auto log = slurp(argv[2]);
    std::vector<s32> ref; if (strcmp(argv[3], "-")) { auto r = slurp(argv[3]); ref.resize(r.size() / 4); memcpy(ref.data(), r.data(), r.size()); }
    FILE *out = argc > 4 ? fopen(argv[4], "wb") : nullptr;
    auto *chip = new swp00_device(rom.data(), (u32)rom.size());
    size_t li = 0, nw = log.size() / 7; long first_bad = -1, bad = 0;
    size_t total = ref.size() ? ref.size() / 2 : 0;
    if (!total) { const u8 *q = &log[(nw - 1) * 7]; total = (q[0] | q[1] << 8 | q[2] << 16 | (u32)q[3] << 24) + 44100; }
    for (size_t n = 0; n < total; n++) {
        while (li < nw) { const u8 *q = &log[li * 7]; u32 at = q[0] | q[1] << 8 | q[2] << 16 | (u32)q[3] << 24; if (at > n) break; chip->write(q[4] | q[5] << 8, q[6]); li++; }
        s32 l, r; chip->sample(l, r);
        if (out) { s32 o[2] = {l, r}; fwrite(o, 4, 2, out); }
        if (ref.size() && (ref[2 * n] != l || ref[2 * n + 1] != r)) { if (first_bad < 0) { first_bad = n; fprintf(stderr, "first diff at %zu: %d %d vs ref %d %d\n", n, l, r, ref[2*n], ref[2*n+1]); } bad++; }
    }
    printf("%zu samples, %zu writes, %ld differ%s\n", total, li, bad, bad ? "" : " (bit-exact)");
    return bad != 0;
}
