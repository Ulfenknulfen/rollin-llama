#pragma once
typedef struct snd_worker_t snd_worker_t;
static inline snd_worker_t *snd_worker_create(void *p, void (*r)(void*,int,int), void (*a)(void*,uint32_t,uint8_t)) { (void)p;(void)r;(void)a; return 0; }
#define snd_worker_advance(...) ((void)0)
#define snd_worker_sync(...) ((void)0)
#define snd_worker_reset(...) ((void)0)
#define snd_worker_close(...) ((void)0)
#define snd_worker_write(...) ((void)0)
