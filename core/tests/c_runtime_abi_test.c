/* C consumer of libmoonwake.a (include/moonwake.h): verifies additive ABI v1 lifecycle layout and behavior. */
#include "moonwake.h"

#include <stddef.h>
#include <stdio.h>
#include <string.h>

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

int main(void) {
  CHECK(odr_abi_version_get() == ODR_ABI_VERSION);

  odr_options opts;
  memset(&opts, 0, sizeof opts);
  opts.struct_size = sizeof opts;
  opts.confirm_mode = ODR_CONFIRM_UI;
  opts.flags = ODR_OPT_SIMULATE | ODR_OPT_NO_TAKEOVER;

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

  /* Version mismatch rejected without UB. */
  snap.struct_size = 4;
  CHECK(odr_snapshot(rt, &snap) != 0);

  odr_destroy(rt);
  printf("c_runtime_abi_test: OK\n");
  return 0;
}
