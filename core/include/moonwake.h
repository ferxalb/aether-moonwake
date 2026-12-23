/* AETHER Moonwake runtime C ABI (libmoonwake.a). Embeds the complete headless engine: the sans-I/O core (moonwake_core.h), the
 * provider session, the agent loop, the live desktop spatial map and the platform layer (Linux X11/AT-SPI2 or
 * macOS), with its own bounded worker threads.
 *
 * Threading: every function may be called from any thread. odr_next_event blocks the caller up to the timeout;
 * call it from a dedicated thread. No callbacks re-enter the caller. Strings are borrowed for the call.
 * Version: ODR_ABI_VERSION. */
#ifndef MOONWAKE_RUNTIME_H
#define MOONWAKE_RUNTIME_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#if defined(__clang__)
#define ODR_NONNULL _Nonnull
#define ODR_NULLABLE _Nullable
#else
#define ODR_NONNULL
#define ODR_NULLABLE
#endif

#define ODR_ABI_VERSION 1u

typedef struct odr_runtime odr_runtime;

enum {
    ODR_CONFIRM_DIALOG = 0, /* system alert (works headless) */
    ODR_CONFIRM_UI = 1,     /* the embedder answers ODR_EV_CONFIRM_REQUEST with odr_confirm / odr_safety_answer */
    ODR_CONFIRM_DENY = 2,
};

enum {
    ODR_OPT_SIMULATE = 1u << 0,    /* synthetic screen; nothing is clicked or typed (tests) */
    ODR_OPT_FORCE_HTTP = 1u << 1,  /* HTTP streaming instead of the WebSocket session */
    ODR_OPT_NO_TAKEOVER = 1u << 2, /* do not stop on human input (not recommended) */
    ODR_OPT_ASK_EVERY_TIME = 1u << 3, /* ask before every consequential step, not only severe ones */
};

typedef struct odr_options {
    uint32_t struct_size; /* sizeof(odr_options) */
    uint32_t max_width;   /* screenshot width in model space; 0 = 1280 */
    uint32_t confirm_mode;
    uint32_t flags;
    uint32_t max_steps; /* 0 = 60 */
    uint32_t context_window_k; /* model context window in 1024-token units; 0 = not declared (a default is assumed) */
    const char *ODR_NULLABLE model;            /* NUL-terminated; NULL = default */
    const char *ODR_NULLABLE reasoning_effort; /* "none" | "low" | "medium" | "high"; NULL = "low" */
    const char *ODR_NULLABLE api_key;          /* NULL = OPENAI_API_KEY, then the Keychain */
} odr_options;

enum {
    ODR_EV_STATUS = 1,
    ODR_EV_ASSISTANT = 2,
    ODR_EV_ASSISTANT_DELTA = 3,
    ODR_EV_ACTION = 4,
    ODR_EV_WARNING = 5,
    ODR_EV_USAGE = 6,
    ODR_EV_CONFIRM_REQUEST = 7, /* id = action id (0 = provider safety check: approve with odr_safety_answer_v2
                                   and the confirm_id from odr_snapshot) */
    ODR_EV_FINISHED = 8,        /* id = 1 done, 2 failed, 3 stopped. A request accepted before a Stop is settled
                                   as stopped under its own admitted task_id without starting */
    ODR_EV_TRANSCRIPT = 9,
    ODR_EV_LOCAL_RESULT = 10,   /* id = 0 succeeded (verified), 1 failed, refused, ambiguous or unverified. Text
                                   controls submitted with odr_submit or odr_submit_v2 ("stop", "resume") are
                                   acknowledged with this kind under their own request id; only submitted text
                                   controls receive that acknowledgement. The direct control calls (odr_stop_v2,
                                   odr_resume_v2, odr_pause) emit no ODR_EV_LOCAL_RESULT: their odr_admit_result
                                   and the snapshot report them (a resume also emits an ODR_EV_STATUS event) */
    ODR_EV_TAKEOVER = 11,
    ODR_EV_ERROR = 12,
    ODR_EV_TRANSCRIPT_PARTIAL = 13,
    ODR_EV_SPEECH = 14,
    ODR_EV_ADMITTED = 15,       /* id = admitted request id; task_id = the task it joined (a live correction keeps its parent) */
};

typedef struct odr_event {
    uint32_t kind;
    uint32_t len; /* bytes of text (UTF-8, not NUL-terminated) */
    uint64_t id;
    uint64_t t_ns; /* monotonic */
    char text[1024];
} odr_event;

/* Submission modes. Any other value is rejected with -3 by odr_submit and odr_submit_v2 (nothing is submitted). */
enum { ODR_SUBMIT_AUTO = 0, ODR_SUBMIT_TASK = 1, ODR_SUBMIT_LOCAL = 2 };

uint32_t odr_abi_version_get(void);
int32_t odr_create(const odr_options *ODR_NULLABLE opts, odr_runtime *ODR_NULLABLE *ODR_NONNULL out);
/* Stops every worker (a pending system confirmation alert is withdrawn and counts as denied), joins them and frees
 * the runtime. No other call on the same handle may be in progress or follow; the handle is invalid afterwards. */
void odr_destroy(odr_runtime *ODR_NULLABLE rt);
int32_t odr_submit(odr_runtime *ODR_NULLABLE rt, const char *ODR_NULLABLE text, size_t len, uint32_t mode);
void odr_cancel(odr_runtime *ODR_NULLABLE rt);
void odr_resume(odr_runtime *ODR_NULLABLE rt);
void odr_confirm(odr_runtime *ODR_NULLABLE rt, uint64_t action_id, uint32_t approved);
void odr_safety_answer(odr_runtime *ODR_NULLABLE rt, uint32_t approved);
int32_t odr_next_event(odr_runtime *ODR_NULLABLE rt, int32_t timeout_ms, odr_event *ODR_NULLABLE out);
void odr_set_api_key(odr_runtime *ODR_NULLABLE rt, const char *ODR_NULLABLE key, size_t len);
uint32_t odr_has_api_key(odr_runtime *ODR_NULLABLE rt);
size_t odr_status_json(odr_runtime *ODR_NULLABLE rt, char *ODR_NULLABLE buf, size_t cap);
size_t odr_capabilities_json(char *ODR_NULLABLE buf, size_t cap);
size_t odr_desk_exec(odr_runtime *ODR_NULLABLE rt, const char *ODR_NULLABLE cmd, size_t cmd_len, uint32_t refresh,
                     char *ODR_NULLABLE out_buf, size_t out_cap);
int32_t odr_cursor_state(odr_runtime *ODR_NULLABLE rt, void *ODR_NULLABLE out_moonwake_cursor_state);
int32_t odr_voice_start(odr_runtime *ODR_NULLABLE rt, uint32_t external_audio);
void odr_voice_stop(odr_runtime *ODR_NULLABLE rt);
void odr_push_audio(odr_runtime *ODR_NULLABLE rt, const void *ODR_NULLABLE pcm16, size_t len);
uint32_t odr_permissions(void); /* bit 0 Accessibility, bit 1 Screen Recording */
void odr_request_permissions(uint32_t bits);
int32_t odr_key_save(const char *ODR_NULLABLE key, size_t len);
void odr_key_delete(void);
uint32_t odr_key_stored(void);

/* Additive lifecycle & control extensions (ABI 1, versioned by struct_size & abi_version). */
enum {
    ODR_TASK_NONE = 0,
    ODR_TASK_LOCAL = 1,
    ODR_TASK_PROCEDURE = 2,
    ODR_TASK_MODEL = 3,
    ODR_TASK_COMPOSITE = 4,
};

enum {
    ODR_PHASE_IDLE = 0,
    ODR_PHASE_STARTING = 1,
    ODR_PHASE_WORKING = 2,
    ODR_PHASE_AWAITING_CONFIRM = 3,
    ODR_PHASE_PAUSED = 4,
    ODR_PHASE_STOPPING = 5,
    ODR_PHASE_COMPLETED = 6,
    ODR_PHASE_UNVERIFIED = 7,
    ODR_PHASE_FAILED = 8,
    ODR_PHASE_STOPPED = 9,
};

enum {
    ODR_OUTCOME_NONE = 0,
    ODR_OUTCOME_DONE = 1,
    ODR_OUTCOME_FAILED = 2,
    ODR_OUTCOME_STOPPED = 3,
    ODR_OUTCOME_UNVERIFIED = 4,
};

enum {
    ODR_CAP_CAN_STOP = 1u << 0,
    ODR_CAP_CAN_PAUSE = 1u << 1,
    ODR_CAP_CAN_RESUME = 1u << 2,
    ODR_CAP_NEEDS_CONFIRM = 1u << 3,
    ODR_CAP_IS_ACTIVE = 1u << 4,
    ODR_CAP_IS_WORKING = 1u << 5,
    ODR_CAP_IS_TERMINAL = 1u << 6,
};

enum {
    ODR_ADMIT_ACCEPTED = 0,
    ODR_ADMIT_REJECTED_EMPTY = 1,
    ODR_ADMIT_REJECTED_QUEUE_FULL = 2,
    ODR_ADMIT_REJECTED_NOT_RUNNING = 3,
    ODR_ADMIT_REJECTED_INVALID_STATE = 4,
    ODR_ADMIT_REJECTED_STALE = 5,
    ODR_ADMIT_REJECTED_BUSY = 6,
};

typedef struct odr_admit_result {
    uint32_t struct_size; /* sizeof(odr_admit_result) */
    uint32_t abi_version; /* ODR_ABI_VERSION */
    uint32_t status;      /* ODR_ADMIT_* */
    uint32_t gen;
    uint64_t task_id;
    uint64_t revision;
} odr_admit_result;

typedef struct odr_lifecycle_snapshot {
    uint32_t struct_size; /* sizeof(odr_lifecycle_snapshot) */
    uint32_t abi_version; /* ODR_ABI_VERSION */
    uint64_t task_id;
    uint64_t revision;
    uint32_t gen;
    uint32_t kind;         /* ODR_TASK_* */
    uint32_t phase;        /* ODR_PHASE_* */
    uint32_t outcome;      /* ODR_OUTCOME_* */
    uint32_t pause_reason; /* 0 none, 1 user, 2 takeover, 3 conflict */
    uint32_t capabilities; /* ODR_CAP_* bitmask */
    uint64_t confirm_id;
    uint32_t confirm_kind; /* 0 none, 1 action, 2 safety */
    uint32_t voice_active; /* 0 or 1 */
    uint64_t confirm_action_id;
    uint64_t started_ns;
    uint64_t finished_ns;
    uint32_t summary_len;
    uint32_t confirm_text_len;
    char summary[256];
    char confirm_text[512];
} odr_lifecycle_snapshot;

typedef struct odr_event_v2 {
    uint32_t struct_size; /* sizeof(odr_event_v2) */
    uint32_t abi_version; /* ODR_ABI_VERSION */
    uint32_t kind;
    uint32_t len;
    uint64_t id;
    uint64_t t_ns;
    uint64_t task_id;
    uint64_t op_id;
    uint64_t revision;
    uint32_t gen;
    uint32_t outcome;
    char text[1024];
} odr_event_v2;

/* The *_v2 controls validate a non-NULL `out` header (struct_size, abi_version) before acting: -2 means nothing
   was applied. odr_confirm_v2 with task_id or confirm_id 0 binds by action_id (unique for the runtime's
   lifetime) to the confirmation pending when the call is admitted (a standalone desk step has task_id 0); an
   approval with action_id 0 is rejected as stale. A safety-check approval (odr_safety_answer_v2, and the legacy
   odr_safety_answer) must carry the confirm_id it answers, so a stale approval can never authorize a newer prompt;
   an unidentified denial is still honored. Audio: odr_push_audio may race
   odr_voice_stop from another thread; stop waits for in-flight pushes before freeing (push never blocks). */
int32_t odr_snapshot(odr_runtime *ODR_NULLABLE rt, odr_lifecycle_snapshot *ODR_NULLABLE out);
int32_t odr_submit_v2(odr_runtime *ODR_NULLABLE rt, const char *ODR_NULLABLE text, size_t len, uint32_t mode,
                      odr_admit_result *ODR_NULLABLE out);
int32_t odr_pause(odr_runtime *ODR_NULLABLE rt, odr_admit_result *ODR_NULLABLE out);
int32_t odr_resume_v2(odr_runtime *ODR_NULLABLE rt, odr_admit_result *ODR_NULLABLE out);
int32_t odr_stop_v2(odr_runtime *ODR_NULLABLE rt, odr_admit_result *ODR_NULLABLE out);
int32_t odr_confirm_v2(odr_runtime *ODR_NULLABLE rt, uint64_t task_id, uint64_t confirm_id, uint64_t action_id,
                       uint32_t approved, odr_admit_result *ODR_NULLABLE out);
int32_t odr_safety_answer_v2(odr_runtime *ODR_NULLABLE rt, uint64_t task_id, uint64_t confirm_id, uint32_t approved,
                             odr_admit_result *ODR_NULLABLE out);
int32_t odr_next_event_v2(odr_runtime *ODR_NULLABLE rt, int32_t timeout_ms, odr_event_v2 *ODR_NULLABLE out);

#ifdef __cplusplus
}
#endif
#endif
