/*
 * libmoonwake_core — portable, sans-I/O computer-interaction engine core. C ABI, version 1.
 *
 * Contract
 *  - libmoonwake_core never allocates, never blocks, never performs I/O and never calls back into the host.
 *  - The host provides all memory at moonwake_create (size from moonwake_memory_size, 64-byte aligned).
 *  - moonwake_feed / moonwake_poll / moonwake_ax_delta / moonwake_stats must be called from one thread at a time (the engine
 *    thread). moonwake_cancel and moonwake_current_gen may be called from any thread, including signal handlers.
 *  - Inbound pointers are borrowed for the duration of the call. Outbound pointers (command text) stay valid
 *    until the next call into the same engine.
 *  - Time is passed in (monotonic nanoseconds). The engine never reads a clock. If moonwake_poll returns a
 *    next_deadline_ns of UINT64_MAX, the engine needs no wakeup until the next event.
 *  - Any moonwake_feed invalidates the deadline of earlier polls: call moonwake_poll again before sleeping. This includes
 *    feeds made while handling the commands of a poll (acks, results, input drained meanwhile). Measured on X11:
 *    sleeping on the stale deadline delayed a human takeover by 85 ms.
 *  - Before posting each input slice, a host must check cmd.gen == moonwake_current_gen(engine); otherwise drop it.
 *  - Enumerations are plain uint32_t. Unknown values are rejected with MOONWAKE_INVALID, never undefined behavior.
 */
#ifndef MOONWAKE_CORE_H
#define MOONWAKE_CORE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#if defined(__clang__)
#define MOONWAKE_NONNULL _Nonnull
#define MOONWAKE_NULLABLE _Nullable
#else
#define MOONWAKE_NONNULL
#define MOONWAKE_NULLABLE
#endif

#define MOONWAKE_ABI_VERSION 1u
#define MOONWAKE_NO_DEADLINE UINT64_MAX
#define MOONWAKE_MAX_OBS_RECTS 8
/* moonwake_config.flags */
#define MOONWAKE_CFG_NO_AX_COVER (1u << 0) /* only subsume damage in authoritative elements whose content changed (v0 rule) */
#define MOONWAKE_CFG_TRUST_AX (1u << 1)    /* trust MOONWAKE_AX_AUTHORITATIVE unconditionally (revision 1; implied by a v1-size config) */
#define MOONWAKE_CFG_SCHED_ABSOLUTE (1u << 2) /* observation due at first triggering change + coalesce_ns, never restarted */
#define MOONWAKE_CFG_SCHED_NOISE (1u << 3)    /* periodic/continuous change sources do not trigger observations */
#define MOONWAKE_CFG_SCHED_ADAPTIVE_CAPTURE (1u << 4) /* fast capture when armed; idle cadence only during noise-only change */
#define MOONWAKE_CFG_SCHED_PLAN (1u << 5)     /* hold observations while a plan executes; verify each action's effect locally */
#define MOONWAKE_CFG_SCHED_V2 (MOONWAKE_CFG_SCHED_ABSOLUTE | MOONWAKE_CFG_SCHED_NOISE | MOONWAKE_CFG_SCHED_ADAPTIVE_CAPTURE | MOONWAKE_CFG_SCHED_PLAN)
#define MOONWAKE_CFG_BACKGROUND_FIRST (1u << 6) /* independent virtual cursor, conflict-aware interruption, explicit foreground auth */
/* struct_size values accepted by moonwake_memory_size/moonwake_create (revision 1 = revision 1 semantics, see moonwake_config) */
#define MOONWAKE_CONFIG_SIZE_V1 128u
#define MOONWAKE_STATS_SIZE_V1 144u
#define MOONWAKE_AUDIT_NEVER 0xFFFFFFFFu

typedef struct moonwake_engine moonwake_engine;

typedef enum {
  MOONWAKE_OK = 0,
  MOONWAKE_FULL = 1,    /* bounded storage full; the item was not applied */
  MOONWAKE_INVALID = 2, /* failed validation; the item was not applied (others in the batch were) */
  MOONWAKE_NOMEM = 3,   /* provided memory too small or not 64-byte aligned */
  MOONWAKE_VERSION = 4  /* abi_version / struct_size mismatch */
} moonwake_status;

typedef struct { int32_t x, y, w, h; } moonwake_rect;
typedef struct { const uint8_t *MOONWAKE_NULLABLE ptr; uint32_t len; uint32_t _pad; } moonwake_bytes;

typedef struct {
  uint32_t abi_version;         /* MOONWAKE_ABI_VERSION */
  uint32_t struct_size;         /* sizeof(moonwake_config) */
  uint32_t display_w, display_h;/* capture/model coordinate space, pixels */
  uint32_t tile_px;             /* damage tile edge: power of two, 8..512 */
  uint32_t patch_px;            /* provider vision patch edge for token estimates */
  uint32_t keyframe_token_cap;  /* provider cost of one full frame after its own downscaling */
  uint32_t keyframe_damage_pct; /* damaged area above this percent -> keyframe instead of crops */
  uint32_t max_crops;           /* 1..MOONWAKE_MAX_OBS_RECTS */
  uint32_t max_elements;        /* accessibility mirror capacity */
  uint32_t max_removals;        /* removed-element log capacity (overflow forces "!resync") */
  uint32_t max_actions;         /* pending action capacity */
  uint32_t max_inflight_obs;    /* unacknowledged observations allowed (backpressure) */
  uint32_t token_budget_per_min;/* vision token bucket; 0 = unlimited */
  uint32_t token_burst;          /* bucket size in tokens, <= 1,000,000 */
  uint32_t type_chunk;          /* max characters per typed input slice */
  uint32_t confirm_risk;        /* risk >= this requires human confirmation */
  uint32_t flags;                /* MOONWAKE_CFG_* bits; unknown bits are rejected */
  uint64_t settle_ns;           /* quiet time before observing */
  uint64_t max_staleness_ns;    /* observe anyway once a change is this old */
  uint64_t action_timeout_ns;
  uint64_t confirm_timeout_ns;
  uint64_t obs_timeout_ns;
  uint64_t capture_idle_ns;     /* requested capture interval when nothing is happening */
  uint64_t capture_active_ns;   /* requested capture interval while acting / settling */
  /* ---- revision 2. A caller passing struct_size == MOONWAKE_CONFIG_SIZE_V1 is not read past this point
   * and gets the revision 1 behavior exactly (these fields at their defaults, MOONWAKE_CFG_TRUST_AX implied).
   * Without MOONWAKE_CFG_TRUST_AX, AX is untrusted: damage inside an authoritative element is described by AX only if
   * the element's AX state changed in the same window or the damage is cosmetic-sized; unexplained damage removes
   * the element from AX cover ("strike"); every ax_audit_every-th covered change is sent as pixels too. */
  /* For each field below, 0 selects the default (so a zero-initialised struct is valid). */
  uint64_t coalesce_ns;         /* MOONWAKE_CFG_SCHED_ABSOLUTE window (default 120 ms) */
  uint64_t noise_refresh_ns;    /* longest wait of noise / ignored changes (default 10 s) */
  uint64_t effect_timeout_ns;   /* MOONWAKE_CFG_SCHED_PLAN: wait for a visible effect (default 1 s) */
  uint32_t cosmetic_max_px;     /* unexplained damage up to this area (or <= 4 px thin) is cosmetic (default 1024) */
  uint32_t ax_audit_every;      /* spot-check period of covered AX changes (default 8; MOONWAKE_AUDIT_NEVER disables) */
} moonwake_config;

/* ---------------------------------------------------------------- events (host -> engine) */
enum {
  MOONWAKE_EV_FRAME = 1, MOONWAKE_EV_AX_UPSERT = 2, MOONWAKE_EV_AX_REMOVE = 3, MOONWAKE_EV_AX_RESET = 4,
  MOONWAKE_EV_USER_INPUT = 5, MOONWAKE_EV_RESUME = 6, MOONWAKE_EV_ACTION_PROPOSE = 7, MOONWAKE_EV_ACTION_RESULT = 8,
  MOONWAKE_EV_CONFIRM = 9, MOONWAKE_EV_OBS_ACK = 10, MOONWAKE_EV_OBS_REQUEST = 11, MOONWAKE_EV_CANCEL = 12, MOONWAKE_EV_SESSION = 13,
  MOONWAKE_EV_INTEREST = 14, /* revision 2: task-aware observation selection */
  MOONWAKE_EV_FOCUS = 15,    /* snapshot-bound focused app/window */
  MOONWAKE_EV_SPEECH_ONSET = 16, /* voice VAD barge-in */
  MOONWAKE_EV_CORRECTION = 17,   /* live conversational correction */
  MOONWAKE_EV_PROVIDER_CAPS = 18, /* provider capability negotiation */
  MOONWAKE_EV_WINDOW_STATE = 19,  /* tracked window geometry/visibility/occlusion */
  MOONWAKE_EV_FOREGROUND_AUTH = 20 /* explicit foreground/global-input authorization */
};
enum { MOONWAKE_FRAME_COMPLETE = 0, MOONWAKE_FRAME_IDLE = 1, MOONWAKE_FRAME_BLANK = 2, MOONWAKE_FRAME_STARTED = 3,
       MOONWAKE_FRAME_SUSPENDED = 4, MOONWAKE_FRAME_STOPPED = 5 };
enum { MOONWAKE_AX_AUTHORITATIVE = 1u << 0, MOONWAKE_AX_SECURE = 1u << 1, MOONWAKE_AX_FOCUSED = 1u << 2, MOONWAKE_AX_ENABLED = 1u << 3,
       MOONWAKE_AX_SHOWING = 1u << 4, MOONWAKE_AX_CHECKED = 1u << 5, MOONWAKE_AX_SELECTED = 1u << 6, MOONWAKE_AX_EXPANDED = 1u << 7,
       MOONWAKE_AX_EDITABLE = 1u << 8, MOONWAKE_AX_HAS_ACTION = 1u << 9, MOONWAKE_AX_FOCUSABLE = 1u << 10, MOONWAKE_AX_MODAL = 1u << 11,
       MOONWAKE_AX_OFFSCREEN = 1u << 12,
       MOONWAKE_AX_VALUE_TRUNCATED = 1u << 13 /* the platform delivered only a prefix of the value */ };
enum { MOONWAKE_INPUT_EMERGENCY = 1u << 0, MOONWAKE_INPUT_KEYBOARD = 1u << 1, MOONWAKE_INPUT_POINTER = 1u << 2, MOONWAKE_INPUT_CLICK = 1u << 3 };
enum { MOONWAKE_WIN_VISIBLE = 1u << 0, MOONWAKE_WIN_OCCLUDED = 1u << 1, MOONWAKE_WIN_OFF_WORKSPACE = 1u << 2, MOONWAKE_WIN_CLOSED = 1u << 3 };
enum { MOONWAKE_ACT_CLICK = 1, MOONWAKE_ACT_DOUBLE_CLICK = 2, MOONWAKE_ACT_TYPE = 3, MOONWAKE_ACT_KEY = 4, MOONWAKE_ACT_SCROLL = 5,
       MOONWAKE_ACT_MOVE = 6,      /* pointer move; not spatially validated */
       MOONWAKE_ACT_DRAG = 7,      /* from (x, y) to arg = (x2 << 16) | y2 */
       MOONWAKE_ACT_AX_PRESS = 8,  /* press accessibility element `target` */
       MOONWAKE_ACT_SET_VALUE = 9, /* set `target`'s value to `text` (never sliced) */
       MOONWAKE_ACT_BG_CLICK = 10, /* window-targeted background click */
       MOONWAKE_ACT_BG_DOUBLE_CLICK = 11,
       MOONWAKE_ACT_BG_SCROLL = 12,
       MOONWAKE_ACT_BG_TYPE = 13,
       MOONWAKE_ACT_BG_KEY = 14 };
enum { MOONWAKE_REQ_KEYFRAME = 1, MOONWAKE_REQ_ZOOM = 2, MOONWAKE_REQ_AX_FULL = 3 };
/* watch: changes there are observed within two active capture frames; ignore: changes wholly inside wait like noise */
enum { MOONWAKE_INTEREST_CLEAR_ALL = 0, MOONWAKE_INTEREST_WATCH = 1, MOONWAKE_INTEREST_IGNORE = 2, MOONWAKE_INTEREST_REMOVE = 3 };

/* A frame with status COMPLETE and n_rects == 0 carries no damage. Hosts without damage information must pass
 * one full-display rect. More than 1024 rects are treated as full-display damage. */
typedef struct { uint32_t status; uint32_t n_rects; const moonwake_rect *MOONWAKE_NULLABLE rects; } moonwake_ev_frame;
typedef struct {
  uint64_t id, parent; uint32_t role, flags; moonwake_rect frame; moonwake_bytes label, value;
} moonwake_ev_ax;
typedef struct { uint64_t id; } moonwake_ev_ax_id;
typedef struct { uint32_t device, flags; int32_t x, y, pid; uint32_t _pad2; uint64_t window_id; } moonwake_ev_input;
typedef struct {
  uint64_t action_id;
  uint64_t planned_at;  /* the cmd.seq of the observation the plan was based on */
  uint64_t target;      /* element id, or 0 */
  uint32_t gen;         /* generation the plan belongs to */
  uint32_t kind;        /* MOONWAKE_ACT_* */
  int32_t x, y;
  uint32_t risk;        /* >= config.confirm_risk -> confirmation required */
  uint32_t arg;         /* key code / button / scroll amount (host-defined) */
  moonwake_bytes text;      /* <= 256 bytes */
  uint64_t window_id;   /* target window id for background delivery or validation (0 = unspecified) */
} moonwake_ev_propose;
typedef struct { uint64_t action_id; uint32_t ok, _pad; } moonwake_ev_result;
typedef struct { uint64_t action_id; uint32_t approved, _pad; } moonwake_ev_confirm;
typedef struct { uint64_t obs_id; } moonwake_ev_ack;
typedef struct { uint32_t what, _pad; moonwake_rect rect; } moonwake_ev_request;
typedef struct { uint32_t active, _pad; } moonwake_ev_session;
/* elem != 0: the element's current frame; otherwise rect. At most 16 entries (MOONWAKE_FULL beyond). */
typedef struct { uint32_t mode, _pad; uint64_t elem; moonwake_rect rect; } moonwake_ev_interest;
typedef struct { int32_t pid; uint32_t _pad; uint64_t window_id; } moonwake_ev_focus;
typedef struct { uint32_t active, _pad; } moonwake_ev_speech_onset;
typedef struct { uint32_t mode, _pad; moonwake_bytes text; } moonwake_ev_correction;
enum { MOONWAKE_PCAP_IMAGES = 1u << 0, MOONWAKE_PCAP_AUDIO = 1u << 1, MOONWAKE_PCAP_CROPS = 1u << 2 };
typedef struct { uint32_t flags, patch_px, keyframe_token_cap, token_budget_per_min; } moonwake_ev_provider_caps;
typedef struct { uint64_t window_id; int32_t pid; uint32_t flags; moonwake_rect bounds; } moonwake_ev_window_state;
typedef struct { uint32_t authorized, _pad; uint64_t window_id, duration_ns; } moonwake_ev_foreground_auth;

typedef struct {
  uint32_t kind;  /* MOONWAKE_EV_* */
  uint32_t _pad;
  uint64_t t_ns;  /* informational host timestamp */
  union {
    moonwake_ev_frame frame; moonwake_ev_ax ax; moonwake_ev_ax_id ax_id; moonwake_ev_input input; moonwake_ev_propose propose;
    moonwake_ev_result result; moonwake_ev_confirm confirm; moonwake_ev_ack ack; moonwake_ev_request request; moonwake_ev_session session;
    moonwake_ev_interest interest; moonwake_ev_focus focus; moonwake_ev_speech_onset speech_onset;
    moonwake_ev_correction correction; moonwake_ev_provider_caps provider_caps;
    moonwake_ev_window_state window_state; moonwake_ev_foreground_auth foreground_auth;
  } u;
} moonwake_event;

/* ---------------------------------------------------------------- commands (engine -> host) */
enum {
  MOONWAKE_CMD_POST_INPUT = 1, MOONWAKE_CMD_OBSERVE = 2, MOONWAKE_CMD_CONFIRM_REQUEST = 3, MOONWAKE_CMD_REJECT = 4,
  MOONWAKE_CMD_PROVIDER_CANCEL = 5, MOONWAKE_CMD_AUDIO_STOP = 6, MOONWAKE_CMD_OVERLAY_CLEAR = 7, MOONWAKE_CMD_SET_CAPTURE = 8,
  MOONWAKE_CMD_GEN_CHANGED = 9, MOONWAKE_CMD_AX_RESYNC = 10, MOONWAKE_CMD_ACTION_DONE = 11, MOONWAKE_CMD_CURSOR_UPDATE = 12
};
enum { MOONWAKE_OBS_AX_DELTA = 1u << 0, MOONWAKE_OBS_CROPS = 1u << 1, MOONWAKE_OBS_KEYFRAME = 1u << 2, MOONWAKE_OBS_ZOOM = 1u << 3 };
enum { MOONWAKE_REJ_CANCELLED = 1, MOONWAKE_REJ_TAKEOVER = 2, MOONWAKE_REJ_STALE = 3, MOONWAKE_REJ_FULL = 4, MOONWAKE_REJ_INVALID = 5,
       MOONWAKE_REJ_DENIED = 6, MOONWAKE_REJ_TIMEOUT = 7, MOONWAKE_REJ_FAILED = 8, MOONWAKE_REJ_SECURE = 9,
       MOONWAKE_REJ_NO_EFFECT = 10, /* MOONWAKE_CFG_SCHED_PLAN: an earlier action of the plan had no visible effect */
       MOONWAKE_REJ_FOCUS_CHANGED = 11, /* focused app/window changed after planned_at */
       MOONWAKE_REJ_FOREGROUND_REQUIRED = 12, /* foreground/global input requires explicit authorization */
       MOONWAKE_REJ_CONFLICT = 13, /* human interacted with the active background target/window */
       MOONWAKE_REJ_AX_CONTRADICTION = 14 /* accessibility metadata contradicted live geometry/state */ };
/* moonwake_cmd_reject.detail of MOONWAKE_CMD_ACTION_DONE */
enum { MOONWAKE_EFFECT_UNVERIFIED = 0, MOONWAKE_EFFECT_SEEN = 1, MOONWAKE_EFFECT_NONE = 2 };
enum { MOONWAKE_GEN_TAKEOVER = 1, MOONWAKE_GEN_CANCEL_EVENT = 2, MOONWAKE_GEN_CANCEL_ASYNC = 3, MOONWAKE_GEN_CORRECTION = 4, MOONWAKE_GEN_CONFLICT = 5 };
enum { MOONWAKE_CURSOR_IDLE = 0, MOONWAKE_CURSOR_MOVING = 1, MOONWAKE_CURSOR_HOVERING = 2, MOONWAKE_CURSOR_CLICKING = 3,
       MOONWAKE_CURSOR_TYPING = 4, MOONWAKE_CURSOR_DRAGGING = 5, MOONWAKE_CURSOR_SCROLLING = 6, MOONWAKE_CURSOR_BLOCKED = 7 };
enum { MOONWAKE_LANE_NONE = 0, MOONWAKE_LANE_BG_SEMANTIC = 1, MOONWAKE_LANE_BG_WINDOW = 2, MOONWAKE_LANE_FG_SHARED = 3 };

typedef struct {
  int32_t x, y, from_x, from_y, to_x, to_y, win_x, win_y;
  moonwake_rect target_rect;
  uint64_t target_id, window_id;
  int32_t pid;
  uint32_t gen, interaction, lane, visible, progress_bps, click_pulse, _pad;
  uint64_t move_start_ns, move_duration_ns;
} moonwake_cursor_state_t;

typedef struct { uint32_t kind, arg; int32_t x, y; moonwake_bytes text; uint64_t window_id; } moonwake_cmd_post;
typedef struct {
  uint32_t what;      /* MOONWAKE_OBS_* bitmask */
  uint32_t n_rects;
  moonwake_rect rects[MOONWAKE_MAX_OBS_RECTS];
  uint64_t ax_from, ax_to; /* read the AX delta with moonwake_ax_delta(engine, ax_from, ...) */
  uint32_t token_estimate;
  uint32_t requested; /* emitted because the model asked */
} moonwake_cmd_observe;
typedef struct { uint32_t reason, detail; } moonwake_cmd_reject; /* detail: MOONWAKE_EFFECT_* for ACTION_DONE */
typedef struct { uint64_t interval_ns; } moonwake_cmd_capture; /* 0 = stop capture */
typedef struct { uint32_t reason, flushed; } moonwake_cmd_gen;

typedef struct {
  uint32_t kind;  /* MOONWAKE_CMD_* */
  uint32_t gen;
  uint64_t id;    /* action_id or obs_id */
  uint64_t seq;   /* world sequence at emission; plans cite an observation's seq as planned_at */
  union { moonwake_cmd_post post; moonwake_cmd_observe observe; moonwake_cmd_reject reject; moonwake_cmd_capture capture; moonwake_cmd_gen gen; moonwake_cursor_state_t cursor; } u;
} moonwake_command;

typedef struct {
  uint32_t struct_size; uint32_t gen; uint64_t seq;
  uint64_t events, events_invalid, frames_idle, observations, obs_tokens, obs_subsumed_tiles,
           obs_suppressed_redundant, obs_lost, actions_posted, actions_rejected, actions_stale, rejects_dropped,
           ax_overflow, obs_budget_waits;
  uint32_t elements, takeover;
  uint64_t memory_used;
  /* ---- revision 2; struct_size == MOONWAKE_STATS_SIZE_V1 receives only the fields above */
  uint64_t noise_changes, burst_ends, plan_holds, effects_seen, effects_missing, ax_strikes, ax_audits;
  uint32_t interests, _pad;
} moonwake_stats_t;

/* ---------------------------------------------------------------- functions */
uint32_t moonwake_abi_version(void);
size_t moonwake_memory_size(const moonwake_config *MOONWAKE_NULLABLE cfg); /* 0 if cfg is invalid */
moonwake_status moonwake_create(const moonwake_config *MOONWAKE_NULLABLE cfg, void *MOONWAKE_NULLABLE mem, size_t len,
                        moonwake_engine *MOONWAKE_NULLABLE *MOONWAKE_NULLABLE out);
/* Applies events in order. Returns MOONWAKE_INVALID if any event was invalid (the others are applied), or stops at the
 * first MOONWAKE_FULL. *accepted = number of events consumed. */
moonwake_status moonwake_feed(moonwake_engine *MOONWAKE_NULLABLE e, uint64_t now_ns, const moonwake_event *MOONWAKE_NULLABLE evs, uint32_t n,
                      uint32_t *MOONWAKE_NULLABLE accepted);
/* Writes up to cap commands; returns the count. *next_deadline_ns: call again at or before this time
 * (== now_ns: immediately; MOONWAKE_NO_DEADLINE: only after the next event). */
uint32_t moonwake_poll(moonwake_engine *MOONWAKE_NULLABLE e, uint64_t now_ns, moonwake_command *MOONWAKE_NULLABLE out, uint32_t cap,
                   uint64_t *MOONWAKE_NULLABLE next_deadline_ns);
uint32_t moonwake_cancel(moonwake_engine *MOONWAKE_NULLABLE e);                 /* thread-safe; returns the new generation */
uint32_t moonwake_current_gen(const moonwake_engine *MOONWAKE_NULLABLE e);      /* thread-safe */
/* Text AX delta since `from` (whole lines only). Returns the size required; output is complete iff <= cap. */
size_t moonwake_ax_delta(const moonwake_engine *MOONWAKE_NULLABLE e, uint64_t from, uint8_t *MOONWAKE_NULLABLE buf, size_t cap);
moonwake_status moonwake_stats(moonwake_engine *MOONWAKE_NULLABLE e, moonwake_stats_t *MOONWAKE_NULLABLE out); /* set out->struct_size */
moonwake_status moonwake_cursor_state(const moonwake_engine *MOONWAKE_NULLABLE e, moonwake_cursor_state_t *MOONWAKE_NULLABLE out);

/* ---------------------------------------------------------------- pure-Zig intent, matching & context */
enum {
  MOONWAKE_INTENT_EMPTY = 0, MOONWAKE_INTENT_OPEN_APP = 1, MOONWAKE_INTENT_FOCUS = 2, MOONWAKE_INTENT_FIND = 3,
  MOONWAKE_INTENT_CLICK = 4, MOONWAKE_INTENT_DOUBLE_CLICK = 5, MOONWAKE_INTENT_RIGHT_CLICK = 6,
  MOONWAKE_INTENT_TYPE = 7, MOONWAKE_INTENT_PRESS_KEY = 8, MOONWAKE_INTENT_SCROLL = 9,
  MOONWAKE_INTENT_LIST_WINDOWS = 10, MOONWAKE_INTENT_LIST_ELEMENTS = 11, MOONWAKE_INTENT_STOP = 12,
  MOONWAKE_INTENT_RESUME = 13, MOONWAKE_INTENT_HELP = 14, MOONWAKE_INTENT_PICK_CANDIDATE = 15,
  MOONWAKE_INTENT_REMOTE_NL = 16, MOONWAKE_INTENT_UNSUPPORTED_KEY = 17
};
enum {
  MOONWAKE_TURN_USER_TEXT = 1, MOONWAKE_TURN_USER_VOICE = 2, MOONWAKE_TURN_ASSISTANT_TEXT = 3,
  MOONWAKE_TURN_TOOL_CALL = 4, MOONWAKE_TURN_TOOL_RESULT = 5, MOONWAKE_TURN_CORRECTION = 6, MOONWAKE_TURN_LOCAL_FACT = 7
};

typedef struct {
  uint32_t kind;
  uint32_t arg;
  int16_t dx;
  int16_t dy;
  uint32_t arg_off;
  uint32_t arg_len;
  uint32_t _pad;
} moonwake_intent;

typedef struct {
  uint64_t id;
  moonwake_rect frame;
  uint32_t role;
  uint32_t flags;
  uint32_t score;
  uint32_t risk;
  uint32_t exact;
  uint32_t _pad;
} moonwake_match;

moonwake_status moonwake_parse_intent(const uint8_t *MOONWAKE_NULLABLE ptr, uint32_t len, moonwake_intent *MOONWAKE_NULLABLE out);
uint32_t moonwake_classify_risk(const uint8_t *MOONWAKE_NULLABLE label_ptr, uint32_t label_len, uint32_t action_kind, uint32_t is_secure);
uint32_t moonwake_match_elements(const moonwake_engine *MOONWAKE_NULLABLE e, const uint8_t *MOONWAKE_NULLABLE query_ptr, uint32_t query_len,
                             moonwake_match *MOONWAKE_NULLABLE out, uint32_t cap);
moonwake_status moonwake_context_set_goal(moonwake_engine *MOONWAKE_NULLABLE e, const uint8_t *MOONWAKE_NULLABLE ptr, uint32_t len);
moonwake_status moonwake_context_push(moonwake_engine *MOONWAKE_NULLABLE e, uint64_t now_ns, uint32_t role, const uint8_t *MOONWAKE_NULLABLE ptr, uint32_t len);
size_t moonwake_context_summary(const moonwake_engine *MOONWAKE_NULLABLE e, uint8_t *MOONWAKE_NULLABLE buf, size_t cap);

/* ---------------------------------------------------------------- desktop map (additive; independent of the engine)
 * A caller-owned block that mirrors windows, accessibility trees, damage and optional pixels, and answers a
 * deterministic text grammar (send "help"). It resolves and describes; it never executes anything. Calls must be
 * serialized per map. Pointers are borrowed for the duration of the call. */
typedef struct moonwake_desk moonwake_desk;
typedef moonwake_ev_ax moonwake_desk_ax;
size_t moonwake_desk_memory_size(uint32_t display_w, uint32_t display_h, uint32_t tile_px);
moonwake_status moonwake_desk_create(uint32_t display_w, uint32_t display_h, uint32_t tile_px, uint8_t *MOONWAKE_NULLABLE mem, size_t len,
                             moonwake_desk *MOONWAKE_NULLABLE *MOONWAKE_NULLABLE out);
/* Returns the window slot, or -1. */
int32_t moonwake_desk_window(moonwake_desk *MOONWAKE_NULLABLE d, uint64_t now_ns, const moonwake_ev_window_state *MOONWAKE_NULLABLE ws,
                         const uint8_t *MOONWAKE_NULLABLE title, uint32_t title_len, const uint8_t *MOONWAKE_NULLABLE app, uint32_t app_len);
void moonwake_desk_snapshot_begin(moonwake_desk *MOONWAKE_NULLABLE d, uint32_t slot);
uint32_t moonwake_desk_upsert(moonwake_desk *MOONWAKE_NULLABLE d, uint64_t now_ns, uint32_t slot, const moonwake_desk_ax *MOONWAKE_NULLABLE ax);
void moonwake_desk_snapshot_end(moonwake_desk *MOONWAKE_NULLABLE d, uint64_t now_ns, uint32_t slot);
void moonwake_desk_damage(moonwake_desk *MOONWAKE_NULLABLE d, uint64_t now_ns, const moonwake_rect *MOONWAKE_NULLABLE rects, uint32_t n);
uint32_t moonwake_desk_pixels(moonwake_desk *MOONWAKE_NULLABLE d, const uint8_t *MOONWAKE_NULLABLE bgra, uint32_t w, uint32_t h, uint32_t stride);
size_t moonwake_desk_exec(moonwake_desk *MOONWAKE_NULLABLE d, uint64_t now_ns, const uint8_t *MOONWAKE_NULLABLE cmd, uint32_t cmd_len,
                      uint8_t *MOONWAKE_NULLABLE out, size_t cap);

/* Layout checks: these values are asserted identically on the Zig side (src/tests.zig). */
_Static_assert(sizeof(moonwake_config) == 160, "moonwake_config layout");
_Static_assert(sizeof(moonwake_event) == 88, "moonwake_event layout");
_Static_assert(sizeof(moonwake_command) == 184, "moonwake_command layout");
_Static_assert(sizeof(moonwake_stats_t) == 208, "moonwake_stats layout");
_Static_assert(sizeof(moonwake_intent) == 24, "moonwake_intent layout");
_Static_assert(sizeof(moonwake_match) == 48, "moonwake_match layout");

#ifdef __cplusplus
}
#endif
#endif
