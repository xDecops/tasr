/* tinyasr-transcribe — transcribe one WAV file with TinyASR, print JSON.
 *
 *   usage: tinyasr-transcribe [options] <file.wav>
 *     --lang CODE     language code, or "auto" (default) to detect via tinylid
 *     --models DIR    models directory (default: $XDG_DATA_HOME/tinyasr/models)
 *     --threads N     worker threads for inference (default 0 = caller only)
 *     --fast          greedy decode (beam 1) instead of the default beam 4
 *     --segments      include the raw segment list in the output
 *
 *   usage: tinyasr-transcribe --serve [options]
 *     --serve          keep models resident; answer requests on a unix socket
 *     --socket PATH    socket path (default: <models>/../serve.sock)
 *     --preload CODES  comma-separated languages to warm at startup (e.g. en,sk)
 *
 * stdout (one-shot): {"text":"...","lang":"sk","confidence":0.97,"seconds":2.4,"rtf":0.01}
 * serve protocol: one JSON line in —
 *   {"threads":4,"lang":"auto","wav":"/abs/path.wav","bias":"words","score":0}
 *   (empty line = ping → {"ok":1}), one line out — the same JSON
 *   (or {"error":"..."} / {"text":"","speech":false} for silence).
 * exit:   0 success (empty text = no speech), 1 error, 2 usage.
 */
#define _POSIX_C_SOURCE 200809L
#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <limits.h>
#include <math.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

#include "tinyasr.h"
#include "tinylid.h"

#ifndef PATH_MAX
#define PATH_MAX 4096
#endif
#define SR 16000
#define CACHE_MAX 4

/* ---------- growable buffer ---------- */

typedef struct {
  char *p;
  size_t len, cap;
} Buf;

static void binit(Buf *b) { b->p = NULL; b->len = 0; b->cap = 0; }

static void bfree(Buf *b) { free(b->p); binit(b); }

static void bgrow(Buf *b, size_t extra) {
  if (b->len + extra + 1 <= b->cap) return;
  size_t cap = b->cap ? b->cap : 256;
  while (cap < b->len + extra + 1) cap *= 2;
  char *np = realloc(b->p, cap);
  if (!np) { fprintf(stderr, "tinyasr-transcribe: out of memory\n"); exit(1); }
  b->p = np;
  b->cap = cap;
}

static void bput(Buf *b, const char *s, size_t n) {
  if (!n) return;
  bgrow(b, n);
  memcpy(b->p + b->len, s, n);
  b->len += n;
  b->p[b->len] = 0;
}

static void bputs(Buf *b, const char *s) { bput(b, s, strlen(s)); }
static void bputc(Buf *b, char c) { bput(b, &c, 1); }

/* ---------- JSON string handling ---------- */

static void json_escape(Buf *b, const char *s) {
  for (const unsigned char *q = (const unsigned char *)s; *q; q++) {
    unsigned char c = *q;
    switch (c) {
      case '"': bputs(b, "\\\""); break;
      case '\\': bputs(b, "\\\\"); break;
      case '\n': bputs(b, "\\n"); break;
      case '\r': bputs(b, "\\r"); break;
      case '\t': bputs(b, "\\t"); break;
      case '\b': bputs(b, "\\b"); break;
      case '\f': bputs(b, "\\f"); break;
      default:
        if (c < 0x20) {
          char tmp[8];
          snprintf(tmp, sizeof tmp, "\\u%04x", c);
          bputs(b, tmp);
        } else {
          bputc(b, (char)c);
        }
    }
  }
}

static void utf8_put(Buf *b, unsigned cp) {
  char tmp[4];
  if (cp < 0x80) {
    tmp[0] = (char)cp;
    bput(b, tmp, 1);
  } else if (cp < 0x800) {
    tmp[0] = (char)(0xC0 | (cp >> 6));
    tmp[1] = (char)(0x80 | (cp & 0x3F));
    bput(b, tmp, 2);
  } else if (cp < 0x10000) {
    tmp[0] = (char)(0xE0 | (cp >> 12));
    tmp[1] = (char)(0x80 | ((cp >> 6) & 0x3F));
    tmp[2] = (char)(0x80 | (cp & 0x3F));
    bput(b, tmp, 3);
  } else {
    tmp[0] = (char)(0xF0 | (cp >> 18));
    tmp[1] = (char)(0x80 | ((cp >> 12) & 0x3F));
    tmp[2] = (char)(0x80 | ((cp >> 6) & 0x3F));
    tmp[3] = (char)(0x80 | (cp & 0x3F));
    bput(b, tmp, 4);
  }
}

static int hexval(char c) {
  if (c >= '0' && c <= '9') return c - '0';
  if (c >= 'a' && c <= 'f') return c - 'a' + 10;
  if (c >= 'A' && c <= 'F') return c - 'A' + 10;
  return -1;
}

/* decode one JSON string body (points just after the opening quote) */
static size_t json_decode(const char *s, Buf *out) {
  const unsigned char *p = (const unsigned char *)s;
  while (*p && *p != '"') {
    if (*p == '\\') {
      p++;
      switch (*p) {
        case '"': bputc(out, '"'); p++; break;
        case '\\': bputc(out, '\\'); p++; break;
        case '/': bputc(out, '/'); p++; break;
        case 'n': bputc(out, '\n'); p++; break;
        case 'r': bputc(out, '\r'); p++; break;
        case 't': bputc(out, '\t'); p++; break;
        case 'b': bputc(out, '\b'); p++; break;
        case 'f': bputc(out, '\f'); p++; break;
        case 'u': {
          p++;
          unsigned cp = 0;
          for (int i = 0; i < 4 && hexval((char)*p) >= 0; i++) { cp = cp * 16 + hexval((char)*p); p++; }
          if (cp >= 0xD800 && cp <= 0xDBFF && p[0] == '\\' && p[1] == 'u') {
            unsigned lo = 0;
            const char *q = (const char *)p + 2;
            for (int i = 0; i < 4 && hexval(*q) >= 0; i++) { lo = lo * 16 + hexval(*q); q++; }
            if (lo >= 0xDC00 && lo <= 0xDFFF) {
              cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00);
              p = (const unsigned char *)q;
            }
          }
          utf8_put(out, cp);
          break;
        }
        default: bputc(out, (char)*p); p++; break;
      }
    } else {
      bputc(out, (char)*p);
      p++;
    }
  }
  return (const char *)p - s; /* consumed, incl. closing quote if present */
}

/* append one segment's text with a space between segments (never around newlines) */
static void join_append(Buf *out, const char *s, size_t n) {
  while (n && (*s == ' ' || *s == '\t')) { s++; n--; }
  while (n && (s[n - 1] == ' ' || s[n - 1] == '\t')) n--;
  if (!n) return;
  if (out->len && s[0] != '\n' && out->p[out->len - 1] != '\n' && out->p[out->len - 1] != ' ' &&
      out->p[out->len - 1] != '(')
    bputc(out, ' ');
  bput(out, s, n);
}

/* collect every "text":"..." value of a segment array */
static void collect_texts(const char *json, Buf *out) {
  const char *p = json;
  while ((p = strstr(p, "\"text\":\"")) != NULL) {
    p += 8;
    Buf one;
    binit(&one);
    p += json_decode(p, &one);
    join_append(out, one.p ? one.p : "", one.len);
    bfree(&one);
    if (*p == '"') p++;
  }
}

/* ---------- JSON helpers for serve requests ---------- */

static int json_get_str(const char *js, const char *key, char *out, size_t outlen) {
  char pat[40];
  snprintf(pat, sizeof pat, "\"%s\"", key);
  const char *p = strstr(js, pat);
  if (!p) return 0;
  p += strlen(pat);
  while (*p == ' ') p++;
  if (*p != ':') return 0;
  p++;
  while (*p == ' ') p++;
  if (*p != '"') return 0;
  p++;
  Buf b;
  binit(&b);
  json_decode(p, &b);
  snprintf(out, outlen, "%s", b.p ? b.p : "");
  bfree(&b);
  return 1;
}

static int json_get_num(const char *js, const char *key, double *out) {
  char pat[40];
  snprintf(pat, sizeof pat, "\"%s\":", key);
  const char *p = strstr(js, pat);
  if (!p) return 0;
  p += strlen(pat);
  while (*p == ' ') p++;
  char *end = NULL;
  double v = strtod(p, &end);
  if (end == p) return 0;
  *out = v;
  return 1;
}

/* ---------- WAV loading ---------- */

static uint32_t rl32(const unsigned char *p) {
  return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}
static uint16_t rl16(const unsigned char *p) { return (uint16_t)(p[0] | (p[1] << 8)); }

static int load_wav(const char *path, float **pcm_out, size_t *n_out, char *err, size_t errlen) {
  FILE *f = fopen(path, "rb");
  if (!f) { snprintf(err, errlen, "cannot open %s", path); return -1; }
  fseek(f, 0, SEEK_END);
  long fsz = ftell(f);
  fseek(f, 0, SEEK_SET);
  if (fsz > (1L << 30)) { /* F19: refuse before malloc'ing it */
    fclose(f);
    snprintf(err, errlen, "%s is larger than 1 GB — too big to load whole; split it first", path);
    return -1;
  }
  if (fsz < 44) { fclose(f); snprintf(err, errlen, "%s is too small to be a WAV", path); return -1; }
  unsigned char *buf = malloc((size_t)fsz);
  if (!buf || fread(buf, 1, (size_t)fsz, f) != (size_t)fsz) {
    free(buf); fclose(f); snprintf(err, errlen, "read failed: %s", path); return -1;
  }
  fclose(f);

  if (memcmp(buf, "RIFF", 4) || memcmp(buf + 8, "WAVE", 4)) {
    free(buf);
    snprintf(err, errlen, "%s is not a WAV file — convert first: ffmpeg -i in.mp3 -ar 16000 -ac 1 out.wav", path);
    return -1;
  }

  uint16_t fmt = 0, channels = 0, bits = 0;
  uint32_t rate = 0;
  unsigned char *data = NULL;
  size_t data_len = 0;

  size_t off = 12;
  while (off + 8 <= (size_t)fsz) {
    unsigned char *ch = buf + off;
    size_t csz = rl32(ch + 4);
    if (off + 8 + csz > (size_t)fsz) csz = (size_t)fsz - off - 8;
    if (!memcmp(ch, "fmt ", 4) && csz >= 16) {
      fmt = rl16(ch + 8);
      channels = rl16(ch + 10);
      rate = rl32(ch + 12);
      bits = rl16(ch + 22);
      if (fmt == 0xFFFE && csz >= 26 + 2) fmt = rl16(ch + 8 + 24); /* WAVEFORMATEXTENSIBLE */
    } else if (!memcmp(ch, "data", 4)) {
      data = ch + 8;
      data_len = csz;
    }
    off += 8 + csz + (csz & 1);
  }

  if (!data || !channels || !rate || !bits) {
    free(buf); snprintf(err, errlen, "%s: missing fmt/data chunk", path); return -1;
  }
  if (fmt != 1 && fmt != 3) {
    free(buf); snprintf(err, errlen, "%s: unsupported WAV format %u (need PCM or float)", path, fmt);
    return -1;
  }

  size_t frame = bits / 8;
  if (!frame) { free(buf); snprintf(err, errlen, "%s: bad bit depth", path); return -1; }
  size_t frames = data_len / (frame * channels);
  if (!frames) { free(buf); snprintf(err, errlen, "%s: no audio frames", path); return -1; }

  /* decode to mono float */
  float *mono = malloc(frames * sizeof(float));
  if (!mono) { free(buf); snprintf(err, errlen, "out of memory"); return -1; }
  for (size_t i = 0; i < frames; i++) {
    double acc = 0;
    for (int c = 0; c < channels; c++) {
      const unsigned char *s = data + (i * channels + c) * frame;
      if (fmt == 3 && bits == 32) {
        float v;
        memcpy(&v, s, 4);
        acc += v;
      } else if (fmt == 1 && bits == 16) {
        acc += (double)(int16_t)rl16(s) / 32768.0;
      } else if (fmt == 1 && bits == 8) {
        acc += ((double)s[0] - 128.0) / 128.0;
      } else if (fmt == 1 && bits == 24) {
        int32_t v = (int32_t)((uint32_t)s[0] | ((uint32_t)s[1] << 8) | ((uint32_t)s[2] << 16));
        if (v & 0x800000) v |= (int32_t)0xFF000000;
        acc += (double)v / 8388608.0;
      } else if (fmt == 1 && bits == 32) {
        int32_t v = (int32_t)rl32(s);
        acc += (double)v / 2147483648.0;
      } else {
        free(mono); free(buf);
        snprintf(err, errlen, "%s: unsupported sample format (%u/%u-bit)", path, fmt, bits);
        return -1;
      }
    }
    mono[i] = (float)(acc / channels);
  }
  free(buf);

  /* resample to 16 kHz (linear) if needed */
  if (rate != SR) {
    size_t on = (size_t)((double)frames * SR / rate);
    float *out = malloc(on * sizeof(float));
    if (!out) { free(mono); snprintf(err, errlen, "out of memory"); return -1; }
    double step = (double)rate / SR;
    for (size_t i = 0; i < on; i++) {
      double pos = i * step;
      size_t j = (size_t)pos;
      double fr = pos - j;
      float a = mono[j < frames ? j : frames - 1];
      float b = mono[j + 1 < frames ? j + 1 : frames - 1];
      out[i] = (float)(a + (b - a) * fr);
    }
    free(mono);
    mono = out;
    frames = on;
  }

  *pcm_out = mono;
  *n_out = frames;
  return 0;
}

/* ---------- model directory ---------- */

typedef struct {
  char code[48];
  char path[PATH_MAX];
} PackLang;

static int ends_with(const char *s, const char *suf) {
  size_t n = strlen(s), m = strlen(suf);
  return n >= m && !strcasecmp(s + n - m, suf);
}

/* every language code of every *.tzf pack in dir, mapped to its pack file */
static int scan_packs(const char *dir, PackLang **out, int *count, char *err, size_t errlen) {
  DIR *d = opendir(dir);
  if (!d) { snprintf(err, errlen, "models directory not found: %s", dir); return -1; }
  PackLang *arr = NULL;
  int n = 0, cap = 0;
  struct dirent *e;
  while ((e = readdir(d)) != NULL) {
    if (!ends_with(e->d_name, ".tzf")) continue;
    char base[256];
    snprintf(base, sizeof base, "%s", e->d_name);
    base[strlen(base) - 4] = 0; /* strip .tzf */
    char *save = NULL;
    for (char *tok = strtok_r(base, "-", &save); tok; tok = strtok_r(NULL, "-", &save)) {
      if (n == cap) {
        cap = cap ? cap * 2 : 8;
        PackLang *na = realloc(arr, cap * sizeof(PackLang));
        if (!na) { free(arr); closedir(d); snprintf(err, errlen, "out of memory"); return -1; }
        arr = na;
      }
      snprintf(arr[n].code, sizeof arr[n].code, "%s", tok);
      snprintf(arr[n].path, sizeof arr[n].path, "%s/%s", dir, e->d_name);
      n++;
    }
  }
  closedir(d);
  *out = arr;
  *count = n;
  if (!n) snprintf(err, errlen, "no .tzf model packs in %s (run install.sh first)", dir);
  return n ? 0 : -1;
}

/* pick the pack containing lang: exact code, or a pack/language variant prefix either way */
static const char *pack_for(const PackLang *p, int n, const char *lang) {
  for (int i = 0; i < n; i++) {
    if (!strcasecmp(p[i].code, lang)) return p[i].path;
  }
  size_t ll = strlen(lang);
  for (int i = 0; i < n; i++) {
    size_t tl = strlen(p[i].code);
    if (!strncasecmp(p[i].code, lang, ll) && p[i].code[ll] == '-') return p[i].path;
    if (!strncasecmp(lang, p[i].code, tl) && lang[tl] == '-') return p[i].path;
  }
  return NULL;
}

static char *read_all(const char *path, size_t *len, char *err, size_t errlen) {
  FILE *f = fopen(path, "rb");
  if (!f) { snprintf(err, errlen, "missing model file: %s", path); return NULL; }
  fseek(f, 0, SEEK_END);
  long sz = ftell(f);
  fseek(f, 0, SEEK_SET);
  char *buf = malloc(sz > 0 ? (size_t)sz : 1);
  if (!buf || sz < 0 || fread(buf, 1, (size_t)sz, f) != (size_t)sz) {
    free(buf); fclose(f); snprintf(err, errlen, "cannot read %s", path); return NULL;
  }
  fclose(f);
  *len = (size_t)sz;
  return buf;
}

static double now_sec(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

/* ---------- resident model cache (shared by one-shot and serve) ---------- */

static TinylidModel *g_lid = NULL;

static struct {
  char path[PATH_MAX];
  tinyasr_models *m;
  uint32_t threads;
  unsigned long used;
} g_cache[CACHE_MAX];
static unsigned long g_tick = 0;

/* load tinylid + its VAD once; kept for the process lifetime */
static TinylidModel *lid_get(const char *lid_path, const char *vad_path, char *err, size_t errlen) {
  if (g_lid) return g_lid;
  size_t vlen = 0, llen = 0;
  char *vad = read_all(vad_path, &vlen, err, errlen);
  if (!vad) return NULL;
  char *lidm = read_all(lid_path, &llen, err, errlen);
  if (!lidm) { free(vad); return NULL; }
  TinylidModel *lid = tinylid_load((const uint8_t *)lidm, llen);
  free(lidm);
  if (!lid) { free(vad); snprintf(err, errlen, "cannot parse tinylid.bin"); return NULL; }
  if (tinylid_set_vad(lid, (const uint8_t *)vad, vlen) != 0) {
    free(vad);
    snprintf(err, errlen, "cannot set VAD on tinylid");
    return NULL;
  }
  free(vad);
  g_lid = lid;
  return lid;
}

/* cached pack loader: loads at most CACHE_MAX packs, applies threads on change */
static tinyasr_models *pack_get(const char *path, const char *models_dir, uint32_t threads, char *err,
                                size_t errlen) {
  int slot = -1;
  for (int i = 0; i < CACHE_MAX; i++) {
    if (g_cache[i].m && !strcmp(g_cache[i].path, path)) { slot = i; break; }
  }
  if (slot < 0) {
    unsigned long oldest = (unsigned long)-1;
    for (int i = 0; i < CACHE_MAX; i++) {
      if (!g_cache[i].m) { slot = i; break; }
      if (g_cache[i].used < oldest) { oldest = g_cache[i].used; slot = i; }
    }
    if (g_cache[slot].m) {
      tinyasr_free(g_cache[slot].m);
      g_cache[slot].m = NULL;
    }
    char lerr[512] = "";
    char vad_path[PATH_MAX], par_path[PATH_MAX];
    snprintf(vad_path, sizeof vad_path, "%s/silero_vad.onnx", models_dir);
    snprintf(par_path, sizeof par_path, "%s/tinypar.tpar", models_dir);
    tinyasr_models *m = tinyasr_load_file(path, vad_path, lerr, sizeof lerr);
    if (!m) {
      snprintf(err, errlen, "load %s: %s", path, lerr);
      return NULL;
    }
    if (access(par_path, 0) == 0) tinyasr_set_para_file(m, par_path, lerr, sizeof lerr); /* best effort */
    snprintf(g_cache[slot].path, sizeof g_cache[slot].path, "%s", path);
    g_cache[slot].m = m;
    g_cache[slot].threads = 0;
    g_cache[slot].used = ++g_tick;
  }
  if (g_cache[slot].threads != threads) {
    tinyasr_set_threads(g_cache[slot].m, threads);
    g_cache[slot].threads = threads;
  }
  g_cache[slot].used = ++g_tick;
  return g_cache[slot].m;
}

/* ---------- transcription core (used by one-shot and serve) ---------- */

static int transcribe_one(const char *wav, const char *lang_arg, const char *models, int threads,
                          int fast, int want_segments, const char *bias, double bias_score, Buf *out,
                          char *err, size_t errlen) {
  float *pcm = NULL;
  size_t n = 0;
  if (load_wav(wav, &pcm, &n, err, errlen) != 0) return -1;
  double duration = (double)n / SR;

  PackLang *packs = NULL;
  int npacks = 0;
  if (scan_packs(models, &packs, &npacks, err, errlen) != 0) {
    free(pcm);
    return -1;
  }

  char vad_path[PATH_MAX], lid_path[PATH_MAX];
  snprintf(vad_path, sizeof vad_path, "%s/silero_vad.onnx", models);
  snprintf(lid_path, sizeof lid_path, "%s/tinylid.bin", models);

  char lang[48] = "";
  float confidence = -1.0f;

  if (!strcasecmp(lang_arg, "auto")) {
    TinylidModel *lid = lid_get(lid_path, vad_path, err, errlen);
    if (!lid) { free(pcm); free(packs); return -1; }
    Buf cand;
    binit(&cand);
    for (int i = 0; i < npacks; i++) {
      if (i) bputc(&cand, ',');
      bputs(&cand, packs[i].code);
    }
    float p = 0;
    int rc = tinylid_detect(lid, pcm, n, cand.p ? cand.p : "", lang, sizeof lang, &p);
    bfree(&cand);
    if (rc == 0) { /* no speech among the candidates */
      free(pcm);
      free(packs);
      bputs(out, "{\"text\":\"\",\"lang\":\"\",\"speech\":false,\"seconds\":");
      {
        char tmp[32];
        snprintf(tmp, sizeof tmp, "%.3f}\n", duration);
        bputs(out, tmp);
      }
      return 0;
    }
    if (rc != 1) {
      snprintf(err, errlen, "language detection failed (rc=%d)", rc);
      free(pcm);
      free(packs);
      return -1;
    }
    confidence = p;
  } else {
    snprintf(lang, sizeof lang, "%s", lang_arg);
  }

  const char *pack = pack_for(packs, npacks, lang);
  if (!pack) {
    snprintf(err, errlen, "no installed pack for language '%s' (see HowToAddLanguage.md)", lang);
    free(pcm);
    free(packs);
    return -1;
  }

  double t0 = now_sec();
  tinyasr_models *m = pack_get(pack, models, (uint32_t)(threads > 0 ? threads : 0), err, errlen);
  if (!m) {
    free(pcm);
    free(packs);
    return -1;
  }

  char lerr[512] = "";
  tinyasr_file *f = tinyasr_file_new(m, lang, fast ? 1 : 0, lerr, sizeof lerr);
  if (!f) {
    snprintf(err, errlen, "recognize in '%s': %s", lang, lerr);
    free(pcm);
    free(packs);
    return -1;
  }
  /* context biasing: nudge the decoder toward the caller's vocabulary.
     title = highest-priority slot; score <= 0 lets the engine use its default. */
  if (bias && *bias) tinyasr_file_set_context(f, bias, NULL, NULL, (float)bias_score);

  Buf text, segments;
  binit(&text);
  binit(&segments);

  const size_t chunk = (size_t)SR * 10;
  for (size_t off = 0; off < n; off += chunk) {
    size_t take = n - off < chunk ? n - off : chunk;
    tinyasr_file_push(f, pcm + off, take);
    const char *j;
    while ((j = tinyasr_file_next(f)) != NULL) {
      collect_texts(j, &text);
      if (want_segments && segments.len + strlen(j) < 1 << 20) {
        if (segments.len) bputc(&segments, ',');
        size_t l = strlen(j);
        if (l >= 2 && j[0] == '[' && j[l - 1] == ']') bput(&segments, j + 1, l - 2);
        else bputs(&segments, j);
      }
    }
  }
  tinyasr_file_finish(f);
  const char *j;
  while ((j = tinyasr_file_next(f)) != NULL) {
    collect_texts(j, &text);
    if (want_segments && segments.len + strlen(j) < 1 << 20) {
      if (segments.len) bputc(&segments, ',');
      size_t l = strlen(j);
      if (l >= 2 && j[0] == '[' && j[l - 1] == ']') bput(&segments, j + 1, l - 2);
      else bputs(&segments, j);
    }
  }

  double elapsed = now_sec() - t0;
  char actual[64];
  const char *fl = tinyasr_file_lang(f);
  snprintf(actual, sizeof actual, "%s", (fl && *fl) ? fl : lang);
  tinyasr_file_free(f);

  bputs(out, "{\"text\":\"");
  json_escape(out, text.p ? text.p : "");
  bputs(out, "\",\"lang\":\"");
  json_escape(out, actual);
  bputs(out, "\"");
  if (confidence >= 0) {
    char tmp[64];
    snprintf(tmp, sizeof tmp, ",\"confidence\":%.3f", confidence);
    bputs(out, tmp);
  }
  {
    char tmp[96];
    snprintf(tmp, sizeof tmp, ",\"seconds\":%.3f,\"rtf\":%.4f", duration,
             duration > 0 ? elapsed / duration : 0.0);
    bputs(out, tmp);
  }
  if (want_segments) {
    bputs(out, ",\"segments\":[");
    if (segments.len) bput(out, segments.p, segments.len);
    bputs(out, "]");
  }
  bputs(out, "}\n");

  bfree(&text);
  bfree(&segments);
  free(pcm);
  free(packs);
  return 0;
}

/* ---------- serve mode ---------- */

static const char *g_sock = NULL;

static void serve_cleanup(void) {
  if (g_sock) unlink(g_sock);
}

static void on_term(int sig) {
  (void)sig;
  serve_cleanup();
  _exit(0);
}

static void write_all(int fd, const char *s, size_t n) {
  while (n) {
    ssize_t w = write(fd, s, n);
    if (w <= 0) return;
    s += w;
    n -= (size_t)w;
  }
}

static int serve_loop(const char *sock_path, const char *models, const char *preload, int threads,
                      char *err, size_t errlen) {
  if (strlen(sock_path) >= sizeof(((struct sockaddr_un *)0)->sun_path)) {
    snprintf(err, errlen, "socket path too long: %s", sock_path);
    return -1;
  }
  umask(0077); /* F22: socket readable by its owner only */

  /* warm up before accepting: lid + every preloaded pack */
  char vad_path[PATH_MAX], lid_path[PATH_MAX];
  snprintf(vad_path, sizeof vad_path, "%s/silero_vad.onnx", models);
  snprintf(lid_path, sizeof lid_path, "%s/tinylid.bin", models);
  char lerr[512] = "";
  if (!lid_get(lid_path, vad_path, lerr, sizeof lerr))
    fprintf(stderr, "tinyasr-serve: lid not warmed: %s\n", lerr);

  if (preload && *preload) {
    PackLang *packs = NULL;
    int npacks = 0;
    if (scan_packs(models, &packs, &npacks, lerr, sizeof lerr) == 0) {
      char *save = NULL;
      char list[512];
      snprintf(list, sizeof list, "%s", preload);
      for (char *tok = strtok_r(list, ",", &save); tok; tok = strtok_r(NULL, ",", &save)) {
        const char *p = pack_for(packs, npacks, tok);
        if (!p) {
          fprintf(stderr, "tinyasr-serve: no pack for '%s'\n", tok);
          continue;
        }
        double t = now_sec();
        if (!pack_get(p, models, (uint32_t)threads, lerr, sizeof lerr))
          fprintf(stderr, "tinyasr-serve: preload %s failed: %s\n", p, lerr);
        else
          fprintf(stderr, "tinyasr-serve: warmed %s in %.2fs\n", p, now_sec() - t);
      }
      free(packs);
    } else {
      fprintf(stderr, "tinyasr-serve: %s\n", lerr);
    }
  }

  int fd = socket(AF_UNIX, SOCK_STREAM, 0);
  if (fd < 0) { snprintf(err, errlen, "socket: %s", strerror(errno)); return -1; }

  struct sockaddr_un addr;
  memset(&addr, 0, sizeof addr);
  addr.sun_family = AF_UNIX;
  snprintf(addr.sun_path, sizeof addr.sun_path, "%s", sock_path);

  if (bind(fd, (struct sockaddr *)&addr, sizeof addr) != 0) {
    if (errno == EADDRINUSE) {
      int probe = socket(AF_UNIX, SOCK_STREAM, 0);
      struct sockaddr_un a2 = addr;
      if (probe >= 0 && connect(probe, (struct sockaddr *)&a2, sizeof a2) == 0) {
        close(probe);
        close(fd);
        snprintf(err, errlen, "already serving on %s", sock_path);
        return -1;
      }
      if (probe >= 0) close(probe);
      unlink(sock_path);
      if (bind(fd, (struct sockaddr *)&addr, sizeof addr) != 0) {
        snprintf(err, errlen, "bind: %s", strerror(errno));
        close(fd);
        return -1;
      }
    } else {
      snprintf(err, errlen, "bind: %s", strerror(errno));
      close(fd);
      return -1;
    }
  }
  if (listen(fd, 8) != 0) {
    snprintf(err, errlen, "listen: %s", strerror(errno));
    close(fd);
    unlink(sock_path);
    return -1;
  }

  g_sock = sock_path;
  setvbuf(stderr, NULL, _IOLBF, 0); /* per-request lines appear in serve.log live */
  signal(SIGPIPE, SIG_IGN);
  signal(SIGINT, on_term);
  signal(SIGTERM, on_term);
  atexit(serve_cleanup);
  fprintf(stderr, "tinyasr-serve: ready on %s\n", sock_path);

  for (;;) {
    int c = accept(fd, NULL, NULL);
    if (c < 0) {
      if (errno == EINTR) continue;
      continue;
    }
    char req[8192];
    size_t n = 0;
    while (n < sizeof req - 1) {
      ssize_t r = read(c, req + n, sizeof req - 1 - n);
      if (r <= 0) break;
      n += (size_t)r;
      if (memchr(req, '\n', n)) break;
    }
    req[n] = 0;
    char *nl = strchr(req, '\n');
    if (nl) *nl = 0;

    if (req[0] == 0) { /* ping */
      static const char *pong = "{\"ok\":1}\n";
      write_all(c, pong, strlen(pong));
      close(c);
      continue;
    }

    /* request: one JSON line {"threads":4,"lang":"auto","wav":"...","bias":"...","score":1.5} */
    Buf resp;
    binit(&resp);
    char e[512] = "";
    char lang[64] = "auto", wav[4096] = "", biasv[4096] = "";
    double thd = 0, sc = 0;
    if (!json_get_str(req, "wav", wav, sizeof wav) || !*wav) {
      bputs(&resp, "{\"error\":\"bad request (no wav)\"}\n");
      fprintf(stderr, "tinyasr-serve: bad request: %.120s\n", req);
    } else {
      json_get_num(req, "threads", &thd);
      if (!json_get_str(req, "lang", lang, sizeof lang) || !*lang) snprintf(lang, sizeof lang, "auto");
      json_get_str(req, "bias", biasv, sizeof biasv);
      json_get_num(req, "score", &sc);
      double tw = now_sec();
      int rc = transcribe_one(wav, lang, models, (int)thd, 0, 0, biasv, sc, &resp, e, sizeof e);
      double wall = now_sec() - tw;
      if (rc != 0) {
        resp.len = 0;
        if (resp.p) resp.p[0] = 0;
        bputs(&resp, "{\"error\":\"");
        json_escape(&resp, e);
        bputs(&resp, "\"}\n");
        fprintf(stderr, "tinyasr-serve: wall=%.2fs FAILED lang=%s %s\n", wall, lang, e);
      } else {
        double audio = -1;
        const char *sp = strstr(resp.p ? resp.p : "", "\"seconds\":");
        if (sp) audio = atof(sp + 10);
        fprintf(stderr, "tinyasr-serve: wall=%.2fs audio=%.1fs speed=%.1fx lang=%s threads=%d%s %s\n",
                wall, audio, (audio > 0 && wall > 0) ? audio / wall : 0, lang, (int)thd,
                *biasv ? " +bias" : "", wav);
      }
    }
    write_all(c, resp.p ? resp.p : "", resp.len);
    close(c);
    bfree(&resp);
  }
}

/* ---------- main ---------- */

static void usage(void) {
  fprintf(stderr,
          "usage: tinyasr-transcribe [--lang auto|CODE] [--models DIR] [--threads N]\n"
          "                          [--bias \"words, to, prefer\"] [--bias-score N]\n"
          "                          [--fast] [--segments] <file.wav>\n"
          "       tinyasr-transcribe --serve [--socket PATH] [--preload en,sk] [--threads N]\n");
}

static void default_models(char *def, size_t deflen) {
  const char *xd = getenv("XDG_DATA_HOME");
  const char *home = getenv("HOME");
  if (xd && *xd) snprintf(def, deflen, "%s/tinyasr/models", xd);
  else if (home) snprintf(def, deflen, "%s/.local/share/tinyasr/models", home);
  else snprintf(def, deflen, "./models");
}

int main(int argc, char **argv) {
  const char *lang_arg = "auto", *models = NULL, *wav = NULL;
  const char *socket_path = NULL, *preload = "", *bias = "";
  int threads = 0, fast = 0, want_segments = 0, serve = 0;
  double bias_score = 0;

  for (int i = 1; i < argc; i++) {
    if (!strcmp(argv[i], "--lang") && i + 1 < argc) lang_arg = argv[++i];
    else if (!strcmp(argv[i], "--models") && i + 1 < argc) models = argv[++i];
    else if (!strcmp(argv[i], "--threads") && i + 1 < argc) threads = atoi(argv[++i]);
    else if (!strcmp(argv[i], "--bias") && i + 1 < argc) bias = argv[++i];
    else if (!strcmp(argv[i], "--bias-score") && i + 1 < argc) bias_score = atof(argv[++i]);
    else if (!strcmp(argv[i], "--fast")) fast = 1;
    else if (!strcmp(argv[i], "--segments")) want_segments = 1;
    else if (!strcmp(argv[i], "--serve")) serve = 1;
    else if (!strcmp(argv[i], "--socket") && i + 1 < argc) socket_path = argv[++i];
    else if (!strcmp(argv[i], "--preload") && i + 1 < argc) preload = argv[++i];
    else if (!strcmp(argv[i], "-h") || !strcmp(argv[i], "--help")) { usage(); return 0; }
    else if (argv[i][0] == '-' && argv[i][1]) { fprintf(stderr, "unknown option: %s\n", argv[i]); usage(); return 2; }
    else wav = argv[i];
  }

  char def[PATH_MAX];
  default_models(def, sizeof def);
  if (!models) models = def;

  char err[512] = "";

  if (serve) {
    static char sock[PATH_MAX];
    if (!socket_path) {
      /* <data>/tinyasr/models → <data>/tinyasr/serve.sock */
      snprintf(sock, sizeof sock, "%s", models);
      char *slash = strrchr(sock, '/');
      if (slash && !strcmp(slash + 1, "models")) *slash = 0;
      size_t l = strlen(sock);
      snprintf(sock + l, sizeof sock - l, "/serve.sock");
      socket_path = sock;
    }
    if (serve_loop(socket_path, models, preload, threads, err, sizeof err) != 0) {
      fprintf(stderr, "tinyasr-serve: %s\n", err);
      return 1;
    }
    return 0; /* unreachable */
  }

  if (!wav) { usage(); return 2; }

  Buf out;
  binit(&out);
  if (transcribe_one(wav, lang_arg, models, threads, fast, want_segments, bias, bias_score, &out, err,
                     sizeof err) != 0) {
    fprintf(stderr, "tinyasr-transcribe: %s\n", err);
    bfree(&out);
    return 1;
  }
  fputs(out.p ? out.p : "{}\n", stdout);
  bfree(&out);
  return 0;
}
