#ifndef JRI_CI_SEEK_STATE_H
#define JRI_CI_SEEK_STATE_H

#include <stdbool.h>
#include <stdint.h>
#include <limits.h>

static inline bool JriCiSeekIndexValid(int64_t requested, uint64_t count,
                                       int64_t current, bool requireCurrent) {
    return requested >= 0 && requested <= INT_MAX && (uint64_t)requested < count &&
        (!requireCurrent || requested == current);
}

static inline bool JriCiSeekSameItem(int64_t requested, uint64_t count,
                                     int64_t current, bool sameSource,
                                     bool samePlayerItem) {
    return JriCiSeekIndexValid(requested, count, current, true) &&
        sameSource && samePlayerItem;
}

typedef struct {
    uint64_t generation;
    uint64_t request;
} JriCiSeekTicket;

typedef struct {
    uint64_t generation;
    uint64_t request;
    bool pending;
    bool cancelled;
    bool unconfirmed;
} JriCiSeekState;

static inline void JriCiSeekNewSource(JriCiSeekState *state) {
    state->generation++;
    state->request = 0;
    state->pending = false;
    state->cancelled = false;
    state->unconfirmed = false;
}

static inline JriCiSeekTicket JriCiSeekBegin(JriCiSeekState *state) {
    if (state->pending) state->unconfirmed = true;
    state->pending = true;
    state->request++;
    JriCiSeekTicket ticket = {state->generation, state->request};
    return ticket;
}

typedef struct {
    bool resolved;
} JriCiSeekResolution;

static inline bool JriCiSeekClaimResolution(JriCiSeekResolution *resolution) {
    if (resolution->resolved) return false;
    resolution->resolved = true;
    return true;
}

static inline void JriCiSeekFinish(JriCiSeekState *state, JriCiSeekTicket ticket,
                                   bool finished) {
    if (ticket.generation != state->generation) return;
    if (!state->pending || ticket.request != state->request) {
        state->unconfirmed = true;
        return;
    }
    state->pending = false;
    if (!finished) state->cancelled = true;
}

static inline void JriCiSeekMarkUnconfirmed(JriCiSeekState *state) {
    state->unconfirmed = true;
}

static inline const char *JriCiSeekFailure(const JriCiSeekState *state) {
    if (state->pending) return "seek_pending";
    if (state->cancelled) return "seek_cancelled";
    if (state->unconfirmed) return "seek_unconfirmed";
    return 0;
}

#endif
