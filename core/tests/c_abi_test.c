/* C consumer of libmoonwake_core: compiles against include/moonwake_core.h with -Werror and exercises the ABI end to end. */
#include "moonwake_core.h"

#include <stdalign.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CHECK(c) do { if (!(c)) { fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #c); return 1; } } while (0)

_Static_assert(offsetof(moonwake_config, settle_ns) == 72, "config offset");
_Static_assert(offsetof(moonwake_event, u) == 16, "event offset");
_Static_assert(offsetof(moonwake_command, u) == 24, "command offset");
_Static_assert(offsetof(moonwake_cmd_observe, ax_from) == 136, "observe offset");

static moonwake_config default_config(void) {
  moonwake_config c;
  memset(&c, 0, sizeof c);
  c.abi_version = MOONWAKE_ABI_VERSION; c.struct_size = sizeof c;
  c.display_w = 1440; c.display_h = 900; c.tile_px = 32; c.patch_px = 28; c.keyframe_token_cap = 1568;
  c.keyframe_damage_pct = 40; c.max_crops = 8; c.max_elements = 1024; c.max_removals = 128; c.max_actions = 16;
  c.max_inflight_obs = 1; c.token_budget_per_min = 0; c.token_burst = 4000; c.type_chunk = 16; c.confirm_risk = 2;
  c.settle_ns = 120000000ull; c.max_staleness_ns = 1000000000ull; c.action_timeout_ns = 2000000000ull;
  c.confirm_timeout_ns = 30000000000ull; c.obs_timeout_ns = 5000000000ull;
  c.capture_idle_ns = 100000000ull; c.capture_active_ns = 16000000ull;
  return c;
}

static const moonwake_command *find(const moonwake_command *c, uint32_t n, uint32_t kind) {
  for (uint32_t i = 0; i < n; i++) if (c[i].kind == kind) return &c[i];
  return NULL;
}

int main(void) {
  CHECK(moonwake_abi_version() == MOONWAKE_ABI_VERSION);
  moonwake_config cfg = default_config();
  size_t size = moonwake_memory_size(&cfg);
  CHECK(size > 0);
  void *mem = aligned_alloc(64, (size + 63) & ~(size_t)63);
  CHECK(mem != NULL);
  moonwake_engine *e = NULL;
  CHECK(moonwake_create(&cfg, mem, size, &e) == MOONWAKE_OK && e != NULL);

  uint64_t t = 1000000000ull, dl = 0;
  moonwake_command out[16];
  moonwake_event ev;
  memset(&ev, 0, sizeof ev);
  ev.kind = MOONWAKE_EV_SESSION; ev.u.session.active = 1;
  uint32_t acc = 0;
  CHECK(moonwake_feed(e, t, &ev, 1, &acc) == MOONWAKE_OK && acc == 1);
  uint32_t n = moonwake_poll(e, t, out, 16, &dl);
  const moonwake_command *o = find(out, n, MOONWAKE_CMD_OBSERVE);
  CHECK(o != NULL && (o->u.observe.what & MOONWAKE_OBS_KEYFRAME));
  uint64_t obs_seq = o->seq; uint32_t gen = o->gen;
  memset(&ev, 0, sizeof ev);
  ev.kind = MOONWAKE_EV_OBS_ACK; ev.u.ack.obs_id = o->id;
  CHECK(moonwake_feed(e, t, &ev, 1, &acc) == MOONWAKE_OK);

  /* damage -> settle -> crops */
  moonwake_rect r = {100, 100, 50, 20};
  memset(&ev, 0, sizeof ev);
  ev.kind = MOONWAKE_EV_FRAME; ev.u.frame.n_rects = 1; ev.u.frame.rects = &r;
  CHECK(moonwake_feed(e, t, &ev, 1, &acc) == MOONWAKE_OK);
  n = moonwake_poll(e, t, out, 16, &dl);
  CHECK(find(out, n, MOONWAKE_CMD_OBSERVE) == NULL && dl == t + cfg.settle_ns);
  t = dl;
  n = moonwake_poll(e, t, out, 16, &dl);
  o = find(out, n, MOONWAKE_CMD_OBSERVE);
  CHECK(o && o->u.observe.what == MOONWAKE_OBS_CROPS && o->u.observe.n_rects == 1);

  /* propose a click, receive the post command, cancel from "another thread", check gen */
  memset(&ev, 0, sizeof ev);
  ev.kind = MOONWAKE_EV_ACTION_PROPOSE; ev.u.propose.action_id = 7; ev.u.propose.gen = gen; ev.u.propose.planned_at = obs_seq;
  ev.u.propose.kind = MOONWAKE_ACT_CLICK; ev.u.propose.x = 800; ev.u.propose.y = 600;
  CHECK(moonwake_feed(e, t, &ev, 1, &acc) == MOONWAKE_OK);
  n = moonwake_poll(e, t, out, 16, &dl);
  const moonwake_command *p = find(out, n, MOONWAKE_CMD_POST_INPUT);
  CHECK(p && p->id == 7 && p->gen == moonwake_current_gen(e));
  uint32_t ng = moonwake_cancel(e);
  CHECK(ng != p->gen && moonwake_current_gen(e) == ng);
  n = moonwake_poll(e, t, out, 16, &dl);
  CHECK(find(out, n, MOONWAKE_CMD_GEN_CHANGED) && find(out, n, MOONWAKE_CMD_PROVIDER_CANCEL));

  /* invalid kinds are rejected, not UB */
  memset(&ev, 0, sizeof ev);
  ev.kind = 0xFFFFFFFFu;
  CHECK(moonwake_feed(e, t, &ev, 1, &acc) == MOONWAKE_INVALID);

  moonwake_stats_t st;
  memset(&st, 0, sizeof st);
  st.struct_size = sizeof st;
  CHECK(moonwake_stats(e, &st) == MOONWAKE_OK && st.observations == 2 && st.memory_used == size);
  CHECK(moonwake_poll(NULL, t, out, 16, &dl) == 0 && dl == MOONWAKE_NO_DEADLINE);

  /* revision-1 stats caller: receives exactly MOONWAKE_STATS_SIZE_V1 bytes, the rest of its buffer is untouched */
  unsigned char sbuf[sizeof(moonwake_stats_t)];
  memset(sbuf, 0xAB, sizeof sbuf);
  ((moonwake_stats_t *)(void *)sbuf)->struct_size = MOONWAKE_STATS_SIZE_V1;
  CHECK(moonwake_stats(e, (moonwake_stats_t *)(void *)sbuf) == MOONWAKE_OK && ((moonwake_stats_t *)(void *)sbuf)->observations == 2);
  for (size_t i = MOONWAKE_STATS_SIZE_V1; i < sizeof sbuf; i++) CHECK(sbuf[i] == 0xAB);

  /* interest events: watch an element (no rect needed), reject an empty rect, remove, clear */
  memset(&ev, 0, sizeof ev);
  ev.kind = MOONWAKE_EV_INTEREST; ev.u.interest.mode = MOONWAKE_INTEREST_WATCH; ev.u.interest.elem = 42;
  CHECK(moonwake_feed(e, t, &ev, 1, &acc) == MOONWAKE_OK);
  ev.u.interest.elem = 0;
  CHECK(moonwake_feed(e, t, &ev, 1, &acc) == MOONWAKE_INVALID);
  ev.u.interest.mode = MOONWAKE_INTEREST_REMOVE; ev.u.interest.elem = 42;
  CHECK(moonwake_feed(e, t, &ev, 1, &acc) == MOONWAKE_OK);
  ev.u.interest.mode = MOONWAKE_INTEREST_CLEAR_ALL;
  CHECK(moonwake_feed(e, t, &ev, 1, &acc) == MOONWAKE_OK);
  moonwake_cursor_state_t cs;
  memset(&cs, 0, sizeof cs);
  CHECK(moonwake_cursor_state(e, &cs) == MOONWAKE_OK && cs.gen == moonwake_current_gen(e));
  free(mem);

  /* revision-1 config caller (original layout, 128 bytes): only that prefix is read; it gets Phase 1A semantics */
  unsigned char cbuf[MOONWAKE_CONFIG_SIZE_V1];
  moonwake_config c1 = default_config();
  c1.struct_size = MOONWAKE_CONFIG_SIZE_V1;
  memcpy(cbuf, &c1, sizeof cbuf);
  size_t size1 = moonwake_memory_size((const moonwake_config *)(const void *)cbuf);
  CHECK(size1 == size);
  void *mem1 = aligned_alloc(64, (size1 + 63) & ~(size_t)63);
  moonwake_engine *e1 = NULL;
  CHECK(mem1 && moonwake_create((const moonwake_config *)(const void *)cbuf, mem1, size1, &e1) == MOONWAKE_OK && e1);
  c1.flags = MOONWAKE_CFG_TRUST_AX; /* not a revision-1 flag */
  memcpy(cbuf, &c1, sizeof cbuf);
  CHECK(moonwake_memory_size((const moonwake_config *)(const void *)cbuf) == 0);
  free(mem1);
  /* desktop map: window + accessibility snapshot, then deterministic queries */
  size_t dsize = moonwake_desk_memory_size(1440, 900, 32);
  CHECK(dsize > 0 && moonwake_desk_memory_size(0, 900, 32) == 0);
  void *dmem = aligned_alloc(64, (dsize + 63) & ~(size_t)63);
  moonwake_desk *dk = NULL;
  CHECK(dmem && moonwake_desk_create(1440, 900, 32, dmem, dsize, &dk) == MOONWAKE_OK && dk);
  moonwake_ev_window_state wsx = { .window_id = 7, .pid = 11, .flags = 1, .bounds = { 100, 100, 400, 300 } };
  int32_t slot = moonwake_desk_window(dk, 1, &wsx, (const uint8_t *)"Editor", 6, (const uint8_t *)"notes", 5);
  CHECK(slot >= 0);
  moonwake_desk_snapshot_begin(dk, (uint32_t)slot);
  moonwake_desk_ax root = { .id = 1, .parent = 0, .role = 1, .flags = 8, .frame = { 100, 100, 400, 300 } };
  moonwake_desk_ax btn = { .id = 2, .parent = 1, .role = 2, .flags = 8, .frame = { 120, 120, 80, 24 }, .label = { (const uint8_t *)"Save", 4, 0 } };
  CHECK(moonwake_desk_upsert(dk, 1, (uint32_t)slot, &root) == 1 && moonwake_desk_upsert(dk, 1, (uint32_t)slot, &btn) == 1);
  moonwake_desk_snapshot_end(dk, 1, (uint32_t)slot);
  char dout[512];
  const char *dq = "resolve button Save";
  size_t dn = moonwake_desk_exec(dk, 2, (const uint8_t *)dq, (uint32_t)strlen(dq), (uint8_t *)dout, sizeof dout - 1);
  dout[dn] = 0;
  CHECK(dn > 0 && strstr(dout, "status=exact") != NULL && strstr(dout, "rect=120,120,80,24") != NULL);
  dq = "act press button Save"; /* the map never executes */
  dn = moonwake_desk_exec(dk, 2, (const uint8_t *)dq, (uint32_t)strlen(dq), (uint8_t *)dout, sizeof dout - 1);
  dout[dn] = 0;
  CHECK(strstr(dout, "err unrecognized") != NULL);
  CHECK(moonwake_desk_exec(NULL, 0, NULL, 0, NULL, 0) == 0);
  free(dmem);
  printf("c_abi_test: OK (engine memory %zu bytes)\n", size);
  return 0;
}
