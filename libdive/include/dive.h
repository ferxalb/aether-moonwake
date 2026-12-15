/*
 * libdive — portable, sans-I/O computer-interaction engine core. C ABI, version 1.
 *
 * Contract
 *  - libdive never allocates, never blocks, never performs I/O and never calls back into the host.
 *  - The host provides all memory at dive_create (size from dive_memory_size, 64-byte aligned).
 *  - dive_feed / dive_poll / dive_ax_delta / dive_stats must be called from one thread at a time (the engine
 *    thread). dive_cancel and dive_current_gen may be called from any thread, including signal handlers.
 *  - Inbound pointers are borrowed for the duration of the call. Outbound pointers (command text) stay valid
 *    until the next call into the same engine.
 *  - Time is passed in (monotonic nanoseconds). The engine never reads a clock. If dive_poll returns a
 *    next_deadline_ns of UINT64_MAX, the engine needs no wakeup until the next event.
 *  - Any dive_feed invalidates the deadline of earlier polls: call dive_poll again before sleeping. This includes
 *    feeds made while handling the commands of a poll (acks, results, input drained meanwhile). Measured on X11:
 *    sleeping on the stale deadline delayed a human takeover by 85 ms.
 *  - Before posting each input slice, a host must check cmd.gen == dive_current_gen(engine); otherwise drop it.
 *  - Enumerations are plain uint32_t. Unknown values are rejected with DIVE_INVALID, never undefined behavior.
 */
#ifndef DIVE_H
#define DIVE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#if defined(__clang__)
#define DIVE_NONNULL _Nonnull
#define DIVE_NULLABLE _Nullable
#else
#define DIVE_NONNULL
#define DIVE_NULLABLE
#endif

#define DIVE_ABI_VERSION 1u
#define DIVE_NO_DEADLINE UINT64_MAX
#define DIVE_MAX_OBS_RECTS 8
/* dive_config.flags */
#define DIVE_CFG_NO_AX_COVER (1u << 0) /* only subsume damage in authoritative elements whose content changed (v0 rule) */
#define DIVE_CFG_TRUST_AX (1u << 1)    /* trust DIVE_AX_AUTHORITATIVE unconditionally (revision 1; implied by a v1-size config) */
#define DIVE_CFG_SCHED_ABSOLUTE (1u << 2) /* observation due at first triggering change + coalesce_ns, never restarted */
#define DIVE_CFG_SCHED_NOISE (1u << 3)    /* periodic/continuous change sources do not trigger observations */
#define DIVE_CFG_SCHED_ADAPTIVE_CAPTURE (1u << 4) /* fast capture when armed; idle cadence only during noise-only change */
#define DIVE_CFG_SCHED_PLAN (1u << 5)     /* hold observations while a plan executes; verify each action's effect locally */
#define DIVE_CFG_SCHED_V2 (DIVE_CFG_SCHED_ABSOLUTE | DIVE_CFG_SCHED_NOISE | DIVE_CFG_SCHED_ADAPTIVE_CAPTURE | DIVE_CFG_SCHED_PLAN)
#define DIVE_CFG_BACKGROUND_FIRST (1u << 6) /* independent virtual cursor, conflict-aware interruption, explicit foreground auth */
/* struct_size values accepted by dive_memory_size/dive_create (revision 1 = revision 1 semantics, see dive_config) */
#define DIVE_CONFIG_SIZE_V1 128u
#define DIVE_STATS_SIZE_V1 144u
#define DIVE_AUDIT_NEVER 0xFFFFFFFFu

typedef struct dive_engine dive_engine;

typedef enum {
  DIVE_OK = 0,
  DIVE_FULL = 1,    /* bounded storage full; the item was not applied */
  DIVE_INVALID = 2, /* failed validation; the item was not applied (others in the batch were) */
  DIVE_NOMEM = 3,   /* provided memory too small or not 64-byte aligned */
  DIVE_VERSION = 4  /* abi_version / struct_size mismatch */
} dive_status;

typedef struct { int32_t x, y, w, h; } dive_rect;
typedef struct { const uint8_t *DIVE_NULLABLE ptr; uint32_t len; uint32_t _pad; } dive_bytes;

typedef struct {
  uint32_t abi_version;         /* DIVE_ABI_VERSION */
  uint32_t struct_size;         /* sizeof(dive_config) */
  uint32_t display_w, display_h;/* capture/model coordinate space, pixels */
  uint32_t tile_px;             /* damage tile edge: power of two, 8..512 */
  uint32_t patch_px;            /* provider vision patch edge for token estimates */
  uint32_t keyframe_token_cap;  /* provider cost of one full frame after its own downscaling */
  uint32_t keyframe_damage_pct; /* damaged area above this percent -> keyframe instead of crops */
  uint32_t max_crops;           /* 1..DIVE_MAX_OBS_RECTS */
  uint32_t max_elements;        /* accessibility mirror capacity */
  uint32_t max_removals;        /* removed-element log capacity (overflow forces "!resync") */
  uint32_t max_actions;         /* pending action capacity */
  uint32_t max_inflight_obs;    /* unacknowledged observations allowed (backpressure) */
  uint32_t token_budget_per_min;/* vision token bucket; 0 = unlimited */
  uint32_t token_burst;          /* bucket size in tokens, <= 1,000,000 */
  uint32_t type_chunk;          /* max characters per typed input slice */
  uint32_t confirm_risk;        /* risk >= this requires human confirmation */
  uint32_t flags;                /* DIVE_CFG_* bits; unknown bits are rejected */
  uint64_t settle_ns;           /* quiet time before observing */
  uint64_t max_staleness_ns;    /* observe anyway once a change is this old */
  uint64_t action_timeout_ns;
  uint64_t confirm_timeout_ns;
  uint64_t obs_timeout_ns;
  uint64_t capture_idle_ns;     /* requested capture interval when nothing is happening */
  uint64_t capture_active_ns;   /* requested capture interval while acting / settling */
  /* ---- revision 2. A caller passing struct_size == DIVE_CONFIG_SIZE_V1 is not read past this point
   * and gets the revision 1 behavior exactly (these fields at their defaults, DIVE_CFG_TRUST_AX implied).
   * Without DIVE_CFG_TRUST_AX, AX is untrusted: damage inside an authoritative element is described by AX only if
   * the element's AX state changed in the same window or the damage is cosmetic-sized; unexplained damage removes
   * the element from AX cover ("strike"); every ax_audit_every-th covered change is sent as pixels too. */
  /* For each field below, 0 selects the default (so a zero-initialised struct is valid). */
  uint64_t coalesce_ns;         /* DIVE_CFG_SCHED_ABSOLUTE window (default 120 ms) */
  uint64_t noise_refresh_ns;    /* longest wait of noise / ignored changes (default 10 s) */
  uint64_t effect_timeout_ns;   /* DIVE_CFG_SCHED_PLAN: wait for a visible effect (default 1 s) */
  uint32_t cosmetic_max_px;     /* unexplained damage up to this area (or <= 4 px thin) is cosmetic (default 1024) */
  uint32_t ax_audit_every;      /* spot-check period of covered AX changes (default 8; DIVE_AUDIT_NEVER disables) */
} dive_config;

/* ---------------------------------------------------------------- events (host -> engine) */
enum {
  DIVE_EV_FRAME = 1, DIVE_EV_AX_UPSERT = 2, DIVE_EV_AX_REMOVE = 3, DIVE_EV_AX_RESET = 4,
  DIVE_EV_USER_INPUT = 5, DIVE_EV_RESUME = 6, DIVE_EV_ACTION_PROPOSE = 7, DIVE_EV_ACTION_RESULT = 8,
  DIVE_EV_CONFIRM = 9, DIVE_EV_OBS_ACK = 10, DIVE_EV_OBS_REQUEST = 11, DIVE_EV_CANCEL = 12, DIVE_EV_SESSION = 13,
  DIVE_EV_INTEREST = 14, /* revision 2: task-aware observation selection */
  DIVE_EV_FOCUS = 15,    /* snapshot-bound focused app/window */
  DIVE_EV_SPEECH_ONSET = 16, /* voice VAD barge-in */
  DIVE_EV_CORRECTION = 17,   /* live conversational correction */
  DIVE_EV_PROVIDER_CAPS = 18, /* provider capability negotiation */
  DIVE_EV_WINDOW_STATE = 19,  /* tracked window geometry/visibility/occlusion */
  DIVE_EV_FOREGROUND_AUTH = 20 /* explicit foreground/global-input authorization */
};
enum { DIVE_FRAME_COMPLETE = 0, DIVE_FRAME_IDLE = 1, DIVE_FRAME_BLANK = 2, DIVE_FRAME_STARTED = 3,
       DIVE_FRAME_SUSPENDED = 4, DIVE_FRAME_STOPPED = 5 };
enum { DIVE_AX_AUTHORITATIVE = 1u << 0, DIVE_AX_SECURE = 1u << 1, DIVE_AX_FOCUSED = 1u << 2, DIVE_AX_ENABLED = 1u << 3 };
enum { DIVE_INPUT_EMERGENCY = 1u << 0, DIVE_INPUT_KEYBOARD = 1u << 1, DIVE_INPUT_POINTER = 1u << 2, DIVE_INPUT_CLICK = 1u << 3 };
enum { DIVE_WIN_VISIBLE = 1u << 0, DIVE_WIN_OCCLUDED = 1u << 1, DIVE_WIN_OFF_WORKSPACE = 1u << 2, DIVE_WIN_CLOSED = 1u << 3 };
enum { DIVE_ACT_CLICK = 1, DIVE_ACT_DOUBLE_CLICK = 2, DIVE_ACT_TYPE = 3, DIVE_ACT_KEY = 4, DIVE_ACT_SCROLL = 5,
       DIVE_ACT_MOVE = 6,      /* pointer move; not spatially validated */
       DIVE_ACT_DRAG = 7,      /* from (x, y) to arg = (x2 << 16) | y2 */
       DIVE_ACT_AX_PRESS = 8,  /* press accessibility element `target` */
       DIVE_ACT_SET_VALUE = 9, /* set `target`'s value to `text` (never sliced) */
       DIVE_ACT_BG_CLICK = 10, /* window-targeted background click */
       DIVE_ACT_BG_DOUBLE_CLICK = 11,
       DIVE_ACT_BG_SCROLL = 12,
       DIVE_ACT_BG_TYPE = 13,
       DIVE_ACT_BG_KEY = 14 };
enum { DIVE_REQ_KEYFRAME = 1, DIVE_REQ_ZOOM = 2, DIVE_REQ_AX_FULL = 3 };
/* watch: changes there are observed within two active capture frames; ignore: changes wholly inside wait like noise */
enum { DIVE_INTEREST_CLEAR_ALL = 0, DIVE_INTEREST_WATCH = 1, DIVE_INTEREST_IGNORE = 2, DIVE_INTEREST_REMOVE = 3 };

/* A frame with status COMPLETE and n_rects == 0 carries no damage. Hosts without damage information must pass
 * one full-display rect. More than 1024 rects are treated as full-display damage. */
typedef struct { uint32_t status; uint32_t n_rects; const dive_rect *DIVE_NULLABLE rects; } dive_ev_frame;
typedef struct {
  uint64_t id, parent; uint32_t role, flags; dive_rect frame; dive_bytes label, value;
} dive_ev_ax;
typedef struct { uint64_t id; } dive_ev_ax_id;
typedef struct { uint32_t device, flags; int32_t x, y, pid; uint32_t _pad2; uint64_t window_id; } dive_ev_input;
typedef struct {
  uint64_t action_id;
  uint64_t planned_at;  /* the cmd.seq of the observation the plan was based on */
  uint64_t target;      /* element id, or 0 */
  uint32_t gen;         /* generation the plan belongs to */
  uint32_t kind;        /* DIVE_ACT_* */
  int32_t x, y;
  uint32_t risk;        /* >= config.confirm_risk -> confirmation required */
  uint32_t arg;         /* key code / button / scroll amount (host-defined) */
  dive_bytes text;      /* <= 256 bytes */
  uint64_t window_id;   /* target window id for background delivery or validation (0 = unspecified) */
} dive_ev_propose;
typedef struct { uint64_t action_id; uint32_t ok, _pad; } dive_ev_result;
typedef struct { uint64_t action_id; uint32_t approved, _pad; } dive_ev_confirm;
typedef struct { uint64_t obs_id; } dive_ev_ack;
typedef struct { uint32_t what, _pad; dive_rect rect; } dive_ev_request;
typedef struct { uint32_t active, _pad; } dive_ev_session;
/* elem != 0: the element's current frame; otherwise rect. At most 16 entries (DIVE_FULL beyond). */
typedef struct { uint32_t mode, _pad; uint64_t elem; dive_rect rect; } dive_ev_interest;
typedef struct { int32_t pid; uint32_t _pad; uint64_t window_id; } dive_ev_focus;
typedef struct { uint32_t active, _pad; } dive_ev_speech_onset;
typedef struct { uint32_t mode, _pad; dive_bytes text; } dive_ev_correction;
enum { DIVE_PCAP_IMAGES = 1u << 0, DIVE_PCAP_AUDIO = 1u << 1, DIVE_PCAP_CROPS = 1u << 2 };
typedef struct { uint32_t flags, patch_px, keyframe_token_cap, token_budget_per_min; } dive_ev_provider_caps;
typedef struct { uint64_t window_id; int32_t pid; uint32_t flags; dive_rect bounds; } dive_ev_window_state;
typedef struct { uint32_t authorized, _pad; uint64_t window_id, duration_ns; } dive_ev_foreground_auth;

typedef struct {
  uint32_t kind;  /* DIVE_EV_* */
  uint32_t _pad;
  uint64_t t_ns;  /* informational host timestamp */
  union {
    dive_ev_frame frame; dive_ev_ax ax; dive_ev_ax_id ax_id; dive_ev_input input; dive_ev_propose propose;
    dive_ev_result result; dive_ev_confirm confirm; dive_ev_ack ack; dive_ev_request request; dive_ev_session session;
    dive_ev_interest interest; dive_ev_focus focus; dive_ev_speech_onset speech_onset;
    dive_ev_correction correction; dive_ev_provider_caps provider_caps;
    dive_ev_window_state window_state; dive_ev_foreground_auth foreground_auth;
  } u;
} dive_event;

/* ---------------------------------------------------------------- commands (engine -> host) */
enum {
  DIVE_CMD_POST_INPUT = 1, DIVE_CMD_OBSERVE = 2, DIVE_CMD_CONFIRM_REQUEST = 3, DIVE_CMD_REJECT = 4,
  DIVE_CMD_PROVIDER_CANCEL = 5, DIVE_CMD_AUDIO_STOP = 6, DIVE_CMD_OVERLAY_CLEAR = 7, DIVE_CMD_SET_CAPTURE = 8,
  DIVE_CMD_GEN_CHANGED = 9, DIVE_CMD_AX_RESYNC = 10, DIVE_CMD_ACTION_DONE = 11, DIVE_CMD_CURSOR_UPDATE = 12
};
enum { DIVE_OBS_AX_DELTA = 1u << 0, DIVE_OBS_CROPS = 1u << 1, DIVE_OBS_KEYFRAME = 1u << 2, DIVE_OBS_ZOOM = 1u << 3 };
enum { DIVE_REJ_CANCELLED = 1, DIVE_REJ_TAKEOVER = 2, DIVE_REJ_STALE = 3, DIVE_REJ_FULL = 4, DIVE_REJ_INVALID = 5,
       DIVE_REJ_DENIED = 6, DIVE_REJ_TIMEOUT = 7, DIVE_REJ_FAILED = 8, DIVE_REJ_SECURE = 9,
       DIVE_REJ_NO_EFFECT = 10, /* DIVE_CFG_SCHED_PLAN: an earlier action of the plan had no visible effect */
       DIVE_REJ_FOCUS_CHANGED = 11, /* focused app/window changed after planned_at */
       DIVE_REJ_FOREGROUND_REQUIRED = 12, /* foreground/global input requires explicit authorization */
       DIVE_REJ_CONFLICT = 13, /* human interacted with the active background target/window */
       DIVE_REJ_AX_CONTRADICTION = 14 /* accessibility metadata contradicted live geometry/state */ };
/* dive_cmd_reject.detail of DIVE_CMD_ACTION_DONE */
enum { DIVE_EFFECT_UNVERIFIED = 0, DIVE_EFFECT_SEEN = 1, DIVE_EFFECT_NONE = 2 };
enum { DIVE_GEN_TAKEOVER = 1, DIVE_GEN_CANCEL_EVENT = 2, DIVE_GEN_CANCEL_ASYNC = 3, DIVE_GEN_CORRECTION = 4, DIVE_GEN_CONFLICT = 5 };
enum { DIVE_CURSOR_IDLE = 0, DIVE_CURSOR_MOVING = 1, DIVE_CURSOR_HOVERING = 2, DIVE_CURSOR_CLICKING = 3,
       DIVE_CURSOR_TYPING = 4, DIVE_CURSOR_DRAGGING = 5, DIVE_CURSOR_SCROLLING = 6, DIVE_CURSOR_BLOCKED = 7 };
enum { DIVE_LANE_NONE = 0, DIVE_LANE_BG_SEMANTIC = 1, DIVE_LANE_BG_WINDOW = 2, DIVE_LANE_FG_SHARED = 3 };

typedef struct {
  int32_t x, y, from_x, from_y, to_x, to_y, win_x, win_y;
  dive_rect target_rect;
  uint64_t target_id, window_id;
  int32_t pid;
  uint32_t gen, interaction, lane, visible, progress_bps, click_pulse, _pad;
  uint64_t move_start_ns, move_duration_ns;
} dive_cursor_state_t;

typedef struct { uint32_t kind, arg; int32_t x, y; dive_bytes text; uint64_t window_id; } dive_cmd_post;
typedef struct {
  uint32_t what;      /* DIVE_OBS_* bitmask */
  uint32_t n_rects;
  dive_rect rects[DIVE_MAX_OBS_RECTS];
  uint64_t ax_from, ax_to; /* read the AX delta with dive_ax_delta(engine, ax_from, ...) */
  uint32_t token_estimate;
  uint32_t requested; /* emitted because the model asked */
} dive_cmd_observe;
typedef struct { uint32_t reason, detail; } dive_cmd_reject; /* detail: DIVE_EFFECT_* for ACTION_DONE */
typedef struct { uint64_t interval_ns; } dive_cmd_capture; /* 0 = stop capture */
typedef struct { uint32_t reason, flushed; } dive_cmd_gen;

typedef struct {
  uint32_t kind;  /* DIVE_CMD_* */
  uint32_t gen;
  uint64_t id;    /* action_id or obs_id */
  uint64_t seq;   /* world sequence at emission; plans cite an observation's seq as planned_at */
  union { dive_cmd_post post; dive_cmd_observe observe; dive_cmd_reject reject; dive_cmd_capture capture; dive_cmd_gen gen; dive_cursor_state_t cursor; } u;
} dive_command;

typedef struct {
  uint32_t struct_size; uint32_t gen; uint64_t seq;
  uint64_t events, events_invalid, frames_idle, observations, obs_tokens, obs_subsumed_tiles,
           obs_suppressed_redundant, obs_lost, actions_posted, actions_rejected, actions_stale, rejects_dropped,
           ax_overflow, obs_budget_waits;
  uint32_t elements, takeover;
  uint64_t memory_used;
  /* ---- revision 2; struct_size == DIVE_STATS_SIZE_V1 receives only the fields above */
  uint64_t noise_changes, burst_ends, plan_holds, effects_seen, effects_missing, ax_strikes, ax_audits;
  uint32_t interests, _pad;
} dive_stats_t;

/* ---------------------------------------------------------------- functions */
uint32_t dive_abi_version(void);
size_t dive_memory_size(const dive_config *DIVE_NULLABLE cfg); /* 0 if cfg is invalid */
dive_status dive_create(const dive_config *DIVE_NULLABLE cfg, void *DIVE_NULLABLE mem, size_t len,
                        dive_engine *DIVE_NULLABLE *DIVE_NULLABLE out);
/* Applies events in order. Returns DIVE_INVALID if any event was invalid (the others are applied), or stops at the
 * first DIVE_FULL. *accepted = number of events consumed. */
dive_status dive_feed(dive_engine *DIVE_NULLABLE e, uint64_t now_ns, const dive_event *DIVE_NULLABLE evs, uint32_t n,
                      uint32_t *DIVE_NULLABLE accepted);
/* Writes up to cap commands; returns the count. *next_deadline_ns: call again at or before this time
 * (== now_ns: immediately; DIVE_NO_DEADLINE: only after the next event). */
uint32_t dive_poll(dive_engine *DIVE_NULLABLE e, uint64_t now_ns, dive_command *DIVE_NULLABLE out, uint32_t cap,
                   uint64_t *DIVE_NULLABLE next_deadline_ns);
uint32_t dive_cancel(dive_engine *DIVE_NULLABLE e);                 /* thread-safe; returns the new generation */
uint32_t dive_current_gen(const dive_engine *DIVE_NULLABLE e);      /* thread-safe */
/* Text AX delta since `from` (whole lines only). Returns the size required; output is complete iff <= cap. */
size_t dive_ax_delta(const dive_engine *DIVE_NULLABLE e, uint64_t from, uint8_t *DIVE_NULLABLE buf, size_t cap);
dive_status dive_stats(dive_engine *DIVE_NULLABLE e, dive_stats_t *DIVE_NULLABLE out); /* set out->struct_size */
dive_status dive_cursor_state(const dive_engine *DIVE_NULLABLE e, dive_cursor_state_t *DIVE_NULLABLE out);

/* ---------------------------------------------------------------- pure-Zig intent, matching & context */
enum {
  DIVE_INTENT_EMPTY = 0, DIVE_INTENT_OPEN_APP = 1, DIVE_INTENT_FOCUS = 2, DIVE_INTENT_FIND = 3,
  DIVE_INTENT_CLICK = 4, DIVE_INTENT_DOUBLE_CLICK = 5, DIVE_INTENT_RIGHT_CLICK = 6,
  DIVE_INTENT_TYPE = 7, DIVE_INTENT_PRESS_KEY = 8, DIVE_INTENT_SCROLL = 9,
  DIVE_INTENT_LIST_WINDOWS = 10, DIVE_INTENT_LIST_ELEMENTS = 11, DIVE_INTENT_STOP = 12,
  DIVE_INTENT_RESUME = 13, DIVE_INTENT_HELP = 14, DIVE_INTENT_PICK_CANDIDATE = 15,
  DIVE_INTENT_REMOTE_NL = 16, DIVE_INTENT_UNSUPPORTED_KEY = 17
};
enum {
  DIVE_TURN_USER_TEXT = 1, DIVE_TURN_USER_VOICE = 2, DIVE_TURN_ASSISTANT_TEXT = 3,
  DIVE_TURN_TOOL_CALL = 4, DIVE_TURN_TOOL_RESULT = 5, DIVE_TURN_CORRECTION = 6, DIVE_TURN_LOCAL_FACT = 7
};

typedef struct {
  uint32_t kind;
  uint32_t arg;
  int16_t dx;
  int16_t dy;
  uint32_t arg_off;
  uint32_t arg_len;
  uint32_t _pad;
} dive_intent;

typedef struct {
  uint64_t id;
  dive_rect frame;
  uint32_t role;
  uint32_t flags;
  uint32_t score;
  uint32_t risk;
  uint32_t exact;
  uint32_t _pad;
} dive_match;

dive_status dive_parse_intent(const uint8_t *DIVE_NULLABLE ptr, uint32_t len, dive_intent *DIVE_NULLABLE out);
uint32_t dive_classify_risk(const uint8_t *DIVE_NULLABLE label_ptr, uint32_t label_len, uint32_t action_kind, uint32_t is_secure);
uint32_t dive_match_elements(const dive_engine *DIVE_NULLABLE e, const uint8_t *DIVE_NULLABLE query_ptr, uint32_t query_len,
                             dive_match *DIVE_NULLABLE out, uint32_t cap);
dive_status dive_context_set_goal(dive_engine *DIVE_NULLABLE e, const uint8_t *DIVE_NULLABLE ptr, uint32_t len);
dive_status dive_context_push(dive_engine *DIVE_NULLABLE e, uint64_t now_ns, uint32_t role, const uint8_t *DIVE_NULLABLE ptr, uint32_t len);
size_t dive_context_summary(const dive_engine *DIVE_NULLABLE e, uint8_t *DIVE_NULLABLE buf, size_t cap);

/* ---------------------------------------------------------------- desktop map (additive; independent of the engine)
 * A caller-owned block that mirrors windows, accessibility trees, damage and optional pixels, and answers a
 * deterministic text grammar (send "help"). It resolves and describes; it never executes anything. Calls must be
 * serialized per map. Pointers are borrowed for the duration of the call. */
typedef struct dive_desk dive_desk;
typedef dive_ev_ax dive_desk_ax;
size_t dive_desk_memory_size(uint32_t display_w, uint32_t display_h, uint32_t tile_px);
dive_status dive_desk_create(uint32_t display_w, uint32_t display_h, uint32_t tile_px, uint8_t *DIVE_NULLABLE mem, size_t len,
                             dive_desk *DIVE_NULLABLE *DIVE_NULLABLE out);
/* Returns the window slot, or -1. */
int32_t dive_desk_window(dive_desk *DIVE_NULLABLE d, uint64_t now_ns, const dive_ev_window_state *DIVE_NULLABLE ws,
                         const uint8_t *DIVE_NULLABLE title, uint32_t title_len, const uint8_t *DIVE_NULLABLE app, uint32_t app_len);
void dive_desk_snapshot_begin(dive_desk *DIVE_NULLABLE d, uint32_t slot);
uint32_t dive_desk_upsert(dive_desk *DIVE_NULLABLE d, uint64_t now_ns, uint32_t slot, const dive_desk_ax *DIVE_NULLABLE ax);
void dive_desk_snapshot_end(dive_desk *DIVE_NULLABLE d, uint64_t now_ns, uint32_t slot);
void dive_desk_damage(dive_desk *DIVE_NULLABLE d, uint64_t now_ns, const dive_rect *DIVE_NULLABLE rects, uint32_t n);
uint32_t dive_desk_pixels(dive_desk *DIVE_NULLABLE d, const uint8_t *DIVE_NULLABLE bgra, uint32_t w, uint32_t h, uint32_t stride);
size_t dive_desk_exec(dive_desk *DIVE_NULLABLE d, uint64_t now_ns, const uint8_t *DIVE_NULLABLE cmd, uint32_t cmd_len,
                      uint8_t *DIVE_NULLABLE out, size_t cap);

/* Layout checks: these values are asserted identically on the Zig side (src/tests.zig). */
_Static_assert(sizeof(dive_config) == 160, "dive_config layout");
_Static_assert(sizeof(dive_event) == 88, "dive_event layout");
_Static_assert(sizeof(dive_command) == 184, "dive_command layout");
_Static_assert(sizeof(dive_stats_t) == 208, "dive_stats layout");
_Static_assert(sizeof(dive_intent) == 24, "dive_intent layout");
_Static_assert(sizeof(dive_match) == 48, "dive_match layout");

#ifdef __cplusplus
}
#endif
#endif
