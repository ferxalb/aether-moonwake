/* C consumer of libmoonwake.a (include/moonwake.h): verifies additive ABI v1 lifecycle layout and behavior. */
#define _DEFAULT_SOURCE 1
#include "moonwake.h"

#include <pthread.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

/* glibc-only allocator statistics (mallinfo2); the standard headers above define __GLIBC__ when present. */
#if defined(__GLIBC__)
#include <malloc.h>
#endif

#define CHECK(c) do { if (!(c)) { fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #c); return 1; } } while (0)

_Static_assert(sizeof(odr_admit_result) == 32, "odr_admit_result size");
_Static_assert(offsetof(odr_admit_result, task_id) == 16, "odr_admit_result.task_id");
_Static_assert(offsetof(odr_admit_result, revision) == 24, "odr_admit_result.revision");

_Static_assert(sizeof(odr_lifecycle_snapshot) == 864, "odr_lifecycle_snapshot size");
_Static_assert(offsetof(odr_lifecycle_snapshot, task_id) == 8, "snapshot.task_id");
_Static_assert(offsetof(odr_lifecycle_snapshot, capabilities) == 44, "snapshot.capabilities");
_Static_assert(offsetof(odr_lifecycle_snapshot, confirm_id) == 48, "snapshot.confirm_id");
_Static_assert(offsetof(odr_lifecycle_snapshot, summary) == 96, "snapshot.summary");
_Static_assert(offsetof(odr_lifecycle_snapshot, confirm_text) == 352, "snapshot.confirm_text");

_Static_assert(sizeof(odr_event_v2) == 1088, "odr_event_v2 size");
_Static_assert(offsetof(odr_event_v2, task_id) == 32, "event_v2.task_id");
_Static_assert(offsetof(odr_event_v2, gen) == 56, "event_v2.gen");
_Static_assert(offsetof(odr_event_v2, outcome) == 60, "event_v2.outcome");
_Static_assert(offsetof(odr_event_v2, text) == 64, "event_v2.text");
_Static_assert(sizeof(odr_options) == 48, "odr_options size");
_Static_assert(offsetof(odr_options, model) == 24, "odr_options.model");
_Static_assert(offsetof(odr_options, api_key) == 40, "odr_options.api_key");
_Static_assert(sizeof(odr_event) == 1048, "odr_event size");
_Static_assert(offsetof(odr_event, id) == 8, "odr_event.id");
_Static_assert(offsetof(odr_event, text) == 24, "odr_event.text");

/* Real-time producer for the voice teardown race: pushes until told to stop, whatever the voice state. */
static volatile int g_push_run = 1;
static void *push_loop(void *arg) {
  odr_runtime *rt = (odr_runtime *)arg;
  uint8_t pcm[480];
  memset(pcm, 0, sizeof pcm);
  while (__atomic_load_n(&g_push_run, __ATOMIC_ACQUIRE)) odr_push_audio(rt, pcm, sizeof pcm);
  return NULL;
}

int main(void) {
  CHECK(odr_abi_version_get() == ODR_ABI_VERSION);

  odr_options opts;
  memset(&opts, 0, sizeof opts);
  opts.struct_size = sizeof opts;
  opts.confirm_mode = ODR_CONFIRM_UI;
  opts.flags = ODR_OPT_SIMULATE | ODR_OPT_NO_TAKEOVER;
  /* Empty key: no OPENAI_API_KEY or Keychain fallback, so no test ever opens a live provider connection. */
  opts.api_key = "";

  /* Failed creation must release its handle (it holds a copy of the key): oversized strings are rejected with -5. */
  {
    char big[400];
    memset(big, 'k', sizeof big - 1);
    big[sizeof big - 1] = 0;
    odr_options bad = opts;
    bad.api_key = big;
    odr_runtime *none = NULL;
#if defined(__GLIBC__) && defined(__GLIBC_PREREQ)
#if __GLIBC_PREREQ(2, 33)
    size_t before = mallinfo2().uordblks + mallinfo2().hblkhd; /* heap and mmapped chunks */
#endif
#endif
    for (int i = 0; i < 4000; i++) CHECK(odr_create(&bad, &none) == -5 && none == NULL);
#if defined(__GLIBC__) && defined(__GLIBC_PREREQ)
#if __GLIBC_PREREQ(2, 33)
    CHECK(mallinfo2().uordblks + mallinfo2().hblkhd - before < 64 * 1024); /* 4000 leaked handles: ~1.8 MB */
#endif
#endif
  }

  odr_runtime *rt = NULL;
  CHECK(odr_create(&opts, &rt) == 0 && rt != NULL);

  odr_lifecycle_snapshot snap;
  memset(&snap, 0, sizeof snap);
  snap.struct_size = sizeof snap;
  snap.abi_version = ODR_ABI_VERSION;
  CHECK(odr_snapshot(rt, &snap) == 0);
  CHECK(snap.phase == ODR_PHASE_IDLE);
  CHECK((snap.capabilities & ODR_CAP_IS_ACTIVE) == 0);

  /* Submit a local command in auto mode via v2 API and verify single correlated finished outcome. */
  odr_admit_result admit;
  memset(&admit, 0, sizeof admit);
  admit.struct_size = sizeof admit;
  admit.abi_version = ODR_ABI_VERSION;
  CHECK(odr_submit_v2(rt, "help", 4, ODR_SUBMIT_AUTO, &admit) == 0);
  CHECK(admit.status == ODR_ADMIT_ACCEPTED && admit.task_id != 0);

  int saw_finished = 0;
  odr_event_v2 ev;
  memset(&ev, 0, sizeof ev);
  ev.struct_size = sizeof ev;
  ev.abi_version = ODR_ABI_VERSION;
  while (odr_next_event_v2(rt, 500, &ev) == 1) {
    if (ev.kind == ODR_EV_FINISHED && ev.task_id == admit.task_id) {
      saw_finished++;
      CHECK(ev.outcome == ODR_OUTCOME_DONE);
      break;
    }
  }
  CHECK(saw_finished == 1);

  /* Pause when idle must be rejected cleanly with invalid_state. */
  memset(&admit, 0, sizeof admit);
  admit.struct_size = sizeof admit;
  admit.abi_version = ODR_ABI_VERSION;
  CHECK(odr_pause(rt, &admit) == 0);
  CHECK(admit.status == ODR_ADMIT_REJECTED_INVALID_STATE);

  /* Stale confirm must be rejected cleanly. */
  memset(&admit, 0, sizeof admit);
  admit.struct_size = sizeof admit;
  admit.abi_version = ODR_ABI_VERSION;
  CHECK(odr_confirm_v2(rt, 9999, 9999, 1, 1, &admit) == 0);
  CHECK(admit.status == ODR_ADMIT_REJECTED_STALE || admit.status == ODR_ADMIT_REJECTED_INVALID_STATE);

  /* Unknown submit discriminants are rejected, never coerced, and a bad output header is refused before any side
     effect (no task is admitted, so the snapshot revision is unchanged). */
  CHECK(odr_snapshot(rt, &snap) == 0);
  const uint64_t rev0 = snap.revision;
  CHECK(odr_submit(rt, "help", 4, 7) == -3);
  memset(&admit, 0, sizeof admit);
  admit.struct_size = sizeof admit;
  admit.abi_version = ODR_ABI_VERSION;
  CHECK(odr_submit_v2(rt, "help", 4, 7, &admit) == -3);
  admit.struct_size = 4;
  CHECK(odr_submit_v2(rt, "help", 4, ODR_SUBMIT_AUTO, &admit) == -2);
  CHECK(odr_stop_v2(rt, &admit) == -2);
  admit.struct_size = sizeof admit;
  admit.abi_version = ODR_ABI_VERSION + 1;
  CHECK(odr_pause(rt, &admit) == -2);
  CHECK(odr_snapshot(rt, &snap) == 0);
  CHECK(snap.revision == rev0);

  /* Voice teardown while a real-time producer keeps pushing: every stop waits for in-flight pushes. */
  pthread_t pusher;
  CHECK(pthread_create(&pusher, NULL, push_loop, rt) == 0);
  for (int i = 0; i < 20; i++) {
    CHECK(odr_voice_start(rt, 1) == 0);
    odr_voice_stop(rt);
  }
  CHECK(odr_voice_start(rt, 1) == 0); /* left running: odr_destroy stops it after the producer quits */
  __atomic_store_n(&g_push_run, 0, __ATOMIC_RELEASE);
  CHECK(pthread_join(pusher, NULL) == 0);

  /* Version mismatch rejected without UB. */
  snap.struct_size = 4;
  CHECK(odr_snapshot(rt, &snap) != 0);

  odr_destroy(rt);
  printf("c_runtime_abi_test: OK\n");
  return 0;
}
